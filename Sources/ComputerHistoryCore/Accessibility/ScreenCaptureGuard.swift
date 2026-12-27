import CoreGraphics
import Foundation
import ScreenCaptureKit

/// ScreenCaptureKit 调用看门狗：拦截 `replayd` 卡死引起的请求堆积，
/// 并在单次调用超时或连续失败时提供指数退避与单次告警。
public final class ScreenCaptureWatchdog: @unchecked Sendable {
    public static let shared = ScreenCaptureWatchdog()
    public static let defaultBusyAfter: TimeInterval = 8
    public static let defaultOperationTimeout: TimeInterval = 15
    public static let defaultWedgedAfter: TimeInterval = 45
    private static let backoffSchedule: [TimeInterval] = [30, 60, 120, 300]

    private let lock = NSLock()
    private let busyAfter: TimeInterval
    private let operationTimeout: TimeInterval
    private let wedgedAfter: TimeInterval
    private let now: @Sendable () -> Date
    private var inFlight: [UInt64: (operation: String, since: Date)] = [:]
    private var nextID: UInt64 = 0
    private var consecutiveTimeouts = 0
    private var backoffUntil: Date = .distantPast
    private var warnedWedged = false

    public init(
        busyAfter: TimeInterval = ScreenCaptureWatchdog.defaultBusyAfter,
        operationTimeout: TimeInterval = ScreenCaptureWatchdog.defaultOperationTimeout,
        wedgedAfter: TimeInterval = ScreenCaptureWatchdog.defaultWedgedAfter,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.busyAfter = busyAfter
        self.operationTimeout = operationTimeout
        self.wedgedAfter = wedgedAfter
        self.now = now
    }

    public func oldestInFlight() -> (operation: String, age: TimeInterval)? {
        let currentTime = now()
        lock.lock()
        defer { lock.unlock() }
        guard let oldest = inFlight.values.min(by: { $0.since < $1.since }) else { return nil }
        return (oldest.operation, currentTime.timeIntervalSince(oldest.since))
    }

    public var isWedged: Bool {
        guard let oldest = oldestInFlight() else { return false }
        return oldest.age >= wedgedAfter
    }

    public var currentBackoffSeconds: TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        guard consecutiveTimeouts > 0 else { return 0 }
        let index = min(consecutiveTimeouts - 1, Self.backoffSchedule.count - 1)
        return Self.backoffSchedule[index]
    }

    public func begin(_ operation: String, refuseWhenBusy: Bool = true) throws -> UInt64 {
        let currentTime = now()
        var wedgeWarning: String?
        let id: UInt64
        lock.lock()
        if let oldest = inFlight.values.min(by: { $0.since < $1.since }) {
            let age = currentTime.timeIntervalSince(oldest.since)
            if age >= wedgedAfter && !warnedWedged {
                warnedWedged = true
                wedgeWarning = "屏幕捕获服务响应异常（\(oldest.operation) 已持续 \(Int(age)) 秒），已暂停新截图请求。"
            }
            if refuseWhenBusy && age >= busyAfter {
                lock.unlock()
                if let wedgeWarning {
                    CollectorDiagnostics.warn(wedgeWarning)
                    DiagnosticLedger.append(waypoint: .ocrTimeout, receipt: .failed)
                }
                throw WindowTextReader.ReadError.captureBusy(
                    "\(oldest.operation) 已运行 \(Int(age)) 秒"
                )
            }
        }
        if refuseWhenBusy && currentTime < backoffUntil {
            let remaining = Int(ceil(backoffUntil.timeIntervalSince(currentTime)))
            lock.unlock()
            throw WindowTextReader.ReadError.captureBusy("冷却退避中，剩余 \(remaining) 秒")
        }
        nextID &+= 1
        id = nextID
        inFlight[id] = (operation, currentTime)
        lock.unlock()
        if let wedgeWarning {
            CollectorDiagnostics.warn(wedgeWarning)
            DiagnosticLedger.append(waypoint: .ocrTimeout, receipt: .failed)
        }
        return id
    }

    public func markTimedOut(operation: String) -> TimeInterval {
        let currentTime = now()
        lock.lock()
        consecutiveTimeouts += 1
        let index = min(consecutiveTimeouts - 1, Self.backoffSchedule.count - 1)
        let delay = Self.backoffSchedule[index]
        backoffUntil = currentTime.addingTimeInterval(delay)
        lock.unlock()
        CollectorDiagnostics.warn("屏幕捕获超时（\(operation)），已退避 \(Int(delay)) 秒。")
        DiagnosticLedger.append(waypoint: .ocrTimeout, receipt: .failed)
        return delay
    }

    public func end(_ id: UInt64, succeeded: Bool) {
        lock.lock()
        inFlight[id] = nil
        if succeeded {
            consecutiveTimeouts = 0
            backoffUntil = .distantPast
            warnedWedged = false
        } else if inFlight.isEmpty {
            warnedWedged = false
        }
        lock.unlock()
    }

    public func reset() {
        lock.lock()
        inFlight.removeAll()
        consecutiveTimeouts = 0
        backoffUntil = .distantPast
        warnedWedged = false
        lock.unlock()
    }

    private final class ResumeGate<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var finished = false
        private let continuation: CheckedContinuation<T, Error>

        init(_ continuation: CheckedContinuation<T, Error>) {
            self.continuation = continuation
        }

        func resume(_ result: Result<T, Error>) -> Bool {
            lock.lock()
            guard !finished else {
                lock.unlock()
                return false
            }
            finished = true
            lock.unlock()
            continuation.resume(with: result)
            return true
        }
    }

    /// 让异步捕获与超时计时竞争，确保底层 `replayd` 永不返回时调用方仍可及时恢复。
    public func run<T: Sendable>(
        operation: String,
        timeout: TimeInterval? = nil,
        refuseWhenBusy: Bool = true,
        _ body: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let id = try begin(operation, refuseWhenBusy: refuseWhenBusy)
        let effectiveTimeout = timeout ?? operationTimeout
        return try await withCheckedThrowingContinuation { continuation in
            let gate = ResumeGate(continuation)
            let work = Task.detached(priority: .utility) { [weak self] in
                do {
                    let value = try await body()
                    self?.end(id, succeeded: true)
                    _ = gate.resume(.success(value))
                } catch {
                    self?.end(id, succeeded: false)
                    _ = gate.resume(.failure(error))
                }
            }
            let nanos = UInt64(max(0.05, effectiveTimeout) * 1_000_000_000)
            Task.detached(priority: .utility) { [weak self] in
                try? await Task.sleep(nanoseconds: nanos)
                if gate.resume(.failure(WindowTextReader.ReadError.captureTimedOut(operation))) {
                    _ = self?.markTimedOut(operation: operation)
                    work.cancel()
                }
            }
        }
    }
}

/// 缓存短周期内的 `SCShareableContent` 枚举结果并合并并发查询，
/// 避免每次窗口文字识别都惊动 WindowServer 并刷写系统统一日志。
@available(macOS 14, *)
actor ShareableContentCache {
    static let shared = ShareableContentCache()
    private static let windowTTL: TimeInterval = 2.0

    private final class Snapshot: @unchecked Sendable {
        let content: SCShareableContent
        let candidates: [WindowCandidate]

        init(_ content: SCShareableContent) {
            self.content = content
            self.candidates = content.windows.map {
                WindowCandidate(
                    id: $0.windowID,
                    pid: $0.owningApplication?.processID,
                    layer: $0.windowLayer,
                    frame: $0.frame,
                    title: $0.title
                )
            }
        }
    }

    private final class CapturePayload: @unchecked Sendable {
        let window: SCWindow
        let configuration: SCStreamConfiguration

        init(window: SCWindow, configuration: SCStreamConfiguration) {
            self.window = window
            self.configuration = configuration
        }
    }

    private var cached: Snapshot?
    private var fetchedAt: Date = .distantPast
    private var inFlight: Task<Snapshot, Error>?

    func invalidate() {
        cached = nil
        fetchedAt = .distantPast
    }

    private func load(forceRefresh: Bool, watchdog: ScreenCaptureWatchdog) async throws -> Snapshot {
        if !forceRefresh, let cached, Date().timeIntervalSince(fetchedAt) < Self.windowTTL {
            return cached
        }
        if let inFlight {
            return try await inFlight.value
        }
        let task = Task<Snapshot, Error> {
            try await watchdog.run(operation: "enumerate") {
                Snapshot(try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true))
            }
        }
        inFlight = task
        defer { inFlight = nil }
        do {
            let snapshot = try await task.value
            cached = snapshot
            fetchedAt = Date()
            return snapshot
        } catch {
            invalidate()
            throw error
        }
    }

    func captureWindow(
        pid: Int32,
        windowID: UInt32?,
        frame: CGRect?,
        title: String?,
        watchdog: ScreenCaptureWatchdog,
        isAllowed: @escaping @Sendable () async -> Bool,
        validateWindow: @escaping @Sendable () async -> Bool
    ) async throws -> (image: CGImage, windowID: UInt32)? {
        for attempt in 0..<2 {
            let snapshot = try await load(forceRefresh: attempt > 0, watchdog: watchdog)
            guard let matchedID = WindowTextReader.matchingWindow(
                in: snapshot.candidates,
                pid: pid,
                windowID: windowID,
                frame: frame,
                title: title
            ) else {
                if attempt == 0 {
                    invalidate()
                    continue
                }
                return nil
            }
            guard let window = snapshot.content.windows.first(where: { $0.windowID == matchedID }) else {
                invalidate()
                continue
            }
            let configuration = SCStreamConfiguration()
            configuration.width = min(2400, Int(window.frame.width * 2))
            configuration.height = max(1, Int(Double(configuration.width) * window.frame.height / max(1, window.frame.width)))
            configuration.showsCursor = false
            guard await validateWindow(), await isAllowed(), !FrontmostApplication.secureInputState() else {
                return nil
            }
            let payload = CapturePayload(window: window, configuration: configuration)
            do {
                let image = try await watchdog.run(operation: "capture") {
                    try await SCScreenshotManager.captureImage(
                        contentFilter: SCContentFilter(desktopIndependentWindow: payload.window),
                        configuration: payload.configuration
                    )
                }
                return (image, window.windowID)
            } catch {
                invalidate()
                throw error
            }
        }
        return nil
    }
}
