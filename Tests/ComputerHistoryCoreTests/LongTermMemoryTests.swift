import XCTest
@testable import ComputerHistoryCore

final class LongTermMemoryTests: XCTestCase {
    func testCandidateGateFiltersTimelineAndInjectionNoise() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let entry = MemoryIndex.Entry(
            fileURL: URL(fileURLWithPath: "/tmp/2026-12-27T08-00-00Z-abcd-10min-memory-summary.md"),
            startedAt: now,
            sourceSegmentID: "2026-12-27T08-00-00Z",
            granularity: "10min",
            title: "Test",
            summary: "",
            applications: [],
            body: "",
            sections: []
        )
        let noisy = MemorySleepConsolidator.validateCandidate(
            .init(type: "project", content: "今天浏览了仓库代码", why: "可能有用的信息记录一下"),
            entry: entry,
            existing: [],
            now: now
        )
        XCTAssertNil(noisy)

        let shortWhy = MemorySleepConsolidator.validateCandidate(
            .init(type: "project", content: "ComputerHistory 使用纯 Swift 6 零依赖架构。", why: "好"),
            entry: entry,
            existing: [],
            now: now
        )
        XCTAssertNil(shortWhy)

        let good = MemorySleepConsolidator.validateCandidate(
            .init(type: "project", content: "ComputerHistory 使用纯 Swift 6 零第三方依赖架构。", why: "长期架构约束，影响后续依赖选型。"),
            entry: entry,
            existing: [],
            now: now
        )
        XCTAssertNotNil(good)
        XCTAssertEqual(good?.sourceKind, "activity")
    }

    func testSleepConsolidationDryRunAndTemporalAnchorProtection() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ltm-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let old = now.addingTimeInterval(-40 * 86_400)

        let expired = LongTermMemoryItem(
            id: "temp-old",
            category: .project,
            content: "临时测试分支将在本周清理",
            durability: .temporary,
            createdAt: old,
            updatedAt: old
        )
        let dupA = LongTermMemoryItem(
            id: "dup-a",
            category: .feedback,
            content: "用户偏好在 macOS 上使用纯原生 Swift 工具链。",
            durability: .permanent,
            originAnchors: [.init(sourceID: "seg-1", observedAt: now)],
            createdAt: now,
            updatedAt: now
        )
        let dupB = LongTermMemoryItem(
            id: "dup-b",
            category: .feedback,
            content: "用户偏好在 macOS 上使用纯原生 Swift 工具链。",
            durability: .permanent,
            originAnchors: [.init(sourceID: "seg-1", observedAt: now)],
            createdAt: now,
            updatedAt: now.addingTimeInterval(-10)
        )
        // 不同时间锚点的同文案事件禁止误并。
        let diffAnchor = LongTermMemoryItem(
            id: "diff-anchor",
            category: .feedback,
            content: "用户偏好在 macOS 上使用纯原生 Swift 工具链。",
            durability: .permanent,
            originAnchors: [.init(sourceID: "seg-2", observedAt: now.addingTimeInterval(-86_400))],
            createdAt: now,
            updatedAt: now
        )
        try LongTermMemoryStore.saveItems([expired, dupA, dupB, diffAnchor], root: root)

        let preview = try MemorySleepConsolidator.runSleep(root: root, dryRun: true, now: now)
        XCTAssertTrue(preview.dryRun)
        XCTAssertEqual(preview.archived.count, 2)
        XCTAssertEqual(LongTermMemoryStore.loadItems(root: root).count, 4, "dry-run 不得修改落盘数据")

        let committed = try MemorySleepConsolidator.runSleep(root: root, dryRun: false, now: now)
        XCTAssertEqual(committed.survivingCount, 2)
        XCTAssertEqual(LongTermMemoryStore.loadItems(root: root).count, 2)
        XCTAssertEqual(LongTermMemoryStore.loadArchive(root: root).count, 2)
    }

    func testHealInterruptedRuns() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ltm-heal-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let now = Date()
        try LongTermMemoryStore.saveRuns([
            .init(id: "r1", startedAt: now, status: .running, dryRun: false, examined: 0, archivedCount: 0, mergedCount: 0),
        ], root: root)
        let healed = try LongTermMemoryStore.healInterruptedRuns(root: root, now: now)
        XCTAssertEqual(healed, 1)
        XCTAssertEqual(LongTermMemoryStore.loadRuns(root: root).first?.status, .interrupted)
    }
}
