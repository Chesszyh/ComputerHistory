import Foundation
import XCTest
@testable import ComputerHistoryCore

final class BehaviorRollupTests: XCTestCase {
    private typealias Record = [String: Any]
    private let origin = Date(timeIntervalSince1970: 1_735_689_600)
    private let app = EventStreamApp(name: "Omitted app name", bundleIdentifier: "test.app")
    private let window = EventStreamWindow(title: "Window Secret", url: "https://example.invalid/url-secret", windowID: 42)
    private let target = EventStreamAXElement(role: "AXButton", title: "Control Secret",
        description: "Control Description", value: "Control Value", placeholder: "Control Placeholder", identifier: "id/一")

    private func withRoot(_ body: (URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ch-rollup-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try body(root)
    }

    private func stamp(_ offset: TimeInterval) -> Date { origin.addingTimeInterval(offset) }

    private func event(_ kind: EventStreamEventKind, at offset: TimeInterval,
                       keyboard: EventStreamKeyboardInteraction? = nil,
                       mouse: EventStreamMouseInteraction? = nil,
                       ax: EventStreamAXTree? = nil) -> EventStreamRecord {
        .init(id: 1, timestamp: stamp(offset), kind: kind, app: app, window: window,
              mouse: mouse, keyboard: keyboard, ax: ax)
    }

    private func click(_ offset: TimeInterval, target: EventStreamAXElement?) -> EventStreamRecord {
        event(.mouseClick, at: offset, mouse: .init(button: "left", target: target))
    }

    private func segment(_ root: URL, _ events: [EventStreamRecord], aligned: TimeInterval = 0,
                         suffix: String = "", end: TimeInterval? = nil, reason: String? = nil,
                         degraded: Bool? = false, gzip: Bool = false, malformedAfter: Int? = nil,
                         count: Int? = nil, blankAfter: Int? = nil, knownFirst: Bool = true) throws -> URL {
        let id = SegmentClock.segmentID(for: stamp(aligned)) + suffix
        let directory = root.appendingPathComponent("segments/\(id)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let eventsURL = directory.appendingPathComponent("events.jsonl")
        let encoder = EventStreamJSON.makeEncoder(preservingSubseconds: true)
        var bytes = Data()
        for (index, event) in events.enumerated() {
            bytes.append(try encoder.encode(event))
            bytes.append(10)
            if blankAfter == index { bytes.append(contentsOf: [32, 9, 10]) }
            if malformedAfter == index { bytes.append(Data("bad synthetic event\n".utf8)) }
        }
        try bytes.write(to: eventsURL)
        let metadata = EventStreamMetadata(id: id, startedAt: stamp(aligned),
            endedAt: end.map(stamp), endReason: reason, eventCount: count ?? events.count,
            suppressedEventCount: 6, eventsPath: "/never-use-source-path",
            firstEventAt: knownFirst ? events.first?.timestamp : nil, inputListeningDegraded: degraded)
        try encoder.encode(metadata).write(to: directory.appendingPathComponent("metadata.json"))
        if gzip { try EventArchive.archive(directory: directory) }
        return directory
    }

    private func archive(_ root: URL) -> URL { root.appendingPathComponent(BehaviorRollup.filename) }

    private func rows(_ root: URL, type: String? = nil) throws -> [Record] {
        try Data(contentsOf: archive(root)).split(separator: 10).map {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0)) as? Record)
        }.filter { type == nil || $0["type"] as? String == type }
    }

    private func part(_ row: Record, at index: Int = 0) throws -> Record {
        let parts = try XCTUnwrap(row["parts"] as? [Record])
        return try XCTUnwrap(parts.indices.contains(index) ? parts[index] : nil)
    }

    func testPlainAndGzipSameBucketOrderCrossSegmentEvidenceAndNoText() throws {
        try withRoot { root in
            let laterID = "_00000000-0000-0000-0000-000000000001"
            let earlierID = "_FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF"
            let early = try segment(root, [
                event(.windowChanged, at: 1, ax: .init(mode: .fullTree, renderedLines: ["AX Secret"], source: "window_ocr")),
                event(.windowChanged, at: 2, ax: .init(mode: .fullTree, renderedLines: ["OCR Secret"], source: "window_ocr")),
                click(50, target: target), click(51, target: target), click(52, target: target),
                event(.keyboardShortcut, at: 56, keyboard: .init(keyEquivalent: "Z", modifiers: ["command"])),
                event(.keyboardShortcut, at: 59.123456, keyboard: .init(keyEquivalent: "V", modifiers: ["command"])),
            ], suffix: earlierID, end: 60, knownFirst: false)
            let source = early.appendingPathComponent("events.jsonl")
            let sourceText = try String(contentsOf: source, encoding: .utf8)
            try Data(sourceText.replacingOccurrences(of: "59.123", with: "59.123456").utf8).write(to: source)
            let late = try segment(root, [
                event(.keyboardTextInput, at: 61, keyboard: .init(text: "Body Secret", textEvidence: .editedValue,
                    textReplaces: ["previous-secret"], target: target)),
                event(.keyboardTextInput, at: 69, keyboard: .init(text: "e\u{301}👩‍💻", textEvidence: .editedValue)),
                event(.keyboardShortcut, at: 70, keyboard: .init(keyEquivalent: "v", modifiers: ["command"])),
                event(.keyboardTextInput, at: 72, keyboard: .init(text: "Pasted Secret", textEvidence: .editedValue)),
                event(.keyboardTextInput, at: 73, keyboard: .init(text: "Uncertain Secret",
                    textEvidence: .uncertainValueChange)),
                click(80, target: target), click(81, target: .init(role: "AXButton", value: "Only Value Secret")),
                click(82, target: target), click(83, target: nil),
            ], suffix: laterID, end: 90, gzip: true)

            var rollup = BehaviorRollup(root: root, timeZone: .gmt)
            let added = try rollup.append()
            XCTAssertEqual(added.sealedSegmentsAppended, 2)
            XCTAssertEqual(added.awayDaysAppended, 2)
            let records = try rows(root, type: "segment")
            XCTAssertEqual(records.compactMap { $0["segment_id"] as? String },
                           [early.lastPathComponent, late.lastPathComponent])
            XCTAssertEqual(records.compactMap { $0["order"] as? Int64 }, [1_735_689_601_000_000, 1_735_689_661_000_000])
            XCTAssertEqual(records[0]["last_interaction_at"] as? String, "2025-01-01T00:00:59.123456Z")
            XCTAssertEqual(records[0]["hash_algorithm"] as? String, "sha256")
            XCTAssertEqual(records[0]["suppressed_events"] as? Int, 6)
            XCTAssertEqual(records[0]["input_health"] as? String, "healthy")
            XCTAssertEqual(records[0]["break_after"] as? Bool, false)
            XCTAssertEqual(records[1]["break_before"] as? Bool, false)

            let first = try part(records[0]), second = try part(records[1])
            XCTAssertEqual(first["blocks"] as? [[Int64]], [[50_000_000, 59_123_456, 5, 3, 7]])
            XCTAssertEqual(second["blocks"] as? [[Int64]], [[61_000_000, 83_000_000, 8, 1, 9]])
            XCTAssertEqual(first["inner_click_bursts"] as? Int, 0)
            XCTAssertEqual((first["click_edges"] as? [[Any]])?.first?.last as? Bool, true)
            XCTAssertEqual(second["inner_click_bursts"] as? Int, 0)
            for edge in try XCTUnwrap(second["click_edges"] as? [[Any]]) { XCTAssertEqual(edge.last as? Bool, false) }
            let firstCounts = try XCTUnwrap(first["counts"] as? [String: Int])
            XCTAssertEqual(firstCounts["undo"], 1)
            XCTAssertEqual(firstCounts["paste_shortcuts_with_window"], 1)
            let secondCounts = try XCTUnwrap(second["counts"] as? [String: Int])
            XCTAssertEqual(secondCounts["paste_adjacent_edits"], 1)
            XCTAssertEqual(secondCounts["replacements"], 1)
            XCTAssertEqual(secondCounts["clicks_with_matchable_target"], 2)
            XCTAssertEqual(second["edit_lengths"] as? [[Int]], [[5, 1], [11, 1]])
            let latePaste = try XCTUnwrap((first["late_pastes"] as? [[Any]])?.first)
            let earlyEdit = try XCTUnwrap((second["early_edits"] as? [[Any]])?.first)
            XCTAssertEqual(latePaste.first as? String, "ba81a739d4e915d5818b2c51f08aa1c5")
            XCTAssertEqual(earlyEdit.first as? String, latePaste.first as? String)
            XCTAssertEqual(try BehaviorRollup.token(["test.app", 42, "AXButton", "id/一", "Control Secret", "Control Description"]),
                           "fa575f189eabf4ef63d902d8d2ac3440")

            let data = try Data(contentsOf: archive(root))
            let text = String(decoding: data, as: UTF8.self)
            for secret in ["Window Secret", "url-secret", "AX Secret", "OCR Secret", "Control Secret", "id/一",
                           "Control Value", "Control Description", "Control Placeholder", "Body Secret",
                           "Pasted Secret", "Uncertain Secret", "previous-secret", "Only Value Secret", "Omitted app name",
                           "never-use-source-path"] {
                XCTAssertFalse(text.contains(secret), secret)
            }
            let repeated = try rollup.append()
            XCTAssertEqual(repeated.sealedSegmentsAppended, 0)
            XCTAssertEqual(repeated.archivedSegmentsSkipped, 2)
            XCTAssertEqual(repeated.awayDaysAppended, 0)
            XCTAssertEqual(try Data(contentsOf: archive(root)), data)
            let attributes = try FileManager.default.attributesOfItem(atPath: archive(root).path)
            XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
        }
    }

    func testIncompleteTailRecoversButCompleteCorruptionFailsWithLineNumber() throws {
        try withRoot { root in
            _ = try segment(root, [click(1, target: target)], end: 2)
            var rollup = BehaviorRollup(root: root, timeZone: .gmt)
            _ = try rollup.append()
            let complete = try Data(contentsOf: archive(root))
            try (complete + Data("{\"schema_version\"".utf8)).write(to: archive(root))
            XCTAssertEqual(try rollup.append().archivedSegmentsSkipped, 1)
            XCTAssertEqual(try Data(contentsOf: archive(root)), complete)
            let corrupt = complete + Data("{\"type\":\"segment\"}\n".utf8)
            try corrupt.write(to: archive(root))
            XCTAssertThrowsError(try rollup.append()) { XCTAssertTrue($0.localizedDescription.contains("第 4 行")) }
            XCTAssertEqual(try Data(contentsOf: archive(root)), corrupt)
        }
    }

    func testMixedTimeZonesAndLegacyUnavailableRowsAllowSealedUpgrade() throws {
        try withRoot { root in
            let first = try segment(root, [click(1, target: target)], end: 2)
            let second = try segment(root, [click(601, target: target)], aligned: 600)
            let legacyRows = ["unsealed", "unreadable"].map { status in
                "{\"schema_version\":1,\"type\":\"segment\",\"timezone\":\"America/Los_Angeles\",\"status\":\"\(status)\",\"segment_id\":\"\(second.lastPathComponent)\"}\n"
            }.joined()
            try Data(legacyRows.utf8).write(to: archive(root))
            try Data("""
            {"periods":[{"start":"2024-12-31T23:59:58Z","end":"2025-01-01T00:00:01Z","reason":"locked"}]}
            """.utf8).write(to: root.appendingPathComponent("away.json"))
            var utc = BehaviorRollup(root: root, timeZone: .gmt)
            XCTAssertEqual(try utc.append().sealedSegmentsAppended, 1)
            _ = try segment(root, [click(601, target: target)], aligned: 600, end: 602)
            let shanghai = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
            var local = BehaviorRollup(root: root, timeZone: shanghai)
            let appended = try local.append()
            XCTAssertEqual(appended.archivedSegmentsSkipped, 1)
            XCTAssertEqual(appended.sealedSegmentsAppended, 1)
            let segments = try rows(root, type: "segment").filter { $0["status"] as? String == "sealed" }
            XCTAssertEqual(segments.compactMap { $0["segment_id"] as? String }, [first.lastPathComponent, second.lastPathComponent])
            XCTAssertEqual(segments.compactMap { $0["timezone"] as? String }, [TimeZone.gmt.identifier, shanghai.identifier])
            let day = try rows(root, type: "away").filter { $0["date"] as? String == "2025-01-01" }
            XCTAssertEqual(day.count, 2)
            XCTAssertEqual((day[0]["periods"] as? [[Any]])?.first?[0] as? Int64, 1_735_689_600_000_000)
            XCTAssertEqual((day[1]["periods"] as? [[Any]])?.first?[0] as? Int64, 1_735_689_598_000_000)
            XCTAssertEqual(try local.append().awayDaysAppended, 0)
        }
    }

    func testPhysicalLinesResetOnDamageAndReportDamagedSources() throws {
        try withRoot { root in
            let damaged = try segment(root, [
                event(.sessionStarted, at: 1), click(2, target: target), click(3, target: target),
                event(.sessionEnded, at: 4),
            ], end: 5, reason: "stopped", degraded: true, malformedAfter: 1, blankAfter: 1)
            var rollup = BehaviorRollup(root: root, timeZone: .gmt)
            XCTAssertThrowsError(try rollup.append()) {
                XCTAssertTrue($0.localizedDescription.contains(damaged.lastPathComponent))
                XCTAssertTrue($0.localizedDescription.contains("第 4 行"))
            }
            let record = try XCTUnwrap(rows(root, type: "segment").first)
            XCTAssertEqual(record["damaged_lines"] as? Int, 1)
            XCTAssertEqual(record["input_health"] as? String, "degraded")
            for key in ["starts_with_session_boundary", "ends_with_session_boundary", "break_before", "break_after"] {
                XCTAssertEqual(record[key] as? Bool, true, key)
            }
            XCTAssertEqual(try part(record)["blocks"] as? [[Int]], [[2_000_000, 2_000_000, 1, 2, 2]])
            XCTAssertEqual(try part(record, at: 1)["blocks"] as? [[Int]], [[3_000_000, 3_000_000, 1, 5, 5]])
            XCTAssertEqual(try part(record, at: 1)["reset"] as? Bool, true)
        }
    }

    func testAwayUpdateSurvivesSourceRemovalAndBreaksContinuity() throws {
        try withRoot { root in
            _ = try segment(root, [click(10, target: target), click(50, target: target)], end: 60)
            let source = root.appendingPathComponent("away.json")
            try Data("""
            {"periods":[{"start":"2025-01-01T00:00:20Z","end":"2025-01-01T00:00:40Z","reason":"locked"}],
             "startedAt":"2025-01-01T00:01:00Z","startedReason":"idle"}
            """.utf8).write(to: source)
            var rollup = BehaviorRollup(root: root, timeZone: .gmt)
            XCTAssertEqual(try rollup.append(now: stamp(70)).sealedSegmentsAppended, 1)
            let record = try XCTUnwrap(rows(root, type: "segment").first)
            XCTAssertEqual(try part(record, at: 1)["reset"] as? Bool, true)

            try Data("""
            {"periods":[{"start":"2025-01-01T00:01:00Z","end":"2025-01-01T00:01:30Z","reason":"idle"}]}
            """.utf8).write(to: source)
            XCTAssertEqual(try rollup.append(now: stamp(100)).awayDaysAppended, 1)
            let day = try XCTUnwrap(rows(root, type: "away").last)
            let periods = try XCTUnwrap(day["periods"] as? [[Any]])
            XCTAssertEqual(periods.compactMap { $0[2] as? String }, ["locked", "idle"])
            XCTAssertEqual(periods.compactMap { $0[1] as? Int64 },
                           [BehaviorRollup.tick(stamp(40)), BehaviorRollup.tick(stamp(90))])
            try FileManager.default.removeItem(at: source)
            XCTAssertEqual(try rollup.append(now: stamp(110)).awayDaysAppended, 0)
        }
    }

    func testUnreadableGzipAndMetadataAreRetriedAndSymlinkIsRejected() throws {
        try withRoot { root in
            let directory = try segment(root, [click(1, target: target)], end: 2, gzip: true)
            let compressed = directory.appendingPathComponent("events.jsonl.gz")
            let good = try Data(contentsOf: compressed)
            try Data("not a gzip".utf8).write(to: compressed)
            var rollup = BehaviorRollup(root: root)
            XCTAssertThrowsError(try rollup.append())
            XCTAssertTrue(try rows(root, type: "segment").isEmpty)
            try good.write(to: compressed)
            let metadata = directory.appendingPathComponent("metadata.json")
            let original = try Data(contentsOf: metadata)
            try Data("{malformed".utf8).write(to: metadata)
            XCTAssertThrowsError(try rollup.append()) { XCTAssertTrue($0.localizedDescription.contains("metadata.json")) }
            try original.write(to: metadata)
            let other = root.appendingPathComponent("other.jsonl")
            try FileManager.default.moveItem(at: archive(root), to: other)
            try FileManager.default.createSymbolicLink(at: archive(root), withDestinationURL: other)
            XCTAssertThrowsError(try rollup.append())
            XCTAssertTrue(try Data(contentsOf: other).isEmpty)
            try FileManager.default.removeItem(at: archive(root))
            XCTAssertEqual(try rollup.append().sealedSegmentsAppended, 1)
        }
    }

    func testPruningArchivesOnlyDeletionCandidatesAndWarnsWithoutBlockingDeletion() throws {
        for corrupt in [false, true] {
            try withRoot { root in
                let oldest = try segment(root, [click(1, target: target)], end: 2, gzip: true)
                let newer = try segment(root, [click(601, target: target)], aligned: 600, end: 602)
                let active = try segment(root, [click(1201, target: target)], aligned: 1200)
                if corrupt { try Data("corrupt\n".utf8).write(to: archive(root)) }
                let retained = [newer, active]
                let bytes = try retained.flatMap { try FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil) }
                    .reduce(0) { $0 + (try Data(contentsOf: $1)).count }
                let report = SegmentPruner.prune(rootDirectory: root,
                    retention: .init(maxTotalBytes: bytes, maxAgeDays: 0), now: stamp(1202),
                    activeSegmentID: active.lastPathComponent)
                XCTAssertEqual(report.removedSegments, 1)
                XCTAssertGreaterThan(report.freedBytes, 0)
                XCTAssertFalse(FileManager.default.fileExists(atPath: oldest.path))
                XCTAssertTrue(retained.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
                if corrupt {
                    XCTAssertEqual(report.failures.map(\.operation), [.behaviorRollup])
                } else {
                    XCTAssertTrue(report.failures.isEmpty)
                    XCTAssertEqual(try rows(root, type: "segment").compactMap { $0["segment_id"] as? String },
                                   [oldest.lastPathComponent])
                }
            }
        }
    }
}
