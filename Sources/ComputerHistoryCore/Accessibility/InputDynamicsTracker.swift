import CoreGraphics
import Foundation

/// 从 CoreGraphics 数位板事件或带数位板子类型的鼠标事件中提取的原始采样。
public struct TabletSample: Sendable, Equatable {
    public var phase: String
    public var pointerType: String?
    public var pressure: Double?
    public var tiltX: Double?
    public var tiltY: Double?
    public var rotation: Double?
    public var buttons: Int?
    public var deviceID: Int?
    public var location: CGPoint?
    public var flags: CGEventFlags

    public init(
        phase: String,
        pointerType: String? = nil,
        pressure: Double? = nil,
        tiltX: Double? = nil,
        tiltY: Double? = nil,
        rotation: Double? = nil,
        buttons: Int? = nil,
        deviceID: Int? = nil,
        location: CGPoint? = nil,
        flags: CGEventFlags = []
    ) {
        self.phase = phase
        self.pointerType = pointerType
        self.pressure = pressure
        self.tiltX = tiltX
        self.tiltY = tiltY
        self.rotation = rotation
        self.buttons = buttons
        self.deviceID = deviceID
        self.location = location
        self.flags = flags
    }
}

/// 拖拽过程跟踪器：只在内存累积位移与峰值速度，避免拖拽途中触发 AX IPC 或写盘。
struct DragTracker {
    static let minimumDragDistance: Double = 8.0
    static let staleCutoffSeconds: TimeInterval = 30.0

    struct Origin {
        var button: String
        var modifiers: [String]
        var location: CGPoint
        var startedAt: Date
        var lastLocation: CGPoint
        var lastAt: Date
        var app: EventStreamApp?
        var window: EventStreamWindow?
        var element: EventStreamAXElement?
        var totalDistance: Double = 0
        var peakVelocity: Double = 0
        var maxPressure: Double?
        var lastTablet: TabletSample?
        var movedBeyondThreshold = false
    }

    struct CompletedDrag {
        var button: String
        var modifiers: [String]
        var originApp: EventStreamApp?
        var originWindow: EventStreamWindow?
        var originElement: EventStreamAXElement?
        var originLocation: CGPoint
        var destinationLocation: CGPoint
        var startedAt: Date
        var endedAt: Date
        var distancePoints: Double
        var durationMs: Int
        var peakVelocityPtsPerSec: Double
        var tabletSummary: EventStreamTabletInteraction?
    }

    private var active: [String: Origin] = [:]

    mutating func begin(
        button: String,
        modifiers: [String],
        location: CGPoint,
        app: EventStreamApp?,
        window: EventStreamWindow?,
        element: EventStreamAXElement?,
        at now: Date
    ) {
        active[button] = Origin(
            button: button,
            modifiers: modifiers,
            location: location,
            startedAt: now,
            lastLocation: location,
            lastAt: now,
            app: app,
            window: window,
            element: element
        )
    }

    mutating func update(
        button: String,
        location: CGPoint,
        tablet: TabletSample?,
        at now: Date
    ) {
        guard var state = active[button] else { return }
        if now.timeIntervalSince(state.startedAt) > Self.staleCutoffSeconds {
            active[button] = nil
            return
        }
        let stepDist = hypot(Double(location.x - state.lastLocation.x), Double(location.y - state.lastLocation.y))
        let directDist = hypot(Double(location.x - state.location.x), Double(location.y - state.location.y))
        let dt = now.timeIntervalSince(state.lastAt)
        if stepDist.isFinite && stepDist >= 0 {
            state.totalDistance += stepDist
            if dt > 0.001 && dt.isFinite {
                let velocity = stepDist / dt
                if velocity.isFinite && velocity > state.peakVelocity {
                    state.peakVelocity = velocity
                }
            }
        }
        if directDist >= Self.minimumDragDistance || state.totalDistance >= Self.minimumDragDistance {
            state.movedBeyondThreshold = true
        }
        state.lastLocation = location
        state.lastAt = now
        if let tablet {
            if let pressure = tablet.pressure, pressure.isFinite {
                state.maxPressure = max(state.maxPressure ?? 0, pressure)
            }
            state.lastTablet = tablet
        }
        active[button] = state
    }

    mutating func finish(
        button: String,
        location: CGPoint,
        at now: Date
    ) -> CompletedDrag? {
        guard var state = active.removeValue(forKey: button) else { return nil }
        guard now.timeIntervalSince(state.startedAt) <= Self.staleCutoffSeconds else { return nil }
        let stepDist = hypot(Double(location.x - state.lastLocation.x), Double(location.y - state.lastLocation.y))
        let directDist = hypot(Double(location.x - state.location.x), Double(location.y - state.location.y))
        let dt = now.timeIntervalSince(state.lastAt)
        if stepDist.isFinite && stepDist >= 0 {
            state.totalDistance += stepDist
            if dt > 0.001 && dt.isFinite {
                let velocity = stepDist / dt
                if velocity.isFinite && velocity > state.peakVelocity {
                    state.peakVelocity = velocity
                }
            }
        }
        let distance = max(state.totalDistance, directDist)
        guard state.movedBeyondThreshold || distance >= Self.minimumDragDistance else {
            return nil
        }
        let durationMs = max(0, Int((max(0, now.timeIntervalSince(state.startedAt)) * 1000).rounded()))
        let tabletSummary = state.lastTablet.map { sample in
            var classified = TabletGestureClassifier.classify(sample)
            classified.phase = "stroke"
            classified.pressure = state.maxPressure.map { InputDynamicsRounding.threeDecimals($0) }
            return classified
        }
        return CompletedDrag(
            button: state.button,
            modifiers: state.modifiers,
            originApp: state.app,
            originWindow: state.window,
            originElement: state.element,
            originLocation: state.location,
            destinationLocation: location,
            startedAt: state.startedAt,
            endedAt: now,
            distancePoints: InputDynamicsRounding.twoDecimals(distance),
            durationMs: durationMs,
            peakVelocityPtsPerSec: InputDynamicsRounding.twoDecimals(state.peakVelocity),
            tabletSummary: tabletSummary
        )
    }

    mutating func reset() {
        active.removeAll()
    }
}

/// 按键节奏有界环形缓冲：仅保存时间戳间隔（毫秒），绝不保存键码或文本内容。
struct KeyCadenceTracker {
    static let maxSamples = 64
    static let minimumIntervalMs = 10.0
    static let maximumIntervalMs = 2000.0
    static let minimumReportSamples = 3

    private var lastKeyAt: Date?
    private var intervalsMs: [Double] = []

    mutating func record(at now: Date) {
        defer { lastKeyAt = now }
        guard let lastKeyAt else { return }
        let interval = now.timeIntervalSince(lastKeyAt) * 1000.0
        guard interval.isFinite,
              interval >= Self.minimumIntervalMs,
              interval <= Self.maximumIntervalMs else {
            return
        }
        if intervalsMs.count >= Self.maxSamples {
            intervalsMs.removeFirst(intervalsMs.count - Self.maxSamples + 1)
        }
        intervalsMs.append(interval)
    }

    mutating func snapshotAndReset() -> EventStreamInputDynamics? {
        guard intervalsMs.count >= Self.minimumReportSamples else { return nil }
        let sorted = intervalsMs.sorted()
        let count = sorted.count
        let median: Double
        if count % 2 == 0 {
            median = (sorted[count / 2 - 1] + sorted[count / 2]) / 2.0
        } else {
            median = sorted[count / 2]
        }
        let p95Index = min(count - 1, Int((Double(count - 1) * 0.95).rounded(.up)))
        let p95 = sorted[p95Index]
        intervalsMs.removeAll(keepingCapacity: true)
        return EventStreamInputDynamics(
            sampleCount: count,
            interKeyMedianMs: Int(median.rounded()),
            interKeyP95Ms: Int(p95.rounded())
        )
    }

    mutating func reset() {
        lastKeyAt = nil
        intervalsMs.removeAll(keepingCapacity: false)
    }
}

/// 滚动动力学统计：记录增量与瞬时合速度，不保留连续轨迹数组。
struct ScrollDynamicsTracker {
    private var lastScrollAt: Date?

    mutating func record(dx: Double, dy: Double, at now: Date) -> EventStreamInputDynamics {
        let magnitude = hypot(dx, dy)
        var speed: Double?
        if let lastScrollAt {
            let dt = now.timeIntervalSince(lastScrollAt)
            if dt > 0.005 && dt <= 5.0 && magnitude.isFinite {
                speed = InputDynamicsRounding.twoDecimals(magnitude / dt)
            }
        }
        lastScrollAt = now
        return EventStreamInputDynamics(
            scrollDeltaX: InputDynamicsRounding.twoDecimals(dx),
            scrollDeltaY: InputDynamicsRounding.twoDecimals(dy),
            scrollSpeedPtsPerSec: speed
        )
    }

    mutating func reset() {
        lastScrollAt = nil
    }
}

/// 数位板手势分类与节流器。
///
/// 接近/离开（proximity）事件即时保留，高频指针与笔触事件按 `>= 0.5s` 节流。
struct TabletGestureClassifier {
    static let throttleInterval: TimeInterval = 0.5
    private var lastEmitAt: Date?
    private var lastPhase: String?

    mutating func accept(_ sample: TabletSample, at now: Date) -> EventStreamTabletInteraction? {
        let isProximity = sample.phase == "proximity_enter" || sample.phase == "proximity_leave"
        if !isProximity,
           let lastEmitAt,
           lastPhase == sample.phase,
           now.timeIntervalSince(lastEmitAt) < Self.throttleInterval {
            return nil
        }
        lastEmitAt = now
        lastPhase = sample.phase
        return Self.classify(sample)
    }

    static func classify(_ sample: TabletSample) -> EventStreamTabletInteraction {
        let gesture: String?
        if sample.phase == "proximity_enter" || sample.phase == "proximity_leave" {
            gesture = nil
        } else if sample.pointerType == "eraser" {
            gesture = "eraser_stroke"
        } else if let tiltX = sample.tiltX, let tiltY = sample.tiltY, hypot(tiltX, tiltY) >= 0.45 {
            gesture = "tilt_stroke"
        } else if let pressure = sample.pressure, pressure >= 0.25 {
            gesture = "press_stroke"
        } else if sample.phase == "stroke" {
            gesture = "tap"
        } else {
            gesture = nil
        }
        return EventStreamTabletInteraction(
            phase: sample.phase,
            pointerType: sample.pointerType,
            gestureKind: gesture,
            pressure: sample.pressure.map(InputDynamicsRounding.threeDecimals),
            tiltX: sample.tiltX.map(InputDynamicsRounding.threeDecimals),
            tiltY: sample.tiltY.map(InputDynamicsRounding.threeDecimals),
            rotation: sample.rotation.map(InputDynamicsRounding.threeDecimals),
            buttons: sample.buttons,
            deviceID: sample.deviceID
        )
    }

    mutating func reset() {
        lastEmitAt = nil
        lastPhase = nil
    }
}

enum InputDynamicsRounding {
    static func twoDecimals(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return (value * 100.0).rounded() / 100.0
    }

    static func threeDecimals(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return (value * 1000.0).rounded() / 1000.0
    }
}
