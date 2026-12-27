import Foundation

/// 最近一次模型总结请求的成功/降级/故障状态与分级通知去噪记录（`model-health.json`）。
public struct ModelHealth: Codable, Sendable, Equatable {
    public enum FailureKind: String, Codable, Sendable {
        case hard
        case transient
    }

    public static let transientNotifyThreshold = 3

    public var updatedAt: Date
    public var error: String?
    public var usedFallback: Bool
    public var lastNotification: Date?
    public var failureKind: FailureKind? = nil
    public var consecutiveFailures: Int? = nil
    public var notifiedForCurrentStreak: Bool? = nil
    public var configFingerprint: String? = nil

    public static func load(root: URL) -> Self? {
        let file = root.appendingPathComponent("model-health.json")
        let decoder = EventStreamJSON.makeDecoder(acceptingLegacyNumericDates: true)
        guard let data = try? Data(contentsOf: file) else { return nil }
        return try? decoder.decode(Self.self, from: data)
    }

    static func classify(error: Error) -> FailureKind {
        if case DeepSeekClient.ClientError.missingAPIKey = error { return .hard }
        if case DeepSeekClient.ClientError.http(let status, _) = error {
            if status == 401 || status == 403 || status == 404 { return .hard }
            return .transient
        }
        return .transient
    }

    static func sanitizeMessage(_ message: String) -> String {
        let singleLine = message
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return SensitiveTextRedactor.sanitizeErrorURLs(singleLine)
    }

    /// 明确拒绝（401/403/404/缺密钥）首次失败即通知；瞬时故障连续 3 次才通知。
    /// 同一串连续失败最多通知一次，直到成功或更换模型配置后重置。
    static func record(
        root: URL,
        error: String?,
        usedFallback: Bool,
        failureKind: FailureKind? = nil,
        configFingerprint: String? = nil,
        now: Date = Date()
    ) throws {
        let previous = load(root: root)
        let configChanged = configFingerprint != nil
            && previous?.configFingerprint != nil
            && previous?.configFingerprint != configFingerprint
        let previousStreak = configChanged ? 0 : (previous?.consecutiveFailures ?? 0)
        let alreadyNotified = configChanged ? false : (previous?.notifiedForCurrentStreak ?? false)

        let sanitizedError = error.map(sanitizeMessage)
        let streak: Int
        let effectiveKind: FailureKind?
        let shouldNotify: Bool
        let nextNotified: Bool

        if sanitizedError != nil {
            streak = previousStreak + 1
            effectiveKind = failureKind ?? .transient
            let threshold = effectiveKind == .hard ? 1 : transientNotifyThreshold
            shouldNotify = !alreadyNotified && streak >= threshold
            nextNotified = alreadyNotified || shouldNotify
        } else {
            streak = 0
            effectiveKind = nil
            shouldNotify = false
            nextNotified = false
        }

        let state = Self(
            updatedAt: now,
            error: sanitizedError,
            usedFallback: usedFallback,
            lastNotification: shouldNotify ? now : previous?.lastNotification,
            failureKind: effectiveKind,
            consecutiveFailures: streak,
            notifiedForCurrentStreak: nextNotified,
            configFingerprint: configFingerprint ?? previous?.configFingerprint
        )
        let target = root.appendingPathComponent("model-health.json")
        try EventStreamJSON.makeEncoder()
            .encode(state)
            .write(to: target, options: .atomic)

        if shouldNotify, ProcessInfo.processInfo.environment["COMPUTER_HISTORY_NOTIFICATIONS"] != "0" {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            let body = effectiveKind == .hard
                ? "模型请求被拒绝或配置失效，请在总结用量中查看错误并检查模型设置。"
                : "模型请求已连续失败 \(streak) 次，请在总结用量中查看错误。"
            let script = "display notification \"\(body)\" with title \"计算机历史\""
            process.arguments = ["-e", script]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try? SupervisedLifetime.startHelper(process)
        }
    }
}
