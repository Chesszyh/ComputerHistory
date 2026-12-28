import SwiftUI
import ComputerHistoryCore

struct PermissionSetupPane: View {
    @ObservedObject var model: StatusModel
    var embedded: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if !embedded {
                        Text("欢迎使用 ComputerHistory").font(.title2.weight(.semibold))
                    }
                    Text("允许记录应用界面和操作后，即可开始本地活动记录。")
                        .font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    permission(
                        "辅助功能",
                        detail: "读取应用界面与交互对象",
                        granted: model.permissionStatus?.accessibility,
                        kind: "accessibility"
                    )
                    permission(
                        "输入监控",
                        detail: "记录键盘、点击与滚动操作",
                        granted: model.permissionStatus?.inputMonitoring,
                        kind: "input"
                    )
                    permission(
                        "屏幕录制",
                        detail: "仅在启用窗口文字识别时需要",
                        granted: model.permissionStatus?.screenRecording,
                        kind: "screen"
                    )
                    Text("「前往授权」也会在访达中选中此应用，方便手动添加。")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Divider()
                    onboardingSection
                    Divider()
                    HStack {
                        Text("模型密钥").font(.headline)
                        Spacer()
                        Button("恢复密钥访问") { model.restoreCredentialAccess() }
                            .accessibilityIdentifier("restore-credential-access")
                    }
                    Text("仅在配置模型时使用系统钥匙串。首次恢复时，请在系统验证中选择“始终允许”。")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let message = model.permissionMessage {
                        Text(message).font(.caption).fixedSize(horizontal: false, vertical: true)
                    }
                    if let listener = model.status.inputListening {
                        Text("后台采集器：" + listener.label).font(.caption).foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                Button("重新检查") { model.refreshPermissions() }
                if !model.status.process.running {
                    let missingRequired = model.permissionStatus?.accessibility != true
                        || model.permissionStatus?.inputMonitoring != true
                    Button("开始记录") { model.startCollector() }
                        .disabled(missingRequired)
                        .accessibilityIdentifier("setup-start-collector")
                }
                Spacer()
                if !embedded {
                    Button("完成") { model.finishPermissionSetup() }.buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("permission-setup-done")
                }
            }
        }
        .padding(embedded ? 14 : 22)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .disabled(model.permissionBusy)
        .onAppear {
            model.refreshPermissions()
            model.loadOnboardingState()
        }
    }

    private var onboardingSection: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            Text("快速上手（无需 API Key 即可体验）")
                .font(DesignTokens.Typography.headline)
            Toggle(isOn: Binding(
                get: { model.onboardingLocalOnly },
                set: { model.setOnboardingLocalOnly($0) }
            )) {
                Text("先纯本地体验（无需 API Key）")
                    .font(DesignTokens.Typography.bodyMedium)
            }
            .toggleStyle(.checkbox)
            .accessibilityIdentifier("onboarding-local-only")
            Text("开启后仅保留本地采集、事实摘要与行为归档；需要增强总结质量时，可随时在设置中配置 Ollama 或云端模型。")
                .font(DesignTokens.Typography.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text("一键排除常见敏感应用或域名")
                .font(DesignTokens.Typography.footnoteSemibold)
                .foregroundStyle(.secondary)
                .padding(.top, DesignTokens.Spacing.xxs)
            LazyVGrid(
                columns: [GridItem(.flexible(), alignment: .leading), GridItem(.flexible(), alignment: .leading)],
                spacing: DesignTokens.Spacing.sm6
            ) {
                ForEach(OnboardingPresets.defaultExclusionPresets) { preset in
                    Toggle(isOn: Binding(
                        get: { model.onboardingExcludedPresetIDs.contains(preset.id) },
                        set: { _ in model.toggleOnboardingExclusion(preset) }
                    )) {
                        Text(preset.name)
                            .font(DesignTokens.Typography.footnote)
                    }
                    .toggleStyle(.checkbox)
                    .help(preset.detail)
                    .accessibilityIdentifier("onboarding-exclude-\(preset.id)")
                }
            }
            if let message = model.onboardingMessage {
                Text(message)
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func permission(_ title: String, detail: String, granted: Bool?, kind: String) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.headline)
                Text(detail).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 4) {
                if let granted {
                    Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                        .font(DesignTokens.Typography.footnote)
                        .foregroundStyle(granted ? Color.green : Color.orange)
                    Text(granted ? "已授权" : "未授权")
                        .font(.caption)
                        .foregroundStyle(granted ? Color.green : Color.orange)
                } else {
                    Text("检查中")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .fixedSize()
            if granted != true {
                Button("前往授权") { model.refreshPermissions(request: kind) }
                    .fixedSize()
                    .accessibilityIdentifier("permission-" + kind)
            }
        }
    }
}
