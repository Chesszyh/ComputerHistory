import XCTest
@testable import ComputerHistoryCore

private final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T

    init(_ value: T) { self.value = value }

    func get() -> T {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set(_ newValue: T) {
        lock.lock()
        value = newValue
        lock.unlock()
    }
}

final class SystemResourcePaceTests: XCTestCase {
    func testPaceMatrixForPowerAndThermalStates() {
        let ac = SamplingPace.forState(.init(onBattery: false, lowPowerMode: false, thermalLevel: .nominal))
        XCTAssertEqual(ac.frontmostPollInterval, 1.0)
        XCTAssertEqual(ac.windowTextInterval, 30.0)
        XCTAssertFalse(ac.deferBackgroundWork)

        let battery = SamplingPace.forState(.init(onBattery: true, lowPowerMode: false, thermalLevel: .fair))
        XCTAssertEqual(battery.frontmostPollInterval, 2.0)
        XCTAssertEqual(battery.windowTextInterval, 60.0)
        XCTAssertFalse(battery.deferBackgroundWork)

        let lowPower = SamplingPace.forState(.init(onBattery: false, lowPowerMode: true, thermalLevel: .nominal))
        XCTAssertEqual(lowPower.frontmostPollInterval, 4.0)
        XCTAssertEqual(lowPower.windowTextInterval, 90.0)
        XCTAssertTrue(lowPower.deferBackgroundWork)

        let hot = SamplingPace.forState(.init(onBattery: false, lowPowerMode: false, thermalLevel: .serious))
        XCTAssertEqual(hot.frontmostPollInterval, 4.0)
        XCTAssertEqual(hot.windowTextInterval, 90.0)
        XCTAssertTrue(hot.deferBackgroundWork)
    }

    func testScreenCaptureWatchdogRejectsBusyAndBacksOff() throws {
        let clock = LockedBox(Date(timeIntervalSince1970: 1_800_000_000))
        let watchdog = ScreenCaptureWatchdog(busyAfter: 8, operationTimeout: 15, wedgedAfter: 45, now: { clock.get() })

        let first = try watchdog.begin("enumerate")
        clock.set(clock.get().addingTimeInterval(10))
        XCTAssertThrowsError(try watchdog.begin("capture")) { error in
            guard case WindowTextReader.ReadError.captureBusy = error else {
                return XCTFail("expected captureBusy, got \(error)")
            }
        }
        clock.set(clock.get().addingTimeInterval(40))
        XCTAssertTrue(watchdog.isWedged)
        let delay = watchdog.markTimedOut(operation: "enumerate")
        XCTAssertEqual(delay, 30)
        watchdog.end(first, succeeded: false)
        XCTAssertThrowsError(try watchdog.begin("retry"))
        watchdog.end(0, succeeded: true)
        XCTAssertEqual(watchdog.currentBackoffSeconds, 0)
    }

    @MainActor func testWindowTextSamplerDefersDuringInputThenRunsAtBound() async throws {
        let context = CollectionSession.WindowTextContext(
            app: .init(bundleIdentifier: "example.app"),
            frame: nil,
            observedWindow: .init(details: .init(windowID: 1)),
            epoch: 0
        )
        let sampler = WindowTextSampler()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let calls = LockedBox(0)

        sampler.update(context, now: start, interval: 60, shouldDefer: true, read: { _ in
            calls.set(calls.get() + 1)
            return nil
        }, accept: { _, _ in })
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(calls.get(), 0)

        sampler.update(context, now: start.addingTimeInterval(6), interval: 60, shouldDefer: true, read: { _ in
            calls.set(calls.get() + 1)
            return nil
        }, accept: { _, _ in })
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(calls.get(), 1)
    }
}
