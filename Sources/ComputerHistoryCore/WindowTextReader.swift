import AppKit
import ScreenCaptureKit
import Vision

public enum WindowTextReader {
    public struct Result: Sendable {
        public var text: String
        public var windowID: UInt32
        public init(text: String, windowID: UInt32) { self.text = text; self.windowID = windowID }
    }

    public enum ReadError: Error, CustomStringConvertible {
        case permission, systemVersion
        public var description: String {
            switch self {
            case .permission: return "缺少屏幕录制权限，请在系统设置中授权采集程序后重启。"
            case .systemVersion: return "窗口文字识别需要 macOS 14 或更高版本。"
            }
        }
    }

    struct Candidate {
        let id: UInt32
        let pid: Int32?
        let layer: Int
        let frame: CGRect
        let title: String?
    }

    static func matchingWindow(in candidates: [Candidate], pid: Int32, windowID: UInt32?,
                               frame: CGRect?, title: String?) -> UInt32? {
        let eligible = candidates.filter {
            $0.pid == pid && $0.layer == 0 && $0.frame.width >= 200 && $0.frame.height >= 150
        }
        if let windowID { return eligible.first { $0.id == windowID }?.id }
        guard let frame else { return nil }
        // AX and the window server can round frame edges differently across displays.
        let matches = eligible.filter {
            let candidate = $0.frame
            return abs(candidate.minX - frame.minX) <= 2 && abs(candidate.minY - frame.minY) <= 2
                && abs(candidate.maxX - frame.maxX) <= 2 && abs(candidate.maxY - frame.maxY) <= 2
        }
        if matches.count == 1 { return matches[0].id }
        guard let title, !title.isEmpty else { return nil }
        let titled = matches.filter { $0.title == title }
        return titled.count == 1 ? titled[0].id : nil
    }

    public static func read(pid: Int32, windowID: UInt32?, frame: CGRect? = nil, title: String? = nil,
                            isAllowed: @escaping @Sendable () async -> Bool = { true },
                            validateWindow: @escaping @Sendable () async -> Bool = { true }) async throws -> Result? {
        guard windowID != nil || frame != nil else { return nil }
        guard await isAllowed(), !FrontmostApplication.secureInputState() else { return nil }
        await MainActor.run { _ = NSApplication.shared }
        guard #available(macOS 14, *) else { throw ReadError.systemVersion }
        guard CGPreflightScreenCaptureAccess() else { throw ReadError.permission }
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        let candidates = content.windows.map {
            Candidate(id: $0.windowID, pid: $0.owningApplication?.processID, layer: $0.windowLayer,
                      frame: $0.frame, title: $0.title)
        }
        guard let matchedID = matchingWindow(in: candidates, pid: pid, windowID: windowID, frame: frame, title: title),
              let window = content.windows.first(where: { $0.windowID == matchedID }) else { return nil }
        let configuration = SCStreamConfiguration()
        configuration.width = min(2400, Int(window.frame.width * 2))
        configuration.height = Int(Double(configuration.width) * window.frame.height / window.frame.width)
        configuration.showsCursor = false
        guard await validateWindow(), await isAllowed(), !FrontmostApplication.secureInputState() else { return nil }
        let image = try await SCScreenshotManager.captureImage(
            contentFilter: SCContentFilter(desktopIndependentWindow: window), configuration: configuration)
        try Task.checkCancellation()
        guard await isAllowed(), !FrontmostApplication.secureInputState() else { return nil }
        let text = try await Task.detached(priority: .utility) { () -> String? in
            guard await isAllowed(), !FrontmostApplication.secureInputState() else { return nil }
            return try recognize(image)
        }.value
        guard let text, await isAllowed(), !FrontmostApplication.secureInputState() else { return nil }
        return Result(text: text, windowID: window.windowID)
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

/// 读取在后台执行；取消后的结果不能写入已经切换或暂停的采集上下文。
@MainActor public final class WindowTextSampler {
    public typealias Read = @Sendable (CollectionSession.WindowTextContext) async throws -> WindowTextReader.Result?
    private var task: Task<Void, Never>?
    private var context: CollectionSession.WindowTextContext?
    private var nextRead = Date.distantPast
    private var lastError: String?

    public init() {}

    public func cancel() {
        task?.cancel()
        task = nil
        context = nil
        nextRead = .distantPast
    }

    public func update(_ candidate: CollectionSession.WindowTextContext?, now: Date = Date(),
                       read: @escaping Read,
                       accept: @escaping (CollectionSession.WindowTextContext, WindowTextReader.Result) -> Void) {
        if candidate != context {
            cancel()
            context = candidate
        }
        guard let candidate, task == nil, now >= nextRead else { return }
        nextRead = now.addingTimeInterval(30)
        task = Task { [weak self] in
            do {
                let result = try await read(candidate)
                guard !Task.isCancelled, let self, self.context == candidate else { return }
                self.lastError = nil
                if let result { accept(candidate, result) }
            } catch {
                guard !Task.isCancelled, let self, self.context == candidate else { return }
                let message = "窗口文字识别失败：\(error)"
                if message != self.lastError { FileHandle.standardError.write(Data((message + "\n").utf8)) }
                self.lastError = message
            }
            if let self, self.context == candidate {
                self.task = nil
                self.nextRead = Date().addingTimeInterval(30)
            }
        }
    }
}
