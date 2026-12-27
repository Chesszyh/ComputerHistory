import XCTest
@testable import ComputerHistoryCore

final class PrivateBrowsingAndClearTests: XCTestCase {
    func testMultilingualPrivateBrowsingIsAlwaysSuppressed() {
        // 即使策略默认 observe 且清空黑名单，无痕窗口仍必须强制拦截。
        let openPolicy = ObservationPolicy(
            defaultApplicationBehavior: .observe,
            defaultURLBehavior: .observe,
            allowlist: [.application("com.google.Chrome"), .application("com.apple.Safari")],
            blocklist: []
        )
        let cases: [(String, String)] = [
            ("com.google.Chrome", "New Tab - Incognito"),
            ("com.google.Chrome", "新标签页 - 无痕模式"),
            ("com.google.Chrome", "新分頁 - 無痕模式"),
            ("com.apple.Safari", "Private Browsing — Safari"),
            ("com.apple.Safari", "隱私瀏覽模式"),
            ("com.microsoft.edgemac", "New tab - InPrivate"),
            ("org.mozilla.firefox", "Mozilla Firefox (Private Browsing)"),
            ("com.duckduckgo.macos.browser", "Fire Window"),
            ("com.google.Chrome", "シークレット ウィンドウ"),
            ("com.google.Chrome", "Navigation privée"),
            ("com.google.Chrome", "Privates Fenster"),
        ]
        for (bundle, title) in cases {
            let reason = openPolicy.suppressionReason(
                app: .init(bundleIdentifier: bundle),
                window: .init(title: title)
            )
            XCTAssertEqual(reason, .privateBrowsing, "应强制拦截 \(bundle) / \(title)")
        }
        XCTAssertNil(openPolicy.suppressionReason(
            app: .init(bundleIdentifier: "com.google.Chrome"),
            window: .init(title: "Swift Documentation")
        ))
    }

    func testLocalAuthenticationUIAgentBlockedByConservativeDefault() {
        XCTAssertEqual(
            ObservationPolicy.conservative.suppressionReason(
                app: .init(bundleIdentifier: "com.apple.LocalAuthentication.UIAgent"),
                window: .init(title: "Touch ID")
            ),
            .policyApp
        )
    }

    func testTimedPauseAutoResumesAtDeadline() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pause-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let resumeAt = CollectorControl.PauseDuration.thirtyMinutes.resumeDate(from: start)
        try CollectorControl.update(root: root, recording: false, pauseResumeAt: .some(resumeAt))

        let loaded = CollectorControl.load(root: root)
        XCTAssertFalse(loaded.effectiveRecording(at: start.addingTimeInterval(600)))
        XCTAssertTrue(loaded.effectiveRecording(at: start.addingTimeInterval(1800)))
    }

    func testCascadeClearRemovesSegmentsMemoriesNarrativesAndRequests() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("clear-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let oldTime = now.addingTimeInterval(-7200)
        let recentTime = now.addingTimeInterval(-300)

        let oldWriter = try SegmentWriter(rootDirectoryURL: root, start: oldTime)
        try oldWriter.append(.init(id: 1, timestamp: oldTime, kind: .windowChanged, app: .init(bundleIdentifier: "app.old")))
        try oldWriter.close(endedAt: oldTime.addingTimeInterval(60))

        let recentWriter = try SegmentWriter(rootDirectoryURL: root, start: recentTime)
        try recentWriter.append(.init(id: 1, timestamp: recentTime, kind: .windowChanged, app: .init(bundleIdentifier: "app.recent")))
        try recentWriter.close(endedAt: recentTime.addingTimeInterval(60))

        // 模拟正在写入的活动段（无 metadata.json），必须被保护。
        let activeWriter = try SegmentWriter(rootDirectoryURL: root, start: now)
        _ = activeWriter

        let memDir = root.appendingPathComponent("memories")
        try FileManager.default.createDirectory(at: memDir, withIntermediateDirectories: true)
        let oldMem = memDir.appendingPathComponent(MemoryWriter.fileName(segmentID: oldWriter.segmentID))
        let recentMem = memDir.appendingPathComponent(MemoryWriter.fileName(segmentID: recentWriter.segmentID))
        try "---\ntitle: old\ngeneration: model\napplications: [app.old]\n---\n\nold\n".write(to: oldMem, atomically: true, encoding: .utf8)
        try "---\ntitle: recent\ngeneration: model\napplications: [app.recent]\n---\n\nrecent\n".write(to: recentMem, atomically: true, encoding: .utf8)

        let req = ModelRequest(
            id: "req-recent",
            startedAt: recentTime,
            model: "test",
            endpoint: "http://127.0.0.1",
            task: "10min",
            sources: [recentWriter.segmentID],
            status: "success",
            system: "",
            input: "secret"
        )
        try req.save(root: root)

        let report = HistoryClearer.clear(root: root, scope: .lastTenMinutes, now: now)
        XCTAssertEqual(report.segmentsRemoved, 1)
        XCTAssertEqual(report.memoriesRemoved, 1)
        XCTAssertEqual(report.requestsRemoved, 1)
        XCTAssertEqual(report.skippedActiveSegments, 1)
        XCTAssertTrue(report.failures.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: oldMem.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: recentMem.path))
    }
}
