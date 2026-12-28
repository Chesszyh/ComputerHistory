import Foundation

/// 首启引导中的常用敏感应用或域名排除预设。
public struct OnboardingExclusionPreset: Identifiable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var detail: String
    public var bundleIDs: [String]
    public var domains: [String]

    public init(
        id: String,
        name: String,
        detail: String,
        bundleIDs: [String] = [],
        domains: [String] = []
    ) {
        self.id = id
        self.name = name
        self.detail = detail
        self.bundleIDs = bundleIDs
        self.domains = domains
    }

    public var rules: [ObservationPolicy.Rule] {
        bundleIDs.map(ObservationPolicy.Rule.application) + domains.map(ObservationPolicy.Rule.domain)
    }
}

/// 零配置首启向导的默认预设与安全合并读写辅助。
///
/// 所有操作均在现有配置上增量合并或更新单个字段，避免覆盖老用户已有的规则与提示词。
public enum OnboardingPresets {
    public static let defaultExclusionPresets: [OnboardingExclusionPreset] = [
        OnboardingExclusionPreset(
            id: "wechat",
            name: "微信",
            detail: "com.tencent.xinWeChat",
            bundleIDs: ["com.tencent.xinWeChat"]
        ),
        OnboardingExclusionPreset(
            id: "qq",
            name: "QQ",
            detail: "com.tencent.qq",
            bundleIDs: ["com.tencent.qq"]
        ),
        OnboardingExclusionPreset(
            id: "lark",
            name: "飞书 / Lark",
            detail: "桌面客户端",
            bundleIDs: ["com.electron.lark", "com.bytedance.feishu"]
        ),
        OnboardingExclusionPreset(
            id: "mail",
            name: "邮件",
            detail: "com.apple.mail",
            bundleIDs: ["com.apple.mail"]
        ),
        OnboardingExclusionPreset(
            id: "passwords",
            name: "密码与钥匙串",
            detail: "Passwords / Keychain",
            bundleIDs: ["com.apple.Passwords", "com.apple.keychainaccess"]
        ),
        OnboardingExclusionPreset(
            id: "messages",
            name: "信息",
            detail: "com.apple.MobileSMS",
            bundleIDs: ["com.apple.MobileSMS"]
        ),
        OnboardingExclusionPreset(
            id: "finance",
            name: "银行与支付网页",
            detail: "支付宝与常见银行域名",
            domains: [
                "alipay.com",
                "icbc.com.cn",
                "cmbchina.com",
                "ccb.com",
                "abchina.com",
                "boc.cn",
            ]
        ),
    ]

    /// 仅当数据目录下既无 `config.json` 也无 `summary.json` 时视为首次启动。
    public static func isFirstRun(root: URL) -> Bool {
        let fm = FileManager.default
        return !fm.fileExists(atPath: CollectorConfig.fileURL(rootDirectory: root).path)
            && !fm.fileExists(atPath: root.appendingPathComponent("summary.json").path)
    }

    /// 返回当前屏蔽名单中已完整包含其全部规则的预设 ID 集合。
    public static func selectedPresetIDs(in config: CollectorConfig) -> Set<String> {
        let blocked = Set(config.policy.blocklist)
        return Set(defaultExclusionPresets.compactMap { preset in
            let rules = preset.rules
            guard !rules.isEmpty, rules.allSatisfy(blocked.contains) else { return nil }
            return preset.id
        })
    }

    /// 将单个排除预设增删到 `config.json` 的 `policy.blocklist` 中，保留其余无关规则。
    @discardableResult
    public static func applyExclusionPreset(
        _ preset: OnboardingExclusionPreset,
        excluded: Bool,
        root: URL
    ) throws -> Int {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var config = try CollectorConfig.load(rootDirectory: root)
        let targetRules = preset.rules
        if excluded {
            for rule in targetRules where !config.policy.blocklist.contains(rule) {
                config.policy.blocklist.append(rule)
            }
        } else {
            let removeSet = Set(targetRules)
            config.policy.blocklist.removeAll { removeSet.contains($0) }
        }
        try config.jsonData().write(to: CollectorConfig.fileURL(rootDirectory: root), options: .atomic)
        return config.policy.blocklist.count
    }

    /// 切换“先纯本地体验（无需 API Key）”，仅更新 `outboundPrivacyLevel`，保留其余摘要设置。
    @discardableResult
    public static func setLocalOnlyExperience(
        _ enabled: Bool,
        root: URL
    ) throws -> SummarySettings.OutboundPrivacyLevel {
        var settings = try SummarySettings.load(root: root)
        let level: SummarySettings.OutboundPrivacyLevel = enabled ? .localOnly : .redactedFull
        settings.outboundPrivacyLevel = level
        try settings.save(root: root)
        return level
    }
}
