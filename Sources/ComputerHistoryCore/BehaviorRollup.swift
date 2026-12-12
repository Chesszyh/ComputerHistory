import Darwin
import Foundation

/// Local, append-only behavior statistics for sealed event segments.
public struct BehaviorRollup {
    public static let filename = "behavior-rollup.jsonl"

    public struct Statistics {
        public fileprivate(set) var sealedSegmentsAppended = 0
        public fileprivate(set) var archivedSegmentsSkipped = 0
        public fileprivate(set) var awayDaysAppended = 0
    }

    let root: URL
    let zone: TimeZone
    let calendar: Calendar
    private var index = Index()
    private var attemptedMetadata: [String: FileStamp] = [:]
    private var attemptedSealed: Set<String> = []

    public init(root: URL, timeZone: TimeZone = .current) {
        self.root = root
        zone = timeZone
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        self.calendar = calendar
    }

    private struct Failure: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    private struct Index {
        var fileDevice: dev_t = 0
        var inode: ino_t = 0
        var modified = timespec()
        var offset: UInt64 = 0
        var line = 0
        var sealed: Set<String> = []
        var away: [AwayDay: AwayRecord] = [:]
    }

    private struct AwayDay: Hashable {
        var date: String
        var timezone: String
    }

    struct AwayInterval: Decodable, Hashable {
        var start: Int64
        var end: Int64
        var reason: AwayPeriods.Reason

        init(start: Int64, end: Int64, reason: AwayPeriods.Reason) {
            self.start = start; self.end = end; self.reason = reason
        }

        init(from decoder: Decoder) throws {
            var values = try decoder.unkeyedContainer()
            start = try values.decode(Int64.self)
            end = try values.decode(Int64.self)
            reason = try values.decode(AwayPeriods.Reason.self)
            guard end > start, values.isAtEnd else { throw Failure("离开区间无效") }
        }

        var json: [Any] { [start, end, reason.rawValue] }
    }

    private struct AwayRecord: Equatable {
        var status: String
        var periods: [AwayInterval]
    }

    private struct StoredRecord: Decodable {
        var schema_version: Int
        var type: String
        var hash_algorithm: String?
        var timezone: String
        var status: String
        var segment_id: String?
        var origin: Int64?
        var order: Int64?
        var days: [String]?
        var parts: [IgnoredPart]?
        var date: String?
        var periods: [AwayInterval]?

        struct IgnoredPart: Decodable {
            enum Key: String, CodingKey { case day, start, end, reset }
            init(from decoder: Decoder) throws {
                let fields = try decoder.container(keyedBy: Key.self)
                _ = try fields.decode(String.self, forKey: .day)
                _ = try fields.decode(Int64.self, forKey: .start)
                _ = try fields.decode(Int64.self, forKey: .end)
                _ = try fields.decode(Bool.self, forKey: .reset)
            }
        }
    }

    /// Tracks attempted metadata, including failures. A replaced or newly sealed metadata file
    /// stays eligible, even when its directory was already visible in an earlier poll.
    public mutating func hasPendingSegments(_ candidates: Set<String>) throws -> Bool {
        attemptedSealed.formIntersection(candidates)
        attemptedMetadata = attemptedMetadata.filter { candidates.contains($0.key) }
        let directory = root.appendingPathComponent("segments")
        var possible: Set<String> = []
        for id in candidates.subtracting(attemptedSealed) {
            let file = directory.appendingPathComponent(id).appendingPathComponent("metadata.json")
            guard let stamp = FileStamp(file), attemptedMetadata[id] != stamp else { continue }
            attemptedMetadata[id] = stamp
            guard SegmentClock.date(fromSegmentID: id) != nil else { continue }
            do {
                if try Self.metadata(in: file.deletingLastPathComponent())?.endedAt != nil {
                    possible.insert(id)
                    attemptedSealed.insert(id)
                    attemptedMetadata.removeValue(forKey: id)
                }
            } catch {
                // The worker reports invalid metadata alongside any other source errors.
                possible.insert(id)
            }
        }
        guard !possible.isEmpty else { return false }
        let pending = try withArchive(writing: false) { _, index in !possible.isSubset(of: index.sealed) }
        return pending ?? true
    }

    public mutating func append(now: Date = Date()) throws -> Statistics {
        let (snapshot, awayFailure) = loadAway(now: now)
        let archived = try withArchive(writing: true) { _, index in index } ?? Index()
        let away = effectiveAway(snapshot, archived: archived)
        let clipped = clipAway(snapshot.periods)
        let segments = root.appendingPathComponent("segments")
        let directories: [URL]
        do {
            directories = try FileManager.default.contentsOfDirectory(at: segments, includingPropertiesForKeys: [.isDirectoryKey],
                                                                      options: [.skipsHiddenFiles])
        } catch where Self.isMissing(error) { directories = [] }
        var failures = awayFailure == nil ? 0 : 1
        var firstFailure: Error? = awayFailure
        func note(_ error: Error) {
            failures += 1
            if firstFailure == nil { firstFailure = error }
        }

        var pending: [(url: URL, origin: Int64, order: Int64, metadata: Metadata, end: Date)] = []
        var statistics = Statistics()
        var days = Set(clipped.keys)
        for directory in directories {
            let id = directory.lastPathComponent
            guard let aligned = SegmentClock.date(fromSegmentID: id) else { continue }
            do {
                guard try directory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else { continue }
                if archived.sealed.contains(id) {
                    statistics.archivedSegmentsSkipped += 1
                    days.insert(dayLabel(aligned))
                    continue
                }
                guard let metadata = try Self.metadata(in: directory), let end = metadata.endedAt else { continue }
                // Existing metadata normally carries the first event. Legacy segments need one
                // physical row to order same-bucket restarts before streaming the full segments.
                let first = metadata.firstEventAt.map(Self.tick) ?? (try? Self.firstEventTick(in: directory))
                let origin = Self.tick(aligned)
                pending.append((directory, origin, first ?? origin, metadata, end))
            } catch where Self.isMissing(error) { continue }
            catch { note(error) }
        }
        for segment in pending.sorted(by: { ($0.order, $0.url.lastPathComponent) < ($1.order, $1.url.lastPathComponent) }) {
            do {
                let result = try autoreleasepool {
                    try writeSegment(segment.url, origin: segment.origin, metadata: segment.metadata,
                                     end: segment.end, away: away, snapshot: snapshot, clipped: clipped)
                }
                if result.appended { statistics.sealedSegmentsAppended += 1 }
                else { statistics.archivedSegmentsSkipped += 1 }
                statistics.awayDaysAppended += result.awayDays
                if let error = result.damage { note(error) }
            } catch { note(error) }
        }
        statistics.awayDaysAppended += try appendAway(status: snapshot.status, clipped: clipped, days: days)
        if let firstFailure {
            throw Failure("行为归档遇到 \(failures) 处错误，首处：\(firstFailure.localizedDescription)")
        }
        return statistics
    }

    mutating func preserveBeforePruning(_ directory: URL, now: Date) throws {
        guard let metadata = try Self.metadata(in: directory), let end = metadata.endedAt,
              let origin = SegmentClock.date(fromSegmentID: directory.lastPathComponent) else { return }
        let archived = try withArchive(writing: true) { _, index in index } ?? Index()
        guard !archived.sealed.contains(directory.lastPathComponent) else { return }
        let (snapshot, awayFailure) = loadAway(now: now)
        let away = effectiveAway(snapshot, archived: archived)
        let result = try writeSegment(directory, origin: Self.tick(origin), metadata: metadata, end: end,
                                      away: away, snapshot: snapshot, clipped: nil)
        if let error = result.damage ?? awayFailure { throw error }
    }

    private mutating func writeSegment(_ directory: URL, origin: Int64, metadata: Metadata, end: Date,
                                       away: [AwayInterval], snapshot: AwayRecord,
                                       clipped: [String: [AwayInterval]]?) throws
        -> (appended: Bool, awayDays: Int, damage: Failure?) {
        let id = directory.lastPathComponent
        let feature: SegmentFeature
        do {
            feature = try self.feature(directory: directory, origin: origin, metadata: metadata, endedAt: end, away: away)
        } catch {
            // A pruner can archive and delete the source between listing it and opening it.
            let archived = try withArchive(writing: true) { _, index in index.sealed.contains(id) }
            if archived == true { return (false, 0, nil) }
            throw Failure("\(id) 的事件读取失败：\(error.localizedDescription)")
        }
        let scope = includingPreviousDays(feature.days)
        let scopedAway = clipped ?? clipAway(snapshot.periods, scope: scope)
        let row = Self.record(type: "segment", timezone: zone.identifier, fields: feature.json)
        let timezone = zone.identifier
        let awayDays = try withArchive(writing: true) { handle, index -> Int? in
            guard !index.sealed.contains(id) else { return nil }
            let changes = Self.awayChanges(status: snapshot.status, clipped: scopedAway,
                                           days: scope, timezone: timezone, index: index)
            // A visible sealed row must follow the away records used to build it.
            try Self.appendRows(Self.awayRows(changes) + [row], handle: handle, index: &index)
            for (key, record) in changes { index.away[key] = record }
            index.sealed.insert(id)
            return changes.count
        } ?? nil
        let damage = feature.damage == 0 ? nil : Failure(
            "\(id) 有 \(feature.damage) 条缺损事件" + (feature.firstBadLine.map { "，首个坏行位于第 \($0) 行" } ?? ""))
        return (awayDays != nil, awayDays ?? 0, damage)
    }

    private static func metadata(in directory: URL) throws -> Metadata? {
        do {
            let bytes = try Data(contentsOf: directory.appendingPathComponent("metadata.json"))
            let metadata = try EventStreamJSON.makeDecoder(acceptingLegacyNumericDates: true).decode(Metadata.self, from: bytes)
            guard [metadata.endedAt, metadata.firstEventAt].compactMap({ $0 }).allSatisfy(validDate)
            else { throw Failure("段日期超出范围") }
            return metadata
        } catch where isMissing(error) { return nil }
        catch { throw Failure("\(directory.lastPathComponent)/metadata.json 无法读取或格式错误") }
    }

    private static func isMissing(_ error: Error) -> Bool {
        let error = error as NSError
        return error.domain == NSCocoaErrorDomain
            && (error.code == NSFileReadNoSuchFileError || error.code == NSFileNoSuchFileError)
    }

    private static func posix(_ operation: String) -> Failure {
        Failure("\(filename) \(operation)：\(String(cString: strerror(errno)))")
    }

    private mutating func withArchive<T>(writing: Bool, _ body: (FileHandle, inout Index) throws -> T) throws -> T? {
        let flags = (writing ? O_RDWR | O_APPEND | O_CREAT : O_RDONLY) | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
        let fd = open(root.appendingPathComponent(Self.filename).path, flags, mode_t(0o600))
        guard fd >= 0 else {
            if !writing, errno == ENOENT {
                index = Index()
                return nil
            }
            throw Self.posix("打开失败")
        }
        defer { close(fd) }
        while flock(fd, writing ? LOCK_EX : LOCK_SH) != 0 {
            if errno != EINTR { throw Self.posix("加锁失败") }
        }

        var info = stat()
        guard fstat(fd, &info) == 0 else { throw Self.posix("读取属性失败") }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else {
            throw Failure("\(Self.filename) 必须是只有一个链接的普通文件")
        }
        if writing, info.st_mode & 0o7777 != 0o600, fchmod(fd, 0o600) != 0 {
            throw Self.posix("设置文件权限失败")
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        let size = UInt64(info.st_size)
        let timeChanged = info.st_mtimespec.tv_sec != index.modified.tv_sec
            || info.st_mtimespec.tv_nsec != index.modified.tv_nsec
        if index.fileDevice != info.st_dev || index.inode != info.st_ino || size < index.offset
            || (size == index.offset && timeChanged) {
            index = Index()
            index.fileDevice = info.st_dev
            index.inode = info.st_ino
        }
        if size > index.offset {
            try Self.readRows(handle, index: &index, repairTail: writing)
            // Adopt complete rows left by a process that exited before its fsync.
            if writing, fsync(fd) != 0 { throw Self.posix("同步失败") }
        }
        let result = try body(handle, &index)
        guard fstat(fd, &info) == 0 else { throw Self.posix("读取写入后属性失败") }
        index.modified = info.st_mtimespec
        return result
    }

    private static func readRows(_ handle: FileHandle, index: inout Index, repairTail: Bool) throws {
        try handle.seek(toOffset: index.offset)
        let decoder = JSONDecoder()
        try EventArchive.forEachLine(in: handle) { bytes, _, complete in
            guard complete else {
                if repairTail { try handle.truncate(atOffset: index.offset) }
                return
            }
            do {
                let row = try decoder.decode(StoredRecord.self, from: bytes)
                guard row.schema_version == 1, !row.timezone.isEmpty,
                      row.hash_algorithm == nil || row.hash_algorithm == "sha256" else { throw Failure("记录版本无效") }
                switch row.type {
                case "segment":
                    guard let id = row.segment_id, !id.isEmpty,
                          ["sealed", "unsealed", "unreadable"].contains(row.status)
                    else { throw Failure("段记录无效") }
                    if row.status == "sealed" {
                        guard row.origin != nil, row.order != nil, row.days != nil, row.parts != nil
                        else { throw Failure("封口段缺少统计字段") }
                        index.sealed.insert(id)
                    }
                case "away":
                    guard let date = row.date, let periods = row.periods,
                          ["present", "missing", "unreadable"].contains(row.status)
                    else { throw Failure("离开记录无效") }
                    index.away[AwayDay(date: date, timezone: row.timezone)] = AwayRecord(status: row.status, periods: periods)
                default: throw Failure("未知记录类型")
                }
            } catch {
                throw Failure("\(filename) 第 \(index.line + 1) 行损坏或格式不受支持")
            }
            index.offset += UInt64(bytes.count + 1)
            index.line += 1
        }
    }

    private static func record(type: String, timezone: String, fields: [String: Any]) -> [String: Any] {
        var row = fields
        row["schema_version"] = 1
        row["hash_algorithm"] = "sha256"
        row["type"] = type
        row["timezone"] = timezone
        return row
    }

    private static func appendRows(_ rows: [[String: Any]], handle: FileHandle, index: inout Index) throws {
        guard !rows.isEmpty else { return }
        var bytes = Data()
        for row in rows {
            bytes.append(try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys, .withoutEscapingSlashes]))
            bytes.append(10)
        }
        do {
            try handle.write(contentsOf: bytes)
            guard fsync(handle.fileDescriptor) == 0 else { throw posix("同步失败") }
        } catch {
            try handle.truncate(atOffset: index.offset)
            guard fsync(handle.fileDescriptor) == 0 else { throw posix("回退写入失败") }
            throw error
        }
        index.offset += UInt64(bytes.count)
        index.line += rows.count
    }

    func dayLabel(_ date: Date) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    func dayStarts(from start: Int64, through end: Int64) -> [Date] {
        var date = calendar.startOfDay(for: Self.date(start))
        let last = Self.date(end)
        var dates: [Date] = []
        while date <= last, let day = calendar.dateInterval(of: .day, for: date), day.end > date {
            dates.append(date)
            date = day.end
        }
        return dates
    }

    private func loadAway(now: Date) -> (AwayRecord, Failure?) {
        struct Source: Decodable {
            var periods: [AwayPeriods.Period]?
            var startedAt: Date?
            var startedReason: AwayPeriods.Reason?
        }
        do {
            let bytes = try Data(contentsOf: root.appendingPathComponent("away.json"))
            let away = try EventStreamJSON.makeDecoder(acceptingLegacyNumericDates: true).decode(Source.self, from: bytes)
            var periods: [AwayInterval] = []
            for period in away.periods ?? [] {
                guard Self.validDate(period.start), Self.validDate(period.end), period.end >= period.start
                else { throw Failure("离开时段无效") }
                let start = Self.tick(period.start), end = Self.tick(period.end)
                if start < end { periods.append(.init(start: start, end: end, reason: period.reason ?? .locked)) }
            }
            if let startedAt = away.startedAt {
                guard Self.validDate(startedAt) else { throw Failure("离开起点无效") }
                let start = Self.tick(startedAt), end = Self.tick(now)
                if start < end { periods.append(.init(start: start, end: end, reason: away.startedReason ?? .locked)) }
            }
            return (AwayRecord(status: "present", periods: periods), nil)
        } catch where Self.isMissing(error) { return (AwayRecord(status: "missing", periods: []), nil) }
        catch { return (AwayRecord(status: "unreadable", periods: []), Failure("away.json 无法读取或格式错误")) }
    }

    private static func mergePeriods(_ previous: [AwayInterval], _ current: [AwayInterval]) -> [AwayInterval] {
        struct Start: Hashable { var at: Int64; var reason: AwayPeriods.Reason }
        var periods: [Start: AwayInterval] = [:]
        for period in previous + current {
            let key = Start(at: period.start, reason: period.reason)
            if let old = periods[key], old.end >= period.end { continue }
            periods[key] = period
        }
        return periods.values.sorted { ($0.start, $0.end, $0.reason.rawValue) < ($1.start, $1.end, $1.reason.rawValue) }
    }

    private func effectiveAway(_ snapshot: AwayRecord, archived: Index) -> [AwayInterval] {
        Self.mergeAway(Self.mergePeriods(archived.away.values.flatMap(\.periods), snapshot.periods))
    }

    private func dayFormatter() -> DateFormatter {
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = zone
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }

    private func includingPreviousDays(_ dates: Set<String>) -> Set<String> {
        let formatter = dayFormatter()
        // Overnight reconstruction consumes the date preceding each observed date.
        return dates.union(dates.compactMap {
            formatter.date(from: $0).flatMap { calendar.date(byAdding: .day, value: -1, to: $0) }.map(dayLabel)
        })
    }

    private func clipAway(_ periods: [AwayInterval], scope: Set<String>? = nil) -> [String: [AwayInterval]] {
        var clipped: [String: [AwayInterval]] = [:]
        func clip(_ period: AwayInterval, to day: Date, as label: String) {
            guard let bounds = calendar.dateInterval(of: .day, for: day) else { return }
            let start = max(period.start, Self.tick(bounds.start))
            let end = min(period.end, Self.tick(bounds.end))
            if start < end { clipped[label, default: []].append(.init(start: start, end: end, reason: period.reason)) }
        }
        if let scope {
            let formatter = dayFormatter()
            for label in scope {
                guard let day = formatter.date(from: label) else { continue }
                for period in periods { clip(period, to: day, as: label) }
            }
        } else {
            for period in periods {
                for day in dayStarts(from: period.start, through: period.end - 1) {
                    clip(period, to: day, as: dayLabel(day))
                }
            }
        }
        return clipped
    }

    private static func awayChanges(status: String, clipped: [String: [AwayInterval]], days: Set<String>,
                                    timezone: String, index: Index) -> [(AwayDay, AwayRecord)] {
        days.sorted().compactMap { date in
            let key = AwayDay(date: date, timezone: timezone)
            let old = index.away[key]
            if old != nil, status != "present" { return nil }
            let record = AwayRecord(status: status, periods: mergePeriods(old?.periods ?? [], clipped[date] ?? []))
            return old == record ? nil : (key, record)
        }
    }

    private static func awayRows(_ changes: [(AwayDay, AwayRecord)]) -> [[String: Any]] {
        changes.map { key, record in
            Self.record(type: "away", timezone: key.timezone,
                fields: ["date": key.date, "status": record.status, "periods": record.periods.map(\.json)])
        }
    }

    private mutating func appendAway(status: String, clipped: [String: [AwayInterval]], days: Set<String>) throws -> Int {
        guard !days.isEmpty else { return 0 }
        let scope = includingPreviousDays(days)
        let timezone = zone.identifier
        return try withArchive(writing: true) { handle, index in
            let changes = Self.awayChanges(status: status, clipped: clipped, days: scope, timezone: timezone, index: index)
            try Self.appendRows(Self.awayRows(changes), handle: handle, index: &index)
            for (key, record) in changes { index.away[key] = record }
            return changes.count
        } ?? 0
    }
}
