import Foundation

/// 基于本地 `behavior-rollup.jsonl` 的个人基线与可观测行为状态引擎。
///
/// 仅输出专注、碎片化、交互摩擦与作息偏移等客观行为统计信号，
/// 不生成心理诊断或主观情绪打分，也不强制弹出问卷。
public struct BehaviorStateEngine: Sendable {
    public let root: URL
    public let timeZone: TimeZone
    public let options: BehaviorBaselineOptions

    public init(
        root: URL,
        timeZone: TimeZone = .current,
        options: BehaviorBaselineOptions = BehaviorBaselineOptions()
    ) {
        self.root = root
        self.timeZone = timeZone
        self.options = options
    }

    public func evaluate(date: Date = Date()) -> BehaviorStateReport {
        evaluate(day: DateFormatting.day(date, timeZone: timeZone))
    }

    public func evaluate(day: String) -> BehaviorStateReport {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let targetDate = DateFormatting.parse(day, pattern: "yyyy-MM-dd", timeZone: timeZone, isLenient: false)
            ?? calendar.startOfDay(for: Date())
        let normalizedDay = DateFormatting.day(targetDate, timeZone: timeZone)
        let historyDays = (1...options.lookbackDays).compactMap { offset in
            calendar.date(byAdding: .day, value: -offset, to: targetDate)
                .map { DateFormatting.day($0, timeZone: timeZone) }
        }
        let archive = BehaviorRollupReplay.loadArchive(root: root)
        let allDates = Array(Set([normalizedDay] + historyDays)).sorted()
        let dailyMap = BehaviorRollupReplay.reconstruct(archive: archive, dates: allDates, timeZone: timeZone)
        let tags = BehaviorTagStore.load(root: root)
        return score(
            day: normalizedDay,
            targetDate: targetDate,
            dailyMap: dailyMap,
            userTag: tags[normalizedDay],
            calendar: calendar
        )
    }

    func score(
        day: String,
        targetDate: Date,
        dailyMap: [String: BehaviorDailyMetrics],
        userTag: BehaviorSelfTag? = nil,
        calendar: Calendar
    ) -> BehaviorStateReport {
        let current = dailyMap[day] ?? Self.emptyMetrics(day: day, timeZone: timeZone.identifier)
        let currentQuality = Self.assessQuality(current, options: options)
        let isWeekend = Self.isWeekend(targetDate, calendar: calendar)

        var earlier: [BehaviorDailyMetrics] = []
        var qualities: [String: BehaviorDayQuality] = [day: currentQuality]
        for offset in 1...options.lookbackDays {
            guard let priorDate = calendar.date(byAdding: .day, value: -offset, to: targetDate) else { continue }
            let key = DateFormatting.day(priorDate, timeZone: timeZone)
            guard let metrics = dailyMap[key] else { continue }
            let q = Self.assessQuality(metrics, options: options)
            qualities[key] = q
            if Self.isWeekend(priorDate, calendar: calendar) == isWeekend && q.status == "ok" {
                earlier.append(metrics)
            }
        }

        let eligible = currentQuality.status == "ok"
        var scores: [String: RobustMetricScore] = [:]
        for (name, extractor) in Self.metricExtractors {
            let pastValues = earlier.compactMap(extractor)
            scores[name] = Self.robustScore(
                current: extractor(current),
                past: pastValues,
                minDays: options.minDays,
                eligible: eligible
            )
        }

        let prevDayKey = calendar.date(byAdding: .day, value: -1, to: targetDate)
            .map { DateFormatting.day($0, timeZone: timeZone) }
        let rhythm = Self.rhythmCosine(
            current: current,
            previous: prevDayKey.flatMap { dailyMap[$0] },
            previousQuality: prevDayKey.flatMap { qualities[$0] },
            earlier: earlier,
            eligible: eligible,
            minDays: options.minDays
        )
        let status = !eligible ? "low_coverage" : (earlier.count < options.minDays ? "insufficient_baseline" : "ok")
        let signals = Self.buildSignals(
            status: status,
            quality: currentQuality,
            eligibleDays: earlier.count,
            minDays: options.minDays,
            scores: scores,
            rhythm: rhythm,
            userTag: userTag
        )
        let sevenDay = Self.summarizeSevenDays(
            endingAt: targetDate,
            dailyMap: dailyMap,
            calendar: calendar,
            options: options
        )
        let unknowns = Self.buildUnknowns(
            status: status,
            quality: currentQuality,
            daily: current,
            eligibleDays: earlier.count,
            minDays: options.minDays
        )
        return BehaviorStateReport(
            date: day,
            timeZone: timeZone.identifier,
            bucket: isWeekend ? "weekend" : "weekday",
            status: status,
            eligibleHistoryDays: earlier.count,
            minRequiredHistoryDays: options.minDays,
            quality: currentQuality,
            daily: current,
            metrics: scores,
            rhythmCosine: rhythm,
            signals: signals,
            userTag: userTag,
            sevenDaySummary: sevenDay,
            unknowns: unknowns
        )
    }

    // MARK: - 质量门控与稳健统计

    static func assessQuality(_ metrics: BehaviorDailyMetrics, options: BehaviorBaselineOptions) -> BehaviorDayQuality {
        let cov = metrics.coverage
        let observed = metrics.activeObservationMinutes
        let healthy = cov.healthyObservedMinutes
        let reliable: Double? = observed > 0 ? Double(healthy) / Double(observed) : nil
        let degraded: Double? = cov.sealedSegments > 0 ? Double(cov.degradedSegments) / Double(cov.sealedSegments) : nil
        var reasons: [String] = []
        if healthy < options.minObservedMinutes || reliable == nil || (reliable ?? 0) < options.minHealthyFraction {
            reasons.append("too_few_healthy_observed_minutes")
        }
        if let degraded, degraded > options.maxDegradedFraction {
            reasons.append("too_many_degraded_segments")
        }
        if cov.unsealedSegments > 0 || cov.unreadableSegments > 0
            || cov.damagedLines > 0 || cov.crossTimezonePartsOmitted > 0 {
            reasons.append("incomplete_segments")
        }
        return BehaviorDayQuality(
            status: reasons.isEmpty ? "ok" : "low_coverage",
            healthyObservedMinutes: healthy,
            healthyObservationFraction: reliable,
            degradedSegmentFraction: degraded,
            reasons: reasons
        )
    }

    static func robustScore(
        current: Double?,
        past: [Double],
        minDays: Int,
        eligible: Bool
    ) -> RobustMetricScore {
        guard eligible else {
            return RobustMetricScore(value: current, historyDays: past.count, status: "low_coverage")
        }
        guard past.count >= minDays else {
            return RobustMetricScore(value: current, historyDays: past.count, status: "insufficient_baseline")
        }
        guard let current else {
            return RobustMetricScore(value: nil, historyDays: past.count, status: "missing_metric")
        }
        let center = median(past)
        let deviation = median(past.map { abs($0 - center) })
        if deviation > 0 {
            let z = 0.6745 * (current - center) / deviation
            return RobustMetricScore(value: current, historyDays: past.count, median: center, mad: deviation, z: z, status: "ok")
        }
        if current == center {
            return RobustMetricScore(
                value: current,
                historyDays: past.count,
                median: center,
                mad: 0,
                z: 0.0,
                status: "zero_mad_at_median"
            )
        }
        return RobustMetricScore(
            value: current,
            historyDays: past.count,
            median: center,
            mad: 0,
            z: nil,
            status: "zero_mad_off_median"
        )
    }

    static func cosine(_ left: [Int], _ right: [Int]) -> Double? {
        guard left.count == right.count, !left.isEmpty else { return nil }
        var dot = 0.0
        var normL = 0.0
        var normR = 0.0
        for (a, b) in zip(left, right) {
            let da = Double(a)
            let db = Double(b)
            dot += da * db
            normL += da * da
            normR += db * db
        }
        let denom = sqrt(normL * normR)
        guard denom > 0 else { return nil }
        return min(1.0, dot / denom)
    }

    private static let metricExtractors: [(String, @Sendable (BehaviorDailyMetrics) -> Double?)] = [
        ("switches_per_active_observation_hour", { $0.switchesPerActiveObservationHour }),
        ("cross_sphere_switches", { Double($0.crossSphereSwitches) }),
        ("app_entropy_bits", { $0.appEntropyBits }),
        ("sphere_entropy_bits", { $0.sphereEntropyBits }),
        ("undo_per_active_interaction_hour", { $0.undoPerActiveInteractionHour }),
        ("same_control_click_bursts", { m in
            if m.clicksObserved > 0 && m.clicksWithMatchableTarget == 0 { return nil }
            return Double(m.sameControlClickBursts)
        }),
        ("ping_pong_loops", { Double($0.pingPongLoops) }),
        ("non_paste_edit_codepoints", { m in
            if m.pasteWindowUnavailableEdits > 0 && m.nonPasteEditFragments == 0 && m.pasteAdjacentEdits == 0 {
                return nil
            }
            return Double(m.nonPasteEditCodepoints)
        }),
        ("longest_sustained_session_seconds", { $0.longestSustainedSessionSeconds }),
    ]

    private static func rhythmCosine(
        current: BehaviorDailyMetrics,
        previous: BehaviorDailyMetrics?,
        previousQuality: BehaviorDayQuality?,
        earlier: [BehaviorDailyMetrics],
        eligible: Bool,
        minDays: Int
    ) -> [String: RhythmCosineSummary] {
        let pairs: [(String, (BehaviorDailyMetrics) -> [Int])] = [
            ("observed_minutes", { $0.rhythm24hObserved }),
            ("interaction_minutes", { $0.rhythm24hInteraction }),
        ]
        var result: [String: RhythmCosineSummary] = [:]
        for (name, selector) in pairs {
            let vector = selector(current)
            let validPrior = previous != nil && (previousQuality?.status == "ok")
            let prevScore = (eligible && validPrior) ? previous.flatMap { cosine(vector, selector($0)) } : nil
            let prevStatus: String
            if !eligible || (previous != nil && !validPrior) {
                prevStatus = "low_coverage"
            } else if prevScore == nil {
                prevStatus = "missing_previous_vector"
            } else {
                prevStatus = "ok"
            }
            let sameBucket = earlier.compactMap { cosine(vector, selector($0)) }
            let medianScore = (eligible && sameBucket.count >= minDays) ? median(sameBucket) : nil
            result[name] = RhythmCosineSummary(
                vsPreviousDay: prevScore,
                vsPreviousDayStatus: prevStatus,
                sameBucketHistoryDays: sameBucket.count,
                sameBucketMedianCosine: medianScore
            )
        }
        return result
    }

    private static func buildSignals(
        status: String,
        quality: BehaviorDayQuality,
        eligibleDays: Int,
        minDays: Int,
        scores: [String: RobustMetricScore],
        rhythm: [String: RhythmCosineSummary],
        userTag: BehaviorSelfTag?
    ) -> [BehaviorStateSignal] {
        if status == "low_coverage" {
            return [BehaviorStateSignal(
                kind: .lowCoverage,
                label: "覆盖不足",
                summary: "当日观测数据尚未达到基线质量门槛（\(quality.reasons.joined(separator: "、"))）。",
                supportingMetrics: ["healthy_observed_minutes"],
                alternativeExplanations: ["可能只是当天未长时间使用这台 Mac，或部分时段处于暂停／监听降级状态。"]
            )]
        }
        if status == "insufficient_baseline" {
            return [BehaviorStateSignal(
                kind: .insufficientBaseline,
                label: "基线累积中",
                summary: "有效同桶历史仅 \(eligibleDays) 天（需至少 \(minDays) 天）才能建立个人基线。",
                supportingMetrics: [],
                alternativeExplanations: ["冷启动阶段仅展示原始观测计数，不计算相对偏离结论。"]
            )]
        }
        if let tag = userTag, tag.suppressDeviationInference {
            let label = BehaviorSelfTag.preset(for: tag.tag)?.label ?? tag.tag
            return [BehaviorStateSignal(
                kind: .calibratedRoutine,
                label: "已标注例行",
                summary: "当日已由用户标记为「\(label)」，保留原始指标并暂停自动偏离推断。",
                supportingMetrics: [],
                alternativeExplanations: ["例行活动（如发版、会议或休假）通常会导致节奏与平时不同。"]
            )]
        }
        var signals: [BehaviorStateSignal] = []
        let sustainedZ = scores["longest_sustained_session_seconds"]?.z ?? 0
        let switchZ = scores["switches_per_active_observation_hour"]?.z ?? 0
        let entropyZ = scores["sphere_entropy_bits"]?.z ?? 0
        let undoZ = scores["undo_per_active_interaction_hour"]?.z ?? 0
        let clickZ = scores["same_control_click_bursts"]?.z ?? 0
        let pingPongZ = scores["ping_pong_loops"]?.z ?? 0
        let cosineMedian = rhythm["observed_minutes"]?.sameBucketMedianCosine

        if sustainedZ >= 1.5 && switchZ <= -0.5 {
            signals.append(BehaviorStateSignal(
                kind: .focus,
                label: "持续投入较高",
                summary: "连续交互块显著拉长，同时单位小时应用切换频率低于个人中位数。",
                supportingMetrics: ["longest_sustained_session_seconds", "switches_per_active_observation_hour"],
                alternativeExplanations: ["可能处于长段编码或写作，也可能是长时间阅读或单一全屏任务。"]
            ))
        }
        if switchZ >= 1.5 || entropyZ >= 1.5 || pingPongZ >= 1.5 {
            signals.append(BehaviorStateSignal(
                kind: .fragmentation,
                label: "切换频次偏高",
                summary: "应用切换、跨工作域分散度或往返切换（A→B→A→B）高于个人基线。",
                supportingMetrics: ["switches_per_active_observation_hour", "sphere_entropy_bits", "ping_pong_loops"],
                alternativeExplanations: ["联调、代码评审、会议穿插与查阅资料都会自然抬高切换频次。"]
            ))
        }
        if undoZ >= 1.5 || clickZ >= 1.5 {
            signals.append(BehaviorStateSignal(
                kind: .friction,
                label: "交互摩擦升高",
                summary: "撤销操作（Cmd+Z）或同控件短时连击频率高于历史同桶中位数。",
                supportingMetrics: ["undo_per_active_interaction_hour", "same_control_click_bursts"],
                alternativeExplanations: ["可能正在精细排版、反复试验，或遇到应用响应迟缓／界面卡顿。"]
            ))
        }
        if let cosineMedian, cosineMedian < 0.65 {
            signals.append(BehaviorStateSignal(
                kind: .scheduleShift,
                label: "作息时段偏移",
                summary: String(format: "24 小时活跃分布与历史同桶中位余弦相似度为 %.2f，时段分布明显不同。", cosineMedian),
                supportingMetrics: ["rhythm_24h_cosine"],
                alternativeExplanations: ["可能源于临时会议安排、外出、跨时区协作或主动调整工作时段。"]
            ))
        }
        if signals.isEmpty {
            signals.append(BehaviorStateSignal(
                kind: .steady,
                label: "节律平稳",
                summary: "当日各项可观测节律指标均落在个人历史基线的常规波动区间内。",
                supportingMetrics: [],
                alternativeExplanations: ["平稳仅表示与近期历史统计接近，不直接评价产出质量。"]
            ))
        }
        return signals
    }

    private static func summarizeSevenDays(
        endingAt targetDate: Date,
        dailyMap: [String: BehaviorDailyMetrics],
        calendar: Calendar,
        options: BehaviorBaselineOptions
    ) -> BehaviorSevenDaySummary {
        let items = (0..<7).compactMap { offset -> BehaviorDailyMetrics? in
            guard let d = calendar.date(byAdding: .day, value: -offset, to: targetDate) else { return nil }
            return dailyMap[DateFormatting.day(d, timeZone: calendar.timeZone)]
        }
        let active = items.filter { $0.activeObservationMinutes > 0 }
        let eligible = items.filter { assessQuality($0, options: options).status == "ok" }
        let avgActive = active.isEmpty ? 0 : Double(active.reduce(0) { $0 + $1.activeObservationMinutes }) / Double(active.count)
        let rates = active.compactMap(\.switchesPerActiveObservationHour)
        let avgSwitches = rates.isEmpty ? nil : rates.reduce(0, +) / Double(rates.count)
        let sustained = active.compactMap(\.longestSustainedSessionSeconds)
        let avgSustained = sustained.isEmpty ? nil : sustained.reduce(0, +) / Double(sustained.count)
        let friction = active.reduce(0) { $0 + $1.undoCount + $1.sameControlClickBursts + $1.pingPongLoops }
        return BehaviorSevenDaySummary(
            activeDays: active.count,
            eligibleDays: eligible.count,
            averageActiveMinutes: avgActive,
            averageSwitchesPerHour: avgSwitches,
            averageLongestSustainedSeconds: avgSustained,
            totalFrictionEvents: friction
        )
    }

    private static func buildUnknowns(
        status: String,
        quality: BehaviorDayQuality,
        daily: BehaviorDailyMetrics,
        eligibleDays: Int,
        minDays: Int
    ) -> [String] {
        var list = ["不包含离线讨论、手机操作与睡眠时长"]
        if status == "insufficient_baseline" {
            list.append("有效同桶历史 \(eligibleDays) 天（需至少 \(minDays) 天）")
        }
        if quality.status == "low_coverage" {
            list.append("存在未达到质量门控的观测缺口：\(quality.reasons.joined(separator: "、"))")
        }
        if daily.clicksObserved > 0 && daily.clicksWithMatchableTarget == 0 {
            list.append("当日点击缺少可匹配控件身份，未计入连击摩擦")
        }
        if daily.pasteWindowUnavailableEdits > 0 {
            list.append("有 \(daily.pasteWindowUnavailableEdits) 次编辑缺少窗口编号，已从非粘贴长度分布排除")
        }
        return list
    }

    private static func isWeekend(_ date: Date, calendar: Calendar) -> Bool {
        let weekday = calendar.component(.weekday, from: date)
        return weekday == 1 || weekday == 7
    }

    static func median(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        let mid = sorted.count / 2
        if sorted.count % 2 == 1 { return sorted[mid] }
        return (sorted[mid - 1] + sorted[mid]) / 2.0
    }

    private static func emptyMetrics(day: String, timeZone: String) -> BehaviorDailyMetrics {
        BehaviorDailyMetrics(
            date: day,
            timeZone: timeZone,
            coverage: BehaviorCoverageStats(),
            activeObservationMinutes: 0,
            activeInteractionMinutes: 0,
            rhythm24hObserved: Array(repeating: 0, count: 24),
            rhythm24hInteraction: Array(repeating: 0, count: 24),
            switchesCount: 0,
            withinSphereSwitches: 0,
            crossSphereSwitches: 0,
            switchesPerActiveObservationHour: nil,
            switchesPerActiveInteractionHour: nil,
            observedDwellSeconds: 0,
            appEntropyBits: nil,
            sphereEntropyBits: nil,
            undoCount: 0,
            undoPerActiveInteractionHour: nil,
            sameControlClickBursts: 0,
            pingPongLoops: 0,
            clicksObserved: 0,
            clicksWithMatchableTarget: 0,
            nonPasteEditCodepoints: 0,
            nonPasteEditFragments: 0,
            pasteAdjacentEdits: 0,
            pasteWindowUnavailableEdits: 0,
            replacementFraction: nil,
            microBlockCount: 0,
            longestMicroBlockSeconds: nil,
            sustainedSessionCount: 0,
            longestSustainedSessionSeconds: nil,
            overnightSilenceSeconds: nil,
            overnightKnownAwaySeconds: nil
        )
    }
}
