import Foundation

/// 工作域默认分组，仅依据应用标识符归类，不区分同一应用内的具体用途。
public enum WorkingSphere {
    public static let defaultMappings: [(name: String, patterns: [String])] = [
        ("coding", [
            "com.apple.terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty",
            "com.microsoft.vscode", "com.jetbrains.*", "com.apple.dt.xcode",
            "dev.zed.zed", "com.openai.codex",
        ]),
        ("communication", [
            "com.apple.mail", "com.apple.ichat", "com.tinyspeck.slackmacgap",
            "com.tencent.xinwechat", "com.tencent.qq", "com.microsoft.teams*",
            "com.hnc.discord",
        ]),
        ("browser_research", [
            "com.apple.safari*", "com.google.chrome*", "org.mozilla.firefox*",
            "com.microsoft.edgemac*", "company.thebrowser.browser",
        ]),
        ("media_leisure", [
            "com.apple.music", "com.apple.tv", "com.spotify.client",
            "com.valvesoftware.steam", "org.videolan.vlc", "sh.ppy.osu",
        ]),
    ]

    public static func classify(
        app: String,
        mappings: [(name: String, patterns: [String])] = defaultMappings
    ) -> String {
        let folded = app.lowercased()
        for (name, patterns) in mappings {
            for pattern in patterns {
                let target = pattern.lowercased()
                if target.hasSuffix("*") {
                    if folded.hasPrefix(target.dropLast()) { return name }
                } else if folded == target {
                    return name
                }
            }
        }
        return "other"
    }
}

/// 单日行为归档覆盖与健康统计，用于冷启动与数据缺口门控。
public struct BehaviorCoverageStats: Codable, Sendable, Equatable {
    public var sealedSegments: Int = 0
    public var unsealedSegments: Int = 0
    public var unreadableSegments: Int = 0
    public var healthySegments: Int = 0
    public var degradedSegments: Int = 0
    public var damagedLines: Int = 0
    public var healthyObservedMinutes: Int = 0
    public var crossTimezoneSegmentsRebucketed: Int = 0
    public var crossTimezonePartsOmitted: Int = 0

    public init(
        sealedSegments: Int = 0,
        unsealedSegments: Int = 0,
        unreadableSegments: Int = 0,
        healthySegments: Int = 0,
        degradedSegments: Int = 0,
        damagedLines: Int = 0,
        healthyObservedMinutes: Int = 0,
        crossTimezoneSegmentsRebucketed: Int = 0,
        crossTimezonePartsOmitted: Int = 0
    ) {
        self.sealedSegments = sealedSegments
        self.unsealedSegments = unsealedSegments
        self.unreadableSegments = unreadableSegments
        self.healthySegments = healthySegments
        self.degradedSegments = degradedSegments
        self.damagedLines = damagedLines
        self.healthyObservedMinutes = healthyObservedMinutes
        self.crossTimezoneSegmentsRebucketed = crossTimezoneSegmentsRebucketed
        self.crossTimezonePartsOmitted = crossTimezonePartsOmitted
    }
}

/// 从 `behavior-rollup.jsonl` 无内容重建的单日可观测行为指标。
public struct BehaviorDailyMetrics: Codable, Sendable, Equatable {
    public var date: String
    public var timeZone: String
    public var coverage: BehaviorCoverageStats
    public var activeObservationMinutes: Int
    public var activeInteractionMinutes: Int
    public var rhythm24hObserved: [Int]
    public var rhythm24hInteraction: [Int]
    public var switchesCount: Int
    public var withinSphereSwitches: Int
    public var crossSphereSwitches: Int
    public var switchesPerActiveObservationHour: Double?
    public var switchesPerActiveInteractionHour: Double?
    public var observedDwellSeconds: Double
    public var appEntropyBits: Double?
    public var sphereEntropyBits: Double?
    public var undoCount: Int
    public var undoPerActiveInteractionHour: Double?
    public var sameControlClickBursts: Int
    public var pingPongLoops: Int
    public var clicksObserved: Int
    public var clicksWithMatchableTarget: Int
    public var nonPasteEditCodepoints: Int
    public var nonPasteEditFragments: Int
    public var pasteAdjacentEdits: Int
    public var pasteWindowUnavailableEdits: Int
    public var replacementFraction: Double?
    public var microBlockCount: Int
    public var longestMicroBlockSeconds: Double?
    public var sustainedSessionCount: Int
    public var longestSustainedSessionSeconds: Double?
    public var overnightSilenceSeconds: Double?
    public var overnightKnownAwaySeconds: Double?
}

/// 个人基线计算参数，与 `Research/BehaviorReplay/baseline.py` 保持一致。
public struct BehaviorBaselineOptions: Codable, Sendable, Equatable {
    public var lookbackDays: Int
    public var minDays: Int
    public var minObservedMinutes: Int
    public var minHealthyFraction: Double
    public var maxDegradedFraction: Double

    public init(
        lookbackDays: Int = 90,
        minDays: Int = 7,
        minObservedMinutes: Int = 60,
        minHealthyFraction: Double = 0.7,
        maxDegradedFraction: Double = 0.2
    ) {
        self.lookbackDays = max(1, lookbackDays)
        self.minDays = max(1, minDays)
        self.minObservedMinutes = max(1, minObservedMinutes)
        self.minHealthyFraction = min(1, max(0, minHealthyFraction))
        self.maxDegradedFraction = min(1, max(0, maxDegradedFraction))
    }
}

/// 单日数据质量评估结果。
public struct BehaviorDayQuality: Codable, Sendable, Equatable {
    public var status: String
    public var healthyObservedMinutes: Int
    public var healthyObservationFraction: Double?
    public var degradedSegmentFraction: Double?
    public var reasons: [String]
}

/// 单项指标的稳健统计（Median/MAD）结果。
public struct RobustMetricScore: Codable, Sendable, Equatable {
    public var value: Double?
    public var historyDays: Int
    public var median: Double?
    public var mad: Double?
    public var z: Double?
    public var status: String
}

/// 24 小时节律向量余弦相似度汇总。
public struct RhythmCosineSummary: Codable, Sendable, Equatable {
    public var vsPreviousDay: Double?
    public var vsPreviousDayStatus: String
    public var sameBucketHistoryDays: Int
    public var sameBucketMedianCosine: Double?
}

/// 可观测行为状态与节律信号（不包含心理诊断或主观评分）。
public struct BehaviorStateSignal: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable, Equatable {
        case focus
        case fragmentation
        case friction
        case scheduleShift = "schedule_shift"
        case steady
        case insufficientBaseline = "insufficient_baseline"
        case lowCoverage = "low_coverage"
        case calibratedRoutine = "calibrated_routine"
    }

    public var kind: Kind
    public var label: String
    public var summary: String
    public var supportingMetrics: [String]
    public var alternativeExplanations: [String]
}

/// 用户可选的当日例行标签与校准备注（不弹窗、不强制填写）。
public struct BehaviorSelfTag: Codable, Sendable, Equatable {
    public struct Preset: Identifiable, Sendable, Equatable {
        public var id: String
        public var label: String
        public var suppressesDeviation: Bool
    }

    public static let presets: [Preset] = [
        Preset(id: "deep_work", label: "深度工作", suppressesDeviation: false),
        Preset(id: "meeting_heavy", label: "会议密集", suppressesDeviation: true),
        Preset(id: "release_day", label: "发版日", suppressesDeviation: true),
        Preset(id: "research", label: "调研阅读", suppressesDeviation: false),
        Preset(id: "routine_shift", label: "作息调整", suppressesDeviation: true),
        Preset(id: "rest_day", label: "休息日", suppressesDeviation: true),
    ]

    public var date: String
    public var tag: String
    public var note: String?
    public var suppressDeviationInference: Bool
    public var updatedAt: Date

    public init(
        date: String,
        tag: String,
        note: String? = nil,
        suppressDeviationInference: Bool = false,
        updatedAt: Date = Date()
    ) {
        self.date = date
        self.tag = tag
        self.note = note
        self.suppressDeviationInference = suppressDeviationInference
        self.updatedAt = updatedAt
    }

    public static func preset(for tag: String) -> Preset? {
        presets.first { $0.id == tag }
    }
}

/// 独立存储的可选用户自标注（`behavior-tags.json`，权限 `0o600`）。
public enum BehaviorTagStore {
    public static let fileName = "behavior-tags.json"

    public static func fileURL(root: URL) -> URL {
        root.appendingPathComponent(fileName)
    }

    public static func load(root: URL) -> [String: BehaviorSelfTag] {
        let url = fileURL(root: root)
        guard let data = try? Data(contentsOf: url) else { return [:] }
        let decoder = EventStreamJSON.makeDecoder(acceptingLegacyNumericDates: true)
        return (try? decoder.decode([String: BehaviorSelfTag].self, from: data)) ?? [:]
    }

    public static func set(_ tag: BehaviorSelfTag, root: URL) throws {
        var all = load(root: root)
        all[tag.date] = tag
        try save(all, root: root)
    }

    public static func remove(date: String, root: URL) throws {
        var all = load(root: root)
        all.removeValue(forKey: date)
        try save(all, root: root)
    }

    private static func save(_ map: [String: BehaviorSelfTag], root: URL) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let encoder = EventStreamJSON.makeEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(map)
        let target = fileURL(root: root)
        try data.write(to: target, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
    }
}

/// 最近七个自然日的行为状态汇总，用于面板与 CLI 概览。
public struct BehaviorSevenDaySummary: Codable, Sendable, Equatable {
    public var activeDays: Int
    public var eligibleDays: Int
    public var averageActiveMinutes: Double
    public var averageSwitchesPerHour: Double?
    public var averageLongestSustainedSeconds: Double?
    public var totalFrictionEvents: Int
}

/// 单个自然日的行为状态与个人基线报告。
public struct BehaviorStateReport: Codable, Sendable, Equatable {
    public var date: String
    public var timeZone: String
    public var bucket: String
    public var status: String
    public var eligibleHistoryDays: Int
    public var minRequiredHistoryDays: Int
    public var quality: BehaviorDayQuality
    public var daily: BehaviorDailyMetrics
    public var metrics: [String: RobustMetricScore]
    public var rhythmCosine: [String: RhythmCosineSummary]
    public var signals: [BehaviorStateSignal]
    public var userTag: BehaviorSelfTag?
    public var sevenDaySummary: BehaviorSevenDaySummary
    public var unknowns: [String]

    public func renderText() -> String {
        var lines: [String] = [
            "行为状态与节律（\(date)，\(bucket == "weekend" ? "周末" : "工作日")，\(timeZone)）",
            "状态：\(statusLabel)（有效同桶历史 \(eligibleHistoryDays)/\(minRequiredHistoryDays) 天）",
            "观测覆盖：\(daily.activeObservationMinutes) 分钟（明确交互 \(daily.activeInteractionMinutes) 分钟，"
                + "健康分钟 \(quality.healthyObservedMinutes)）",
        ]
        if let tag = userTag {
            let label = BehaviorSelfTag.preset(for: tag.tag)?.label ?? tag.tag
            let notePart = tag.note.flatMap { $0.isEmpty ? nil : "：\($0)" } ?? ""
            lines.append("用户标记：\(label)\(notePart)")
        }
        if !signals.isEmpty {
            lines.append("观察信号：")
            for signal in signals {
                lines.append("  - [\(signal.label)] \(signal.summary)")
                if !signal.alternativeExplanations.isEmpty {
                    lines.append("    可能解释：\(signal.alternativeExplanations.joined(separator: "；"))")
                }
            }
        }
        let switchesText = daily.switchesPerActiveObservationHour
            .map { String(format: "%.1f 次/小时", $0) } ?? "—"
        let sustainedText = daily.longestSustainedSessionSeconds
            .map { String(format: "%.1f 分钟", $0 / 60.0) } ?? "—"
        lines.append("关键指标：切换 \(switchesText)，最长持续交互 \(sustainedText)，"
            + "撤销 \(daily.undoCount) 次，连击 \(daily.sameControlClickBursts) 次，乒乓 \(daily.pingPongLoops) 次")
        if !unknowns.isEmpty {
            lines.append("未知与盲区：\(unknowns.joined(separator: "；"))")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private var statusLabel: String {
        switch status {
        case "ok": return "基线已建立"
        case "insufficient_baseline": return "历史不足以建立基线"
        case "low_coverage": return "当日覆盖不足"
        default: return status
        }
    }
}
