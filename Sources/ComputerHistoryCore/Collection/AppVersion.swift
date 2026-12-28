import Foundation

/// 运行时版本与构建信息，优先读取应用包 `Info.plist`，缺失时回退至与仓库 `VERSION` 校验同步的默认值。
public enum AppVersion {
    public struct Metadata: Sendable, Equatable {
        public let version: String
        public let buildNumber: String?
        public let gitCommit: String?

        public init(version: String, buildNumber: String? = nil, gitCommit: String? = nil) {
            self.version = version
            self.buildNumber = buildNumber
            self.gitCommit = gitCommit
        }
    }

    /// 供未封装 `.app` 的独立命令行构建使用；与仓库根目录 `VERSION` 的一致性由测试门禁校验。
    public static let fallbackVersion = "0.9.0"

    private static let cachedMetadata: Metadata = loadMetadata()

    public static var current: Metadata { cachedMetadata }
    public static var version: String { cachedMetadata.version }
    public static var buildNumber: String? { cachedMetadata.buildNumber }
    public static var gitCommit: String? { cachedMetadata.gitCommit }

    public static var shortDisplay: String {
        "v\(version)"
    }

    public static var compactDisplay: String {
        guard let commit = gitCommit else { return shortDisplay }
        return "\(shortDisplay) (\(commit))"
    }

    public static var detailDisplay: String {
        var details: [String] = []
        if let build = buildNumber {
            details.append("build \(build)")
        }
        if let commit = gitCommit {
            details.append(commit)
        }
        guard !details.isEmpty else { return version }
        return "\(version) (\(details.joined(separator: ", ")))"
    }

    public static var cliDescription: String {
        "computer-history \(detailDisplay)"
    }

    public static var diagnosticDescription: String {
        detailDisplay
    }

    public static func metadata(from infoDictionary: [String: Any]?) -> Metadata {
        let rawVersion = nonEmptyString(infoDictionary?["CFBundleShortVersionString"])
        let rawBuild = nonEmptyString(infoDictionary?["CFBundleVersion"])
        let rawCommit = nonEmptyString(infoDictionary?["CUHGitCommit"])
        return Metadata(
            version: rawVersion ?? fallbackVersion,
            buildNumber: rawBuild,
            gitCommit: rawCommit
        )
    }

    private static func loadMetadata() -> Metadata {
        if let info = Bundle.main.infoDictionary,
           nonEmptyString(info["CFBundleShortVersionString"]) != nil {
            return metadata(from: info)
        }
        // 位于 `ComputerHistory.app/Contents/MacOS/` 内的命令行程序无法通过 Bundle.main 自动命中父级 Info.plist。
        if let executable = Bundle.main.executableURL?.resolvingSymlinksInPath() {
            let macOSDir = executable.deletingLastPathComponent()
            let contentsDir = macOSDir.deletingLastPathComponent()
            if macOSDir.lastPathComponent == "MacOS", contentsDir.lastPathComponent == "Contents" {
                let plistURL = contentsDir.appendingPathComponent("Info.plist")
                if let dict = NSDictionary(contentsOf: plistURL) as? [String: Any] {
                    return metadata(from: dict)
                }
            }
        }
        return Metadata(version: fallbackVersion)
    }

    private static func nonEmptyString(_ value: Any?) -> String? {
        guard let text = value as? String else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
