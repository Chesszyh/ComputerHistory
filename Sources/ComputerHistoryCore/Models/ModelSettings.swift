import Foundation

/// 模型每百万 token 的输入、缓存命中输入与输出单价配置。
public struct ModelPricing: Codable, Sendable, Equatable {
    public var currency: String
    public var inputPerMillion: Double
    public var cachedInputPerMillion: Double
    public var outputPerMillion: Double

    public init(
        currency: String = "CNY",
        inputPerMillion: Double,
        cachedInputPerMillion: Double,
        outputPerMillion: Double
    ) {
        self.currency = currency
        self.inputPerMillion = inputPerMillion
        self.cachedInputPerMillion = cachedInputPerMillion
        self.outputPerMillion = outputPerMillion
    }

    public func estimate(_ usage: DeepSeekClient.Usage) -> Double {
        let cached = min(usage.promptTokens, usage.cachedPromptTokens ?? 0)
        let uncached = Double(usage.promptTokens - cached) * inputPerMillion
        let hit = Double(cached) * cachedInputPerMillion
        let output = Double(usage.completionTokens) * outputPerMillion
        return (uncached + hit + output) / 1_000_000
    }
}

/// 预算或限额触顶时的分级限流策略。
public enum BudgetThrottleMode: String, Codable, CaseIterable, Sendable, Equatable {
    case hardStop = "hard_stop"
    case preserveReports = "preserve_reports"
    case fallbackModel = "fallback_model"

    public var label: String {
        switch self {
        case .hardStop: return "达上限后全部停止"
        case .preserveReports: return "达上限后保留日报与周报"
        case .fallbackModel: return "达上限后自动切换备用模型"
        }
    }
}

/// 已解析的单次任务主备模型调用配置。
public struct ModelSettings: Codable, Sendable {
    public static let defaultOutputTokenBudget = 32768
    public static let defaultTimeoutSeconds: Double = 300
    public static let defaultSoftWarningRatio: Double = 0.8

    public var credentialGroupID: String?
    public var allowInsecureHTTP: Bool?
    public var baseURL: URL
    public var model: String
    public var requiresAPIKey: Bool
    public var reasoningEffort: String?
    public var pricing: ModelPricing?
    public var dailyBudget: Double?
    public var monthlyBudget: Double?
    public var dailyTokenLimit: Int?
    public var dailyRequestLimit: Int?
    public var budgetSoftWarningRatio: Double?
    public var budgetThrottleMode: BudgetThrottleMode?
    public var fallback: FallbackModelSettings?
    public var requestStyle: ChatRequestStyle?
    public var timeoutSeconds: Double?
    public var outputTokenBudget: Int?
    public var contextWindowTokens: Int?
    public var fullInput: Bool?

    public init(
        baseURL: URL,
        model: String,
        requiresAPIKey: Bool = true,
        reasoningEffort: String? = nil,
        pricing: ModelPricing? = nil,
        dailyBudget: Double? = nil,
        monthlyBudget: Double? = nil,
        dailyTokenLimit: Int? = nil,
        dailyRequestLimit: Int? = nil,
        budgetSoftWarningRatio: Double? = nil,
        budgetThrottleMode: BudgetThrottleMode? = nil,
        fallback: FallbackModelSettings? = nil,
        requestStyle: ChatRequestStyle? = nil,
        timeoutSeconds: Double? = nil,
        allowInsecureHTTP: Bool = false,
        outputTokenBudget: Int? = nil,
        contextWindowTokens: Int? = nil,
        fullInput: Bool = false
    ) {
        self.outputTokenBudget = outputTokenBudget
        self.contextWindowTokens = contextWindowTokens
        self.fullInput = fullInput
        self.allowInsecureHTTP = allowInsecureHTTP
        self.baseURL = baseURL
        self.model = model
        self.requiresAPIKey = requiresAPIKey
        self.reasoningEffort = reasoningEffort
        self.pricing = pricing
        self.dailyBudget = dailyBudget
        self.monthlyBudget = monthlyBudget
        self.dailyTokenLimit = dailyTokenLimit
        self.dailyRequestLimit = dailyRequestLimit
        self.budgetSoftWarningRatio = budgetSoftWarningRatio
        self.budgetThrottleMode = budgetThrottleMode
        self.fallback = fallback
        self.requestStyle = requestStyle
        self.timeoutSeconds = timeoutSeconds
    }

    public static func load(root: URL) throws -> ModelSettings? {
        let url = root.appendingPathComponent("model.json")
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        do {
            let data = try Data(contentsOf: url)
            if let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
               object["groups"] != nil {
                return try JSONDecoder().decode(ModelGroups.self, from: data).resolved()
            }
            let value = try JSONDecoder().decode(Self.self, from: data)
            try value.validate()
            return value
        } catch {
            throw SettingsError.invalid("model.json 无效：\(error)。请检查模型地址、必填字段和非负单价。")
        }
    }

    public func save(root: URL) throws {
        try validate()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try encoder.encode(self).write(to: root.appendingPathComponent("model.json"), options: .atomic)
    }

    func validate() throws {
        try ModelTransport.validate(baseURL, allowInsecureHTTP: allowInsecureHTTP == true)
        guard ["http", "https"].contains(baseURL.scheme), baseURL.host != nil, !model.isEmpty else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let numericValues = [
            pricing?.inputPerMillion,
            pricing?.cachedInputPerMillion,
            pricing?.outputPerMillion,
            dailyBudget,
            monthlyBudget,
            fallback?.pricing?.inputPerMillion,
            fallback?.pricing?.cachedInputPerMillion,
            fallback?.pricing?.outputPerMillion,
        ].compactMap { $0 }
        for number in numericValues {
            guard number.isFinite, number >= 0 else { throw CocoaError(.fileReadCorruptFile) }
        }
        for seconds in [timeoutSeconds, fallback?.timeoutSeconds].compactMap({ $0 }) {
            guard seconds.isFinite, seconds >= 1, seconds <= 600 else {
                throw SettingsError.invalid("请求超时应为 1 至 600 秒。")
            }
        }
        for tokens in [outputTokenBudget, fallback?.outputTokenBudget].compactMap({ $0 }) {
            guard tokens > 0 else {
                throw SettingsError.invalid("输出额度应为正整数 token。")
            }
        }
        for window in [contextWindowTokens, fallback?.contextWindowTokens].compactMap({ $0 }) {
            guard window > 0 else {
                throw SettingsError.invalid("上下文窗口应为正整数 token。")
            }
        }
        if let dailyTokenLimit, dailyTokenLimit <= 0 {
            throw SettingsError.invalid("每日 Token 上限应为正整数。")
        }
        if let dailyRequestLimit, dailyRequestLimit <= 0 {
            throw SettingsError.invalid("每日请求次数上限应为正整数。")
        }
        if let ratio = budgetSoftWarningRatio, !(ratio.isFinite && ratio > 0 && ratio <= 1) {
            throw SettingsError.invalid("预算软提醒比例应在 0 到 1 之间。")
        }
        if dailyBudget != nil || monthlyBudget != nil {
            guard let pricing else {
                throw SettingsError.invalid("设置预算前，请为主模型组填写单价。")
            }
            if let fallback, fallback.pricing?.currency != pricing.currency {
                throw SettingsError.fallbackPricing
            }
        }
        if let secondary = fallback {
            try ModelTransport.validate(secondary.baseURL, allowInsecureHTTP: secondary.allowInsecureHTTP == true)
            guard ["http", "https"].contains(secondary.baseURL.scheme),
                  secondary.baseURL.host != nil,
                  !secondary.model.isEmpty else {
                throw CocoaError(.fileReadCorruptFile)
            }
        }
    }

    public enum SettingsError: Error, CustomStringConvertible {
        case invalid(String)
        case fallbackPricing

        public var description: String {
            switch self {
            case .invalid(let message):
                return message
            case .fallbackPricing:
                return "设置预算前，请为备用模型填写与主模型相同币种的单价。"
            }
        }
    }
}

/// `/chat/completions` 的输出额度与采样温度参数风格。
public enum ChatRequestStyle: String, Codable, CaseIterable, Sendable {
    case standard
    case reasoning

    public var label: String {
        self == .standard ? "常规参数" : "推理参数"
    }
}

/// 主模型请求失败时仅对单次请求生效的备用模型配置。
public struct FallbackModelSettings: Codable, Sendable {
    public var credentialGroupID: String?
    public var allowInsecureHTTP: Bool?
    public var baseURL: URL
    public var model: String
    public var reasoningEffort: String?
    public var pricing: ModelPricing?
    public var requiresAPIKey: Bool?
    public var requestStyle: ChatRequestStyle?
    public var timeoutSeconds: Double?
    public var outputTokenBudget: Int?
    public var contextWindowTokens: Int?
    public var fullInput: Bool?

    public init(
        baseURL: URL,
        model: String,
        reasoningEffort: String? = nil,
        pricing: ModelPricing? = nil,
        requiresAPIKey: Bool = true,
        requestStyle: ChatRequestStyle? = nil,
        timeoutSeconds: Double? = nil,
        allowInsecureHTTP: Bool = false,
        outputTokenBudget: Int? = nil,
        contextWindowTokens: Int? = nil,
        fullInput: Bool = false
    ) {
        self.outputTokenBudget = outputTokenBudget
        self.contextWindowTokens = contextWindowTokens
        self.fullInput = fullInput
        self.allowInsecureHTTP = allowInsecureHTTP
        self.baseURL = baseURL
        self.model = model
        self.reasoningEffort = reasoningEffort
        self.pricing = pricing
        self.requiresAPIKey = requiresAPIKey
        self.requestStyle = requestStyle
        self.timeoutSeconds = timeoutSeconds
    }
}
