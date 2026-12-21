import AppKit
import ApplicationServices

/// 按需向 Chromium 与 Electron 应用请求激活文档级辅助功能树。
public struct AccessibilityActivation {
    private static let chromiumBundleIDs: Set<String> = [
        "com.google.Chrome", "org.chromium.Chromium", "com.microsoft.edgemac",
        "com.brave.Browser", "company.thebrowser.Browser", "com.vivaldi.Vivaldi",
        "com.operasoftware.Opera"
    ]
    private static let chromiumFrameworks = [
        "Google Chrome Framework.framework", "Chromium Framework.framework",
        "Chromium Embedded Framework.framework"
    ]
    private static let chromiumCrashpadHandlers = ["chrome_crashpad_handler", "browser_crashpad_handler"]

    static func activationAttribute(bundleIdentifier: String?, bundleURL: URL?) -> String? {
        let fileManager = FileManager.default
        let frameworksPath = bundleURL?.appendingPathComponent("Contents/Frameworks", isDirectory: true).path
        func containsDirectory(_ name: String) -> Bool {
            guard let frameworksPath else { return false }
            var isDirectory: ObjCBool = false
            return fileManager.fileExists(atPath: "\(frameworksPath)/\(name)", isDirectory: &isDirectory)
                && isDirectory.boolValue
        }

        if containsDirectory("FlutterMacOS.framework") { return nil }
        if containsDirectory("Electron Framework.framework") { return "AXManualAccessibility" }
        if bundleIdentifier.map(chromiumBundleIDs.contains) == true
            || chromiumFrameworks.contains(where: containsDirectory) {
            return "AXEnhancedUserInterface"
        }
        guard let frameworksPath, let entries = try? fileManager.contentsOfDirectory(atPath: frameworksPath) else {
            return nil
        }
        // Chromium 应用包也可能带有渲染辅助进程，因此优先检查 Crashpad 崩溃处理程序以区分 Electron。
        for name in entries where name.hasSuffix(".framework") {
            let frameworkPath = "\(frameworksPath)/\(name)"
            for handler in chromiumCrashpadHandlers {
                if fileManager.fileExists(atPath: "\(frameworkPath)/Helpers/\(handler)")
                    || fileManager.fileExists(atPath: "\(frameworkPath)/Versions/Current/Helpers/\(handler)") {
                    return "AXEnhancedUserInterface"
                }
            }
        }
        return entries.contains { $0.hasSuffix("Helper (Renderer).app") && containsDirectory($0) }
            ? "AXManualAccessibility" : nil
    }

    private struct Connection {
        var launchedAt: Date?
        var checkedAt: Date
        var ready: Bool
    }
    private var connections: [Int32: Connection] = [:]
    public init() {}

    mutating func prepare(pid: Int32, launchedAt: Date?, now: Date,
                          activate: () -> Bool) {
        if let existing = connections[pid], existing.launchedAt == launchedAt,
           now.timeIntervalSince(existing.checkedAt) < (existing.ready ? 30 : 1) { return }
        let ready = activate()
        connections[pid] = Connection(launchedAt: launchedAt, checkedAt: now, ready: ready)
    }

    public mutating func prepare(pid: Int32, now: Date = Date()) {
        prepare(pid: pid, now: now, access: .init())
    }

    mutating func prepare(pid: Int32, now: Date, access: AccessibilityRead) {
        let running = NSRunningApplication(processIdentifier: pid)
        prepare(pid: pid, launchedAt: running?.launchDate, now: now) {
            guard let attribute = Self.activationAttribute(bundleIdentifier: running?.bundleIdentifier,
                                                           bundleURL: running?.bundleURL) else { return true }
            let app = AXUIElementCreateApplication(pid)
            let role = AXTreeReader.copyString(app, kAXRoleAttribute, access: access)
            // Chrome 在调度激活后可能对该属性返回不支持；由于全文档模式有两秒防抖，请求需保持间隔。
            if AXTreeReader.copyBool(app, attribute, access: access) != true {
                _ = access.perform { AXUIElementSetAttributeValue(app, attribute as CFString, kCFBooleanTrue) }
            }
            return role != nil && access.canRead
        }
        connections = connections.filter { NSRunningApplication(processIdentifier: $0.key) != nil }
    }
}
