import Foundation
import XCTest
@testable import ComputerHistoryCore

final class LocalTimezoneSegmentsTests: XCTestCase {
    func testSegmentClockSupportsUTCLocalOffsetsUUIDAndDSTFallback() throws {
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let utcID = SegmentClock.segmentID(for: base, mode: .utc)
        XCTAssertEqual(utcID.count, 20)
        XCTAssertTrue(utcID.hasSuffix("Z"))
        XCTAssertEqual(SegmentClock.date(fromSegmentID: utcID), base)

        let shanghai = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        let shanghaiID = SegmentClock.segmentID(for: base, mode: .local, timeZone: shanghai)
        XCTAssertEqual(shanghaiID.count, 24)
        XCTAssertTrue(shanghaiID.hasSuffix("+0800"))
        XCTAssertEqual(SegmentClock.date(fromSegmentID: shanghaiID), base)

        let kolkata = try XCTUnwrap(TimeZone(identifier: "Asia/Kolkata"))
        let kolkataID = SegmentClock.segmentID(for: base, mode: .local, timeZone: kolkata)
        XCTAssertTrue(kolkataID.hasSuffix("+0530"))
        XCTAssertEqual(SegmentClock.date(fromSegmentID: kolkataID), base)

        let restartedID = shanghaiID + "_" + UUID().uuidString
        XCTAssertEqual(SegmentClock.date(fromSegmentID: restartedID), base)
        XCTAssertNil(SegmentClock.date(fromSegmentID: "2026-02-30T10-00-00+0800"))
        XCTAssertNil(SegmentClock.date(fromSegmentID: "2026-12-28T10-00-00+1599"))
        XCTAssertNil(SegmentClock.date(fromSegmentID: shanghaiID + "_not-a-uuid"))

        // 夏令时回拨歧义小时：America/New_York 2026-11-01 01:30 出现 -0400 与 -0500 两次。
        let ny = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let firstInstant = try XCTUnwrap(DateFormatting.parseISO8601("2026-11-01T05:30:00Z"))
        let secondInstant = firstInstant.addingTimeInterval(3600)
        let firstID = SegmentClock.segmentID(for: firstInstant, mode: .local, timeZone: ny)
        let secondID = SegmentClock.segmentID(for: secondInstant, mode: .local, timeZone: ny)
        XCTAssertEqual(firstID, "2026-11-01T01-30-00-0400")
        XCTAssertEqual(secondID, "2026-11-01T01-30-00-0500")
        XCTAssertEqual(SegmentClock.date(fromSegmentID: firstID), firstInstant)
        XCTAssertEqual(SegmentClock.date(fromSegmentID: secondID), secondInstant)
    }

    func testMixedUTCAndLocalSegmentsAcrossReadersAndPythonSkill() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }

        let shanghai = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        let ny = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let t0 = try XCTUnwrap(DateFormatting.parseISO8601("2026-11-01T05:30:00Z"))
        let t1 = t0.addingTimeInterval(600)
        let t2 = t0.addingTimeInterval(3600)

        let specs: [(Date, CollectorConfig.SegmentDirectoryTimeZone, TimeZone, String)] = [
            (t0, .local, ny, "DST-first"),
            (t1, .utc, TimeZone(secondsFromGMT: 0)!, "UTC-middle"),
            (t2, .local, shanghai, "Shanghai-last"),
        ]

        let memories = root.appendingPathComponent("memories")
        try FileManager.default.createDirectory(at: memories, withIntermediateDirectories: true)
        var ids: [String] = []
        for (index, spec) in specs.enumerated() {
            let writer = try SegmentWriter(
                rootDirectoryURL: root,
                start: spec.0,
                directoryTimeZone: spec.1,
                timeZone: spec.2
            )
            let record = EventStreamRecord(
                id: index + 1,
                timestamp: spec.0.addingTimeInterval(10),
                kind: .windowChanged,
                app: .init(name: "Notes", processIdentifier: 500, bundleIdentifier: "test.notes"),
                window: .init(title: spec.3, windowID: 1)
            )
            try writer.append(record)
            try writer.close(endedAt: spec.0.addingTimeInterval(120), endReason: .stopped)
            ids.append(writer.segmentID)

            let memFile = memories.appendingPathComponent(MemoryWriter.fileName(segmentID: writer.segmentID))
            let content = """
            ---
            title: \(spec.3)
            description: 混合时区测试
            applications: [Notes]
            ---

            ## Memory summary
            记录 \(spec.3)

            ## Citations
            - \(writer.eventsURL.path)
            """
            try Data(content.utf8).write(to: memFile)
        }

        XCTAssertTrue(ids[0].hasSuffix("-0400"))
        XCTAssertTrue(ids[1].hasSuffix("Z"))
        XCTAssertTrue(ids[2].hasSuffix("+0800"))

        // 验证 MemoryIndex 按真实瞬间而非字符串前缀过滤。
        let middleOnly = MemoryIndex.load(from: memories, startedIn: t1..<t1.addingTimeInterval(300))
        XCTAssertEqual(middleOnly.entries.map(\.title), ["UTC-middle"])
        let allMemories = MemoryIndex.load(from: memories)
        XCTAssertEqual(allMemories.entries.map(\.title), ["Shanghai-last", "UTC-middle", "DST-first"])
        XCTAssertEqual(allMemories.entries.first?.sourceSegmentID, ids[2])

        // 验证 MemoryGenerator 按真实时间排序。
        let generator = MemoryGenerator(rootDirectory: root, memoriesDirectory: memories)
        XCTAssertEqual(generator.orderedSegments().map(\.segmentID), ids)

        // 验证 TraySnapshotLoader 的 recentSince 不受混合前缀字典序影响。
        let loader = TraySnapshotLoader()
        let recent = await loader.load(root: root, timeZone: shanghai, recentSince: t2)
        XCTAssertEqual(recent.status.data.segmentCount, 3)
        let recentTitles = recent.groups.flatMap(\.items).map(\.title)
        XCTAssertEqual(recentTitles, ["Shanghai-last"])

        // 验证 BehaviorRollup 与 SearchIndex 可读取混合目录。
        var rollup = BehaviorRollup(root: root)
        let rollupResult = try rollup.append(now: t2.addingTimeInterval(600))
        XCTAssertEqual(rollupResult.sealedSegmentsAppended, 3)

        _ = try SearchIndex.sync(root: root)
        let hits = try SearchIndex.search(root: root, query: .init(terms: ["Shanghai-last"]))
        XCTAssertEqual(hits.count, 1)

        // 验证 DiagnosticEntry 分钟时间戳默认 UTC，启用本地时区后带偏移。
        let utcStamp = DiagnosticEntry.minuteStamp(from: t0)
        XCTAssertEqual(utcStamp, "2026-11-01T05:30Z")
        let localStamp = DiagnosticEntry.minuteStamp(from: t0, timeZone: shanghai)
        XCTAssertEqual(localStamp, "2026-11-01T13:30+08:00")

        // 验证 Python recall 脚本按真实时间顺序返回混合段。
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let script = repoRoot.appendingPathComponent("skills/computerhistory-recall/scripts/query_history.py")
        let process = Process()
        let stdout = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [
            script.path, "--root", root.path,
            "--source", "events", "--app", "Notes", "--format", "json",
        ]
        process.standardOutput = stdout
        process.standardError = Pipe()
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        let text = String(decoding: stdout.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        XCTAssertTrue(text.contains(ids[0]))
        XCTAssertTrue(text.contains(ids[1]))
        XCTAssertTrue(text.contains(ids[2]))

        // 验证 SegmentPruner 与 HistoryClearer 正确处理混合目录。
        let prunerReport = SegmentPruner.prune(
            rootDirectory: root,
            retention: .init(maxTotalBytes: 0, maxAgeDays: 1, unsummarizedMaxAgeDays: 0),
            now: t1.addingTimeInterval(86_400 + 300),
            activeSegmentID: ""
        )
        XCTAssertEqual(prunerReport.removedSegments, 2)
        let cleared = HistoryClearer.clear(root: root, scope: .all, now: t2.addingTimeInterval(90_000))
        XCTAssertEqual(cleared.segmentsRemoved, 1)
    }

    func testConfigValidationForSegmentDirectoryTimeZone() throws {
        let missing = try CollectorConfig.decode(from: Data("{}".utf8))
        XCTAssertEqual(missing.segmentDirectoryTimeZone, .utc)
        let local = try CollectorConfig.decode(from: Data("{\"segmentDirectoryTimeZone\":\"local\"}".utf8))
        XCTAssertEqual(local.segmentDirectoryTimeZone, .local)
        XCTAssertThrowsError(try CollectorConfig.decode(from: Data("{\"segmentDirectoryTimeZone\":\"mars\"}".utf8)))
    }
}
