import Foundation
import XCTest
@testable import ComputerHistoryCore

final class ModelBillingAndBudgetTests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cuh-billing-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func testReportedCostPassthroughFromUsagePayload() throws {
        let raw = Data("""
        {
          "choices": [{"message": {"content": "ok"}, "finish_reason": "stop"}],
          "usage": {
            "prompt_tokens": 100,
            "completion_tokens": 50,
            "total_tokens": 150,
            "cost": 0.0125,
            "currency": "USD"
          }
        }
        """.utf8)
        let parsed = try DeepSeekClient.parse(raw).get()
        XCTAssertEqual(parsed.usage?.reportedCost, 0.0125)
        XCTAssertEqual(parsed.usage?.reportedCostCurrency, "USD")

        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let stub = P1StubHTTPServer { _ in
            (200, #"{"choices":[{"message":{"content":"ok"},"finish_reason":"stop"}],"usage":{"prompt_tokens":100,"completion_tokens":50,"total_tokens":150,"cost":0.025,"cost_currency":"USD"}}"#)
        }
        try stub.start()
        defer { stub.stop() }
        let url = URL(string: "http://127.0.0.1:\(stub.port)/v1")!
        let client = DeepSeekClient(
            apiKey: "",
            baseURL: url,
            model: "agg",
            settings: ModelSettings(baseURL: url, model: "agg", requiresAPIKey: false)
        )
        _ = try client.complete(system: "s", user: "u", recordingAt: root, task: "10min")
        let file = try XCTUnwrap(
            FileManager.default.contentsOfDirectory(at: ModelRequest.ledgerDirectory(root: root), includingPropertiesForKeys: nil)
                .first { $0.pathExtension == "json" }
        )
        let record = try ModelRequest.load(url: file)
        XCTAssertEqual(record.costSource, "reported")
        XCTAssertEqual(record.costCurrency, "USD")
        XCTAssertEqual(record.estimatedCost, 0.025)
        XCTAssertTrue(record.costLabel.contains("实报"))
    }

    func testTokenAndRequestLimitsWorkWithoutPricingAndSoftWarningDeduplicates() throws {
        setenv("COMPUTER_HISTORY_NOTIFICATIONS", "0", 1)
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let stub = P1StubHTTPServer { _ in
            (200, #"{"choices":[{"message":{"content":"ok"},"finish_reason":"stop"}],"usage":{"prompt_tokens":80,"completion_tokens":20,"total_tokens":100}}"#)
        }
        try stub.start()
        defer { stub.stop() }
        let url = URL(string: "http://127.0.0.1:\(stub.port)/v1")!
        let settings = ModelSettings(
            baseURL: url,
            model: "no-price",
            requiresAPIKey: false,
            dailyTokenLimit: 120,
            dailyRequestLimit: 2,
            budgetSoftWarningRatio: 0.8
        )
        try settings.validate()
        let client = DeepSeekClient(apiKey: "", baseURL: url, model: "no-price", settings: settings)
        _ = try client.complete(system: "s", user: "u", recordingAt: root, task: "10min")
        // 第一次消耗 100 token（>= 120 * 0.8 = 96），触发软提醒，第二次允许但命中 80% 去重后再拦第三次。
        _ = try client.complete(system: "s", user: "u", recordingAt: root, task: "10min")
        let warning = try XCTUnwrap(BudgetWarningStore.load(root: root))
        XCTAssertTrue(warning.dimensions.contains("daily-tokens"))

        XCTAssertThrowsError(try client.complete(system: "s", user: "u", recordingAt: root, task: "10min")) { error in
            guard case DeepSeekClient.ClientError.budgetExceeded = error else {
                return XCTFail("预期 budgetExceeded，实际为 \(error)")
            }
        }
    }

    func testPreserveReportsAndFallbackModelThrottleModes() throws {
        setenv("COMPUTER_HISTORY_NOTIFICATIONS", "0", 1)
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let stub = P1StubHTTPServer { body in
            let text = body.contains("cheap-fallback") ? "fallback-ok" : "primary-ok"
            return (200, #"{"choices":[{"message":{"content":"\#(text)"},"finish_reason":"stop"}],"usage":{"prompt_tokens":100,"completion_tokens":20,"total_tokens":120}}"#)
        }
        try stub.start()
        defer { stub.stop() }
        let url = URL(string: "http://127.0.0.1:\(stub.port)/v1")!

        let preserve = ModelSettings(
            baseURL: url,
            model: "p",
            requiresAPIKey: false,
            dailyRequestLimit: 1,
            budgetThrottleMode: .preserveReports
        )
        let preserveClient = DeepSeekClient(apiKey: "", baseURL: url, model: "p", settings: preserve)
        _ = try preserveClient.complete(system: "s", user: "u", recordingAt: root, task: "10min")
        XCTAssertThrowsError(try preserveClient.complete(system: "s", user: "u", recordingAt: root, task: "10min"))
        let dailyResult = try preserveClient.complete(system: "s", user: "u", recordingAt: root, task: "daily")
        XCTAssertEqual(dailyResult.text, "primary-ok")

        let fallbackSettings = ModelSettings(
            baseURL: url,
            model: "p",
            requiresAPIKey: false,
            dailyRequestLimit: 1,
            budgetThrottleMode: .fallbackModel,
            fallback: .init(baseURL: url, model: "cheap-fallback", requiresAPIKey: false)
        )
        let fallbackClient = DeepSeekClient(apiKey: "", baseURL: url, model: "p", settings: fallbackSettings)
        let fallbackResult = try fallbackClient.complete(system: "s", user: "u", recordingAt: root, task: "10min")
        XCTAssertEqual(fallbackResult.text, "fallback-ok")
    }

    func testUsageAnalyticsAndPreflightEstimatorAndPresets() throws {
        let now = Date(timeIntervalSince1970: 1_798_444_800)
        let pricing = ModelPricing(currency: "CNY", inputPerMillion: 2, cachedInputPerMillion: 0.5, outputPerMillion: 8)
        let ok = ModelRequest(
            id: "r1", startedAt: now, model: "m", endpoint: "http://127.0.0.1",
            task: "10min", sources: [], status: "success", system: "", input: "",
            usage: .init(promptTokens: 100, completionTokens: 50, totalTokens: 150, reasoningTokens: 20, cachedPromptTokens: 60),
            pricing: pricing, estimatedCost: nil
        )
        let waste1 = ModelRequest(
            id: "r2", startedAt: now.addingTimeInterval(-60), model: "m", endpoint: "http://127.0.0.1",
            task: "daily", sources: [], status: "truncated", system: "", input: "",
            usage: .init(promptTokens: 100, completionTokens: 50, totalTokens: 150, reasoningTokens: 10, cachedPromptTokens: 0),
            pricing: pricing, estimatedCost: nil
        )
        let waste2 = ModelRequest(
            id: "r3", startedAt: now.addingTimeInterval(-120), model: "m", endpoint: "http://127.0.0.1",
            task: "daily", sources: [], status: "failed", system: "", input: "",
            pricing: pricing, estimatedCost: nil, retryOf: "r2"
        )
        let active = ModelSettings(
            baseURL: URL(string: "http://127.0.0.1")!, model: "m", requiresAPIKey: false,
            pricing: pricing, dailyBudget: 5.0
        )
        let analytics = ModelUsageAnalytics.analyze(records: [ok, waste1, waste2], activeBudget: active, now: now)
        XCTAssertEqual(analytics.cacheHitRate ?? 0, 0.3, accuracy: 0.001)
        XCTAssertEqual(analytics.reasoningShare ?? 0, 0.3, accuracy: 0.001)
        XCTAssertEqual(analytics.waste.count, 2)
        XCTAssertEqual(analytics.taskBreakdown.count, 2)
        XCTAssertTrue(analytics.showsUnknownCostBlindSpotWarning)
        XCTAssertEqual(analytics.trend7Days.count, 7)
        XCTAssertEqual(analytics.trend30Days.count, 30)
        XCTAssertFalse(ModelPricingPreset.all.isEmpty)

        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let estimate = SummaryPreflightEstimator.estimateTimeline(root: root, pricing: pricing)
        XCTAssertEqual(estimate.memoryCount, 0)
    }
}
