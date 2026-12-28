import ComputerHistoryCore
import SwiftUI

/// 全类别数据保留策略设置卡片（原始段 + 派生数据与请求台账）。
struct DataRetentionSettingsCard: View {
    @ObservedObject var model: StatusModel

    var body: some View {
        SettingsCard("原始记录保留") {
            SettingsField(
                "保留天数",
                text: $model.collectorDraft.maxAgeDays,
                placeholder: "0 表示不按天数清理",
                id: "collector-days"
            )
            SettingsField(
                "最大容量（MB）",
                text: $model.collectorDraft.maxTotalMB,
                placeholder: "0 表示不限制",
                id: "collector-capacity"
            )
            SettingsField(
                "未总结记录保留天数",
                text: $model.collectorDraft.unsummarizedDays,
                placeholder: "例如 7",
                id: "collector-unsummarized"
            )
            Text("达到容量上限时，未满保留天数也会清理。未总结记录的天数仅在高于普通保留天数时生效。")
                .font(DesignTokens.Typography.caption)
                .foregroundStyle(.secondary)
        }

        SettingsDisclosure("派生数据与请求台账保留") {
            SettingsField(
                "请求台账保留天数",
                text: $model.collectorDraft.requestsMaxAgeDays,
                placeholder: "0 表示不按天数清理",
                id: "collector-requests-days"
            )
            SettingsField(
                "请求台账容量上限（MB）",
                text: $model.collectorDraft.requestsMaxTotalMB,
                placeholder: "0 表示不限制",
                id: "collector-requests-capacity"
            )
            SettingsField(
                "十分钟记忆保留天数",
                text: $model.collectorDraft.memoriesMaxAgeDays,
                placeholder: "0 表示不自动清理",
                id: "collector-memories-days"
            )
            SettingsField(
                "报告与导出保留天数",
                text: $model.collectorDraft.reportsMaxAgeDays,
                placeholder: "0 表示不自动清理",
                id: "collector-reports-days"
            )
            SettingsField(
                "行为归档保留天数",
                text: $model.collectorDraft.behaviorRollupMaxAgeDays,
                placeholder: "0 表示不自动清理",
                id: "collector-rollup-days"
            )
            Text("各项设为 0 表示不自动清理。清理请求台账时始终保护当月及运行中记录，避免影响当月预算统计。")
                .font(DesignTokens.Typography.caption)
                .foregroundStyle(.secondary)
        }

        SettingsDisclosure("存储格式与时区") {
            SettingsPicker(
                "封口段压缩",
                selection: $model.collectorDraft.archiveCompression,
                choices: CollectorConfig.ArchiveCompression.allCases.map { ($0, $0.label) }
            )
            .accessibilityIdentifier("collector-archive-compression")
            SettingsPicker(
                "段目录时间戳",
                selection: $model.collectorDraft.segmentDirectoryTimeZone,
                choices: CollectorConfig.SegmentDirectoryTimeZone.allCases.map { ($0, $0.label) }
            )
            .accessibilityIdentifier("collector-segment-timezone")
            Text("历史 UTC 与带偏移本地目录、以及 .jsonl/.gz/.xz 均可混合读取；更改仅作用于新建或后续封口段。")
                .font(DesignTokens.Typography.caption)
                .foregroundStyle(.secondary)
        }
    }
}

/// 启动与 GitHub 私有备份设置页面。
struct BackupSettingsView: View {
    @ObservedObject var model: StatusModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    SettingsCard("菜单栏启动") {
                        ToggleRow(
                            title: "登录时启动菜单栏",
                            subtitle: model.loginItemEnabled ? "已登记为登录项" : "开机登录系统时自动启动菜单栏",
                            isOn: Binding(
                                get: { model.loginItemEnabled },
                                set: { model.setLoginItem($0) }
                            )
                        )
                    }
                    SettingsCard("GitHub 私有备份") {
                        Toggle("启用自动备份", isOn: $model.backupEnabled)
                            .accessibilityIdentifier("backup-enabled")
                        SettingsPicker(
                            "备份频率",
                            selection: $model.backupFrequency,
                            choices: BackupSettings.Frequency.allCases.map { ($0, $0.label) }
                        )
                        .accessibilityIdentifier("backup-frequency")
                        SettingsField(
                            "私有仓库",
                            text: $model.backupRepository,
                            placeholder: "owner/repository",
                            id: "backup-repository"
                        )
                        Text("使用已登录的 GitHub CLI（gh），备份整理后的活动文本和正式报告。本地清除历史不会自动删除远端文件或 Git 历史。")
                            .font(DesignTokens.Typography.caption)
                            .foregroundStyle(.secondary)
                        Text(model.backupMessage)
                            .font(DesignTokens.Typography.caption)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                        Button("立即备份") {
                            model.runReportCommand(["backup"], message: "备份完成，已核对远端提交")
                        }
                        .disabled(!model.effectiveBackupEnabled || model.reportBusy)
                    }
                }
                .padding(14)
            }
            if let error = model.reportError {
                Text(error)
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
                    .padding(.horizontal, 14)
            }
            if let message = model.reportMessage {
                Text(message)
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 14)
            }
            HStack {
                if model.hasUnsavedChanges(in: .backup) {
                    Text("有未保存的修改")
                        .font(DesignTokens.Typography.caption)
                        .foregroundStyle(.orange)
                }
                Spacer()
                Button("保存 (⌘S)") { model.saveBackupSettings() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(!model.backupLoaded || model.reportBusy)
                    .accessibilityIdentifier("backup-save")
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 10)
        }
    }
}
