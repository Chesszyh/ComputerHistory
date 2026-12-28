import XCTest
@testable import ComputerHistoryCore

final class OnboardingPresetsTests: XCTestCase {
    private func makeTempRoot() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("onboarding-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func testIsFirstRunReflectsExistingConfigs() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        XCTAssertTrue(OnboardingPresets.isFirstRun(root: root))

        try OnboardingPresets.setLocalOnlyExperience(true, root: root)
        XCTAssertFalse(OnboardingPresets.isFirstRun(root: root))

        let configOnlyRoot = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: configOnlyRoot) }
        XCTAssertTrue(OnboardingPresets.isFirstRun(root: configOnlyRoot))
        let wechat = try XCTUnwrap(OnboardingPresets.defaultExclusionPresets.first { $0.id == "wechat" })
        try OnboardingPresets.applyExclusionPreset(wechat, excluded: true, root: configOnlyRoot)
        XCTAssertFalse(OnboardingPresets.isFirstRun(root: configOnlyRoot))
    }

    func testSetLocalOnlyExperiencePreservesExistingSummarySettings() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        var initial = SummarySettings()
        initial.timelineMode = .fixedTenMinutes
        initial.tenMinutePrompt = "自定义十分钟提示词"
        initial.dailyPrompt = "自定义日报提示词"
        try initial.save(root: root)

        let enabledLevel = try OnboardingPresets.setLocalOnlyExperience(true, root: root)
        XCTAssertEqual(enabledLevel, .localOnly)

        let afterEnable = try SummarySettings.load(root: root)
        XCTAssertEqual(afterEnable.outboundPrivacyLevel, .localOnly)
        XCTAssertEqual(afterEnable.timelineMode, .fixedTenMinutes)
        XCTAssertEqual(afterEnable.tenMinutePrompt, "自定义十分钟提示词")
        XCTAssertEqual(afterEnable.dailyPrompt, "自定义日报提示词")

        let disabledLevel = try OnboardingPresets.setLocalOnlyExperience(false, root: root)
        XCTAssertEqual(disabledLevel, .redactedFull)
        let afterDisable = try SummarySettings.load(root: root)
        XCTAssertEqual(afterDisable.outboundPrivacyLevel, .redactedFull)
        XCTAssertEqual(afterDisable.timelineMode, .fixedTenMinutes)
        XCTAssertEqual(afterDisable.tenMinutePrompt, "自定义十分钟提示词")
    }

    func testApplyExclusionPresetMergesIdempotentlyAndPreservesUnrelatedRules() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let customApp = ObservationPolicy.Rule.application("com.example.custom")
        let customDomain = ObservationPolicy.Rule.domain("internal.example")
        let allowApp = ObservationPolicy.Rule.application("com.apple.dt.Xcode")
        var config = CollectorConfig()
        config.policy.blocklist.append(contentsOf: [customApp, customDomain])
        config.policy.allowlist.append(allowApp)
        try config.jsonData().write(to: CollectorConfig.fileURL(rootDirectory: root), options: .atomic)

        let lark = try XCTUnwrap(OnboardingPresets.defaultExclusionPresets.first { $0.id == "lark" })
        let finance = try XCTUnwrap(OnboardingPresets.defaultExclusionPresets.first { $0.id == "finance" })

        let initialCount = config.policy.blocklist.count
        let afterLarkFirst = try OnboardingPresets.applyExclusionPreset(lark, excluded: true, root: root)
        let afterLarkSecond = try OnboardingPresets.applyExclusionPreset(lark, excluded: true, root: root)
        XCTAssertEqual(afterLarkFirst, initialCount + lark.rules.count)
        XCTAssertEqual(afterLarkSecond, afterLarkFirst)

        try OnboardingPresets.applyExclusionPreset(finance, excluded: true, root: root)
        let loaded = try CollectorConfig.load(rootDirectory: root)
        let selected = OnboardingPresets.selectedPresetIDs(in: loaded)
        XCTAssertTrue(selected.contains("lark"))
        XCTAssertTrue(selected.contains("finance"))
        XCTAssertTrue(loaded.policy.blocklist.contains(customApp))
        XCTAssertTrue(loaded.policy.blocklist.contains(customDomain))
        XCTAssertTrue(loaded.policy.allowlist.contains(allowApp))

        try OnboardingPresets.applyExclusionPreset(lark, excluded: false, root: root)
        let afterRemove = try CollectorConfig.load(rootDirectory: root)
        let selectedAfterRemove = OnboardingPresets.selectedPresetIDs(in: afterRemove)
        XCTAssertFalse(selectedAfterRemove.contains("lark"))
        XCTAssertTrue(selectedAfterRemove.contains("finance"))
        XCTAssertTrue(afterRemove.policy.blocklist.contains(customApp))
        XCTAssertTrue(afterRemove.policy.blocklist.contains(customDomain))
        XCTAssertTrue(afterRemove.policy.allowlist.contains(allowApp))
    }
}
