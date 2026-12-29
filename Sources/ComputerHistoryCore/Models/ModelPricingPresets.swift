import Foundation

/// 常见模型的参考单价预设（每百万 token）；允许用户在界面一键填入后继续修改。
public struct ModelPricingPreset: Identifiable, Sendable, Equatable {
    public static let snapshotDate = "2026-12"

    public let id: String
    public let name: String
    public let pricing: ModelPricing

    public static let all: [ModelPricingPreset] = [
        .init(
            id: "deepseek-chat",
            name: "DeepSeek Chat（CNY）",
            pricing: .init(currency: "CNY", inputPerMillion: 2.0, cachedInputPerMillion: 0.5, outputPerMillion: 8.0)
        ),
        .init(
            id: "deepseek-reasoner",
            name: "DeepSeek Reasoner（CNY）",
            pricing: .init(currency: "CNY", inputPerMillion: 4.0, cachedInputPerMillion: 1.0, outputPerMillion: 16.0)
        ),
        .init(
            id: "gpt-4o-mini",
            name: "GPT-4o mini（USD）",
            pricing: .init(currency: "USD", inputPerMillion: 0.15, cachedInputPerMillion: 0.075, outputPerMillion: 0.6)
        ),
        .init(
            id: "gpt-5",
            name: "GPT-5（USD）",
            pricing: .init(currency: "USD", inputPerMillion: 1.25, cachedInputPerMillion: 0.125, outputPerMillion: 10.0)
        ),
        .init(
            id: "claude-sonnet",
            name: "Claude Sonnet（USD）",
            pricing: .init(currency: "USD", inputPerMillion: 3.0, cachedInputPerMillion: 0.3, outputPerMillion: 15.0)
        ),
        .init(
            id: "qwen-plus",
            name: "Qwen Plus（CNY）",
            pricing: .init(currency: "CNY", inputPerMillion: 0.8, cachedInputPerMillion: 0.16, outputPerMillion: 2.0)
        ),
        .init(
            id: "local-free",
            name: "本机免费模型（CNY 0）",
            pricing: .init(currency: "CNY", inputPerMillion: 0, cachedInputPerMillion: 0, outputPerMillion: 0)
        ),
    ]
}

/// 预算软提醒每日去重持久化（`budget-warning.json`）。
public struct BudgetWarningState: Codable, Sendable, Equatable {
    public var day: String
    public var dimensions: Set<String>
    public var lastMessage: String
    public var updatedAt: Date
}

enum BudgetWarningStore {
    static func fileURL(root: URL) -> URL {
        root.appendingPathComponent("budget-warning.json")
    }

    static func load(root: URL) -> BudgetWarningState? {
        guard let data = try? Data(contentsOf: fileURL(root: root)) else { return nil }
        return try? EventStreamJSON.makeDecoder(acceptingLegacyNumericDates: true)
            .decode(BudgetWarningState.self, from: data)
    }

    static func notifyIfNeeded(root: URL, day: String, dimension: String, message: String, now: Date = Date()) {
        var state = load(root: root)
        if state?.day != day {
            state = BudgetWarningState(day: day, dimensions: [], lastMessage: message, updatedAt: now)
        }
        guard var current = state, !current.dimensions.contains(dimension) else { return }
        current.dimensions.insert(dimension)
        current.lastMessage = message
        current.updatedAt = now
        try? EventStreamJSON.makeEncoder().encode(current).write(to: fileURL(root: root), options: .atomic)

        if ProcessInfo.processInfo.environment["COMPUTER_HISTORY_NOTIFICATIONS"] != "0" {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            let escaped = message.replacingOccurrences(of: "\"", with: "'")
            process.arguments = ["-e", "display notification \"\(escaped)\" with title \"计算机历史 · 预算提醒\""]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try? SupervisedLifetime.startHelper(process)
        }
    }
}

/// 金额预算、每日 Token 上限与请求次数上限检查器（支持软提醒去重与分级限流）。
struct SpendingLimit: Sendable {
    let currency: String?
    let daily: Double?
    let monthly: Double?
    let dailyTokens: Int?
    let dailyRequests: Int?
    let softWarningRatio: Double
    let throttleMode: BudgetThrottleMode

    init?(settings: ModelSettings?) {
        guard let settings else { return nil }
        let hasMoneyLimit = settings.pricing != nil && (settings.dailyBudget != nil || settings.monthlyBudget != nil)
        let hasCountLimit = settings.dailyTokenLimit != nil || settings.dailyRequestLimit != nil
        guard hasMoneyLimit || hasCountLimit else { return nil }
        currency = settings.pricing?.currency
        daily = hasMoneyLimit ? settings.dailyBudget : nil
        monthly = hasMoneyLimit ? settings.monthlyBudget : nil
        dailyTokens = settings.dailyTokenLimit
        dailyRequests = settings.dailyRequestLimit
        softWarningRatio = settings.budgetSoftWarningRatio ?? ModelSettings.defaultSoftWarningRatio
        throttleMode = settings.budgetThrottleMode ?? .hardStop
    }

    func asHardStop() -> SpendingLimit {
        SpendingLimit(
            currency: currency,
            daily: daily,
            monthly: monthly,
            dailyTokens: dailyTokens,
            dailyRequests: dailyRequests,
            softWarningRatio: softWarningRatio,
            throttleMode: .hardStop
        )
    }

    private init(
        currency: String?,
        daily: Double?,
        monthly: Double?,
        dailyTokens: Int?,
        dailyRequests: Int?,
        softWarningRatio: Double,
        throttleMode: BudgetThrottleMode
    ) {
        self.currency = currency
        self.daily = daily
        self.monthly = monthly
        self.dailyTokens = dailyTokens
        self.dailyRequests = dailyRequests
        self.softWarningRatio = softWarningRatio
        self.throttleMode = throttleMode
    }

    func checkLocked(root: URL, at started: Date, task: String, fallbackOf: String?, hasFallback: Bool) throws {
        let snapshot = try ModelBudgetIndex.snapshotLocked(root: root, currency: currency, at: started)
        let dayKey = DateFormatting.day(started)
        try checkMoney(
            root: root, dayKey: dayKey, snapshot: snapshot, task: task, fallbackOf: fallbackOf, hasFallback: hasFallback
        )
        try checkCounts(
            root: root, dayKey: dayKey, snapshot: snapshot, task: task, fallbackOf: fallbackOf, hasFallback: hasFallback
        )
    }

    private func checkMoney(
        root: URL,
        dayKey: String,
        snapshot: ModelBudgetIndex.Snapshot,
        task: String,
        fallbackOf: String?,
        hasFallback: Bool
    ) throws {
        guard let currency else { return }
        if (daily != nil && snapshot.dailyIncomparable) || (monthly != nil && snapshot.monthlyIncomparable) {
            try handleExceeded("存在无法折算为\(currency)的异币种费用，预算余量未知",
                task: task, fallbackOf: fallbackOf, hasFallback: hasFallback)
        }
        if let daily {
            if snapshot.dailyCost >= daily {
                try handleExceeded("已达到今日总结预算（\(currency) \(daily)）", task: task, fallbackOf: fallbackOf, hasFallback: hasFallback)
            } else if daily > 0, snapshot.dailyCost >= daily * softWarningRatio {
                BudgetWarningStore.notifyIfNeeded(
                    root: root,
                    day: dayKey,
                    dimension: "daily-cost",
                    message: "今日总结花费已达 \(currency) \(String(format: "%.4f", snapshot.dailyCost))（超过预算 \(Int(softWarningRatio * 100))%）。"
                )
            }
        }
        if let monthly {
            if snapshot.monthlyCost >= monthly {
                try handleExceeded("已达到本月总结预算（\(currency) \(monthly)）", task: task, fallbackOf: fallbackOf, hasFallback: hasFallback)
            } else if monthly > 0, snapshot.monthlyCost >= monthly * softWarningRatio {
                BudgetWarningStore.notifyIfNeeded(
                    root: root,
                    day: dayKey,
                    dimension: "monthly-cost",
                    message: "本月总结花费已达 \(currency) \(String(format: "%.4f", snapshot.monthlyCost))（超过预算 \(Int(softWarningRatio * 100))%）。"
                )
            }
        }
    }

    private func checkCounts(
        root: URL,
        dayKey: String,
        snapshot: ModelBudgetIndex.Snapshot,
        task: String,
        fallbackOf: String?,
        hasFallback: Bool
    ) throws {
        if let dailyTokens {
            if snapshot.dailyTokens >= dailyTokens {
                try handleExceeded("已达到今日 Token 上限（\(dailyTokens)）", task: task, fallbackOf: fallbackOf, hasFallback: hasFallback)
            } else if Double(snapshot.dailyTokens) >= Double(dailyTokens) * softWarningRatio {
                BudgetWarningStore.notifyIfNeeded(
                    root: root,
                    day: dayKey,
                    dimension: "daily-tokens",
                    message: "今日已消耗 \(snapshot.dailyTokens) token（超过上限 \(Int(softWarningRatio * 100))%）。"
                )
            }
        }
        if let dailyRequests {
            if snapshot.dailyRequests >= dailyRequests {
                try handleExceeded("已达到今日请求次数上限（\(dailyRequests) 次）", task: task, fallbackOf: fallbackOf, hasFallback: hasFallback)
            } else if Double(snapshot.dailyRequests) >= Double(dailyRequests) * softWarningRatio {
                BudgetWarningStore.notifyIfNeeded(
                    root: root,
                    day: dayKey,
                    dimension: "daily-requests",
                    message: "今日已发送 \(snapshot.dailyRequests) 次请求（超过上限 \(Int(softWarningRatio * 100))%）。"
                )
            }
        }
    }

    private func handleExceeded(_ message: String, task: String, fallbackOf: String?, hasFallback: Bool) throws {
        switch throttleMode {
        case .hardStop:
            throw DeepSeekClient.ClientError.budgetExceeded(message)
        case .preserveReports:
            if task == "daily" || task == "weekly" { return }
            throw DeepSeekClient.ClientError.budgetExceeded(message)
        case .fallbackModel:
            _ = (fallbackOf, hasFallback)
            throw DeepSeekClient.ClientError.budgetExceeded(message)
        }
    }
}
