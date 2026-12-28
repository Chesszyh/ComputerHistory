import Foundation
import XCTest
@testable import ComputerHistoryCore

final class ArchiveCompressionTests: XCTestCase {
    private func makeSegment(
        root: URL,
        startedAt: Date,
        eventCount: Int,
        compression: CollectorConfig.ArchiveCompression?
    ) throws -> String {
        let writer = try SegmentWriter(rootDirectoryURL: root, start: startedAt)
        for index in 1...eventCount {
            let record = EventStreamRecord(
                id: index,
                timestamp: startedAt.addingTimeInterval(Double(index)),
                kind: .windowChanged,
                app: .init(name: "Editor", processIdentifier: 100, bundleIdentifier: "test.editor"),
                window: .init(title: "Document-\(index)", windowID: 1),
                ax: .init(mode: .fullTree, text: String(repeating: "0 AXStaticText Value: repeated-payload-\(index)\n", count: 8))
            )
            try writer.append(record)
        }
        try writer.close(endedAt: startedAt.addingTimeInterval(Double(eventCount + 1)), endReason: .stopped)
        if let compression {
            try EventArchive.archive(directory: writer.directoryURL, compression: compression)
        }
        return writer.segmentID
    }

    func testXZRoundTripMagicBytesEarlyReadAndCompressionSize() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let start = SegmentClock.alignedStart(for: Date(timeIntervalSince1970: 1_800_000_000))
        let plainID = try makeSegment(root: root, startedAt: start, eventCount: 40, compression: nil)
        let plainSize = try FileManager.default.attributesOfItem(
            atPath: root.appendingPathComponent("segments/\(plainID)/events.jsonl").path
        )[.size] as? Int ?? 0

        let xzID = try makeSegment(root: root, startedAt: start.addingTimeInterval(600), eventCount: 40, compression: .xz)
        let xzDir = root.appendingPathComponent("segments/\(xzID)")
        let xzURL = xzDir.appendingPathComponent("events.jsonl.xz")
        XCTAssertTrue(FileManager.default.fileExists(atPath: xzURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: xzDir.appendingPathComponent("events.jsonl").path))
        XCTAssertEqual(EventArchive.eventsURL(in: xzDir).lastPathComponent, "events.jsonl.xz")

        let raw = try Data(contentsOf: xzURL)
        // 标准 XZ 文件魔数：FD 37 7A 58 5A 00。
        XCTAssertEqual(Array(raw.prefix(6)), [0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00])
        XCTAssertLessThan(raw.count, plainSize)

        let events = try EventArchive.readEvents(at: xzURL)
        XCTAssertEqual(events.count, 40)
        XCTAssertEqual(events.first?.window?.title, "Document-1")
        XCTAssertEqual(events.last?.window?.title, "Document-40")

        // 提前关闭读端（consumesEntireFile == false）不得触发 SIGPIPE 或死锁。
        let first = try EventArchive.firstEvent(at: xzURL)
        XCTAssertEqual(first?.id, 1)
    }

    func testMixedFormatsAcrossReadersRollupHistoryClearerAndPythonSkill() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let start = SegmentClock.alignedStart(for: Date(timeIntervalSince1970: 1_800_000_000))
        let plainID = try makeSegment(root: root, startedAt: start, eventCount: 5, compression: nil)
        let gzID = try makeSegment(root: root, startedAt: start.addingTimeInterval(600), eventCount: 6, compression: .gzip)
        let xzID = try makeSegment(root: root, startedAt: start.addingTimeInterval(1200), eventCount: 7, compression: .xz)

        let status = CollectorStatus.read(root: root)
        XCTAssertEqual(status.data.segmentCount, 3)
        XCTAssertEqual(status.data.eventCount, 18)

        // 写入引用 xz 段事件的记忆文件，验证 MemoryIndex.parse 识别 events.jsonl.xz。
        let memories = root.appendingPathComponent("memories")
        try FileManager.default.createDirectory(at: memories, withIntermediateDirectories: true)
        let memoryFile = memories.appendingPathComponent(MemoryWriter.fileName(segmentID: xzID))
        let xzEventsPath = root.appendingPathComponent("segments/\(xzID)/events.jsonl.xz").path
        let memoryText = """
        ---
        title: XZ 测试
        description: 验证 xz 引用解析
        applications: [Editor]
        ---

        ## Memory summary
        内容

        ## Citations
        - \(xzEventsPath)
        """
        try Data(memoryText.utf8).write(to: memoryFile)
        let parsed = try XCTUnwrap(MemoryIndex.parse(fileURL: memoryFile))
        XCTAssertEqual(parsed.sourceSegmentID, xzID)

        let loader = TraySnapshotLoader()
        let snapshot = await loader.load(root: root)
        XCTAssertEqual(snapshot.status.data.eventCount, 18)

        var rollup = BehaviorRollup(root: root)
        let rollupStats = try rollup.append(now: start.addingTimeInterval(3600))
        XCTAssertEqual(rollupStats.sealedSegmentsAppended, 3)

        // Python recall 脚本必须原生通过 stdlib lzma 读取 Swift 产出的 events.jsonl.xz。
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
            "--source", "events", "--query", "Document-7", "--format", "json",
        ]
        process.standardOutput = stdout
        process.standardError = Pipe()
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        let outputData = stdout.fileHandleForReading.readDataToEndOfFile()
        let outputText = String(decoding: outputData, as: UTF8.self)
        XCTAssertTrue(outputText.contains(xzID))

        // HistoryClearer 修剪后应删除旧 .xz 归档文件；全量清除应正常移除全部段。
        _ = HistoryClearer.clear(
            root: root,
            scope: .applicationSession(
                bundleID: "test.editor",
                start: start.addingTimeInterval(1200),
                end: start.addingTimeInterval(1202)
            ),
            now: start.addingTimeInterval(3600)
        )
        let xzDir = root.appendingPathComponent("segments/\(xzID)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: xzDir.appendingPathComponent("events.jsonl.xz").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: xzDir.appendingPathComponent("events.jsonl").path))

        let clearAll = HistoryClearer.clear(root: root, scope: .all, now: start.addingTimeInterval(3600))
        XCTAssertEqual(clearAll.segmentsRemoved, 3)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("segments/\(plainID)").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("segments/\(gzID)").path))
    }

    func testConfigValidationAndArchiveCompletedHonorsConfigWithoutCreatingIt() throws {
        let missingConfig = try CollectorConfig.decode(from: Data("{}".utf8))
        XCTAssertEqual(missingConfig.archiveCompression, .gzip)
        let xzConfig = try CollectorConfig.decode(from: Data("{\"archiveCompression\":\"xz\"}".utf8))
        XCTAssertEqual(xzConfig.archiveCompression, .xz)
        XCTAssertThrowsError(try CollectorConfig.decode(from: Data("{\"archiveCompression\":\"brotli\"}".utf8)))

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let start = SegmentClock.alignedStart(for: Date(timeIntervalSince1970: 1_800_000_000))
        let firstID = try makeSegment(root: root, startedAt: start, eventCount: 3, compression: nil)
        try EventArchive.archiveCompleted(root: root)
        XCTAssertFalse(FileManager.default.fileExists(atPath: CollectorConfig.fileURL(rootDirectory: root).path))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: root.appendingPathComponent("segments/\(firstID)/events.jsonl.gz").path
        ))

        try xzConfig.jsonData().write(to: CollectorConfig.fileURL(rootDirectory: root))
        let secondID = try makeSegment(root: root, startedAt: start.addingTimeInterval(600), eventCount: 3, compression: nil)
        try EventArchive.archiveCompleted(root: root)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: root.appendingPathComponent("segments/\(secondID)/events.jsonl.xz").path
        ))
    }
}
