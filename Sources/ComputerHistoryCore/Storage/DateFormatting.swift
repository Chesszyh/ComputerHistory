import Foundation

/// 线程安全的日期与时间格式化复用工具。
///
/// `DateFormatter` 与 `ISO8601DateFormatter` 创建成本高且自身非线程安全；
/// 本类型按格式串、时区、日历与宽松度复用实例，并在互斥锁内完成格式化与解析。
public enum DateFormatting {

    private struct Key: Hashable {
        let format: String
        let timeZoneID: String
        let localeID: String
        let usesGregorianCalendar: Bool
        let isLenient: Bool
    }

    private final class Cache: @unchecked Sendable {
        private let lock = NSLock()
        private var formatters: [Key: DateFormatter] = [:]
        private let fractionalISO8601: ISO8601DateFormatter = {
            let parser = ISO8601DateFormatter()
            parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return parser
        }()
        private let plainISO8601: ISO8601DateFormatter = {
            let parser = ISO8601DateFormatter()
            parser.formatOptions = [.withInternetDateTime]
            return parser
        }()

        private func formatter(for key: Key, timeZone: TimeZone) -> DateFormatter {
            if let cached = formatters[key] {
                return cached
            }
            let created = DateFormatter()
            if key.usesGregorianCalendar {
                var calendar = Calendar(identifier: .gregorian)
                calendar.timeZone = timeZone
                created.calendar = calendar
            }
            created.locale = Locale(identifier: key.localeID)
            created.timeZone = timeZone
            created.dateFormat = key.format
            created.isLenient = key.isLenient
            formatters[key] = created
            return created
        }

        func string(
            from date: Date,
            format: String,
            timeZone: TimeZone,
            localeID: String,
            usesGregorianCalendar: Bool
        ) -> String {
            let key = Key(
                format: format,
                timeZoneID: timeZone.identifier,
                localeID: localeID,
                usesGregorianCalendar: usesGregorianCalendar,
                isLenient: true
            )
            lock.lock()
            defer { lock.unlock() }
            return formatter(for: key, timeZone: timeZone).string(from: date)
        }

        func date(
            from text: String,
            format: String,
            timeZone: TimeZone,
            localeID: String,
            usesGregorianCalendar: Bool,
            isLenient: Bool
        ) -> Date? {
            let key = Key(
                format: format,
                timeZoneID: timeZone.identifier,
                localeID: localeID,
                usesGregorianCalendar: usesGregorianCalendar,
                isLenient: isLenient
            )
            lock.lock()
            defer { lock.unlock() }
            return formatter(for: key, timeZone: timeZone).date(from: text)
        }

        func parseISO8601(_ text: String) -> Date? {
            lock.lock()
            defer { lock.unlock() }
            return fractionalISO8601.date(from: text) ?? plainISO8601.date(from: text)
        }
    }

    private static let cache = Cache()
    private static let utc = TimeZone(secondsFromGMT: 0) ?? .gmt

    /// 按 POSIX 与公历格式化日期字符串。
    public static func format(
        _ date: Date,
        pattern: String,
        timeZone: TimeZone = .current,
        localeID: String = "en_US_POSIX",
        usesGregorianCalendar: Bool = true
    ) -> String {
        cache.string(
            from: date,
            format: pattern,
            timeZone: timeZone,
            localeID: localeID,
            usesGregorianCalendar: usesGregorianCalendar
        )
    }

    /// 按指定格式串解析日期字符串。
    public static func parse(
        _ text: String,
        pattern: String,
        timeZone: TimeZone = .current,
        localeID: String = "en_US_POSIX",
        usesGregorianCalendar: Bool = true,
        isLenient: Bool = false
    ) -> Date? {
        cache.date(
            from: text,
            format: pattern,
            timeZone: timeZone,
            localeID: localeID,
            usesGregorianCalendar: usesGregorianCalendar,
            isLenient: isLenient
        )
    }

    /// 形如 `yyyy-MM-dd` 的本地自然日标签。
    public static func day(_ date: Date, timeZone: TimeZone = .current) -> String {
        format(date, pattern: "yyyy-MM-dd", timeZone: timeZone)
    }

    /// 形如 `HH:mm` 的分钟级时刻标签。
    public static func hourMinute(_ date: Date, timeZone: TimeZone = .current) -> String {
        format(date, pattern: "HH:mm", timeZone: timeZone)
    }

    /// 形如 `HH:mm:ss` 的秒级时刻标签。
    public static func hourMinuteSecond(_ date: Date, timeZone: TimeZone = .current) -> String {
        format(date, pattern: "HH:mm:ss", timeZone: timeZone)
    }

    /// 形如 `yyyy-MM-dd HH:mm` 的日期时刻标签。
    public static func dateHourMinute(_ date: Date, timeZone: TimeZone = .current) -> String {
        format(date, pattern: "yyyy-MM-dd HH:mm", timeZone: timeZone)
    }

    /// 形如 `yyyy-MM-dd HH:mm:ss` 的完整日期时刻标签。
    public static func dateHourMinuteSecond(_ date: Date, timeZone: TimeZone = .current) -> String {
        format(date, pattern: "yyyy-MM-dd HH:mm:ss", timeZone: timeZone)
    }

    /// 形如 `yyyy-MM-dd'T'HH-mm-ss'Z'` 的 UTC 段目录时间戳。
    public static func utcSegmentStamp(_ date: Date) -> String {
        format(date, pattern: "yyyy-MM-dd'T'HH-mm-ss'Z'", timeZone: utc)
    }

    /// 解析形如 `yyyy-MM-dd'T'HH-mm-ss'Z'` 的 UTC 段目录时间戳。
    public static func parseUTCSegmentStamp(_ text: String) -> Date? {
        parse(text, pattern: "yyyy-MM-dd'T'HH-mm-ss'Z'", timeZone: utc, isLenient: false)
    }

    /// 形如 `yyyy-MM-dd'T'HH-mm-ss+0800` 的带偏移本地段目录时间戳（24 字符，夏令时无歧义）。
    public static func offsetSegmentStamp(_ date: Date, timeZone: TimeZone = .current) -> String {
        format(date, pattern: "yyyy-MM-dd'T'HH-mm-ssZ", timeZone: timeZone)
    }

    /// 严格解析 24 字符的带时区偏移段目录时间戳（`YYYY-MM-DDTHH-MM-SS[+-]HHMM`）。
    public static func parseOffsetSegmentStamp(_ text: String) -> Date? {
        let bytes = Array(text.utf8)
        guard bytes.count == 24 else { return nil }
        let digitPositions = [0, 1, 2, 3, 5, 6, 8, 9, 11, 12, 14, 15, 17, 18, 20, 21, 22, 23]
        guard digitPositions.allSatisfy({ bytes[$0] >= 48 && bytes[$0] <= 57 }),
              bytes[4] == 45, bytes[7] == 45, bytes[10] == 84,
              bytes[13] == 45, bytes[16] == 45,
              bytes[19] == 43 || bytes[19] == 45 else {
            return nil
        }
        let offsetHours = Int(bytes[20] - 48) * 10 + Int(bytes[21] - 48)
        let offsetMinutes = Int(bytes[22] - 48) * 10 + Int(bytes[23] - 48)
        guard (0...14).contains(offsetHours), (0...59).contains(offsetMinutes) else {
            return nil
        }
        let sign = bytes[19] == 45 ? -1 : 1
        let offsetSeconds = sign * (offsetHours * 3600 + offsetMinutes * 60)
        guard let fixedZone = TimeZone(secondsFromGMT: offsetSeconds),
              let parsed = parse(text, pattern: "yyyy-MM-dd'T'HH-mm-ssZ", timeZone: fixedZone, isLenient: false),
              offsetSegmentStamp(parsed, timeZone: fixedZone) == text else {
            return nil
        }
        return parsed
    }

    /// 解析带或不带小数秒的 ISO8601 时间戳。
    public static func parseISO8601(_ text: String) -> Date? {
        cache.parseISO8601(text)
    }
}
