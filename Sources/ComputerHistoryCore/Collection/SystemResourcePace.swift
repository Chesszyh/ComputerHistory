import Foundation

/// 系统热状态分级（映射自 `ProcessInfo.ThermalState`）。
public enum ThermalLevel: Int, Comparable, Sendable {
    case nominal = 0
    case fair = 1
    case serious = 2
    case critical = 3

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public init(_ state: ProcessInfo.ThermalState) {
        switch state {
        case .nominal: self = .nominal
        case .fair: self = .fair
        case .serious: self = .serious
        case .critical: self = .critical
        @unknown default: self = .nominal
        }
    }

    public var label: String {
        switch self {
        case .nominal: return "正常"
        case .fair: return "轻度升温"
        case .serious: return "严重升温"
        case .critical: return "过热降频"
        }
    }
}

/// 采集器与监督进程共用的供电、低电量与热状态快照。
public struct SystemResourceState: Sendable, Equatable {
    public var onBattery: Bool
    public var lowPowerMode: Bool
    public var thermalLevel: ThermalLevel

    public init(onBattery: Bool = false, lowPowerMode: Bool = false, thermalLevel: ThermalLevel = .nominal) {
        self.onBattery = onBattery
        self.lowPowerMode = lowPowerMode
        self.thermalLevel = thermalLevel
    }

    public static func current() -> Self {
        Self(
            onBattery: SystemPowerObserver.isOnBatteryPower(),
            lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled,
            thermalLevel: ThermalLevel(ProcessInfo.processInfo.thermalState)
        )
    }

    public var summary: String {
        "battery=\(onBattery) lowPower=\(lowPowerMode) thermal=\(thermalLevel.label)"
    }
}

/// 根据供电和散热状态计算的采样节奏；仅调低周期轮询与后台负载，不影响交互事件。
public struct SamplingPace: Sendable, Equatable {
    public var frontmostPollInterval: TimeInterval
    public var windowTextInterval: TimeInterval
    public var deferBackgroundWork: Bool

    public init(
        frontmostPollInterval: TimeInterval,
        windowTextInterval: TimeInterval,
        deferBackgroundWork: Bool
    ) {
        self.frontmostPollInterval = frontmostPollInterval
        self.windowTextInterval = windowTextInterval
        self.deferBackgroundWork = deferBackgroundWork
    }

    public static func forState(_ state: SystemResourceState) -> Self {
        if state.lowPowerMode || state.thermalLevel >= .serious {
            return Self(frontmostPollInterval: 4.0, windowTextInterval: 90.0, deferBackgroundWork: true)
        }
        if state.onBattery {
            return Self(frontmostPollInterval: 2.0, windowTextInterval: 60.0, deferBackgroundWork: false)
        }
        return Self(frontmostPollInterval: 1.0, windowTextInterval: 30.0, deferBackgroundWork: false)
    }

    public static func current() -> Self {
        forState(.current())
    }
}
