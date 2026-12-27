import AppKit
import ScreenCaptureKit
import Vision

public enum WindowTextReader {
    public struct Result: Sendable {
        public var text: String
        public var windowID: UInt32
        public init(text: String, windowID: UInt32) {
            self.text = text
            self.windowID = windowID
        }
    }

    public enum ReadError: Error, CustomStringConvertible, Equatable {
        case permission
        case systemVersion
        case captureBusy(String)
        case captureTimedOut(String)

        public var description: String {
            switch self {
            case .permission: return "缺少屏幕录制权限，请在系统设置中授权采集程序后重启。"
            case .systemVersion: return "窗口文字识别需要 macOS 14 或更高版本。"
            case .captureBusy(let detail): return "屏幕捕获繁忙，已跳过本次识别（\(detail)）。"
            case .captureTimedOut(let detail): return "屏幕捕获超时（\(detail)），已进入退避。"
            }
        }
    }

    typealias Candidate = WindowCandidate

    static func matchingWindow(in candidates: [Candidate], pid: Int32, windowID: UInt32?,
                               frame: CGRect?, title: String?) -> UInt32? {
        let eligible = candidates.filter { $0.frame.width >= 200 && $0.frame.height >= 150 }
        return Candidate.match(in: eligible, pid: pid, windowID: windowID, frame: frame, title: { title })
    }

    public static func read(pid: Int32, windowID: UInt32?, frame: CGRect? = nil, title: String? = nil,
                            isAllowed: @escaping @Sendable () async -> Bool = { true },
                            validateWindow: @escaping @Sendable () async -> Bool = { true },
                            watchdog: ScreenCaptureWatchdog = .shared,
                            mirrorMonitor: IPhoneMirroringMonitor = .shared) async throws -> Result? {
        guard windowID != nil || frame != nil else { return nil }
        guard await isAllowed(), !FrontmostApplication.secureInputState() else { return nil }
        if mirrorMonitor.isRunning() {
            DiagnosticLedger.append(waypoint: .ocrMirrorSkip, receipt: .ok)
            return nil
        }
        await MainActor.run { _ = NSApplication.shared }
        guard #available(macOS 14, *) else { throw ReadError.systemVersion }
        guard CGPreflightScreenCaptureAccess() else { throw ReadError.permission }
        guard let captured = try await ShareableContentCache.shared.captureWindow(
            pid: pid,
            windowID: windowID,
            frame: frame,
            title: title,
            watchdog: watchdog,
            isAllowed: isAllowed,
            validateWindow: validateWindow
        ) else { return nil }
        try Task.checkCancellation()
        guard await isAllowed(), !FrontmostApplication.secureInputState() else { return nil }
        let text = try await Task.detached(priority: .utility) { () -> String? in
            guard await isAllowed(), !FrontmostApplication.secureInputState() else { return nil }
            return try recognize(captured.image)
        }.value
        guard let text, await isAllowed(), !FrontmostApplication.secureInputState() else { return nil }
        DiagnosticLedger.append(waypoint: .ocrRead, receipt: .ok)
        return Result(text: text, windowID: captured.windowID)
    }

    static func recognize(_ image: CGImage) throws -> String {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["zh-Hans", "ja-JP", "en-US"]
        request.automaticallyDetectsLanguage = true
        request.usesLanguageCorrection = true
        try VNImageRequestHandler(cgImage: image).perform([request])
        return String((request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
            .joined(separator: "\n").prefix(12000))
    }
}

/// 监听 iPhone Mirroring（`com.apple.ScreenContinuity`）是否运行；
/// 该应用运行期间触发屏幕捕获可能会让手机端弹出截屏转发提示。
public final class IPhoneMirroringMonitor: @unchecked Sendable {
    public static let bundleID = "com.apple.ScreenContinuity"
    public static let shared = IPhoneMirroringMonitor()
    private static let recheckInterval: TimeInterval = 30

    private let lock = NSLock()
    private let checkRunning: @Sendable () -> Bool
    private let now: @Sendable () -> Date
    private var lastKnownRunning = false
    private var lastCheckedAt: Date = .distantPast

    public init(
        checkRunning: @escaping @Sendable () -> Bool = {
            NSWorkspace.shared.runningApplications.contains { $0.bundleIdentifier == bundleID }
        },
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.checkRunning = checkRunning
        self.now = now
    }

    public func noteFrontmost(bundleID: String?) {
        guard bundleID == Self.bundleID else { return }
        lock.lock()
        lastKnownRunning = true
        lastCheckedAt = now()
        lock.unlock()
    }

    public func isRunning() -> Bool {
        let current = now()
        lock.lock()
        if !lastKnownRunning && current.timeIntervalSince(lastCheckedAt) < Self.recheckInterval {
            lock.unlock()
            return false
        }
        lock.unlock()
        let running = checkRunning()
        lock.lock()
        lastKnownRunning = running
        lastCheckedAt = current
        lock.unlock()
        return running
    }
}

/// 读取在后台执行；取消后的结果不能写入已经切换或暂停的采集上下文。
@MainActor public final class WindowTextSampler {
    public typealias Read = @Sendable (CollectionSession.WindowTextContext) async throws -> WindowTextReader.Result?
    private static let maxDeferSeconds: TimeInterval = 5
    private var task: Task<Void, Never>?
    private var context: CollectionSession.WindowTextContext?
    private var nextRead = Date.distantPast
    private var deferStartedAt: Date?
    private var lastError: String?
    private var consecutiveFailures = 0

    public init() {}

    public func cancel() {
        task?.cancel()
        task = nil
        context = nil
        nextRead = .distantPast
        deferStartedAt = nil
    }

    public func update(_ candidate: CollectionSession.WindowTextContext?, now: Date = Date(),
                       interval: TimeInterval = 30,
                       shouldDefer: Bool = false,
                       read: @escaping Read,
                       accept: @escaping (CollectionSession.WindowTextContext, WindowTextReader.Result) -> Void) {
        if candidate != context {
            cancel()
            context = candidate
        }
        guard let candidate, task == nil, now >= nextRead else { return }
        // 输入期间暂缓启动新 OCR，避免卡顿；连续让行达到上限后仍放行一次。
        if shouldDefer {
            let started = deferStartedAt ?? now
            deferStartedAt = started
            if now.timeIntervalSince(started) < Self.maxDeferSeconds {
                return
            }
        }
        deferStartedAt = nil
        nextRead = now.addingTimeInterval(max(1, interval))
        task = Task { [weak self] in
            var retryDelay = max(1, interval)
            do {
                let result = try await read(candidate)
                guard !Task.isCancelled, let self, self.context == candidate else { return }
                self.lastError = nil
                self.consecutiveFailures = 0
                if let result { accept(candidate, result) }
            } catch {
                guard !Task.isCancelled, let self, self.context == candidate else { return }
                self.consecutiveFailures += 1
                let multiplier = min(4.0, pow(2.0, Double(min(self.consecutiveFailures - 1, 2))))
                retryDelay = max(retryDelay, 30 * multiplier)
                let message = "窗口文字识别失败：\(error)"
                if message != self.lastError {
                    CollectorDiagnostics.warn(message)
                }
                self.lastError = message
            }
            if let self, self.context == candidate {
                self.task = nil
                self.nextRead = Date().addingTimeInterval(retryDelay)
            }
        }
    }
}
