import Foundation

/// 最近一次模型总结请求的成功/降级/故障状态与节流系统通知记录（`model-health.json`）。
public struct ModelHealth: Codable, Sendable {
    public var updatedAt: Date
    public var error: String?
    public var usedFallback: Bool
    public var lastNotification: Date?

    public static func load(root: URL) -> Self? {
        let file = root.appendingPathComponent("model-health.json")
        let decoder = EventStreamJSON.makeDecoder(acceptingLegacyNumericDates: true)
        guard let data = try? Data(contentsOf: file) else { return nil }
        return try? decoder.decode(Self.self, from: data)
    }

    static func record(root: URL, error: String?, usedFallback: Bool) throws {
        let previous = load(root: root)
        let now = Date()
        let notify = error != nil && now.timeIntervalSince(previous?.lastNotification ?? .distantPast) > 900
        let state = Self(
            updatedAt: now,
            error: error,
            usedFallback: usedFallback,
            lastNotification: notify ? now : previous?.lastNotification
        )
        let target = root.appendingPathComponent("model-health.json")
        try EventStreamJSON.makeEncoder(preservingSubseconds: true)
            .encode(state)
            .write(to: target, options: .atomic)

        if notify, ProcessInfo.processInfo.environment["COMPUTER_HISTORY_NOTIFICATIONS"] != "0" {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            let script = "display notification \"模型请求未能完成，请在总结用量中查看错误并检查模型设置。\" with title \"计算机历史\""
            process.arguments = ["-e", script]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try? SupervisedLifetime.startHelper(process)
        }
    }
}
