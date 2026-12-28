import Foundation

/// 基于本地 `behavior-rollup.jsonl` 的零 token 七日行为洞察分析器。
///
/// 仅读取已归档的行为统计与离开时段，不调用模型、不读取密钥，也不修改已有记录。
public struct WeeklyInsightsAnalyzer: Sendable {
    public struct AppUsage: Codable, Sendable, Equatable {
        public var app: String
        public var activeMinutes: Double
        public var share: Double
    }

    public struct RecurringPattern: Codable, Sendable, Equatable {
        public var app: String
        public var hourBucket: Int
        public var distinctDays: Int
        public var days: [String]
        public var label: String
    }

    public struct Report: Codable, Sendable, Equatable {
        public var windowStart: String
        public var windowEnd: String
        public var activeDays: Int
        public var totalActiveMinutes: Int
        public var totalInteractionMinutes: Int
        public var awayLockedMinutes: Double
        public var awayIdleMinutes: Double
        public var appMinutes: [AppUsage]
        public var appSwitchCount: Int
        public var switchesPerActiveHour: Double
        public var longestFocusStreakMinutes: Double
        public var recurringPatterns: [RecurringPattern]
        public var automationSuggestions: [AutomationSuggestion]

        public init(
            windowStart: String,
            windowEnd: String,
            activeDays: Int,
            totalActiveMinutes: Int,
            totalInteractionMinutes: Int,
            awayLockedMinutes: Double,
            awayIdleMinutes: Double,
            appMinutes: [AppUsage],
            appSwitchCount: Int,
            switchesPerActiveHour: Double,
            longestFocusStreakMinutes: Double,
            recurringPatterns: [RecurringPattern],
            automationSuggestions: [AutomationSuggestion] = []
        ) {
            self.windowStart = windowStart
            self.windowEnd = windowEnd
            self.activeDays = activeDays
            self.totalActiveMinutes = totalActiveMinutes
            self.totalInteractionMinutes = totalInteractionMinutes
            self.awayLockedMinutes = awayLockedMinutes
            self.awayIdleMinutes = awayIdleMinutes
            self.appMinutes = appMinutes
            self.appSwitchCount = appSwitchCount
            self.switchesPerActiveHour = switchesPerActiveHour
            self.longestFocusStreakMinutes = longestFocusStreakMinutes
            self.recurringPatterns = recurringPatterns
            self.automationSuggestions = automationSuggestions
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            windowStart = try container.decode(String.self, forKey: .windowStart)
            windowEnd = try container.decode(String.self, forKey: .windowEnd)
            activeDays = try container.decode(Int.self, forKey: .activeDays)
            totalActiveMinutes = try container.decode(Int.self, forKey: .totalActiveMinutes)
            totalInteractionMinutes = try container.decode(Int.self, forKey: .totalInteractionMinutes)
            awayLockedMinutes = try container.decode(Double.self, forKey: .awayLockedMinutes)
            awayIdleMinutes = try container.decode(Double.self, forKey: .awayIdleMinutes)
            appMinutes = try container.decode([AppUsage].self, forKey: .appMinutes)
            appSwitchCount = try container.decode(Int.self, forKey: .appSwitchCount)
            switchesPerActiveHour = try container.decode(Double.self, forKey: .switchesPerActiveHour)
            longestFocusStreakMinutes = try container.decode(Double.self, forKey: .longestFocusStreakMinutes)
            recurringPatterns = try container.decode([RecurringPattern].self, forKey: .recurringPatterns)
            automationSuggestions = try container.decodeIfPresent(
                [AutomationSuggestion].self,
                forKey: .automationSuggestions
            ) ?? []
        }

        /// 渲染简洁的中文文本摘要。
        public func renderText() -> String {
            var lines: [String] = [
                "行为洞察（\(windowStart) 至 \(windowEnd)）",
                "活跃天数：\(activeDays) 天",
                "活跃分钟：\(totalActiveMinutes) 分钟（明确交互 \(totalInteractionMinutes) 分钟）",
                String(format: "离开时长：锁屏 %.1f 分钟，空闲 %.1f 分钟", awayLockedMinutes, awayIdleMinutes),
                String(format: "应用切换：%d 次（%.1f 次/活跃小时）", appSwitchCount, switchesPerActiveHour),
                String(format: "最长连续专注：%.1f 分钟", longestFocusStreakMinutes)
            ]
            if !appMinutes.isEmpty {
                lines.append("主要应用：")
                for item in appMinutes.prefix(8) {
                    let percent = String(format: "%.1f%%", item.share * 100)
                    lines.append(String(format: "  - %@：%.1f 分钟（%@）", item.app, item.activeMinutes, percent))
                }
            }
            if recurringPatterns.isEmpty {
                lines.append("跨天重复模式：暂无（需至少在 3 个不同自然日出现）。")
            } else {
                lines.append("跨天重复模式（>= 3 天）：")
                for pattern in recurringPatterns {
                    lines.append("  - \(pattern.label)")
                }
            }
            if !automationSuggestions.isEmpty {
                lines.append("低噪音自动化 / Skill 候选：")
                for suggestion in automationSuggestions {
                    lines.append("  - \(suggestion.title)：\(suggestion.rationale)")
                    if !suggestion.sourceMemoryFiles.isEmpty {
                        lines.append("    来源：\(suggestion.sourceMemoryFiles.joined(separator: "、"))")
                    }
                }
            }
            return lines.joined(separator: "\n") + "\n"
        }
    }

    private struct DayBucket {
        var nativeMinutes: Set<Int64> = []
        var interactionMinutes: Set<Int64> = []
    }

    private struct AppSpan {
        var app: String
        var startTick: Int64
        var endTick: Int64
    }

    private static let microsecondPerMinute: Double = 60_000_000
    private static let focusGapMicroseconds: Int64 = 120_000_000
    private static let minimumRecurringDays = 3

    public let root: URL
    public let timeZone: TimeZone

    public init(root: URL, timeZone: TimeZone = .current) {
        self.root = root
        self.timeZone = timeZone
    }

    /// 分析截至 `endDate`（含当天）的最近 7 个自然日行为统计。
    public func analyze(endingOn endDate: Date = Date()) -> Report {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let endDayStart = calendar.startOfDay(for: endDate)
        let startDay = calendar.date(byAdding: .day, value: -6, to: endDayStart) ?? endDayStart
        let windowDays = (0..<7).compactMap { offset -> String? in
            calendar.date(byAdding: .day, value: offset, to: startDay).map { DateFormatting.day($0, timeZone: timeZone) }
        }
        let windowSet = Set(windowDays)
        let windowStart = windowDays.first ?? DateFormatting.day(startDay, timeZone: timeZone)
        let windowEnd = windowDays.last ?? DateFormatting.day(endDayStart, timeZone: timeZone)

        let rows = loadRows()
        var dayBuckets: [String: DayBucket] = [:]
        var appDurations: [String: Double] = [:]
        var patternDays: [String: Set<String>] = [:]
        var patternDayMinutes: [String: [String: Double]] = [:]
        var appSpansByDay: [String: [AppSpan]] = [:]
        var awayByDay: [String: [(start: Int64, end: Int64, reason: String)]] = [:]

        for row in rows {
            guard let type = row["type"] as? String else { continue }
            if type == "away" {
                collectAwayRow(row, windowSet: windowSet, into: &awayByDay)
            } else if type == "segment", (row["status"] as? String) == "sealed" {
                collectSegmentRow(
                    row,
                    windowSet: windowSet,
                    calendar: calendar,
                    dayBuckets: &dayBuckets,
                    appDurations: &appDurations,
                    patternDays: &patternDays,
                    patternDayMinutes: &patternDayMinutes,
                    appSpansByDay: &appSpansByDay
                )
            }
        }

        let totalActive = dayBuckets.values.reduce(0) { $0 + $1.nativeMinutes.count }
        let totalInteraction = dayBuckets.values.reduce(0) { $0 + $1.interactionMinutes.count }
        let (lockedMinutes, idleMinutes) = summarizeAway(awayByDay)
        let (switchCount, longestFocus) = summarizeFocusAndSwitches(appSpansByDay)
        let switchRate = totalActive > 0 ? Double(switchCount) / (Double(totalActive) / 60.0) : 0

        let totalAppMinutes = appDurations.values.reduce(0, +)
        let apps = appDurations
            .map { app, minutes in
                AppUsage(
                    app: app,
                    activeMinutes: (minutes * 10).rounded() / 10,
                    share: totalAppMinutes > 0 ? minutes / totalAppMinutes : 0
                )
            }
            .sorted {
                if $0.activeMinutes != $1.activeMinutes { return $0.activeMinutes > $1.activeMinutes }
                return $0.app < $1.app
            }

        let patterns = buildRecurringPatterns(patternDays)
        let suggestions = buildAutomationSuggestions(patterns: patterns, patternDayMinutes: patternDayMinutes)
        return Report(
            windowStart: windowStart,
            windowEnd: windowEnd,
            activeDays: dayBuckets.count,
            totalActiveMinutes: totalActive,
            totalInteractionMinutes: totalInteraction,
            awayLockedMinutes: (lockedMinutes * 10).rounded() / 10,
            awayIdleMinutes: (idleMinutes * 10).rounded() / 10,
            appMinutes: apps,
            appSwitchCount: switchCount,
            switchesPerActiveHour: (switchRate * 10).rounded() / 10,
            longestFocusStreakMinutes: (longestFocus * 10).rounded() / 10,
            recurringPatterns: patterns,
            automationSuggestions: suggestions
        )
    }

    private func loadRows() -> [[String: Any]] {
        let url = root.appendingPathComponent(BehaviorRollup.filename)
        guard let content = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        var rows: [[String: Any]] = []
        for line in content.split(whereSeparator: \.isNewline) {
            guard let data = line.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                continue
            }
            rows.append(object)
        }
        return rows
    }

    private func collectAwayRow(
        _ row: [String: Any],
        windowSet: Set<String>,
        into awayByDay: inout [String: [(start: Int64, end: Int64, reason: String)]]
    ) {
        guard let date = row["date"] as? String, windowSet.contains(date),
              let periods = row["periods"] as? [[Any]] else { return }
        var parsed: [(start: Int64, end: Int64, reason: String)] = []
        for item in periods where item.count >= 3 {
            guard let start = Self.int64Value(item[0]),
                  let end = Self.int64Value(item[1]),
                  let reason = item[2] as? String,
                  end > start else { continue }
            parsed.append((start, end, reason))
        }
        // 归档按日期递增追加，同一天的后序记录为合并后的最新快照。
        awayByDay[date] = parsed
    }

    private func collectSegmentRow(
        _ row: [String: Any],
        windowSet: Set<String>,
        calendar: Calendar,
        dayBuckets: inout [String: DayBucket],
        appDurations: inout [String: Double],
        patternDays: inout [String: Set<String>],
        patternDayMinutes: inout [String: [String: Double]],
        appSpansByDay: inout [String: [AppSpan]]
    ) {
        guard let origin = Self.int64Value(row["origin"]),
              let parts = row["parts"] as? [[String: Any]] else { return }
        let originMinute = BehaviorRollup.floorDiv(origin, by: BehaviorRollup.minute)

        for part in parts {
            guard let day = part["day"] as? String, windowSet.contains(day) else { continue }
            var bucket = dayBuckets[day, default: DayBucket()]
            for item in (part["native_minutes"] as? [Any]) ?? [] {
                if let minuteOffset = Self.int64Value(item) {
                    bucket.nativeMinutes.insert(originMinute + minuteOffset)
                }
            }
            for item in (part["interaction_minutes"] as? [Any]) ?? [] {
                if let minuteOffset = Self.int64Value(item) {
                    bucket.interactionMinutes.insert(originMinute + minuteOffset)
                }
            }
            dayBuckets[day] = bucket

            for appEntry in (part["apps"] as? [[Any]]) ?? [] where appEntry.count >= 3 {
                guard let app = appEntry[0] as? String,
                      let relStart = Self.int64Value(appEntry[1]),
                      let relEnd = Self.int64Value(appEntry[2]),
                      relEnd >= relStart else { continue }
                let absStart = origin + relStart
                let absEnd = origin + relEnd
                let minutes = max(0.0, Double(absEnd - absStart) / Self.microsecondPerMinute)
                appDurations[app, default: 0] += max(minutes, 1.0)
                appSpansByDay[day, default: []].append(AppSpan(app: app, startTick: absStart, endTick: absEnd))

                let hour = calendar.component(.hour, from: Date(timeIntervalSince1970: Double(absStart) / 1_000_000))
                let bucketStart = (hour / 2) * 2
                let key = "\(app)|\(bucketStart)"
                patternDays[key, default: []].insert(day)
                patternDayMinutes[key, default: [:]][day, default: 0] += max(minutes, 1.0)
            }
        }
    }

    private func summarizeAway(
        _ awayByDay: [String: [(start: Int64, end: Int64, reason: String)]]
    ) -> (locked: Double, idle: Double) {
        var locked = 0.0
        var idle = 0.0
        for periods in awayByDay.values {
            for period in periods {
                let minutes = Double(period.end - period.start) / Self.microsecondPerMinute
                if period.reason == "idle" {
                    idle += minutes
                } else {
                    locked += minutes
                }
            }
        }
        return (locked, idle)
    }

    private func summarizeFocusAndSwitches(_ appSpansByDay: [String: [AppSpan]]) -> (switches: Int, longestFocus: Double) {
        var switches = 0
        var longestMinutes = 0.0
        for day in appSpansByDay.keys.sorted() {
            let sorted = (appSpansByDay[day] ?? []).sorted {
                if $0.startTick != $1.startTick { return $0.startTick < $1.startTick }
                return $0.endTick < $1.endTick
            }
            var currentApp: String?
            var streakStart: Int64 = 0
            var streakEnd: Int64 = 0
            for span in sorted {
                if let prev = currentApp {
                    if span.app == prev && span.startTick - streakEnd <= Self.focusGapMicroseconds {
                        streakEnd = max(streakEnd, span.endTick)
                    } else {
                        if span.app != prev { switches += 1 }
                        let streak = Double(streakEnd - streakStart) / Self.microsecondPerMinute
                        longestMinutes = max(longestMinutes, streak)
                        currentApp = span.app
                        streakStart = span.startTick
                        streakEnd = span.endTick
                    }
                } else {
                    currentApp = span.app
                    streakStart = span.startTick
                    streakEnd = span.endTick
                }
            }
            if currentApp != nil {
                let streak = Double(streakEnd - streakStart) / Self.microsecondPerMinute
                longestMinutes = max(longestMinutes, streak)
            }
        }
        return (switches, longestMinutes)
    }

    private func buildRecurringPatterns(_ patternDays: [String: Set<String>]) -> [RecurringPattern] {
        var patterns: [RecurringPattern] = []
        for (key, days) in patternDays where days.count >= Self.minimumRecurringDays {
            let parts = key.split(separator: "|", maxSplits: 1)
            guard parts.count == 2, let hour = Int(parts[1]) else { continue }
            let app = String(parts[0])
            let sortedDays = days.sorted()
            let rangeLabel = String(format: "%02d:00–%02d:00", hour, hour + 2)
            patterns.append(
                RecurringPattern(
                    app: app,
                    hourBucket: hour,
                    distinctDays: sortedDays.count,
                    days: sortedDays,
                    label: "\(rangeLabel) 常见 \(app)（出现 \(sortedDays.count) 天）"
                )
            )
        }
        return patterns.sorted {
            if $0.distinctDays != $1.distinctDays { return $0.distinctDays > $1.distinctDays }
            if $0.hourBucket != $1.hourBucket { return $0.hourBucket < $1.hourBucket }
            return $0.app < $1.app
        }
    }

    private static func int64Value(_ raw: Any?) -> Int64? {
        guard let raw else { return nil }
        if let value = raw as? Int64 { return value }
        if let value = raw as? Int { return Int64(value) }
        if let number = raw as? NSNumber { return number.int64Value }
        return nil
    }
}
