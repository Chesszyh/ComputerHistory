import Foundation

// MARK: - 菜单栏时间线快照模型

/// 供菜单栏列表直接渲染的时间线单条卡片或子活动快照。
public struct TrayTimelineItem: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var timestamp: Date
    public var title: String
    public var summary: String
    public var apps: [String]
    public var isNarrative: Bool
    public var memoryFiles: [URL]
    public var coveredCount: Int
    public var eventCount: Int?
    public var endTimestamp: Date
    public var isAway: Bool = false
    public var manualEdit: Bool? = nil
    public var sourceActivities: [String: [Int]]? = nil
    public var sourceSteps: [String: [Int]]? = nil
    public var sourceIncidental: [String: [Int]]? = nil
    public var sharesSourcePeriod: Bool? = nil
    public var children: [TrayTimelineItem]? = nil
    public var noClearActivity: Bool? = nil
    public var sourceRevisions: [String: String]? = nil
    public var taskID: String? = nil
    public var taskTitle: String? = nil
    public var isPinned: Bool? = nil
    var isPreferredTimelineTitle: Bool? = nil

    public var leafItems: [TrayTimelineItem] {
        children?.flatMap(\.leafItems) ?? [self]
    }

    public var incidentalCount: Int {
        sourceIncidental?.values.reduce(0) { $0 + $1.count } ?? 0
    }

    var isPassive: Bool {
        !isAway && (noClearActivity == true || title == ActivityEvidence.noActivityTitle)
    }

    public var isIncidentalOnly: Bool {
        guard let activities = sourceActivities, !activities.isEmpty else { return false }
        return activities.allSatisfy { name, numbers in
            Set(numbers).isSubset(of: sourceIncidental?[name] ?? [])
        }
    }

    public var deletionID: String {
        (isNarrative ? "narrative:" : "memory:") + id
    }

    public var hasDetail: Bool {
        !memoryFiles.isEmpty
    }
}

/// 按本地自然日分组的时间线条目集合。
public struct TrayTimelineGroup: Sendable, Equatable {
    public var day: String
    public var items: [TrayTimelineItem]

    public init(day: String, items: [TrayTimelineItem]) {
        self.day = day
        self.items = items
    }
}

/// 菜单栏单次后台刷新的完整只读快照。
public struct TraySnapshot: Sendable {
    public var status: CollectorStatus
    public var control: CollectorControl
    public var groups: [TrayTimelineGroup]
    public var contentVersion: Int
    public var timelineMode: SummarySettings.TimelineMode
    public var deletedSummaries: [TimelineDeletions.Record]
    /// 本轮实际读取的事件字节与解析的记忆数，用于固定数据性能验证。
    public var eventBytesRead: Int
    public var memoriesParsed: Int
    public var invalidCorrections: Int = 0
}

// MARK: - 串行磁盘增量加载器

/// 独立 actor 提供串行磁盘执行边界；快照只携带展示字段，不携带历史正文。
public actor TraySnapshotLoader {
    private typealias Stamp = FileStamp

    private struct EventFile {
        var url: URL
        var stamp: Stamp
        var firstEventAt: Date?
        var endedAt: Date?
    }

    private struct Counter {
        var stamp: Stamp
        var offset: UInt64
        var newlines: Int
        var trailing: Bool
        var count: Int { newlines + (trailing ? 1 : 0) }
    }

    private struct DirectoryListing {
        var directory: URL
        var stamp: Stamp
        var entries: [URL]
    }

    private struct SegmentMetadata {
        var stamp: Stamp
        var value: EventStreamMetadata?
        var eventCount: Int?
    }

    private struct TimelineSource: Equatable {
        var url: URL
        var date: Date
        var firstEventAt: Date?
        var endedAt: Date?
        var endReason: String?
        var title: String
        var summary: String
        var apps: [String]
        var activityFragmentCount: Int?
    }

    private struct SegmentScanResult {
        var dataStats: CollectorStatus.DataStats
        var eventFilesByBucket: [Date: [EventFile]]
        var bytesRead: Int
    }

    private var counters: [URL: Counter] = [:]
    private var segmentMetadata: [URL: SegmentMetadata] = [:]
    private var segmentListing: DirectoryListing?
    private var memoryListing: DirectoryListing?
    private var memories: [URL: (stamp: Stamp, metadata: Stamp?, entry: MemoryIndex.Entry?)] = [:]
    private var narrativeStamp: Stamp?
    private var narrative = ActivityNarrative()
    private var previousTimelineEntries: [TimelineSource] = []
    private var previousNarrative: [ActivityNarrative.Item] = []
    private var previousDeletions = TimelineDeletions()
    private var previousAway = AwayPeriods()
    private var previousBlockedAwayGaps: Set<ClosedRange<Date>> = []
    private var interactionsByFile: [URL: (stamp: Stamp, times: [Date]?)] = [:]
    private var previousTimeZone: TimeZone?
    private var previousEdits = TimelineEdits()
    private var previousCorrections = TimelineCorrections()
    private var previousRecentSince: Date?
    private var previousTimelineMode: SummarySettings.TimelineMode?
    private var groups: [TrayTimelineGroup] = []
    private var deletedSummaries: [TimelineDeletions.Record] = []
    private var contentVersion = 0

    private var indicatorAwayStamp: Stamp?
    private var indicatorAwayReason: AwayPeriods.Reason?
    private var indicatorSegmentRoot: URL?
    private var indicatorSegmentStamp: Stamp?
    private var newestSegmentDirectories: [URL] = []

    static let awayGapTolerance: TimeInterval = 60

    public init() {}

    // MARK: - 面板折叠态轻量状态读取

    /// 图标只需要最近一段的写入时间。同一时间窗重启可留下多个带后缀的段。
    public func indicatorStatus(root: URL) -> CollectorStatus {
        var status = CollectorStatus.empty(root: root)
        status.process = CollectorStatus.readProcess(root: root, fileManager: .default)
        guard status.process.running else { return status }

        let directory = root.appendingPathComponent("segments")
        let directories = (try? Self.list(directory, cached: &segmentListing)) ?? []
        let current = segmentListing?.stamp
        if indicatorSegmentRoot != root || current == nil || current != indicatorSegmentStamp {
            let buckets = directories.compactMap { url in
                SegmentClock.date(fromSegmentID: url.lastPathComponent).map { ($0, url) }
            }
            let latest = buckets.map(\.0).max()
            newestSegmentDirectories = buckets.filter { $0.0 == latest }.map(\.1)
            indicatorSegmentRoot = root
            indicatorSegmentStamp = current
        }
        status.data.lastWriteAt = newestSegmentDirectories.compactMap { dir in
            let url = EventArchive.eventsURL(in: dir)
            if EventArchive.isArchivedEventsFile(url), let ended = metadata(in: dir)?.value?.endedAt {
                return ended
            }
            return stamp(url)?.modified
        }.max()

        let awayStamp = stamp(root.appendingPathComponent("away.json"))
        if awayStamp != indicatorAwayStamp {
            let away = AwayPeriods.load(root: root)
            indicatorAwayReason = away.startedAt.map { _ in away.startedReason ?? .locked }
            indicatorAwayStamp = awayStamp
        }
        status.awayReason = indicatorAwayReason
        status.inputListening = InputListeningStatus.load(root: root)
        return status
    }

    // MARK: - 完整与近期时间线增量加载

    public func load(root: URL, timeZone: TimeZone = .current, recentSince: Date? = nil) -> TraySnapshot {
        let segmentScan = scanSegments(root: root)
        var bytesRead = segmentScan.bytesRead

        let nStamp = stamp(ActivityNarrative.fileURL(root: root))
        let narrativeChanged = nStamp != narrativeStamp
        if narrativeChanged {
            narrative = ActivityNarrative.load(root: root)
            narrativeStamp = nStamp
        }

        let deletions = (try? TimelineDeletions.load(root: root)) ?? previousDeletions
        let corrections = (try? TimelineCorrections.load(root: root)) ?? previousCorrections
        let restored = deletions.restoredItems.filter { item in
            recentSince.map { item.endTimestamp >= $0 } ?? true
        }

        let (index, selectedNarrative, parsed, removedMemories) = refreshMemories(
            root: root,
            recentSince: recentSince,
            restored: restored,
            corrections: corrections
        )
        if parsed > 0 || removedMemories || narrativeChanged || previousRecentSince != recentSince {
            contentVersion += 1
        }

        let sources = Self.makeTimelineSources(from: index.entries)
        let away = AwayPeriods.load(root: root)
        var visibleAway = away
        if let recentSince {
            let cutoff = recentSince.addingTimeInterval(-Self.awayGapTolerance)
            visibleAway.periods = away.periods.filter { $0.end >= cutoff }
        }
        let (blockedAwayGaps, interactionBytes) = blockedGaps(
            away: visibleAway,
            eventFilesByBucket: segmentScan.eventFilesByBucket
        )
        bytesRead += interactionBytes

        let awayChanged = away != previousAway || blockedAwayGaps != previousBlockedAwayGaps
        let mode = (try? SummarySettings.load(root: root))?.timelineMode ?? previousTimelineMode ?? .continuous
        let edits = (try? TimelineEdits.load(root: root)) ?? previousEdits
        if edits != previousEdits || corrections != previousCorrections { contentVersion += 1 }
        if awayChanged || deletions != previousDeletions { contentVersion += 1 }

        if edits != previousEdits
            || corrections != previousCorrections
            || deletions != previousDeletions
            || awayChanged
            || sources != previousTimelineEntries
            || selectedNarrative.items != previousNarrative
            || previousTimeZone != timeZone
            || previousTimelineMode != mode
            || previousRecentSince != recentSince {
            rebuildTimelineGroups(
                index: index,
                sources: sources,
                selectedNarrative: selectedNarrative,
                away: away,
                visibleAway: visibleAway,
                blockedAwayGaps: blockedAwayGaps,
                deletions: deletions,
                edits: edits,
                corrections: corrections,
                restored: restored,
                mode: mode,
                timeZone: timeZone,
                recentSince: recentSince
            )
        }

        return assembleSnapshot(
            root: root,
            index: index,
            dataStats: segmentScan.dataStats,
            away: away,
            visibleAway: visibleAway,
            blockedAwayGaps: blockedAwayGaps,
            mode: mode,
            timeZone: timeZone,
            recentSince: recentSince,
            bytesRead: bytesRead,
            parsed: parsed,
            corrections: corrections
        )
    }

    private static func makeTimelineSources(from entries: [MemoryIndex.Entry]) -> [TimelineSource] {
        entries.map { entry in
            TimelineSource(
                url: entry.fileURL,
                date: entry.startedAt,
                firstEventAt: entry.firstEventAt,
                endedAt: entry.endedAt,
                endReason: entry.endReason,
                title: entry.title,
                summary: entry.summary,
                apps: entry.applications,
                activityFragmentCount: entry.activityFragmentCount
            )
        }
    }

    private func assembleSnapshot(
        root: URL,
        index: MemoryIndex,
        dataStats: CollectorStatus.DataStats,
        away: AwayPeriods,
        visibleAway: AwayPeriods,
        blockedAwayGaps: Set<ClosedRange<Date>>,
        mode: SummarySettings.TimelineMode,
        timeZone: TimeZone,
        recentSince: Date?,
        bytesRead: Int,
        parsed: Int,
        corrections: TimelineCorrections
    ) -> TraySnapshot {
        let status = CollectorStatus(
            process: CollectorStatus.readProcess(root: root, fileManager: .default),
            data: dataStats,
            memories: CollectorStatus.memoryStats(index: index, data: dataStats),
            rootDirectory: root,
            awayReason: away.startedAt.map { _ in away.startedReason ?? .locked },
            inputListening: InputListeningStatus.load(root: root)
        )
        var displayed = Self.addingOpenAway(
            to: groups,
            away: visibleAway,
            blockedGaps: blockedAwayGaps,
            timeZone: timeZone,
            edits: previousEdits
        )
        if let recentSince {
            displayed = displayed.compactMap { group in
                let items = group.items.filter { $0.endTimestamp >= recentSince }
                return items.isEmpty ? nil : TrayTimelineGroup(day: group.day, items: items)
            }
        }
        return TraySnapshot(
            status: status,
            control: CollectorControl.load(root: root),
            groups: displayed,
            contentVersion: contentVersion,
            timelineMode: mode,
            deletedSummaries: deletedSummaries,
            eventBytesRead: bytesRead,
            memoriesParsed: parsed,
            invalidCorrections: corrections.invalidCount(index: index)
        )
    }

    // MARK: - 段统计与记忆解析子步骤

    private func scanSegments(root: URL) -> SegmentScanResult {
        let fm = FileManager.default
        var bytesRead = 0
        let segmentsDirectory = root.appendingPathComponent("segments")
        var incomplete = false
        let dirs: [URL]
        do {
            dirs = try Self.list(segmentsDirectory, cached: &segmentListing)
        } catch {
            dirs = []
            incomplete = fm.fileExists(atPath: segmentsDirectory.path)
        }

        var events = 0
        var bytes = 0
        var count = 0
        var sealed: [String] = []
        var earliest: Date?
        var latest: Date?
        var lastWrite: Date?
        var seen: Set<URL> = []
        var eventFilesByBucket: [Date: [EventFile]] = [:]

        for dir in dirs {
            let url = EventArchive.eventsURL(in: dir)
            guard let current = stamp(url) else {
                if SegmentClock.date(fromSegmentID: dir.lastPathComponent) != nil {
                    incomplete = true
                }
                continue
            }
            seen.insert(url)
            count += 1
            bytes += Int(current.size)

            let manifest = metadata(in: dir)
            let meta = manifest?.value
            if meta?.damagedLines != nil { incomplete = true }
            let written = EventArchive.isArchivedEventsFile(url) ? (meta?.endedAt ?? current.modified) : current.modified
            lastWrite = max(lastWrite ?? written, written)

            if let date = SegmentClock.date(fromSegmentID: dir.lastPathComponent) {
                let fileEntry = EventFile(
                    url: url,
                    stamp: current,
                    firstEventAt: meta?.firstEventAt,
                    endedAt: meta?.endedAt
                )
                eventFilesByBucket[date, default: []].append(fileEntry)
                earliest = min(earliest ?? date, date)
                latest = max(latest ?? date, date)
            }

            if let manifest {
                sealed.append(dir.lastPathComponent)
                if let value = manifest.eventCount {
                    counters[url] = nil
                    events += value
                    continue
                }
            }

            let counted = countEvents(in: url, stamp: current, bytesRead: &bytesRead)
            if let counted {
                events += counted
            } else {
                incomplete = true
            }
        }

        counters = counters.filter { seen.contains($0.key) }
        let knownSegments = Set(dirs)
        segmentMetadata = segmentMetadata.filter { knownSegments.contains($0.key) }

        let stats = CollectorStatus.DataStats(
            segmentCount: count,
            eventCount: events,
            eventCountIncomplete: incomplete,
            bytes: bytes,
            earliest: earliest,
            latest: latest,
            lastWriteAt: lastWrite,
            sealedSegmentIDs: sealed
        )
        return SegmentScanResult(dataStats: stats, eventFilesByBucket: eventFilesByBucket, bytesRead: bytesRead)
    }

    private func countEvents(in url: URL, stamp current: Stamp, bytesRead: inout Int) -> Int? {
        if EventArchive.isArchivedEventsFile(url) {
            if let cached = counters[url], cached.stamp == current {
                return cached.count
            }
            if let counted = CollectorStatus.countLines(at: url) {
                counters[url] = Counter(stamp: current, offset: current.size, newlines: counted, trailing: false)
                return counted
            }
            return nil
        }

        if let cached = counters[url], cached.stamp == current {
            return cached.count
        }
        // 追加仅在同一文件且尺寸增长时复用游标；截断、替换、同尺寸重写重新计数。
        var counter: Counter
        if let existing = counters[url], existing.stamp.inode == current.inode, current.size > existing.offset {
            counter = existing
        } else {
            counter = Counter(stamp: current, offset: 0, newlines: 0, trailing: false)
        }
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            try handle.seek(toOffset: counter.offset)
            while counter.offset < current.size {
                let amount = min(UInt64(1 << 20), current.size - counter.offset)
                guard let data = try handle.read(upToCount: Int(amount)), !data.isEmpty else {
                    throw CocoaError(.fileReadUnknown)
                }
                bytesRead += data.count
                counter.offset += UInt64(data.count)
                counter.newlines += data.reduce(0) { $0 + ($1 == 10 ? 1 : 0) }
                counter.trailing = data.last != 10
            }
            counter.stamp = current
            counters[url] = counter
            return counter.count
        } catch {
            counters[url] = nil
            return nil
        }
    }

    private func refreshMemories(
        root: URL,
        recentSince: Date?,
        restored: [TrayTimelineItem],
        corrections: TimelineCorrections
    ) -> (index: MemoryIndex, selectedNarrative: ActivityNarrative, parsed: Int, removed: Bool) {
        let memoriesDir = root.appendingPathComponent("memories")
        let listedFiles = (try? Self.list(memoriesDir, fileExtension: "md", cached: &memoryListing)) ?? []
        let cutoffDate = recentSince.map { SegmentClock.alignedStart(for: $0) }
        var selectedNarrative = narrative
        var files = listedFiles

        if let recentSince, let cutoffDate {
            // 归属纠错可能把近期条目关联到更早的来源记忆，这些依赖来源仍需加载以确定任务身份。
            let correctedSources = Set(corrections.entries.flatMap { $0.groups.flatMap { $0.map(\.memory) } })
            selectedNarrative.items = narrative.items.filter { item in
                item.timestamp >= recentSince || item.sourceMemories.contains {
                    (MemoryIndex.startedAt(fromFileName: $0) ?? .distantFuture) >= cutoffDate
                        || correctedSources.contains($0)
                }
            }
            let dependencies = Set(selectedNarrative.items.flatMap(\.sourceMemories))
                .union(restored.flatMap { $0.memoryFiles.map(\.lastPathComponent) })
                .union(correctedSources)
            files = listedFiles.filter {
                dependencies.contains($0.lastPathComponent)
                    || (MemoryIndex.startedAt(fromFileName: $0.lastPathComponent) ?? .distantFuture) >= cutoffDate
            }
        }

        let fileSet = Set(listedFiles)
        let removedMemories = memories.keys.contains { !fileSet.contains($0) }
        if removedMemories {
            memories = memories.filter { fileSet.contains($0.key) }
        }

        var parsed = 0
        for file in files {
            guard let current = stamp(file) else {
                memories[file] = nil
                continue
            }
            let metadataStamp = memories[file]?.entry.flatMap {
                stamp(root.appendingPathComponent("segments/\($0.sourceSegmentID)/metadata.json"))
            }
            if memories[file]?.stamp == current, memories[file]?.metadata == metadataStamp {
                continue
            }
            parsed += 1
            var entry = MemoryIndex.parse(fileURL: file).map(Self.activityPresentation)
            entry?.body = ""
            entry?.sections = []
            let refreshedMetaStamp = entry.flatMap {
                stamp(root.appendingPathComponent("segments/\($0.sourceSegmentID)/metadata.json"))
            }
            memories[file] = (current, refreshedMetaStamp, entry)
        }

        let entries = files.compactMap { memories[$0]?.entry }.sorted { $0.startedAt > $1.startedAt }
        return (MemoryIndex(entries: entries), selectedNarrative, parsed, removedMemories)
    }

    private func rebuildTimelineGroups(
        index: MemoryIndex,
        sources: [TimelineSource],
        selectedNarrative: ActivityNarrative,
        away: AwayPeriods,
        visibleAway: AwayPeriods,
        blockedAwayGaps: Set<ClosedRange<Date>>,
        deletions: TimelineDeletions,
        edits: TimelineEdits,
        corrections: TimelineCorrections,
        restored: [TrayTimelineItem],
        mode: SummarySettings.TimelineMode,
        timeZone: TimeZone,
        recentSince: Date?
    ) {
        if previousTimelineMode != mode { contentVersion += 1 }
        var displayNarrative = selectedNarrative
        let lookup = Dictionary(uniqueKeysWithValues: index.entries.map { ($0.id, $0) })

        // 拆分产生的占位条目带有别名但无修订号；优先展示来源活动正文而非文件头统计，已完成模型摘要保持不动。
        for idx in displayNarrative.items.indices
            where displayNarrative.items[idx].sourceRevisions == nil
                && !(displayNarrative.items[idx].previousIDs ?? []).isEmpty {
            let entries = displayNarrative.items[idx].sourceMemories.compactMap { lookup[$0] }
            guard let first = entries.first,
                  entries.count == displayNarrative.items[idx].sourceMemories.count else {
                continue
            }
            displayNarrative.items[idx].title = first.title
            let mergedSummaries = entries.map(\.summary).reduce(into: [String]()) { list, text in
                if !list.contains(text) { list.append(text) }
            }
            displayNarrative.items[idx].summary = mergedSummaries.joined(separator: "\n\n")
        }

        if mode == .continuous {
            displayNarrative = corrections.applying(to: displayNarrative, index: index, away: away)
        }
        displayNarrative = displayNarrative.separatingAwayPeriods(index: index, away: away, mode: mode)
        let allGroups = Self.timeline(
            index: index,
            narrative: displayNarrative,
            away: away,
            restored: restored,
            timeZone: timeZone,
            mode: mode
        )
        deletedSummaries = deletions.trashEntries(candidates: allGroups.flatMap(\.items))

        let aliases = Dictionary(
            displayNarrative.items.map { ($0.id, $0.previousIDs ?? []) },
            uniquingKeysWith: { first, _ in first }
        )
        let filteredGroups = allGroups.compactMap { group -> TrayTimelineGroup? in
            var items = group.items.filter { item in
                !deletions.ids.contains(item.deletionID)
                    && !(aliases[item.id] ?? []).contains { deletions.ids.contains("narrative:" + $0) }
            }
            if let recentSince {
                items = items.filter { $0.endTimestamp >= recentSince }
            }
            items = items.map { edits.applying(to: $0, mode: mode, index: index) }
            return items.isEmpty ? nil : TrayTimelineGroup(day: group.day, items: items)
        }
        groups = Self.displayGroups(
            items: filteredGroups.flatMap(\.items),
            periods: visibleAway.periods,
            blockedGaps: blockedAwayGaps,
            timeZone: timeZone,
            edits: edits
        )

        previousCorrections = corrections
        previousEdits = edits
        previousDeletions = deletions
        previousTimelineEntries = sources
        previousNarrative = selectedNarrative.items
        previousRecentSince = recentSince
        previousTimeZone = timeZone
        previousTimelineMode = mode
        previousAway = away
        previousBlockedAwayGaps = blockedAwayGaps
    }

    // MARK: - 文件戳缓存与展示转换

    private static func activityPresentation(_ entry: MemoryIndex.Entry) -> MemoryIndex.Entry {
        if entry.generationFailed {
            var result = entry
            result.title = entry.activityTitle
            result.summary = entry.activitySummary
            result.activityFragmentCount = 0
            return result
        }
        if entry.inputListeningDegraded {
            var result = entry
            result.title = ActivityEvidence.inputDegradedTitle
            result.summary = ActivityEvidence.inputDegradedSummary
            result.activityFragmentCount = 1
            return result
        }
        if entry.noClearActivity {
            var result = entry
            result.title = ActivityEvidence.noActivityTitle
            result.summary = ActivityEvidence.noActivitySummary
            result.activityFragmentCount = 1
            return result
        }
        let headings = ["本次活动", "整体走向", "延续的工作线"]
        let activity = entry.sections
            .filter { headings.contains($0.heading) }
            .map(\.content)
            .joined(separator: "\n\n")
        guard !activity.isEmpty else { return entry }

        var result = entry
        result.activityFragmentCount = ActivityFragment.fragments(in: entry).count
        result.summary = String(ActivityExport.formatted(activity, format: "txt").prefix(1800))
        if let first = activity.split(separator: "\n").first,
           let heading = first.range(of: #"^(?:[-*] )?\*\*[^*]+\*\*"#, options: .regularExpression) {
            let clean = String(first[heading])
                .replacingOccurrences(of: #"^[-*] "#, with: "", options: .regularExpression)
                .replacingOccurrences(of: "**", with: "")
            result.title = ActivityFragment.title(clean)
        }
        return result
    }

    private func stamp(_ url: URL) -> Stamp? { FileStamp(url) }

    private static func list(
        _ directory: URL,
        fileExtension: String? = nil,
        cached: inout DirectoryListing?
    ) throws -> [URL] {
        let current = FileStamp(directory)
        if let cached, cached.directory == directory, cached.stamp == current {
            return cached.entries
        }
        cached = nil
        let entries = try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )
        let matching = fileExtension.map { suffix in entries.filter { $0.pathExtension == suffix } } ?? entries
        if let current {
            cached = .init(directory: directory, stamp: current, entries: matching)
        }
        return matching
    }

    private func metadata(in directory: URL) -> SegmentMetadata? {
        let file = directory.appendingPathComponent("metadata.json")
        guard let current = FileStamp(file, followsSymlinks: true) else {
            segmentMetadata[directory] = nil
            return nil
        }
        if let cached = segmentMetadata[directory], cached.stamp == current {
            return cached
        }
        let data = try? Data(contentsOf: file)
        let value = data.flatMap { try? EventStreamJSON.makeDecoder().decode(EventStreamMetadata.self, from: $0) }
        // 早期历史段元数据可能仅包含 eventCount 字段。
        let count = value?.eventCount ?? data.flatMap {
            ((try? JSONSerialization.jsonObject(with: $0)) as? [String: Any])?["eventCount"] as? Int
        }
        let entry = SegmentMetadata(
            stamp: current,
            value: value,
            eventCount: count.flatMap { $0 >= 0 ? $0 : nil }
        )
        if data != nil { segmentMetadata[directory] = entry }
        return entry
    }

    // MARK: - 离开时段合并与时间线组装

    private func blockedGaps(
        away: AwayPeriods,
        eventFilesByBucket: [Date: [EventFile]]
    ) -> (Set<ClosedRange<Date>>, Int) {
        var boundaries = away.periods.filter { $0.end >= $0.start }
        if let start = away.startedAt {
            boundaries.append(.init(start: start, end: start))
        }
        var end = Date.distantPast
        var blocked: Set<ClosedRange<Date>> = []
        var bytes = 0
        var usedFiles: Set<URL> = []

        for period in boundaries.sorted(by: { $0.start < $1.start }) {
            if period.start > end, period.start.timeIntervalSince(end) <= Self.awayGapTolerance {
                let gap = end...period.start
                // 历史事件时间戳为秒级，而离开边界保留小数秒，比较时向下取整对齐秒边界。
                let recordedGap = Date(timeIntervalSince1970: floor(end.timeIntervalSince1970))...period.start
                let buckets = Set([SegmentClock.alignedStart(for: end), SegmentClock.alignedStart(for: period.start)])
                for bucket in buckets {
                    for file in eventFilesByBucket[bucket] ?? [] {
                        if let fileEnd = file.endedAt, fileEnd.addingTimeInterval(1) < gap.lowerBound { continue }
                        if let first = file.firstEventAt, first > gap.upperBound { continue }
                        usedFiles.insert(file.url)
                        if interactionsByFile[file.url]?.stamp != file.stamp {
                            let events = try? EventArchive.readEvents(at: file.url)
                            let times = events?.filter(ActivityEvidence.isMeaningfulInteraction).map(\.timestamp)
                            interactionsByFile[file.url] = (file.stamp, times)
                            bytes += Int(file.stamp.size)
                        }
                        if interactionsByFile[file.url]?.times?.contains(where: recordedGap.contains) != false {
                            blocked.insert(gap)
                        }
                    }
                }
            }
            end = max(end, period.end)
        }
        interactionsByFile = interactionsByFile.filter { usedFiles.contains($0.key) }
        return (blocked, bytes)
    }
}
