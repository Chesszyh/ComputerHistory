import XCTest
@testable import ComputerHistoryCore

final class TimelineAwayEditsTests: XCTestCase {
    private func makeTempRoot() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("away-edits-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func testAwayKeyIsStableAcrossTimelineModesAndSubsecondTimestamps() {
        let start = Date(timeIntervalSince1970: 1_800_000_123.75)
        let away = TrayTimelineItem(
            id: "away-\(start.timeIntervalSince1970)",
            timestamp: start,
            title: "离开电脑",
            summary: "锁屏或休眠",
            apps: [],
            isNarrative: false,
            memoryFiles: [],
            coveredCount: 1,
            eventCount: nil,
            endTimestamp: start.addingTimeInterval(1800),
            isAway: true
        )
        let continuousKey = TimelineEdits.key(for: away, mode: .continuous)
        let fixedKey = TimelineEdits.key(for: away, mode: .fixedTenMinutes)
        XCTAssertEqual(continuousKey, "away:1800000123")
        XCTAssertEqual(continuousKey, fixedKey)
        XCTAssertEqual(TimelineEdits.awayStartEpoch(fromKey: "away:1800000123"), 1_800_000_123)
        XCTAssertNil(TimelineEdits.awayStartEpoch(fromKey: "activity:foo#1"))
    }

    func testTraySnapshotLoaderAppliesPersistsAndRestoresAwayEditsWithoutMutatingAwayJSON() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let start = Date(timeIntervalSince1970: 1_700_000_000.4)
        let end = start.addingTimeInterval(2400)
        let openStart = Date().addingTimeInterval(-300)
        let away = AwayPeriods(
            startedAt: openStart,
            startedReason: .idle,
            periods: [.init(start: start, end: end, reason: .locked)]
        )
        try away.save(root: root)
        let awayFile = root.appendingPathComponent("away.json")
        let originalAwayData = try Data(contentsOf: awayFile)

        let loader = TraySnapshotLoader()
        let before = await loader.load(root: root, timeZone: TimeZone(identifier: "UTC")!)
        let closedBefore = try XCTUnwrap(before.groups.flatMap(\.items).first {
            $0.isAway && abs($0.endTimestamp.timeIntervalSince(end)) < 1
        })
        XCTAssertEqual(closedBefore.title, "离开电脑")
        XCTAssertNil(closedBefore.manualEdit)

        var edits = TimelineEdits()
        let closedKey = TimelineEdits.awayKey(for: start)
        let openKey = TimelineEdits.awayKey(for: openStart)
        try edits.set(
            .init(
                title: "午饭休息",
                summary: "下楼吃饭并散步",
                startedAtEpoch: start.timeIntervalSince1970,
                endedAtEpoch: end.timeIntervalSince1970
            ),
            for: closedKey,
            root: root
        )
        try edits.set(
            .init(title: "团队周会", summary: ""),
            for: openKey,
            root: root
        )

        let after = await loader.load(root: root, timeZone: TimeZone(identifier: "UTC")!)
        let closedAfter = try XCTUnwrap(after.groups.flatMap(\.items).first {
            $0.isAway && abs($0.endTimestamp.timeIntervalSince(end)) < 1
        })
        XCTAssertEqual(closedAfter.title, "午饭休息")
        XCTAssertEqual(closedAfter.summary, "下楼吃饭并散步")
        XCTAssertEqual(closedAfter.manualEdit, true)

        let openAfter = try XCTUnwrap(after.groups.flatMap(\.items).first {
            $0.isAway && abs($0.timestamp.timeIntervalSince(openStart)) < 1
        })
        XCTAssertEqual(openAfter.title, "团队周会")
        XCTAssertEqual(openAfter.summary, "")
        XCTAssertEqual(openAfter.manualEdit, true)

        // 切换到固定十分钟模式仍保留离开备注。
        var settings = SummarySettings()
        settings.timelineMode = .fixedTenMinutes
        try settings.save(root: root)
        let fixedModeSnap = await loader.load(root: root, timeZone: TimeZone(identifier: "UTC")!)
        let closedFixed = try XCTUnwrap(fixedModeSnap.groups.flatMap(\.items).first {
            $0.isAway && abs($0.endTimestamp.timeIntervalSince(end)) < 1
        })
        XCTAssertEqual(closedFixed.title, "午饭休息")
        XCTAssertEqual(closedFixed.manualEdit, true)

        // 恢复默认后回到系统文案，原始 away.json 全程未被修改。
        try edits.set(nil, for: closedKey, root: root)
        let restored = await loader.load(root: root, timeZone: TimeZone(identifier: "UTC")!)
        let closedRestored = try XCTUnwrap(restored.groups.flatMap(\.items).first {
            $0.isAway && abs($0.endTimestamp.timeIntervalSince(end)) < 1
        })
        XCTAssertEqual(closedRestored.title, "离开电脑")
        XCTAssertEqual(closedRestored.summary, "锁屏或休眠")
        XCTAssertNil(closedRestored.manualEdit)
        XCTAssertEqual(try Data(contentsOf: awayFile), originalAwayData)
    }
}
