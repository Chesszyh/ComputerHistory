import AppKit
import ComputerHistoryCore
import Foundation
import SwiftUI

/// `StatusModel` 的设置窗口、系统授权、模型端点与任务模板、提示词及采集配置扩展。
extension StatusModel {

    // MARK: - 未保存检查与独立窗口管理

    func hasUnsavedChanges(in tab: SettingsTab) -> Bool {
        switch tab {
        case .timeline:
            return timelineSettingsLoaded && timelineMode != savedTimelineMode
        case .prompts:
            return summaryDraft != savedSummaryDraft
        case .collector:
            return collectorConfigurationLoaded && collectorDraft != savedCollectorDraft
        case .backup:
            return backupLoaded && (
                backupEnabled != savedBackupEnabled
                    || backupRepository != savedBackupRepository
                    || backupFrequency != savedBackupFrequency
            )
        case .model, .routing, .privacy, .access:
            return false
        }
    }

    func openSettingsWindow(tab: SettingsTab? = nil) {
        loadSummaryDraft()
        loadTimelineSettings()
        loadConfigurationDrafts()
        if let tab { settingsTab = tab }
        if settingsTab == .privacy { refreshRecentTargets() }
        if let settingsWindow {
            settingsWindow.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        #if !AX_TIMEOUT_MENUBAR
        let contentSize = NSSize(width: 660, height: 540)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: contentSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "设置"
        window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: 600, height: 460)
        window.contentViewController = NSHostingController(rootView: SettingsWindowView(model: self))
        window.setContentSize(contentSize)
        window.center()
        window.makeKeyAndOrderFront(nil)
        settingsWindow = window
        NSApp.activate(ignoringOtherApps: true)
        #endif
    }

    func openPermissionSetup() {
        if let setupWindow {
            setupWindow.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let contentSize = NSSize(width: 480, height: 560)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: contentSize),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "设置 ComputerHistory"
        window.isReleasedWhenClosed = false
        // 显式固定根视图尺寸，防止 NSHostingController 按压缩后的紧凑尺寸推导初始窗口大小。
        window.contentViewController = NSHostingController(
            rootView: PermissionSetupPane(model: self)
                .frame(width: contentSize.width, height: contentSize.height)
        )
        window.contentMinSize = contentSize
        window.setContentSize(contentSize)
        window.center()
        window.makeKeyAndOrderFront(nil)
        setupWindow = window
        NSApp.activate(ignoringOtherApps: true)
        refreshPermissions()
    }

    // MARK: - 系统授权与后台服务启动

    func refreshPermissions(request kind: String? = nil) {
        guard !permissionBusy else { return }
        let binary = commandExecutable
        permissionBusy = true
        Task {
            do {
                let status = try await Task.detached {
                    let requestArgs = kind.map { ["--request", $0] } ?? []
                    let text = try LocalCommand.run(binary.path, ["permissions"] + requestArgs, timeout: 180)
                    return try JSONDecoder().decode(PermissionStatus.self, from: Data(text.utf8))
                }.value
                permissionStatus = status
                let paneMap = [
                    "accessibility": "Privacy_Accessibility",
                    "input": "Privacy_ListenEvent",
                    "screen": "Privacy_ScreenCapture",
                ]
                if let kind,
                   let pane = paneMap[kind],
                   let paneURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?" + pane) {
                    NSWorkspace.shared.open(paneURL)
                    NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
                }
            } catch {
                permissionMessage = String(describing: error)
            }
            permissionBusy = false
        }
    }

    func restoreCredentialAccess() {
        guard !permissionBusy else { return }
        let binary = commandExecutable
        let root = root
        permissionBusy = true
        permissionMessage = nil
        Task {
            do {
                _ = try await Task.detached {
                    try LocalCommand.run(
                        binary.path,
                        ["model-key", "--authorize", "--all", "--out", root.path],
                        timeout: 300
                    )
                }.value
                permissionMessage = "密钥访问已恢复"
                requestFlush()
            } catch {
                permissionMessage = String(describing: error)
            }
            permissionBusy = false
        }
    }

    func startCollector() {
        do {
            try CollectorService.start(executable: commandExecutable, root: root)
            permissionMessage = "后台采集服务已启动"
            timelineError = nil
            refreshAll()
        } catch {
            let text = String(describing: error)
            permissionMessage = text
            timelineError = "启动后台采集服务失败：\(text)"
        }
    }

    func openAccessSettings() {
        openSettingsWindow(tab: .access)
    }

    func finishPermissionSetup() {
        UserDefaults.standard.set(true, forKey: "ComputerHistory.didCompleteSetup")
        setupWindow?.close()
    }

    func loadOnboardingState() {
        let targetRoot = root
        Task { [weak self] in
            let state = await Task.detached(priority: .utility) { () -> (Bool, Set<String>)? in
                guard let config = try? CollectorConfig.load(rootDirectory: targetRoot),
                      let summary = try? SummarySettings.load(root: targetRoot) else {
                    return nil
                }
                return (
                    summary.outboundPrivacyLevel == .localOnly,
                    OnboardingPresets.selectedPresetIDs(in: config)
                )
            }.value
            guard let self, let state else { return }
            self.onboardingLocalOnly = state.0
            self.onboardingExcludedPresetIDs = state.1
        }
    }

    func setOnboardingLocalOnly(_ enabled: Bool) {
        do {
            let level = try OnboardingPresets.setLocalOnlyExperience(enabled, root: root)
            onboardingLocalOnly = (level == .localOnly)
            outboundPrivacyLevel = level
            onboardingMessage = enabled
                ? "已切换为纯本地模式（无需 API Key）"
                : "已切回脱敏全文外发（可随时配置 Ollama 或云端模型）"
        } catch {
            onboardingMessage = "无法保存体验模式：\(error.localizedDescription)"
        }
    }

    func toggleOnboardingExclusion(_ preset: OnboardingExclusionPreset) {
        let shouldExclude = !onboardingExcludedPresetIDs.contains(preset.id)
        do {
            let count = try OnboardingPresets.applyExclusionPreset(preset, excluded: shouldExclude, root: root)
            if shouldExclude {
                onboardingExcludedPresetIDs.insert(preset.id)
            } else {
                onboardingExcludedPresetIDs.remove(preset.id)
            }
            onboardingMessage = "已保存屏蔽规则（当前共 \(count) 条）"
            if collectorConfigurationLoaded, let config = try? CollectorConfig.load(rootDirectory: root) {
                let updated = CollectorSettingsDraft(config)
                collectorDraft = updated
                savedCollectorDraft = updated
            }
        } catch {
            onboardingMessage = "无法保存屏蔽规则：\(error.localizedDescription)"
        }
    }

    func saveOutboundPrivacyLevel() {
        do {
            var settings = try SummarySettings.load(root: root)
            settings.outboundPrivacyLevel = outboundPrivacyLevel
            try settings.save(root: root)
            timelineSettingsMessage = "已更新外发隐私档位：\(outboundPrivacyLevel.label)"
        } catch {
            timelineSettingsError = String(describing: error)
        }
    }

    func probeLocalModels() {
        localModelMessage = "探测中…"
        Task { [weak self] in
            let services = await LocalModelDiscovery.discover()
            guard let self else { return }
            if services.isEmpty {
                self.localModelMessage = "未发现 Ollama / LM Studio"
                return
            }
            let summary = services.map { "\($0.provider): \($0.models.count) 模型" }.joined(separator: "，")
            self.localModelMessage = summary
        }
    }

    // MARK: - 配置草稿加载与模型/端点管理

    func openSummarySettings() {
        loadSummaryDraft()
        loadTimelineSettings()
        loadConfigurationDrafts()
        showsSummarySettings = true
    }

    func loadConfigurationDrafts() {
        loadBackupSettings()
        modelSettingsError = nil
        collectorSettingsError = nil
        modelSettingsMessage = nil
        collectorSettingsMessage = nil
        modelConfigurationLoaded = false
        collectorConfigurationLoaded = false

        do {
            let groups = try ModelGroups.readForEditing(root: root)
            do {
                _ = try groups.resolved()
            } catch ModelSettings.SettingsError.fallbackPricing {
                modelSettingsError = ModelSettings.SettingsError.fallbackPricing.description
            }
            let editable = try groups.withExplicitEndpoints { [root] id in
                try? ModelAPIKey.load(root: root, groupID: id)
            }
            let previousEndpoints = modelEndpoints
            modelEndpoints = try (editable.endpoints ?? []).map { endpoint in
                var draft = ModelEndpointDraft(endpoint)
                draft.hasStoredAPIKey = try ModelAPIKey.contains(root: root, groupID: endpoint.id)
                if let previous = previousEndpoints.first(where: {
                    $0.id == draft.id && $0.baseURL == draft.baseURL && $0.requiresAPIKey == draft.requiresAPIKey
                }) {
                    draft.availableModels = previous.availableModels
                }
                return draft
            }
            modelGroups = try editable.groups.map { group in
                ModelGroupDraft(group, endpoint: try editable.endpoint(for: group))
            }
            editingEndpointID = modelGroups.first { $0.id == groups.primaryGroupID }?.endpointID ?? ""
            primaryGroupID = groups.primaryGroupID
            fallbackGroupID = groups.fallbackGroupID ?? ""
            modelTaskTemplates = (groups.templates ?? []).map { template in
                var copy = template
                copy.fillTaskModels()
                return copy
            }
            selectedTaskTemplateID = groups.activeTemplateID ?? ""
            migrateLegacyTasksIntoTemplateIfNeeded(from: groups)
            modelRoutingMode = selectedTaskTemplateID.isEmpty ? .unified : .template
            if selectedTaskTemplateID.isEmpty,
               let last = groups.lastTemplateID,
               modelTaskTemplates.contains(where: { $0.id == last }) {
                selectedTaskTemplateID = last
            }
            editingGroupID = groups.primaryGroupID
            dailyBudget = groups.dailyBudget.map(String.init(describing:)) ?? ""
            monthlyBudget = groups.monthlyBudget.map(String.init(describing:)) ?? ""
            dailyTokenLimit = groups.dailyTokenLimit.map(String.init) ?? ""
            dailyRequestLimit = groups.dailyRequestLimit.map(String.init) ?? ""
            budgetThrottleMode = groups.budgetThrottleMode ?? .hardStop
            modelConfigurationLoaded = true
        } catch {
            modelSettingsError = fileFeedback(error, file: "model.json")
        }

        do {
            collectorDraft = CollectorSettingsDraft(try CollectorConfig.load(rootDirectory: root))
            savedCollectorDraft = collectorDraft
            collectorConfigurationLoaded = true
        } catch {
            collectorSettingsError = fileFeedback(error, file: "config.json")
        }
    }

    private func migrateLegacyTasksIntoTemplateIfNeeded(from groups: ModelGroups) {
        guard selectedTaskTemplateID.isEmpty, let tasks = groups.tasks, !tasks.isEmpty else { return }
        var legacy = ModelTaskTemplate(
            name: "旧版任务分配",
            primaryGroupID: groups.primaryGroupID,
            fallbackGroupID: groups.fallbackGroupID,
            tasks: tasks,
            dailyBudget: groups.dailyBudget,
            monthlyBudget: groups.monthlyBudget
        )
        legacy.fillTaskModels()
        if let match = modelTaskTemplates.first(where: {
            $0.tasks == legacy.tasks
                && $0.fallbackGroupID == legacy.fallbackGroupID
                && $0.dailyBudget == legacy.dailyBudget
                && $0.monthlyBudget == legacy.monthlyBudget
        }) {
            selectedTaskTemplateID = match.id
        } else {
            while modelTaskTemplates.contains(where: { $0.name == legacy.name }) {
                legacy.name += "（旧版）"
            }
            modelTaskTemplates.append(legacy)
            selectedTaskTemplateID = legacy.id
        }
    }

    func setModelEndpointAddress(_ address: String, at index: Int) {
        if let previous = modelSettingsError, previous == modelEndpoints[index].addressError {
            modelSettingsError = nil
        }
        modelEndpoints[index].baseURL = address
        modelEndpoints[index].availableModels = []
        modelEndpoints[index].catalogMessage = nil
    }

    func fetchModelCatalog(endpointID: String) {
        guard let index = modelEndpoints.firstIndex(where: { $0.id == endpointID }),
              !modelEndpoints[index].catalogLoading else {
            return
        }
        modelEndpoints[index].catalogLoading = true
        modelEndpoints[index].catalogMessage = nil
        let draft = modelEndpoints[index]
        let primary = routingEndpointID(fallback: false)
        let fallback = routingEndpointID(fallback: true)
        let root = root
        Task {
            do {
                let endpoint = try draft.value()
                let key = try await Task.detached {
                    if !draft.requiresAPIKey { return "" }
                    if !draft.apiKey.isEmpty { return draft.apiKey }
                    if !draft.removesAPIKey,
                       let saved = try ModelAPIKey.load(root: root, groupID: draft.id) {
                        return saved
                    }
                    let env = ProcessInfo.processInfo.environment
                    if draft.id == primary, let envKey = env["DEEPSEEK_API_KEY"], !envKey.isEmpty {
                        return envKey
                    }
                    return draft.id == fallback ? (env["COMPUTER_HISTORY_FALLBACK_API_KEY"] ?? "") : ""
                }.value
                let catalog = try await ModelCatalog.fetch(
                    baseURL: endpoint.baseURL,
                    apiKey: key,
                    allowInsecureHTTP: draft.allowInsecureHTTP
                )
                guard let current = modelEndpoints.firstIndex(where: { $0.id == endpointID }) else { return }
                modelEndpoints[current].catalogLoading = false
                guard modelEndpoints[current].baseURL == draft.baseURL else { return }
                var seen: Set<String> = []
                let entries = catalog.data.filter { !$0.id.isEmpty && seen.insert($0.id).inserted }
                modelEndpoints[current].availableModels = entries
                modelEndpoints[current].catalogMessage = entries.isEmpty
                    ? "服务未返回模型，可手动填写。"
                    : "已读取 \(entries.count) 个模型"
            } catch {
                guard let current = modelEndpoints.firstIndex(where: { $0.id == endpointID }) else { return }
                modelEndpoints[current].catalogLoading = false
                guard modelEndpoints[current].baseURL == draft.baseURL else { return }
                modelEndpoints[current].catalogMessage = "未能读取模型列表，可手动填写：\(error)"
            }
        }
    }

    private func routingEndpointID(fallback: Bool) -> String? {
        let id: String?
        if modelRoutingMode == .template, let template = selectedTaskTemplate {
            id = fallback ? template.fallbackGroupID : template.primaryGroupID
        } else {
            id = fallback ? fallbackGroupID : primaryGroupID
        }
        return modelGroups.first { $0.id == id }?.endpointID
    }

    func apiKeyStatus(for endpoint: ModelEndpointDraft) -> String {
        if endpoint.hasStoredAPIKey { return "已保存到系统钥匙串" }
        let environment = ProcessInfo.processInfo.environment
        if routingEndpointID(fallback: false) == endpoint.id,
           environment["DEEPSEEK_API_KEY"]?.isEmpty == false {
            return "当前从主模型环境变量读取密钥"
        }
        if routingEndpointID(fallback: true) == endpoint.id,
           environment["COMPUTER_HISTORY_FALLBACK_API_KEY"]?.isEmpty == false {
            return "当前从备用模型环境变量读取密钥"
        }
        return "尚未填写密钥"
    }

    func addModelEndpoint() {
        let placeholder = ModelEndpoint(name: "新端点", baseURL: DeepSeekClient.defaultBaseURL)
        var draft = ModelEndpointDraft(placeholder)
        draft.baseURL = ""
        modelEndpoints.append(draft)
        editingEndpointID = draft.id
    }

    func removeEditingModelEndpoint() {
        guard !modelGroups.contains(where: { $0.endpointID == editingEndpointID }) else { return }
        modelEndpoints.removeAll { $0.id == editingEndpointID }
        editingEndpointID = modelEndpoints.first?.id ?? ""
    }

    func addModelGroup() {
        guard let endpoint = modelEndpoints.first(where: { $0.id == editingEndpointID })
                ?? modelEndpoints.first else {
            return
        }
        let settings = ModelSettings(
            baseURL: DeepSeekClient.defaultBaseURL,
            model: endpoint.availableModels.first?.id ?? ""
        )
        let group = ModelGroup(name: "新模型", settings: settings)
        var draft = ModelGroupDraft(group)
        draft.endpointID = endpoint.id
        modelGroups.append(draft)
        editingGroupID = group.id
    }

    func removeEditingModelGroup() {
        guard modelGroups.count > 1, modelGroups.contains(where: { $0.id == editingGroupID }) else { return }
        let removedID = editingGroupID
        modelGroups.removeAll { $0.id == removedID }
        if primaryGroupID == removedID { primaryGroupID = modelGroups[0].id }
        if fallbackGroupID == removedID || fallbackGroupID == primaryGroupID { fallbackGroupID = "" }
        for index in modelTaskTemplates.indices {
            modelTaskTemplates[index].removeModel(removedID, replacement: modelGroups[0].id)
            modelTaskTemplates[index].fillTaskModels()
        }
        editingGroupID = primaryGroupID
    }

    var selectedTaskTemplate: ModelTaskTemplate? {
        modelTaskTemplates.first { $0.id == selectedTaskTemplateID }
    }

    func newTaskTemplate() -> ModelTaskTemplate {
        var template = ModelTaskTemplate(
            name: "",
            primaryGroupID: primaryGroupID,
            fallbackGroupID: fallbackGroupID.isEmpty ? nil : fallbackGroupID
        )
        template.fillTaskModels()
        return template
    }

    func storeTaskTemplate(_ draft: ModelTaskTemplate) {
        if let index = modelTaskTemplates.firstIndex(where: { $0.id == draft.id }) {
            modelTaskTemplates[index] = draft
        } else {
            modelTaskTemplates.append(draft)
        }
        selectedTaskTemplateID = draft.id
        modelSettingsError = nil
        modelSettingsMessage = nil
    }

    func removeTaskTemplate() {
        modelTaskTemplates.removeAll { $0.id == selectedTaskTemplateID }
        selectedTaskTemplateID = modelTaskTemplates.first?.id ?? ""
        if modelTaskTemplates.isEmpty { modelRoutingMode = .unified }
    }

    private func modelBudget(_ text: String) throws -> Double? {
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return nil }
        guard let value = Double(text), value.isFinite, value >= 0 else {
            throw ConfigurationInputError.invalid("预算请填写非负数字，或留空表示不限制。")
        }
        return value
    }

    private func positiveLimit(_ text: String, label: String) throws -> Int? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return nil }
        guard let value = Int(trimmed), value > 0 else {
            throw ConfigurationInputError.invalid("\(label)请填写正整数，或留空表示不限制。")
        }
        return value
    }

    // MARK: - 保存配置、提示词与时间线重算

    func saveModelConfiguration() {
        guard modelConfigurationLoaded else { return }
        do {
            let endpoints = try modelEndpoints.map { draft in
                do {
                    return try draft.value()
                } catch {
                    editingEndpointID = draft.id
                    showsEndpointEditor = true
                    settingsTab = .model
                    throw error
                }
            }
            let groups = try modelGroups.map { draft in
                do {
                    guard let endpoint = endpoints.first(where: { $0.id == draft.endpointID }) else {
                        throw ConfigurationInputError.invalid("请为「\(draft.name)」选择端点。")
                    }
                    return try draft.value(endpoint: endpoint)
                } catch {
                    editingGroupID = draft.id
                    showsModelLibrary = true
                    settingsTab = .model
                    throw error
                }
            }
            guard modelRoutingMode == .unified || selectedTaskTemplate != nil else {
                settingsTab = .routing
                throw ConfigurationInputError.invalid("请选择任务模板。")
            }
            let settings = try ModelGroups(
                groups: groups,
                primaryGroupID: primaryGroupID,
                fallbackGroupID: fallbackGroupID.isEmpty ? nil : fallbackGroupID,
                dailyBudget: modelBudget(dailyBudget),
                monthlyBudget: modelBudget(monthlyBudget),
                dailyTokenLimit: positiveLimit(dailyTokenLimit, label: "每日 Token 上限"),
                dailyRequestLimit: positiveLimit(dailyRequestLimit, label: "每日请求次数上限"),
                budgetThrottleMode: budgetThrottleMode,
                endpoints: endpoints,
                templates: modelTaskTemplates.isEmpty ? nil : modelTaskTemplates,
                activeTemplateID: modelRoutingMode == .template ? selectedTaskTemplateID : nil,
                lastTemplateID: selectedTaskTemplate?.id
            )
            try settings.validateForSaving()
            for index in modelEndpoints.indices {
                let endpoint = modelEndpoints[index]
                if !endpoint.apiKey.isEmpty {
                    try ModelAPIKey.save(endpoint.apiKey, root: root, groupID: endpoint.id)
                    modelEndpoints[index].hasStoredAPIKey = true
                } else if endpoint.removesAPIKey {
                    try ModelAPIKey.remove(root: root, groupID: endpoint.id)
                    modelEndpoints[index].hasStoredAPIKey = false
                }
                modelEndpoints[index].apiKey = ""
                modelEndpoints[index].removesAPIKey = false
            }
            try settings.save(root: root)
            activeModelSettings = try? settings.resolved()
            modelSettingsError = nil
            modelSettingsMessage = "已保存，下一次总结使用所选模型"
        } catch {
            modelSettingsError = fileFeedback(error, file: "model.json", saving: true)
            modelSettingsMessage = nil
        }
    }

    func saveCollectorConfiguration() {
        guard collectorConfigurationLoaded else { return }
        do {
            let config = try collectorDraft.value()
            try config.jsonData().write(to: CollectorConfig.fileURL(rootDirectory: root), options: .atomic)
            savedCollectorDraft = collectorDraft
            collectorSettingsError = nil
            collectorSettingsMessage = "已保存；运行中的采集器会自动读取"
        } catch {
            collectorSettingsError = fileFeedback(error, file: "config.json", saving: true)
            collectorSettingsMessage = nil
        }
    }

    func loadSummaryDraft() {
        summaryMessage = nil
        summarySettingsError = nil
        do {
            summaryDraft = try SummarySettings.load(root: root)[summaryStage]
            savedSummaryDraft = summaryDraft
        } catch {
            summaryDraft = ""
            savedSummaryDraft = ""
            summarySettingsError = String(describing: error)
        }
    }

    func loadTimelineSettings() {
        timelineSettingsLoaded = false
        timelineSettingsError = nil
        do {
            let loaded = try SummarySettings.load(root: root)
            timelineMode = loaded.timelineMode
            outboundPrivacyLevel = loaded.outboundPrivacyLevel
            savedTimelineMode = timelineMode
            timelineSettingsLoaded = true
        } catch {
            timelineSettingsError = fileFeedback(error, file: "summary.json")
        }
    }

    func saveTimelineSettings() {
        guard timelineSettingsLoaded, !timelineRebuilding else { return }
        do {
            var settings = try SummarySettings.load(root: root)
            settings.timelineMode = timelineMode
            try settings.save(root: root)
            savedTimelineMode = timelineMode
            timelineSettingsError = nil
            timelineSettingsMessage = "模式已保存"
            timelinePreflightToday = ""
            timelinePreflightAll = ""
            showsTimelineRecalculation = true
            let targetRoot = root
            let todayKey = DateFormatting.day(Date())
            Task { [weak self] in
                let result = await Task.detached(priority: .utility) {
                    let pricing = (try? ModelSettings.load(root: targetRoot))?.pricing
                    let today = "当天" + SummaryPreflightEstimator.estimateTimeline(
                        root: targetRoot, day: todayKey, pricing: pricing
                    ).summaryText
                    let all = "全部" + SummaryPreflightEstimator.estimateTimeline(
                        root: targetRoot, day: nil, pricing: pricing
                    ).summaryText
                    return (today, all)
                }.value
                guard let self, !self.stopped else { return }
                self.timelinePreflightToday = result.0
                self.timelinePreflightAll = result.1
            }
            refreshSlow()
        } catch {
            timelineSettingsError = fileFeedback(error, file: "summary.json", saving: true)
        }
    }

    func recalculateTimeline(_ scope: TimelineRecalculation) {
        showsTimelineRecalculation = false
        guard !timelineRebuilding else { return }
        guard scope != .none else {
            timelineSettingsMessage = "不重算已有总结；后续按新模式生成"
            return
        }
        let root = root
        let binary = commandExecutable
        let arguments = scope.arguments() + ["--out", root.path]
        timelineRebuilding = true
        timelineSettingsError = nil
        timelineSettingsMessage = scope == .today ? "正在重算当天总结…" : "正在依次重算所有总结…"
        timelineTask = Task { [weak self] in
            let worker = Task.detached { () -> String? in
                do {
                    try LocalCommand.run(
                        binary.path,
                        arguments,
                        timeout: 7200,
                        cancelled: { Task<Never, Never>.isCancelled }
                    )
                    return nil
                } catch is CancellationError {
                    return "重算已停止，已完成的部分保留"
                } catch {
                    return String(describing: error)
                }
            }
            let error = await withTaskCancellationHandler(
                operation: { await worker.value },
                onCancel: { worker.cancel() }
            )
            guard let self, !self.stopped else { return }
            self.timelineRebuilding = false
            self.timelineTask = nil
            if let error {
                self.timelineSettingsError = error
                self.timelineSettingsMessage = nil
            } else {
                self.timelineSettingsMessage = "总结重算完成"
            }
            self.refreshSlow()
        }
    }

    func cancelTimelineRecalculation() {
        timelineTask?.cancel()
    }

    func saveSummaryDraft() {
        do {
            var settings = try SummarySettings.load(root: root)
            settings[summaryStage] = summaryDraft
            try settings.save(root: root)
            savedSummaryDraft = summaryDraft
            summarySettingsError = nil
            summaryMessage = "已保存，后续生成任务生效"
        } catch {
            summarySettingsError = fileFeedback(error, file: "summary.json", saving: true)
            summaryMessage = nil
        }
    }

    func openConfiguration(_ name: String) {
        let file = root.appendingPathComponent(name)
        func showError(_ message: String) {
            switch settingsTab {
            case .timeline: timelineSettingsError = message
            case .prompts: summarySettingsError = message
            case .model, .routing: modelSettingsError = message
            case .collector: collectorSettingsError = message
            case .backup: reportError = message
            case .privacy: clearHistoryError = message
            case .access: permissionMessage = message
            }
        }
        if FileManager.default.fileExists(atPath: file.path) {
            if !NSWorkspace.shared.open(file) {
                showError("无法打开 \(name)，请从数据目录中选择编辑器打开。")
            }
        } else {
            showError("请先保存设置，再打开 \(name)。")
        }
    }
}
