import Foundation

/// 长期记忆分类：仅沉淀跨时间线依然成立的稳定事实、偏好、引用或项目决定。
public enum LongTermMemoryCategory: String, Codable, CaseIterable, Sendable {
    case project
    case feedback
    case reference
    case user

    public var label: String {
        switch self {
        case .project: return "项目决策"
        case .feedback: return "工作偏好"
        case .reference: return "长期参考"
        case .user: return "稳定背景"
        }
    }
}

/// 记忆持久度：`temporary` 会在超过 TTL 或 `expiresAt` 后由睡眠整合归档。
public enum LongTermMemoryDurability: String, Codable, Sendable {
    case permanent
    case temporary
}

/// 原始事件来源时间锚点：区分“记忆保存时间”与“事件实际发生时间”。
public struct MemoryOriginAnchor: Codable, Sendable, Equatable, Hashable {
    public var sourceID: String
    public var observedAt: Date
    public var timeZone: String

    public init(sourceID: String, observedAt: Date, timeZone: String = TimeZone.current.identifier) {
        self.sourceID = sourceID
        self.observedAt = observedAt
        self.timeZone = timeZone
    }
}

/// 从活动记录高门槛提炼出的长期记忆条目，与普通对话记忆通过 `sourceKind` 显式区分。
public struct LongTermMemoryItem: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var category: LongTermMemoryCategory
    public var content: String
    public var durability: LongTermMemoryDurability
    public var sourceKind: String
    public var originAnchors: [MemoryOriginAnchor]
    public var createdAt: Date
    public var updatedAt: Date
    public var expiresAt: Date?
    public var archiveReason: String?
    public var mergedInto: String?

    public init(
        id: String = UUID().uuidString,
        category: LongTermMemoryCategory,
        content: String,
        durability: LongTermMemoryDurability = .permanent,
        sourceKind: String = "activity",
        originAnchors: [MemoryOriginAnchor] = [],
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        expiresAt: Date? = nil,
        archiveReason: String? = nil,
        mergedInto: String? = nil
    ) {
        self.id = id
        self.category = category
        self.content = content
        self.durability = durability
        self.sourceKind = sourceKind
        self.originAnchors = originAnchors
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.expiresAt = expiresAt
        self.archiveReason = archiveReason
        self.mergedInto = mergedInto
    }

    /// 相同文案若带有不同原始时间锚点，可能代表不同日期的独立事件，禁止盲目合并。
    public var temporalDuplicateIdentity: String {
        if !originAnchors.isEmpty {
            return originAnchors
                .map { "\($0.sourceID)@\(Int($0.observedAt.timeIntervalSince1970))" }
                .sorted()
                .joined(separator: "|")
        }
        return durability == .temporary ? "unknown-source:\(id)" : ""
    }
}

/// 记忆睡眠整合运行记录。
public struct MemorySleepRun: Codable, Sendable, Equatable, Identifiable {
    public enum Status: String, Codable, Sendable {
        case running
        case completed
        case failed
        case interrupted
    }

    public var id: String
    public var startedAt: Date
    public var finishedAt: Date?
    public var status: Status
    public var dryRun: Bool
    public var examined: Int
    public var archivedCount: Int
    public var mergedCount: Int
    public var note: String?
}

/// 长期记忆本地 JSON 持久化仓储（所有数据文件权限收紧至 `0o600`）。
public enum LongTermMemoryStore {
    public static let itemsFileName = "long-term-memories.json"
    public static let archiveFileName = "long-term-memories-archive.json"
    public static let runsFileName = "memory-sleep-runs.json"
    public static let extractStateFileName = "memory-extract-state.json"

    public static func loadItems(root: URL) -> [LongTermMemoryItem] {
        load(root.appendingPathComponent(itemsFileName), defaultValue: [])
    }

    public static func saveItems(_ items: [LongTermMemoryItem], root: URL) throws {
        try save(items, to: root.appendingPathComponent(itemsFileName))
    }

    public static func loadArchive(root: URL) -> [LongTermMemoryItem] {
        load(root.appendingPathComponent(archiveFileName), defaultValue: [])
    }

    public static func saveArchive(_ items: [LongTermMemoryItem], root: URL) throws {
        try save(items, to: root.appendingPathComponent(archiveFileName))
    }

    public static func loadRuns(root: URL) -> [MemorySleepRun] {
        load(root.appendingPathComponent(runsFileName), defaultValue: [])
    }

    public static func saveRuns(_ runs: [MemorySleepRun], root: URL) throws {
        try save(Array(runs.suffix(100)), to: root.appendingPathComponent(runsFileName))
    }

    public static func loadProcessedSources(root: URL) -> Set<String> {
        let array: [String] = load(root.appendingPathComponent(extractStateFileName), defaultValue: [])
        return Set(array)
    }

    public static func saveProcessedSources(_ ids: Set<String>, root: URL) throws {
        try save(ids.sorted(), to: root.appendingPathComponent(extractStateFileName))
    }

    /// 进程启动时修复上次异常中断遗留的 `running` 睡眠记录。
    @discardableResult
    public static func healInterruptedRuns(root: URL, now: Date = Date()) throws -> Int {
        var runs = try read(root, runsFileName, empty: [MemorySleepRun]())
        var healed = 0
        for index in runs.indices where runs[index].status == .running {
            runs[index].status = .interrupted
            runs[index].finishedAt = now
            runs[index].note = "检测到上次整合任务未正常结束，已自动标记中断。"
            healed += 1
        }
        if healed > 0 {
            try saveRuns(runs, root: root)
        }
        return healed
    }

    public static func deleteItem(id: String, root: URL) throws -> Bool {
        var items = try read(root, itemsFileName, empty: [LongTermMemoryItem]())
        let before = items.count
        items.removeAll { $0.id == id }
        guard items.count != before else { return false }
        try saveItems(items, root: root)
        return true
    }

    public static func clearAll(root: URL) throws -> Int {
        let items = loadItems(root: root)
        try saveItems([], root: root)
        try saveArchive([], root: root)
        return items.count
    }

    static func read<T: Decodable>(_ root: URL, _ name: String, empty: T) throws -> T {
        let url = root.appendingPathComponent(name)
        do {
            let data = try Data(contentsOf: url)
            return try EventStreamJSON.makeDecoder(acceptingLegacyNumericDates: true).decode(T.self, from: data)
        } catch CocoaError.fileReadNoSuchFile {
            return empty
        } catch {
            throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: url.path, NSUnderlyingErrorKey: error])
        }
    }

    private static func load<T: Decodable>(_ url: URL, defaultValue: T) -> T {
        guard let data = try? Data(contentsOf: url) else { return defaultValue }
        let decoder = EventStreamJSON.makeDecoder(acceptingLegacyNumericDates: true)
        return (try? decoder.decode(T.self, from: data)) ?? defaultValue
    }

    private static func save<T: Encodable>(_ value: T, to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let encoder = EventStreamJSON.makeEncoder(preservingSubseconds: true)
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(value)
        try data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
