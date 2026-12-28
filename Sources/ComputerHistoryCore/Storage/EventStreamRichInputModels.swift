import Foundation

/// 数位板笔触、压感、倾斜与接近/离开事件载荷。
///
/// 所有可选字段在为 `nil` 时从 JSONL 中省略，避免污染历史格式或膨胀文件体积。
public struct EventStreamTabletInteraction: Codable, Sendable, Equatable {
    /// 阶段：`proximity_enter`、`proximity_leave`、`pointer`、`stroke`、`gesture`。
    public var phase: String
    /// 指针类型：`pen`、`cursor`、`eraser`、`unknown`。
    public var pointerType: String?
    /// 语义手势类型：`tap`、`press_stroke`、`tilt_stroke`、`eraser_stroke`。
    public var gestureKind: String?
    /// 归一化压感（保留 3 位小数，通常位于 `0.0...1.0`）。
    public var pressure: Double?
    /// 横向倾斜角（归一化值，保留 3 位小数）。
    public var tiltX: Double?
    /// 纵向倾斜角（归一化值，保留 3 位小数）。
    public var tiltY: Double?
    /// 笔身旋转角（度，保留 3 位小数）。
    public var rotation: Double?
    /// 笔侧键或接触按键位掩码。
    public var buttons: Int?
    /// 数位板设备标识。
    public var deviceID: Int?
    /// 命中控件快照（写入前经过观测策略与脱敏处理）。
    public var target: EventStreamAXElement?

    public init(
        phase: String,
        pointerType: String? = nil,
        gestureKind: String? = nil,
        pressure: Double? = nil,
        tiltX: Double? = nil,
        tiltY: Double? = nil,
        rotation: Double? = nil,
        buttons: Int? = nil,
        deviceID: Int? = nil,
        target: EventStreamAXElement? = nil
    ) {
        self.phase = phase
        self.pointerType = pointerType
        self.gestureKind = gestureKind
        self.pressure = pressure
        self.tiltX = tiltX
        self.tiltY = tiltY
        self.rotation = rotation
        self.buttons = buttons
        self.deviceID = deviceID
        self.target = target
    }
}

/// 有界高频键鼠动力学统计。
///
/// 只记录按键间隔分布、拖拽位移/速度与滚动速度，不保存原始键码、字符或连续坐标轨迹。
public struct EventStreamInputDynamics: Codable, Sendable, Equatable {
    /// 统计窗口内的按键间隔样本数。
    public var sampleCount: Int?
    /// 按键间隔中位数（毫秒）。
    public var interKeyMedianMs: Int?
    /// 按键间隔第 95 百分位（毫秒）。
    public var interKeyP95Ms: Int?
    /// 拖拽累计路径距离（点，保留 2 位小数）。
    public var dragDistancePoints: Double?
    /// 拖拽持续时长（毫秒）。
    public var dragDurationMs: Int?
    /// 拖拽峰值速度（点/秒，保留 2 位小数）。
    public var dragPeakVelocityPtsPerSec: Double?
    /// 滚动水平增量（保留 2 位小数）。
    public var scrollDeltaX: Double?
    /// 滚动垂直增量（保留 2 位小数）。
    public var scrollDeltaY: Double?
    /// 滚动合速度（点/秒，保留 2 位小数）。
    public var scrollSpeedPtsPerSec: Double?

    public init(
        sampleCount: Int? = nil,
        interKeyMedianMs: Int? = nil,
        interKeyP95Ms: Int? = nil,
        dragDistancePoints: Double? = nil,
        dragDurationMs: Int? = nil,
        dragPeakVelocityPtsPerSec: Double? = nil,
        scrollDeltaX: Double? = nil,
        scrollDeltaY: Double? = nil,
        scrollSpeedPtsPerSec: Double? = nil
    ) {
        self.sampleCount = sampleCount
        self.interKeyMedianMs = interKeyMedianMs
        self.interKeyP95Ms = interKeyP95Ms
        self.dragDistancePoints = dragDistancePoints
        self.dragDurationMs = dragDurationMs
        self.dragPeakVelocityPtsPerSec = dragPeakVelocityPtsPerSec
        self.scrollDeltaX = scrollDeltaX
        self.scrollDeltaY = scrollDeltaY
        self.scrollSpeedPtsPerSec = scrollSpeedPtsPerSec
    }
}
