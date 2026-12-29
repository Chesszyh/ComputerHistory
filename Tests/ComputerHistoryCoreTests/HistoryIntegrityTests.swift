import Foundation
import XCTest
@testable import ComputerHistoryCore

final class HistoryIntegrityTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    private func segment() throws -> SegmentWriter {
        let start = now.addingTimeInterval(-720)
        let writer = try SegmentWriter(rootDirectoryURL: root, start: start,
            redactor: SensitiveTextRedactor(config: .init(customRules: ["[0-9]+"])))
        let data = Data(#"{"id":1,"kind":"window.changed","timestamp":"2026-12-20T00:00:00Z","app":{"name":"Fixture","bundleIdentifier":"demo.A"},"window":{"title":"ticket 123"}}"#.utf8)
        var event = try EventStreamJSON.makeDecoder().decode(EventStreamRecord.self, from: data)
        for (index, bundle) in ["demo.A", "demo.B", "demo.A"].enumerated() {
            event.timestamp = start.addingTimeInterval(Double(index) * 180)
            event.app?.bundleIdentifier = bundle
            try writer.append(event)
        }
        try writer.close(endedAt: start.addingTimeInterval(400))
        return writer
    }

    func testRedactionAndBoundaryTrimPreserveIdentity() throws {
        let writer = try segment()
        let before = try EventArchive.readEvents(at: writer.eventsURL)
        XCTAssertEqual(before.count, 3)
        XCTAssertFalse(try XCTUnwrap(before.first?.window?.title).contains("123"))
        let report = HistoryClearer.clear(root: root, scope: .lastTenMinutes, now: now)
        XCTAssertEqual(report.segmentsTrimmed, 1)
        let after = try EventArchive.readEvents(at: writer.eventsURL)
        XCTAssertEqual(after.count, 1)
        XCTAssertEqual(after.first?.id, 1)
        XCTAssertEqual(after.first?.timestamp, now.addingTimeInterval(-720))
    }

    func testLatestSessionAndUndecodableNeighbor() throws {
        let writer = try segment()
        let latest = try XCTUnwrap(RecentActivityTargets.load(root: root).apps.first)
        XCTAssertEqual(latest.bundleID, "demo.A")
        XCTAssertEqual(latest.eventCount, 1)
        let scope = HistoryClearScope.applicationSession(bundleID: latest.bundleID, start: latest.start, end: latest.end)
        let original = try Data(contentsOf: writer.eventsURL)
        let damaged = original + Data("{\"kind\":\"unknown\"}\n".utf8)
        try damaged.write(to: writer.eventsURL)
        XCTAssertFalse(HistoryClearer.clear(root: root, scope: scope).failures.isEmpty)
        XCTAssertEqual(try Data(contentsOf: writer.eventsURL), damaged)
        try original.write(to: writer.eventsURL)
        XCTAssertEqual(HistoryClearer.clear(root: root, scope: scope).segmentsTrimmed, 1)
        XCTAssertEqual(try EventArchive.readEvents(at: writer.eventsURL).compactMap { $0.app?.bundleIdentifier },
                       ["demo.A", "demo.B"])
    }

    func testPreviewAndCorruptMemory() throws {
        let url = root.appendingPathComponent(LongTermMemoryStore.itemsFileName)
        _ = try MemorySleepConsolidator.runSleep(root: root, dryRun: true)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
        let damaged = Data("[{".utf8)
        try damaged.write(to: url)
        XCTAssertThrowsError(try MemorySleepConsolidator.runSleep(root: root))
        XCTAssertEqual(try Data(contentsOf: url), damaged)
    }

    func testResumeRechecksExtendedDeadline() throws {
        let later = now.addingTimeInterval(300)
        try CollectorControl(recording: false, pauseResumeAt: now).save(root: root)
        XCTAssertTrue(CollectorControl.load(root: root).effectiveRecording(at: now))
        try CollectorControl.update(root: root, pauseResumeAt: .some(later))
        XCTAssertFalse(try CollectorControl.resumeIfExpired(root: root, now: now).recording)
        XCTAssertEqual(CollectorControl.load(root: root).pauseResumeAt, later)
        XCTAssertTrue(try CollectorControl.resumeIfExpired(root: root, now: later).recording)
        XCTAssertNil(CollectorControl.load(root: root).pauseResumeAt)
    }

    func testMissedUnlockAndWindowChangeResetCadence() throws {
        var readers = CollectionSession.ContentReaders()
        var windowID: UInt32 = 1
        readers.currentApp = { EventStreamApp(name: "Draw", processIdentifier: 701, bundleIdentifier: "test.draw") }
        readers.window = { _, _ in .init(details: .init(title: "Layer", windowID: windowID)) }
        readers.isScreenLocked = { false }
        readers.idleSeconds = { 0 }
        let session = CollectionSession(
            configuration: .init(rootDirectory: root, policy: .init(defaultApplicationBehavior: .observe)),
            readers: readers, secureInput: { false })
        try session.start(now: now)
        session.observeScreenLock(true, at: now)
        XCTAssertFalse(session.observeAvailability(app: readers.currentApp(), now: now))
        XCTAssertTrue(session.observeAvailability(app: readers.currentApp(), now: now.addingTimeInterval(5)))
        for index in 0..<6 { session.recordKeystrokeTiming(at: now.addingTimeInterval(6 + Double(index) / 10)) }
        windowID = 2
        session.recordKeystrokeTiming(at: now.addingTimeInterval(6.7))
        XCTAssertNil(session.consumeKeyDynamics())
    }

    func testFailedRollupReplacementLeavesOriginalIntact() throws {
        let file = root.appendingPathComponent(BehaviorRollup.filename)
        let old = "{\"type\":\"away\",\"date\":\"2020-01-01\"}\n"
        let recent = "{\"type\":\"away\",\"date\":\"2027-01-01\"}\n"
        let data = Data((old + recent).utf8)
        try data.write(to: file)
        var archive = BehaviorRollup(root: root)
        let date = try ReportPeriod.parseDay("2027-01-02")
        XCTAssertThrowsError(try archive.prune(olderThanDays: 2, now: date) { kept, _ in
            XCTAssertEqual(kept, Data(recent.utf8))
            throw CocoaError(.fileWriteOutOfSpace)
        })
        XCTAssertEqual(try Data(contentsOf: file), data)
        XCTAssertEqual(try archive.prune(olderThanDays: 2, now: date), 1)
        XCTAssertEqual(try Data(contentsOf: file), Data(recent.utf8))
    }

    func testReportWorkAndPreviewRetention() throws {
        let work = root.appendingPathComponent("reports/work")
        let previews = root.appendingPathComponent("exports/previews/daily")
        for dir in [work, previews] { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        let old = work.appendingPathComponent("daily-2020-01-01-map-abc.json")
        let preview = previews.appendingPathComponent("2020-01-01.md")
        let current = work.appendingPathComponent("weekly-2026-12-28-reduce-xyz.json")
        let today = work.appendingPathComponent("daily-2027-01-02-map-abc.json")
        for file in [old, preview, current, today] { try Data().write(to: file) }
        let result = DataRetentionPruner.pruneDerived(rootDirectory: root, retention: .init(reportsMaxAgeDays: 2),
            now: try ReportPeriod.parseDay("2027-01-02"))
        XCTAssertTrue(result.failures.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: preview.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: current.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: today.path))
    }
}
