import Darwin
import Foundation

/// 单次模型调用台账记录（`requests/<id>.json`），保存任务类型、输入输出、token 用量与费用估算。
public struct ModelRequest: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var startedAt: Date
    public var finishedAt: Date?
    public var model: String
    public var endpoint: String
    public var task: String
    public var sources: [String]
    public var status: String
    public var system: String
    public var input: String
    public var output: String?
    public var error: String?
    public var finishReason: String?
    public var usage: DeepSeekClient.Usage?
    public var pricing: ModelPricing?
    public var estimatedCost: Double?
    public var budgetEstimate: Double? = nil
    public var costSource: String? = nil
    public var costCurrency: String? = nil
    public var comparisonOf: String? = nil
    public var fallbackOf: String? = nil
    public var retryOf: String? = nil
    public var outputTokenBudget: Int? = nil
    public var worker: CollectorProcessIdentity? = nil
    public var durationSeconds: Double? = nil
    public var redactedCount: Int? = nil

    public func save(root: URL) throws {
        try save(root: root, beforeWrite: {})
    }

    func save(root: URL, beforeWrite: () throws -> Void) throws {
        let dir = Self.ledgerDirectory(root: root)
        let encoder = EventStreamJSON.makeEncoder(preservingSubseconds: true)
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(self)
        try Self.withLedgerLock(root: root) {
            try beforeWrite()
            try FileManager.default.createDirectory(
                at: dir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try data.write(to: dir.appendingPathComponent(id + ".json"), options: .atomic)
        }
    }

    static func ledgerDirectory(root: URL) -> URL {
        root.appendingPathComponent("requests")
    }

    static func withLedgerLock<T>(root: URL, _ operation: () throws -> T) throws -> T {
        let url = GenerationLock.lockURL("request-ledger", root: root)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        // 台账 JSON 通过原子替换更新，互斥锁必须建立在独立且稳定的锁文件上。
        let fd = open(url.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        while flock(fd, LOCK_EX) != 0 {
            if errno != EINTR { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
        return try operation()
    }

    public static func load(url: URL) throws -> ModelRequest {
        let decoder = EventStreamJSON.makeDecoder(acceptingLegacyNumericDates: true)
        return try decoder.decode(Self.self, from: Data(contentsOf: url))
    }

    public static func label(forTask task: String) -> String {
        switch task {
        case "10min": return "十分钟记忆"
        case "6h": return "六小时汇总"
        case "daily": return "日报"
        case "weekly": return "周报"
        case "narrative-grouping": return "活动归属"
        case "narrative": return "活动整理"
        case "memory-extract": return "长期记忆提炼"
        case "memory-sleep": return "长期记忆整合"
        default: return task
        }
    }

    public var taskLabel: String {
        let label = Self.label(forTask: task)
        if retryOf != nil { return "加长重试 · " + label }
        return fallbackOf != nil ? "降级 · " + label : label
    }

    public var statusLabel: String {
        if status == "running" {
            guard let worker else { return "状态未知" }
            return worker.matchesLiveProcess ? "请求中" : "已中断"
        }
        switch status {
        case "running": return "请求中"
        case "success": return "已返回"
        case "invalid": return "输出格式无效"
        case "deferred": return "休眠中断，等待继续"
        case "empty": return "空输出"
        case "truncated": return "输出截断"
        default: return "失败"
        }
    }

    public var costLabel: String {
        guard let cost = estimatedCost else { return "费用未知" }
        let currency = costCurrency ?? pricing?.currency ?? ""
        let prefix = currency.isEmpty ? "" : "\(currency) "
        let suffix = costSource == "reported" ? " 实报" : ""
        return prefix + String(format: "%.4f", cost) + suffix
    }
}

/// 只缓存列表字段；请求正文按需读取，刷新不会常驻所有输入和输出。
public actor ModelRequestLoader {
    private struct Cached {
        var stamp: FileStamp
        var record: ModelRequest
    }

    // 列表解码跳过 system / input / output 大字符串，避免首次加载上万条请求时造成数百 MB 分配。
    private struct SummaryRecord: Decodable {
        var id: String
        var startedAt: Date
        var finishedAt: Date?
        var model: String
        var endpoint: String
        var task: String
        var sources: [String]
        var status: String
        var error: String?
        var finishReason: String?
        var usage: DeepSeekClient.Usage?
        var pricing: ModelPricing?
        var estimatedCost: Double?
        var costSource: String?
        var costCurrency: String?
        var comparisonOf: String?
        var fallbackOf: String?
        var retryOf: String?
        var outputTokenBudget: Int?
        var worker: CollectorProcessIdentity?
        var durationSeconds: Double?
        var redactedCount: Int?

        func toModelRequest() -> ModelRequest {
            ModelRequest(
                id: id,
                startedAt: startedAt,
                finishedAt: finishedAt,
                model: model,
                endpoint: endpoint,
                task: task,
                sources: sources,
                status: status,
                system: "",
                input: "",
                output: nil,
                error: error,
                finishReason: finishReason,
                usage: usage,
                pricing: pricing,
                estimatedCost: estimatedCost,
                costSource: costSource,
                costCurrency: costCurrency,
                comparisonOf: comparisonOf,
                fallbackOf: fallbackOf,
                retryOf: retryOf,
                outputTokenBudget: outputTokenBudget,
                worker: worker,
                durationSeconds: durationSeconds,
                redactedCount: redactedCount
            )
        }
    }

    private var cached: [URL: Cached] = [:]

    public init() {}

    public func load(root: URL) -> [ModelRequest] {
        let directory = ModelRequest.ledgerDirectory(root: root)
        let files = ((try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil
        )) ?? []).filter { $0.pathExtension == "json" }
        let live = Set(files)
        cached = cached.filter { live.contains($0.key) }
        let decoder = EventStreamJSON.makeDecoder(acceptingLegacyNumericDates: true)
        for file in files {
            guard let stamp = FileStamp(file) else { continue }
            if let old = cached[file], old.stamp == stamp { continue }
            guard let data = try? Data(contentsOf: file),
                  let summary = try? decoder.decode(SummaryRecord.self, from: data) else {
                cached[file] = nil
                continue
            }
            cached[file] = Cached(stamp: stamp, record: summary.toModelRequest())
        }
        return cached.values.map(\.record).sorted { $0.startedAt > $1.startedAt }
    }
}
