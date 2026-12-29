import Foundation
import XCTest
@testable import ComputerHistoryCore

final class OutboundPrivacyAndBackupClearTests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cuh-outbound-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func testSummarySettingsFourLevelsRoundTripAndDefault() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let defaults = try SummarySettings.load(root: root)
        XCTAssertEqual(defaults.outboundPrivacyLevel, .redactedFull)
        XCTAssertEqual(SummarySettings.OutboundPrivacyLevel.allCases.count, 4)

        var updated = defaults
        updated.outboundPrivacyLevel = .unredactedFull
        try updated.save(root: root)
        let loaded = try SummarySettings.load(root: root)
        XCTAssertEqual(loaded.outboundPrivacyLevel, .unredactedFull)
        XCTAssertTrue(loaded.outboundPrivacyLevel.explanation.contains("高风险"))
    }

    func testDeepSeekClientEnforcesLocalOnlyAndRedactionLevels() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let secret = "sk-proj-synthetic1234567890abcdefghijklmnop"
        // 即使本地 config.json 关闭了采集脱敏，redacted_full 仍必须强制执行外发脱敏。
        var cfg = CollectorConfig()
        cfg.redaction.enabled = false
        cfg.redaction.customRules = ["SECRET_TOKEN_[0-9]+"]
        try cfg.jsonData().write(to: CollectorConfig.fileURL(rootDirectory: root), options: .atomic)

        var summary = SummarySettings()
        summary.outboundPrivacyLevel = .localOnly
        try summary.save(root: root)

        let localClient = DeepSeekClient(
            apiKey: "",
            baseURL: URL(string: "http://127.0.0.1:9/v1")!,
            model: "synthetic",
            settings: ModelSettings(
                baseURL: URL(string: "http://127.0.0.1:9/v1")!,
                model: "synthetic",
                requiresAPIKey: false
            )
        )
        XCTAssertThrowsError(
            try localClient.complete(system: "sys", user: secret, recordingAt: root, task: "10min")
        ) { error in
            guard case DeepSeekClient.ClientError.localOnlyDisabled = error else {
                return XCTFail("预期 localOnlyDisabled，实际为 \(error)")
            }
        }

        // 启动本地回环桩服务器核验实际发出的载荷。
        let capture = LoopbackCaptureServer()
        try capture.start()
        defer { capture.stop() }
        let baseURL = URL(string: "http://127.0.0.1:\(capture.port)/v1")!
        let client = DeepSeekClient(
            apiKey: "",
            baseURL: baseURL,
            model: "synthetic",
            settings: ModelSettings(baseURL: baseURL, model: "synthetic", requiresAPIKey: false)
        )

        summary.outboundPrivacyLevel = .metadataOnly
        try summary.save(root: root)
        for task in ["daily", "weekly", "narrative", "10min"] {
            XCTAssertThrowsError(try client.complete(system: "sys", user: secret, recordingAt: root, task: task))
        }
        XCTAssertNil(capture.lastBody)
        summary.outboundPrivacyLevel = .redactedFull
        try summary.save(root: root)
        _ = try client.complete(
            system: "sys",
            user: "key=\(secret) custom=SECRET_TOKEN_99",
            recordingAt: root,
            task: "10min"
        )
        let redactedBody = try XCTUnwrap(capture.lastBody)
        XCTAssertFalse(redactedBody.contains(secret))
        XCTAssertFalse(redactedBody.contains("SECRET_TOKEN_99"))

        summary.outboundPrivacyLevel = .unredactedFull
        try summary.save(root: root)
        _ = try client.complete(
            system: "sys",
            user: "key=\(secret) custom=SECRET_TOKEN_99",
            recordingAt: root,
            task: "10min"
        )
        let unredactedBody = try XCTUnwrap(capture.lastBody)
        XCTAssertTrue(unredactedBody.contains(secret))
        XCTAssertTrue(unredactedBody.contains("SECRET_TOKEN_99"))

        let records = try FileManager.default.contentsOfDirectory(
            at: ModelRequest.ledgerDirectory(root: root),
            includingPropertiesForKeys: nil
        )
        .filter { $0.pathExtension == "json" }
        .map { try ModelRequest.load(url: $0) }
        XCTAssertEqual(records.count, 2)
        XCTAssertTrue(records.contains { ($0.redactedCount ?? 0) > 0 })
        XCTAssertTrue(records.contains { $0.redactedCount == nil && $0.input.contains(secret) })
    }

    func testConcurrentRequestsReserveLastSlot() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let capture = LoopbackCaptureServer()
        try capture.start()
        defer { capture.stop() }
        let url = URL(string: "http://127.0.0.1:\(capture.port)/v1")!
        let settings = ModelSettings(baseURL: url, model: "fixture", requiresAPIKey: false, dailyRequestLimit: 1)
        let client = DeepSeekClient(apiKey: "", baseURL: url, model: "fixture", settings: settings)
        DispatchQueue.concurrentPerform(iterations: 2) { _ in
            do {
                _ = try client.complete(system: "sys", user: "fixture", recordingAt: root, task: "daily")
            } catch DeepSeekClient.ClientError.budgetExceeded {} catch { XCTFail(String(describing: error)) }
        }
        XCTAssertEqual(capture.requestCount, 1)
        XCTAssertEqual(try ModelBudgetIndex.snapshot(root: root, currency: nil, at: Date()).dailyRequests, 1)
    }

    func testSandboxedAgentRespectsLocalOnlyAndUnredactedFull() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let seg = root.appendingPathComponent("segments/s1")
        let mem = root.appendingPathComponent("memories")
        try FileManager.default.createDirectory(at: seg, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: mem, withIntermediateDirectories: true)

        let echoArgs = root.appendingPathComponent("echo-agent.sh")
        let script = """
        #!/bin/sh
        /bin/dd if=/dev/zero bs=1024 count=512 >&2
        printf '%s\\n' "### Relevant prior context"
        printf '%s\\n' "无。"
        printf '%s\\n' "### Important non-obvious context about the user"
        printf '%s\\n' "- 无。"
        printf '%s\\n' "### 本次活动"
        printf '%s\\n' "$*"
        """
        try script.write(to: echoArgs, atomically: true, encoding: .utf8)
        chmod(echoArgs.path, 0o755)

        let summarizer = SandboxedAgentSummarizer(
            backend: .codex,
            timeoutSeconds: 5,
            executableOverride: echoArgs,
            useSandboxExec: false,
            canGenerate: { true }
        )

        var settings = SummarySettings()
        settings.outboundPrivacyLevel = .localOnly
        try settings.save(root: root)
        XCTAssertThrowsError(
            try summarizer.summarize(
                prompt: "hello",
                segmentDirectory: seg,
                memoriesDirectory: mem,
                recordingRoot: root,
                segmentID: "s1"
            )
        ) { error in
            XCTAssertEqual(error as? SandboxedAgentSummarizer.SummarizerError, .disabledByLocalOnly)
        }

        let secret = "sk-proj-synthetic1234567890abcdefghijklmnop"
        settings.outboundPrivacyLevel = .unredactedFull
        try settings.save(root: root)
        let result = try summarizer.summarize(
            prompt: "token=\(secret)",
            segmentDirectory: seg,
            memoriesDirectory: mem,
            recordingRoot: root,
            segmentID: "s1"
        )
        XCTAssertTrue(result.markdown.contains(secret))
    }

    func testHistoryClearWarnsOnConfiguredBackupAndRemovesWeeklyExport() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        try BackupSettings(repository: "example/private-backup", enabled: true).save(root: root)

        let weeklyReportDir = root.appendingPathComponent("reports/weekly")
        let weeklyExportDir = root.appendingPathComponent("exports/weekly")
        let dailyReportDir = root.appendingPathComponent("reports/daily")
        for dir in [weeklyReportDir, weeklyExportDir, dailyReportDir] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        try "{}".write(to: weeklyReportDir.appendingPathComponent("2026-12-21.json"), atomically: true, encoding: .utf8)
        let weeklyExport = weeklyExportDir.appendingPathComponent("2026-12-21.md")
        try "# weekly".write(to: weeklyExport, atomically: true, encoding: .utf8)
        try "{}".write(to: dailyReportDir.appendingPathComponent("2026-12-28.json"), atomically: true, encoding: .utf8)

        let memDir = root.appendingPathComponent("memories")
        try FileManager.default.createDirectory(at: memDir, withIntermediateDirectories: true)
        let now = Date(timeIntervalSince1970: 1_798_444_800)
        let memFile = memDir.appendingPathComponent("2026-12-28T07-55-00Z-abcd-10min-memory-summary.md")
        try "---\ntitle: t\ngeneration: model\napplications: []\n---\nbody\n".write(
            to: memFile,
            atomically: true,
            encoding: .utf8
        )

        let currentExport = weeklyExportDir.appendingPathComponent("2026-12-28.md")
        let work = root.appendingPathComponent("reports/work")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let adjacentCache = work.appendingPathComponent("weekly-2026-12-21-map-abc.json")
        let currentCache = work.appendingPathComponent("weekly-2026-12-28-reduce-abc.json")
        for url in [currentExport, adjacentCache, currentCache] {
            try Data("synthetic".utf8).write(to: url)
        }
        let report = HistoryClearer.clear(root: root, scope: .lastTenMinutes, now: now, timeZone: .gmt)
        let warning = try XCTUnwrap(report.remoteBackupWarning)
        XCTAssertTrue(warning.contains("example/private-backup"))
        XCTAssertTrue(warning.contains("backup --prune-removed"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: weeklyExport.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: currentExport.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: adjacentCache.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: currentCache.path))
    }
}

private final class LoopbackCaptureServer: @unchecked Sendable {
    private var listenFD: Int32 = -1
    private var thread: Thread?
    private let lock = NSLock()
    private var stopped = false
    private(set) var port: UInt16 = 0
    private var received = 0
    var requestCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return received
    }
    private var bodyStorage: String?

    var lastBody: String? {
        lock.lock()
        defer { lock.unlock() }
        return bodyStorage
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
        let bindResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listenFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        precondition(bindResult == 0)
        precondition(listen(listenFD, 8) == 0)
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
            defer { close(clientFD) }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            var expectedTotal: Int?
            while true {
                let count = recv(clientFD, &buffer, buffer.count, 0)
                if count <= 0 { break }
                data.append(buffer, count: count)
                if expectedTotal == nil, let range = data.range(of: Data("\r\n\r\n".utf8)) {
                    let header = String(data: data[..<range.lowerBound], encoding: .utf8) ?? ""
                    let contentLength = header.split(separator: "\r\n").compactMap { line -> Int? in
                        let lower = line.lowercased()
                        guard lower.hasPrefix("content-length:") else { return nil }
                        return Int(line.split(separator: ":", maxSplits: 1)[1].trimmingCharacters(in: .whitespaces))
                    }.first ?? 0
                    expectedTotal = range.upperBound + contentLength
                }
                if let expectedTotal, data.count >= expectedTotal { break }
            }
            if let range = data.range(of: Data("\r\n\r\n".utf8)) {
                let text = String(data: data[range.upperBound...], encoding: .utf8)
                lock.lock()
                received += 1
                bodyStorage = text
                lock.unlock()
            }
            let body = #"{"choices":[{"message":{"content":"ok"},"finish_reason":"stop"}],"usage":{"prompt_tokens":10,"completion_tokens":2,"total_tokens":12}}"#
            let response = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
            _ = response.withCString { ptr in
                send(clientFD, ptr, strlen(ptr), 0)
            }
            lock.lock()
            let done = stopped
            lock.unlock()
            if done { break }
        }
    }
}
