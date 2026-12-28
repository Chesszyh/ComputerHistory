import Foundation

/// 配置表单输入校验错误。
public enum ConfigurationInputError: Error, CustomStringConvertible {
    case invalid(String)

    public var description: String {
        switch self {
        case .invalid(let message):
            return message
        }
    }
}

private func requiredNonNegativeNumber(_ text: String, label: String) throws -> Double {
    let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let result = Double(value), result.isFinite, result >= 0 else {
        throw ConfigurationInputError.invalid("\(label)请填写不小于 0 的数字。")
    }
    return result
}

private func optionalNonNegativeNumber(_ text: String, label: String) throws -> Double? {
    let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if value.isEmpty { return nil }
    return try requiredNonNegativeNumber(value, label: label)
}

private func integer(_ text: String, label: String, minimum: Int = 0) throws -> Int {
    guard let result = Int(text), result >= minimum else {
        throw ConfigurationInputError.invalid("\(label)请填写不小于 \(minimum) 的整数。")
    }
    return result
}

private func serviceURL(_ text: String, label: String) throws -> URL {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let url = URL(string: trimmed),
          ["http", "https"].contains(url.scheme),
          url.host != nil else {
        throw ConfigurationInputError.invalid("\(label)请填写完整的 http:// 或 https:// 地址。")
    }
    return url
}

/// 模型单价表单草稿。
public struct PricingDraft: Sendable, Equatable {
    public var currency = "CNY"
    public var input = "0"
    public var cachedInput = "0"
    public var output = "0"

    public init(_ pricing: ModelPricing? = nil) {
        if let pricing {
            currency = pricing.currency
            input = String(pricing.inputPerMillion)
            cachedInput = String(pricing.cachedInputPerMillion)
            output = String(pricing.outputPerMillion)
        }
    }

    public func value() throws -> ModelPricing {
        let code = currency.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty else {
            throw ConfigurationInputError.invalid("请填写计费币种，例如 CNY 或 USD。")
        }
        return try ModelPricing(
            currency: code,
            inputPerMillion: requiredNonNegativeNumber(input, label: "输入单价"),
            cachedInputPerMillion: requiredNonNegativeNumber(cachedInput, label: "缓存输入单价"),
            outputPerMillion: requiredNonNegativeNumber(output, label: "输出单价")
        )
    }
}

/// 模型设置表单草稿（用于菜单栏设置校验与默认值回填）。
public struct ModelSettingsDraft: Sendable, Equatable {
    public var allowInsecureHTTP: Bool
    public var fallbackAllowInsecureHTTP: Bool
    public var baseURL: String
    public var model: String
    public var requiresAPIKey: Bool
    public var reasoningEffort: String
    public var hasPricing: Bool
    public var pricing: PricingDraft
    public var dailyBudget: String
    public var monthlyBudget: String
    public var requestStyle: ChatRequestStyle
    public var timeoutSeconds: String
    public var outputTokenBudget: String
    public var contextWindowTokens: String
    public var fullInput: Bool
    public var fallbackRequiresAPIKey: Bool
    public var fallbackRequestStyle: ChatRequestStyle
    public var fallbackTimeoutSeconds: String
    public var fallbackOutputTokenBudget: String
    public var fallbackContextWindowTokens: String
    public var fallbackFullInput: Bool
    public var hasFallback: Bool
    public var fallbackURL: String
    public var fallbackModel: String
    public var fallbackReasoning: String
    public var fallbackPricing: PricingDraft

    public init(
        _ settings: ModelSettings? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        allowInsecureHTTP = settings?.allowInsecureHTTP == true
        fallbackAllowInsecureHTTP = settings?.fallback?.allowInsecureHTTP == true
        baseURL = settings?.baseURL.absoluteString
            ?? environment["DEEPSEEK_BASE_URL"]
            ?? DeepSeekClient.defaultBaseURL.absoluteString
        model = settings?.model
            ?? environment["DEEPSEEK_MODEL"]
            ?? DeepSeekClient.defaultModel
        requiresAPIKey = settings?.requiresAPIKey ?? true
        reasoningEffort = settings?.reasoningEffort ?? ""
        hasPricing = settings?.pricing != nil
        pricing = PricingDraft(settings?.pricing)
        dailyBudget = settings?.dailyBudget.map(String.init(describing:)) ?? ""
        monthlyBudget = settings?.monthlyBudget.map(String.init(describing:)) ?? ""
        requestStyle = settings?.requestStyle ?? .standard
        timeoutSeconds = String(settings?.timeoutSeconds ?? ModelSettings.defaultTimeoutSeconds)
        outputTokenBudget = String(settings?.outputTokenBudget ?? ModelSettings.defaultOutputTokenBudget)
        contextWindowTokens = settings?.contextWindowTokens.map(String.init) ?? ""
        fullInput = settings?.fullInput == true
        fallbackRequiresAPIKey = settings?.fallback?.requiresAPIKey != false
        fallbackRequestStyle = settings?.fallback?.requestStyle ?? .standard
        fallbackTimeoutSeconds = String(settings?.fallback?.timeoutSeconds ?? ModelSettings.defaultTimeoutSeconds)
        fallbackOutputTokenBudget = String(settings?.fallback?.outputTokenBudget ?? ModelSettings.defaultOutputTokenBudget)
        fallbackContextWindowTokens = settings?.fallback?.contextWindowTokens.map(String.init) ?? ""
        fallbackFullInput = settings?.fallback?.fullInput == true
        hasFallback = settings?.fallback != nil
        fallbackURL = settings?.fallback?.baseURL.absoluteString ?? DeepSeekClient.defaultBaseURL.absoluteString
        fallbackModel = settings?.fallback?.model ?? ""
        fallbackReasoning = settings?.fallback?.reasoningEffort ?? ""
        fallbackPricing = PricingDraft(settings?.fallback?.pricing)
    }

    private func optionalPositiveTokens(_ text: String, label: String) throws -> Int? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return nil }
        guard let value = Int(trimmed), value > 0 else {
            throw ConfigurationInputError.invalid("\(label)应为正整数 token。")
        }
        return value
    }

    private func outputBudget(_ text: String) throws -> Int? {
        try optionalPositiveTokens(text, label: "输出额度")
    }

    private func requestTimeout(_ text: String) throws -> Double {
        guard let value = Double(text), value.isFinite, value >= 1, value <= 600 else {
            throw ConfigurationInputError.invalid("请求超时应为 1 至 600 秒。")
        }
        return value
    }

    public func value() throws -> ModelSettings {
        let name = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            throw ConfigurationInputError.invalid("请填写模型名称。")
        }
        var fallback: FallbackModelSettings?
        if hasFallback {
            let secondary = fallbackModel.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !secondary.isEmpty else {
                throw ConfigurationInputError.invalid("请填写备用模型名称。")
            }
            fallback = try FallbackModelSettings(
                baseURL: serviceURL(fallbackURL, label: "降级服务地址"),
                model: secondary,
                reasoningEffort: fallbackReasoning.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
                pricing: fallbackPricing.value(),
                requiresAPIKey: fallbackRequiresAPIKey,
                requestStyle: fallbackRequestStyle,
                timeoutSeconds: requestTimeout(fallbackTimeoutSeconds),
                allowInsecureHTTP: fallbackAllowInsecureHTTP,
                outputTokenBudget: outputBudget(fallbackOutputTokenBudget),
                contextWindowTokens: optionalPositiveTokens(fallbackContextWindowTokens, label: "备用上下文窗口"),
                fullInput: fallbackFullInput
            )
        }
        let daily = try optionalNonNegativeNumber(dailyBudget, label: "每日预算")
        let monthly = try optionalNonNegativeNumber(monthlyBudget, label: "每月预算")
        if !hasPricing && (daily != nil || monthly != nil) {
            throw ConfigurationInputError.invalid("设置预算前，请先开启费用估算并填写单价。")
        }
        let result = try ModelSettings(
            baseURL: serviceURL(baseURL, label: "服务地址"),
            model: name,
            requiresAPIKey: requiresAPIKey,
            reasoningEffort: reasoningEffort.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
            pricing: hasPricing ? pricing.value() : nil,
            dailyBudget: daily,
            monthlyBudget: monthly,
            fallback: fallback,
            requestStyle: requestStyle,
            timeoutSeconds: requestTimeout(timeoutSeconds),
            allowInsecureHTTP: allowInsecureHTTP,
            outputTokenBudget: outputBudget(outputTokenBudget),
            contextWindowTokens: optionalPositiveTokens(contextWindowTokens, label: "上下文窗口"),
            fullInput: fullInput
        )
        try result.validate()
        return result
    }
}

/// 采集范围与落盘保留策略表单草稿（`config.json`）。
public struct CollectorSettingsDraft: Sendable, Equatable {
    public var defaultApplications: ObservationPolicy.DefaultBehavior
    public var defaultDomains: ObservationPolicy.DefaultBehavior
    public var allowedApplications: [String]
    public var blockedApplications: [String]
    public var allowedDomains: String
    public var blockedDomains: String
    public var forcedBlockedDomains: String
    public var windowTextApplications: [String]
    public var windowTextDisabledApplications: [String]
    public var activityWatchEnabled: Bool
    public var archiveCompression: CollectorConfig.ArchiveCompression
    public var segmentDirectoryTimeZone: CollectorConfig.SegmentDirectoryTimeZone
    public var redaction: SensitiveTextRedactor.Config
    public var maxTotalMB: String
    public var maxAgeDays: String
    public var unsummarizedDays: String
    public var requestsMaxAgeDays: String
    public var requestsMaxTotalMB: String
    public var memoriesMaxAgeDays: String
    public var reportsMaxAgeDays: String
    public var behaviorRollupMaxAgeDays: String
    public var maxNodes: String
    public var maxLogMB: String

    public init(_ config: CollectorConfig = .init()) {
        defaultApplications = config.policy.defaultApplicationBehavior
        defaultDomains = config.policy.defaultURLBehavior
        allowedApplications = config.policy.allowlist.filter { $0.scope == .app }.compactMap(\.bundleID)
        blockedApplications = config.policy.blocklist.filter { $0.scope == .app }.compactMap(\.bundleID)
        allowedDomains = config.policy.allowlist.filter { $0.scope == .url }.compactMap(\.urlDomain).joined(separator: "\n")
        blockedDomains = config.policy.blocklist.filter { $0.scope == .url }.compactMap(\.urlDomain).joined(separator: "\n")
        forcedBlockedDomains = config.policy.forcedBlockedDomains.joined(separator: "\n")
        windowTextApplications = config.windowTextApplications
        windowTextDisabledApplications = config.windowTextDisabledApplications
        activityWatchEnabled = config.activityWatchEnabled
        archiveCompression = config.archiveCompression
        segmentDirectoryTimeZone = config.segmentDirectoryTimeZone
        redaction = config.redaction
        maxTotalMB = String(Double(config.retention.maxTotalBytes) / 1_048_576)
        maxAgeDays = String(config.retention.maxAgeDays)
        unsummarizedDays = String(config.retention.unsummarizedMaxAgeDays)
        requestsMaxAgeDays = String(config.retention.requestsMaxAgeDays)
        requestsMaxTotalMB = String(Double(config.retention.requestsMaxTotalBytes) / 1_048_576)
        memoriesMaxAgeDays = String(config.retention.memoriesMaxAgeDays)
        reportsMaxAgeDays = String(config.retention.reportsMaxAgeDays)
        behaviorRollupMaxAgeDays = String(config.retention.behaviorRollupMaxAgeDays)
        maxNodes = String(config.maxNodesPerSnapshot)
        maxLogMB = String(Double(config.maxLogBytes) / 1_048_576)
    }

    public func value() throws -> CollectorConfig {
        func domains(_ text: String) -> [String] {
            text.split(whereSeparator: { $0.isWhitespace || $0 == "," || $0 == "，" }).map(String.init)
        }
        func bytes(_ text: String, label: String, minimum: Int) throws -> Int {
            let mb = try requiredNonNegativeNumber(text, label: label)
            let result = mb * 1_048_576
            guard result < Double(Int.max), result >= Double(minimum) else {
                throw ConfigurationInputError.invalid("\(label)超出可用范围。")
            }
            return Int(result.rounded())
        }
        let allowRules = allowedApplications.map(ObservationPolicy.Rule.application)
            + domains(allowedDomains).map(ObservationPolicy.Rule.domain)
        let blockRules = blockedApplications.map(ObservationPolicy.Rule.application)
            + domains(blockedDomains).map(ObservationPolicy.Rule.domain)
        let policy = ObservationPolicy(
            defaultApplicationBehavior: defaultApplications,
            defaultURLBehavior: defaultDomains,
            allowlist: allowRules,
            blocklist: blockRules,
            forcedBlockedDomains: domains(forcedBlockedDomains)
        )
        let retention = CollectorConfig.Retention(
            maxTotalBytes: try bytes(maxTotalMB, label: "记录容量", minimum: 0),
            maxAgeDays: try integer(maxAgeDays, label: "保留天数"),
            unsummarizedMaxAgeDays: try integer(unsummarizedDays, label: "未总结记录保留天数"),
            requestsMaxAgeDays: try integer(requestsMaxAgeDays, label: "请求台账保留天数"),
            requestsMaxTotalBytes: try bytes(requestsMaxTotalMB, label: "请求台账容量", minimum: 0),
            memoriesMaxAgeDays: try integer(memoriesMaxAgeDays, label: "记忆保留天数"),
            reportsMaxAgeDays: try integer(reportsMaxAgeDays, label: "报告与导出保留天数"),
            behaviorRollupMaxAgeDays: try integer(behaviorRollupMaxAgeDays, label: "行为归档保留天数")
        )
        let config = CollectorConfig(
            policy: policy,
            maxNodesPerSnapshot: try integer(maxNodes, label: "界面读取上限", minimum: 1),
            retention: retention,
            maxLogBytes: try bytes(maxLogMB, label: "日志容量", minimum: 1),
            windowTextApplications: windowTextApplications,
            windowTextDisabledApplications: windowTextDisabledApplications,
            activityWatchEnabled: activityWatchEnabled,
            archiveCompression: archiveCompression,
            segmentDirectoryTimeZone: segmentDirectoryTimeZone,
            redaction: redaction
        )
        do {
            return try CollectorConfig.decode(from: config.jsonData())
        } catch {
            throw ConfigurationInputError.invalid("请检查应用名单和网站域名；网站只填写域名，例如 example.com。")
        }
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
