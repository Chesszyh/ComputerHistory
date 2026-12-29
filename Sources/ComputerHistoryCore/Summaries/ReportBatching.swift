import CryptoKit
import Foundation

/// 单份报告生成的全链路统计（耗时、请求数、缓存命中、分批轮数、Token 与费用汇总）。
public struct ReportGenerationStats: Codable, Sendable, Equatable {
    public var durationSeconds: Double
    public var requestCount: Int
    public var cacheHits: Int
    public var batchCount: Int
    public var reductionRounds: Int
    public var promptTokens: Int
    public var cachedPromptTokens: Int
    public var completionTokens: Int
    public var reasoningTokens: Int
    public var totalTokens: Int
    public var estimatedCost: Double?
    public var currency: String?

    public init(
        durationSeconds: Double = 0,
        requestCount: Int = 0,
        cacheHits: Int = 0,
        batchCount: Int = 0,
        reductionRounds: Int = 0,
        promptTokens: Int = 0,
        cachedPromptTokens: Int = 0,
        completionTokens: Int = 0,
        reasoningTokens: Int = 0,
        totalTokens: Int = 0,
        estimatedCost: Double? = nil,
        currency: String? = nil
    ) {
        self.durationSeconds = durationSeconds
        self.requestCount = requestCount
        self.cacheHits = cacheHits
        self.batchCount = batchCount
        self.reductionRounds = reductionRounds
        self.promptTokens = promptTokens
        self.cachedPromptTokens = cachedPromptTokens
        self.completionTokens = completionTokens
        self.reasoningTokens = reasoningTokens
        self.totalTokens = totalTokens
        self.estimatedCost = estimatedCost
        self.currency = currency
    }
}

/// 线程安全的报告生成指标累加器。
final class ReportStatsCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var stats = ReportGenerationStats()
    private var startedUptime = ProcessInfo.processInfo.systemUptime

    func setBatchCount(_ count: Int) {
        lock.lock()
        stats.batchCount = count
        lock.unlock()
    }

    func recordReductionRound() {
        lock.lock()
        stats.reductionRounds += 1
        lock.unlock()
    }

    func recordCacheHit() {
        lock.lock()
        stats.cacheHits += 1
        lock.unlock()
    }

    private var mixedCurrencies = false

    func recordAttempt(_ record: ModelRequest) {
        lock.lock()
        stats.requestCount += 1
        if let usage = record.usage {
            stats.promptTokens += usage.promptTokens
            stats.cachedPromptTokens += usage.cachedPromptTokens ?? 0
            stats.completionTokens += usage.completionTokens
            stats.reasoningTokens += usage.reasoningTokens
            stats.totalTokens += usage.totalTokens
            if let cost = record.estimatedCost, !mixedCurrencies {
                if let currency = stats.currency, currency != record.costCurrency {
                    mixedCurrencies = true
                    stats.estimatedCost = nil
                    stats.currency = nil
                } else {
                    stats.estimatedCost = (stats.estimatedCost ?? 0) + cost
                    stats.currency = record.costCurrency
                }
            }
        }
        lock.unlock()
    }

    func snapshot(costFromPricing: Double? = nil, currency: String? = nil) -> ReportGenerationStats {
        lock.lock()
        defer { lock.unlock() }
        var result = stats
        result.durationSeconds = max(0, ProcessInfo.processInfo.systemUptime - startedUptime)
        if result.estimatedCost == nil, let costFromPricing {
            result.estimatedCost = costFromPricing
            result.currency = currency
        }
        return result
    }
}

/// 报告材料的自然边界切分、内容哈希 Map/Reduce 缓存、上下文超限反应式拆分与受控并发辅助。
enum ReportBatching {
    private struct CacheEntry: Codable {
        var key: String
        var output: String
    }

    /// 依据模型上下文窗口计算单批字符上限；未声明上下文窗口时沿用保守默认值。
    static func characterLimit(for client: DeepSeekClient, task: String, defaultLimit: Int) -> Int {
        guard let window = client.contextWindowTokens(for: task), window > 0 else {
            return defaultLimit
        }
        let outputBudget = client.effectiveOutputTokenBudget(for: task)
        let availableInputTokens = max(4_096, window - outputBudget)
        return max(8_000, Int(Double(availableInputTokens) * 1.5))
    }

    /// 按自然段落边界（日报 `### ` / `## `，周报 `# `）切分材料；单段超长时退回按行及完整字符切分。
    static func naturalChunks(_ text: String, kind: ReportKind, limit: Int) -> [String] {
        let safeLimit = max(1, limit)
        let blocks = splitNaturalBlocks(text, kind: kind)
        var result: [String] = []
        var buffer = ""

        for block in blocks {
            guard !block.isEmpty else { continue }
            if block.count > safeLimit {
                if !buffer.isEmpty {
                    result.append(buffer)
                    buffer = ""
                }
                result.append(contentsOf: ReportGenerator.chunks(block, limit: safeLimit))
                continue
            }
            if !buffer.isEmpty && buffer.count + block.count + 2 > safeLimit {
                result.append(buffer)
                buffer = ""
            }
            buffer = buffer.isEmpty ? block : (buffer + "\n\n" + block)
        }
        if !buffer.isEmpty {
            result.append(buffer)
        }
        return result
    }

    private static func splitNaturalBlocks(_ text: String, kind: ReportKind) -> [String] {
        let markers: [String] = kind == .weekly ? ["# "] : ["### ", "## "]
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        var blocks: [String] = []
        var current: [Substring] = []

        for line in lines {
            let startsNewBlock = markers.contains { line.hasPrefix($0) }
            if startsNewBlock && !current.isEmpty {
                blocks.append(current.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines))
                current = []
            }
            current.append(line)
        }
        if !current.isEmpty {
            let tail = current.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !tail.isEmpty { blocks.append(tail) }
        }
        return blocks
    }

    static func cacheKey(stage: String, identity: String, prompt: String, content: String) -> String {
        let material = "\(stage)-v2|\(identity)|\(prompt)|\(content)"
        return SHA256.hash(data: Data(material.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    // 一个缓存只属于一个报告期间，清理时无需读取正文。
    static func cachePeriodID(_ url: URL) -> String? {
        let parts = url.deletingPathExtension().lastPathComponent.split(separator: "-")
        guard parts.count == 6, ReportKind(rawValue: String(parts[0])) != nil else { return nil }
        return parts.prefix(4).joined(separator: "-")
    }

    static func cacheURL(root: URL, stage: String, key: String) -> URL {
        let prefix = String(key.prefix(16))
        return root.appendingPathComponent("reports/work/\(stage)-\(prefix).json")
    }

    static func loadCached(at url: URL, expectedKey: String) -> String? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let decoder = EventStreamJSON.makeDecoder(acceptingLegacyNumericDates: true)
        guard let data = try? Data(contentsOf: url),
              let entry = try? decoder.decode(CacheEntry.self, from: data),
              entry.key == expectedKey else {
            return nil
        }
        return entry.output
    }

    static func saveCached(_ output: String, key: String, at url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let data = try EventStreamJSON.makeEncoder(preservingSubseconds: true)
            .encode(CacheEntry(key: key, output: output))
        try data.write(to: url, options: .atomic)
    }

    /// 按自然边界或中点二分拆分过长文本（保持完整 Unicode 字符）。
    static func splitInHalf(_ text: String, kind: ReportKind) -> (String, String)? {
        guard text.count > 1 else { return nil }
        let blocks = splitNaturalBlocks(text, kind: kind)
        if blocks.count >= 2 {
            let target = text.count / 2
            var acc = 0
            var splitIndex = 1
            for idx in 0..<(blocks.count - 1) {
                acc += blocks[idx].count + 2
                splitIndex = idx + 1
                if acc >= target { break }
            }
            let left = blocks[..<splitIndex].joined(separator: "\n\n")
            let right = blocks[splitIndex...].joined(separator: "\n\n")
            if !left.isEmpty && !right.isEmpty {
                return (left, right)
            }
        }
        let middle = text.index(text.startIndex, offsetBy: text.count / 2)
        let left = String(text[..<middle])
        let right = String(text[middle...])
        return (!left.isEmpty && !right.isEmpty) ? (left, right) : nil
    }

    /// 受控并发执行多个 Map 批次，出现首个错误后不再派发新批次，结果严格保持原顺序。
    static func mapConcurrent(
        count: Int,
        maxConcurrency: Int,
        work: @escaping @Sendable (Int) throws -> String
    ) throws -> [String] {
        guard count > 0 else { return [] }
        if count == 1 || maxConcurrency <= 1 {
            return try (0..<count).map { try work($0) }
        }
        final class ResultBox: @unchecked Sendable {
            private let lock = NSLock()
            var results: [String?]
            var firstError: Error?

            init(count: Int) {
                results = [String?](repeating: nil, count: count)
            }

            var hasError: Bool {
                lock.lock()
                defer { lock.unlock() }
                return firstError != nil
            }

            func store(_ value: String, at index: Int) {
                lock.lock()
                results[index] = value
                lock.unlock()
            }

            func storeError(_ error: Error) {
                lock.lock()
                if firstError == nil { firstError = error }
                lock.unlock()
            }
        }
        let box = ResultBox(count: count)
        let semaphore = DispatchSemaphore(value: max(1, min(maxConcurrency, 2)))
        let group = DispatchGroup()

        for index in 0..<count {
            semaphore.wait()
            if box.hasError {
                semaphore.signal()
                break
            }
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer {
                    semaphore.signal()
                    group.leave()
                }
                do {
                    box.store(try work(index), at: index)
                } catch {
                    box.storeError(error)
                }
            }
        }
        group.wait()
        if let firstError = box.firstError { throw firstError }
        return box.results.compactMap { $0 }
    }
}
