import Foundation

/// 联动彻底清除范围：同时删除对应原始事件段、记忆、叙述缓存、请求快照与受影响报告。
public enum HistoryClearScope: Sendable, Equatable {
    case lastTenMinutes
    case lastHour
    case today
    case all
    case applicationSession(bundleID: String, start: Date, end: Date)

    public var label: String {
        switch self {
        case .lastTenMinutes: return "最近 10 分钟"
        case .lastHour: return "最近 1 小时"
        case .today: return "今天"
        case .all: return "全部历史"
        case .applicationSession(let bundleID, _, _): return "应用 \(bundleID) 的会话"
        }
    }

    func interval(now: Date, calendar: Calendar) -> (start: Date, end: Date) {
        switch self {
        case .lastTenMinutes:
            return (now.addingTimeInterval(-600), now)
        case .lastHour:
            return (now.addingTimeInterval(-3600), now)
        case .today:
            return (calendar.startOfDay(for: now), now)
        case .all:
            return (.distantPast, .distantFuture)
        case .applicationSession(_, let start, let end):
            return (start, end)
        }
    }
}

/// 联动彻底清除执行结果；删除失败绝不计作已删除。
public struct HistoryClearReport: Sendable, Equatable {
    public var segmentsRemoved = 0
    public var segmentsTrimmed = 0
    public var memoriesRemoved = 0
    public var narrativeItemsRemoved = 0
    public var requestsRemoved = 0
    public var reportsRemoved = 0
    public var skippedActiveSegments = 0
    public var remoteBackupWarning: String? = nil
    public var failures: [String] = []

    public init() {}

    public var totalRemoved: Int {
        segmentsRemoved + segmentsTrimmed + memoriesRemoved + narrativeItemsRemoved + requestsRemoved + reportsRemoved
    }
}

/// 彻底清除指定时间窗或应用会话的原始记录与全部派生副本，同时保护正在写入的活动段。
public enum HistoryClearer {
    public static func clear(
        root: URL,
        scope: HistoryClearScope,
        now: Date = Date(),
        timeZone: TimeZone = .current
    ) -> HistoryClearReport {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let range = scope.interval(now: now, calendar: calendar)
        var report = HistoryClearReport()
        guard let lock = GenerationLock.history(root: root, clearing: true) else {
            report.failures.append("无法独占历史目录，未清除任何数据。请在生成或备份完成后重试。")
            return report
        }
        defer { lock.release() }
        var affectedSegmentIDs = Set<String>()
        var affectedDays = Set<String>()

        clearSegments(
            root: root,
            scope: scope,
            range: range,
            calendar: calendar,
            affectedSegmentIDs: &affectedSegmentIDs,
            affectedDays: &affectedDays,
            report: &report
        )
        affectedSegmentIDs.formUnion(affectedSegmentIDs.map { MemoryWriter.fileName(segmentID: $0) })
        clearMemories(
            root: root,
            scope: scope,
            range: range,
            calendar: calendar,
            affectedSegmentIDs: &affectedSegmentIDs,
            affectedDays: &affectedDays,
            report: &report
        )
        clearNarrative(
            root: root,
            scope: scope,
            range: range,
            calendar: calendar,
            sources: &affectedSegmentIDs,
            affectedDays: &affectedDays,
            report: &report
        )
        if scope != .all {
            do {
                try clearOverlays(root: root, scope: scope, interval: range, sources: &affectedSegmentIDs,
                    days: &affectedDays, timeZone: timeZone)
            } catch { report.failures.append("清除时间线编辑与回收站失败：\(error)") }
        }
        let periods = Set(affectedDays.flatMap { day -> [String] in
            guard let date = try? ReportPeriod.parseDay(day, timeZone: timeZone) else { return [] }
            return ReportKind.allCases.map { ReportPeriod(kind: $0, date: date, timeZone: timeZone).id }
        })
        affectedSegmentIDs.formUnion(periods)
        clearRequests(
            root: root,
            scope: scope,
            range: range,
            affectedSegmentIDs: affectedSegmentIDs,
            report: &report
        )
        clearReportsAndCaches(
            root: root,
            scope: scope,
            affectedDays: affectedDays,
            periods: periods,
            report: &report
        )
        if case .all = scope {
            removeIfExists(root.appendingPathComponent("away.json"), report: &report)
            removeIfExists(root.appendingPathComponent(LongTermMemoryStore.itemsFileName), report: &report)
            removeIfExists(root.appendingPathComponent(LongTermMemoryStore.archiveFileName), report: &report)
            removeIfExists(root.appendingPathComponent(LongTermMemoryStore.extractStateFileName), report: &report)
        }
        do { try SearchIndex.sync(root: root, rebuild: true, timeZone: timeZone) }
        catch { report.failures.append("重建检索索引失败：\(error)") }
        let backupSettings = try? BackupSettings.load(root: root)
        let backupStatus = BackupStatus.load(root: root)
        if backupSettings?.enabled == true || backupStatus.lastSuccess != nil {
            let repo = backupSettings?.repository ?? backupStatus.repository ?? "已配置的私有备份仓库"
            report.remoteBackupWarning = "本地记录已删除，但远端 GitHub 私有备份（\(repo)）中的历史提交与文件不会自动删除。"
                + "如需在新提交中移除当前文件树里已删的归档，请显式运行：computer-history backup --prune-removed（不改写 Git 历史）。"
        }
        return report
    }

    private static func clearSegments(
        root: URL,
        scope: HistoryClearScope,
        range: (start: Date, end: Date),
        calendar: Calendar,
        affectedSegmentIDs: inout Set<String>,
        affectedDays: inout Set<String>,
        report: inout HistoryClearReport
    ) {
        let dir = root.appendingPathComponent("segments")
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        for entry in entries {
            guard (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
            let metaURL = entry.appendingPathComponent("metadata.json")
            guard FileManager.default.fileExists(atPath: metaURL.path) else {
                report.skippedActiveSegments += 1
                continue
            }
            let segmentID = entry.lastPathComponent
            let metadata = try? EventStreamJSON.makeDecoder(acceptingLegacyNumericDates: true)
                .decode(EventStreamMetadata.self, from: Data(contentsOf: metaURL))
            let segStart = metadata?.startedAt ?? SegmentClock.date(fromSegmentID: segmentID) ?? .distantPast
            let segEnd = metadata?.endedAt ?? segStart.addingTimeInterval(SegmentClock.durationSeconds)
            guard segEnd >= range.start && segStart <= range.end else { continue }

            let target: String?
            if case .applicationSession(let bundle, _, _) = scope { target = bundle } else { target = nil }
            if target != nil || segStart < range.start || segEnd > range.end {
                let outcome = trimSegment(entry, metaURL: metaURL, metadata: metadata,
                    bundleID: target, start: range.start, end: range.end)
                switch outcome {
                case .untouched: continue
                case .trimmed:
                    report.segmentsTrimmed += 1
                    affectedSegmentIDs.insert(segmentID)
                    affectedDays.insert(DateFormatting.day(segStart, timeZone: calendar.timeZone))
                case .removed:
                    if removeItem(entry, report: &report) {
                        report.segmentsRemoved += 1
                        affectedSegmentIDs.insert(segmentID)
                        affectedDays.insert(DateFormatting.day(segStart, timeZone: calendar.timeZone))
                    }
                case .failed(let message):
                    report.failures.append(message)
                }
            } else if removeItem(entry, report: &report) {
                report.segmentsRemoved += 1
                affectedSegmentIDs.insert(segmentID)
                affectedDays.insert(DateFormatting.day(segStart, timeZone: calendar.timeZone))
            }
        }
    }

    private enum TrimOutcome {
        case untouched
        case trimmed
        case removed
        case failed(String)
    }

    private static func trimSegment(
        _ directory: URL,
        metaURL: URL,
        metadata: EventStreamMetadata?,
        bundleID: String?,
        start: Date,
        end: Date
    ) -> TrimOutcome {
        let eventsURL = EventArchive.eventsURL(in: directory)
        guard let (records, damage) = try? EventArchive.readSegment(at: eventsURL), damage == nil else {
            return .failed("无法读取段 \(directory.lastPathComponent)")
        }
        let kept = records.filter { record in
            if record.kind == .sessionStarted || record.kind == .sessionEnded { return true }
            let isTargetApp = bundleID == nil || record.app?.bundleIdentifier == bundleID
            let insideWindow = record.timestamp >= start && record.timestamp <= end
            return !(isTargetApp && insideWindow)
        }
        if kept.count == records.count { return .untouched }
        let substantive = kept.filter { $0.kind != .sessionStarted && $0.kind != .sessionEnded }
        if substantive.isEmpty { return .removed }

        do {
            let encoder = EventStreamJSON.makeEncoder(preservingSubseconds: true)
            var output = Data()
            for record in kept {
                output.append(try encoder.encode(record))
                output.append(0x0A)
            }
            let plainURL = directory.appendingPathComponent("events.jsonl")
            try output.write(to: plainURL, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: plainURL.path)
            for ext in EventArchive.archivedExtensions {
                let archive = plainURL.appendingPathExtension(ext)
                if FileManager.default.fileExists(atPath: archive.path) {
                    try FileManager.default.removeItem(at: archive)
                }
            }
            if var updatedMeta = metadata {
                updatedMeta.eventCount = kept.count
                updatedMeta.firstEventAt = kept.first?.timestamp
                updatedMeta.eventsPath = plainURL.path
                let metaEncoder = EventStreamJSON.makeEncoder()
                metaEncoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                try metaEncoder.encode(updatedMeta).write(to: metaURL, options: .atomic)
            }
            return .trimmed
        } catch {
            return .failed("重写段 \(directory.lastPathComponent) 失败：\(error)")
        }
    }

    private static func clearMemories(
        root: URL,
        scope: HistoryClearScope,
        range: (start: Date, end: Date),
        calendar: Calendar,
        affectedSegmentIDs: inout Set<String>,
        affectedDays: inout Set<String>,
        report: inout HistoryClearReport
    ) {
        let dir = root.appendingPathComponent("memories")
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return }

        for file in files where file.pathExtension == "md" {
            guard let entry = MemoryIndex.parse(fileURL: file) else {
                if case .all = scope, removeItem(file, report: &report) {
                    report.memoriesRemoved += 1
                }
                continue
            }
            let matchesSegment = affectedSegmentIDs.contains(entry.sourceSegmentID)
            let segEnd = entry.startedAt.addingTimeInterval(entry.granularity == "10min" ? 600 : 21_600)
            let matchesTime: Bool
            if case .applicationSession = scope {
                matchesTime = matchesSegment
            } else {
                // 原始段仍在且未裁剪时，不能仅凭推算的十分钟区间删除其记忆。
                let source = root.appendingPathComponent("segments").appendingPathComponent(entry.sourceSegmentID)
                matchesTime = segEnd >= range.start && entry.startedAt <= range.end
                    && (scope == .all || !FileManager.default.fileExists(atPath: source.path))
            }
            if matchesSegment || matchesTime {
                if removeItem(file, report: &report) {
                    report.memoriesRemoved += 1
                    affectedSegmentIDs.insert(entry.sourceSegmentID)
                    affectedSegmentIDs.insert(file.lastPathComponent)
                    affectedDays.insert(DateFormatting.day(entry.startedAt, timeZone: calendar.timeZone))
                }
            }
        }
    }

    private static func clearNarrative(
        root: URL,
        scope: HistoryClearScope,
        range: (start: Date, end: Date),
        calendar: Calendar,
        sources: inout Set<String>,
        affectedDays: inout Set<String>,
        report: inout HistoryClearReport
    ) {
        let narrativeURL = root.appendingPathComponent("narrative.json")
        if case .all = scope {
            let previous = ActivityNarrative.load(root: root).items.count
            if FileManager.default.fileExists(atPath: narrativeURL.path), removeItem(narrativeURL, report: &report) {
                report.narrativeItemsRemoved += previous
            }
            removeIfExists(root.appendingPathComponent("timeline-edits.json"), report: &report)
            removeIfExists(root.appendingPathComponent("timeline-corrections.json"), report: &report)
            removeIfExists(root.appendingPathComponent("timeline-deletions.json"), report: &report)
            return
        }
        var narrative = ActivityNarrative.load(root: root)
        let before = narrative.items.count
        narrative.items.removeAll { item in
            let itemDay = DateFormatting.day(item.timestamp, timeZone: calendar.timeZone)
            let inside = item.timestamp >= range.start && item.timestamp <= range.end
            let matches: Bool
            if case .applicationSession(let bundleID, _, _) = scope {
                matches = inside && item.apps.contains(bundleID)
            } else {
                matches = inside
            }
            guard matches || !sources.isDisjoint(with: item.sourceMemories) else { return false }
            sources.insert(item.id)
            sources.formUnion(item.previousIDs ?? [])
            if let task = item.taskID { sources.insert(task) }
            affectedDays.insert(itemDay)
            return true
        }
        let removedCount = before - narrative.items.count
        guard removedCount > 0 else { return }
        do {
            try narrative.save(root: root)
            report.narrativeItemsRemoved += removedCount
        } catch {
            report.failures.append("更新 narrative.json 失败：\(error)")
        }
    }

    private static func clearRequests(
        root: URL,
        scope: HistoryClearScope,
        range: (start: Date, end: Date),
        affectedSegmentIDs: Set<String>,
        report: inout HistoryClearReport
    ) {
        let dir = ModelRequest.ledgerDirectory(root: root)
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return }
        for file in files where file.pathExtension == "json" {
            if case .all = scope {
                if removeItem(file, report: &report) { report.requestsRemoved += 1 }
                continue
            }
            guard let record = try? ModelRequest.load(url: file) else { continue }
            let sourceHit = record.sources.contains { affectedSegmentIDs.contains($0) }
            let timeHit: Bool
            if case .applicationSession = scope {
                timeHit = false
            } else {
                timeHit = record.startedAt >= range.start && record.startedAt <= range.end
            }
            if sourceHit || timeHit {
                if removeItem(file, report: &report) { report.requestsRemoved += 1 }
            }
        }
    }

    private static func clearReportsAndCaches(
        root: URL,
        scope: HistoryClearScope,
        affectedDays: Set<String>,
        periods: Set<String>,
        report: inout HistoryClearReport
    ) {
        if case .all = scope {
            for relative in ["reports", "exports", "narrative-work"] {
                let target = root.appendingPathComponent(relative)
                if FileManager.default.fileExists(atPath: target.path), removeItem(target, report: &report) {
                    if relative == "reports" { report.reportsRemoved += 1 }
                }
            }
            return
        }
        guard !affectedDays.isEmpty else { return }
        let work = root.appendingPathComponent("reports/work")
        if FileManager.default.fileExists(atPath: work.path) {
            do {
                for file in try FileManager.default.contentsOfDirectory(at: work, includingPropertiesForKeys: nil)
                    where file.pathExtension == "json" {
                    if let id = ReportBatching.cachePeriodID(file), !periods.contains(id) { continue }
                    removeIfExists(file, report: &report)
                }
            } catch { report.failures.append("读取报告缓存失败：\(error)") }
        }
        let removedWeeklyKeys = periods.filter { $0.hasPrefix("weekly-") }.map { String($0.dropFirst(7)) }
        for kind in ReportKind.allCases {
            let dir = root.appendingPathComponent("reports/\(kind.rawValue)")
            guard let files = try? FileManager.default.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: nil
            ) else { continue }
            for file in files where file.pathExtension == "json" {
                let key = file.deletingPathExtension().lastPathComponent
                if periods.contains("\(kind.rawValue)-\(key)") {
                    if removeItem(file, report: &report) {
                        report.reportsRemoved += 1
                    }
                }
            }
        }
        for day in affectedDays {
            for rel in [
                "exports/activities/\(day).md",
                "exports/daily/\(day).md",
                "exports/previews/daily/\(day).md",
            ] {
                removeIfExists(root.appendingPathComponent(rel), report: &report)
            }
        }
        // 删除周报 JSON 时同步移除对应 exports/weekly/<week>.md。
        for key in removedWeeklyKeys {
            removeIfExists(root.appendingPathComponent("exports/previews/weekly/\(key).md"), report: &report)
            removeIfExists(root.appendingPathComponent("exports/weekly/\(key).md"), report: &report)
        }
        removeIfExists(root.appendingPathComponent("narrative-work"), report: &report)
    }

    @discardableResult
    private static func removeItem(_ url: URL, report: inout HistoryClearReport) -> Bool {
        do {
            try FileManager.default.removeItem(at: url)
            return true
        } catch {
            report.failures.append("删除失败 \(url.lastPathComponent)：\(error.localizedDescription)")
            return false
        }
    }

    private static func removeIfExists(_ url: URL, report: inout HistoryClearReport) {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        _ = removeItem(url, report: &report)
    }
}
