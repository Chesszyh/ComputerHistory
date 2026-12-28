import Foundation

/// 用量面板与预算设置的纯函数统计分析引擎。
public struct ModelUsageAnalytics: Sendable, Equatable {
    public struct TaskBreakdown: Identifiable, Sendable, Equatable {
        public let id: String
        public let label: String
        public let count: Int
        public let totalTokens: Int
        public let costs: [String: Double]
    }

    public struct WasteSummary: Sendable, Equatable {
        public let count: Int
        public let totalTokens: Int
        public let costs: [String: Double]
    }

    public struct DailyTrendPoint: Identifiable, Sendable, Equatable {
        public let id: String
        public let day: String
        public let count: Int
        public let totalTokens: Int
        public let costs: [String: Double]
    }

    public struct BudgetStatus: Sendable, Equatable {
        public let currency: String?
        public let dailySpent: Double
        public let dailyBudget: Double?
        public let monthlySpent: Double
        public let monthlyBudget: Double?
        public let dailyTokens: Int
        public let dailyTokenLimit: Int?
        public let dailyRequests: Int
        public let dailyRequestLimit: Int?

        public var hasAnyLimit: Bool {
            dailyBudget != nil || monthlyBudget != nil || dailyTokenLimit != nil || dailyRequestLimit != nil
        }
    }

    public let requestCount: Int
    public let costs: [String: Double]
    public let reportedCostCount: Int
    public let estimatedCostCount: Int
    public let unknownCostCount: Int
    public let consecutiveUnknownCostCount: Int
    public let promptTokens: Int
    public let cachedPromptTokens: Int
    public let completionTokens: Int
    public let reasoningTokens: Int
    public let taskBreakdown: [TaskBreakdown]
    public let waste: WasteSummary
    public let trend7Days: [DailyTrendPoint]
    public let trend30Days: [DailyTrendPoint]
    public let averageDailyCostLast7Days: [String: Double]
    public let budgetStatus: BudgetStatus?
    public let showsUnknownCostBlindSpotWarning: Bool

    public var cacheHitRate: Double? {
        guard promptTokens > 0 else { return nil }
        return min(1, Double(cachedPromptTokens) / Double(promptTokens))
    }

    public var reasoningShare: Double? {
        guard completionTokens > 0 else { return nil }
        return min(1, Double(reasoningTokens) / Double(completionTokens))
    }

    public static func analyze(
        records: [ModelRequest],
        allRecords: [ModelRequest]? = nil,
        activeBudget: ModelSettings? = nil,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> ModelUsageAnalytics {
        var costs: [String: Double] = [:]
        var reportedCount = 0
        var estimatedCount = 0
        var unknownCount = 0
        var promptSum = 0
        var cachedSum = 0
        var completionSum = 0
        var reasoningSum = 0

        var taskBuckets: [String: (count: Int, tokens: Int, costs: [String: Double])] = [:]
        var wasteCount = 0
        var wasteTokens = 0
        var wasteCosts: [String: Double] = [:]

        for record in records {
            let currency = record.costCurrency ?? record.pricing?.currency
            if let cost = record.estimatedCost, let currency, !currency.isEmpty {
                costs[currency, default: 0] += cost
                if record.costSource == "reported" {
                    reportedCount += 1
                } else {
                    estimatedCount += 1
                }
            } else {
                unknownCount += 1
            }

            let tokens = record.usage?.totalTokens ?? 0
            promptSum += record.usage?.promptTokens ?? 0
            cachedSum += min(record.usage?.promptTokens ?? 0, record.usage?.cachedPromptTokens ?? 0)
            completionSum += record.usage?.completionTokens ?? 0
            reasoningSum += record.usage?.reasoningTokens ?? 0

            var bucket = taskBuckets[record.task] ?? (0, 0, [:])
            bucket.count += 1
            bucket.tokens += tokens
            if let cost = record.estimatedCost, let currency, !currency.isEmpty {
                bucket.costs[currency, default: 0] += cost
            }
            taskBuckets[record.task] = bucket

            let isWaste = record.retryOf != nil
                || record.fallbackOf != nil
                || ["truncated", "invalid", "empty", "failed"].contains(record.status)
            if isWaste {
                wasteCount += 1
                wasteTokens += tokens
                if let cost = record.estimatedCost, let currency, !currency.isEmpty {
                    wasteCosts[currency, default: 0] += cost
                }
            }
        }

        let breakdown = taskBuckets.map { key, value in
            TaskBreakdown(
                id: key,
                label: ModelRequest.label(forTask: key),
                count: value.count,
                totalTokens: value.tokens,
                costs: value.costs
            )
        }
        .sorted { $0.totalTokens > $1.totalTokens }

        let universe = allRecords ?? records
        let trend7 = buildTrend(records: universe, days: 7, now: now, calendar: calendar)
        let trend30 = buildTrend(records: universe, days: 30, now: now, calendar: calendar)
        let avg7 = averageCosts(from: trend7)

        var consecutiveUnknown = 0
        for record in universe.filter({ $0.status != "running" }).sorted(by: { $0.startedAt > $1.startedAt }) {
            if record.estimatedCost == nil {
                consecutiveUnknown += 1
            } else {
                break
            }
        }

        let budgetStatus = computeBudgetStatus(
            universe: universe,
            settings: activeBudget,
            now: now,
            calendar: calendar
        )
        let hasMoneyLimit = activeBudget?.dailyBudget != nil || activeBudget?.monthlyBudget != nil
        let blindSpot = hasMoneyLimit && consecutiveUnknown >= 3

        return ModelUsageAnalytics(
            requestCount: records.count,
            costs: costs,
            reportedCostCount: reportedCount,
            estimatedCostCount: estimatedCount,
            unknownCostCount: unknownCount,
            consecutiveUnknownCostCount: consecutiveUnknown,
            promptTokens: promptSum,
            cachedPromptTokens: cachedSum,
            completionTokens: completionSum,
            reasoningTokens: reasoningSum,
            taskBreakdown: breakdown,
            waste: WasteSummary(count: wasteCount, totalTokens: wasteTokens, costs: wasteCosts),
            trend7Days: trend7,
            trend30Days: trend30,
            averageDailyCostLast7Days: avg7,
            budgetStatus: budgetStatus,
            showsUnknownCostBlindSpotWarning: blindSpot
        )
    }

    private static func buildTrend(
        records: [ModelRequest],
        days: Int,
        now: Date,
        calendar: Calendar
    ) -> [DailyTrendPoint] {
        let todayStart = calendar.startOfDay(for: now)
        var dayMap: [String: (count: Int, tokens: Int, costs: [String: Double])] = [:]
        var orderedDays: [String] = []
        for offset in stride(from: days - 1, through: 0, by: -1) {
            let date = calendar.date(byAdding: .day, value: -offset, to: todayStart) ?? todayStart
            let label = DateFormatting.day(date, timeZone: calendar.timeZone)
            orderedDays.append(label)
            dayMap[label] = (0, 0, [:])
        }
        for record in records {
            let label = DateFormatting.day(record.startedAt, timeZone: calendar.timeZone)
            guard var entry = dayMap[label] else { continue }
            entry.count += 1
            entry.tokens += record.usage?.totalTokens ?? 0
            if let cost = record.estimatedCost, let currency = record.costCurrency ?? record.pricing?.currency {
                entry.costs[currency, default: 0] += cost
            }
            dayMap[label] = entry
        }
        return orderedDays.map { label in
            let entry = dayMap[label] ?? (0, 0, [:])
            return DailyTrendPoint(
                id: label,
                day: label,
                count: entry.count,
                totalTokens: entry.tokens,
                costs: entry.costs
            )
        }
    }

    private static func averageCosts(from points: [DailyTrendPoint]) -> [String: Double] {
        let activeDays = max(1, points.filter { $0.count > 0 }.count)
        var sums: [String: Double] = [:]
        for point in points {
            for (currency, amount) in point.costs {
                sums[currency, default: 0] += amount
            }
        }
        return sums.mapValues { $0 / Double(activeDays) }
    }

    private static func computeBudgetStatus(
        universe: [ModelRequest],
        settings: ModelSettings?,
        now: Date,
        calendar: Calendar
    ) -> BudgetStatus? {
        guard let settings else { return nil }
        let day = calendar.dateInterval(of: .day, for: now)
        let month = calendar.dateInterval(of: .month, for: now)
        let currency = settings.pricing?.currency

        var dailySpent = 0.0
        var monthlySpent = 0.0
        var dailyTokens = 0
        var dailyRequests = 0
        for record in universe {
            let inDay = day.map { record.startedAt >= $0.start && record.startedAt < $0.end } ?? false
            let inMonth = month.map { record.startedAt >= $0.start && record.startedAt < $0.end } ?? false
            if inDay {
                dailyRequests += 1
                dailyTokens += record.usage?.totalTokens ?? 0
            }
            if let currency,
               (record.costCurrency ?? record.pricing?.currency) == currency,
               let cost = record.estimatedCost {
                if inDay { dailySpent += cost }
                if inMonth { monthlySpent += cost }
            }
        }
        let status = BudgetStatus(
            currency: currency,
            dailySpent: dailySpent,
            dailyBudget: settings.dailyBudget,
            monthlySpent: monthlySpent,
            monthlyBudget: settings.monthlyBudget,
            dailyTokens: dailyTokens,
            dailyTokenLimit: settings.dailyTokenLimit,
            dailyRequests: dailyRequests,
            dailyRequestLimit: settings.dailyRequestLimit
        )
        return status.hasAnyLimit ? status : nil
    }
}
