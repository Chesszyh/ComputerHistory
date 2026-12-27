import XCTest
@testable import ComputerHistoryCore

final class SearchIndexTests: XCTestCase {
    func testIncrementalSyncSearchAndCorruptionRebuild() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("fts-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let memDir = root.appendingPathComponent("memories")
        try FileManager.default.createDirectory(at: memDir, withIntermediateDirectories: true)

        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let segID = SegmentClock.segmentID(for: start)
        let file = memDir.appendingPathComponent(MemoryWriter.fileName(segmentID: segID))
        let content = """
        ---
        title: Swift FTS5 优化
        description: 检索索引测试
        generation: model
        applications: [com.apple.dt.Xcode]
        projects: [ComputerHistory]
        ---

        ## Memory summary

        ### 本次活动

        - **实现索引**：完成 SQLiteSearchIndex 与中文模糊检索测试。
        """
        try content.write(to: file, atomically: true, encoding: .utf8)

        let first = try SearchIndex.sync(root: root)
        XCTAssertEqual(first.indexed, 1)
        let second = try SearchIndex.sync(root: root)
        XCTAssertEqual(second.indexed, 0)

        let asciiHits = try SearchIndex.search(root: root, query: .init(terms: ["SQLiteSearchIndex"]))
        XCTAssertEqual(asciiHits.count, 1)
        let cjkHits = try SearchIndex.search(root: root, query: .init(terms: ["中文模糊"]))
        XCTAssertEqual(cjkHits.count, 1)

        // 模拟索引损坏，应自动删除并重建。
        try Data("not a sqlite db".utf8).write(to: SearchIndex.fileURL(root: root), options: .atomic)
        let rebuilt = try SearchIndex.sync(root: root)
        XCTAssertTrue(rebuilt.rebuilt)
        XCTAssertEqual(rebuilt.indexed, 1)

        try FileManager.default.removeItem(at: file)
        let removed = try SearchIndex.sync(root: root)
        XCTAssertEqual(removed.removed, 1)
        XCTAssertTrue(try SearchIndex.search(root: root, query: .init(terms: ["SQLiteSearchIndex"])).isEmpty)
    }

    func testNarrativeIncrementalSyncOnlyReindexesChangedDocument() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("fts-inc-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let baseTime = Date(timeIntervalSince1970: 1_800_000_000)
        var narrative = ActivityNarrative(items: [
            ActivityNarrative.Item(
                id: "item-1",
                timestamp: baseTime,
                title: "第一项任务",
                summary: "完成基础实现。",
                apps: ["Xcode"],
                sourceMemories: []
            ),
            ActivityNarrative.Item(
                id: "item-2",
                timestamp: baseTime.addingTimeInterval(600),
                title: "第二项任务",
                summary: "补充回归测试。",
                apps: ["Terminal"],
                sourceMemories: []
            ),
        ])
        try narrative.save(root: root)

        let initial = try SearchIndex.sync(root: root)
        XCTAssertEqual(initial.indexed, 2)

        // 追加 1 条记录并确保文件 mtime/size 发生变化后，仅应写入新增的 1 条文档。
        narrative.items.append(ActivityNarrative.Item(
            id: "item-3",
            timestamp: baseTime.addingTimeInterval(1200),
            title: "第三项任务",
            summary: "增量索引验证。",
            apps: ["Xcode"],
            sourceMemories: []
        ))
        try narrative.save(root: root)

        let incremental = try SearchIndex.sync(root: root)
        XCTAssertEqual(incremental.indexed, 1)
        XCTAssertFalse(incremental.rebuilt)
        XCTAssertEqual(try SearchIndex.search(root: root, query: .init(terms: ["增量索引验证"])).count, 1)
    }
}
