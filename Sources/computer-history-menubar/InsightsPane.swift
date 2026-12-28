import ComputerHistoryCore
import SwiftUI

/// 按需打开的行为节律、个人基线、跨天自动化建议与结果核对页（零弹窗、零心理诊断）。
struct InsightsPane: View {
    @ObservedObject var model: StatusModel

    var body: some View {
        PanelPage(
            title: "行为节律与建议",
            backHelp: "返回时间线",
            onBack: { model.pop() },
            trailing: {
                Button {
                    model.loadInsights()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(DesignTokens.Typography.footnoteSemibold)
                }
                .buttonStyle(.plain)
                .disabled(model.insightsLoading)
                .help("刷新本地行为统计与建议")
                .accessibilityLabel("刷新行为节律与建议")
            }
        ) {
            if model.insightsLoading && model.behaviorStateReport == nil {
                VStack(spacing: DesignTokens.Spacing.sm) {
                    ProgressView().controlSize(.small)
                    Text("正在读取本地行为归档…")
                        .font(DesignTokens.Typography.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
                        stateSection
                        suggestionsSection
                        outcomesSection
                    }
                    .padding(DesignTokens.Spacing.lg14)
                }
            }
        }
        .onAppear {
            if model.behaviorStateReport == nil && !model.insightsLoading {
                model.loadInsights()
            }
        }
    }

    // MARK: - 行为状态与自标注

    @ViewBuilder
    private var stateSection: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            Text("当日可观测节律（仅统计信号）")
                .font(DesignTokens.Typography.footnoteSemibold)
                .foregroundStyle(.secondary)
            if let report = model.behaviorStateReport {
                VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm6) {
                    HStack {
                        Text(statusBadge(report))
                            .font(DesignTokens.Typography.captionSemibold)
                            .padding(.horizontal, DesignTokens.Spacing.sm6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(Color.accentColor.opacity(0.14)))
                            .foregroundStyle(Color.accentColor)
                        Spacer()
                        Text("\(report.eligibleHistoryDays)/\(report.minRequiredHistoryDays) 天基线")
                            .font(DesignTokens.Typography.monoCaption)
                            .foregroundStyle(.secondary)
                    }
                    Text("活跃 \(report.daily.activeObservationMinutes) 分钟 · 明确交互 \(report.daily.activeInteractionMinutes) 分钟 · "
                        + "撤销 \(report.daily.undoCount) · 连击 \(report.daily.sameControlClickBursts) · 乒乓 \(report.daily.pingPongLoops)")
                        .font(DesignTokens.Typography.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    ForEach(Array(report.signals.enumerated()), id: \.offset) { _, signal in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(signal.label)
                                .font(DesignTokens.Typography.footnoteSemibold)
                            Text(signal.summary)
                                .font(DesignTokens.Typography.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            if let alt = signal.alternativeExplanations.first {
                                Text("可能解释：\(alt)")
                                    .font(DesignTokens.Typography.caption)
                                    .foregroundStyle(DesignTokens.Colors.mutedText)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }

                    Divider().opacity(0.4)

                    Text("可选当日标记（用于校准例行变动）")
                        .font(DesignTokens.Typography.captionMedium)
                        .foregroundStyle(.secondary)
                    tagSelector(currentTag: report.userTag?.tag)
                }
                .padding(DesignTokens.Spacing.md10)
                .background(cardBackground)
            } else {
                Text("暂无 behavior-rollup.jsonl 归档数据。")
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func tagSelector(currentTag: String?) -> some View {
        LazyVGrid(
            columns: [GridItem(.adaptive(minimum: 72), spacing: DesignTokens.Spacing.xs)],
            alignment: .leading,
            spacing: DesignTokens.Spacing.xs
        ) {
            ForEach(BehaviorSelfTag.presets) { preset in
                let selected = currentTag == preset.id
                Button(preset.label) {
                    model.applyBehaviorTag(selected ? nil : preset.id)
                }
                .buttonStyle(.plain)
                .font(DesignTokens.Typography.captionMedium)
                .padding(.horizontal, DesignTokens.Spacing.sm6)
                .padding(.vertical, 3)
                .background(
                    RoundedRectangle(cornerRadius: DesignTokens.Radius.xs, style: .continuous)
                        .fill(selected ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.05))
                )
                .foregroundStyle(selected ? Color.accentColor : Color.secondary)
            }
        }
    }

    // MARK: - 跨多日重复模式建议

    @ViewBuilder
    private var suggestionsSection: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            Text("跨多日自动化 / Skill 候选（≥ 3 天）")
                .font(DesignTokens.Typography.footnoteSemibold)
                .foregroundStyle(.secondary)
            let suggestions = model.weeklyInsights?.automationSuggestions ?? []
            if suggestions.isEmpty {
                Text("近期暂无跨 3 个以上自然日且单日均活跃 ≥ 5 分钟的重复模式。")
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(DesignTokens.Colors.mutedText)
                    .padding(DesignTokens.Spacing.md10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(cardBackground)
            } else {
                ForEach(suggestions) { suggestion in
                    VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm6) {
                        HStack {
                            Text(suggestion.title)
                                .font(DesignTokens.Typography.bodyMedium)
                            Spacer()
                            Button {
                                model.copySuggestion(suggestion)
                            } label: {
                                Text(model.copiedSuggestionID == suggestion.id ? "已复制" : "复制草稿")
                                    .font(DesignTokens.Typography.captionMedium)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                        Text(suggestion.rationale)
                            .font(DesignTokens.Typography.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        if !suggestion.sampleTopics.isEmpty {
                            Text("相关主题：" + suggestion.sampleTopics.joined(separator: "、"))
                                .font(DesignTokens.Typography.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                        if !suggestion.sourceMemoryFiles.isEmpty {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: DesignTokens.Spacing.xs) {
                                    ForEach(suggestion.sourceMemoryFiles.prefix(3), id: \.self) { fileName in
                                        Button(fileName) {
                                            model.openMemoryFile(named: fileName)
                                        }
                                        .buttonStyle(.plain)
                                        .font(DesignTokens.Typography.monoCaption)
                                        .foregroundStyle(Color.accentColor)
                                        .lineLimit(1)
                                    }
                                }
                            }
                        }
                    }
                    .padding(DesignTokens.Spacing.md10)
                    .background(cardBackground)
                }
            }
        }
    }

    // MARK: - 离线任务结果核对线索

    @ViewBuilder
    private var outcomesSection: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            Text("近期任务结果证据（仅采信终端／构建回执）")
                .font(DesignTokens.Typography.footnoteSemibold)
                .foregroundStyle(.secondary)
            let outcomes = model.outcomeSignals
            let completed = outcomes.filter { $0.status == .completed }.count
            let blocked = outcomes.filter { $0.status == .blocked }.count
            let running = outcomes.filter { $0.status == .inProgress }.count
            let unresolved = outcomes.filter { $0.status == .unresolved }.count
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm6) {
                Text("已完成回执 \(completed) · 阻断/失败 \(blocked) · 待结果 \(running) · 待核实 \(unresolved)")
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(.secondary)
                ForEach(outcomes.prefix(4)) { item in
                    HStack(spacing: DesignTokens.Spacing.sm6) {
                        Text(item.status.label)
                            .font(DesignTokens.Typography.captionMedium)
                            .foregroundStyle(.secondary)
                        Text(item.title)
                            .font(DesignTokens.Typography.caption)
                            .lineLimit(1)
                        Spacer()
                    }
                }
            }
            .padding(DesignTokens.Spacing.md10)
            .background(cardBackground)
        }
    }

    private func statusBadge(_ report: BehaviorStateReport) -> String {
        switch report.status {
        case "ok": return "基线已建立"
        case "insufficient_baseline": return "基线累积中"
        case "low_coverage": return "覆盖不足"
        default: return report.status
        }
    }

    private var cardBackground: some View {
        RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
            .fill(DesignTokens.Colors.cardBackground)
            .overlay(
                RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
                    .strokeBorder(DesignTokens.Colors.cardBorder, lineWidth: 0.5)
            )
    }
}
