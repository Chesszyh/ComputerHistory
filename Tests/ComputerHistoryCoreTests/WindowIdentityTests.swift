import ApplicationServices
import Foundation
import os
import XCTest
@testable import ComputerHistoryCore

@MainActor
final class WindowIdentityTests: XCTestCase {
    private typealias Context = CollectionSession.FrontmostSnapshotContext
    private let app = EventStreamApp(name: "Synthetic", processIdentifier: 42, bundleIdentifier: "test.windows")
    private let start = SegmentClock.alignedStart(for: Date(timeIntervalSince1970: 1_800_000_000))

    private func context(_ proxy: pid_t? = nil, title: String = "Same title",
                         url: String? = "https://example.test/shared", number: UInt32? = nil) -> Context {
        // These opaque CF proxies exercise equality without querying any process or UI.
        .init(app: app, observedWindow: .init(details: .init(title: title, url: url, windowID: number),
            reference: proxy.map { .init(element: AXUIElementCreateApplication($0)) }))
    }

    private func root() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }

    private func events(_ root: URL) throws -> [EventStreamRecord] {
        let folders = try FileManager.default.contentsOfDirectory(at: root.appendingPathComponent("segments"),
                                                                  includingPropertiesForKeys: nil)
        return try folders.flatMap { try EventArchive.readEvents(at: $0.appendingPathComponent("events.jsonl")) }
    }

    func testNumberlessWindowsWithTheSameTitleAndURLDoNotShareTreeDiffs() throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = CollectionSession(configuration: .init(rootDirectory: root))
        try session.start(now: start)
        let owners = [context(101), context(102), context(102, title: "Renamed"),
                      context(102, title: "Renamed", url: "https://example.test/other")]
        for (index, owner) in owners.enumerated() {
            session.recordSnapshot(roots: [.init(id: 1, text: "Synthetic content \(index)")],
                                   context: owner, now: start.addingTimeInterval(Double(index)))
        }
        try session.stop(now: start.addingTimeInterval(4))
        let snapshots = try events(root).filter { $0.kind == .windowChanged }
        XCTAssertEqual(snapshots.compactMap(\.ax?.mode), [.fullTree, .fullTree, .diffFromPrevious, .fullTree])
        XCTAssertEqual(snapshots.compactMap(\.window?.title), ["Same title", "Same title", "Renamed", "Renamed"])
        XCTAssertTrue(snapshots.allSatisfy { $0.window?.windowID == nil })
    }

    func testSystemWindowNumberTakesPrecedenceOverAXProxy() {
        let first = context(101, number: 7)
        XCTAssertTrue(first.matches(context(102, title: "Renamed", number: 7)))
        XCTAssertFalse(first.matches(context(101, number: 8)))
        XCTAssertFalse(first.matches(context(101, url: nil, number: 7)))
    }

    func testAXWindowNumberIsUsedOnlyForPositiveUInt32Integers() {
        let access = AccessibilityRead { true }
        XCTAssertEqual(FrontmostApplication.resolveWindowID(access: access, readNumber: { NSNumber(value: UInt32.max) },
            readFrame: { XCTFail("Valid AX number must skip the frame"); return nil },
            readPID: { XCTFail("Valid AX number must skip the PID lookup"); return nil },
            readTitle: { XCTFail("Valid AX number must skip the title"); return nil },
            candidates: { XCTFail("Valid AX number must skip the window list"); return [] }), UInt32.max)

        let frame = CGRect(x: 0, y: 0, width: 80, height: 50)
        for invalid: NSNumber in [0, -1, 1.5, NSNumber(value: true), NSNumber(value: Double.nan),
                                   NSNumber(value: UInt64(UInt32.max) + 1)] {
            XCTAssertEqual(FrontmostApplication.resolveWindowID(access: access, readNumber: { invalid },
                readFrame: { frame }, readPID: { 42 }, readTitle: { nil },
                candidates: { [.init(id: 81, pid: 42, layer: 0, frame: frame, title: nil)] }), 81)
        }
    }

    func testWindowListIsSkippedForBlockedUnavailableOrInterruptedAXReads() {
        let frame = CGRect(x: 0, y: 0, width: 80, height: 50)
        XCTAssertNil(FrontmostApplication.resolveWindowID(access: .init { false },
            readNumber: { XCTFail("Blocked lookups must skip AX reads"); return 1 },
            readFrame: { XCTFail("Blocked lookups must skip AX reads"); return frame },
            readPID: { 42 }, readTitle: { nil }, candidates: { XCTFail("Blocked"); return [] }))
        for unavailable in [nil, CGRect.null, CGRect(x: 0, y: 0, width: -10, height: 50)] {
            XCTAssertNil(FrontmostApplication.resolveWindowID(access: .init { true }, readNumber: { nil },
                readFrame: { unavailable }, readPID: { XCTFail("Frame unavailable"); return 42 },
                readTitle: { nil }, candidates: { XCTFail("Frame unavailable"); return [] }))
        }
        let access = AccessibilityRead { true }
        XCTAssertNil(FrontmostApplication.resolveWindowID(access: access, readNumber: { nil }, readFrame: {
            _ = access.perform { .cannotComplete }
            return frame
        }, readPID: { XCTFail("AX communication failed"); return 42 },
           readTitle: { nil }, candidates: { XCTFail("AX communication failed"); return [] }))
        XCTAssertNil(FrontmostApplication.resolveWindowID(access: .init { true }, readNumber: { nil },
            readFrame: { frame }, readPID: { nil }, readTitle: { nil },
            candidates: { XCTFail("Missing PID"); return [] }))
    }

    func testWindowListMatchesAllFourEdgesAndFiltersIneligibleWindows() {
        let frame = CGRect(x: -101, y: 20, width: 80, height: 50)
        let within = CGRect(x: -99, y: 18, width: 76, height: 54)
        let beyondFarEdge = CGRect(x: -101, y: 20, width: 82.01, height: 50)
        let candidates: [WindowCandidate] = [
            .init(id: 10, pid: 43, layer: 0, frame: frame, title: "Chosen"),
            .init(id: 11, pid: 42, layer: 1, frame: frame, title: "Chosen"),
            .init(id: 0, pid: 42, layer: 0, frame: frame, title: "Chosen"),
            .init(id: 12, pid: 42, layer: 0, frame: .infinite, title: "Chosen"),
            .init(id: 13, pid: 42, layer: 0, frame: beyondFarEdge, title: "Chosen"),
            .init(id: 14, pid: 42, layer: 0, frame: within, title: nil),
        ]
        XCTAssertEqual(WindowCandidate.match(in: candidates, pid: 42, frame: frame,
            title: { XCTFail("A unique geometry match requires no title"); return "Chosen" }), 14)
        XCTAssertNil(WindowCandidate.match(in: Array(candidates.dropLast()), pid: 42, frame: frame,
            title: { XCTFail("A title cannot replace matching geometry"); return "Chosen" }))
    }

    func testWindowListResolvesEqualFramesOnlyWithUniqueNonEmptyTitle() {
        let frame = CGRect(x: 12, y: 20, width: 80, height: 50)
        func resolve(_ names: [String?], title: String?) -> UInt32? {
            let candidates = names.enumerated().map {
                WindowCandidate(id: UInt32($0.offset + 1), pid: 42, layer: 0, frame: frame, title: $0.element)
            }
            return WindowCandidate.match(in: candidates, pid: 42, frame: frame, title: { title })
        }
        XCTAssertEqual(resolve([nil, "Chosen", "Other"], title: "Chosen"), 2)
        XCTAssertNil(resolve([nil, nil], title: "Chosen"))
        XCTAssertNil(resolve(["Chosen", "Chosen"], title: "Chosen"))
        XCTAssertNil(resolve(["", nil], title: ""))
        XCTAssertNil(resolve(["Chosen", "Other"], title: nil))
    }

    func testCoreGraphicsCandidateDecodesMetadataWithoutScreenRecordingTitle() throws {
        let frame = CGRect(x: -70, y: 12, width: 80, height: 50)
        let metadata: [String: Any] = [
            kCGWindowOwnerPID as String: NSNumber(value: 42),
            kCGWindowLayer as String: NSNumber(value: 0),
            kCGWindowNumber as String: NSNumber(value: 81),
            kCGWindowBounds as String: frame.dictionaryRepresentation,
        ]
        let candidate = try XCTUnwrap(FrontmostApplication.windowCandidate(metadata))
        XCTAssertEqual(candidate.pid, 42)
        XCTAssertEqual(candidate.layer, 0)
        XCTAssertEqual(candidate.id, 81)
        XCTAssertEqual(candidate.frame, frame)
        XCTAssertNil(candidate.title)
        for key in metadata.keys {
            var incomplete = metadata
            incomplete.removeValue(forKey: key)
            XCTAssertNil(FrontmostApplication.windowCandidate(incomplete), key)
        }
        var invalidBounds = metadata
        invalidBounds[kCGWindowBounds as String] = ["X": 0, "Y": 0, "Width": 0, "Height": 50]
        XCTAssertNil(FrontmostApplication.windowCandidate(invalidBounds))
    }

    func testResolvedWindowNumberSurvivesClickShortcutAndConfirmedTextWrites() throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = app
        let frame = CGRect(x: 12, y: 20, width: 80, height: 50)
        var readers = CollectionSession.ContentReaders()
        readers.currentApp = { app }
        readers.window = { app, access in
            let number = FrontmostApplication.resolveWindowID(access: access, readNumber: { nil },
                readFrame: { frame }, readPID: { app.processIdentifier }, readTitle: { nil },
                candidates: { [.init(id: 81, pid: 42, layer: 0, frame: frame, title: nil)] })
            return .init(details: .init(title: "Synthetic editor", windowID: number))
        }
        readers.clickedTarget = { _, _, _, _ in .init(identifier: "editor") }
        readers.focusedTarget = { _, _, _ in .init(identifier: "editor") }
        let buffer = OSAllocatedUnfairLock(initialState: "Baseline")
        readers.focusedText = { _, _, _ in
            let value = buffer.withLock { $0 }
            return (.init(value: value, caret: value.utf16.count, focusIdentity: 1), nil)
        }
        let session = CollectionSession(configuration: .init(rootDirectory: root), readers: readers, secureInput: { false })
        try session.start(now: start)
        session.sampleTextInput(now: start)
        session.recordClick(button: "left", clickCount: 1, modifiers: [], location: .zero, at: start)
        session.recordShortcut(keyEquivalent: "v", modifiers: ["command"], at: start.addingTimeInterval(1))
        buffer.withLock { $0 += " synthetic edit" }
        session.sampleTextInput(now: start.addingTimeInterval(1.1))
        try session.stop(now: start.addingTimeInterval(2))
        let written = try events(root).filter { [.mouseClick, .keyboardShortcut, .keyboardTextInput].contains($0.kind) }
        XCTAssertEqual(written.map(\.kind), [.mouseClick, .keyboardShortcut, .keyboardTextInput])
        XCTAssertEqual(written.map { $0.window?.windowID }, [81, 81, 81])
        XCTAssertEqual(written.last?.keyboard?.textEvidence, .editedValue)
    }

    func testNumberlessOCRWritesResolvedIDAndRejectsMoveOrSameAppWindowSwitch() throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = context(101), second = context(102)
        var active = first
        var frame = CGRect(x: 100, y: 200, width: 500, height: 400)
        var readers = CollectionSession.ContentReaders()
        let app = app
        readers.currentApp = { app }
        readers.window = { _, _ in active.observedWindow }
        readers.windowFrame = { _, _ in frame }
        readers.tree = { _, _, _ in [] }
        readers.prepare = { _, _, _, _ in }
        readers.idleSeconds = { 0 }
        let session = CollectionSession(configuration: .init(rootDirectory: root,
            windowTextApplications: ["test.windows"]), readers: readers, secureInput: { false })
        try session.start(now: start)
        session.sampleFrontmost(now: start)
        let initial = try XCTUnwrap(session.windowTextContext)
        XCTAssertTrue(session.acceptsWindowTextResult(initial))
        session.recordWindowText(.init(text: "Recognized synthetic window", windowID: 41), context: initial, now: start)
        frame = frame.offsetBy(dx: 20, dy: 0)
        XCTAssertFalse(session.acceptsWindowTextResult(initial))
        session.sampleFrontmost(now: start)
        let moved = try XCTUnwrap(session.windowTextContext)
        XCTAssertTrue(session.acceptsWindowTextResult(moved))
        active = second
        XCTAssertFalse(session.acceptsWindowTextResult(moved))
        session.recordWindowText(.init(text: "Stale result", windowID: 41), context: moved, now: start)
        try session.stop(now: start)
        let ocr = try events(root).filter { $0.ax?.source == "window_ocr" }
        XCTAssertEqual(ocr.compactMap(\.window?.windowID), [41])
        XCTAssertTrue(ocr.first?.ax?.text.contains("Recognized synthetic window") == true)
    }

    func testUnresolvedIdentityKeepsFullFramesAndSkipsUnboundContentReads() throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = CollectionSession(configuration: .init(rootDirectory: root))
        let unknown = context()
        try session.start(now: start)
        session.recordSnapshot(roots: [.init(id: 1, text: "Content A")], context: unknown, now: start)
        session.recordSnapshot(roots: [.init(id: 1, text: "Content B")], context: unknown, now: start.addingTimeInterval(1))
        XCTAssertNil(session.sampleTextInput(context: unknown, readFocused: {
            XCTFail("Unresolved window must not enter the text tracker")
            return (.init(value: "Unbound"), nil)
        }, now: start.addingTimeInterval(2)))
        session.sampleFrontmostAsync(context: unknown, now: start.addingTimeInterval(3), idleSeconds: 0,
            read: { _, _, _ in XCTFail("Unresolved window must not schedule a tree"); return [] },
            currentContext: { unknown })
        XCTAssertFalse(session.frontmostSampleInFlight)
        try session.stop(now: start.addingTimeInterval(4))
        XCTAssertEqual(try events(root).compactMap(\.ax?.mode), [.fullTree, .fullTree])
    }

    func testNumberlessWindowSwitchFlushesTextUnderItsOriginalOwner() throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = CollectionSession(configuration: .init(rootDirectory: root))
        let first = context(101), second = context(102)
        try session.start(now: start)
        func read(_ owner: Context, value: String, target: String, tick: TimeInterval) {
            session.sampleTextInput(context: owner, readFocused: {
                (.init(value: value, caret: value.utf16.count, focusIdentity: 1, hasInputActivity: true),
                 .init(identifier: target))
            }, now: start.addingTimeInterval(tick))
        }
        read(first, value: "First buffer", target: "first", tick: 0)
        read(first, value: "First buffer edit A", target: "first", tick: 0.1)
        read(second, value: "Second preexisting buffer", target: "second", tick: 0.2)
        read(second, value: "Second preexisting buffer edit B", target: "second", tick: 0.3)
        try session.stop(now: start.addingTimeInterval(1))
        let recorded = try events(root).filter { $0.kind == .keyboardTextInput }
        XCTAssertEqual(recorded.compactMap(\.keyboard?.text), [" edit A", " edit B"])
        XCTAssertEqual(recorded.compactMap(\.keyboard?.target?.identifier), ["first", "second"])
        XCTAssertTrue(recorded.allSatisfy { $0.window?.windowID == nil })
    }

    func testPublicInputActivityRequiresTheWindowThatOwnsTheTextBaseline() throws {
        let switches = [(context(101), context(102)),
                        (context(101, url: nil), context(101)),
                        (context(101), context(101, url: nil))]
        for (first, second) in switches {
            try checkInputActivityDuringSwitch(from: first, to: second)
        }
    }

    private func checkInputActivityDuringSwitch(from first: Context, to second: Context) throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        var active = first
        let buffer = OSAllocatedUnfairLock(initialState: "Initial buffer")
        var readers = CollectionSession.ContentReaders()
        let app = app
        readers.currentApp = { app }
        readers.window = { _, _ in active.observedWindow }
        readers.inputWindowMatches = { _, expected, access in
            FrontmostApplication.focusedWindowMatches(expected, access: access,
                readWindow: { active.observedWindow?.reference?.element }, readURL: { _ in active.window?.url })
        }
        readers.focusedText = { _, _, _ in
            let value = buffer.withLock { $0 }
            return (.init(value: value, caret: value.utf16.count, focusIdentity: 1), nil)
        }
        let session = CollectionSession(configuration: .init(rootDirectory: root), readers: readers, secureInput: { false })
        try session.start(now: start)
        session.sampleTextInput(now: start)
        active = second
        session.noteInputActivity(at: start.addingTimeInterval(0.1))
        active = first
        buffer.withLock { $0 += " synthetic insertion" }
        session.sampleTextInput(now: start.addingTimeInterval(0.2))
        session.noteInputActivity(at: start.addingTimeInterval(3))
        buffer.withLock { $0 += " confirmed edit" }
        session.sampleTextInput(now: start.addingTimeInterval(3.1))
        try session.stop(now: start.addingTimeInterval(4))
        let edits = try events(root).filter { $0.keyboard?.textEvidence == .editedValue }
        XCTAssertEqual(edits.compactMap(\.keyboard?.text), [" confirmed edit"],
                       "Unexpected edit evidence across \(String(describing: first.window?.url)) → \(String(describing: second.window?.url))")
    }

    func testInputActivityWaitsForAnotherWindowObservationAfterTimeout() throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let owner = context(101)
        var readers = CollectionSession.ContentReaders()
        let app = app
        readers.currentApp = { app }
        readers.window = { _, _ in owner.observedWindow }
        readers.focusedText = { _, _, _ in (.init(value: "Baseline", focusIdentity: 1), nil) }
        var checks = 0
        readers.inputWindowMatches = { _, expected, access in
            FrontmostApplication.focusedWindowMatches(expected, access: access, readWindow: {
                checks += 1
                _ = access.perform { .cannotComplete }
                return nil
            }, readURL: { _ in XCTFail("query must stop on timeout"); return nil })
        }
        let session = CollectionSession(configuration: .init(rootDirectory: root), readers: readers, secureInput: { false })
        try session.start(now: start)
        session.sampleTextInput(now: start)
        for tick in [0.1, 0.2, 0.3] { session.noteInputActivity(at: start.addingTimeInterval(tick)) }
        XCTAssertEqual(checks, 1)
        session.sampleTextInput(now: start.addingTimeInterval(1))
        session.noteInputActivity(at: start.addingTimeInterval(1.1))
        XCTAssertEqual(checks, 2)
        try session.stop(now: start.addingTimeInterval(2))
    }

    func testTimedOutURLCannotMatchAnAbsentURL() throws {
        let window = try XCTUnwrap(context(101, url: nil).observedWindow)
        let access = AccessibilityRead { true }
        XCTAssertFalse(FrontmostApplication.focusedWindowMatches(window, access: access,
            readWindow: { window.reference?.element }, readURL: { _ in
                _ = access.perform { .cannotComplete }
                return nil
            }))
        XCTAssertTrue(access.communicationFailed)
    }

    func testScrollThrottleUsesWindowIdentity() throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = CollectionSession(configuration: .init(rootDirectory: root))
        try session.start(now: start)
        for (idx, proxy) in [101, 101, 102].enumerated() {
            session.recordScroll(deltaX: 0, deltaY: -5, modifiers: [], context: context(pid_t(proxy)),
                readTarget: { .init(identifier: "target-\(idx)") }, at: start.addingTimeInterval(Double(idx) * 0.1))
        }
        try session.stop(now: start.addingTimeInterval(1))
        XCTAssertEqual(try events(root).compactMap(\.mouse?.target?.identifier), ["target-0", "target-2"])
    }
}
