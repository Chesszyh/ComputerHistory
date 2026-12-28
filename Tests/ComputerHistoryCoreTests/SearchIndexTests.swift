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

    func testOverlaysApplyEditsTaskTitlesAwayNotesCorrectionsDeletionsAndRawBypass() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("fts-overlay-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let memDir = root.appendingPathComponent("memories")
        try FileManager.default.createDirectory(at: memDir, withIntermediateDirectories: true)

        let baseTime = Date(timeIntervalSince1970: 1_700_000_000)
        let segID = SegmentClock.segmentID(for: baseTime)
        let memName = MemoryWriter.fileName(segmentID: segID)
        let memText = """
        ---
        title: 原始记忆标题
        description: 原始记忆描述
        generation: model
        applications: [com.apple.dt.Xcode]
        ---

        ## Memory summary

        ### 本次活动

        - **片段一**：核对存储层接口。
        - **片段二**：核对界面层文案。
        """
        let memURL = memDir.appendingPathComponent(memName)
        try memText.write(to: memURL, atomically: true, encoding: .utf8)
        let entry = try XCTUnwrap(MemoryIndex.parse(fileURL: memURL))

        var kept = ActivityNarrative.Item(
            id: "kept-item",
            timestamp: baseTime,
            title: "原始叙述标题",
            summary: "原始叙述正文。",
            apps: ["com.apple.dt.Xcode"],
            sourceMemories: [memName]
        )
        kept.sourceActivities = [memName: [1, 2]]
        kept.sourceRevisions = [memName: entry.revision]
        kept.taskID = "task-alpha"

        let deleted = ActivityNarrative.Item(
            id: "deleted-item",
            timestamp: baseTime.addingTimeInterval(600),
            title: "已删除叙述",
            summary: "不应出现在默认检索。",
            apps: ["com.apple.dt.Xcode"],
            sourceMemories: []
        )
        try ActivityNarrative(items: [kept, deleted]).save(root: root)
        _ = try SearchIndex.sync(root: root)

        // 写入删除、手动编辑、任务改名、离开备注与拆分纠错。
        var deletions = TimelineDeletions()
        deletions.ids.insert("narrative:deleted-item")
        deletions.ids.insert("memory:\(memName)")
        try EventStreamJSON.makeEncoder(preservingSubseconds: true)
            .encode(deletions)
            .write(to: root.appendingPathComponent(TimelineDeletions.fileName), options: .atomic)

        var edits = TimelineEdits()
        edits.taskTitles = [
            "task-alpha": "存储架构重命名",
            "task-source:\(memName)#\(entry.revision)#1": "存储架构重命名",
        ]
        try edits.set(
            .init(title: "午饭离开", summary: "和同事吃午饭", startedAtEpoch: baseTime.addingTimeInterval(1200).timeIntervalSince1970,
                  endedAtEpoch: baseTime.addingTimeInterval(3600).timeIntervalSince1970),
            for: TimelineEdits.awayKey(for: baseTime.addingTimeInterval(1200)),
            root: root
        )
        try edits.set(
            .init(title: "手工修订标题", summary: "补充了最终结论。", revisions: [memName: entry.revision]),
            for: "activity:\(memName)#1",
            root: root
        )

        var corrections = TimelineCorrections()
        corrections.entries.append(.init(
            action: .split,
            groups: [[.init(memory: memName, revision: entry.revision, fragment: 1)]]
        ))
        try corrections.save(root: root)

        _ = try SearchIndex.sync(root: root)

        // 已删除条目默认不可见，includeRaw 可查回。
        XCTAssertTrue(try SearchIndex.search(root: root, query: .init(terms: ["已删除叙述"])).isEmpty)
        XCTAssertEqual(try SearchIndex.search(root: root, query: .init(terms: ["已删除叙述"], includeRaw: true)).count, 1)
        XCTAssertTrue(try SearchIndex.search(root: root, query: .init(terms: ["原始记忆标题"])).isEmpty)
        XCTAssertEqual(try SearchIndex.search(root: root, query: .init(terms: ["原始记忆标题"], includeRaw: true)).count, 1)

        // 手动编辑、任务改名、拆分片段与离开备注均可检出。
        let editedHits = try SearchIndex.search(root: root, query: .init(terms: ["手工修订标题"]))
        XCTAssertEqual(editedHits.count, 1)
        XCTAssertEqual(editedHits.first?.manualEdited, true)
        XCTAssertEqual(editedHits.first?.taskTitle, "存储架构重命名")

        let awayHits = try SearchIndex.search(root: root, query: .init(terms: ["午饭离开"]))
        XCTAssertEqual(awayHits.count, 1)
        XCTAssertEqual(awayHits.first?.kind, "away")
        XCTAssertEqual(awayHits.first?.evidence, "user_away_note")
        XCTAssertTrue(try SearchIndex.search(root: root, query: .init(terms: ["午饭离开"], includeRaw: true)).isEmpty)
    }
}
