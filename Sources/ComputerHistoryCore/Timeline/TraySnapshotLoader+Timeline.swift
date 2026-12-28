import Foundation

extension TraySnapshotLoader {
    // MARK: - 时间线分组与离开区间合并

    static func addingOpenAway(
        to groups: [TrayTimelineGroup],
        away: AwayPeriods,
        blockedGaps: Set<ClosedRange<Date>>,
        timeZone: TimeZone,
        edits: TimelineEdits = TimelineEdits()
    ) -> [TrayTimelineGroup] {
        let now = Date()
        guard let start = away.startedAt, now.timeIntervalSince(start) >= 60 else { return groups }
        // 持续中的离开终点按分钟步进，避免每秒变化导致历史快照缓存失效。
        let minute = Date(timeIntervalSince1970: floor(now.timeIntervalSince1970 / 60) * 60)
        let open = AwayPeriods.Period(
            start: start,
            end: max(start.addingTimeInterval(60), minute),
            reason: away.startedReason
        )
        let activities = groups.flatMap(\.items).flatMap(\.leafItems).filter { !$0.isAway }
        return displayGroups(
            items: activities,
            periods: away.periods + [open],
            blockedGaps: blockedGaps,
            timeZone: timeZone,
            edits: edits
        )
    }

    static func displayGroups(
        items: [TrayTimelineItem],
        periods: [AwayPeriods.Period],
        blockedGaps: Set<ClosedRange<Date>>,
        timeZone: TimeZone,
        edits: TimelineEdits = TimelineEdits()
    ) -> [TrayTimelineGroup] {
        let activities = items.filter { !$0.isPassive }
        var merged: [(start: Date, end: Date, reasons: Set<AwayPeriods.Reason>)] = []
        for period in periods.filter({ $0.end >= $0.start }).sorted(by: { $0.start < $1.start }) {
            let reason = period.reason ?? .locked
            if let last = merged.last, period.start.timeIntervalSince(last.end) <= awayGapTolerance {
                let canBridge = period.start <= last.end || (
                    !blockedGaps.contains(last.end...period.start)
                    && !activities.contains { $0.timestamp <= period.start && $0.endTimestamp >= last.start }
                )
                if canBridge {
                    merged[merged.count - 1].end = max(last.end, period.end)
                    merged[merged.count - 1].reasons.insert(reason)
                    continue
                }
            }
            merged.append((period.start, period.end, [reason]))
        }

        let awayItems = merged.filter { $0.end.timeIntervalSince($0.start) >= 60 }.map { period in
            let locked = period.reasons.contains(.locked)
            let summary = period.reasons.count > 1
                ? "长时间无操作、锁屏或休眠"
                : (locked ? AwayPeriods.Reason.locked : .idle).summary
            let base = TrayTimelineItem(
                id: "away-\(period.start.timeIntervalSince1970)",
                timestamp: period.start,
                title: locked ? "离开电脑" : "用户离开电脑",
                summary: summary,
                apps: [],
                isNarrative: false,
                memoryFiles: [],
                coveredCount: 1,
                eventCount: nil,
                endTimestamp: period.end,
                isAway: true
            )
            return edits.applyingAwayEdit(to: base)
        }
        let cards = TimelineLayout.cards(activities + awayItems)
        let days = Dictionary(grouping: cards) { DateFormatting.day($0.timestamp, timeZone: timeZone) }
        return days.keys.sorted(by: >).compactMap { day in
            days[day].map { .init(day: day, items: $0) }
        }
    }

    static func timeline(
        index: MemoryIndex,
        narrative: ActivityNarrative,
        away: AwayPeriods,
        restored: [TrayTimelineItem],
        timeZone: TimeZone,
        mode: SummarySettings.TimelineMode
    ) -> [TrayTimelineGroup] {
        let lookup = Dictionary(uniqueKeysWithValues: index.entries.map { ($0.id, $0) })
        var covered = Set(
            restored.filter { item in
                item.isNarrative && !item.memoryFiles.contains { lookup[$0.lastPathComponent]?.generationFailed == true }
            }.flatMap { $0.memoryFiles.map(\.lastPathComponent) }
        )
        var byDay: [String: [TrayTimelineItem]] = [:]
        var narrativeIDs: Set<String> = []

        func appendNarrative(_ item: ActivityNarrative.Item) {
            guard let built = makeNarrativeTimelineItem(
                item,
                lookup: lookup,
                away: away,
                narrativeIDs: &narrativeIDs
            ) else {
                return
            }
            let dayKey = DateFormatting.day(item.timestamp, timeZone: timeZone)
            byDay[dayKey, default: []].append(built)
        }

        for item in narrative.items {
            guard !item.sourceMemories.contains(where: { lookup[$0]?.generationFailed == true }) else { continue }
            covered.formUnion(item.sourceMemories)
            appendNarrative(item)
        }

        for entry in index.entries
            where entry.granularity == "10min"
                && !covered.contains(entry.id)
                && entry.applications != ["com.apple.loginwindow"] {
            let start = away.activityStart(for: entry)
            let dayKey = DateFormatting.day(start, timeZone: timeZone)
            let timelineItem = TrayTimelineItem(
                id: entry.id,
                timestamp: start,
                title: entry.title,
                summary: entry.summary,
                apps: entry.applications,
                isNarrative: false,
                memoryFiles: [entry.fileURL],
                coveredCount: 1,
                eventCount: nil,
                endTimestamp: away.activityEnd(for: entry),
                noClearActivity: entry.noClearActivity ? true : nil
            )
            byDay[dayKey, default: []].append(timelineItem)
        }

        let existingIDs = Set(byDay.values.flatMap { $0 }.map(\.deletionID))
            .union(narrative.items.flatMap { ($0.previousIDs ?? []).map { "narrative:" + $0 } })
        for item in restored where !existingIDs.contains(item.deletionID) {
            if item.isNarrative {
                var restoredItem = ActivityNarrative.Item(
                    id: item.id,
                    timestamp: item.timestamp,
                    title: item.title,
                    summary: item.summary,
                    apps: item.apps,
                    sourceMemories: item.memoryFiles.map(\.lastPathComponent)
                )
                restoredItem.taskID = item.taskID
                restoredItem.taskTitle = item.taskTitle
                restoredItem.isPreferredTimelineTitle = item.isPreferredTimelineTitle
                restoredItem.sourceActivities = item.sourceActivities
                restoredItem.sourceSteps = item.sourceSteps
                restoredItem.sourceIncidental = item.sourceIncidental
                let restoredNarrative = ActivityNarrative(items: [restoredItem])
                    .separatingAwayPeriods(index: index, away: away, mode: mode)
                restoredNarrative.items.forEach(appendNarrative)
            } else {
                let dayKey = DateFormatting.day(item.timestamp, timeZone: timeZone)
                byDay[dayKey, default: []].append(item)
            }
        }
        return byDay.keys.sorted(by: >).compactMap { day in
            byDay[day].map { TrayTimelineGroup(day: day, items: $0) }
        }
    }

    private static func makeNarrativeTimelineItem(
        _ item: ActivityNarrative.Item,
        lookup: [String: MemoryIndex.Entry],
        away: AwayPeriods,
        narrativeIDs: inout Set<String>
    ) -> TrayTimelineItem? {
        guard !item.sourceMemories.contains(where: { lookup[$0]?.generationFailed == true }),
              item.apps != ["com.apple.loginwindow"],
              narrativeIDs.insert(item.id).inserted else {
            return nil
        }
        let noClearActivity = !item.sourceMemories.isEmpty
            && item.sourceMemories.allSatisfy { lookup[$0]?.noClearActivity == true }
        var title = noClearActivity ? ActivityEvidence.noActivityTitle : ActivityFragment.title(item.title)
        if title == "期间的其他活动" {
            let fragment = item.sourceMemories.compactMap { name in
                lookup[name].flatMap { MemoryIndex.parse(fileURL: $0.fileURL) }.flatMap { entry in
                    ActivityFragment.fragments(in: entry).first {
                        item.sourceActivities?[name]?.contains($0.number) == true
                    }
                }
            }.first
            if let fragment {
                let parts = fragment.text.components(separatedBy: "**")
                title = ActivityFragment.title(parts.count >= 3 ? parts[1] : fragment.text)
            }
        }
        let maxEnd = item.sourceMemories.compactMap { name in
            lookup[name].map { away.activityEnd(for: $0) }
                ?? DateFormatting.parseUTCSegmentStamp(String(name.prefix(20)))
        }.max() ?? item.timestamp
        let sharesPeriod = item.sourceActivities?.contains { name, numbers in
            lookup[name].map { numbers.count < ActivityFragment.count(in: $0) } ?? false
        }
        let revisions = Dictionary(uniqueKeysWithValues: item.sourceMemories.compactMap { name in
            lookup[name].map { (name, $0.revision) }
        })
        return TrayTimelineItem(
            id: item.id,
            timestamp: item.timestamp,
            title: title,
            summary: noClearActivity ? ActivityEvidence.noActivitySummary : item.summary,
            apps: item.apps,
            isNarrative: true,
            memoryFiles: item.sourceMemories.compactMap { lookup[$0]?.fileURL },
            coveredCount: max(1, item.sourceMemories.count),
            eventCount: nil,
            endTimestamp: max(item.timestamp, maxEnd),
            sourceActivities: item.sourceActivities,
            sourceSteps: item.sourceSteps,
            sourceIncidental: nil,
            sharesSourcePeriod: sharesPeriod,
            noClearActivity: noClearActivity ? true : nil,
            sourceRevisions: revisions,
            taskID: item.taskID,
            taskTitle: item.taskTitle,
            isPreferredTimelineTitle: item.isPreferredTimelineTitle
        )
    }
}

/// 界面刷新请求合并：运行中最多保留一次后续刷新。
public struct TrayRefreshState: Sendable {
    private var loading = false
    private var pending = false

    public init() {}

    public mutating func request() -> Bool {
        if loading {
            pending = true
            return false
        }
        loading = true
        return true
    }

    public mutating func finished() -> Bool {
        if pending {
            pending = false
            return true
        }
        loading = false
        return false
    }

    public mutating func cancel() {
        loading = false
        pending = false
    }
}
