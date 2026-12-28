import XCTest
@testable import ComputerHistoryCore

final class BehaviorStateEngineTests: XCTestCase {
    private let utc = TimeZone(identifier: "UTC")!

    private func makeTempRoot() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("behavior-state-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeMetrics(
        day: String,
        value: Double,
        observedMinutes: Int = 100,
        healthyMinutes: Int = 90,
        degradedSegments: Int = 0,
        sealedSegments: Int = 10,
        rhythm: [Int]? = nil,
        clicksObserved: Int = 5,
        clicksWithTarget: Int = 5,
        pasteUnavailable: Int = 0,
        nonPasteFragments: Int = 3
    ) -> BehaviorDailyMetrics {
        BehaviorDailyMetrics(
            date: day,
            timeZone: "UTC",
            coverage: BehaviorCoverageStats(
                sealedSegments: sealedSegments,
                healthySegments: sealedSegments - degradedSegments,
                degradedSegments: degradedSegments,
                healthyObservedMinutes: healthyMinutes
            ),
            activeObservationMinutes: observedMinutes,
            activeInteractionMinutes: max(1, observedMinutes / 2),
            rhythm24hObserved: rhythm ?? ([10] + Array(repeating: 0, count: 23)),
            rhythm24hInteraction: rhythm ?? ([5] + Array(repeating: 0, count: 23)),
            switchesCount: Int(value),
            withinSphereSwitches: Int(value / 2),
            crossSphereSwitches: Int(value),
            switchesPerActiveObservationHour: value,
            switchesPerActiveInteractionHour: value * 2,
            observedDwellSeconds: Double(observedMinutes * 60),
            appEntropyBits: value,
            sphereEntropyBits: value,
            undoCount: Int(value),
            undoPerActiveInteractionHour: value,
            sameControlClickBursts: Int(value),
            pingPongLoops: Int(value),
            clicksObserved: clicksObserved,
            clicksWithMatchableTarget: clicksWithTarget,
            nonPasteEditCodepoints: Int(value * 10),
            nonPasteEditFragments: nonPasteFragments,
            pasteAdjacentEdits: 0,
            pasteWindowUnavailableEdits: pasteUnavailable,
            replacementFraction: 0.1,
            microBlockCount: 2,
            longestMicroBlockSeconds: 120,
            sustainedSessionCount: 1,
            longestSustainedSessionSeconds: value,
            overnightSilenceSeconds: nil,
            overnightKnownAwaySeconds: nil
        )
    }

    private func writeJSONL(_ rows: [[String: Any]], to root: URL) throws {
        let lines = try rows.map { row -> String in
            let data = try JSONSerialization.data(withJSONObject: row)
            return String(data: data, encoding: .utf8)!
        }.joined(separator: "\n") + "\n"
        try lines.write(to: root.appendingPathComponent(BehaviorRollup.filename), atomically: true, encoding: .utf8)
    }

    func testMaturityQualityWeekendBucketingAndExactMADZScore() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = utc

        // 2026-12-23 is Wednesday (weekday).
        let targetDate = try XCTUnwrap(DateFormatting.parse("2026-12-23", pattern: "yyyy-MM-dd", timeZone: utc))
        let map: [String: BehaviorDailyMetrics] = [
            "2026-12-16": makeMetrics(day: "2026-12-16", value: 1),
            "2026-12-17": makeMetrics(day: "2026-12-17", value: 3),
            "2026-12-18": makeMetrics(day: "2026-12-18", value: 5),
            "2026-12-19": makeMetrics(day: "2026-12-19", value: 99),
            "2026-12-20": makeMetrics(day: "2026-12-20", value: 99),
            "2026-12-21": makeMetrics(day: "2026-12-21", value: 100, healthyMinutes: 20),
            "2026-12-22": makeMetrics(day: "2026-12-22", value: 100, degradedSegments: 4),
            "2026-12-23": makeMetrics(day: "2026-12-23", value: 7),
        ]

        let engine3 = BehaviorStateEngine(root: root, timeZone: utc, options: .init(minDays: 3))
        let report = engine3.score(day: "2026-12-23", targetDate: targetDate, dailyMap: map, calendar: calendar)
        XCTAssertEqual(report.bucket, "weekday")
        XCTAssertEqual(report.eligibleHistoryDays, 3)
        XCTAssertEqual(report.status, "ok")
        let entropy = try XCTUnwrap(report.metrics["app_entropy_bits"])
        XCTAssertEqual(entropy.median, 3.0)
        XCTAssertEqual(entropy.mad, 2.0)
        XCTAssertEqual(entropy.z ?? 0, 1.349, accuracy: 0.001)

        // Default minDays=7 stays cold-start insufficient_baseline honestly.
        let engine7 = BehaviorStateEngine(root: root, timeZone: utc)
        let cold = engine7.score(day: "2026-12-23", targetDate: targetDate, dailyMap: map, calendar: calendar)
        XCTAssertEqual(cold.status, "insufficient_baseline")
        XCTAssertEqual(cold.signals.first?.kind, .insufficientBaseline)

        // Weekend bucket isolates Saturday/Sunday.
        let sun = try XCTUnwrap(DateFormatting.parse("2026-12-20", pattern: "yyyy-MM-dd", timeZone: utc))
        let sunReport = BehaviorStateEngine(root: root, timeZone: utc, options: .init(minDays: 1))
            .score(day: "2026-12-20", targetDate: sun, dailyMap: map, calendar: calendar)
        XCTAssertEqual(sunReport.bucket, "weekend")
        XCTAssertEqual(sunReport.eligibleHistoryDays, 1)

        // Zero MAD and cosine edge cases.
        let zeroAt = BehaviorStateEngine.robustScore(current: 4, past: [4, 4, 4], minDays: 3, eligible: true)
        XCTAssertEqual(zeroAt.status, "zero_mad_at_median")
        XCTAssertEqual(zeroAt.z, 0.0)
        let zeroOff = BehaviorStateEngine.robustScore(current: 5, past: [4, 4, 4], minDays: 3, eligible: true)
        XCTAssertEqual(zeroOff.status, "zero_mad_off_median")
        XCTAssertNil(zeroOff.z)
        XCTAssertNil(BehaviorStateEngine.cosine([0, 0], [1, 0]))
        XCTAssertEqual(BehaviorStateEngine.cosine([0, 1], [1, 0]), 0.0)

        // Missing window/target gating yields missing_metric instead of zero.
        let ungated = makeMetrics(
            day: "2026-12-23",
            value: 7,
            clicksObserved: 5,
            clicksWithTarget: 0,
            pasteUnavailable: 2,
            nonPasteFragments: 0
        )
        var gatedMap = map
        gatedMap["2026-12-23"] = ungated
        let gatedReport = engine3.score(day: "2026-12-23", targetDate: targetDate, dailyMap: gatedMap, calendar: calendar)
        XCTAssertEqual(gatedReport.metrics["same_control_click_bursts"]?.status, "missing_metric")
        XCTAssertEqual(gatedReport.metrics["non_paste_edit_codepoints"]?.status, "missing_metric")
    }

    func testCrossSegmentCarryOverHashIsolationAndCrossTimezoneOmission() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let base = try XCTUnwrap(DateFormatting.parse("2026-12-20", pattern: "yyyy-MM-dd", timeZone: utc))
        let origin1 = Int64(base.timeIntervalSince1970 * 1_000_000)
        let origin2 = origin1 + 60_000_000

        // Segment 1 (sha256) ends with two rapid clicks on target "tok1" and a paste key.
        // Segment 2 (sha256) continues 1s later with a 3rd click on "tok1" -> 1 burst, plus ping-pong loop.
        // Segment 3 (legacy blake2b) must NOT merge click burst with sha256!
        let rows: [[String: Any]] = [
            [
                "schema_version": 1, "type": "segment", "timezone": "UTC", "hash_algorithm": "sha256",
                "segment_id": "seg-1", "origin": origin1, "order": origin1,
                "days": ["2026-12-20"], "status": "sealed", "input_health": "healthy",
                "damaged_lines": 0, "break_before": false, "break_after": false,
                "parts": [[
                    "day": "2026-12-20", "start": 0, "end": 59_000_000, "reset": false,
                    "native_minutes": [0], "interaction_minutes": [0],
                    "counts": ["clicks_observed": 2, "clicks_with_matchable_target": 2],
                    "edits": ["edited_value": 1], "edit_lengths": [[12, 1]],
                    "apps": [
                        ["com.apple.dt.Xcode", 0, 20_000_000, 1, 2],
                        ["com.google.Chrome", 30_000_000, 59_000_000, 3, 4],
                    ],
                    "blocks": [[0, 59_000_000, 4]],
                    "click_edges": [["tok1", [58_000_000, 58_500_000], [58_000_000, 58_500_000], false]],
                    "inner_click_bursts": 0,
                    "early_edits": [],
                    "late_pastes": [["winA", 58_000_000]],
                ]],
            ],
            [
                "schema_version": 1, "type": "segment", "timezone": "UTC", "hash_algorithm": "sha256",
                "segment_id": "seg-2", "origin": origin2, "order": origin2,
                "days": ["2026-12-20"], "status": "sealed", "input_health": "healthy",
                "damaged_lines": 0, "break_before": false, "break_after": false,
                "parts": [[
                    "day": "2026-12-20", "start": 0, "end": 40_000_000, "reset": false,
                    "native_minutes": [0], "interaction_minutes": [0],
                    "counts": ["clicks_observed": 1, "clicks_with_matchable_target": 1],
                    "edits": ["edited_value": 1], "edit_lengths": [[20, 1]],
                    "apps": [
                        ["com.google.Chrome", 0, 5_000_000, 1, 1],
                        ["com.apple.dt.Xcode", 10_000_000, 15_000_000, 2, 2],
                        ["com.google.Chrome", 20_000_000, 40_000_000, 3, 3],
                    ],
                    "blocks": [[0, 40_000_000, 3]],
                    "click_edges": [["tok1", [0], [0], false]],
                    "inner_click_bursts": 0,
                    "early_edits": [["winA", "winUnk", 1_000_000, 20, NSNull()]],
                    "late_pastes": [],
                ]],
            ],
            [
                "schema_version": 1, "type": "segment", "timezone": "UTC",
                "segment_id": "seg-3-legacy", "origin": origin2 + 60_000_000, "order": origin2 + 60_000_000,
                "days": ["2026-12-20"], "status": "sealed", "input_health": "healthy",
                "damaged_lines": 0, "break_before": false, "break_after": false,
                "parts": [[
                    "day": "2026-12-20", "start": 0, "end": 1_000_000, "reset": false,
                    "native_minutes": [0], "interaction_minutes": [0],
                    "counts": ["clicks_observed": 1, "clicks_with_matchable_target": 1],
                    "edits": [:], "edit_lengths": [],
                    "apps": [["com.google.Chrome", 0, 1_000_000, 1, 1]],
                    "blocks": [[0, 1_000_000, 1]],
                    "click_edges": [["tok1", [0], [0], false]],
                    "inner_click_bursts": 0,
                    "early_edits": [],
                    "late_pastes": [],
                ]],
            ],
        ]
        try writeJSONL(rows, to: root)
        let archive = BehaviorRollupReplay.loadArchive(root: root)
        let daily = try XCTUnwrap(BehaviorRollupReplay.reconstruct(
            archive: archive,
            dates: ["2026-12-20"],
            timeZone: utc
        )["2026-12-20"])
        XCTAssertEqual(daily.sameControlClickBursts, 1)
        XCTAssertEqual(daily.pingPongLoops, 1)
        XCTAssertEqual(daily.pasteAdjacentEdits, 1)
        XCTAssertEqual(daily.nonPasteEditCodepoints, 12)
        XCTAssertEqual(daily.sustainedSessionCount, 1)

        // Cross-timezone part spanning midnight in Asia/Shanghai (+08:00) must omit and flag low_coverage.
        let crossOrigin = Int64(DateFormatting.parse("2026-12-20", pattern: "yyyy-MM-dd", timeZone: utc)!
            .addingTimeInterval(15 * 3600 + 55 * 60).timeIntervalSince1970 * 1_000_000)
        try writeJSONL([[
            "schema_version": 1, "type": "segment", "timezone": "UTC", "hash_algorithm": "sha256",
            "segment_id": "cross-midnight", "origin": crossOrigin, "order": crossOrigin,
            "days": ["2026-12-20"], "status": "sealed", "input_health": "healthy",
            "damaged_lines": 0, "break_before": false, "break_after": false,
            "parts": [[
                "day": "2026-12-20", "start": 0, "end": 600_000_000, "reset": false,
                "native_minutes": [0, 9], "interaction_minutes": [0, 9],
                "counts": [:], "edits": [:], "edit_lengths": [],
                "apps": [["com.apple.dt.Xcode", 0, 600_000_000, 1, 2]],
                "blocks": [[0, 600_000_000, 2]],
                "click_edges": [], "inner_click_bursts": 0, "early_edits": [], "late_pastes": [],
            ]],
        ]], to: root)
        let shanghai = TimeZone(identifier: "Asia/Shanghai")!
        let crossReport = BehaviorStateEngine(root: root, timeZone: shanghai, options: .init(minDays: 1, minObservedMinutes: 1))
            .evaluate(day: "2026-12-20")
        XCTAssertEqual(crossReport.daily.coverage.crossTimezonePartsOmitted, 1)
        XCTAssertEqual(crossReport.quality.status, "low_coverage")
    }

    func testSelfTagCalibrationAndNoDiagnosticLanguageGuardrail() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let tag = BehaviorSelfTag(
            date: "2026-12-23",
            tag: "release_day",
            note: "集中处理发版",
            suppressDeviationInference: true
        )
        try BehaviorTagStore.set(tag, root: root)
        XCTAssertEqual(BehaviorTagStore.load(root: root)["2026-12-23"]?.tag, "release_day")

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = utc
        let targetDate = try XCTUnwrap(DateFormatting.parse("2026-12-23", pattern: "yyyy-MM-dd", timeZone: utc))
        var map: [String: BehaviorDailyMetrics] = [:]
        for offset in 1...12 {
            let d = calendar.date(byAdding: .day, value: -offset, to: targetDate)!
            let key = DateFormatting.day(d, timeZone: utc)
            map[key] = makeMetrics(day: key, value: Double(offset % 3 + 1))
        }
        map["2026-12-23"] = makeMetrics(day: "2026-12-23", value: 40)

        let engine = BehaviorStateEngine(root: root, timeZone: utc, options: .init(minDays: 3))
        let tagged = engine.score(day: "2026-12-23", targetDate: targetDate, dailyMap: map, userTag: tag, calendar: calendar)
        XCTAssertEqual(tagged.signals.first?.kind, .calibratedRoutine)
        let untagged = engine.score(day: "2026-12-23", targetDate: targetDate, dailyMap: map, userTag: nil, calendar: calendar)
        XCTAssertNotEqual(untagged.signals.first?.kind, .calibratedRoutine)

        let forbidden = ["抑郁", "焦虑", "多动", "ADHD", "depression", "anxiety", "burnout", "心理诊断"]
        for rendered in [tagged.renderText(), untagged.renderText()] {
            for word in forbidden {
                XCTAssertFalse(rendered.lowercased().contains(word.lowercased()), "Forbidden term: \(word)")
            }
        }
        try BehaviorTagStore.remove(date: "2026-12-23", root: root)
        XCTAssertNil(BehaviorTagStore.load(root: root)["2026-12-23"])
    }

    func testPrunedRollupReconstructionAfterSegmentsDeleted() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        var rows: [[String: Any]] = []
        let targetDate = try XCTUnwrap(DateFormatting.parse("2026-12-23", pattern: "yyyy-MM-dd", timeZone: utc))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = utc

        for week in 0...7 {
            let d = calendar.date(byAdding: .day, value: -7 * week, to: targetDate)!
            let label = DateFormatting.day(d, timeZone: utc)
            let origin = Int64(d.timeIntervalSince1970 * 1_000_000)
            rows.append([
                "schema_version": 1, "type": "segment", "timezone": "UTC", "hash_algorithm": "sha256",
                "segment_id": "w-\(week)", "origin": origin, "order": origin,
                "days": [label], "status": "sealed", "input_health": "healthy",
                "damaged_lines": 0, "break_before": false, "break_after": false,
                "parts": [[
                    "day": label, "start": 0, "end": 240_000_000, "reset": false,
                    "native_minutes": [0, 1, 2, 3], "interaction_minutes": [0, 1, 2, 3],
                    "counts": [:], "edits": [:], "edit_lengths": [],
                    "apps": [["com.apple.dt.Xcode", 0, 240_000_000, 1, 4]],
                    "blocks": [[0, 240_000_000, 4]],
                    "click_edges": [], "inner_click_bursts": 0, "early_edits": [], "late_pastes": [],
                ]],
            ])
        }
        try writeJSONL(rows, to: root)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("segments").path))
        let report = BehaviorStateEngine(root: root, timeZone: utc, options: .init(minObservedMinutes: 2))
            .evaluate(day: "2026-12-23")
        XCTAssertEqual(report.status, "ok")
        XCTAssertEqual(report.eligibleHistoryDays, 7)
        XCTAssertEqual(report.metrics["longest_sustained_session_seconds"]?.status, "zero_mad_at_median")
    }

    func testOfflineOutcomeSignalsClassifyTerminalEvidenceAndRejectBareClaims() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let memDir = root.appendingPathComponent("memories")
        try FileManager.default.createDirectory(at: memDir, withIntermediateDirectories: true)

        let base = Date(timeIntervalSince1970: 1_766_000_000)
        func writeMemory(_ offset: TimeInterval, title: String, recording: String) throws {
            let start = base.addingTimeInterval(offset)
            let segID = SegmentClock.segmentID(for: start)
            let name = MemoryWriter.fileName(segmentID: segID)
            let text = """
            ---
            title: \(title)
            description: 合成证据
            generation: model
            applications: [com.apple.Terminal]
            ---
            ## Memory summary
            ### 本次活动
            - **\(title)**：助手声称已经全部完成。
            ## Recording summary
            \(recording)
            """
            try text.write(to: memDir.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }

        try writeMemory(0, title: "通过验证", recording: "### Terminal\n- Build complete! (1.20s)\n- 0 failures")
        try writeMemory(600, title: "构建失败", recording: "### Xcode\n- error: cannot find type Foo in scope")
        try writeMemory(1200, title: "已发起测试", recording: "### Terminal\n- $ swift test --filter Foo")
        try writeMemory(1800, title: "纯摘要声称", recording: "### Notes\n- 编辑片段：已经完成发布")

        let signals = BehaviorOutcomeAnalyzer(root: root).analyze(endingOn: base.addingTimeInterval(3600), timeZone: utc)
        let byTitle = Dictionary(uniqueKeysWithValues: signals.map { ($0.title, $0.status) })
        XCTAssertEqual(byTitle["通过验证"], .completed)
        XCTAssertEqual(byTitle["构建失败"], .blocked)
        XCTAssertEqual(byTitle["已发起测试"], .inProgress)
        XCTAssertEqual(byTitle["纯摘要声称"], .unresolved)
    }
}
