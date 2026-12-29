import Darwin
import Foundation

extension BehaviorRollup {
    private struct RetentionHeader: Decodable {
        var type: String
        var date: String?
        var days: [String]?
        var origin: Int64?
    }

    /// 读写与裁剪共用独立锁，避免原子替换后并发追加仍写到旧文件。
    ///
    /// 遇不可解析的完整损坏行时中止并抛错，避免静默截断已有统计。
    public mutating func prune(olderThanDays days: Int, now: Date = Date()) throws -> Int {
        try prune(olderThanDays: days, now: now) { data, url in
            try data.write(to: url, options: .atomic)
        }
    }

    mutating func prune(olderThanDays days: Int, now: Date, replace: (Data, URL) throws -> Void) throws -> Int {
        guard days > 0 else { return 0 }
        let fileURL = root.appendingPathComponent(Self.filename)
        let lock = try lockArchive(writing: true)
        defer { close(lock) }
        let flags = O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
        let fd = open(fileURL.path, flags, mode_t(0o600))
        guard fd >= 0 else {
            if errno == ENOENT { return 0 }
            throw NSError(
                domain: NSPOSIXErrorDomain,
                code: Int(errno),
                userInfo: [NSLocalizedDescriptionKey: "打开 \(Self.filename) 失败：\(String(cString: strerror(errno)))"]
            )
        }
        defer { close(fd) }

        var info = stat()
        guard fstat(fd, &info) == 0 else {
            throw NSError(
                domain: NSPOSIXErrorDomain,
                code: Int(errno),
                userInfo: [NSLocalizedDescriptionKey: "读取 \(Self.filename) 属性失败"]
            )
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else {
            throw NSError(
                domain: NSCocoaErrorDomain,
                code: NSFileWriteNoPermissionError,
                userInfo: [NSLocalizedDescriptionKey: "\(Self.filename) 必须是只有一个链接的普通文件"]
            )
        }
        if info.st_mode & 0o7777 != 0o600, fchmod(fd, 0o600) != 0 {
            throw NSError(
                domain: NSPOSIXErrorDomain,
                code: Int(errno),
                userInfo: [NSLocalizedDescriptionKey: "设置 \(Self.filename) 权限失败"]
            )
        }

        let cutoffDate = now.addingTimeInterval(-Double(days) * 86_400)
        let cutoffDay = DateFormatting.day(cutoffDate, timeZone: calendar.timeZone)
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        try handle.seek(toOffset: 0)
        let (kept, removedCount) = try Self.filterRetentionRows(
            handle: handle,
            cutoffDay: cutoffDay,
            calendar: calendar
        )
        guard removedCount > 0 else { return 0 }
        try replace(kept, fileURL)
        resetIndex()
        return removedCount
    }

    private static func filterRetentionRows(
        handle: FileHandle,
        cutoffDay: String,
        calendar: Calendar
    ) throws -> (kept: Data, removedCount: Int) {
        let decoder = JSONDecoder()
        var kept = Data()
        var removedCount = 0
        var lineNumber = 0
        var badLine: Int?
        var trailingIncomplete: Data?

        try EventArchive.forEachLine(in: handle) { bytes, _, complete in
            lineNumber += 1
            guard complete else {
                trailingIncomplete = Data(bytes)
                return
            }
            guard !bytes.isEmpty else { return }
            guard let header = try? decoder.decode(RetentionHeader.self, from: bytes),
                  let rowDay = retentionDay(for: header, calendar: calendar) else {
                badLine = badLine ?? lineNumber
                return
            }
            if rowDay < cutoffDay {
                removedCount += 1
            } else {
                kept.append(contentsOf: bytes)
                kept.append(0x0A)
            }
        }
        if let badLine {
            throw NSError(
                domain: NSCocoaErrorDomain,
                code: NSFileReadCorruptFileError,
                userInfo: [NSLocalizedDescriptionKey: "\(filename) 第 \(badLine) 行损坏，已中止按天数清理"]
            )
        }
        if let trailingIncomplete, !trailingIncomplete.isEmpty {
            kept.append(trailingIncomplete)
        }
        return (kept, removedCount)
    }

    private static func retentionDay(for header: RetentionHeader, calendar: Calendar) -> String? {
        if header.type == "away" {
            return header.date
        }
        if header.type == "segment" {
            if let maxDay = header.days?.max(), !maxDay.isEmpty {
                return maxDay
            }
            if let originMicros = header.origin {
                let date = Date(timeIntervalSince1970: Double(originMicros) / 1_000_000)
                return DateFormatting.day(date, timeZone: calendar.timeZone)
            }
        }
        return nil
    }
}
