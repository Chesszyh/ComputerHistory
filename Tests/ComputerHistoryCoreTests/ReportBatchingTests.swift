import Foundation
import XCTest
@testable import ComputerHistoryCore

final class ReportBatchingTests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cuh-report-batch-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func testNaturalChunkingPreservesSectionsAndSplitsOversizedUnicodeSafely() {
        let section1 = "### 09:00 – 09:10\n" + String(repeating: "写作草稿。", count: 40)
        let section2 = "### 09:10 – 09:20\n" + String(repeating: "阅读文档。", count: 40)
        let section3 = "### 09:20 – 09:30\n" + String(repeating: "代码评审。", count: 40)
        let combined = [section1, section2, section3].joined(separator: "\n\n")
        let chunks = ReportBatching.naturalChunks(combined, kind: .daily, limit: 300)
        XCTAssertGreaterThanOrEqual(chunks.count, 2)
        XCTAssertTrue(chunks[0].contains("### 09:00 – 09:10"))
        XCTAssertTrue(chunks[0].hasSuffix("写作草稿。"))

        let emojiBlock = String(repeating: "👩🏽‍💻", count: 500)
        let emojiChunks = ReportBatching.naturalChunks(emojiBlock, kind: .daily, limit: 120)
        XCTAssertGreaterThan(emojiChunks.count, 1)
        XCTAssertEqual(emojiChunks.joined().replacingOccurrences(of: "\n", with: ""), emojiBlock)
    }

    func testContextWindowAvoidsEarlyBatchingAndReactiveSplitHandlesContextLimit() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let memDir = root.appendingPathComponent("memories")
        try FileManager.default.createDirectory(at: memDir, withIntermediateDirectories: true)

        // 超过默认 60_000 字符但远小于 200k 上下文窗口换算的字符上限。
        let largeBody = String(repeating: "合成工作记录。", count: 10_000)
        let memFile = memDir.appendingPathComponent("2026-12-20T09-00-00Z-aaaa-10min-memory-summary.md")
        try "---\ntitle: S\ngeneration: model\napplications: []\n---\n## Memory summary\n### 本次活动\n\(largeBody)\n"
            .write(to: memFile, atomically: true, encoding: .utf8)

        let stub = P1StubHTTPServer { body in
            if body.contains("FAIL_CONTEXT_ONCE") {
                return (400, #"{"error":{"message":"maximum context length exceeded"}}"#)
            }
            return (200, "{\"choices\":[{\"message\":{\"content\":\"## 进展与产出\\n完成合成工作。\"},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20,\"total_tokens\":120}}")
        }
        try stub.start()
        defer { stub.stop() }
        let baseURL = URL(string: "http://127.0.0.1:\(stub.port)/v1")!
        let largeWindowClient = DeepSeekClient(
            apiKey: "",
            baseURL: baseURL,
            model: "long-ctx",
            settings: ModelSettings(
                baseURL: baseURL,
                model: "long-ctx",
                requiresAPIKey: false,
                outputTokenBudget: 8_192,
                contextWindowTokens: 200_000
            )
        )
        let day = try ReportPeriod.parseDay("2026-12-20")
        let period = ReportPeriod(kind: .daily, date: day)
        let report = try ReportGenerator(root: root, client: largeWindowClient)
            .generate(period: period, now: day.addingTimeInterval(90_000))
        XCTAssertEqual(stub.requestCount, 1)
        XCTAssertEqual(report.generationStats?.batchCount, 1)
        XCTAssertEqual(report.generationStats?.requestCount, 1)
        XCTAssertEqual(report.generationStats?.totalTokens, 120)

        // 验证上下文超限时自动触发反应式二分拆分与合并（使用两份独立记忆文件避免嵌套 ### 标题被截断）。
        let memFile2 = memDir.appendingPathComponent("2026-12-20T09-10-00Z-bbbb-10min-memory-summary.md")
        try ("---\ntitle: S1\ngeneration: model\napplications: []\n---\n## Memory summary\n### 本次活动\nPART_ALPHA "
            + String(repeating: "甲", count: 1_500) + "\n")
            .write(to: memFile, atomically: true, encoding: .utf8)
        try ("---\ntitle: S2\ngeneration: model\napplications: []\n---\n## Memory summary\n### 本次活动\nPART_BETA "
            + String(repeating: "乙", count: 1_500) + "\n")
            .write(to: memFile2, atomically: true, encoding: .utf8)
        let splitStub = P1StubHTTPServer { body in
            if body.contains("PART_ALPHA") && body.contains("PART_BETA") {
                return (400, #"{"error":{"code":"context_length_exceeded","message":"exceeds the context window of this model"}}"#)
            }
            return (200, "{\"choices\":[{\"message\":{\"content\":\"## 进展与产出\\n完成合成工作。\"},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20,\"total_tokens\":120}}")
        }
        try splitStub.start()
        defer { splitStub.stop() }
        let splitURL = URL(string: "http://127.0.0.1:\(splitStub.port)/v1")!
        let splitClient = DeepSeekClient(
            apiKey: "",
            baseURL: splitURL,
            model: "long-ctx",
            settings: ModelSettings(
                baseURL: splitURL,
                model: "long-ctx",
                requiresAPIKey: false,
                outputTokenBudget: 8_192,
                contextWindowTokens: 200_000
            )
        )
        let splitReport = try ReportGenerator(root: root, client: splitClient)
            .generate(period: period, now: day.addingTimeInterval(90_000), overwrite: true)
        XCTAssertGreaterThanOrEqual(splitStub.requestCount, 4)
        XCTAssertTrue(splitReport.body.contains("完成合成工作"))
    }

    func testMapAndReduceContentHashCacheSurvivesPreviewToFinalAndPrefixInsert() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let memDir = root.appendingPathComponent("memories")
        try FileManager.default.createDirectory(at: memDir, withIntermediateDirectories: true)

        let chunkText = String(repeating: "稳定的自然活动记录段落内容。", count: 3_000)
        let mem1 = memDir.appendingPathComponent("2026-12-21T09-00-00Z-1111-10min-memory-summary.md")
        let mem2 = memDir.appendingPathComponent("2026-12-21T10-00-00Z-2222-10min-memory-summary.md")
        try "---\ntitle: M1\ngeneration: model\napplications: []\n---\n## Memory summary\n### 本次活动\n\(chunkText)\n"
            .write(to: mem1, atomically: true, encoding: .utf8)
        try "---\ntitle: M2\ngeneration: model\napplications: []\n---\n## Memory summary\n### 本次活动\n\(chunkText)\n"
            .write(to: mem2, atomically: true, encoding: .utf8)

        let stub = P1StubHTTPServer { _ in
            return (200, "{\"choices\":[{\"message\":{\"content\":\"## 进展与产出\\n分批摘要结果。\"},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":50,\"completion_tokens\":10,\"total_tokens\":60}}")
        }
        try stub.start()
        defer { stub.stop() }
        let baseURL = URL(string: "http://127.0.0.1:\(stub.port)/v1")!
        let client = DeepSeekClient(
            apiKey: "",
            baseURL: baseURL,
            model: "m",
            settings: ModelSettings(baseURL: baseURL, model: "m", requiresAPIKey: false)
        )
        let day = try ReportPeriod.parseDay("2026-12-21")
        let period = ReportPeriod(kind: .daily, date: day)
        // 先以预览模式生成多批报告：2 次 Map + 1 次 Reduce = 3 次请求。
        let preview = try ReportGenerator(root: root, client: client)
            .generate(period: period, now: day.addingTimeInterval(43_200))
        XCTAssertTrue(preview.preview)
        XCTAssertEqual(preview.generationStats?.batchCount, 2)
        XCTAssertEqual(stub.requestCount, 3)

        // 切换为正式报告（preview: false）：两批 Map 缓存应 100% 命中，仅重跑 1 次 Reduce。
        stub.reset()
        let final = try ReportGenerator(root: root, client: client)
            .generate(period: period, now: day.addingTimeInterval(90_000))
        XCTAssertFalse(final.preview)
        XCTAssertEqual(final.generationStats?.cacheHits, 2)
        XCTAssertEqual(stub.requestCount, 1)

        // 重跑同一正式报告（overwrite: true 后再普通生成不适用，这里模拟删除报告文件保留 work 缓存）：
        try FileManager.default.removeItem(at: ActivityReport.url(root: root, period: period))
        stub.reset()
        let reused = try ReportGenerator(root: root, client: client)
            .generate(period: period, now: day.addingTimeInterval(90_000))
        XCTAssertEqual(stub.requestCount, 0)
        XCTAssertEqual(reused.generationStats?.cacheHits, 3)
    }
}

final class P1StubHTTPServer: @unchecked Sendable {
    private var listenFD: Int32 = -1
    private var thread: Thread?
    private let lock = NSLock()
    private var stopped = false
    private(set) var port: UInt16 = 0
    private var count = 0
    private let handler: @Sendable (String) -> (Int, String)

    var requestCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    init(handler: @escaping @Sendable (String) -> (Int, String)) {
        self.handler = handler
    }

    func reset() {
        lock.lock()
        count = 0
        lock.unlock()
    }

    func start() throws {
        listenFD = socket(AF_INET, SOCK_STREAM, 0)
        precondition(listenFD >= 0)
        var reuse: Int32 = 1
        setsockopt(listenFD, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let boundResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listenFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        precondition(boundResult == 0)
        precondition(listen(listenFD, 16) == 0)
        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                _ = getsockname(listenFD, $0, &len)
            }
        }
        port = UInt16(bigEndian: bound.sin_port)
        let worker = Thread { [weak self] in self?.serve() }
        thread = worker
        worker.start()
    }

    func stop() {
        lock.lock()
        stopped = true
        let fd = listenFD
        listenFD = -1
        lock.unlock()
        if fd >= 0 { close(fd) }
    }

    private func serve() {
        while true {
            let clientFD = accept(listenFD, nil, nil)
            if clientFD < 0 { break }
            DispatchQueue.global().async { [weak self] in
                self?.handleClient(clientFD)
            }
        }
    }

    private func handleClient(_ clientFD: Int32) {
        defer { close(clientFD) }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        var expectedTotal: Int?
        while true {
            let n = recv(clientFD, &buffer, buffer.count, 0)
            if n <= 0 { break }
            data.append(buffer, count: n)
            if expectedTotal == nil, let range = data.range(of: Data("\r\n\r\n".utf8)) {
                let header = String(data: data[..<range.lowerBound], encoding: .utf8) ?? ""
                let length = header.split(separator: "\r\n").compactMap { line -> Int? in
                    guard line.lowercased().hasPrefix("content-length:") else { return nil }
                    return Int(line.split(separator: ":", maxSplits: 1)[1].trimmingCharacters(in: .whitespaces))
                }.first ?? 0
                expectedTotal = range.upperBound + length
            }
            if let expectedTotal, data.count >= expectedTotal { break }
        }
        let body = data.range(of: Data("\r\n\r\n".utf8)).map {
            String(data: data[$0.upperBound...], encoding: .utf8) ?? ""
        } ?? ""
        lock.lock()
        count += 1
        lock.unlock()
        let (status, payload) = handler(body)
        let reason = status == 200 ? "OK" : "Bad Request"
        let response = "HTTP/1.1 \(status) \(reason)\r\nContent-Type: application/json\r\n"
            + "Content-Length: \(payload.utf8.count)\r\nConnection: close\r\n\r\n\(payload)"
        _ = response.withCString { ptr in
            send(clientFD, ptr, strlen(ptr), 0)
        }
    }
}
