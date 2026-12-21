import ApplicationServices

/// 为采集器与菜单栏分别配置进程级辅助功能 IPC 消息等待上限，防止目标窗口挂起时阻塞整个进程。
public enum AccessibilityMessaging {
    public enum Client {
        case collector
        case menubar
    }

    public static func configure(for client: Client) throws {
        switch client {
        case .collector: try collector.get()
        case .menubar: try menubar.get()
        }
    }

    private static let collector = configure(seconds: 0.35)
    private static let menubar = configure(seconds: 0.2)

    private static func configure(seconds: Float) -> Result<Void, ConfigurationError> {
        let result = AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), seconds)
        return result == .success ? .success(()) : .failure(ConfigurationError(code: result.rawValue))
    }

    private struct ConfigurationError: Error, CustomStringConvertible {
        let code: Int32
        var description: String { "辅助功能消息超时设置失败（错误码 \(code)）" }
    }
}

/// 单次读取作用域绑定到当前调用线程（非跨线程共享）；
/// 一旦遇到进程通信失败，本轮后续属性读取立即熔断，而普通不支持的属性可安全回退。
final class AccessibilityRead {
    private let isAllowed: () -> Bool
    private(set) var communicationFailed = false

    init(isAllowed: @escaping () -> Bool = { !FrontmostApplication.secureInputState() }) {
        self.isAllowed = isAllowed
    }

    var canRead: Bool { !communicationFailed && isAllowed() }

    func perform(_ operation: () -> AXError) -> AXError {
        guard canRead else { return communicationFailed ? .cannotComplete : .noValue }
        let result = operation()
        if result == .cannotComplete { communicationFailed = true }
        return result
    }
}
