import ComputerHistoryCore
import SwiftUI

// MARK: - 运行状态弹出层

/// 顶栏状态胶囊弹出的运行指标、积压总结操作与记录/总结快捷开关。
struct RuntimeStatusPopover: View {
    @ObservedObject var model: StatusModel
    @Binding var isPresented: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
            HStack {
                Text("运行状态")
                    .font(DesignTokens.Typography.bodySemibold)
                Spacer()
                Text(model.status.inputListening?.label ?? "输入监听状态未知")
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm6) {
                HStack(spacing: DesignTokens.Spacing.sm6) {
                    Image(systemName: model.hasPendingBacklog ? "tray.full.fill" : "checkmark.circle.fill")
                        .font(DesignTokens.Typography.footnote)
                        .foregroundStyle(model.hasPendingBacklog ? Color.orange : Color.green)
                    Text(backlogSummaryText)
                        .font(DesignTokens.Typography.footnoteMedium)
                        .foregroundStyle(.primary)
                    Spacer()
                }

                HStack(spacing: DesignTokens.Spacing.sm) {
                    Button {
                        model.requestFlush()
                    } label: {
                        Label(
                            model.isFlushPending ? "已请求生成…" : "立即生成",
                            systemImage: model.isFlushPending ? "checkmark" : "bolt.fill"
                        )
                        .font(DesignTokens.Typography.captionMedium)
                    }
                    .controlSize(.small)
                    .disabled(!model.status.process.running || !model.control.summarizing || model.isFlushPending)
                    .accessibilityIdentifier("popover-flush-backlog")

                    if !model.status.process.running {
                        Text("采集器未运行")
                            .font(DesignTokens.Typography.caption)
                            .foregroundStyle(.secondary)
                    } else if !model.control.summarizing {
                        Text("已暂停模型总结")
                            .font(DesignTokens.Typography.caption)
                            .foregroundStyle(.secondary)
                    } else if model.isFlushPending {
                        Text("等待后台处理")
                            .font(DesignTokens.Typography.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(DesignTokens.Spacing.sm)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
                    .fill(Color.primary.opacity(0.04))
            )

            RuntimeMetricsGrid(model: model)

            Divider().opacity(0.4)

            VStack(alignment: .leading, spacing: 0) {
                ToggleRow(
                    title: "记录活动",
                    subtitle: "关闭后不再采样，也不写入事件",
                    isOn: Binding(
                        get: { model.control.recording },
                        set: { model.setRecording($0) }
                    )
                )
                Divider().opacity(0.4)
                ToggleRow(
                    title: "模型总结",
                    subtitle: "关闭后暂停自动总结",
                    isOn: Binding(
                        get: { model.control.summarizing },
                        set: { model.setSummarizing($0) }
                    )
                )
            }

            Divider().opacity(0.4)

            HStack {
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
        .padding(DesignTokens.Spacing.lg14)
        .frame(width: 316)
    }

    private var backlogSummaryText: String {
        let pending = model.status.memories.pendingSegments
        let unmerged = model.unmergedSummaryCount
        if pending > 0 && unmerged > 0 {
            return "积压 \(pending) 段待总结 · \(unmerged) 条待归纳"
        }
        if pending > 0 {
            return "当前有 \(pending) 段积压待总结"
        }
        if unmerged > 0 {
            return "当前有 \(unmerged) 条记忆待归纳"
        }
        return "暂无积压总结"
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
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 6) {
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
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(0.03))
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
