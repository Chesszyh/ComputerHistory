import AppKit
import ComputerHistoryCore
import SwiftUI

/// MenuBarExtra 在窗口隐藏时可能仍保留 SwiftUI 视图树，通过底层 NSWindow 可见性精确同步刷新节奏。
private struct PanelVisibility: NSViewRepresentable {
    let model: StatusModel

    final class Observer: NSView {
        weak var model: StatusModel?
        private var visibility: NSKeyValueObservation?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            visibility = window?.observe(\.isVisible, options: [.initial, .new]) { [weak self] _, _ in
                Task { @MainActor in self?.updateVisibility() }
            }
            if window == nil { updateVisibility() }
        }

        private func updateVisibility() {
            model?.setPanelVisible(window?.isVisible == true)
        }
    }

    func makeNSView(context: Context) -> Observer {
        let view = Observer()
        view.model = model
        return view
    }

    func updateNSView(_ view: Observer, context: Context) {}
}

/// 菜单栏主下拉面板：承载路由栈切换、实时状态顶栏、历史时间线滚动区与快捷底栏。
struct StatusPanel: View {
    @ObservedObject var model: StatusModel
    @State private var showsStatusPopover = false

    var body: some View {
        Group {
            switch model.routes.last {
            case .editSummary:
                if model.editingSummary != nil {
                    SummaryEditPane(model: model)
                } else {
                    listBody
                }
            case .trash:
                TrashPane(model: model)
            case .reports:
                ReportsPane(model: model)
            case .settings:
                SummarySettingsPane(model: model)
            case .usage:
                ModelUsagePane(model: model)
            case .insights:
                InsightsPane(model: model)
            case .detail:
                if let detail = model.detail {
                    // 详情整屏替换列表：MenuBarExtra 宽度固定，并排第二栏会被裁在可视区外。
                    DetailPane(content: detail, model: model) { model.closeDetail() }
                } else {
                    listBody
                }
            case nil:
                listBody
            }
        }
        .frame(width: DesignTokens.Dimensions.panelWidth, height: DesignTokens.Dimensions.panelHeight)
        .background(PanelVisibility(model: model))
    }

    // MARK: - 主列表布局

    private var listBody: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 8)

            if let attention = model.attention {
                AttentionBanner(attention: attention, model: model)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 8)
            }

            LiveActivityCard(activity: model.liveActivity, relativeLabel: model.relativeLabel)
                .padding(.horizontal, 14)
                .padding(.bottom, 10)

            Divider().opacity(0.4)

            ScrollView(.vertical, showsIndicators: true) {
                LazyVStack(alignment: .leading, spacing: DesignTokens.Spacing.sm, pinnedViews: [.sectionHeaders]) {
                    TimelineHeading(model: model)
                    ForEach(model.timelineGroups, id: \.day) { group in
                        Section {
                            ForEach(group.items) { item in
                                TimelineRow(item: item, model: model)
                            }
                        } header: {
                            timelineDayHeading(group.day)
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(HistoryScrollObserver {
                    if model.timelineLimit < model.timelineCount {
                        model.timelineLimit = min(model.timelineLimit + 12, model.timelineCount)
                    }
                })
            }
            .frame(maxHeight: .infinity)
            .overlay {
                if model.timelineLoading {
                    ProgressView("正在加载历史活动").controlSize(.small)
                }
            }

            Divider().opacity(0.4)

            footer
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
        }
    }

    private func timelineDayHeading(_ day: String) -> some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            Text(model.dayLabel(day))
                .font(DesignTokens.Typography.footnoteSemibold)
                .foregroundStyle(.primary)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(Capsule().fill(DesignTokens.Colors.sectionHeaderFill))
            Rectangle()
                .fill(Color.primary.opacity(0.08))
                .frame(height: 0.5)
        }
        .padding(.vertical, 4)
        .background(.regularMaterial)
    }

    // MARK: - 顶栏与底栏

    private var header: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            Circle()
                .fill(model.stateColor.swatch)
                .frame(width: 8, height: 8)
                .shadow(color: model.stateColor.swatch.opacity(0.4), radius: 2)
            Text("计算机历史")
                .font(DesignTokens.Typography.headline)
            Spacer()

            if model.status.process.running {
                Button {
                    model.setRecording(!model.control.recording)
                } label: {
                    Image(systemName: model.control.recording ? "pause.fill" : "play.fill")
                        .font(DesignTokens.Typography.captionSemibold)
                        .foregroundStyle(model.control.recording ? .secondary : Color.accentColor)
                        .frame(width: 22, height: 22)
                        .background(
                            RoundedRectangle(cornerRadius: DesignTokens.Radius.sm, style: .continuous)
                                .fill(Color.primary.opacity(0.06))
                        )
                }
                .buttonStyle(.plain)
                .help(model.control.recording ? "暂停记录" : "恢复记录")
                .accessibilityLabel(model.control.recording ? "暂停记录" : "恢复记录")
                .accessibilityIdentifier("toggle-recording")
            }

            Button {
                showsStatusPopover.toggle()
            } label: {
                HStack(spacing: 4) {
                    Text(model.stateLabel)
                        .font(DesignTokens.Typography.captionMedium)
                    if model.status.memories.pendingSegments > 0 {
                        Text("· \(model.status.memories.pendingSegments)待补")
                            .font(DesignTokens.Typography.caption)
                    } else if model.isFlushPending {
                        Text("· 生成中")
                            .font(DesignTokens.Typography.caption)
                    }
                    Image(systemName: "chevron.down")
                        .font(DesignTokens.Typography.microIconBold)
                }
                .foregroundStyle(model.stateColor.swatch)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(model.stateColor.swatch.opacity(0.12))
                .clipShape(Capsule())
            }
            .buttonStyle(.plain)
            .help("查看运行状态、积压总结与快捷开关")
            .accessibilityLabel("运行状态，\(model.stateLabel)")
            .accessibilityIdentifier("status-popover-trigger")
            .popover(isPresented: $showsStatusPopover, arrowEdge: .bottom) {
                RuntimeStatusPopover(model: model, isPresented: $showsStatusPopover)
            }
        }
    }

    private var footer: some View {
        HStack(spacing: DesignTokens.Spacing.sm6) {
            FooterActionButton(
                title: "报告",
                icon: "doc.text",
                accessibility: "日报、周报与导出"
            ) {
                model.openReports()
            }
            .accessibilityIdentifier("open-reports")

            FooterActionButton(
                title: "用量",
                icon: "chart.xyaxis.line",
                accessibility: "总结用量与费用"
            ) {
                model.showsUsage = true
            }
            .accessibilityIdentifier("open-usage")

            FooterActionButton(
                title: "多选",
                icon: "checklist",
                isActive: model.isSelectingSummaries,
                accessibility: "多选摘要并复制"
            ) {
                model.toggleSummarySelection()
            }
            .accessibilityIdentifier("select-summaries")

            Spacer()

            Menu {
                Button {
                    showsStatusPopover = true
                } label: {
                    Label(
                        model.status.memories.pendingSegments > 0
                            ? "运行状态与积压（\(model.status.memories.pendingSegments) 段待补）"
                            : "运行状态与积压",
                        systemImage: "gauge.medium"
                    )
                }

                Button {
                    model.requestFlush()
                } label: {
                    let label = model.isGenerating
                        ? "正在生成积压总结…"
                        : (model.isFlushPending ? "已请求生成积压总结" : "立即生成积压总结")
                    let icon = (model.isGenerating || model.isFlushPending) ? "hourglass" : "bolt"
                    Label(label, systemImage: icon)
                }
                .disabled(
                    !model.status.process.running
                        || !model.control.summarizing
                        || model.isGenerating
                        || model.isFlushPending
                )

                Button {
                    model.showsTrash = true
                } label: {
                    Label(
                        model.deletedSummaries.isEmpty ? "回收站" : "回收站（\(model.deletedSummaries.count)）",
                        systemImage: "trash"
                    )
                }

                Button {
                    model.openInsights()
                } label: {
                    Label("行为节律与建议", systemImage: "waveform.path.ecg")
                }
                .accessibilityIdentifier("open-insights")

                Divider()

                Button {
                    model.openDataDirectory()
                } label: {
                    Label("打开数据目录", systemImage: "folder")
                }

                Button {
                    model.openLog()
                } label: {
                    Label("查看日志", systemImage: "doc.plaintext")
                }

                Button {
                    model.openSettingsWindow()
                } label: {
                    Label("设置…", systemImage: "gearshape")
                }
                .keyboardShortcut(",", modifiers: .command)

                Divider()

                Button(role: .destructive) {
                    NSApplication.shared.terminate(nil)
                } label: {
                    Label("退出计算机历史", systemImage: "power")
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(DesignTokens.Typography.headlineMedium)
                    .foregroundStyle(.secondary)
                    .frame(width: 26, height: 26)
                    .background(
                        RoundedRectangle(cornerRadius: DesignTokens.Radius.sm, style: .continuous)
                            .fill(Color.primary.opacity(0.05))
                    )
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel(Text("更多操作"))
            .accessibilityIdentifier("footer-more-menu")
        }
    }
}

private struct FooterActionButton: View {
    let title: String
    let icon: String
    var isActive: Bool = false
    let accessibility: String
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        let fill: Color = isActive
            ? Color.accentColor.opacity(0.14)
            : (isHovered ? Color.primary.opacity(0.08) : Color.clear)
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(DesignTokens.Typography.footnoteMedium)
                Text(title)
                    .font(DesignTokens.Typography.footnoteMedium)
            }
            .foregroundStyle(isActive ? Color.accentColor : (isHovered ? .primary : .secondary))
            .padding(.horizontal, 8)
            .frame(height: 26)
            .background(
                RoundedRectangle(cornerRadius: DesignTokens.Radius.sm, style: .continuous)
                    .fill(fill)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .accessibilityLabel(accessibility)
    }
}
