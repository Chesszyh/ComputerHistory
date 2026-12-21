import Foundation

/// 落盘保留：按总字节数与天数清理旧 segment。
///
/// 长期后台运行必须管磁盘——实测约 1.3 MB/分钟（≈1.9 GB/天），不限制会填满磁盘。
/// 清理是**按整个 segment 删除**，不做部分裁剪：半个 events.jsonl 无法解析，
/// 留着只会让读取方困惑。
public enum SegmentPruner {

    private struct Candidate {
        let url: URL
        let started: Date
    }

    /// 执行清理。返回删除统计。
    ///
    /// 顺序：先按天数删超龄的，再按总量从旧到新删到达标。
    /// 两条硬约束：
    ///   - 显式保护活动 segment；未指定时保留排序最后的一个；
    ///   - 目录名解析不出时间的**不删**。那可能是使用者自己放进来的内容，
    ///     不归本清理管。
    @discardableResult
    public static func prune(
        rootDirectory: URL,
        retention: CollectorConfig.Retention,
        now: Date = Date(),
        activeSegmentID: String? = nil,
        fileManager: FileManager = .default
    ) -> PruneReport {
        var rollup = BehaviorRollup(root: rootDirectory)
        return prune(
            rootDirectory: rootDirectory,
            retention: retention,
            now: now,
            activeSegmentID: activeSegmentID,
            fileManager: fileManager,
            rollup: &rollup
        )
    }

    static func prune(
        rootDirectory: URL,
        retention: CollectorConfig.Retention,
        now: Date,
        activeSegmentID: String?,
        fileManager: FileManager = .default,
        rollup: inout BehaviorRollup
    ) -> PruneReport {
        var report = PruneReport()
        let segmentsDir = rootDirectory.appendingPathComponent("segments")
        let entries: [URL]
        do {
            entries = try fileManager.contentsOfDirectory(
                at: segmentsDir,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            )
        } catch {
            report.failures.append(
                .init(directory: segmentsDir, operation: .list, message: error.localizedDescription)
            )
            return report
        }

        let candidates = sortedCandidates(from: entries, fileManager: fileManager)
        let sizes = Dictionary(uniqueKeysWithValues: candidates.compactMap { item in
            measureSize(of: item.url, fileManager: fileManager, report: &report).map { (item.url, $0) }
        })
        var total: Int? = sizes.count == candidates.count ? sizes.values.reduce(0, +) : nil
        guard let protected = candidates.first(where: { $0.url.lastPathComponent == activeSegmentID })
                ?? candidates.last else {
            report.remainingBytes = total
            return report
        }

        let removable = candidates.filter { $0.url != protected.url }
        var summaryCache: [URL: Bool] = [:]
        var attempted: Set<URL> = []
        var removed: Set<URL> = []

        func isSummarized(_ item: URL) -> Bool {
            if let cached = summaryCache[item] { return cached }
            let memory = rootDirectory
                .appendingPathComponent("memories")
                .appendingPathComponent(MemoryWriter.fileName(segmentID: item.lastPathComponent))
            let usable = (try? String(contentsOf: memory, encoding: .utf8)).map {
                !$0.contains("\ngeneration: failed\n") && !$0.contains("本节未由语言模型归纳：")
            } ?? false
            summaryCache[item] = usable
            return usable
        }

        func removeSegment(_ url: URL) {
            guard let bytes = sizes[url], attempted.insert(url).inserted else { return }
            do {
                try rollup.preserveBeforePruning(url, now: now)
            } catch {
                noteFailure(url, operation: .behaviorRollup, error: error, report: &report)
            }
            do {
                try fileManager.removeItem(at: url)
                removed.insert(url)
                report.removedSegments += 1
                if !isSummarized(url) { report.removedWithoutSummary += 1 }
                report.freedBytes += bytes
                total = total.map { $0 - bytes }
            } catch {
                noteFailure(url, operation: .remove, error: error, report: &report)
            }
        }

        if retention.maxAgeDays > 0 {
            let cutoff = now.addingTimeInterval(-Double(retention.maxAgeDays) * 86_400)
            let grace = retention.unsummarizedMaxAgeDays
            for item in removable where item.started < cutoff {
                if grace > retention.maxAgeDays,
                   item.started >= now.addingTimeInterval(-Double(grace) * 86_400),
                   !isSummarized(item.url) {
                    continue
                }
                removeSegment(item.url)
            }
        }

        // 读取不完整时无法判断是否超量；不能用缺失的字节数指导删除。
        if retention.maxTotalBytes > 0, let bytes = total, bytes > retention.maxTotalBytes {
            let eligible = removable.filter { !attempted.contains($0.url) }
            let priority = eligible.filter { isSummarized($0.url) } + eligible.filter { !isSummarized($0.url) }
            for item in priority {
                guard let currentTotal = total, currentTotal > retention.maxTotalBytes else { break }
                removeSegment(item.url)
            }
        }

        if report.failures.allSatisfy({ $0.operation == .behaviorRollup }) {
            report.remainingBytes = total
            return report
        }

        // 删除失败可能已部分移除内容，最终报告重新读取仍在磁盘上的文件。
        var remaining = 0
        var complete = true
        for item in candidates where !removed.contains(item.url) {
            if let bytes = measureSize(of: item.url, fileManager: fileManager, report: &report) {
                remaining += bytes
            } else {
                complete = false
            }
        }
        report.remainingBytes = complete ? remaining : nil
        return report
    }

    // MARK: - 候选段排序与容量统计

    private static func sortedCandidates(from entries: [URL], fileManager: FileManager) -> [Candidate] {
        // 文件修改时间在复制或恢复后会失真；同段使用首条事件时间，
        // 无法区分时按目录名确定顺序，不把 UUID 当作创建时间。
        let dated: [Candidate] = entries.compactMap { url in
            var isDir: ObjCBool = false
            guard fileManager.fileExists(atPath: url.path, isDirectory: &isDir),
                  isDir.boolValue,
                  let started = SegmentClock.date(fromSegmentID: url.lastPathComponent) else {
                return nil
            }
            return Candidate(url: url, started: started)
        }
        let buckets = Dictionary(grouping: dated, by: \.started)
        return buckets.sorted { $0.key < $1.key }.flatMap { started, bucket -> [Candidate] in
            guard bucket.count > 1 else { return bucket }
            return bucket
                .map { ($0, firstEventDate(in: $0.url, started: started) ?? started) }
                .sorted {
                    if $0.1 != $1.1 { return $0.1 < $1.1 }
                    return $0.0.url.lastPathComponent < $1.0.url.lastPathComponent
                }
                .map(\.0)
        }
    }

    private static func noteFailure(
        _ url: URL,
        operation: PruneReport.Failure.Operation,
        error: Error,
        report: inout PruneReport
    ) {
        let duplicated = report.failures.contains { $0.directory == url && $0.operation == operation }
        guard !duplicated else { return }
        report.failures.append(
            .init(directory: url, operation: operation, message: error.localizedDescription)
        )
    }

    private static func measureSize(
        of url: URL,
        fileManager: FileManager,
        report: inout PruneReport
    ) -> Int? {
        do {
            let files = try fileManager.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
            return try files.reduce(0) { sum, file in
                let attributes = try fileManager.attributesOfItem(atPath: file.path)
                guard let bytes = attributes[.size] as? NSNumber else {
                    throw CocoaError(.fileReadUnknown)
                }
                return sum + bytes.intValue
            }
        } catch {
            noteFailure(url, operation: .measure, error: error, report: &report)
            return nil
        }
    }

    private static func firstEventDate(in directory: URL, started: Date) -> Date? {
        let windowEnd = started.addingTimeInterval(SegmentClock.durationSeconds)
        if let data = try? Data(contentsOf: directory.appendingPathComponent("metadata.json")),
           let meta = try? EventStreamJSON.makeDecoder().decode(EventStreamMetadata.self, from: data),
           let first = meta.firstEventAt,
           first >= started,
           first < windowEnd {
            return first
        }
        let eventsURL = directory.appendingPathComponent("events.jsonl")
        guard let handle = try? FileHandle(forReadingFrom: eventsURL) else { return nil }
        defer { try? handle.close() }

        // 只读取首条完整记录；损坏的大文件不能让清理扫描无限占用内存。
        let limit = 1_048_576
        var line = Data()
        do {
            while line.count < limit {
                let chunkSize = min(4096, limit - line.count)
                guard let chunk = try handle.read(upToCount: chunkSize), !chunk.isEmpty else {
                    return nil
                }
                if let newline = chunk.firstIndex(of: 0x0A) {
                    line.append(contentsOf: chunk[..<newline])
                    guard let event = try? EventStreamJSON.makeDecoder().decode(EventStreamRecord.self, from: line),
                          event.timestamp >= started,
                          event.timestamp < windowEnd else {
                        return nil
                    }
                    return event.timestamp
                }
                line.append(chunk)
            }
        } catch {
            return nil
        }
        return nil
    }
}
