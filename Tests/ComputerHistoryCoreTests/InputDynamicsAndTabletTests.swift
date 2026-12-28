import CoreGraphics
import XCTest
@testable import ComputerHistoryCore

final class InputDynamicsAndTabletTests: XCTestCase {
    private func makeSession(
        root: URL,
        policy: ObservationPolicy = .init(defaultApplicationBehavior: .observe),
        app: EventStreamApp = EventStreamApp(name: "Sketch", processIdentifier: 700, bundleIdentifier: "test.sketch"),
        window: ObservedWindow = .init(details: .init(title: "Canvas", windowID: 42)),
        selectionProvider: @escaping @Sendable () -> EventStreamSelection? = { nil }
    ) -> CollectionSession {
        var readers = CollectionSession.ContentReaders()
        readers.currentApp = { app }
        readers.window = { _, _ in window }
        readers.inputWindowMatches = { _, _, _ in true }
        readers.tree = { _, _, _ in [] }
        readers.focusedText = { _, _, _ in (.init(value: nil, caret: nil), nil) }
        readers.focusedTarget = { _, _, _ in nil }
        readers.focusedSelection = { _, _, _ in selectionProvider() }
        readers.clickedTarget = { point, _, _, _ in
            EventStreamAXElement(role: "AXButton", title: point.x > 100 ? "Drop Target" : "Drag Handle")
        }
        readers.idleSeconds = { 0 }
        readers.isScreenLocked = { false }
        return CollectionSession(
            configuration: .init(rootDirectory: root, policy: policy),
            readers: readers,
            secureInput: { false }
        )
    }

    func testInputTapDispatchesDragMouseUpAndTabletSamples() throws {
        var received: [InputEvent] = []
        let tap = InputTap { received.append($0) }

        let drag = try XCTUnwrap(CGEvent(
            mouseEventSource: nil,
            mouseType: .leftMouseDragged,
            mouseCursorPosition: CGPoint(x: 40, y: 60),
            mouseButton: .left
        ))
        drag.setIntegerValueField(.mouseEventSubtype, value: 1)
        drag.setDoubleValueField(.tabletEventPointPressure, value: 0.72)
        drag.setDoubleValueField(.tabletEventTiltX, value: 0.15)
        drag.setDoubleValueField(.tabletEventTiltY, value: -0.25)
        tap.dispatch(type: .leftMouseDragged, event: drag)

        let up = try XCTUnwrap(CGEvent(
            mouseEventSource: nil,
            mouseType: .leftMouseUp,
            mouseCursorPosition: CGPoint(x: 120, y: 160),
            mouseButton: .left
        ))
        tap.dispatch(type: .leftMouseUp, event: up)

        let prox = try XCTUnwrap(CGEvent(source: nil))
        prox.type = .tabletProximity
        prox.setIntegerValueField(.tabletProximityEventEnterProximity, value: 1)
        prox.setIntegerValueField(.tabletProximityEventPointerType, value: 3)
        prox.setIntegerValueField(.tabletProximityEventDeviceID, value: 9)
        tap.dispatch(type: .tabletProximity, event: prox)

        XCTAssertEqual(received.count, 3)
        if case .mouseDragged(let button, _, let location, let tablet) = received[0] {
            XCTAssertEqual(button, "left")
            XCTAssertEqual(location, CGPoint(x: 40, y: 60))
            XCTAssertEqual(tablet?.phase, "stroke")
            XCTAssertEqual(tablet?.pressure ?? 0, 0.72, accuracy: 0.001)
        } else {
            XCTFail("Expected .mouseDragged")
        }
        if case .mouseUp(let button, _, let location) = received[1] {
            XCTAssertEqual(button, "left")
            XCTAssertEqual(location, CGPoint(x: 120, y: 160))
        } else {
            XCTFail("Expected .mouseUp")
        }
        if case .tablet(let sample) = received[2] {
            XCTAssertEqual(sample.phase, "proximity_enter")
            XCTAssertEqual(sample.pointerType, "eraser")
            XCTAssertEqual(sample.deviceID, 9)
        } else {
            XCTFail("Expected .tablet proximity")
        }
    }

    func testDeferredDragCoalescesBurstEvents() throws {
        var received: [InputEvent] = []
        let tap = InputTap { received.append($0) }
        let drag = try XCTUnwrap(CGEvent(
            mouseEventSource: nil,
            mouseType: .leftMouseDragged,
            mouseCursorPosition: CGPoint(x: 80, y: 90),
            mouseButton: .left
        ))
        drag.setIntegerValueField(.eventTargetUnixProcessID, value: 0)
        for _ in 0..<40 {
            tap.dispatch(type: .leftMouseDragged, event: drag, deferred: true)
        }
        XCTAssertTrue(received.isEmpty)
        RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        XCTAssertEqual(received.count, 1)
    }

    func testDragThresholdDynamicsAndTabletStrokeSummary() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let session = makeSession(root: root)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        try session.start(now: now)
        let id = try XCTUnwrap(session.currentSegmentID)

        // 小于 8pt 的抖动不应生成 mouse.drag。
        session.recordClick(button: "left", clickCount: 1, modifiers: [], location: CGPoint(x: 10, y: 10), at: now)
        session.recordMouseDragged(button: "left", location: CGPoint(x: 13, y: 14), at: now.addingTimeInterval(0.05))
        session.recordMouseUp(button: "left", location: CGPoint(x: 13, y: 14), at: now.addingTimeInterval(0.1))

        // 达到阈值的拖拽应生成 origin/destination、动力学指标与数位板峰值压感。
        let dragStart = now.addingTimeInterval(1.0)
        let stroke = TabletSample(phase: "stroke", pointerType: "pen", pressure: 0.85, tiltX: 0.2, tiltY: 0.1)
        session.recordClick(button: "left", clickCount: 1, modifiers: [], location: CGPoint(x: 20, y: 20), at: dragStart)
        session.recordMouseDragged(
            button: "left",
            location: CGPoint(x: 80, y: 20),
            tablet: stroke,
            at: dragStart.addingTimeInterval(0.1)
        )
        session.recordMouseUp(button: "left", location: CGPoint(x: 140, y: 20), at: dragStart.addingTimeInterval(0.3))
        try session.stop(now: dragStart.addingTimeInterval(1.0))

        let events = try EventArchive.readEvents(at: root.appendingPathComponent("segments/\(id)/events.jsonl"))
        let drags = events.filter { $0.kind == .mouseDrag }
        XCTAssertEqual(drags.count, 1)
        let drag = try XCTUnwrap(drags.first)
        XCTAssertEqual(drag.mouse?.origin?.element?.title, "Drag Handle")
        XCTAssertEqual(drag.mouse?.destination?.element?.title, "Drop Target")
        XCTAssertEqual(drag.dynamics?.dragDistancePoints ?? 0, 120, accuracy: 0.1)
        XCTAssertEqual(drag.dynamics?.dragDurationMs, 300)
        XCTAssertEqual(drag.dynamics?.dragPeakVelocityPtsPerSec ?? 0, 600, accuracy: 1.0)
        XCTAssertEqual(drag.tablet?.gestureKind, "press_stroke")
        XCTAssertEqual(drag.tablet?.pressure ?? 0, 0.85, accuracy: 0.001)
    }

    func testSelectionDeduplicatesRedactsAndRespectsPauseAndSuppression() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let selectedBox = SelectionBox()
        let policy = ObservationPolicy(
            defaultApplicationBehavior: .observe,
            blocklist: [.application("test.secret")]
        )
        let session = makeSession(root: root, policy: policy) { selectedBox.value }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        try session.start(now: now)
        let id = try XCTUnwrap(session.currentSegmentID)

        selectedBox.value = EventStreamSelection(
            target: .init(role: "AXTextArea", title: "Note"),
            selectedText: "token sk-1234567890abcdefghijklmnop",
            selectedRange: .init(location: 0, length: 35)
        )
        session.sampleSelection(at: now)
        // 相同选区应去重。
        session.sampleSelection(at: now.addingTimeInterval(1.0))

        // 暂停期间不得采集且会清空去重基线。
        session.isPaused = true
        session.sampleSelection(at: now.addingTimeInterval(2.0))
        session.isPaused = false

        // 恢复后可重新记录；敏感令牌必须已脱敏。
        session.sampleSelection(at: now.addingTimeInterval(3.0))
        try session.stop(now: now.addingTimeInterval(4.0))

        let events = try EventArchive.readEvents(at: root.appendingPathComponent("segments/\(id)/events.jsonl"))
        let selections = events.filter { $0.kind == .selectionChanged }
        XCTAssertEqual(selections.count, 2)
        let text = selections.first?.selection?.selectedText ?? ""
        XCTAssertFalse(text.contains("sk-1234567890abcdefghijklmnop"))
        XCTAssertTrue(text.contains("已脱敏") || text.contains("[REDACTED"))
    }

    func testTabletThrottlingRedactsTargetAndKeyCadenceIsBounded() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var readers = CollectionSession.ContentReaders()
        readers.currentApp = { EventStreamApp(name: "Draw", processIdentifier: 701, bundleIdentifier: "test.draw") }
        readers.window = { _, _ in .init(details: .init(title: "Layer", windowID: 77)) }
        readers.clickedTarget = { _, _, _, _ in
            EventStreamAXElement(role: "AXTextField", title: "sk-1234567890abcdefghijklmnop")
        }
        readers.idleSeconds = { 0 }
        readers.isScreenLocked = { false }
        let session = CollectionSession(
            configuration: .init(rootDirectory: root, policy: .init(defaultApplicationBehavior: .observe)),
            readers: readers,
            secureInput: { false }
        )
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        try session.start(now: now)
        let id = try XCTUnwrap(session.currentSegmentID)

        session.recordTablet(
            TabletSample(phase: "proximity_enter", pointerType: "pen", deviceID: 3),
            at: now
        )
        let pointer = TabletSample(
            phase: "pointer",
            pointerType: "pen",
            pressure: 0.4,
            tiltX: 0.5,
            tiltY: 0.2,
            location: CGPoint(x: 50, y: 50)
        )
        session.recordTablet(pointer, at: now.addingTimeInterval(0.1))
        session.recordTablet(pointer, at: now.addingTimeInterval(0.2))
        session.recordTablet(pointer, at: now.addingTimeInterval(0.8))

        // 验证按键节奏有界环形缓冲且仅保存统计指标。
        var tracker = KeyCadenceTracker()
        for i in 0..<80 {
            tracker.record(at: now.addingTimeInterval(Double(i) * 0.12))
        }
        let cadence = try XCTUnwrap(tracker.snapshotAndReset())
        XCTAssertEqual(cadence.sampleCount, KeyCadenceTracker.maxSamples)
        XCTAssertEqual(cadence.interKeyMedianMs, 120)
        XCTAssertEqual(cadence.interKeyP95Ms, 120)
        XCTAssertNil(tracker.snapshotAndReset())

        // 暂停后重置节奏缓冲，不能跨越暂停残留旧样本。
        session.recordKeystrokeTiming(at: now.addingTimeInterval(1.0))
        session.recordKeystrokeTiming(at: now.addingTimeInterval(1.1))
        session.recordKeystrokeTiming(at: now.addingTimeInterval(1.2))
        session.recordKeystrokeTiming(at: now.addingTimeInterval(1.3))
        session.isPaused = true
        session.isPaused = false
        XCTAssertNil(session.consumeKeyDynamics())

        var scrollTracker = ScrollDynamicsTracker()
        _ = scrollTracker.record(dx: 0, dy: -10, at: now)
        let scrollStats = scrollTracker.record(dx: 3, dy: -4, at: now.addingTimeInterval(0.5))
        XCTAssertEqual(scrollStats.scrollDeltaX, 3)
        XCTAssertEqual(scrollStats.scrollDeltaY, -4)
        XCTAssertEqual(scrollStats.scrollSpeedPtsPerSec ?? 0, 10, accuracy: 0.1)

        try session.stop(now: now.addingTimeInterval(2.0))
        let events = try EventArchive.readEvents(at: root.appendingPathComponent("segments/\(id)/events.jsonl"))
        let tabletEvents = events.filter { $0.kind == .tabletGesture }
        XCTAssertEqual(tabletEvents.count, 3)
        XCTAssertEqual(tabletEvents[1].tablet?.gestureKind, "tilt_stroke")
        let tabletTitle = tabletEvents[1].tablet?.target?.title ?? ""
        XCTAssertFalse(tabletTitle.contains("sk-1234567890abcdefghijklmnop"))

        // 验证 nil 字段不写入 JSONL，tablet 载荷可往返。
        let encoded = try String(decoding: EventStreamJSON.makeEncoder().encode(tabletEvents[1]), as: UTF8.self)
        XCTAssertFalse(encoded.contains("null"))
        XCTAssertTrue(encoded.contains("\"tablet.gesture\""))
    }
}

private final class SelectionBox: @unchecked Sendable {
    var value: EventStreamSelection?
}
