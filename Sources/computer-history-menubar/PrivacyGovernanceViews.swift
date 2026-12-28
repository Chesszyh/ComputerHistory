import ComputerHistoryCore
import SwiftUI

/// 外发隐私分级选择与本机 Ollama / LM Studio 探测控件。
struct OutboundPrivacyControl: View {
    @ObservedObject var model: StatusModel
    @State private var confirmsUnredacted = false

    private var levelSelection: Binding<SummarySettings.OutboundPrivacyLevel> {
        Binding(
            get: { model.outboundPrivacyLevel },
            set: { next in
                if next == .unredactedFull && model.outboundPrivacyLevel != .unredactedFull {
                    confirmsUnredacted = true
                    return
                }
                model.outboundPrivacyLevel = next
                model.saveOutboundPrivacyLevel()
            }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
            Picker("外发隐私档位", selection: levelSelection) {
                ForEach(SummarySettings.OutboundPrivacyLevel.allCases, id: \.self) { level in
                    Text(level.label).tag(level)
                }
            }
            .pickerStyle(.menu)
            Text(model.outboundPrivacyLevel.explanation)
                .font(DesignTokens.Typography.caption)
                .foregroundStyle(model.outboundPrivacyLevel == .unredactedFull ? .red : .secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .alert("确认启用不脱敏全文外发？", isPresented: $confirmsUnredacted) {
            Button("取消", role: .cancel) {}
            Button("确认启用", role: .destructive) {
                model.outboundPrivacyLevel = .unredactedFull
                model.saveOutboundPrivacyLevel()
            }
        } message: {
            Text(
                "启用后，发送给模型服务与沙箱 Agent 的文本将跳过敏感信息脱敏，"
                    + "API 密钥、银行卡号或私密聊天内容可能原样外发。"
                    + "若 config.json 仍开启本地采集脱敏，新采集内容在落盘前仍会被脱敏。"
            )
        }
    }
}

struct LocalModelProbeRow: View {
    @ObservedObject var model: StatusModel

    var body: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            Button {
                model.probeLocalModels()
            } label: {
                Label("探测本机 Ollama / LM Studio", systemImage: "desktopcomputer")
                    .font(DesignTokens.Typography.captionMedium)
            }
            .controlSize(.small)

            if let message = model.localModelMessage {
                Text(message)
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }
}

/// 独立设置页“隐私与清理”：包含近期活跃应用/域名治理与带二次确认的危险操作区（Danger Zone）。
struct PrivacyAndCleanupSettingsView: View {
    private enum ClearChoice: String, CaseIterable, Identifiable {
        case lastTenMinutes
        case lastHour
        case today
        case all

        var id: String { rawValue }

        var title: String {
            switch self {
            case .lastTenMinutes: return "最近 10 分钟"
            case .lastHour: return "最近 1 小时"
            case .today: return "今天全部"
            case .all: return "全部本地历史"
            }
        }

        var scope: HistoryClearScope {
            switch self {
            case .lastTenMinutes: return .lastTenMinutes
            case .lastHour: return .lastHour
            case .today: return .today
            case .all: return .all
            }
        }

        func rangeSummary(now: Date = Date(), calendar: Calendar = .current) -> String {
            switch self {
            case .lastTenMinutes:
                let start = now.addingTimeInterval(-600)
                return "\(DateFormatting.hourMinute(start)) – \(DateFormatting.hourMinute(now))（共 10 分钟）"
            case .lastHour:
                let start = now.addingTimeInterval(-3600)
                return "\(DateFormatting.hourMinute(start)) – \(DateFormatting.hourMinute(now))（共 1 小时）"
            case .today:
                let start = calendar.startOfDay(for: now)
                return "今天 \(DateFormatting.hourMinute(start)) 至今（\(DateFormatting.day(now))）"
            case .all:
                return "所有已封口的历史日期与全部派生数据"
            }
        }
    }

    private struct PendingConfirmation: Identifiable {
        let id = UUID()
        let scope: HistoryClearScope
        let rangeDescription: String
    }

    @ObservedObject var model: StatusModel
    @State private var selectedChoice: ClearChoice = .lastTenMinutes
    @State private var pendingConfirmation: PendingConfirmation?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.lg) {
                recentGovernanceCard
                dangerZoneCard
            }
            .padding(DesignTokens.Spacing.lg)
        }
        .onAppear { model.refreshRecentTargets() }
        .sheet(item: $pendingConfirmation) { target in
            DangerClearConfirmationSheet(
                scope: target.scope,
                rangeDescription: target.rangeDescription,
                backupRepository: model.backupRepository.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? nil
                    : model.backupRepository.trimmingCharacters(in: .whitespacesAndNewlines),
                onConfirm: {
                    pendingConfirmation = nil
                    model.performClearHistory(scope: target.scope)
                },
                onCancel: {
                    pendingConfirmation = nil
                }
            )
        }
    }

    private var recentGovernanceCard: some View {
        SettingsCard("近期活跃应用与域名治理") {
            HStack {
                Text("快速屏蔽近期采集到的应用或网站；清除单次会话将进入二次确认。")
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("刷新") { model.refreshRecentTargets() }
                    .controlSize(.small)
            }

            if model.recentTargets.apps.isEmpty && model.recentTargets.domains.isEmpty {
                Text("暂无近期活跃记录。")
                    .font(DesignTokens.Typography.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, DesignTokens.Spacing.xs)
            } else {
                VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm6) {
                    ForEach(model.recentTargets.apps.prefix(6)) { app in
                        HStack(spacing: DesignTokens.Spacing.sm) {
                            Image(systemName: "app.fill")
                                .font(DesignTokens.Typography.caption)
                                .foregroundStyle(.tertiary)
                                .frame(width: 14)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(app.name)
                                    .font(DesignTokens.Typography.footnoteMedium)
                                    .lineLimit(1)
                                Text(app.bundleID)
                                    .font(DesignTokens.Typography.caption)
                                    .foregroundStyle(.tertiary)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: DesignTokens.Spacing.sm)
                            Button("屏蔽应用") { model.blockRecentApp(app.bundleID) }
                                .controlSize(.small)
                            Button("清除上次会话") {
                                let range = "\(DateFormatting.dateHourMinute(app.start))"
                                    + " – \(DateFormatting.hourMinute(app.end))"
                                pendingConfirmation = PendingConfirmation(
                                    scope: .applicationSession(
                                        bundleID: app.bundleID,
                                        start: app.start,
                                        end: app.end
                                    ),
                                    rangeDescription: "\(app.name)（\(range)）"
                                )
                            }
                            .controlSize(.small)
                            .foregroundStyle(.red)
                        }
                    }

                    if !model.recentTargets.apps.isEmpty && !model.recentTargets.domains.isEmpty {
                        Divider().opacity(0.45)
                    }

                    ForEach(model.recentTargets.domains.prefix(6)) { item in
                        HStack(spacing: DesignTokens.Spacing.sm) {
                            Image(systemName: "globe")
                                .font(DesignTokens.Typography.caption)
                                .foregroundStyle(.tertiary)
                                .frame(width: 14)
                            Text(item.domain)
                                .font(DesignTokens.Typography.footnote)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: DesignTokens.Spacing.sm)
                            Button("屏蔽域名") { model.blockRecentDomain(item.domain) }
                                .controlSize(.small)
                        }
                    }
                }
            }
        }
    }

    private var dangerZoneCard: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
            HStack(spacing: DesignTokens.Spacing.sm6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(DesignTokens.Typography.bodySemibold)
                    .foregroundStyle(.red)
                Text("危险操作区（Danger Zone）")
                    .font(DesignTokens.Typography.bodySemibold)
                    .foregroundStyle(.red)
            }

            Text("彻底清除会不可撤销地删除本地原始记录与对应派生副本。")
                .font(DesignTokens.Typography.footnote)
                .foregroundStyle(.secondary)

            Picker("清除范围", selection: $selectedChoice) {
                ForEach(ClearChoice.allCases) { choice in
                    Text(choice.title).tag(choice)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                Text("当前选定范围：\(selectedChoice.rangeSummary())")
                    .font(DesignTokens.Typography.footnoteMedium)
                Text("• 将被永久删除：对应的原始事件段（segments/）、十分钟记忆（memories/）、叙述缓存（narrative.json）、请求台账（requests/）、受影响日报/周报与导出文件，并重建检索索引。")
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text("• 不受影响：正在写入的当前活动段、配置文件（config.json / model.json）、钥匙串密钥，以及此前已外发至模型服务或 GitHub 备份仓库的副本。")
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(DesignTokens.Spacing.md10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: DesignTokens.Radius.sm, style: .continuous)
                    .fill(Color.primary.opacity(0.03))
            )

            if let error = model.clearHistoryError {
                Text(error)
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(.red)
            } else if let message = model.clearHistoryMessage {
                Text(message)
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(.secondary)
            }

            if let warning = model.clearHistoryRemoteBackupWarning {
                VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                    Text(warning)
                        .font(DesignTokens.Typography.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("同步移除远端备份中的已删文件") {
                        model.pruneRemoteBackupArchives()
                    }
                    .controlSize(.small)
                    .disabled(model.reportBusy || !model.effectiveBackupEnabled)
                }
                .padding(DesignTokens.Spacing.sm)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: DesignTokens.Radius.sm, style: .continuous)
                        .fill(Color.orange.opacity(0.08))
                )
            }

            HStack {
                if model.isClearingHistory {
                    ProgressView()
                        .controlSize(.small)
                    Text("正在彻底清除并重建索引…")
                        .font(DesignTokens.Typography.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("彻底清除所选记录…") {
                    pendingConfirmation = PendingConfirmation(
                        scope: selectedChoice.scope,
                        rangeDescription: selectedChoice.rangeSummary()
                    )
                }
                .controlSize(.small)
                .disabled(model.isClearingHistory)
                .tint(.red)
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(DesignTokens.Spacing.lg14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
                .fill(Color.red.opacity(0.04))
                .overlay(
                    RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
                        .strokeBorder(Color.red.opacity(0.32), lineWidth: 0.75)
                )
        )
    }
}

/// 危险清理的强制二次确认弹窗；全部历史需输入“确认清除”，局部范围需勾选确认框。
struct DangerClearConfirmationSheet: View {
    let scope: HistoryClearScope
    let rangeDescription: String
    var backupRepository: String? = nil
    let onConfirm: () -> Void
    let onCancel: () -> Void

    @State private var acknowledged = false
    @State private var confirmPhrase = ""

    private var requiresTypedPhrase: Bool {
        if case .all = scope { return true }
        return false
    }

    private var canConfirm: Bool {
        requiresTypedPhrase ? confirmPhrase.trimmingCharacters(in: .whitespaces) == "确认清除" : acknowledged
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
            HStack(spacing: DesignTokens.Spacing.sm) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(DesignTokens.Typography.title)
                    .foregroundStyle(.red)
                Text("确认彻底清除\(scope.label)？")
                    .font(DesignTokens.Typography.headline)
            }

            VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                Text("清除范围：\(rangeDescription)")
                    .font(DesignTokens.Typography.footnoteMedium)
                Text("将永久删除该范围内的原始事件段、十分钟记忆、时间线叙述、请求台账及受影响报告与导出，并重建检索索引。此操作不可撤销。")
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text("不会删除：正在写入的活动段、配置文件、钥匙串密钥及已外发至模型或 GitHub 备份的副本。")
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let backupRepository {
                    Text("提示：远端私有备份（\(backupRepository)）的文件与 Git 历史不会被自动删除。")
                        .font(DesignTokens.Typography.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(DesignTokens.Spacing.md10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: DesignTokens.Radius.sm, style: .continuous)
                    .fill(Color.red.opacity(0.05))
            )

            if requiresTypedPhrase {
                VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                    Text("请输入“确认清除”以激活最终删除按钮：")
                        .font(DesignTokens.Typography.footnote)
                    TextField("确认清除", text: $confirmPhrase)
                        .textFieldStyle(.roundedBorder)
                }
            } else {
                Toggle("我已核对清除范围，知晓此操作不可撤销", isOn: $acknowledged)
                    .font(DesignTokens.Typography.footnote)
            }

            HStack {
                Spacer()
                Button("取消", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button("确认彻底清除", role: .destructive, action: onConfirm)
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .disabled(!canConfirm)
            }
        }
        .padding(DesignTokens.Spacing.xl20)
        .frame(width: 440)
    }
}
