import AppKit
import ComputerHistoryCore
import SwiftUI
import UniformTypeIdentifiers

// MARK: - 通用设置输入控件

/// 带标签、圆角文本框与可选行内校验错误的表单输入项。
struct SettingsField: View {
    let title: String
    @Binding var text: String
    let placeholder: String
    let id: String
    let error: String?

    init(
        _ title: String,
        text: Binding<String>,
        placeholder: String,
        id: String,
        error: String? = nil
    ) {
        self.title = title
        _text = text
        self.placeholder = placeholder
        self.id = id
        self.error = error
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(DesignTokens.Typography.footnoteMedium)
                .foregroundStyle(.secondary)
            TextField(placeholder, text: $text)
                .textFieldStyle(.roundedBorder)
                .font(DesignTokens.Typography.footnote)
                .accessibilityLabel(title)
                .accessibilityIdentifier(id)
            if let error {
                Text(error)
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier(id + "-error")
            }
        }
    }
}

/// 每百万 token 单价填写组（内置常见模型参考单价预设）。
struct PricingFields: View {
    @Binding var draft: PricingDraft

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("单价按每百万 token 填写（预设快照：\(ModelPricingPreset.snapshotDate)）。")
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Menu("参考预设") {
                    ForEach(ModelPricingPreset.all) { preset in
                        Button(preset.name) {
                            draft = PricingDraft(preset.pricing)
                        }
                    }
                }
                .controlSize(.small)
                .fixedSize()
            }
            SettingsField("币种", text: $draft.currency, placeholder: "CNY 或 USD", id: "pricing-currency")
            SettingsField("输入单价", text: $draft.input, placeholder: "0", id: "pricing-input")
            SettingsField("缓存输入单价", text: $draft.cachedInput, placeholder: "0", id: "pricing-cache")
            SettingsField("输出单价", text: $draft.output, placeholder: "0", id: "pricing-output")
        }
    }
}

/// 多行网站域名列表编辑框。
struct DomainField: View {
    let title: String
    @Binding var text: String

    init(_ title: String, text: Binding<String>) {
        self.title = title
        _text = text
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(DesignTokens.Typography.footnoteMedium)
                .foregroundStyle(.secondary)
            TextEditor(text: $text)
                .font(DesignTokens.Typography.monoBody)
                .frame(height: 60)
                .padding(2)
                .background(Color.primary.opacity(0.02))
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
                )
                .accessibilityLabel(title)
            Text("每行一个域名，例如 example.com；同时适用于子域名。")
                .font(DesignTokens.Typography.caption)
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: - 应用列表与原生下拉选择器

/// 应用包选择器列表（支持普通启停名单及带勾选状态的窗口文字识别名单）。
struct ApplicationListEditor: View {
    @Binding var apps: [String]
    var disabledApps: Binding<[String]>? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if apps.isEmpty {
                Text("尚未添加应用")
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(.tertiary)
                    .padding(.vertical, 2)
            }
            ForEach(apps, id: \.self) { id in
                HStack(spacing: 6) {
                    if let disabledApps {
                        Toggle(
                            applicationName(id),
                            isOn: Binding(
                                get: { !disabledApps.wrappedValue.contains(id) },
                                set: { enabled in
                                    disabledApps.wrappedValue.removeAll { $0 == id }
                                    if !enabled { disabledApps.wrappedValue.append(id) }
                                }
                            )
                        )
                        .toggleStyle(.checkbox)
                        .accessibilityIdentifier("ocr-application-\(id)")
                    } else {
                        if let icon = ApplicationBadges.icon(for: id) {
                            Image(nsImage: icon)
                                .resizable()
                                .frame(width: 14, height: 14)
                                .clipShape(RoundedRectangle(cornerRadius: 3))
                        } else {
                            Image(systemName: "app.fill").foregroundStyle(.secondary)
                        }
                        Text(applicationName(id)).lineLimit(1)
                    }
                    Spacer()
                    Button {
                        apps.removeAll { $0 == id }
                        disabledApps?.wrappedValue.removeAll { $0 == id }
                    } label: {
                        Image(systemName: "minus.circle.fill")
                            .font(DesignTokens.Typography.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("移除 \(applicationName(id))")
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.primary.opacity(0.03))
                )
            }
            Button {
                let panel = NSOpenPanel()
                panel.allowedContentTypes = [.applicationBundle]
                panel.allowsMultipleSelection = true
                panel.canChooseDirectories = false
                panel.directoryURL = URL(fileURLWithPath: "/Applications")
                panel.prompt = "添加"
                if panel.runModal() == .OK {
                    for url in panel.urls {
                        if let id = Bundle(url: url)?.bundleIdentifier, !apps.contains(id) {
                            apps.append(id)
                        }
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "plus.circle")
                        .font(DesignTokens.Typography.caption)
                    Text("添加应用…")
                        .font(DesignTokens.Typography.footnote)
                }
            }
            .buttonStyle(.plain)
            .foregroundStyle(Color.accentColor)
            .padding(.top, 2)
        }
    }

    private func applicationName(_ id: String) -> String {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
            return FileManager.default.displayName(atPath: url.path)
        }
        let known = [
            "com.1password.1password": "1Password",
            "com.1password.1password7": "1Password 7",
            "com.agilebits.onepassword7": "1Password 7",
            "com.bitwarden.desktop": "Bitwarden",
            "com.lastpass.LastPass": "LastPass",
            "com.dashlane.dashlanephonefinal": "Dashlane",
            "in.sinew.Enpass-Desktop": "Enpass",
            "org.keepassxc.keepassxc": "KeePassXC",
            "com.apple.keychainaccess": "钥匙串访问",
            "com.apple.Passwords": "密码",
        ]
        return known[id] ?? id
    }
}

/// 封装原生 `NSPopUpButton` 的表单下拉选择器，避免长选项撑破固定宽度面板。
struct SettingsPicker<Selection: Hashable>: View {
    let title: String
    @Binding var selection: Selection
    let choices: [(Selection, String)]

    init(_ title: String, selection: Binding<Selection>, choices: [(Selection, String)]) {
        self.title = title
        _selection = selection
        self.choices = choices
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(DesignTokens.Typography.footnoteMedium)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            SettingsPopUp(title: title, selection: $selection, choices: choices)
                .frame(maxWidth: .infinity)
                .frame(height: 22)
        }
    }
}

private struct SettingsPopUp<Selection: Hashable>: NSViewRepresentable {
    let title: String
    @Binding var selection: Selection
    let choices: [(Selection, String)]

    @MainActor
    final class Coordinator: NSObject {
        var picker: SettingsPopUp

        init(_ picker: SettingsPopUp) {
            self.picker = picker
        }

        @objc func select(_ sender: NSPopUpButton) {
            guard picker.choices.indices.contains(sender.indexOfSelectedItem) else { return }
            picker.selection = picker.choices[sender.indexOfSelectedItem].0
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSPopUpButton {
        let button = NSPopUpButton()
        button.controlSize = .small
        button.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        button.lineBreakMode = .byTruncatingTail
        button.target = context.coordinator
        button.action = #selector(Coordinator.select(_:))
        button.setAccessibilityLabel(title)
        return button
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        nsView: NSPopUpButton,
        context: Context
    ) -> CGSize? {
        guard let width = proposal.width, width.isFinite else { return nil }
        return CGSize(width: width, height: proposal.height ?? nsView.intrinsicContentSize.height)
    }

    func updateNSView(_ button: NSPopUpButton, context: Context) {
        context.coordinator.picker = self
        let titles = choices.map(\.1)
        if button.itemTitles != titles {
            button.removeAllItems()
            for itemTitle in titles {
                button.menu?.addItem(NSMenuItem(title: itemTitle, action: nil, keyEquivalent: ""))
            }
        }
        button.selectItem(at: choices.firstIndex { $0.0 == selection } ?? -1)
    }
}

// MARK: - 卡片分组、任务模板表单与可折叠区块

/// 设置页统一圆角卡片容器。
struct SettingsCard<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.md10) {
            Text(title)
                .font(DesignTokens.Typography.footnoteSemibold)
                .foregroundStyle(.primary)
            content
        }
        .padding(DesignTokens.Spacing.md10)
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

/// 按任务分配模型的独立模板编辑表单。
struct TaskTemplateForm: View {
    @State var draft: ModelTaskTemplate
    let models: [ModelGroupDraft]
    let templates: [ModelTaskTemplate]
    let submit: (ModelTaskTemplate) -> Void
    let cancel: () -> Void

    private var name: String { draft.name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var duplicateName: Bool { templates.contains { $0.id != draft.id && $0.name == name } }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Button("取消", action: cancel)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("task-template-cancel")
                Spacer()
                Text(templates.contains { $0.id == draft.id } ? "编辑任务模板" : "新建任务模板")
                    .font(DesignTokens.Typography.bodySemibold)
                Spacer()
                Button("完成") {
                    draft.name = name
                    draft.primaryGroupID = draft.tasks["10min"]?.groupID ?? draft.primaryGroupID
                    submit(draft)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(name.isEmpty || duplicateName)
                .accessibilityIdentifier("task-template-done")
            }
            .padding(14)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    SettingsField(
                        "模板名称",
                        text: $draft.name,
                        placeholder: "例如：日常总结",
                        id: "task-template-name"
                    )
                    if duplicateName {
                        Text("已有同名模板")
                            .font(DesignTokens.Typography.footnote)
                            .foregroundStyle(.red)
                    }
                    SettingsCard("任务模型") {
                        ForEach(ModelTaskConfiguration.tasks, id: \.self) { task in
                            taskRow(task)
                        }
                    }
                    SettingsCard("全局备用") {
                        Picker("备用模型", selection: Binding(
                            get: { draft.fallbackGroupID ?? "" },
                            set: { draft.fallbackGroupID = $0.isEmpty ? nil : $0 }
                        )) {
                            Text("不使用").tag("")
                            ForEach(models) { Text($0.name).tag($0.id) }
                        }
                    }
                    SettingsDisclosure("预算与限额") {
                        BudgetLimitFields(
                            dailyBudget: Binding(
                                get: { draft.dailyBudget.map(String.init(describing:)) ?? "" },
                                set: { draft.dailyBudget = Double($0.trimmingCharacters(in: .whitespaces)) }
                            ),
                            monthlyBudget: Binding(
                                get: { draft.monthlyBudget.map(String.init(describing:)) ?? "" },
                                set: { draft.monthlyBudget = Double($0.trimmingCharacters(in: .whitespaces)) }
                            ),
                            dailyTokenLimit: Binding(
                                get: { draft.dailyTokenLimit.map(String.init) ?? "" },
                                set: { draft.dailyTokenLimit = Int($0.trimmingCharacters(in: .whitespaces)) }
                            ),
                            dailyRequestLimit: Binding(
                                get: { draft.dailyRequestLimit.map(String.init) ?? "" },
                                set: { draft.dailyRequestLimit = Int($0.trimmingCharacters(in: .whitespaces)) }
                            ),
                            throttleMode: Binding(
                                get: { draft.budgetThrottleMode ?? .hardStop },
                                set: { draft.budgetThrottleMode = $0 }
                            )
                        )
                    }
                }
                .padding(14)
            }
        }
    }

    private func taskRow(_ task: String) -> some View {
        let options = Binding(
            get: { draft.tasks[task] ?? .init() },
            set: { draft.tasks[task] = $0 }
        )
        return VStack(alignment: .leading, spacing: 4) {
            Picker(
                ModelRequest.label(forTask: task),
                selection: Binding(
                    get: { options.wrappedValue.groupID ?? draft.primaryGroupID },
                    set: { options.wrappedValue.groupID = $0 }
                )
            ) {
                ForEach(models) { Text($0.name).tag($0.id) }
            }
            DisclosureGroup("推理与输出") {
                TextField(
                    "推理强度（留空沿用模型）",
                    text: Binding(
                        get: { options.wrappedValue.reasoningEffort ?? "" },
                        set: { options.wrappedValue.reasoningEffort = $0.isEmpty ? nil : $0 }
                    )
                )
                .textFieldStyle(.roundedBorder)
                TextField("输出额度（留空沿用模型）", value: options.outputTokenBudget, format: .number)
                    .textFieldStyle(.roundedBorder)
            }
            .font(DesignTokens.Typography.caption)
        }
    }
}

/// 整行标题可点击展开的设置折叠组。
struct SettingsDisclosure<Content: View>: View {
    let title: String
    @State private var expanded = false
    @State private var isHovered = false
    private let expandedBinding: Binding<Bool>?
    private let animatesExpansion: Bool
    @ViewBuilder let content: Content

    init(
        _ title: String,
        isExpanded: Binding<Bool>? = nil,
        animatesExpansion: Bool = true,
        @ViewBuilder content: () -> Content
    ) {
        self.title = title
        expandedBinding = isExpanded
        self.animatesExpansion = animatesExpansion
        self.content = content()
    }

    var body: some View {
        let expansion = expandedBinding ?? $expanded
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            Button {
                withAnimation(animatesExpansion ? .easeInOut(duration: 0.16) : nil) {
                    expansion.wrappedValue.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: expansion.wrappedValue ? "chevron.down" : "chevron.right")
                        .font(DesignTokens.Typography.disclosureChevron)
                        .foregroundStyle(.secondary)
                        .frame(width: 10)
                    Text(title)
                        .font(DesignTokens.Typography.footnoteSemibold)
                        .foregroundStyle(.primary)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: DesignTokens.Radius.sm, style: .continuous)
                        .fill(isHovered ? DesignTokens.Colors.cardHoverBackground : Color.primary.opacity(0.02))
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(title)
            .accessibilityValue(expansion.wrappedValue ? "已展开" : "已收起")
            .onHover { isHovered = $0 }

            if expansion.wrappedValue {
                VStack(alignment: .leading, spacing: 8) {
                    content
                }
                .padding(.horizontal, 4)
            }
        }
    }
}
