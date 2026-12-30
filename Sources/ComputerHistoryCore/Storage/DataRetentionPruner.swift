import Foundation

/// 全类别数据保留清理汇总结果；删除失败不计作成功。
public struct DataRetentionReport: Sendable {
    public var segments = PruneReport()
    public var removedRequests = 0
    public var freedRequestBytes = 0
    public var protectedCurrentMonthRequests = 0
    public var removedMemories = 0
    public var removedReports = 0
    public var removedRollupLines = 0
    public var failures: [String] = []

    public init() {}

    public var hasChanges: Bool {
        segments.removedSegments > 0
            || removedRequests > 0
            || removedMemories > 0
            || removedReports > 0
            || removedRollupLines > 0
    }
}

/// 统一执行请求台账、记忆、报告导出与行为归档的自定义保留策略清理。
public enum DataRetentionPruner {
    private struct RequestMeta: Decodable {
        var startedAt: Date
        var status: String
        var worker: CollectorProcessIdentity?
    }

    private struct RequestCandidate {
        let name: String
        let url: URL
        let startedAt: Date
        let size: Int
        let deletable: Bool
    }

    /// 清理派生数据（请求台账、记忆、报告与导出、行为归档），不触碰正在采集的 `segments/`。
    @discardableResult
    public static func pruneDerived(
        rootDirectory: URL,
        retention: CollectorConfig.Retention,
        now: Date = Date(),
        calendar: Calendar = .current,
        fileManager: FileManager = .default
    ) -> DataRetentionReport {
        var report = DataRetentionReport()
        if retention.requestsMaxAgeDays > 0 || retention.requestsMaxTotalBytes > 0 {
            pruneRequests(
                rootDirectory: rootDirectory,
                maxAgeDays: retention.requestsMaxAgeDays,
                maxTotalBytes: retention.requestsMaxTotalBytes,
                now: now,
                calendar: calendar,
                fileManager: fileManager,
                report: &report
            )
        }
        if retention.memoriesMaxAgeDays > 0 {
            pruneMemories(
                rootDirectory: rootDirectory,
                maxAgeDays: retention.memoriesMaxAgeDays,
                now: now,
                fileManager: fileManager,
                report: &report
            )
        }
        if retention.reportsMaxAgeDays > 0 {
            pruneReportsAndExports(
                rootDirectory: rootDirectory,
                maxAgeDays: retention.reportsMaxAgeDays,
                now: now,
                calendar: calendar,
                fileManager: fileManager,
                report: &report
            )
        }
        if retention.behaviorRollupMaxAgeDays > 0 {
            var rollup = BehaviorRollup(root: rootDirectory, timeZone: calendar.timeZone)
            do {
                report.removedRollupLines = try rollup.prune(
                    olderThanDays: retention.behaviorRollupMaxAgeDays,
                    now: now
                )
            } catch {
                report.failures.append("行为归档清理失败：\(error.localizedDescription)")
            }
        }
        if report.removedMemories > 0 || report.removedReports > 0 {
            _ = try? SearchIndex.sync(root: rootDirectory, timeZone: calendar.timeZone)
        }
        return report
    }

    /// 在采集器离线或显式指定活动段时，同时清理原始段与全部派生数据。
    @discardableResult
    public static func pruneAll(
        rootDirectory: URL,
        retention: CollectorConfig.Retention,
        now: Date = Date(),
        activeSegmentID: String? = nil,
        calendar: Calendar = .current,
        fileManager: FileManager = .default
    ) -> DataRetentionReport {
        var report = pruneDerived(
            rootDirectory: rootDirectory,
            retention: retention,
            now: now,
            calendar: calendar,
            fileManager: fileManager
        )
        let segmentReport = SegmentPruner.prune(
            rootDirectory: rootDirectory,
            retention: retention,
            now: now,
            activeSegmentID: activeSegmentID,
            fileManager: fileManager
        )
        report.segments = segmentReport
        for failure in segmentReport.failures {
            report.failures.append("段清理失败（\(failure.operation.rawValue)）：\(failure.directory.lastPathComponent)：\(failure.message)")
        }
        return report
    }

    private static func pruneRequests(
        rootDirectory: URL,
        maxAgeDays: Int,
        maxTotalBytes: Int,
        now: Date,
        calendar: Calendar,
        fileManager: FileManager,
        report: inout DataRetentionReport
    ) {
        do {
            try ModelRequest.withLedgerLock(root: rootDirectory) {
                let dir = ModelRequest.ledgerDirectory(root: rootDirectory)
                guard fileManager.fileExists(atPath: dir.path) else { return }
                let files = try fileManager.contentsOfDirectory(
                    at: dir,
                    includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]
                ).filter { $0.pathExtension == "json" }

                let decoder = EventStreamJSON.makeDecoder(acceptingLegacyNumericDates: true)
                let currentMonthStart = calendar.dateInterval(of: .month, for: now)?.start
                    ?? calendar.startOfDay(for: now)

                var candidates: [RequestCandidate] = []
                var totalBytes = 0
                for file in files {
                    let values = try? file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
                    guard values?.isRegularFile == true else { continue }
                    let size = values?.fileSize ?? 0
                    totalBytes += size
                    guard let data = try? Data(contentsOf: file),
                          let meta = try? decoder.decode(RequestMeta.self, from: data) else {
                        report.failures.append("无法读取或解析请求台账文件：\(file.lastPathComponent)")
                        continue
                    }
                    let isCurrentMonth = meta.startedAt >= currentMonthStart
                    if isCurrentMonth {
                        report.protectedCurrentMonthRequests += 1
                    }
                    let isLiveRunning = meta.status == "running" && meta.worker?.matchesLiveProcess == true
                    candidates.append(RequestCandidate(
                        name: file.lastPathComponent,
                        url: file,
                        startedAt: meta.startedAt,
                        size: size,
                        deletable: !isCurrentMonth && !isLiveRunning
                    ))
                }

                let deletable = candidates
                    .filter(\.deletable)
                    .sorted { ($0.startedAt, $0.name) < ($1.startedAt, $1.name) }
                var removedNames: Set<String> = []

                func removeCandidate(_ item: RequestCandidate) {
                    guard !removedNames.contains(item.name) else { return }
                    do {
                        try fileManager.removeItem(at: item.url)
                        removedNames.insert(item.name)
                        report.removedRequests += 1
                        report.freedRequestBytes += item.size
                        totalBytes -= item.size
                    } catch {
                        report.failures.append("删除请求台账失败 \(item.name)：\(error.localizedDescription)")
                    }
                }

                if maxAgeDays > 0 {
                    let cutoff = now.addingTimeInterval(-Double(maxAgeDays) * 86_400)
                    for item in deletable where item.startedAt < cutoff {
                        removeCandidate(item)
                    }
                }
                if maxTotalBytes > 0, totalBytes > maxTotalBytes {
                    for item in deletable where totalBytes > maxTotalBytes {
                        removeCandidate(item)
                    }
                }
                if !removedNames.isEmpty {
                    ModelBudgetIndex.pruneRemovedEntries(root: rootDirectory, removedFileNames: removedNames)
                }
            }
        } catch {
            report.failures.append("请求台账清理失败：\(error.localizedDescription)")
        }
    }

    private static func pruneMemories(
        rootDirectory: URL,
        maxAgeDays: Int,
        now: Date,
        fileManager: FileManager,
        report: inout DataRetentionReport
    ) {
        let dir = rootDirectory.appendingPathComponent("memories")
        guard fileManager.fileExists(atPath: dir.path) else { return }
        guard let files = try? fileManager.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            report.failures.append("读取 memories/ 目录失败")
            return
        }
        let cutoff = now.addingTimeInterval(-Double(maxAgeDays) * 86_400)
        for file in files where file.pathExtension == "md" {
            guard let entry = MemoryIndex.parse(fileURL: file) else { continue }
            guard entry.startedAt < cutoff else { continue }
            do {
                try fileManager.removeItem(at: file)
                report.removedMemories += 1
            } catch {
                report.failures.append("删除记忆失败 \(file.lastPathComponent)：\(error.localizedDescription)")
            }
        }
    }

    private static func pruneReportsAndExports(
        rootDirectory: URL,
        maxAgeDays: Int,
        now: Date,
        calendar: Calendar,
        fileManager: FileManager,
        report: inout DataRetentionReport
    ) {
        let cutoff = now.addingTimeInterval(-Double(maxAgeDays) * 86_400)
        let targets: [(relative: String, ext: String, isWeekly: Bool)] = [
            ("reports/daily", "json", false),
            ("reports/weekly", "json", true),
            ("exports/daily", "md", false),
            ("exports/previews/daily", "md", false),
            ("exports/previews/weekly", "md", true),
            ("reports/work", "json", false),
            ("exports/weekly", "md", true),
            ("exports/activities", "md", false),
        ]
        for target in targets {
            let dir = rootDirectory.appendingPathComponent(target.relative)
            guard fileManager.fileExists(atPath: dir.path) else { continue }
            guard let files = try? fileManager.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) else {
                report.failures.append("读取 \(target.relative)/ 目录失败")
                continue
            }
            for file in files where file.pathExtension == target.ext {
                let period = ReportBatching.cachePeriodID(file)
                let stem = period.map { String($0.suffix(10)) } ?? file.deletingPathExtension().lastPathComponent
                let date = DateFormatting.parse(stem, pattern: "yyyy-MM-dd",
                    timeZone: calendar.timeZone, isLenient: false)
                // 旧分批文件没有期间信息，只能按文件时间过期。
                let fallback = target.relative == "reports/work" && period == nil ? FileStamp(file)?.modified : nil
                guard let parsed = date ?? fallback else { continue }
                let boundary = target.isWeekly || period?.hasPrefix("weekly-") == true
                    ? (calendar.date(byAdding: .day, value: 6, to: parsed) ?? parsed)
                    : parsed
                guard boundary < cutoff else { continue }
                do {
                    try fileManager.removeItem(at: file)
                    report.removedReports += 1
                } catch {
                    report.failures.append("删除报告/导出失败 \(target.relative)/\(file.lastPathComponent)：\(error.localizedDescription)")
                }
            }
        }
    }
}

extension CollectorConfig.Retention {
    func keepsMemory(_ segment: MemoryGenerator.SegmentOrder, now: Date) -> Bool {
        guard memoriesMaxAgeDays > 0 else { return true }
        let start = SegmentClock.date(fromSegmentID: segment.segmentID) ?? segment.firstEventAt
        return start >= now.addingTimeInterval(-Double(memoriesMaxAgeDays) * 86_400)
    }

    func keeps(_ period: ReportPeriod, now: Date) -> Bool {
        guard reportsMaxAgeDays > 0 else { return true }
        let lastDay = period.calendar.date(byAdding: .day, value: -1, to: period.end) ?? period.start
        return lastDay >= now.addingTimeInterval(-Double(reportsMaxAgeDays) * 86_400)
    }
}
