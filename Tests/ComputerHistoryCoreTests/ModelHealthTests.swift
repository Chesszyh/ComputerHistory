import XCTest
@testable import ComputerHistoryCore

final class ModelHealthTests: XCTestCase {
    func testHardAndTransientFailureClassificationAndStreakDedup() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("health-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        setenv("COMPUTER_HISTORY_NOTIFICATIONS", "0", 1)

        let t0 = Date(timeIntervalSince1970: 1_800_000_000)

        // 瞬时错误前两次不通知，第三次触发一次，第四次不重复通知。
        try ModelHealth.record(
            root: root,
            error: "HTTP 503 from https://relay.example.com/v1?key=sk-secret",
            usedFallback: false,
            failureKind: .transient,
            configFingerprint: "cfg-a",
            now: t0
        )
        var state = try XCTUnwrap(ModelHealth.load(root: root))
        XCTAssertEqual(state.consecutiveFailures, 1)
        XCTAssertEqual(state.notifiedForCurrentStreak, false)
        XCTAssertFalse(state.error?.contains("sk-secret") == true)
        XCTAssertTrue(state.error?.contains("?<redacted>") == true)

        try ModelHealth.record(
            root: root,
            error: "timeout",
            usedFallback: false,
            failureKind: .transient,
            configFingerprint: "cfg-a",
            now: t0.addingTimeInterval(10)
        )
        XCTAssertEqual(ModelHealth.load(root: root)?.notifiedForCurrentStreak, false)

        try ModelHealth.record(
            root: root,
            error: "timeout",
            usedFallback: false,
            failureKind: .transient,
            configFingerprint: "cfg-a",
            now: t0.addingTimeInterval(20)
        )
        state = try XCTUnwrap(ModelHealth.load(root: root))
        XCTAssertEqual(state.consecutiveFailures, 3)
        XCTAssertEqual(state.notifiedForCurrentStreak, true)
        XCTAssertEqual(state.lastNotification, t0.addingTimeInterval(20))

        try ModelHealth.record(
            root: root,
            error: "timeout",
            usedFallback: false,
            failureKind: .transient,
            configFingerprint: "cfg-a",
            now: t0.addingTimeInterval(30)
        )
        XCTAssertEqual(ModelHealth.load(root: root)?.lastNotification, t0.addingTimeInterval(20))

        // 更换模型配置后应重置连续失败计数与通知标记。
        try ModelHealth.record(
            root: root,
            error: "401 unauthorized",
            usedFallback: false,
            failureKind: .hard,
            configFingerprint: "cfg-b",
            now: t0.addingTimeInterval(40)
        )
        state = try XCTUnwrap(ModelHealth.load(root: root))
        XCTAssertEqual(state.consecutiveFailures, 1)
        XCTAssertEqual(state.failureKind, .hard)
        XCTAssertEqual(state.notifiedForCurrentStreak, true)
        XCTAssertEqual(state.lastNotification, t0.addingTimeInterval(40))

        // 恢复成功后清零。
        try ModelHealth.record(
            root: root,
            error: nil,
            usedFallback: false,
            configFingerprint: "cfg-b",
            now: t0.addingTimeInterval(50)
        )
        state = try XCTUnwrap(ModelHealth.load(root: root))
        XCTAssertEqual(state.consecutiveFailures, 0)
        XCTAssertEqual(state.notifiedForCurrentStreak, false)
        XCTAssertNil(state.error)
    }
}
