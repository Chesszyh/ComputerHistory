import ComputerHistoryCore
import SwiftUI

/// 已删除时间线总结的回收站面板：支持查看完整快照、逐条恢复或彻底删除。
struct TrashPane: View {
    @ObservedObject var model: StatusModel

    var body: some View {
        PanelPage(
            title: "回收站",
            backHelp: "返回主面板",
            onBack: { model.showsTrash = false },
            trailing: {
                Text("\(model.deletedSummaries.count) 条")
                    .font(DesignTokens.Typography.monoCaption)
                    .foregroundStyle(.secondary)
            }
        ) {
            VStack(alignment: .leading, spacing: 10) {
                if let error = model.timelineError {
                    Text(error)
                        .font(DesignTokens.Typography.caption)
                        .foregroundStyle(.red)
                        .padding(.horizontal, 14)
                        .padding(.top, 8)
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        if model.deletedSummaries.isEmpty {
                            VStack(spacing: 8) {
                                Image(systemName: "trash")
                                    .font(DesignTokens.Typography.emptyStateMediumIcon)
                                    .foregroundStyle(.tertiary)
                                Text("回收站为空")
                                    .font(DesignTokens.Typography.body)
                                    .foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.top, 40)
                        }
                        ForEach(model.deletedSummaries) { record in
                            TrashRecordCard(record: record, model: model)
                        }
                    }
                    .padding(14)
                }
            }
        }
    }
}

/// 回收站单条已删除记录卡片。
struct TrashRecordCard: View {
    let record: TimelineDeletions.Record
    @ObservedObject var model: StatusModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(record.item.title)
                .font(DesignTokens.Typography.bodySemibold)
                .textSelection(.enabled)
            if record.item.timestamp != .distantPast {
                DetailLine("时段", date(record.item.timestamp) + " — " + date(record.item.endTimestamp))
            }
            DetailLine("删除于", record.deletedAt.map(date) ?? "未记录")
            DetailLine("类型", record.item.isNarrative ? "活动整理" : "来源记忆")
            if !record.item.summary.isEmpty {
                Text(record.item.summary)
                    .font(DesignTokens.Typography.footnote)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !record.item.apps.isEmpty {
                DetailLine("应用", record.item.apps.joined(separator: "、"))
            }
            if !record.item.memoryFiles.isEmpty {
                DetailLine("来源", record.item.memoryFiles.map(\.lastPathComponent).joined(separator: "\n"))
            }
            HStack {
                Button("恢复") { model.restoreSummary(record) }
                    .disabled(record.item.timestamp == .distantPast)
                    .accessibilityIdentifier("trash-restore")
                Spacer()
                Button("彻底删除", role: .destructive) { model.purgeSummary(record) }
                    .accessibilityIdentifier("trash-purge")
            }
            .font(DesignTokens.Typography.footnote)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.04))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private func date(_ value: Date) -> String {
        value.formatted(.dateTime.month().day().hour().minute())
    }
}
