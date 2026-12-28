import AppKit
import ComputerHistoryCore
import SwiftUI
import UniformTypeIdentifiers

// MARK: - 独立设置窗口与面板内设置页

/// 独立设置窗口（`⌘,`）：左侧分组导航栏 + 右侧对应设置表单，切换前拦截未保存修改。
struct SettingsWindowView: View {
    @ObservedObject var model: StatusModel
    @State private var editingTemplate: ModelTaskTemplate?
    @State private var pendingTab: StatusModel.SettingsTab?

    private struct SectionGroup: Identifiable {
        let id: String
        let title: String
        let tabs: [(tab: StatusModel.SettingsTab, label: String, icon: String)]
    }

    private static let groups: [SectionGroup] = [
        SectionGroup(id: "record", title: "记录", tabs: [
            (.collector, "采集范围", "record.circle"),
            (.access, "系统授权", "hand.raised"),
        ]),
        SectionGroup(id: "summary", title: "总结", tabs: [
            (.timeline, "时间线模式", "clock.arrow.circlepath"),
            (.prompts, "提示词", "text.quote"),
            (.model, "模型与端点", "cpu"),
            (.routing, "任务分配", "arrow.triangle.branch"),
        ]),
        SectionGroup(id: "general", title: "通用", tabs: [
            (.backup, "启动与备份", "gearshape"),
            (.privacy, "隐私与清理", "shield.lefthalf.filled"),
        ]),
    ]

    var body: some View {
        Group {
            if let template = editingTemplate {
                TaskTemplateForm(
                    draft: template,
                    models: model.modelGroups,
                    templates: model.modelTaskTemplates,
                    submit: {
                        model.storeTaskTemplate($0)
                        editingTemplate = nil
                    },
                    cancel: {
                        editingTemplate = nil
                    }
                )
            } else {
                HStack(spacing: 0) {
                    sidebar
                        .frame(width: 172)
                        .background(Color.primary.opacity(0.025))

                    Divider()

                    SettingsTabContent(model: model, editingTemplate: $editingTemplate)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .frame(minWidth: 600, minHeight: 460)
        .alert(
            "当前页面有未保存的修改",
            isPresented: Binding(
                get: { pendingTab != nil },
                set: { if !$0 { pendingTab = nil } }
            )
        ) {
            Button("继续编辑", role: .cancel) { pendingTab = nil }
            Button("放弃修改并切换", role: .destructive) {
                if let next = pendingTab {
                    pendingTab = nil
                    model.settingsTab = next
                }
            }
        } message: {
            Text("切换页面后，未保存的修改将不会生效。")
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(Self.groups) { group in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(group.title)
                                .font(DesignTokens.Typography.captionSemibold)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 10)
                                .padding(.bottom, 2)
                            ForEach(group.tabs, id: \.tab) { entry in
                                let selected = model.settingsTab == entry.tab
                                Button {
                                    selectTab(entry.tab)
                                } label: {
                                    HStack(spacing: 8) {
                                        Image(systemName: entry.icon)
                                            .font(DesignTokens.Typography.footnoteMedium)
                                            .frame(width: 15)
                                        Text(entry.label)
                                            .font(DesignTokens.Typography.footnoteMedium)
                                        Spacer()
                                        if model.hasUnsavedChanges(in: entry.tab) {
                                            Circle()
                                                .fill(Color.orange)
                                                .frame(width: 5, height: 5)
                                        }
                                    }
                                    .foregroundStyle(selected ? Color.accentColor : .primary)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(
                                        RoundedRectangle(cornerRadius: DesignTokens.Radius.sm, style: .continuous)
                                            .fill(selected ? Color.accentColor.opacity(0.14) : Color.clear)
                                    )
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("settings-sidebar-\(entry.tab)")
                            }
                        }
                    }
                }
                .padding(10)
            }
            Divider().opacity(0.4)
            AppVersionLabel(style: .sidebar)
        }
    }

    private func selectTab(_ next: StatusModel.SettingsTab) {
        guard next != model.settingsTab else { return }
        if model.hasUnsavedChanges(in: model.settingsTab) {
            pendingTab = next
        } else {
            model.settingsTab = next
        }
    }
}

/// 嵌入菜单栏下拉面板内的紧凑设置页。
struct SummarySettingsPane: View {
    @ObservedObject var model: StatusModel
    @State private var editingTemplate: ModelTaskTemplate?

    var body: some View {
        Group {
            if let template = editingTemplate {
                TaskTemplateForm(
                    draft: template,
                    models: model.modelGroups,
                    templates: model.modelTaskTemplates,
                    submit: {
                        model.storeTaskTemplate($0)
                        editingTemplate = nil
                    },
                    cancel: {
                        editingTemplate = nil
                    }
                )
            } else {
                settingsBody
            }
        }
        .frame(width: DesignTokens.Dimensions.panelWidth, height: DesignTokens.Dimensions.panelHeight)
    }

    private var settingsBody: some View {
        PanelPage(
            title: "设置",
            backHelp: "返回主面板",
            backIdentifier: "summary-settings-back",
            onBack: { model.showsSummarySettings = false }
        ) {
            VStack(alignment: .leading, spacing: 0) {
                Picker("设置", selection: $model.settingsTab) {
                    ForEach(StatusModel.SettingsTab.allCases, id: \.self) {
                        Text($0.rawValue).tag($0)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 14)
                .padding(.top, 10)
                .padding(.bottom, 6)

                SettingsTabContent(model: model, editingTemplate: $editingTemplate)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}

// MARK: - 各设置标签页内容编排

/// 承载时间线模式、提示词、模型与端点、任务分配、采集范围、启动与备份及系统授权七个子页。
struct SettingsTabContent: View {
    @ObservedObject var model: StatusModel
    @Binding var editingTemplate: ModelTaskTemplate?
    @State private var confirmsTemplateDeletion = false

    var body: some View {
        Group {
            switch model.settingsTab {
            case .timeline: timelineEditor
            case .prompts: promptEditor
            case .model: modelEditor
            case .routing: routingEditor
            case .collector: collectorEditor
            case .backup: backupEditor
            case .privacy: PrivacyAndCleanupSettingsView(model: model)
            case .access: PermissionSetupPane(model: model, embedded: true)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: 时间线模式与提示词

    private var timelineEditor: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("总结模式").font(DesignTokens.Typography.bodySemibold)
            Picker("总结模式", selection: $model.timelineMode) {
                ForEach(SummarySettings.TimelineMode.allCases, id: \.self) {
                    Text($0.label).tag($0)
                }
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityIdentifier("timeline-mode")
            .disabled(!model.timelineSettingsLoaded || model.timelineRebuilding)

            Text(model.timelineMode.explanation)
                .font(DesignTokens.Typography.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text("时间线按来源起点排列，起点相同的活动可展开查看。").font(DesignTokens.Typography.caption).foregroundStyle(.secondary)
            OutboundPrivacyControl(model: model)

            feedback(error: model.timelineSettingsError, message: model.timelineSettingsMessage)

            if model.showsTimelineRecalculation {
                VStack(alignment: .leading, spacing: 8) {
                    Text("如何处理已有总结？")
                        .font(DesignTokens.Typography.footnoteSemibold)
                    Text("重算使用当前模型，保留原始记录和十分钟记忆。")
                        .font(DesignTokens.Typography.caption)
                        .foregroundStyle(.secondary)
                    HStack {
                        Button("重算当天总结") { model.recalculateTimeline(.today) }
                            .accessibilityIdentifier("timeline-recalculate-today")
                        Button("重算所有总结") { model.recalculateTimeline(.all) }
                            .accessibilityIdentifier("timeline-recalculate-all")
                        Button("不重算") { model.recalculateTimeline(.none) }
                            .accessibilityIdentifier("timeline-recalculate-none")
                    }
                    .controlSize(.small)
                }
            }
            if model.timelineRebuilding {
                HStack {
                    ProgressView().controlSize(.small)
                    Button("停止重算") { model.cancelTimelineRecalculation() }
                        .accessibilityIdentifier("timeline-cancel")
                }
            }
            SettingsDisclosure("高级选项") { advancedFile("summary.json") }
            Spacer()
            Divider().opacity(0.4)
            HStack {
                if model.hasUnsavedChanges(in: .timeline) {
                    Text("有未保存的修改")
                        .font(DesignTokens.Typography.caption)
                        .foregroundStyle(.orange)
                }
                Spacer()
                Button("保存模式…") { model.saveTimelineSettings() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(!model.timelineSettingsLoaded || model.timelineRebuilding)
                    .keyboardShortcut("s", modifiers: .command)
                    .accessibilityIdentifier("timeline-save")
            }
        }
        .padding(14)
    }

    private var promptEditor: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("阶段", selection: Binding(
                get: { model.summaryStage },
                set: {
                    model.summaryStage = $0
                    model.loadSummaryDraft()
                }
            )) {
                ForEach(SummarySettings.Stage.allCases, id: \.self) {
                    Text($0.rawValue).tag($0)
                }
            }
            .pickerStyle(.menu)

            Text(model.summaryStage.explanation)
                .font(DesignTokens.Typography.caption)
                .foregroundStyle(.secondary)

            Text("系统提示词")
                .font(DesignTokens.Typography.footnoteSemibold)
                .foregroundStyle(.secondary)

            TextEditor(text: $model.summaryDraft)
                .font(DesignTokens.Typography.monoBody)
                .padding(4)
                .frame(maxHeight: .infinity)
                .background(Color.primary.opacity(0.02))
                .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
                )
                .accessibilityIdentifier("summary-prompt")

            Text("保留提示词中的输出格式。保存后影响新请求，已有总结需重算。自定义提示词不会随内置版本更新；可恢复默认后保存。")
                .font(DesignTokens.Typography.caption)
                .foregroundStyle(.tertiary)

            feedback(error: model.summarySettingsError, message: model.summaryMessage)

            Divider().opacity(0.4)

            HStack {
                Button("恢复默认") {
                    model.summaryDraft = model.summaryStage.defaultPrompt
                    model.summaryMessage = "默认提示词已载入，保存后生效"
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .font(DesignTokens.Typography.footnote)
                .accessibilityIdentifier("summary-default")

                Spacer()

                if model.hasUnsavedChanges(in: .prompts) {
                    Text("有未保存的修改")
                        .font(DesignTokens.Typography.caption)
                        .foregroundStyle(.orange)
                }

                Button("保存 (⌘S)") { model.saveSummaryDraft() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .keyboardShortcut("s", modifiers: .command)
                    .accessibilityIdentifier("summary-save")
            }

            SettingsDisclosure("高级选项") { advancedFile("summary.json") }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    // MARK: 启动与备份

    private var backupEditor: some View {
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
                        Toggle("启用每日备份", isOn: $model.backupEnabled)
                            .accessibilityIdentifier("backup-enabled")
                        SettingsField(
                            "私有仓库",
                            text: $model.backupRepository,
                            placeholder: "owner/repository",
                            id: "backup-repository"
                        )
                        Text("使用已登录的 GitHub CLI（gh），备份整理后的活动文本和正式报告。")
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
            feedback(error: model.reportError, message: model.reportMessage)
                .padding(.horizontal, 14)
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

    // MARK: 模型端点与任务分配

    private func requestStylePicker(_ style: Binding<ChatRequestStyle>) -> some View {
        SettingsPicker(
            "请求格式",
            selection: style,
            choices: ChatRequestStyle.allCases.map { ($0, $0.label) }
        )
    }

    private func modelEndpointEditor(_ endpoint: ModelEndpointDraft) -> some View {
        func endpointIndex() -> Int? {
            model.modelEndpoints.firstIndex { $0.id == endpoint.id }
        }
        // SwiftUI 在移除端点编辑器动画期间可能仍会读取绑定值，找不到索引时回退快照。
        func field<Value>(
            _ path: WritableKeyPath<ModelEndpointDraft, Value>,
            update: ((Int, Value) -> Void)? = nil
        ) -> Binding<Value> {
            Binding(
                get: {
                    endpointIndex().map { model.modelEndpoints[$0][keyPath: path] } ?? endpoint[keyPath: path]
                },
                set: { value in
                    guard let index = endpointIndex() else { return }
                    if let update {
                        update(index, value)
                    } else {
                        model.modelEndpoints[index][keyPath: path] = value
                    }
                }
            )
        }

        return Group {
            SettingsField("端点名称", text: field(\.name), placeholder: "例如：工作网关", id: "endpoint-name")
            SettingsField(
                "服务地址",
                text: field(\.baseURL) { index, value in model.setModelEndpointAddress(value, at: index) },
                placeholder: "https://api.deepseek.com",
                id: "model-url",
                error: endpoint.addressError
            )
            Toggle("允许此服务使用明文 HTTP（活动内容和密钥可能被窃听）", isOn: field(\.allowInsecureHTTP))
            Toggle("服务需要密钥", isOn: field(\.requiresAPIKey))
            if endpoint.requiresAPIKey {
                SecureField("填写新密钥；留空保留现有密钥", text: field(\.apiKey))
                    .textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("model-key")
                let keyHint = !endpoint.apiKey.isEmpty
                    ? "保存后使用新密钥"
                    : (endpoint.removesAPIKey ? "保存后移除已存密钥" : model.apiKeyStatus(for: endpoint))
                Text(keyHint)
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(.secondary)
                if endpoint.hasStoredAPIKey {
                    Button(endpoint.removesAPIKey ? "取消移除" : "移除已保存的密钥") {
                        if let index = endpointIndex() {
                            model.modelEndpoints[index].removesAPIKey.toggle()
                        }
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.accentColor)
                }
            }
            fetchModelsButton(endpoint)
            if let message = endpoint.catalogMessage {
                Text(message)
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func fetchModelsButton(_ endpoint: ModelEndpointDraft) -> some View {
        Button(endpoint.catalogLoading ? "正在读取…" : "从服务获取模型") {
            model.fetchModelCatalog(endpointID: endpoint.id)
        }
        .disabled(endpoint.catalogLoading)
        .accessibilityIdentifier("model-catalog")
    }

    private func modelGroupEditor(_ index: Int) -> some View {
        let endpoint = model.modelEndpoints.first { $0.id == model.modelGroups[index].endpointID }
        let availableModels = endpoint?.availableModels ?? []
        return VStack(alignment: .leading, spacing: 10) {
            SettingsField(
                "配置名称",
                text: $model.modelGroups[index].name,
                placeholder: "例如：Kimi 概览",
                id: "group-name"
            )
            SettingsPicker(
                "端点",
                selection: Binding(
                    get: { model.modelGroups[index].endpointID },
                    set: { id in
                        model.modelGroups[index].endpointID = id
                        model.modelGroups[index].manualModel = false
                    }
                ),
                choices: model.modelEndpoints.map { ($0.id, $0.name) }
            )
            .accessibilityIdentifier("model-endpoint-picker")

            if !availableModels.isEmpty && !model.modelGroups[index].manualModel {
                let current = model.modelGroups[index].settings.model
                let available = availableModels.map { entry in
                    (entry.id, entry.name.map { $0 + " · " + entry.id } ?? entry.id)
                }
                let fallbackLabel = current.isEmpty ? "请选择模型" : current + "（当前配置）"
                let choices = availableModels.contains { $0.id == current }
                    ? available
                    : [(current, fallbackLabel)] + available
                SettingsPicker("模型名称", selection: $model.modelGroups[index].settings.model, choices: choices)
                Button("手动填写模型") { model.modelGroups[index].manualModel = true }
                    .font(DesignTokens.Typography.caption)
            } else {
                SettingsField(
                    "模型名称",
                    text: $model.modelGroups[index].settings.model,
                    placeholder: "deepseek-flash",
                    id: "model-name"
                )
                if let endpoint, !model.modelGroups[index].manualModel {
                    fetchModelsButton(endpoint)
                    if let message = endpoint.catalogMessage {
                        Text(message)
                            .font(DesignTokens.Typography.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            requestStylePicker($model.modelGroups[index].settings.requestStyle)
            Text("参数格式不决定是否推理，需按服务接口选择。")
                .font(DesignTokens.Typography.caption)
                .foregroundStyle(.secondary)
            reasoningEditor(index, availableModels: availableModels)
            SettingsField(
                "输出额度（token）",
                text: $model.modelGroups[index].settings.outputTokenBudget,
                placeholder: String(ModelSettings.defaultOutputTokenBudget),
                id: "model-output-budget"
            )
            Toggle("发送完整活动材料", isOn: $model.modelGroups[index].settings.fullInput)
            SettingsField(
                "超时（秒）",
                text: $model.modelGroups[index].settings.timeoutSeconds,
                placeholder: String(Int(ModelSettings.defaultTimeoutSeconds)),
                id: "model-timeout"
            )
            SettingsDisclosure("费用单价") {
                Toggle("估算模型费用", isOn: $model.modelGroups[index].settings.hasPricing)
                if model.modelGroups[index].settings.hasPricing {
                    PricingFields(draft: $model.modelGroups[index].settings.pricing)
                }
            }
        }
        .font(DesignTokens.Typography.footnote)
    }

    private var taskTemplates: some View {
        SettingsCard("任务模板") {
            if !model.modelTaskTemplates.isEmpty {
                SettingsPicker(
                    "当前模板",
                    selection: $model.selectedTaskTemplateID,
                    choices: [("", "选择模板")] + model.modelTaskTemplates.map { ($0.id, $0.name) }
                )
                .accessibilityIdentifier("task-template-picker")
            } else {
                Text("新建任务模板后即可按任务选择模型。")
                    .font(DesignTokens.Typography.footnote)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("task-template-empty")
            }
            HStack {
                if let template = model.selectedTaskTemplate {
                    Button("编辑模板") { editingTemplate = template }
                        .accessibilityIdentifier("task-template-edit")
                    Menu("更多") {
                        Button("复制为新模板") {
                            var copy = template
                            copy.id = UUID().uuidString
                            copy.name = ""
                            editingTemplate = copy
                        }
                        Button("删除模板", role: .destructive) { confirmsTemplateDeletion = true }
                    }
                    .fixedSize()
                }
                Spacer()
                Button("新建模板") { editingTemplate = model.newTaskTemplate() }
                    .accessibilityIdentifier("task-template-new")
            }
            .controlSize(.small)

            if let template = model.selectedTaskTemplate {
                Divider()
                ForEach(ModelTaskConfiguration.tasks, id: \.self) { task in
                    let groupID = template.tasks[task]?.groupID ?? template.primaryGroupID
                    templateRouteRow(ModelRequest.label(forTask: task), id: groupID)
                }
                Divider()
                templateRouteRow("全局备用", id: template.fallbackGroupID)
            }
        }
        .alert("删除此模板？", isPresented: $confirmsTemplateDeletion) {
            Button("取消", role: .cancel) {}
            Button("删除", role: .destructive) { model.removeTaskTemplate() }
        }
    }

    private func templateRouteRow(_ label: String, id: String?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .foregroundStyle(.secondary)
                .frame(width: 64, alignment: .leading)
            Text(model.modelGroups.first { $0.id == id }?.name ?? "无")
        }
        .font(DesignTokens.Typography.footnote)
    }

    private var routingEditor: some View {
        modelSettingsPage {
            Picker("分配方式", selection: $model.modelRoutingMode) {
                ForEach(StatusModel.ModelRoutingMode.allCases, id: \.self) {
                    Text($0.rawValue).tag($0)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .accessibilityIdentifier("model-routing-mode")

            if model.modelRoutingMode == .unified {
                SettingsCard("主备模型") {
                    SettingsPicker(
                        "主模型",
                        selection: Binding(
                            get: { model.primaryGroupID },
                            set: { id in
                                model.primaryGroupID = id
                                if model.fallbackGroupID == id { model.fallbackGroupID = "" }
                            }
                        ),
                        choices: model.modelGroups.map { ($0.id, $0.name) }
                    )
                    let fallbackChoices = model.modelGroups
                        .filter { $0.id != model.primaryGroupID }
                        .map { ($0.id, $0.name) }
                    SettingsPicker(
                        "备用模型",
                        selection: $model.fallbackGroupID,
                        choices: [("", "不使用")] + fallbackChoices
                    )
                }
            } else {
                taskTemplates
            }
            if model.modelRoutingMode == .unified {
                SettingsDisclosure("预算") {
                    SettingsField("每日预算", text: $model.dailyBudget, placeholder: "留空表示不限制", id: "model-daily")
                    SettingsField("每月预算", text: $model.monthlyBudget, placeholder: "留空表示不限制", id: "model-monthly")
                }
            }
        }
    }

    private var modelEditor: some View {
        modelSettingsPage {
            SettingsDisclosure("端点与认证", isExpanded: $model.showsEndpointEditor, animatesExpansion: false) {
                SettingsPicker(
                    "端点",
                    selection: $model.editingEndpointID,
                    choices: model.modelEndpoints.map { ($0.id, $0.name) }
                )
                HStack {
                    Button("新增端点") { model.addModelEndpoint() }
                    Spacer()
                    Button("删除端点", role: .destructive) { model.removeEditingModelEndpoint() }
                        .disabled(model.modelGroups.contains { $0.endpointID == model.editingEndpointID })
                }
                if let endpoint = model.modelEndpoints.first(where: { $0.id == model.editingEndpointID }) {
                    modelEndpointEditor(endpoint)
                }
            }
            SettingsDisclosure("模型配置", isExpanded: $model.showsModelLibrary, animatesExpansion: false) {
                SettingsPicker(
                    "编辑模型",
                    selection: $model.editingGroupID,
                    choices: model.modelGroups.map { ($0.id, $0.name) }
                )
                HStack {
                    Button("新增模型") { model.addModelGroup() }
                    Spacer()
                    Button("删除模型", role: .destructive) { model.removeEditingModelGroup() }
                        .disabled(model.modelGroups.count < 2)
                        .accessibilityIdentifier("model-group-delete")
                }
                if let index = model.modelGroups.firstIndex(where: { $0.id == model.editingGroupID }) {
                    modelGroupEditor(index)
                }
            }
            LocalModelProbeRow(model: model)
            SettingsDisclosure("高级选项") { advancedFile("model.json") }
        }
    }

    private func modelSettingsPage<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 12) {
                    content()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider().opacity(0.4)

            VStack(alignment: .leading, spacing: 6) {
                feedback(error: model.modelSettingsError, message: model.modelSettingsMessage)
                HStack {
                    Spacer()
                    Button("保存 (⌘S)") { model.saveModelConfiguration() }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(!model.modelConfigurationLoaded)
                        .keyboardShortcut("s", modifiers: .command)
                        .accessibilityIdentifier("model-save")
                }
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 10)
        }
    }

    // MARK: 采集范围与保留策略

    private var collectorEditor: some View {
        VStack(alignment: .leading, spacing: 8) {
            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 12) {
                    SettingsCard("记录范围") {
                        Picker("应用", selection: $model.collectorDraft.defaultApplications) {
                            Text("记录所有应用，排除名单除外").tag(ObservationPolicy.DefaultBehavior.observe)
                            Text("只记录指定应用").tag(ObservationPolicy.DefaultBehavior.doNotObserve)
                        }
                        .font(DesignTokens.Typography.footnote)
                        SettingsDisclosure("不记录的应用") {
                            ApplicationListEditor(apps: $model.collectorDraft.blockedApplications)
                        }
                        SettingsDisclosure("指定记录的应用") {
                            ApplicationListEditor(apps: $model.collectorDraft.allowedApplications)
                        }
                        Text("排除名单优先；只记录指定应用时，请添加需要记录的应用。")
                            .font(DesignTokens.Typography.caption)
                            .foregroundStyle(.secondary)
                    }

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

                    SettingsDisclosure("网站范围") {
                        Picker("网站", selection: $model.collectorDraft.defaultDomains) {
                            Text("记录所有网站，排除名单除外").tag(ObservationPolicy.DefaultBehavior.observe)
                            Text("只记录指定网站").tag(ObservationPolicy.DefaultBehavior.doNotObserve)
                        }
                        .font(DesignTokens.Typography.footnote)
                        DomainField("不记录的网站", text: $model.collectorDraft.blockedDomains)
                        DomainField("指定记录的网站", text: $model.collectorDraft.allowedDomains)
                    }

                    SettingsDisclosure("窗口文字识别") {
                        Text("为读不到正文的应用补充本地文字识别，需要屏幕录制权限。")
                            .font(DesignTokens.Typography.caption)
                            .foregroundStyle(.secondary)
                        ApplicationListEditor(
                            apps: $model.collectorDraft.windowTextApplications,
                            disabledApps: $model.collectorDraft.windowTextDisabledApplications
                        )
                    }

                    SettingsDisclosure("ActivityWatch") {
                        Toggle("接入本机 ActivityWatch", isOn: $model.collectorDraft.activityWatchEnabled)
                            .accessibilityIdentifier("activitywatch-enabled")
                        Text("补充当前应用、网址与空闲状态；连接 127.0.0.1:5600，不导入旧记录。")
                            .font(DesignTokens.Typography.caption)
                            .foregroundStyle(.secondary)
                    }

                    SettingsDisclosure("高级选项") {
                        SettingsField(
                            "每次最多读取的界面节点数",
                            text: $model.collectorDraft.maxNodes,
                            placeholder: "例如 4000",
                            id: "collector-nodes"
                        )
                        SettingsField("日志容量（MB）", text: $model.collectorDraft.maxLogMB, placeholder: "例如 8", id: "collector-log")
                        Text("日志容量在监督进程下次启动时应用。")
                            .font(DesignTokens.Typography.caption)
                            .foregroundStyle(.secondary)
                        DomainField("强制排除的网站", text: $model.collectorDraft.forcedBlockedDomains)
                        advancedFile("config.json")
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider().opacity(0.4)

            VStack(alignment: .leading, spacing: 6) {
                feedback(error: model.collectorSettingsError, message: model.collectorSettingsMessage)
                HStack {
                    if model.hasUnsavedChanges(in: .collector) {
                        Text("有未保存的修改")
                            .font(DesignTokens.Typography.caption)
                            .foregroundStyle(.orange)
                    } else {
                        Text("运行中的采集器会自动应用新设置。")
                            .font(DesignTokens.Typography.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("保存 (⌘S)") { model.saveCollectorConfiguration() }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(!model.collectorConfigurationLoaded)
                        .keyboardShortcut("s", modifiers: .command)
                        .accessibilityIdentifier("collector-save")
                }
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 10)
        }
    }

    private func reasoningEditor(_ index: Int, availableModels: [ModelCatalog.Entry]) -> some View {
        let effort = availableModels.first { $0.id == model.modelGroups[index].settings.model }?.effort
        return VStack(alignment: .leading, spacing: 4) {
            SettingsField(
                "推理强度",
                text: $model.modelGroups[index].settings.reasoningEffort,
                placeholder: "留空使用服务默认值",
                id: "model-reasoning"
            )
            if let effort, !effort.supported_levels.isEmpty {
                HStack {
                    Menu("选择服务支持的强度") {
                        Button("服务默认值") { model.modelGroups[index].settings.reasoningEffort = "" }
                        ForEach(effort.supported_levels, id: \.self) { level in
                            Button(level) { model.modelGroups[index].settings.reasoningEffort = level }
                        }
                    }
                    if let value = effort.default_level {
                        Text("服务默认：" + value).foregroundStyle(.secondary)
                    }
                }
                .font(DesignTokens.Typography.caption)
            }
        }
    }

    private func advancedFile(_ name: String) -> some View {
        HStack {
            Button("打开 \(name)") { model.openConfiguration(name) }
                .buttonStyle(.plain)
                .foregroundStyle(Color.accentColor)
            Spacer()
            Button("重新读取文件") {
                model.loadConfigurationDrafts()
                model.loadSummaryDraft()
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
        }
        .font(DesignTokens.Typography.caption)
    }

    @ViewBuilder
    private func feedback(error: String?, message: String?) -> some View {
        if let error {
            Text(error)
                .font(DesignTokens.Typography.caption)
                .foregroundStyle(.red)
                .textSelection(.enabled)
        }
        if let message {
            Text(message)
                .font(DesignTokens.Typography.caption)
                .foregroundStyle(.secondary)
        }
    }
}
