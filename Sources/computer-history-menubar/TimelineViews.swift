import AppKit
import ComputerHistoryCore
import SwiftUI

// MARK: - 滚动触底监听与时间线表头

/// 惰性行可能提前创建，分页加载依据 NSScrollView 实际滚动触底位置触发。
struct HistoryScrollObserver: NSViewRepresentable {
    var onBottom: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onBottom: onBottom) }

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        context.coordinator.onBottom = onBottom
        DispatchQueue.main.async { context.coordinator.connect(view) }
    }

    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        coordinator.disconnect()
    }

    @MainActor
    final class Coordinator {
        var onBottom: () -> Void
        private weak var scroll: NSScrollView?
        private var observers: [NSObjectProtocol] = []
        private var requested = false

        init(onBottom: @escaping () -> Void) {
            self.onBottom = onBottom
        }

        func connect(_ view: NSView) {
            guard let current = view.enclosingScrollView, let document = current.documentView else { return }
            if scroll !== current {
                disconnect()
                scroll = current
                current.contentView.postsBoundsChangedNotifications = true
                document.postsFrameChangedNotifications = true
                let targets = [
                    (NSView.boundsDidChangeNotification, current.contentView),
                    (NSView.frameDidChangeNotification, document),
                ]
                for (name, object) in targets {
                    let token = NotificationCenter.default.addObserver(
                        forName: name,
                        object: object,
                        queue: .main
                    ) { [weak self] _ in
                        MainActor.assumeIsolated { self?.checkBottom() }
                    }
                    observers.append(token)
                }
            }
            checkBottom()
        }

        func disconnect() {
            for observer in observers {
                NotificationCenter.default.removeObserver(observer)
            }
            observers.removeAll()
            scroll = nil
            requested = false
        }

        private func checkBottom() {
            guard let scroll, let document = scroll.documentView else { return }
            let visible = scroll.contentView.bounds
            if document.bounds.height - visible.maxY > 1 {
                requested = false
                return
            }
            guard visible.minY > 0, !requested else { return }
            requested = true
            DispatchQueue.main.async { self.onBottom() }
        }
    }
}

/// 历史活动标题区：展示删除撤销横幅、多选操作栏与空状态提示。
struct TimelineHeading: View {
    @ObservedObject var model: StatusModel

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
            HStack {
                Text("历史活动")
                    .font(DesignTokens.Typography.footnoteSemibold)
                    .foregroundStyle(.secondary)
                Spacer()
            }

            if let deleted = model.lastDeletedRecord {
                HStack(spacing: DesignTokens.Spacing.sm) {
                    Text("已将「\(deleted.item.title)」移至回收站")
                        .font(DesignTokens.Typography.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer()
                    Button("撤销") { model.undoLastDeletion() }
                        .buttonStyle(.plain)
                        .font(DesignTokens.Typography.captionMedium)
                        .foregroundStyle(Color.accentColor)
                        .accessibilityIdentifier("undo-delete-summary")
                    Button {
                        model.dismissDeletionUndo()
                    } label: {
                        Image(systemName: "xmark")
                            .font(DesignTokens.Typography.captionSemibold)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("关闭提示")
                }
                .padding(.horizontal, DesignTokens.Spacing.sm)
                .padding(.vertical, DesignTokens.Spacing.sm6)
                .background(
                    RoundedRectangle(cornerRadius: DesignTokens.Radius.sm, style: .continuous)
                        .fill(Color.primary.opacity(0.05))
                )
            }
            if model.isSelectingSummaries {
                selectionBar
            }
            if model.invalidCorrections > 0 {
                Text("\(model.invalidCorrections) 项归属修改的来源已变化，请撤销后重新确认。")
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(.orange)
            }
            if !model.timelineLoading && model.timelineCount == 0 {
                emptyStateView
            }
        }
    }

    @ViewBuilder
    private var selectionBar: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
            HStack(spacing: DesignTokens.Spacing.sm) {
                Text(model.selectionMessage ?? "已选 \(model.selectedSummaryIDs.count) 条")
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                if !model.selectedSummaryIDs.isEmpty {
                    Button("清空") { model.clearSummarySelection() }
                        .accessibilityIdentifier("clear-selected")
                }
                Button("复制所选") { model.copySelectedSummaries() }
                    .disabled(model.selectedSummaryIDs.isEmpty)
                    .accessibilityIdentifier("copy-selected")
                if model.effectiveTimelineMode == .continuous {
                    Menu("归属") {
                        Button("关联为同一任务") { model.correctActivities(.sameTask) }
                        Button("标记为不同任务") { model.correctActivities(.differentTask) }
                        Button("按来源片段拆分") { model.correctActivities(.split) }
                        Divider()
                        Button("撤销上次归属修改") { model.undoActivityCorrection() }
                    }
                    .accessibilityIdentifier("activity-corrections")
                }
                Button("完成") { model.toggleSummarySelection() }
            }
            .controlSize(.small)

            if model.lastSelectedSummaryID != nil {
                Text("提示：悬停其他条目可点「选到这里」，或按住 Shift 单击连续选择。")
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var emptyStateView: some View {
        VStack(spacing: DesignTokens.Spacing.sm) {
            Image(systemName: "clock.badge.questionmark")
                .font(DesignTokens.Typography.emptyStateLargeIcon)
                .foregroundStyle(.tertiary)
            Text("暂无历史活动")
                .font(DesignTokens.Typography.footnoteSemibold)
                .foregroundStyle(.secondary)
            Text("采集到的操作将按时段自动归纳为活动记忆")
                .font(DesignTokens.Typography.caption)
                .foregroundStyle(DesignTokens.Colors.mutedText)
                .multilineTextAlignment(.center)
        }
        .padding(.vertical, DesignTokens.Spacing.xl20)
        .frame(maxWidth: .infinity, alignment: .center)
    }
}

// MARK: - 时间线单行卡片与原地展开

/// 时间线单条活动或离开时段卡片：支持单击复制、Shift 范围多选、悬停编辑与原地展开。
struct TimelineRow: View {
    let item: StatusModel.TimelineItem
    @ObservedObject var model: StatusModel

    @State private var isHovered = false

    private var timeLabel: String { model.timeLabel(item.timestamp) }

    /// 合并条目横跨多段时显示起止两行，中间用竖线连起来。
    private var isMerged: Bool {
        (item.sharesSourcePeriod != true || item.coveredCount > 1)
            && (item.isAway || item.endTimestamp.timeIntervalSince(item.timestamp) > 300)
    }

    private var endTimeLabel: String { model.timeLabel(item.endTimestamp) }
    private var isSelected: Bool { model.selectedSummaryIDs.contains(item.id) }
    private var selectionLabel: String { isSelected ? "取消选择摘要" : "选择摘要" }
    private var expansionLabel: String { model.isExpanded(item.id) ? "收起概要" : "展开概要" }

    private func activateSummary() {
        if model.isSelectingSummaries {
            if NSEvent.modifierFlags.contains(.shift), model.canSelectRange(to: item) {
                model.selectSummariesThrough(item)
            } else {
                model.selectSummary(item)
            }
        } else {
            model.copySummary(of: item)
        }
    }

    private func toggleOverview() {
        withAnimation(.easeInOut(duration: 0.16)) {
            model.toggleExpanded(item.id)
        }
    }

    private var timeColumn: some View {
        VStack(alignment: .trailing, spacing: DesignTokens.Spacing.xxs) {
            Text(timeLabel)
                .font(DesignTokens.Typography.monoCaption)
                .foregroundStyle(item.isAway ? Color.secondary.opacity(0.7) : Color.secondary)
            if isMerged {
                Rectangle()
                    .fill(Color.primary.opacity(0.18))
                    .frame(width: 1, height: 9)
                    .padding(.trailing, 3)
                Text(endTimeLabel)
                    .font(DesignTokens.Typography.monoSub)
                    .foregroundStyle(Color.secondary.opacity(0.65))
            }
        }
    }

    private var awayIcon: String {
        item.title == "用户离开电脑" ? "moon.zzz" : "lock.display"
    }

    private var cardBackground: Color {
        if model.copiedItemID == item.id { return DesignTokens.Colors.copyBackground }
        if isHovered { return DesignTokens.Colors.cardHoverBackground }
        if model.isExpanded(item.id) { return DesignTokens.Colors.cardExpandedBackground }
        if item.isAway { return DesignTokens.Colors.awayBackground }
        return DesignTokens.Colors.cardBackground
    }

    private var cardBorder: Color {
        if model.copiedItemID == item.id { return DesignTokens.Colors.copyBorder }
        if isHovered { return DesignTokens.Colors.cardHoverBorder }
        if item.isAway { return DesignTokens.Colors.awayBorder }
        return DesignTokens.Colors.cardBorder
    }

    private var rowHelpText: String {
        if item.isAway { return "离开电脑记录" }
        if model.isSelectingSummaries {
            return model.canSelectRange(to: item) ? "单击勾选，Shift+单击连续选择到这里" : selectionLabel
        }
        return "单击复制摘要"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: DesignTokens.Spacing.md10) {
                if model.isSelectingSummaries && !item.isAway {
                    Button {
                        model.selectSummary(item)
                    } label: {
                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.accentColor)
                    .help(selectionLabel)
                    .accessibilityLabel(Text(selectionLabel))
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }

                timeColumn
                    .frame(width: DesignTokens.Dimensions.timeColumnWidth, alignment: .trailing)
                    .padding(.top, 2)

                summaryContent

                if !item.isAway {
                    Button(action: toggleOverview) {
                        Image(systemName: model.isExpanded(item.id) ? "ellipsis.circle.fill" : "ellipsis.circle")
                            .font(DesignTokens.Typography.body)
                            .foregroundStyle(
                                model.isExpanded(item.id)
                                    ? AnyShapeStyle(Color.accentColor)
                                    : AnyShapeStyle(.secondary)
                            )
                            .opacity(isHovered || model.isExpanded(item.id) ? 1 : 0.72)
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 1)
                    .help(expansionLabel)
                    .accessibilityLabel(Text(expansionLabel))
                    .accessibilityValue(model.isExpanded(item.id) ? "已展开" : "已收起")
                }
            }
            .padding(.horizontal, DesignTokens.Spacing.md10)
            .padding(.vertical, DesignTokens.Spacing.sm)
            .background(
                RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
                    .fill(cardBackground)
                    .overlay(
                        RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
                            .strokeBorder(cardBorder, lineWidth: 0.5)
                    )
            )
            .overlay(alignment: .topTrailing) {
                hoverOrCopiedOverlay
            }
            .animation(.easeOut(duration: 0.12), value: model.copiedItemID)
            .animation(.easeOut(duration: 0.12), value: isHovered)
            .contentShape(Rectangle())
            .onHover { isHovered = $0 }
            .contextMenu {
                rowContextMenu
            }

            if model.isExpanded(item.id) {
                expandedSection
            }
        }
    }

    private var summaryContent: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
            HStack(spacing: DesignTokens.Spacing.sm6) {
                if item.isAway {
                    Image(systemName: awayIcon)
                        .font(DesignTokens.Typography.footnote)
                        .foregroundStyle(DesignTokens.Colors.subtleText)
                }
                if item.children != nil && item.isPinned == true {
                    Image(systemName: "pin.fill")
                        .foregroundStyle(Color.accentColor)
                        .accessibilityLabel("已置顶")
                }
                Text(item.title)
                    .font(item.isAway ? DesignTokens.Typography.body : DesignTokens.Typography.bodyMedium)
                    .foregroundStyle(item.isAway ? DesignTokens.Colors.subtleText : Color.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
            }

            if !item.summary.isEmpty {
                Text(item.summary)
                    .font(DesignTokens.Typography.footnote)
                    .foregroundStyle(item.isAway ? DesignTokens.Colors.mutedText : DesignTokens.Colors.subtleText)
                    .lineSpacing(2)
                    .lineLimit(3)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !item.isAway && (!item.apps.isEmpty || !item.isNarrative) {
                HStack(spacing: DesignTokens.Spacing.sm6) {
                    if !item.apps.isEmpty {
                        ApplicationBadges(bundleIDs: item.apps)
                    }
                    if !item.isNarrative {
                        Text("待归纳")
                            .font(DesignTokens.Typography.captionMedium)
                            .foregroundStyle(.tertiary)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Color.primary.opacity(0.06))
                            .clipShape(
                                RoundedRectangle(
                                    cornerRadius: DesignTokens.Radius.iconBadge,
                                    style: .continuous
                                )
                            )
                    }
                }
                .padding(.top, 1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .onTapGesture { activateSummary() }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityAction { activateSummary() }
        .accessibilityActions {
            if !item.isAway {
                Button(expansionLabel) { toggleOverview() }
                if model.canSelectRange(to: item) {
                    Button("选择到这里") { model.selectSummariesThrough(item) }
                }
                if model.canEditSummary(item) {
                    Button("编辑摘要") { model.editSummary(item) }
                }
            }
        }
        .help(rowHelpText)
    }

    @ViewBuilder
    private var hoverOrCopiedOverlay: some View {
        if model.copiedItemID == item.id {
            HStack(spacing: 3) {
                Image(systemName: "checkmark")
                    .font(DesignTokens.Typography.microIconBold)
                Text("已复制")
                    .font(DesignTokens.Typography.captionBold)
            }
            .foregroundStyle(Color.green)
            .padding(.horizontal, 6)
            .padding(.vertical, 2.5)
            .background(Capsule().fill(Color.green.opacity(0.18)))
            .padding(.top, 4)
            .padding(.trailing, 6)
            .transition(.opacity)
            .allowsHitTesting(false)
        } else if isHovered && model.canSelectRange(to: item) {
            Button {
                model.selectSummariesThrough(item)
            } label: {
                Text("选到这里")
                    .font(DesignTokens.Typography.captionMedium)
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(Color.accentColor.opacity(0.14)))
            }
            .buttonStyle(.plain)
            .help("选中上次勾选条目到此条目的全部摘要")
            .accessibilityIdentifier("select-range-to-\(item.id)")
            .padding(.top, 4)
            .padding(.trailing, 26)
            .transition(.opacity)
        } else if isHovered && !model.isSelectingSummaries {
            HStack(spacing: 2) {
                Button {
                    model.copySummary(of: item)
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(DesignTokens.Typography.captionMedium)
                        .foregroundStyle(.secondary)
                        .frame(width: 20, height: 20)
                        .background(
                            RoundedRectangle(cornerRadius: DesignTokens.Radius.xs, style: .continuous)
                                .fill(Color.primary.opacity(0.06))
                        )
                }
                .buttonStyle(.plain)
                .help("复制摘要")
                .accessibilityLabel("复制摘要")

                if !item.isAway && model.canEditSummary(item) {
                    Button {
                        model.editSummary(item)
                    } label: {
                        Image(systemName: "pencil")
                            .font(DesignTokens.Typography.captionMedium)
                            .foregroundStyle(.secondary)
                            .frame(width: 20, height: 20)
                            .background(
                                RoundedRectangle(cornerRadius: DesignTokens.Radius.xs, style: .continuous)
                                    .fill(Color.primary.opacity(0.06))
                            )
                    }
                    .buttonStyle(.plain)
                    .help("编辑摘要")
                    .accessibilityLabel("编辑摘要")
                }
            }
            .padding(.top, 3)
            .padding(.trailing, !item.isAway ? 26 : 6)
            .transition(.opacity)
        }
    }

    @ViewBuilder
    private var rowContextMenu: some View {
        if !item.isAway {
            if model.canSelectRange(to: item) {
                Button("选择到这里") { model.selectSummariesThrough(item) }
            }
            if model.canEditSummary(item) {
                Button("编辑摘要") { model.editSummary(item) }
            }
            Button("选择摘要") {
                if !model.isSelectingSummaries { model.toggleSummarySelection() }
                model.selectSummary(item)
            }
            if item.isNarrative && model.effectiveTimelineMode == .continuous {
                Button("按来源片段拆分") { model.correctActivities(.split, items: [item]) }
            }
            Button("删除总结", role: .destructive) { model.deleteTimelineItem(item) }
        }
    }

    @ViewBuilder
    private var expandedSection: some View {
        if model.canEditSummary(item) {
            Button {
                model.editSummary(item)
            } label: {
                Label(
                    item.manualEdit == true ? "编辑摘要 · 已手动修改" : "编辑摘要",
                    systemImage: "pencil"
                )
                .font(DesignTokens.Typography.caption)
            }
            .buttonStyle(.plain)
            .padding(.leading, 46)
            .padding(.vertical, 5)
            .accessibilityIdentifier("edit-summary")
        }
        Group {
            if let children = item.children {
                FoldedActivities(items: children, model: model)
            } else {
                SummaryDetails(item: item, model: model)
            }
        }
        .padding(.leading, 46)
        .padding(.trailing, 8)
        .padding(.bottom, 6)
        .transition(.opacity)
    }
}

// MARK: - 同起点折叠活动与原地详情

/// 同来源起点的多条子活动展开列表。
struct FoldedActivities: View {
    let items: [TrayTimelineItem]
    @ObservedObject var model: StatusModel

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 10) {
            ForEach(TimelineLayout.displayedActivities(items)) { child in
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        Text(child.title)
                            .font(DesignTokens.Typography.footnoteMedium)
                            .onTapGesture {
                                if model.isSelectingSummaries {
                                    model.selectSummary(child)
                                } else {
                                    model.copySummary(of: child)
                                }
                            }
                        Spacer()
                        if !child.apps.isEmpty {
                            ApplicationBadges(bundleIDs: child.apps)
                        }
                    }
                    if !child.summary.isEmpty {
                        Text(child.summary)
                            .font(DesignTokens.Typography.footnote)
                            .foregroundStyle(.secondary)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                if model.isSelectingSummaries {
                                    model.selectSummary(child)
                                } else {
                                    model.copySummary(of: child)
                                }
                            }
                    }
                    HStack(spacing: 8) {
                        if model.isSelectingSummaries {
                            Button(model.selectedSummaryIDs.contains(child.id) ? "取消选择" : "选择") {
                                model.selectSummary(child)
                            }
                        }
                        Button(model.isExpanded(child.id) ? "收起详情" : "展开详情") {
                            model.toggleExpanded(child.id)
                        }
                        Button("复制") { model.copySummary(of: child) }
                        if model.canEditSummary(child) {
                            Button("编辑摘要") { model.editSummary(child) }
                        }
                        if TimelineLayout.canPin(items) && !model.isSelectingSummaries {
                            Button(child.isPinned == true ? "取消置顶" : "置顶") {
                                model.togglePin(child)
                            }
                            .help(child.isPinned == true ? "恢复自动选择" : "用作本时段标题并排在首位")
                        }
                    }
                    .font(DesignTokens.Typography.caption)
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.accentColor)

                    if model.isExpanded(child.id) {
                        SummaryDetails(item: child, model: model)
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.primary.opacity(0.025))
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
        }
    }
}

/// 概要原地展开详情：展示这一条的元数据、关联任务其他时段与原活动内容。
struct SummaryDetails: View {
    let item: StatusModel.TimelineItem
    @ObservedObject var model: StatusModel
    @State private var sourceDetails: [ActivityFragment.Detail] = []
    @State private var incidentalDetails: [ActivityFragment.Detail] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Rectangle()
                .fill(Color.primary.opacity(0.06))
                .frame(height: 1)

            DetailLine("层级", item.isNarrative ? "活动整理" : "十分钟记忆")
            if item.coveredCount > 1, item.endTimestamp > item.timestamp {
                let endText = DateFormatting.format(item.endTimestamp, pattern: "M-d HH:mm:ss")
                DetailLine("来源时段", fullTime + " – " + endText)
            } else {
                DetailLine(item.sharesSourcePeriod == true ? "来源起点" : "时刻", fullTime)
            }
            DetailLine("覆盖", item.coveredCount > 1 ? "\(item.coveredCount) 段记忆" : "1 段记忆")
            if let count = item.eventCount {
                DetailLine("事件", "\(count) 条")
            }
            DetailLine("应用", item.apps.isEmpty ? "—" : "\(item.apps.count) 个")

            if !item.summary.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    Text("完整摘要")
                        .font(DesignTokens.Typography.captionSemibold)
                        .foregroundStyle(.tertiary)
                    Text(item.summary)
                        .font(DesignTokens.Typography.footnote)
                        .foregroundStyle(.secondary)
                        .lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
            }

            if item.taskID != nil {
                Button("编辑任务名称") { model.editTaskTitle(item) }
                    .font(DesignTokens.Typography.caption)
            }

            let related = model.relatedSummaries(item)
            if !related.isEmpty {
                let groupTitle = item.taskTitle.map { "\($0) · 其他时段（\(related.count)）" }
                    ?? "同一任务的其他时段（\(related.count)）"
                DisclosureGroup(groupTitle) {
                    ForEach(related) { other in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(other.timestamp, style: .time)
                                .font(DesignTokens.Typography.monoCaption)
                            Text(other.title)
                                .font(DesignTokens.Typography.footnoteMedium)
                            Text(other.summary)
                                .font(DesignTokens.Typography.footnote)
                                .textSelection(.enabled)
                            Button("查看原内容") { model.openDetail(for: other) }
                        }
                        .padding(.vertical, 4)
                    }
                }
                .font(DesignTokens.Typography.caption)
                .accessibilityIdentifier("related-activities")
            }

            if !sourceDetails.isEmpty {
                VStack(alignment: .leading, spacing: 7) {
                    Text("原活动内容")
                        .font(DesignTokens.Typography.captionSemibold)
                        .foregroundStyle(.tertiary)
                    ForEach(sourceDetails) { source in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(source.time)
                                .font(DesignTokens.Typography.monoCaption)
                                .foregroundStyle(.tertiary)
                            Text(source.text)
                                .font(DesignTokens.Typography.footnote)
                                .foregroundStyle(.secondary)
                                .lineSpacing(2)
                                .fixedSize(horizontal: false, vertical: true)
                                .textSelection(.enabled)
                        }
                    }
                }
                .accessibilityIdentifier("source-activity-details")
            }

            if !incidentalDetails.isEmpty {
                IncidentalActivities(
                    details: incidentalDetails,
                    count: item.incidentalCount,
                    collapsible: true
                )
                .accessibilityIdentifier("incidental-activity-details")
            }

            if item.hasDetail {
                Button {
                    model.openDetail(for: item)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "list.bullet.rectangle")
                            .font(DesignTokens.Typography.caption)
                        Text("逐应用明细")
                            .font(DesignTokens.Typography.captionMedium)
                        Image(systemName: "chevron.right")
                            .font(DesignTokens.Typography.microIcon)
                    }
                    .foregroundStyle(Color.accentColor)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("在面板内查看这份记忆的完整分节内容")
            }

            if !item.memoryFiles.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    Text("来源")
                        .font(DesignTokens.Typography.captionSemibold)
                        .foregroundStyle(.tertiary)
                    ForEach(item.memoryFiles, id: \.self) { url in
                        Button {
                            NSWorkspace.shared.open(url)
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "doc.text")
                                    .font(DesignTokens.Typography.caption)
                                Text(url.lastPathComponent)
                                    .font(DesignTokens.Typography.monoCaption)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            .foregroundStyle(Color.accentColor)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("用默认程序打开 \(url.lastPathComponent)")
                    }
                }
            }

            Rectangle()
                .fill(Color.primary.opacity(0.06))
                .frame(height: 1)

            Button {
                model.deleteTimelineItem(item)
            } label: {
                Label("删除总结", systemImage: "trash")
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(.red.opacity(0.85))
            }
            .buttonStyle(.plain)
            .help("从时间线删除；保留原始记录和来源记忆")
        }
        .padding(9)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(0.03))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 1)
        )
        .task(id: model.contentVersion) {
            let files = item.memoryFiles
            let activities = item.sourceActivities
            let incidental = item.sourceIncidental
            let details = await Task.detached(priority: .userInitiated) {
                let main = ActivityFragment.details(files: files, activities: activities, excluding: incidental)
                let other = incidental.map { ActivityFragment.details(files: files, activities: $0) } ?? []
                return (main, other)
            }.value
            guard !Task.isCancelled else { return }
            sourceDetails = details.0
            incidentalDetails = details.1
        }
    }

    private var fullTime: String {
        DateFormatting.format(item.timestamp, pattern: "M-d HH:mm:ss")
    }
}

struct IncidentalActivities: View {
    let details: [ActivityFragment.Detail]
    let count: Int
    let collapsible: Bool
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if collapsible {
                Button {
                    expanded.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        Text("期间的其他活动（\(count) 项）")
                    }
                    .font(DesignTokens.Typography.caption)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            if !collapsible || expanded {
                ForEach(details) { source in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(source.time)
                            .font(DesignTokens.Typography.monoCaption)
                            .foregroundStyle(.tertiary)
                        Text(source.text)
                            .font(DesignTokens.Typography.footnote)
                            .foregroundStyle(.secondary)
                            .lineSpacing(2)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }
                }
            }
        }
    }
}

// MARK: - 应用图标簇

/// 活动关联应用的层叠小图标簇（带内存图标缓存）。
struct ApplicationBadges: View {
    let bundleIDs: [String]

    var body: some View {
        HStack(spacing: -3) {
            ForEach(Array(bundleIDs.prefix(7).enumerated()), id: \.offset) { _, bundleID in
                if let icon = Self.icon(for: bundleID) {
                    Image(nsImage: icon)
                        .resizable()
                        .frame(
                            width: DesignTokens.Dimensions.appIconBadgeSize,
                            height: DesignTokens.Dimensions.appIconBadgeSize
                        )
                        .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.iconBadge))
                        .overlay(
                            RoundedRectangle(cornerRadius: DesignTokens.Radius.iconBadge)
                                .stroke(Color(NSColor.windowBackgroundColor), lineWidth: 1)
                        )
                } else {
                    Text(Self.initial(bundleID))
                        .font(DesignTokens.Typography.microIconBold)
                        .frame(
                            width: DesignTokens.Dimensions.appIconBadgeSize,
                            height: DesignTokens.Dimensions.appIconBadgeSize
                        )
                        .background(Color.secondary.opacity(0.18))
                        .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.iconBadge))
                        .overlay(
                            RoundedRectangle(cornerRadius: DesignTokens.Radius.iconBadge)
                                .stroke(Color(NSColor.windowBackgroundColor), lineWidth: 1)
                        )
                }
            }
            if bundleIDs.count > 7 {
                Text("+\(bundleIDs.count - 7)")
                    .font(DesignTokens.Typography.captionMedium)
                    .foregroundStyle(.tertiary)
                    .padding(.leading, 5)
            }
        }
    }

    @MainActor private static var icons = NSCache<NSString, NSImage>()
    @MainActor private static var missing: Set<String> = []

    @MainActor
    static func icon(for bundleID: String) -> NSImage? {
        icons.countLimit = 64
        if let icon = icons.object(forKey: bundleID as NSString) { return icon }
        if missing.contains(bundleID) { return nil }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            if missing.count >= 64 { missing.removeAll() }
            missing.insert(bundleID)
            return nil
        }
        let icon = NSWorkspace.shared.icon(forFile: url.path)
        icons.setObject(icon, forKey: bundleID as NSString)
        return icon
    }

    static func initial(_ bundleID: String) -> String {
        let last = bundleID.split(separator: ".").last.map(String.init) ?? bundleID
        return String(last.prefix(1)).uppercased()
    }
}
