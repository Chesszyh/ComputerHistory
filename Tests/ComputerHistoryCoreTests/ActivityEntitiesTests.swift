import XCTest
@testable import ComputerHistoryCore

final class ActivityEntitiesTests: XCTestCase {
    func testDeterministicAndModelExtractionFiltersHallucinations() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let events = [
            EventStreamRecord(
                id: 1,
                timestamp: start,
                kind: .windowChanged,
                app: .init(name: "Chrome", bundleIdentifier: "com.google.Chrome"),
                window: .init(
                    title: "Fix crash in CollectorConfig.swift",
                    url: "https://github.com/acme/demo/pull/42"
                ),
                ax: .init(mode: .fullTree, text: "Inspecting WindowTextReader.swift and PR #42")
            ),
        ]
        let digest = SegmentDigest.make(events: events, segmentID: "2026-12-27T08-00-00Z")
        let summary = """
        ### 本次活动
        - **排查采集崩溃**：查看 PR #42 的修改。

        ### 结构化线索
        - 项目：demo
        - 主题：稳定性, 采集
        - 决定：先上线看门狗保护
        - 标识：CollectorConfig.swift, FakeHallucinatedFile.swift
        - 引用：PR #42, Issue #999
        """
        let entities = ActivityEntities.extract(events: events, digest: digest, summaryText: summary)
        XCTAssertTrue(entities.projects.contains("acme/demo"))
        XCTAssertTrue(entities.projects.contains("demo"))
        XCTAssertTrue(entities.identifiers.contains("CollectorConfig.swift"))
        XCTAssertFalse(entities.identifiers.contains("FakeHallucinatedFile.swift"))
        XCTAssertTrue(entities.references.contains("PR #42"))
        XCTAssertFalse(entities.references.contains("Issue #999"))
        XCTAssertEqual(entities.decisions, ["先上线看门狗保护"])
    }

    func testMemoryWriterAndIndexRoundTripEntities() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("entities-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let memDir = root.appendingPathComponent("memories")
        try FileManager.default.createDirectory(at: memDir, withIntermediateDirectories: true)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let segID = SegmentClock.segmentID(for: start)
        let digest = SegmentDigest.make(events: [], segmentID: segID)
        let entities = ActivityEntities(
            projects: ["ComputerHistory"],
            topics: ["脱敏"],
            identifiers: ["SensitiveTextRedactor.swift"],
            references: ["PR #7"],
            decisions: ["采用字节状态机"]
        )
        let md = MemoryWriter.render(digest: digest, eventsPath: "/tmp/events.jsonl", entities: entities)
        let url = memDir.appendingPathComponent(MemoryWriter.fileName(segmentID: segID))
        try md.write(to: url, atomically: true, encoding: .utf8)

        let entry = try XCTUnwrap(MemoryIndex.parse(fileURL: url))
        XCTAssertEqual(entry.projects, ["ComputerHistory"])
        XCTAssertEqual(entry.topics, ["脱敏"])
        XCTAssertEqual(entry.identifiers, ["SensitiveTextRedactor.swift"])
        XCTAssertEqual(entry.references, ["PR #7"])
        XCTAssertEqual(entry.decisions, ["采用字节状态机"])
    }
}
