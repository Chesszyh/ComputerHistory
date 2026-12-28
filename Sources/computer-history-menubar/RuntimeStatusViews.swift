import ComputerHistoryCore
import SwiftUI

// MARK: - 应用版本标识

/// 在运行状态浮层与设置侧边栏展示只读版本信息，悬浮显示完整构建号与提交哈希。
struct AppVersionLabel: View {
    enum Style {
        case compact
        case sidebar
    }

    let style: Style

    var body: some View {
        switch style {
        case .compact:
            Text(AppVersion.shortDisplay)
                .font(DesignTokens.Typography.caption)
                .foregroundStyle(.tertiary)
                .help(AppVersion.detailDisplay)
                .accessibilityIdentifier("app-version-compact")
        case .sidebar:
            Text(AppVersion.compactDisplay)
                .font(DesignTokens.Typography.caption)
                .foregroundStyle(.tertiary)
                .lineLimit(1)
                .truncationMode(.middle)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(AppVersion.detailDisplay)
                .accessibilityIdentifier("app-version-sidebar")
        }
    }
}

// MARK: - 运行状态弹出层

/// 顶栏状态胶囊弹出的固定高度运行状态浮层；展开治理与危险清理操作均位于独立设置页。
struct RuntimeStatusPopover: View {
    @ObservedObject var model: StatusModel
    @Binding var isPresented: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
            headerRow
            backlogBanner
            RuntimeMetricsGrid(model: model)
            controlsCard
            timedPauseRow
            privacySettingsRow
            Divider().opacity(0.4)
            footerRow
        }
        .padding(DesignTokens.Spacing.lg)
        .frame(width: 352)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var headerRow: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            Text("运行状态")
                .font(DesignTokens.Typography.headline)
            AppVersionLabel(style: .compact)
            Spacer()
            HStack(spacing: DesignTokens.Spacing.xs) {
                Circle()
                    .fill(listeningDotColor)
                    .frame(width: 6, height: 6)
                Text(model.status.inputListening?.label ?? "输入监听状态未知")
                    .font(DesignTokens.Typography.captionMedium)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, DesignTokens.Spacing.sm)
            .padding(.vertical, DesignTokens.Spacing.xxs + 1)
            .background(
                Capsule(style: .continuous)
                    .fill(Color.primary.opacity(0.05))
            )
        }
    }

    private var backlogBanner: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
            HStack(spacing: DesignTokens.Spacing.sm) {
                if model.isGenerating {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Image(systemName: model.hasPendingBacklog ? "tray.full.fill" : "checkmark.circle.fill")
                        .font(DesignTokens.Typography.footnote)
                        .foregroundStyle(model.hasPendingBacklog ? Color.orange : Color.green)
                }
                Text(backlogSummaryText)
                    .font(DesignTokens.Typography.footnoteMedium)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer(minLength: DesignTokens.Spacing.sm)
                Button {
                    model.requestFlush()
                } label: {
                    Label(flushButtonTitle, systemImage: flushButtonIcon)
                        .font(DesignTokens.Typography.captionMedium)
                }
                .controlSize(.small)
                .disabled(flushDisabled)
                .accessibilityIdentifier("popover-flush-backlog")
            }

            if !model.status.process.running {
                Text("采集器未运行，启动后可继续生成总结。")
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(.secondary)
            } else if !model.control.summarizing {
                Text("已暂停模型总结，开启后可处理积压。")
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(.secondary)
            } else if model.isFlushPending && !model.isGenerating {
                Text("已通知后台调度，正在等待启动…")
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, DesignTokens.Spacing.md)
        .padding(.vertical, DesignTokens.Spacing.md10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
                .fill(backlogBannerFill)
                .overlay(
                    RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
                        .strokeBorder(backlogBannerBorder, lineWidth: 0.5)
                )
        )
    }

    private var controlsCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            ToggleRow(
                title: "记录活动",
                subtitle: recordingSubtitle,
                isOn: Binding(
                    get: { model.control.recording },
                    set: { model.setRecording($0) }
                )
            )
            .padding(.horizontal, DesignTokens.Spacing.md)
            .padding(.vertical, DesignTokens.Spacing.xs)

            Divider()
                .opacity(0.4)
                .padding(.horizontal, DesignTokens.Spacing.md)

            ToggleRow(
                title: "模型总结",
                subtitle: "关闭后暂停自动总结",
                isOn: Binding(
                    get: { model.control.summarizing },
                    set: { model.setSummarizing($0) }
                )
            )
            .padding(.horizontal, DesignTokens.Spacing.md)
            .padding(.vertical, DesignTokens.Spacing.xs)
        }
        .background(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
                .fill(DesignTokens.Colors.cardBackground)
                .overlay(
                    RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
                        .strokeBorder(DesignTokens.Colors.cardBorder, lineWidth: 0.5)
                )
        )
    }

    private var timedPauseRow: some View {
        HStack(spacing: DesignTokens.Spacing.sm6) {
            Image(systemName: "timer")
                .font(DesignTokens.Typography.captionMedium)
                .foregroundStyle(.secondary)
            Text("定时暂停")
                .font(DesignTokens.Typography.footnoteMedium)
                .foregroundStyle(.secondary)
            Spacer(minLength: DesignTokens.Spacing.xs)
            if !model.control.recording, model.control.pauseResumeAt != nil {
                capsuleAction("立即恢复", tint: Color.accentColor) {
                    model.setRecording(true)
                }
            } else {
                capsuleAction("30 分钟", tint: .primary) {
                    model.pauseFor(.thirtyMinutes)
                }
                capsuleAction("1 小时", tint: .primary) {
                    model.pauseFor(.oneHour)
                }
                capsuleAction("至明天", tint: .primary) {
                    model.pauseFor(.untilTomorrow)
                }
            }
        }
        .padding(.horizontal, DesignTokens.Spacing.md)
        .padding(.vertical, DesignTokens.Spacing.sm)
        .background(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
                .fill(DesignTokens.Colors.cardBackground)
                .overlay(
                    RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
                        .strokeBorder(DesignTokens.Colors.cardBorder, lineWidth: 0.5)
                )
        )
    }

    private func capsuleAction(_ title: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(DesignTokens.Typography.captionMedium)
                .foregroundStyle(tint)
                .padding(.horizontal, DesignTokens.Spacing.sm)
                .padding(.vertical, DesignTokens.Spacing.xs)
                .background(
                    Capsule(style: .continuous)
                        .fill(tint.opacity(tint == .primary ? 0.08 : 0.14))
                )
        }
        .buttonStyle(.plain)
    }

    private var privacySettingsRow: some View {
        Button {
            isPresented = false
            model.openSettingsWindow(tab: .privacy)
        } label: {
            HStack(spacing: DesignTokens.Spacing.sm6) {
                Image(systemName: "shield.lefthalf.filled")
                    .font(DesignTokens.Typography.captionMedium)
                    .foregroundStyle(.secondary)
                Text("隐私治理与数据清理…")
                    .font(DesignTokens.Typography.footnoteMedium)
                    .foregroundStyle(.primary)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(DesignTokens.Typography.disclosureChevron)
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, DesignTokens.Spacing.md)
            .padding(.vertical, DesignTokens.Spacing.sm + 1)
            .background(
                RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
                    .fill(DesignTokens.Colors.cardBackground)
                    .overlay(
                        RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
                            .strokeBorder(DesignTokens.Colors.cardBorder, lineWidth: 0.5)
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var footerRow: some View {
        HStack(spacing: DesignTokens.Spacing.md) {
            Button {
                isPresented = false
                model.openLog()
            } label: {
                Label("查看日志", systemImage: "doc.plaintext")
                    .font(DesignTokens.Typography.captionMedium)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .accessibilityIdentifier("open-log")

            Button {
                model.copyRedactedDiagnosis()
            } label: {
                Label(
                    model.copiedDiagnosis ? "已复制诊断" : "复制诊断",
                    systemImage: model.copiedDiagnosis ? "checkmark" : "doc.on.clipboard"
                )
                .font(DesignTokens.Typography.captionMedium)
            }
            .buttonStyle(.plain)
            .foregroundStyle(model.copiedDiagnosis ? Color.green : .secondary)
            .accessibilityIdentifier("copy-redacted-diagnosis")

            Spacer()

            Button {
                isPresented = false
                model.openSettingsWindow()
            } label: {
                Label("打开设置…", systemImage: "gearshape")
                    .font(DesignTokens.Typography.captionMedium)
            }
            .buttonStyle(.plain)
            .foregroundStyle(Color.accentColor)
        }
    }

    private var listeningDotColor: Color {
        guard model.status.process.running else { return .secondary }
        guard let listening = model.status.inputListening else { return .secondary }
        return (listening.enabled && listening.keyboard) ? .green : .orange
    }

    private var flushDisabled: Bool {
        !model.status.process.running || !model.control.summarizing || model.isGenerating || model.isFlushPending
    }

    private var flushButtonTitle: String {
        if model.isGenerating { return "生成中…" }
        if model.isFlushPending { return "已请求…" }
        return "立即生成"
    }

    private var flushButtonIcon: String {
        if model.isGenerating || model.isFlushPending { return "hourglass" }
        return "bolt.fill"
    }

    private var backlogBannerFill: Color {
        if model.isGenerating { return Color.accentColor.opacity(0.06) }
        if model.hasPendingBacklog { return Color.orange.opacity(0.06) }
        return DesignTokens.Colors.cardBackground
    }

    private var backlogBannerBorder: Color {
        if model.isGenerating { return Color.accentColor.opacity(0.22) }
        if model.hasPendingBacklog { return Color.orange.opacity(0.22) }
        return DesignTokens.Colors.cardBorder
    }

    private var recordingSubtitle: String {
        if !model.control.recording, let resumeAt = model.control.pauseResumeAt {
            return "将在 \(DateFormatting.hourMinute(resumeAt)) 自动恢复"
        }
        return "关闭后不再采样，也不写入事件"
    }

    private var backlogSummaryText: String {
        if model.isGenerating { return "后台正在生成总结与归纳" }
        let pending = model.status.memories.pendingSegments
        let unmerged = model.unmergedSummaryCount
        if pending > 0 && unmerged > 0 {
            return "\(pending) 段待总结 · \(unmerged) 条近期未归纳"
        }
        if pending > 0 {
            return "\(pending) 段积压待总结"
        }
        if unmerged > 0 {
            return "\(unmerged) 条近期记忆待归纳"
        }
        return "近期总结已就绪"
    }
}

// MARK: - 当前前台活动聚焦卡片

/// 实时展示此刻前台应用图标、名称、窗口标题与停留时长。
struct LiveActivityCard: View {
    @ObservedObject var activity: LiveActivity
    let relativeLabel: (Date?, Date) -> String

    var body: some View {
        HStack(alignment: .center, spacing: DesignTokens.Spacing.md10) {
            appIconView
                .frame(
                    width: DesignTokens.Dimensions.liveAppIconSize,
                    height: DesignTokens.Dimensions.liveAppIconSize
                )

            VStack(alignment: .leading, spacing: DesignTokens.Spacing.xxs) {
                HStack(spacing: DesignTokens.Spacing.sm6) {
                    Text(activity.snapshot.app)
                        .font(DesignTokens.Typography.bodySemibold)
                        .lineLimit(1)
                    Spacer()
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        let durationText = relativeLabel(activity.snapshot.since, context.date)
                            .replacingOccurrences(of: "前", with: "")
                        Text(durationText)
                            .font(DesignTokens.Typography.monoSub)
                            .foregroundStyle(.tertiary)
                    }
                }

                if let window = activity.snapshot.window, !window.isEmpty {
                    Text(window)
                        .font(DesignTokens.Typography.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                } else {
                    Text("当前前台窗口")
                        .font(DesignTokens.Typography.footnote)
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .padding(DesignTokens.Spacing.md10)
        .background(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous)
                .fill(DesignTokens.Colors.cardBackground)
                .overlay(
                    RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous)
                        .strokeBorder(DesignTokens.Colors.cardBorder, lineWidth: 0.5)
                )
        )
    }

    @ViewBuilder
    private var appIconView: some View {
        if let bundleID = activity.snapshot.bundleID,
           let icon = ApplicationBadges.icon(for: bundleID) {
            Image(nsImage: icon)
                .resizable()
                .scaledToFit()
                .clipShape(RoundedRectangle(cornerRadius: 6.5, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                        .stroke(Color.primary.opacity(0.08), lineWidth: 0.5)
                )
        } else {
            Image(systemName: "macwindow")
                .font(DesignTokens.Typography.liveFallbackIcon)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.primary.opacity(0.05))
                .clipShape(RoundedRectangle(cornerRadius: 6.5, style: .continuous))
        }
    }
}

// MARK: - 运行指标网格与通用开关行

/// 采集事件量、空间占用、记忆积累与最近写入时刻双列指标卡片网格。
struct RuntimeMetricsGrid: View {
    @ObservedObject var model: StatusModel

    var body: some View {
        let status = model.status
        VStack(alignment: .leading, spacing: 8) {
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                MetricCard(
                    title: "事件量",
                    value: "\(status.data.eventCount)",
                    subvalue: "\(status.data.segmentCount) 段落"
                )
                MetricCard(
                    title: "占用空间",
                    value: status.sizeLabel(),
                    subvalue: "已运行 \(status.uptimeLabel())"
                )
                MetricCard(
                    title: "记忆积累",
                    value: "\(status.memories.count) 份",
                    subvalue: "\(status.memories.tenMinuteCount) 刻度 · \(status.memories.pendingSegments) 待补"
                )
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    MetricCard(
                        title: "最近写入",
                        value: model.relativeLabel(status.data.lastWriteAt, now: context.date),
                        subvalue: status.process.pid.map { "PID \($0)" } ?? "未运行"
                    )
                }
            }

            HStack(spacing: 6) {
                Image(systemName: "folder")
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(.tertiary)
                Text(status.rootDirectory.path)
                    .font(DesignTokens.Typography.monoSub)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                Spacer()
            }
            .padding(.horizontal, 4)
            .padding(.top, 2)

            if model.isStalled {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(DesignTokens.Typography.caption)
                    Text("超过两个段周期未写入，可能卡住或缺少权限")
                        .font(DesignTokens.Typography.caption)
                }
                .foregroundStyle(.orange)
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.1))
                .clipShape(RoundedRectangle(cornerRadius: 6))
            }
        }
        .padding(.top, 2)
    }
}

struct MetricCard: View {
    let title: String
    let value: String
    let subvalue: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(DesignTokens.Typography.captionMedium)
                .foregroundStyle(.tertiary)
            Text(value)
                .font(DesignTokens.Typography.roundedMetric)
                .foregroundStyle(.primary)
                .lineLimit(1)
            Text(subvalue)
                .font(DesignTokens.Typography.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.horizontal, DesignTokens.Spacing.md)
        .padding(.vertical, DesignTokens.Spacing.md10 - 1)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
                .fill(DesignTokens.Colors.cardBackground)
                .overlay(
                    RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
                        .strokeBorder(DesignTokens.Colors.cardBorder, lineWidth: 0.5)
                )
        )
    }
}

/// 一行开关：标题 + 说明 + Toggle。
struct ToggleRow: View {
    let title: String
    let subtitle: String
    @Binding var isOn: Bool

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(DesignTokens.Typography.footnote)
                    .foregroundStyle(.primary)
                Text(subtitle)
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Toggle("", isOn: $isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)
        }
        .padding(.vertical, 6)
    }
}

extension StatusModel.StatusColor {
    var swatch: Color {
        switch self {
        case .ok: return .green
        case .warning: return .orange
        case .secondary: return .secondary
        }
    }
}
