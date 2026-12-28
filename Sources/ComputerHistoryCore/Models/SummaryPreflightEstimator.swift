import Foundation

/// 触发重算或手动生成报告前的粗略消耗预估（纯本地读取，不发起网络请求）。
public struct SummaryPreflightEstimate: Sendable, Equatable {
    public let memoryCount: Int
    public let characterCount: Int
    public let lowTokens: Int
    public let highTokens: Int
    public let lowCost: Double?
    public let highCost: Double?
    public let currency: String?

    public var summaryText: String {
        guard memoryCount > 0 else { return "暂无待处理记忆材料" }
        let base = "粗略预估：\(memoryCount) 段记忆，约 \(formatCount(lowTokens))–\(formatCount(highTokens)) token"
        if let lowCost, let highCost, let currency {
            return base + "（约 \(currency) \(String(format: "%.3f", lowCost))–\(String(format: "%.3f", highCost))）"
        }
        return base + "（未配置单价，仅供参考）"
    }

    private func formatCount(_ value: Int) -> String {
        if value >= 1_000 {
            return String(format: "%.1fk", Double(value) / 1_000)
        }
        return "\(value)"
    }
}

public enum SummaryPreflightEstimator {
    /// 估算重算某一天或全部时间线总结的粗略消耗。
    public static func estimateTimeline(
        root: URL,
        day: String? = nil,
        pricing: ModelPricing? = nil,
        timeZone: TimeZone = .current
    ) -> SummaryPreflightEstimate {
        let entries = MemoryIndex.load(from: root.appendingPathComponent("memories"))
            .entries
            .filter { $0.granularity == "10min" }
            .filter { day == nil || $0.dayLabel(timeZone: timeZone) == day }
        return buildEstimate(entries: entries, pricing: pricing)
    }

    /// 估算生成指定日报或周报的粗略消耗。
    public static func estimateReport(
        root: URL,
        period: ReportPeriod,
        pricing: ModelPricing? = nil
    ) -> SummaryPreflightEstimate {
        let entries = ActivityExport.entries(root: root, period: period)
        return buildEstimate(entries: entries, pricing: pricing)
    }

    private static func buildEstimate(
        entries: [MemoryIndex.Entry],
        pricing: ModelPricing?
    ) -> SummaryPreflightEstimate {
        let chars = entries.reduce(0) { $0 + ActivityExport.text(for: $1).count }
        // 中文与混合 Markdown 粗略区间：约 0.55–1.0 token/字符，另加每批约 800–2000 输出 token。
        let lowInput = Int(Double(chars) * 0.55)
        let highInput = Int(Double(chars) * 1.0)
        let lowOutput = entries.isEmpty ? 0 : 800
        let highOutput = entries.isEmpty ? 0 : max(2_000, entries.count * 250)
        let lowTotal = lowInput + lowOutput
        let highTotal = highInput + highOutput
        let lowCost = pricing.map {
            (Double(lowInput) * $0.inputPerMillion + Double(lowOutput) * $0.outputPerMillion) / 1_000_000
        }
        let highCost = pricing.map {
            (Double(highInput) * $0.inputPerMillion + Double(highOutput) * $0.outputPerMillion) / 1_000_000
        }
        return SummaryPreflightEstimate(
            memoryCount: entries.count,
            characterCount: chars,
            lowTokens: lowTotal,
            highTokens: highTotal,
            lowCost: lowCost,
            highCost: highCost,
            currency: pricing?.currency
        )
    }
}
