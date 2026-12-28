import Darwin
import Foundation

/// 封闭词表足迹地点：仅记录受控系统状态节点，不保存正文、标题、URL、路径或密钥。
public enum DiagnosticWaypoint: String, Codable, Sendable, CaseIterable {
    case collectorStart = "collector_start"
    case collectorStop = "collector_stop"
    case axRead = "ax_read"
    case axBackoff = "ax_backoff"
    case ocrRead = "ocr_read"
    case ocrTimeout = "ocr_timeout"
    case ocrMirrorSkip = "ocr_mirror_skip"
    case inputTap = "input_tap"
    case powerPace = "power_pace"
    case memorize = "memorize"
    case narrative = "narrative"
    case report = "report"
    case memorySleep = "memory_sleep"
    case searchIndex = "search_index"
    case backup = "backup"
}

/// 诚实回执标记：默认未知，拿到真实回执才升为成功；合并时只降不升（✓ → ? → !）。
public enum DiagnosticReceipt: String, Codable, Sendable {
    case ok = "ok"
    case unknown = "unknown"
    case failed = "failed"

    public var symbol: String {
        switch self {
        case .ok: return "✓"
        case .unknown: return "?"
        case .failed: return "!"
        }
    }

    private var severity: Int {
        switch self {
        case .ok: return 0
        case .unknown: return 1
        case .failed: return 2
        }
    }

    public func merged(with other: Self) -> Self {
        other.severity > severity ? other : self
    }
}

/// 封闭词表脱敏足迹条目（分钟级 UTC 时间戳，避免细粒度行为指纹）。
public struct DiagnosticEntry: Codable, Sendable, Equatable {
    public var minute: String
    public var waypoint: DiagnosticWaypoint
    public var receipt: DiagnosticReceipt

    public init(at date: Date = Date(), waypoint: DiagnosticWaypoint, receipt: DiagnosticReceipt) {
        self.minute = Self.minuteStamp(from: date)
        self.waypoint = waypoint
        self.receipt = receipt
    }

    public static func minuteStamp(from date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        return String(
            format: "%04d-%02d-%02dT%02d:%02dZ",
            parts.year ?? 1970,
            parts.month ?? 1,
            parts.day ?? 1,
            parts.hour ?? 0,
            parts.minute ?? 0
        )
    }

    public var line: String {
        "\(minute)  \(waypoint.rawValue) \(receipt.symbol)"
    }
}

/// 本机只追加、无自动上传通道的脱敏足迹账本（`diagnostics-ledger.jsonl`）。
public enum DiagnosticLedger {
    private final class RootBox: @unchecked Sendable {
        private let lock = NSLock()
        private var url: URL?

        func get() -> URL? {
            lock.lock()
            defer { lock.unlock() }
            return url
        }

        func set(_ newValue: URL?) {
            lock.lock()
            url = newValue
            lock.unlock()
        }
    }

    public static let fileName = "diagnostics-ledger.jsonl"
    public static let maxEntries = 500
    public static let trimThresholdBytes = 64 * 1024
    private static let lock = NSLock()
    private static let activeRoot = RootBox()

    public static func configure(root: URL?) {
        activeRoot.set(root)
    }

    public static func fileURL(root: URL) -> URL {
        root.appendingPathComponent(fileName)
    }

    public static func append(
        waypoint: DiagnosticWaypoint,
        receipt: DiagnosticReceipt,
        root: URL? = nil,
        at date: Date = Date()
    ) {
        guard let targetRoot = root ?? activeRoot.get() else { return }
        appendLocked(waypoint: waypoint, receipt: receipt, root: targetRoot, at: date)
    }

    private static func appendLocked(
        waypoint: DiagnosticWaypoint,
        receipt: DiagnosticReceipt,
        root: URL,
        at date: Date
    ) {
        lock.lock()
        defer { lock.unlock() }
        let file = fileURL(root: root)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let entry = DiagnosticEntry(at: date, waypoint: waypoint, receipt: receipt)
        guard var data = try? encoder.encode(entry) else { return }
        data.append(0x0A)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let fd = open(file.path, O_APPEND | O_CREAT | O_WRONLY | O_CLOEXEC, 0o600)
        if fd >= 0 {
            data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var written = 0
                while written < raw.count {
                    let result = write(fd, base.advanced(by: written), raw.count - written)
                    if result <= 0 { break }
                    written += result
                }
            }
            var info = stat()
            let shouldTrim = fstat(fd, &info) == 0 && info.st_size > trimThresholdBytes
            close(fd)
            if shouldTrim {
                trimUnlocked(root: root)
            }
        }
    }

    private static func trimUnlocked(root: URL) {
        let file = fileURL(root: root)
        var entries = loadUnlocked(root: root)
        guard entries.count > maxEntries else { return }
        entries = Array(entries.suffix(maxEntries))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let lines = entries.compactMap { entry -> String? in
            guard let data = try? encoder.encode(entry) else { return nil }
            return String(decoding: data, as: UTF8.self)
        }
        guard !lines.isEmpty else { return }
        try? Data((lines.joined(separator: "\n") + "\n").utf8).write(to: file, options: .atomic)
    }

    public static func load(root: URL) -> [DiagnosticEntry] {
        lock.lock()
        defer { lock.unlock() }
        return loadUnlocked(root: root)
    }

    private static func loadUnlocked(root: URL) -> [DiagnosticEntry] {
        let file = fileURL(root: root)
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return [] }
        let decoder = JSONDecoder()
        return text.split(separator: "\n").compactMap { line in
            try? decoder.decode(DiagnosticEntry.self, from: Data(line.utf8))
        }
    }
}

/// 生成可直接用于公开 Issue 反馈的全脱敏诊断摘要，不含正文、标题、URL、路径或密钥。
public enum DiagnosticReport {
    public static func render(
        root: URL,
        now: Date = Date(),
        cachedStatusData: CollectorStatus.DataStats? = nil
    ) -> String {
        let osVersion = ProcessInfo.processInfo.operatingSystemVersionString
        #if arch(arm64)
        let architecture = "arm64"
        #elseif arch(x86_64)
        let architecture = "x86_64"
        #else
        let architecture = "unknown"
        #endif
        let permissions = PermissionStatus.current()
        let resource = SystemResourceState.current()
        let collectorRunning = CollectorProcessLease.runningIdentity(root: root) != nil
        let supervisorRunning = CollectorProcessLease.runningIdentity(root: root, role: .supervisor) != nil
        let inputStatus = InputListeningStatus.load(root: root)
        let statusData = cachedStatusData ?? CollectorStatus.read(root: root).data
        let health = ModelHealth.load(root: root)
        let entries = DiagnosticLedger.load(root: root).suffix(30)

        var lines: [String] = [
            "# ComputerHistory 脱敏诊断摘要",
            "版本：\(AppVersion.diagnosticDescription)",
            "生成时间：\(DiagnosticEntry.minuteStamp(from: now))",
            "系统：\(osVersion) (\(architecture))",
            "电源与散热：\(resource.summary)",
            "权限：accessibility=\(permissions.accessibility) "
                + "input=\(permissions.inputMonitoring) screen=\(permissions.screenRecording)",
            "进程：supervisor=\(supervisorRunning) collector=\(collectorRunning)",
            "输入监听：enabled=\(inputStatus?.enabled ?? false) keyboard=\(inputStatus?.keyboard ?? false)",
            "数据概况：segments=\(statusData.segmentCount) events=\(statusData.eventCount) incomplete=\(statusData.eventCountIncomplete)",
            "占用空间：\(statusData.bytes / 1_048_576) MiB",
            renderModelHealth(health),
            "",
            "## 最近封闭词表足迹（最多 30 条）",
        ]
        if entries.isEmpty {
            lines.append("（暂无记录）")
        } else {
            lines.append(contentsOf: entries.map(\.line))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private static func renderModelHealth(_ health: ModelHealth?) -> String {
        guard let health else { return "模型健康：尚无记录" }
        let status = health.error == nil ? "ok" : "error"
        let kind = health.failureKind?.rawValue ?? "none"
        let streak = health.consecutiveFailures ?? 0
        let notified = health.notifiedForCurrentStreak ?? false
        return "模型健康：status=\(status) kind=\(kind) streak=\(streak) fallback=\(health.usedFallback) notified=\(notified)"
    }
}
