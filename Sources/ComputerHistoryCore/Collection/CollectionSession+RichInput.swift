import CoreGraphics
import Foundation

/// `CollectionSession` 的鼠标拖拽、文本选区、数位板手势与有界键鼠动力学扩展。
extension CollectionSession {

    func beginDragTracking(
        button: String,
        modifiers: [String],
        location: CGPoint?,
        app: EventStreamApp?,
        window: EventStreamWindow?,
        element: EventStreamAXElement?,
        at now: Date
    ) {
        guard let location else { return }
        dragTracker.begin(
            button: button,
            modifiers: modifiers,
            location: location,
            app: app,
            window: window,
            element: element,
            at: now
        )
    }

    /// 拖拽移动阶段只更新内存距离与速度统计，避免触发 AX 查询或频繁落盘。
    public func recordMouseDragged(
        button: String,
        flags: CGEventFlags = [],
        location: CGPoint,
        tablet: TabletSample? = nil,
        at now: Date = Date()
    ) {
        guard canSampleContent(), !isAway else { return }
        dragTracker.update(button: button, location: location, tablet: tablet, at: now)
        if let tablet {
            recordTablet(tablet, at: now)
        }
    }

    /// 结束鼠标按压：若累计位移达到拖拽阈值，落盘 `mouse.drag` 并随后检查选区变化。
    public func recordMouseUp(
        button: String,
        flags: CGEventFlags = [],
        location: CGPoint,
        at now: Date = Date()
    ) {
        guard canSampleContent(), !isAway else {
            dragTracker.reset()
            return
        }
        guard let completed = dragTracker.finish(button: button, location: location, at: now) else {
            return
        }
        let app = readers.currentApp()
        guard observeAvailability(app: app, now: now, idleSeconds: 0) else { return }
        let access = contentAccess()
        let context = readContext(for: app, access: access)
        guard access.canRead,
              allowsInteraction(app: completed.originApp, window: completed.originWindow),
              allowsInteraction(app: app, window: context?.window) else {
            return
        }
        let destinationElement = readers.clickedTarget(location, app, context?.observedWindow, access)
        recordCompletedDrag(
            completed,
            destinationApp: app,
            destinationWindow: context?.window,
            destinationElement: destinationElement,
            at: now
        )
        sampleSelection(context: context, access: access, now: now)
    }

    func recordCompletedDrag(
        _ completed: DragTracker.CompletedDrag,
        destinationApp: EventStreamApp?,
        destinationWindow: EventStreamWindow?,
        destinationElement: EventStreamAXElement?,
        at now: Date
    ) {
        let origin = EventStreamMouseInteractionDragEndpoint(
            app: completed.originApp,
            window: completed.originWindow,
            element: completed.originElement
        )
        let destination = EventStreamMouseInteractionDragEndpoint(
            app: destinationApp,
            window: destinationWindow,
            element: destinationElement
        )
        let mouse = EventStreamMouseInteraction(
            button: completed.button,
            modifiers: completed.modifiers,
            origin: origin,
            destination: destination
        )
        let dynamics = EventStreamInputDynamics(
            dragDistancePoints: completed.distancePoints,
            dragDurationMs: completed.durationMs,
            dragPeakVelocityPtsPerSec: completed.peakVelocityPtsPerSec
        )
        append(
            kind: .mouseDrag,
            at: now,
            app: destinationApp,
            window: destinationWindow,
            mouse: mouse,
            keyboard: nil,
            selection: nil,
            ax: nil,
            tablet: completed.tabletSummary,
            dynamics: dynamics
        )
    }

    /// 记录数位板接近/离开与节流后的手势/笔触事件。
    public func recordTablet(_ sample: TabletSample, at now: Date = Date()) {
        guard canSampleContent() else { return }
        let app = readers.currentApp()
        guard observeAvailability(app: app, now: now, idleSeconds: 0) else { return }
        let access = contentAccess()
        let context = readContext(for: app, access: access)
        guard access.canRead, allowsInteraction(app: app, window: context?.window) else { return }
        guard var tablet = tabletClassifier.accept(sample, at: now) else { return }
        if let location = sample.location, sample.phase != "proximity_leave" {
            tablet.target = readers.clickedTarget(location, app, context?.observedWindow, access)
        }
        append(
            kind: .tabletGesture,
            at: now,
            app: app,
            window: context?.window,
            mouse: nil,
            keyboard: nil,
            selection: nil,
            ax: nil,
            tablet: tablet
        )
    }

    /// 仅记录按键时间点用于计算间隔分布，绝不接收键码或字符内容。
    public func recordKeystrokeTiming(at now: Date = Date()) {
        guard canSampleContent(), !isAway, let context = frontmostContext(),
              !config.policy.shouldSuppress(app: context.app, window: context.window) else {
            keyCadenceTracker.reset()
            return
        }
        keyCadenceTracker.record(at: now)
    }

    func consumeKeyDynamics() -> EventStreamInputDynamics? {
        keyCadenceTracker.snapshotAndReset()
    }

    /// 独立触发一次节流后的聚焦选区采集。
    public func sampleSelection(at now: Date = Date()) {
        guard canSampleContent() else { return }
        let app = readers.currentApp()
        guard observeAvailability(app: app, now: now) else { return }
        let access = contentAccess()
        let context = readContext(for: app, access: access)
        guard access.canRead else { return }
        sampleSelection(context: context, access: access, now: now)
    }

    func sampleSelection(
        context: FrontmostSnapshotContext?,
        access: AccessibilityRead,
        now: Date
    ) {
        guard canSampleContent(),
              !isAway,
              let context,
              context.hasWindowIdentity,
              now.timeIntervalSince(lastSelectionSampleAt) >= selectionThrottleInterval else {
            return
        }
        guard !config.policy.shouldSuppress(app: context.app, window: context.window) else {
            lastSelectionKey = nil
            return
        }
        lastSelectionSampleAt = now
        guard let selection = readers.focusedSelection(context.app, context.observedWindow, access),
              accept(access) else {
            lastSelectionKey = nil
            return
        }
        let rangeKey = selection.selectedRange.map { "\($0.location):\($0.length)" } ?? "nil"
        let roleKey = selection.target?.role ?? ""
        let textKey = selection.selectedText ?? ""
        let key = "\(context.app.bundleIdentifier ?? "")|\(context.window?.windowID ?? 0)|\(roleKey)|\(rangeKey)|\(textKey)"
        guard key != lastSelectionKey else { return }
        if append(
            kind: .selectionChanged,
            at: now,
            app: context.app,
            window: context.window,
            mouse: nil,
            keyboard: nil,
            selection: selection,
            ax: nil
        ) {
            lastSelectionKey = key
        }
    }
}
