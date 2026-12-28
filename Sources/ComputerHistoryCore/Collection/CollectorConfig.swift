import Foundation
import CoreFoundation

/// 采集器运行配置。
///
/// 从 `~/.computer-history/config.json` 读取；文件不存在时用默认值并写出模板，
/// 便于使用者发现可调项。字段缺失一律取默认值——配置文件向前兼容，
/// 不会因新增字段而失效。
public struct CollectorConfig: Sendable {

    /// 归档压缩格式（默认 `gzip` 兼容旧版工具，可选内置 `xz` 降低磁盘占用）。
    public enum ArchiveCompression: String, Codable, Sendable, CaseIterable {
        case gzip = "gzip"
        case xz = "xz"

        public var label: String {
            switch self {
            case .gzip: return "gzip（默认，兼容旧版）"
            case .xz: return "xz（更高压缩率，内置 LZMA）"
            }
        }
    }

    /// 底层段目录与诊断足迹的时间戳时区模式（默认 UTC，可选带偏移本地时间）。
    public enum SegmentDirectoryTimeZone: String, Codable, Sendable, CaseIterable {
        case utc = "utc"
        case local = "local"

        public var label: String {
            switch self {
            case .utc: return "UTC（默认，...Z）"
            case .local: return "本地时间带偏移（...+0800）"
            }
        }
    }

    /// 观测策略：决定哪些应用与域名被采集。
    public var policy: ObservationPolicy

    /// AX 树单帧节点上限。
    public var maxNodesPerSnapshot: Int

    /// 落盘保留策略。
    public var retention: Retention

    /// 日志文件大小上限，超出即截断重开。
    public var maxLogBytes: Int
    public var windowTextApplications: [String]
    public var windowTextDisabledApplications: [String]
    public var activityWatchEnabled: Bool
    public var archiveCompression: ArchiveCompression
    public var segmentDirectoryTimeZone: SegmentDirectoryTimeZone
    public var redaction: SensitiveTextRedactor.Config

    public struct Retention: Sendable {
        /// 数据中心（`segments/`）总字节上限。超出后由旧到新删除整个 segment。
        public var maxTotalBytes: Int
        /// segment 最长保留天数。0 表示不按时间清理。
        public var maxAgeDays: Int
        public var unsummarizedMaxAgeDays: Int
        /// 请求台账（`requests/`）最长保留天数。0 表示不按时间清理。
        public var requestsMaxAgeDays: Int
        /// 请求台账（`requests/`）总字节上限。0 表示不按容量清理。
        public var requestsMaxTotalBytes: Int
        /// 十分钟记忆（`memories/`）最长保留天数。0 表示不按时间清理。
        public var memoriesMaxAgeDays: Int
        /// 报告与导出（`reports/`、`exports/`）最长保留天数。0 表示不按时间清理。
        public var reportsMaxAgeDays: Int
        /// 行为归档（`behavior-rollup.jsonl`）最长保留天数。0 表示不按时间清理。
        public var behaviorRollupMaxAgeDays: Int

        public init(
            maxTotalBytes: Int = 2 * 1024 * 1024 * 1024,
            maxAgeDays: Int = 14,
            unsummarizedMaxAgeDays: Int = 7,
            requestsMaxAgeDays: Int = 0,
            requestsMaxTotalBytes: Int = 0,
            memoriesMaxAgeDays: Int = 0,
            reportsMaxAgeDays: Int = 0,
            behaviorRollupMaxAgeDays: Int = 0
        ) {
            self.maxTotalBytes = maxTotalBytes
            self.maxAgeDays = maxAgeDays
            self.unsummarizedMaxAgeDays = unsummarizedMaxAgeDays
            self.requestsMaxAgeDays = requestsMaxAgeDays
            self.requestsMaxTotalBytes = requestsMaxTotalBytes
            self.memoriesMaxAgeDays = memoriesMaxAgeDays
            self.reportsMaxAgeDays = reportsMaxAgeDays
            self.behaviorRollupMaxAgeDays = behaviorRollupMaxAgeDays
        }
    }

    public init(
        policy: ObservationPolicy = .conservative,
        maxNodesPerSnapshot: Int = 4000,
        retention: Retention = .init(),
        maxLogBytes: Int = 8 * 1024 * 1024,
        windowTextApplications: [String] = [],
        windowTextDisabledApplications: [String] = [],
        activityWatchEnabled: Bool = false,
        archiveCompression: ArchiveCompression = .gzip,
        segmentDirectoryTimeZone: SegmentDirectoryTimeZone = .utc,
        redaction: SensitiveTextRedactor.Config = .init()
    ) {
        self.policy = policy
        self.maxNodesPerSnapshot = maxNodesPerSnapshot
        self.retention = retention
        self.maxLogBytes = maxLogBytes
        self.windowTextApplications = windowTextApplications
        self.windowTextDisabledApplications = windowTextDisabledApplications
        self.activityWatchEnabled = activityWatchEnabled
        self.archiveCompression = archiveCompression
        self.segmentDirectoryTimeZone = segmentDirectoryTimeZone
        self.redaction = redaction
    }

    // MARK: - 持久化

    /// 配置文件名，位于落盘根目录下。
    public static let fileName = "config.json"

    public static func fileURL(rootDirectory: URL) -> URL {
        rootDirectory.appendingPathComponent(fileName)
    }

    /// 仅在文件不存在时生成模板；读取或解析失败交由调用方报告并停止启动。
    public static func load(rootDirectory: URL) throws -> CollectorConfig {
        let url = fileURL(rootDirectory: rootDirectory)
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            let fresh = CollectorConfig()
            try FileManager.default.createDirectory(
                at: rootDirectory, withIntermediateDirectories: true)
            try fresh.jsonData().write(to: url, options: .atomic)
            return fresh
        }
        // 不能用默认采集范围覆盖使用者的隐私限制。
        return try decode(from: data)
    }

    /// 从 JSON 解码。缺字段取默认值。
    public static func decode(from data: Data) throws -> CollectorConfig {
        let any = try JSONSerialization.jsonObject(with: data)
        guard let dict = any as? [String: Any] else {
            throw ConfigError.notAnObject
        }
        let allowedRootKeys: Set<String> = [
            "maxNodesPerSnapshot",
            "maxLogBytes",
            "retention",
            "policy",
            "windowTextApplications",
            "windowTextDisabledApplications",
            "activityWatchEnabled",
            "archiveCompression",
            "segmentDirectoryTimeZone",
            "redaction",
        ]
        try ConfigValidation.keys(dict, allowed: allowedRootKeys, path: "config")
        var config = CollectorConfig()
        if let n = try ConfigValidation.integer(dict, "maxNodesPerSnapshot", minimum: 1) {
            config.maxNodesPerSnapshot = n
        }
        if let n = try ConfigValidation.integer(dict, "maxLogBytes", minimum: 1) {
            config.maxLogBytes = n
        }
        for key in ["windowTextApplications", "windowTextDisabledApplications"] {
            if let raw = dict[key] {
                guard let apps = raw as? [String],
                      apps.allSatisfy({ !$0.isEmpty && $0 == $0.trimmingCharacters(in: .whitespacesAndNewlines) }) else {
                    throw ConfigError.invalidField(key, expected: "应用标识字符串数组")
                }
                if key == "windowTextApplications" {
                    config.windowTextApplications = apps
                } else {
                    config.windowTextDisabledApplications = apps
                }
            }
        }
        if let raw = dict["activityWatchEnabled"] {
            guard let flag = raw as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() else {
                throw ConfigError.invalidField("activityWatchEnabled", expected: "布尔值")
            }
            config.activityWatchEnabled = flag.boolValue
        }
        if let rawCompression = dict["archiveCompression"] {
            guard let value = rawCompression as? String,
                  let compression = ArchiveCompression(rawValue: value) else {
                throw ConfigError.invalidField("archiveCompression", expected: "gzip 或 xz")
            }
            config.archiveCompression = compression
        }
        if let rawTZ = dict["segmentDirectoryTimeZone"] {
            guard let value = rawTZ as? String,
                  let mode = SegmentDirectoryTimeZone(rawValue: value) else {
                throw ConfigError.invalidField("segmentDirectoryTimeZone", expected: "utc 或 local")
            }
            config.segmentDirectoryTimeZone = mode
        }
        if let r = try ConfigValidation.object(dict, "retention") {
            config.retention = try decodeRetention(from: r)
        }
        if let rawRedaction = try ConfigValidation.object(dict, "redaction") {
            config.redaction = try decodeRedaction(from: rawRedaction)
        }
        if let policy = try ConfigValidation.object(dict, "policy") {
            config.policy = try ObservationPolicy(json: policy)
        }
        return config
    }

    private static func decodeRedaction(from rawRedaction: [String: Any]) throws -> SensitiveTextRedactor.Config {
        let redactionKeys: Set<String> = ["enabled", "customRules", "strictCardLuhn"]
        try ConfigValidation.keys(rawRedaction, allowed: redactionKeys, path: "redaction")
        var redaction = SensitiveTextRedactor.Config()
        if let enabledRaw = rawRedaction["enabled"] {
            guard let flag = enabledRaw as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() else {
                throw ConfigError.invalidField("redaction.enabled", expected: "布尔值")
            }
            redaction.enabled = flag.boolValue
        }
        if let luhnRaw = rawRedaction["strictCardLuhn"] {
            guard let flag = luhnRaw as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() else {
                throw ConfigError.invalidField("redaction.strictCardLuhn", expected: "布尔值")
            }
            redaction.strictCardLuhn = flag.boolValue
        }
        if let rulesRaw = rawRedaction["customRules"] {
            guard let rules = rulesRaw as? [String] else {
                throw ConfigError.invalidField("redaction.customRules", expected: "正则表达式字符串数组")
            }
            if let bad = SensitiveTextRedactor.validateCustomRules(rules) {
                throw ConfigError.invalidField(
                    "redaction.customRules[\(bad.index)]",
                    expected: "有效的正则表达式（\(bad.reason)）"
                )
            }
            redaction.customRules = rules
        }
        return redaction
    }

    private static func decodeRetention(from raw: [String: Any]) throws -> Retention {
        let retentionKeys: Set<String> = [
            "maxTotalBytes",
            "maxAgeDays",
            "unsummarizedMaxAgeDays",
            "requestsMaxAgeDays",
            "requestsMaxTotalBytes",
            "memoriesMaxAgeDays",
            "reportsMaxAgeDays",
            "behaviorRollupMaxAgeDays",
        ]
        try ConfigValidation.keys(raw, allowed: retentionKeys, path: "retention")
        var retention = Retention()
        if let n = try ConfigValidation.integer(raw, "maxTotalBytes", minimum: 0) {
            retention.maxTotalBytes = n
        }
        if let n = try ConfigValidation.integer(raw, "maxAgeDays", minimum: 0) {
            retention.maxAgeDays = n
        }
        if let n = try ConfigValidation.integer(raw, "unsummarizedMaxAgeDays", minimum: 0) {
            retention.unsummarizedMaxAgeDays = n
        }
        if let n = try ConfigValidation.integer(raw, "requestsMaxAgeDays", minimum: 0) {
            retention.requestsMaxAgeDays = n
        }
        if let n = try ConfigValidation.integer(raw, "requestsMaxTotalBytes", minimum: 0) {
            retention.requestsMaxTotalBytes = n
        }
        if let n = try ConfigValidation.integer(raw, "memoriesMaxAgeDays", minimum: 0) {
            retention.memoriesMaxAgeDays = n
        }
        if let n = try ConfigValidation.integer(raw, "reportsMaxAgeDays", minimum: 0) {
            retention.reportsMaxAgeDays = n
        }
        if let n = try ConfigValidation.integer(raw, "behaviorRollupMaxAgeDays", minimum: 0) {
            retention.behaviorRollupMaxAgeDays = n
        }
        return retention
    }

    public enum ConfigError: Error, CustomStringConvertible {
        case notAnObject
        case invalidField(String, expected: String)

        public var description: String {
            switch self {
            case .notAnObject: return "配置顶层必须是对象"
            case let .invalidField(path, expected): return "字段 \(path) 无效；应为\(expected)"
            }
        }
    }

    public func jsonData() throws -> Data {
        let obj: [String: Any] = [
            "maxNodesPerSnapshot": maxNodesPerSnapshot,
            "maxLogBytes": maxLogBytes,
            "windowTextApplications": windowTextApplications,
            "windowTextDisabledApplications": windowTextDisabledApplications,
            "activityWatchEnabled": activityWatchEnabled,
            "archiveCompression": archiveCompression.rawValue,
            "segmentDirectoryTimeZone": segmentDirectoryTimeZone.rawValue,
            "redaction": [
                "enabled": redaction.enabled,
                "customRules": redaction.customRules,
                "strictCardLuhn": redaction.strictCardLuhn,
            ],
            "retention": [
                "maxTotalBytes": retention.maxTotalBytes,
                "maxAgeDays": retention.maxAgeDays,
                "unsummarizedMaxAgeDays": retention.unsummarizedMaxAgeDays,
                "requestsMaxAgeDays": retention.requestsMaxAgeDays,
                "requestsMaxTotalBytes": retention.requestsMaxTotalBytes,
                "memoriesMaxAgeDays": retention.memoriesMaxAgeDays,
                "reportsMaxAgeDays": retention.reportsMaxAgeDays,
                "behaviorRollupMaxAgeDays": retention.behaviorRollupMaxAgeDays,
            ],
            "policy": policy.jsonObject,
        ]
        return try JSONSerialization.data(
            withJSONObject: obj, options: [.prettyPrinted, .sortedKeys])
    }
}

/// 清理结果，用于日志。
public struct PruneReport: Sendable {
    public var removedSegments: Int = 0
    public var freedBytes: Int = 0
    public var removedWithoutSummary: Int = 0
    /// 剩余可识别时间段的文件字节数；无法完整读取时为 nil。
    public var remainingBytes: Int?
    public var failures: [Failure] = []

    public struct Failure: Sendable {
        public enum Operation: String, Sendable {
            case list = "读取目录"
            case measure = "统计字节"
            case remove = "删除目录"
            case behaviorRollup = "清理前行为归档"
        }
        public let directory: URL
        public let operation: Operation
        public let message: String
    }
}

// 缺字段与错误字段必须区分，避免隐私规则拼写或类型错误时扩大采集范围。
enum ConfigValidation {
    static func keys(_ object: [String: Any], allowed: Set<String>, path: String) throws {
        if let unknown = object.keys.sorted().first(where: { !allowed.contains($0) }) {
            let candidates = allowed.sorted().joined(separator: ", ")
            throw CollectorConfig.ConfigError.invalidField(
                "\(path).\(unknown)",
                expected: "以下字段之一：" + candidates
            )
        }
    }

    static func object(_ parent: [String: Any], _ key: String) throws -> [String: Any]? {
        guard let value = parent[key] else { return nil }
        guard let object = value as? [String: Any] else {
            throw CollectorConfig.ConfigError.invalidField(key, expected: "对象")
        }
        return object
    }

    static func integer(_ parent: [String: Any], _ key: String, minimum: Int) throws -> Int? {
        guard let value = parent[key] else { return nil }
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              let integer = value as? Int, integer >= minimum else {
            throw CollectorConfig.ConfigError.invalidField(key, expected: "不小于 \(minimum) 的整数")
        }
        return integer
    }
}
