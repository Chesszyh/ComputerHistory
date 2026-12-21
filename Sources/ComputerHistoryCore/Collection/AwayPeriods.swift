import Foundation

/// 离开期间只保存起止时间和系统原因，不进入内容采样或模型总结。
public struct AwayPeriods: Codable, Equatable, Sendable {
    public enum Reason: String, Codable, Sendable {
        case locked
        case idle
        public var summary: String { self == .idle ? "长时间无操作，未锁屏" : "锁屏或休眠" }
    }
    public static let idleThreshold: TimeInterval = 300
    public struct Period: Codable, Equatable, Sendable {
        public var start: Date
        public var end: Date
        public var reason: Reason? = nil
    }
    public var startedAt: Date?
    public var startedReason: Reason? = nil
    var systemSleep: Bool? = nil
    public var periods: [Period] = []

    func sessionStart(at time: Date) -> Date {
        periods.lazy.filter { $0.end.timeIntervalSince($0.start) >= 60 && $0.end <= time }
            .map(\.end).max() ?? .distantPast
    }

    func activityStart(for entry: MemoryIndex.Entry) -> Date {
        if let first = entry.firstEventAt {
            // 段元数据截断了小数秒而 away.json 保留小数秒；同一秒内的返回应作为活动起点下界，避免归入旧会话。
            return periods.lazy.filter {
                $0.start <= first && $0.end > first && $0.end.timeIntervalSince(first) < 1
            }.map(\.end).max() ?? first
        }
        // 旧版记忆使用整十分钟桶；桶内的返回时刻同样作为已知起点下界。
        let end = entry.startedAt.addingTimeInterval(SegmentClock.durationSeconds)
        return periods.lazy.filter {
            $0.start <= entry.startedAt && $0.end > entry.startedAt && $0.end < end
        }.map(\.end).max() ?? entry.startedAt
    }

    func activityEnd(for entry: MemoryIndex.Entry) -> Date {
        let start = activityStart(for: entry)
        let boundary = periods.lazy.filter { $0.start >= start }.map(\.start).min()
        return max(start, min(entry.endedAt ?? start, boundary ?? .distantFuture))
    }

    func activityGroups(_ entries: [MemoryIndex.Entry]) -> [[MemoryIndex.Entry]] {
        let ordered = entries.sorted {
            let left = activityStart(for: $0), right = activityStart(for: $1)
            return left == right ? $0.id < $1.id : left < right
        }
        var groups: [[MemoryIndex.Entry]] = []
        for entry in ordered {
            if let last = groups.last?.last,
               sessionStart(at: activityStart(for: last)) == sessionStart(at: activityStart(for: entry)) {
                groups[groups.count - 1].append(entry)
            } else { groups.append([entry]) }
        }
        return groups
    }
    public static func isLoginWindow(_ app: EventStreamApp?) -> Bool {
        app?.bundleIdentifier == "com.apple.loginwindow"
    }
    public static func load(root: URL) -> Self {
        let file = root.appendingPathComponent("away.json")
        let decoder = EventStreamJSON.makeDecoder(acceptingLegacyNumericDates: true)
        guard let data = try? Data(contentsOf: file),
              let value = try? decoder.decode(Self.self, from: data) else {
            return Self()
        }
        return value
    }

    public func save(root: URL) throws {
        let target = root.appendingPathComponent("away.json")
        try EventStreamJSON.makeEncoder(preservingSubseconds: true)
            .encode(self)
            .write(to: target, options: .atomic)
    }
}
