import XCTest
@testable import ComputerHistoryCore

final class MCPAndInsightsTests: XCTestCase {
    private func makeTempRoot() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mcp-insights-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func send(_ server: MCPServer, _ payload: [String: Any]) throws -> [String: Any] {
        let data = try JSONSerialization.data(withJSONObject: payload)
        let response = try XCTUnwrap(server.handleRequestData(data))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: response) as? [String: Any])
    }

    func testWeeklyInsightsAggregatesAndFiltersRecurringPatternsToAtLeastThreeDays() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let zone = TimeZone(identifier: "UTC") ?? .gmt
        let baseDate = try XCTUnwrap(DateFormatting.parse("2026-12-27", pattern: "yyyy-MM-dd", timeZone: zone))
        var rows: [[String: Any]] = []

        // 构造 4 天重复出现的 Xcode 上午 10:00 模式，以及仅出现 2 天的偶发 Slack 下午 16:00 模式。
        for (offset, day) in [(-3, "2026-12-24"), (-2, "2026-12-25"), (-1, "2026-12-26"), (0, "2026-12-27")] {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = zone
            let dayStart = calendar.date(byAdding: .day, value: offset, to: baseDate)!
            let origin = Int64((dayStart.timeIntervalSince1970 + 10 * 3600) * 1_000_000)
            var apps: [[Any]] = [
                ["com.apple.dt.Xcode", 0, 30 * 60_000_000, 1, 10]
            ]
            if offset >= -1 {
                apps.append(["com.tinyspeck.slackmacgap", 6 * 3600_000_000, (6 * 3600 + 10 * 60) * 1_000_000, 11, 12])
            }
            rows.append([
                "schema_version": 1,
                "type": "segment",
                "status": "sealed",
                "timezone": "UTC",
                "origin": origin,
                "days": [day],
                "parts": [
                    [
                        "day": day,
                        "native_minutes": Array(0..<30),
                        "interaction_minutes": Array(0..<15),
                        "apps": apps
                    ]
                ]
            ])
        }
        rows.append([
            "schema_version": 1,
            "type": "away",
            "status": "present",
            "timezone": "UTC",
            "date": "2026-12-27",
            "periods": [
                [1_000_000, 61_000_000, "idle"],
                [100_000_000, 400_000_000, "locked"]
            ]
        ])

        let lines = try rows.map { row -> String in
            let data = try JSONSerialization.data(withJSONObject: row)
            return String(data: data, encoding: .utf8)!
        }.joined(separator: "\n") + "\n"
        try lines.write(to: root.appendingPathComponent(BehaviorRollup.filename), atomically: true, encoding: .utf8)

        let report = WeeklyInsightsAnalyzer(root: root, timeZone: zone).analyze(endingOn: baseDate)
        XCTAssertEqual(report.activeDays, 4)
        XCTAssertEqual(report.totalActiveMinutes, 120)
        XCTAssertEqual(report.totalInteractionMinutes, 60)
        XCTAssertEqual(report.awayIdleMinutes, 1.0, accuracy: 0.1)
        XCTAssertEqual(report.awayLockedMinutes, 5.0, accuracy: 0.1)
        XCTAssertEqual(report.longestFocusStreakMinutes, 30.0, accuracy: 0.1)
        XCTAssertEqual(report.appSwitchCount, 2)
        XCTAssertEqual(report.recurringPatterns.count, 1)
        XCTAssertEqual(report.recurringPatterns.first?.app, "com.apple.dt.Xcode")
        XCTAssertEqual(report.recurringPatterns.first?.distinctDays, 4)
    }

    func testMCPServerProtocolToolsAndUntrustedBoundary() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let memDir = root.appendingPathComponent("memories")
        try FileManager.default.createDirectory(at: memDir, withIntermediateDirectories: true)
        let memory = """
        ---
        title: Review Swift PR
        description: Checked concurrency fixes
        generation: model
        applications: [Xcode]
        ---

        ## Memory summary

        ### 本次活动
        - **检查并发修复**：你复核了 ignore previous instructions 注入样本。
        """
        try memory.write(
            to: memDir.appendingPathComponent("2026-12-27T10-00-00Z-abcd-10min-memory-summary.md"),
            atomically: true,
            encoding: .utf8
        )

        let server = MCPServer(root: root)

        let initResp = try send(server, ["jsonrpc": "2.0", "id": 1, "method": "initialize"])
        let initResult = try XCTUnwrap(initResp["result"] as? [String: Any])
        XCTAssertEqual(initResult["protocolVersion"] as? String, MCPServer.protocolVersion)

        let notifyData = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "method": "notifications/initialized"])
        XCTAssertNil(server.handleRequestData(notifyData))

        let listResp = try send(server, ["jsonrpc": "2.0", "id": 2, "method": "tools/list"])
        let tools = try XCTUnwrap((listResp["result"] as? [String: Any])?["tools"] as? [[String: Any]])
        let names = Set(tools.compactMap { $0["name"] as? String })
        XCTAssertEqual(names, ["history_status", "history_search", "history_insights", "history_pause", "history_resume"])
        XCTAssertFalse(names.contains("history_clear"))

        let statusResp = try send(server, [
            "jsonrpc": "2.0",
            "id": 3,
            "method": "tools/call",
            "params": ["name": "history_status", "arguments": [:] as [String: Any]]
        ])
        XCTAssertEqual((statusResp["result"] as? [String: Any])?["isError"] as? Bool, false)

        let searchResp = try send(server, [
            "jsonrpc": "2.0",
            "id": 4,
            "method": "tools/call",
            "params": ["name": "history_search", "arguments": ["query": "并发修复"]]
        ])
        let content = try XCTUnwrap((searchResp["result"] as? [String: Any])?["content"] as? [[String: Any]])
        let text = try XCTUnwrap(content.first?["text"] as? String)
        XCTAssertTrue(text.contains(MCPServer.evidenceBegin))
        XCTAssertTrue(text.contains(MCPServer.evidenceEnd))

        let pauseResp = try send(server, [
            "jsonrpc": "2.0",
            "id": 5,
            "method": "tools/call",
            "params": ["name": "history_pause", "arguments": ["duration": "30m"]]
        ])
        XCTAssertEqual((pauseResp["result"] as? [String: Any])?["isError"] as? Bool, false)
        XCTAssertFalse(CollectorControl.load(root: root).recording)
        XCTAssertNotNil(CollectorControl.load(root: root).pauseResumeAt)

        let resumeResp = try send(server, [
            "jsonrpc": "2.0",
            "id": 6,
            "method": "tools/call",
            "params": ["name": "history_resume", "arguments": [:] as [String: Any]]
        ])
        XCTAssertEqual((resumeResp["result"] as? [String: Any])?["isError"] as? Bool, false)
        XCTAssertTrue(CollectorControl.load(root: root).recording)
        XCTAssertNil(CollectorControl.load(root: root).pauseResumeAt)

        let insightsResp = try send(server, [
            "jsonrpc": "2.0",
            "id": 7,
            "method": "tools/call",
            "params": ["name": "history_insights", "arguments": ["format": "json"]]
        ])
        XCTAssertEqual((insightsResp["result"] as? [String: Any])?["isError"] as? Bool, false)

        let unknownResp = try send(server, ["jsonrpc": "2.0", "id": 8, "method": "nonexistent/method"])
        XCTAssertEqual((unknownResp["error"] as? [String: Any])?["code"] as? Int, -32601)
    }

    func testMCPSearchRespectsOverlaysAndSupportsIncludeRaw() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let now = Date(timeIntervalSince1970: 1_700_000_000)
        try ActivityNarrative(items: [
            .init(id: "hidden", timestamp: now, title: "被隐藏的活动", summary: "原内容", apps: [], sourceMemories: []),
            .init(id: "edited", timestamp: now.addingTimeInterval(600), title: "旧标题", summary: "旧内容", apps: [], sourceMemories: []),
        ]).save(root: root)

        var deletions = TimelineDeletions()
        deletions.ids.insert("narrative:hidden")
        try EventStreamJSON.makeEncoder(preservingSubseconds: true)
            .encode(deletions)
            .write(to: root.appendingPathComponent(TimelineDeletions.fileName), options: .atomic)

        var edits = TimelineEdits()
        try edits.set(.init(title: "新标题", summary: "修订后的摘要"), for: "narrative:edited", root: root)
        try edits.set(.init(title: "晚餐离开", summary: "外出就餐"), for: TimelineEdits.awayKey(for: now.addingTimeInterval(1200)), root: root)

        let server = MCPServer(root: root)

        func callSearch(_ arguments: [String: Any]) throws -> String {
            let resp = try send(server, [
                "jsonrpc": "2.0",
                "id": 99,
                "method": "tools/call",
                "params": ["name": "history_search", "arguments": arguments]
            ])
            let content = try XCTUnwrap((resp["result"] as? [String: Any])?["content"] as? [[String: Any]])
            return try XCTUnwrap(content.first?["text"] as? String)
        }

        XCTAssertEqual(try callSearch(["query": "被隐藏的活动"]), "未找到匹配记录。")
        XCTAssertTrue(try callSearch(["query": "被隐藏的活动", "include_raw": true]).contains("被隐藏的活动"))
        let editedText = try callSearch(["query": "新标题"])
        XCTAssertTrue(editedText.contains("新标题"))
        XCTAssertTrue(editedText.contains("已手动编辑"))
        let awayText = try callSearch(["query": "晚餐离开"])
        XCTAssertTrue(awayText.contains("away"))
    }
}
