import Foundation

/// 时间线摘要手动编辑、离开时段备注、任务改名与卡片置顶覆盖层（绑定来源记忆或离开起点，不受叙述 ID 重生成影响）。
public struct TimelineEdits: Codable, Equatable, Sendable {
    public struct Edit: Codable, Equatable, Sendable {
        public var title: String
        public var summary: String
        public var revisions: [String: String]?
        public var startedAtEpoch: Double?
        public var endedAtEpoch: Double?

        public init(
            title: String,
            summary: String,
            revisions: [String: String]? = nil,
            startedAtEpoch: Double? = nil,
            endedAtEpoch: Double? = nil
        ) {
            self.title = title
            self.summary = summary
            self.revisions = revisions
            self.startedAtEpoch = startedAtEpoch
            self.endedAtEpoch = endedAtEpoch
        }
    }

    public var entries: [String: Edit] = [:]
    public var taskTitles: [String: String]?
    private var pins: [String: String]?

    /// 只读访问置顶映射（供检索索引等派生模块读取）。
    public var pinEntries: [String: String] {
        pins ?? [:]
    }

    public init() {}

    private static func period(_ item: TrayTimelineItem, mode: SummarySettings.TimelineMode) -> String {
        "\(mode.rawValue):\(item.timestamp.timeIntervalSince1970)"
    }

    public static func awayKey(for start: Date) -> String {
        "away:\(Int64(floor(start.timeIntervalSince1970)))"
    }

    public static func awayStartEpoch(fromKey key: String) -> Double? {
        guard key.hasPrefix("away:"), let seconds = Int64(key.dropFirst(5)) else { return nil }
        return Double(seconds)
    }

    public mutating func togglePin(_ item: TrayTimelineItem, mode: SummarySettings.TimelineMode) {
        let period = Self.period(item, mode: mode)
        let anchor = Self.taskAnchorKeys(for: item).first ?? item.deletionID
        var updated = pins ?? [:]
        updated[period] = updated[period] == anchor ? nil : anchor
        pins = updated.isEmpty ? nil : updated
    }

    public static func key(for item: TrayTimelineItem, mode: SummarySettings.TimelineMode) -> String? {
        guard item.children == nil else { return nil }
        if item.isAway {
            return awayKey(for: item.timestamp)
        }
        if mode == .fixedTenMinutes, item.memoryFiles.count == 1 {
            return item.memoryFiles[0].lastPathComponent
        }
        guard item.isNarrative else { return nil }
        guard let name = item.sourceActivities?.keys.sorted().first,
              let number = item.sourceActivities?[name]?.min() else {
            return "narrative:" + item.id
        }
        return "activity:" + name + "#" + String(number)
    }

    public static func taskAnchorKeys(for item: TrayTimelineItem) -> [String] {
        guard let activities = item.sourceActivities else { return [] }
        var keys: [String] = []
        for name in activities.keys.sorted() {
            let numbers: [Int] = activities[name] ?? []
            let revision: String = item.sourceRevisions?[name] ?? ""
            let prefix = "task-source:\(name)#\(revision)#"
            for number in numbers { keys.append(prefix + String(number)) }
        }
        return keys
    }

    /// 仅应用离开卡片的用户备注（不依赖记忆索引，避免改变原离开时间区间或 `away.json`）。
    public func applyingAwayEdit(to item: TrayTimelineItem) -> TrayTimelineItem {
        guard item.isAway, let edit = entries[Self.awayKey(for: item.timestamp)] else {
            return item
        }
        var updated = item
        updated.title = edit.title
        updated.summary = edit.summary
        updated.manualEdit = true
        return updated
    }

    public func applying(
        to item: TrayTimelineItem,
        mode: SummarySettings.TimelineMode,
        index: MemoryIndex
    ) -> TrayTimelineItem {
        if item.isAway {
            return applyingAwayEdit(to: item)
        }
        var item = item
        let anchors = Self.taskAnchorKeys(for: item)
        let expectedAnchor = anchors.first ?? item.deletionID
        item.isPinned = pins?[Self.period(item, mode: mode)] == expectedAnchor ? true : nil

        if let title = anchors.compactMap({ taskTitles?[$0] }).first {
            item.taskTitle = title
        } else if let task = item.taskID, let title = taskTitles?[task] {
            item.taskTitle = title
        }

        guard let key = Self.key(for: item, mode: mode), let edit = entries[key] else {
            return item
        }
        if let revisions = edit.revisions {
            let names = Set(item.memoryFiles.map(\.lastPathComponent))
            let validRevisions = revisions.allSatisfy { name, revision in
                names.contains(name) && index.entries.first(where: { $0.id == name })?.revision == revision
            }
            guard validRevisions else { return item }
        }
        item.title = edit.title
        item.summary = edit.summary
        item.manualEdit = true
        return item
    }

    public static func load(root: URL) throws -> Self {
        let file = root.appendingPathComponent("timeline-edits.json")
        guard FileManager.default.fileExists(atPath: file.path) else { return Self() }
        return try JSONDecoder().decode(Self.self, from: Data(contentsOf: file))
    }

    public mutating func set(_ edit: Edit?, for source: String, root: URL) throws {
        entries[source] = edit
        try save(root: root)
    }

    mutating func removeSources(_ matches: (String) -> Bool) {
        entries = entries.filter { !matches($0.key) && !($0.value.revisions?.keys.contains(where: matches) ?? false) }
        taskTitles = taskTitles?.filter { !matches($0.key) }
        pins = pins?.filter { !matches($0.value) }
    }

    public func save(root: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let file = root.appendingPathComponent("timeline-edits.json")
        try encoder.encode(self).write(to: file, options: .atomic)
    }
}
