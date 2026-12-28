import ComputerHistoryCore
import SwiftUI

/// 用量面板顶部汇总仪表盘：总花费（区分实报/估算）、缓存命中率、思考占比、浪费开销、预算进度与未知费用盲区告警。
struct UsageDashboardHeader: View {
    let title: String
    let analytics: ModelUsageAnalytics
    let onOpenBudgetSettings: () -> Void

    var body: some View {
        let costSummary = formatCosts(analytics.costs)
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text(title + " · 总花费")
                            .font(DesignTokens.Typography.captionMedium)
                            .foregroundStyle(.secondary)
                        if analytics.reportedCostCount > 0 && analytics.estimatedCostCount == 0 {
                            badge("实报", color: .green)
                        } else if analytics.reportedCostCount > 0 {
                            badge("实报+估算", color: .accentColor)
                        } else if analytics.estimatedCostCount > 0 {
                            badge("估算", color: .secondary)
                        }
                    }
                    Text(costSummary)
                        .font(DesignTokens.Typography.roundedTotal)
                        .foregroundStyle(.primary)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 2) {
                    Text("\(analytics.requestCount) 次请求")
                        .font(DesignTokens.Typography.footnoteSemibold)
                        .foregroundStyle(.primary)
                    Text("入 \(formatTokens(analytics.promptTokens)) · 出 \(formatTokens(analytics.completionTokens))")
                        .font(DesignTokens.Typography.monoCaption)
                        .foregroundStyle(.secondary)
                }
            }

            HStack(spacing: 8) {
                if let hitRate = analytics.cacheHitRate {
                    Text(String(format: "缓存命中 %.0f%%", hitRate * 100))
                        .font(DesignTokens.Typography.caption)
                        .foregroundStyle(.secondary)
                }
                if let reasoningShare = analytics.reasoningShare, analytics.reasoningTokens > 0 {
                    Text(String(format: "思考占比 %.0f%%", reasoningShare * 100))
                        .font(DesignTokens.Typography.caption)
                        .foregroundStyle(.secondary)
                        .help("思考 token 已计入输出 token 计费")
                }
                if analytics.waste.count > 0 {
                    Text("重试/失败 \(analytics.waste.count) 次")
                        .font(DesignTokens.Typography.captionMedium)
                        .foregroundStyle(.orange)
                }
                Spacer()
                if analytics.unknownCostCount > 0 {
                    Text("\(analytics.unknownCostCount) 次未知")
                        .font(DesignTokens.Typography.caption)
                        .foregroundStyle(.tertiary)
                }
            }

            if let budget = analytics.budgetStatus {
                budgetProgressSection(budget)
            } else if let suggested = suggestedDailyBudgetText {
                HStack(spacing: 6) {
                    Text(suggested)
                        .font(DesignTokens.Typography.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("设置预算") { onOpenBudgetSettings() }
                        .buttonStyle(.plain)
                        .font(DesignTokens.Typography.captionMedium)
                        .foregroundStyle(Color.accentColor)
                }
            }

            if analytics.showsUnknownCostBlindSpotWarning {
                HStack(spacing: 4) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(DesignTokens.Typography.caption)
                    Text("连续 \(analytics.consecutiveUnknownCostCount) 次请求费用未知，金额预算可能无法准确生效")
                        .font(DesignTokens.Typography.caption)
                }
                .foregroundStyle(.orange)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.primary.opacity(0.04))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.06), lineWidth: 1)
                )
        )
    }

    @ViewBuilder
    private func budgetProgressSection(_ budget: ModelUsageAnalytics.BudgetStatus) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if let daily = budget.dailyBudget, let currency = budget.currency, daily > 0 {
                progressRow(
                    label: "今日预算",
                    valueText: "\(currency) \(String(format: "%.3f", budget.dailySpent)) / \(String(format: "%.2f", daily))",
                    ratio: budget.dailySpent / daily
                )
            } else if let monthly = budget.monthlyBudget, let currency = budget.currency, monthly > 0 {
                progressRow(
                    label: "本月预算",
                    valueText: "\(currency) \(String(format: "%.3f", budget.monthlySpent)) / \(String(format: "%.2f", monthly))",
                    ratio: budget.monthlySpent / monthly
                )
            } else if let limit = budget.dailyTokenLimit, limit > 0 {
                progressRow(
                    label: "今日 Token",
                    valueText: "\(formatTokens(budget.dailyTokens)) / \(formatTokens(limit))",
                    ratio: Double(budget.dailyTokens) / Double(limit)
                )
            } else if let limit = budget.dailyRequestLimit, limit > 0 {
                progressRow(
                    label: "今日次数",
                    valueText: "\(budget.dailyRequests) / \(limit)",
                    ratio: Double(budget.dailyRequests) / Double(limit)
                )
            }
        }
    }

    private func progressRow(label: String, valueText: String, ratio: Double) -> some View {
        let clamped = min(1, max(0, ratio))
        let tint: Color = ratio >= 1 ? .red : (ratio >= 0.8 ? .orange : .accentColor)
        return VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(label)
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Text(valueText)
                    .font(DesignTokens.Typography.monoCaption)
                    .foregroundStyle(ratio >= 0.8 ? tint : .secondary)
                Button("调整") { onOpenBudgetSettings() }
                    .buttonStyle(.plain)
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(Color.accentColor)
            }
            ProgressView(value: clamped)
                .tint(tint)
                .controlSize(.small)
        }
    }

    private var suggestedDailyBudgetText: String? {
        guard let currency = analytics.averageDailyCostLast7Days.keys.sorted().first,
              let avg = analytics.averageDailyCostLast7Days[currency],
              avg > 0 else {
            return nil
        }
        let suggested = max(0.5, (avg * 1.3 * 10).rounded() / 10)
        return "近 7 日均 \(currency) \(String(format: "%.2f", avg))，建议日预算 \(currency) \(String(format: "%.1f", suggested))"
    }

    private func badge(_ text: String, color: Color) -> some View {
        Text(text)
            .font(DesignTokens.Typography.captionSemibold)
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .background(color.opacity(0.14))
            .foregroundStyle(color)
            .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
    }
}

/// 可折叠的任务拆解、浪费开销与 7/30 天每日趋势卡片（默认折叠，不推高主列表首屏）。
struct UsageBreakdownDisclosure: View {
    let analytics: ModelUsageAnalytics
    @State private var expanded = false
    @State private var trendDays = 7

    var body: some View {
        DisclosureGroup("按任务拆解与趋势", isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 10) {
                if !analytics.taskBreakdown.isEmpty {
                    let maxTokens = max(1, analytics.taskBreakdown.map(\.totalTokens).max() ?? 1)
                    VStack(alignment: .leading, spacing: 5) {
                        Text("按任务消耗")
                            .font(DesignTokens.Typography.captionMedium)
                            .foregroundStyle(.secondary)
                        ForEach(analytics.taskBreakdown) { item in
                            VStack(alignment: .leading, spacing: 2) {
                                HStack {
                                    Text(item.label)
                                        .font(DesignTokens.Typography.caption)
                                    Spacer()
                                    Text("\(item.count) 次 · \(formatTokens(item.totalTokens)) · \(formatCosts(item.costs))")
                                        .font(DesignTokens.Typography.monoCaption)
                                        .foregroundStyle(.secondary)
                                }
                                GeometryReader { geo in
                                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                                        .fill(Color.accentColor.opacity(0.5))
                                        .frame(
                                            width: max(2, geo.size.width * CGFloat(item.totalTokens) / CGFloat(maxTokens)),
                                            height: 4
                                        )
                                }
                                .frame(height: 4)
                            }
                        }
                    }
                }

                if analytics.waste.count > 0 {
                    HStack {
                        Text("重试 / 降级 / 异常浪费")
                            .font(DesignTokens.Typography.captionMedium)
                            .foregroundStyle(.orange)
                        Spacer()
                        Text("\(analytics.waste.count) 次 · \(formatTokens(analytics.waste.totalTokens)) · \(formatCosts(analytics.waste.costs))")
                            .font(DesignTokens.Typography.monoCaption)
                            .foregroundStyle(.secondary)
                    }
                }

                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("每日趋势")
                            .font(DesignTokens.Typography.captionMedium)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Picker("天数", selection: $trendDays) {
                            Text("7 天").tag(7)
                            Text("30 天").tag(30)
                        }
                        .pickerStyle(.segmented)
                        .frame(width: 110)
                        .labelsHidden()
                    }
                    let points = trendDays == 30 ? analytics.trend30Days : analytics.trend7Days
                    let peak = max(1, points.map(\.totalTokens).max() ?? 1)
                    HStack(alignment: .bottom, spacing: 2) {
                        ForEach(points) { point in
                            RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                                .fill(point.totalTokens > 0 ? Color.accentColor.opacity(0.7) : Color.primary.opacity(0.08))
                                .frame(maxWidth: .infinity)
                                .frame(height: max(3, 36 * CGFloat(point.totalTokens) / CGFloat(peak)))
                                .help("\(point.day)：\(point.count) 次 · \(formatTokens(point.totalTokens)) token · \(formatCosts(point.costs))")
                        }
                    }
                    .frame(height: 38)
                }
            }
            .padding(.top, 6)
        }
        .font(DesignTokens.Typography.captionMedium)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(0.025))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.05), lineWidth: 1)
                )
        )
    }
}

/// 统一与模板模式复用的预算与无单价限额编辑区。
struct BudgetLimitFields: View {
    @Binding var dailyBudget: String
    @Binding var monthlyBudget: String
    @Binding var dailyTokenLimit: String
    @Binding var dailyRequestLimit: String
    @Binding var throttleMode: BudgetThrottleMode
    var contextSummary: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let contextSummary {
                Text(contextSummary)
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(.secondary)
            }
            SettingsField("每日预算", text: $dailyBudget, placeholder: "留空表示不限制（需填单价）", id: "model-daily")
            SettingsField("每月预算", text: $monthlyBudget, placeholder: "留空表示不限制（需填单价）", id: "model-monthly")
            SettingsField("每日 Token 上限", text: $dailyTokenLimit, placeholder: "留空不限（无需单价）", id: "model-daily-tokens")
            SettingsField("每日请求次数上限", text: $dailyRequestLimit, placeholder: "留空不限（无需单价）", id: "model-daily-requests")
            SettingsPicker(
                "达上限策略",
                selection: $throttleMode,
                choices: BudgetThrottleMode.allCases.map { ($0, $0.label) }
            )
            Text("达到任意上限的 80% 时会发出一次提醒；Token 与次数限额无需填写单价即可生效。")
                .font(DesignTokens.Typography.caption)
                .foregroundStyle(.secondary)
        }
    }
}

private func formatTokens(_ count: Int) -> String {
    if count >= 1_000_000 {
        return String(format: "%.1fM", Double(count) / 1_000_000)
    }
    if count >= 1_000 {
        return String(format: "%.1fk", Double(count) / 1_000)
    }
    return "\(count)"
}

private func formatCosts(_ costs: [String: Double]) -> String {
    guard !costs.isEmpty else { return "—" }
    return costs.keys.sorted()
        .map { "\($0) " + String(format: "%.4f", costs[$0] ?? 0) }
        .joined(separator: " / ")
}
