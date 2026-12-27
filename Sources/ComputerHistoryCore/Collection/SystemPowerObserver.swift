import CoreGraphics
import Foundation
import IOKit
import IOKit.ps
import IOKit.pwr_mgt

/// 监听 macOS IOKit 系统睡眠、完整唤醒通知与合盖状态。
public final class SystemPowerObserver {
    public enum Event: Sendable {
        case willSleep(Date)
        case didWake
    }

    // Swift 不会自动导入 IOMessage.h 中的函数式宏常量。
    private static let canSystemSleep: UInt32 = 0xe0000270
    private static let systemWillSleep: UInt32 = 0xe0000280
    private static let systemHasPoweredOn: UInt32 = 0xe0000300
    private var connection: io_connect_t = 0
    private var notifier: io_object_t = 0
    private var port: IONotificationPortRef?
    private let handler: @Sendable (Event) -> Void

    public init?(queue: DispatchQueue, handler: @escaping @Sendable (Event) -> Void) {
        self.handler = handler
        connection = IORegisterForSystemPower(Unmanaged.passUnretained(self).toOpaque(), &port, { context, _, message, argument in
            guard let context else { return }
            let observer = Unmanaged<SystemPowerObserver>.fromOpaque(context).takeUnretainedValue()
            switch message {
            case SystemPowerObserver.canSystemSleep:
                IOAllowPowerChange(observer.connection, Int(bitPattern: argument))
            case SystemPowerObserver.systemWillSleep:
                observer.handler(.willSleep(Date()))
                IOAllowPowerChange(observer.connection, Int(bitPattern: argument))
            case SystemPowerObserver.systemHasPoweredOn:
                // IOPMrootDomain 在系统完全唤醒时向应用客户端发送该完成消息。
                observer.handler(.didWake)
            default: break
            }
        }, &notifier)
        guard connection != 0, let port else { return nil }
        IONotificationPortSetDispatchQueue(port, queue)
    }

    // 启动恢复的离开时段可能早于电源通知注册时刻，需结合当前显示器活跃与开盖状态核对。
    public static var hasAwakeDisplay: Bool {
        let display = CGMainDisplayID()
        guard display != kCGNullDirectDisplay, CGDisplayIsActive(display) != 0,
              CGDisplayIsAsleep(display) == 0 else { return false }
        return CGDisplayIsBuiltin(display) == 0 || !readLidClosed()
    }

    public static func isOnBatteryPower() -> Bool {
        guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sourceType = IOPSGetProvidingPowerSourceType(snapshot)?.takeRetainedValue() else {
            return false
        }
        return (sourceType as String) == kIOPSBatteryPowerValue
    }

    static func readLidClosed() -> Bool {
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != 0 else { return false }
        defer { IOObjectRelease(root) }
        let property = IORegistryEntryCreateCFProperty(
            root,
            "AppleClamshellState" as CFString,
            kCFAllocatorDefault,
            0
        )
        return (property?.takeRetainedValue() as? Bool) == true
    }

    deinit {
        if notifier != 0 { IODeregisterForSystemPower(&notifier) }
        if connection != 0 { IOServiceClose(connection) }
        if let port { IONotificationPortDestroy(port) }
    }
}
