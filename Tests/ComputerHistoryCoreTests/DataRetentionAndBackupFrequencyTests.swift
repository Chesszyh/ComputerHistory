import Foundation
import XCTest
@testable import ComputerHistoryCore

final class DataRetentionAndBackupFrequencyTests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cuh-retention-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func testLegacyCollectorConfigAndBackupSettingsDecodeWithSafeDefaults() throws {
        let legacyConfig = Data("""
        {
          "retention": {
            "maxTotalBytes": 1024,
            "maxAgeDays": 14,
            "unsummarizedMaxAgeDays": 7
          }
        }
        """.utf8)
        let config = try CollectorConfig.decode(from: legacyConfig)
        XCTAssertEqual(config.retention.requestsMaxAgeDays, 0)
        XCTAssertEqual(config.retention.requestsMaxTotalBytes, 0)
        XCTAssertEqual(config.retention.memoriesMaxAgeDays, 0)
        XCTAssertEqual(config.retention.reportsMaxAgeDays, 0)
        XCTAssertEqual(config.retention.behaviorRollupMaxAgeDays, 0)

        let badNegative = Data(#"{"retention":{"requestsMaxAgeDays":-1}}"#.utf8)
        XCTAssertThrowsError(try CollectorConfig.decode(from: badNegative))
        let badUnknown = Data(#"{"retention":{"unknownKey":1}}"#.utf8)
        XCTAssertThrowsError(try CollectorConfig.decode(from: badUnknown))

        let roundTrip = try CollectorConfig.decode(from: config.jsonData())
        XCTAssertEqual(roundTrip.retention.requestsMaxAgeDays, 0)

        let legacyBackup = Data(#"{"repository":"owner/private-data","enabled":true}"#.utf8)
        let backup = try JSONDecoder().decode(BackupSettings.self, from: legacyBackup)
        XCTAssertEqual(backup.frequency, .daily)

        let badBackup = Data(#"{"repository":"owner/private-data","enabled":true,"frequency":"minutely"}"#.utf8)
        XCTAssertThrowsError(try JSONDecoder().decode(BackupSettings.self, from: badBackup))
    }

    func testRequestLedgerPrunerProtectsCurrentMonthAndUpdatesBudgetIndex() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 20, hour: 12))!
        let currentMonthDate = calendar.date(from: DateComponents(year: 2026, month: 12, day: 2, hour: 10))!
        let oldMonthDate = calendar.date(from: DateComponents(year: 2026, month: 10, day: 1, hour: 10))!
        let olderMonthDate = calendar.date(from: DateComponents(year: 2026, month: 9, day: 1, hour: 10))!

        let pricing = ModelPricing(currency: "CNY", inputPerMillion: 1, cachedInputPerMillion: 0, outputPerMillion: 1)
        func saveReq(id: String, at date: Date, cost: Double, padding: Int = 100) throws {
            let record = ModelRequest(
                id: id,
                startedAt: date,
                model: "m",
                endpoint: "https://example.invalid",
                task: "10min",
                sources: [],
                status: "success",
                system: "",
                input: String(repeating: "a", count: padding),
                pricing: pricing,
                estimatedCost: cost
            )
            try record.save(root: root)
        }
        try saveReq(id: "cur-1", at: currentMonthDate, cost: 2.5, padding: 200)
        try saveReq(id: "old-oct", at: oldMonthDate, cost: 1.0, padding: 500)
        try saveReq(id: "old-sep", at: olderMonthDate, cost: 3.0, padding: 500)

        let before = try ModelBudgetIndex.totals(root: root, currency: "CNY", at: now, calendar: calendar)
        XCTAssertEqual(before.monthly, 2.5, accuracy: 0.0001)

        // 同时启用按天数（60 天）与极小容量（1 字节），验证当月请求依然受保护，旧请求被清理。
        let report = DataRetentionPruner.pruneDerived(
            rootDirectory: root,
            retention: .init(requestsMaxAgeDays: 60, requestsMaxTotalBytes: 1),
            now: now,
            calendar: calendar
        )
        XCTAssertEqual(report.removedRequests, 2)
        XCTAssertEqual(report.protectedCurrentMonthRequests, 1)
        XCTAssertTrue(report.failures.isEmpty)

        let ledger = ModelRequest.ledgerDirectory(root: root)
        XCTAssertTrue(FileManager.default.fileExists(atPath: ledger.appendingPathComponent("cur-1.json").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: ledger.appendingPathComponent("old-oct.json").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: ledger.appendingPathComponent("old-sep.json").path))

        let after = try ModelBudgetIndex.totals(root: root, currency: "CNY", at: now, calendar: calendar)
        XCTAssertEqual(after.monthly, 2.5, accuracy: 0.0001)
    }

    func testRequestLedgerPrunerProtectsLiveRunningRecord() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 20, hour: 12))!
        let oldDate = calendar.date(from: DateComponents(year: 2026, month: 8, day: 1, hour: 10))!

        let live = ModelRequest(
            id: "live-old",
            startedAt: oldDate,
            model: "m",
            endpoint: "https://example.invalid",
            task: "10min",
            sources: [],
            status: "running",
            system: "",
            input: "x",
            worker: CollectorProcessIdentity.read(pid: getpid())
        )
        try live.save(root: root)

        let report = DataRetentionPruner.pruneDerived(
            rootDirectory: root,
            retention: .init(requestsMaxAgeDays: 30),
            now: now,
            calendar: calendar
        )
        XCTAssertEqual(report.removedRequests, 0)
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: ModelRequest.ledgerDirectory(root: root).appendingPathComponent("live-old.json").path
            )
        )
    }

    func testMemoriesReportsAndRollupRetention() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 20, hour: 12))!

        let memDir = root.appendingPathComponent("memories")
        try FileManager.default.createDirectory(at: memDir, withIntermediateDirectories: true)
        let oldMem = memDir.appendingPathComponent("2026-10-01T10-00-00Z-aaaa-10min-memory-summary.md")
        let freshMem = memDir.appendingPathComponent("2026-12-18T10-00-00Z-bbbb-10min-memory-summary.md")
        let sampleMem = "---\ntitle: S\ngeneration: model\napplications: []\n---\n\nbody\n"
        try sampleMem.write(to: oldMem, atomically: true, encoding: .utf8)
        try sampleMem.write(to: freshMem, atomically: true, encoding: .utf8)

        let dailyDir = root.appendingPathComponent("reports/daily")
        let weeklyDir = root.appendingPathComponent("reports/weekly")
        let expWeeklyDir = root.appendingPathComponent("exports/weekly")
        for dir in [dailyDir, weeklyDir, expWeeklyDir] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        try "{}".write(to: dailyDir.appendingPathComponent("2026-10-01.json"), atomically: true, encoding: .utf8)
        try "{}".write(to: dailyDir.appendingPathComponent("2026-12-18.json"), atomically: true, encoding: .utf8)
        try "{}".write(to: weeklyDir.appendingPathComponent("2026-10-05.json"), atomically: true, encoding: .utf8)
        try "ok".write(to: expWeeklyDir.appendingPathComponent("2026-10-05.md"), atomically: true, encoding: .utf8)
        // 周报 2026-12-07 结束日为 2026-12-13，距 12-20 仅 7 天，保留 10 天时不应删除。
        try "{}".write(to: weeklyDir.appendingPathComponent("2026-12-07.json"), atomically: true, encoding: .utf8)

        let rollupURL = root.appendingPathComponent(BehaviorRollup.filename)
        let lines = [
            #"{"schema_version":1,"type":"away","timezone":"UTC","date":"2026-10-01","status":"present","periods":[]}"#,
            #"{"schema_version":1,"type":"away","timezone":"UTC","date":"2026-12-18","status":"present","periods":[]}"#,
        ].joined(separator: "\n") + "\n"
        try lines.write(to: rollupURL, atomically: true, encoding: .utf8)
        chmod(rollupURL.path, 0o600)

        let report = DataRetentionPruner.pruneDerived(
            rootDirectory: root,
            retention: .init(memoriesMaxAgeDays: 10, reportsMaxAgeDays: 10, behaviorRollupMaxAgeDays: 10),
            now: now,
            calendar: calendar
        )
        XCTAssertTrue(report.failures.isEmpty)
        XCTAssertEqual(report.removedMemories, 1)
        XCTAssertEqual(report.removedReports, 3)
        XCTAssertEqual(report.removedRollupLines, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldMem.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: freshMem.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: weeklyDir.appendingPathComponent("2026-12-07.json").path))
        let remainingRollup = try String(contentsOf: rollupURL, encoding: .utf8)
        XCTAssertFalse(remainingRollup.contains("2026-10-01"))
        XCTAssertTrue(remainingRollup.contains("2026-12-18"))
    }

    func testBehaviorRollupPruneAbortsOnCorruptLine() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let rollupURL = root.appendingPathComponent(BehaviorRollup.filename)
        let content = """
        {"schema_version":1,"type":"away","timezone":"UTC","date":"2026-10-01","status":"present","periods":[]}
        {not-valid-json
        """ + "\n"
        try content.write(to: rollupURL, atomically: true, encoding: .utf8)
        chmod(rollupURL.path, 0o600)

        var rollup = BehaviorRollup(root: root, timeZone: TimeZone(secondsFromGMT: 0)!)
        XCTAssertThrowsError(try rollup.prune(olderThanDays: 10, now: Date(timeIntervalSince1970: 1_800_000_000)))
        XCTAssertEqual(try String(contentsOf: rollupURL, encoding: .utf8), content)
    }

    func testBackupFrequencyShouldSkipAutomaticSync() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 28, hour: 12))!
        let thirtyMinAgo = now.addingTimeInterval(-1800)
        let twoHoursAgo = now.addingTimeInterval(-7200)
        let sevenHoursAgo = now.addingTimeInterval(-25_200)
        let yesterday = now.addingTimeInterval(-86_400)
        // 2026-12-28 为周一；2026-12-27 为上一周周日。
        let previousWeekSunday = calendar.date(from: DateComponents(year: 2026, month: 12, day: 27, hour: 23))!

        XCTAssertTrue(BackupSettings(repository: "a/b", frequency: .manual).shouldSkipAutomaticSync(lastSuccess: nil, now: now, calendar: calendar))
        XCTAssertFalse(BackupSettings(repository: "a/b", frequency: .hourly).shouldSkipAutomaticSync(lastSuccess: nil, now: now, calendar: calendar))
        XCTAssertTrue(BackupSettings(repository: "a/b", frequency: .hourly).shouldSkipAutomaticSync(lastSuccess: thirtyMinAgo, now: now, calendar: calendar))
        XCTAssertFalse(BackupSettings(repository: "a/b", frequency: .hourly).shouldSkipAutomaticSync(lastSuccess: twoHoursAgo, now: now, calendar: calendar))
        XCTAssertTrue(BackupSettings(repository: "a/b", frequency: .everySixHours).shouldSkipAutomaticSync(lastSuccess: twoHoursAgo, now: now, calendar: calendar))
        XCTAssertFalse(BackupSettings(repository: "a/b", frequency: .everySixHours).shouldSkipAutomaticSync(lastSuccess: sevenHoursAgo, now: now, calendar: calendar))
        XCTAssertTrue(BackupSettings(repository: "a/b", frequency: .daily).shouldSkipAutomaticSync(lastSuccess: sevenHoursAgo, now: now, calendar: calendar))
        XCTAssertFalse(BackupSettings(repository: "a/b", frequency: .daily).shouldSkipAutomaticSync(lastSuccess: yesterday, now: now, calendar: calendar))
        XCTAssertFalse(BackupSettings(repository: "a/b", frequency: .weekly).shouldSkipAutomaticSync(lastSuccess: previousWeekSunday, now: now, calendar: calendar))
        let laterMonday = now.addingTimeInterval(3600)
        XCTAssertTrue(BackupSettings(repository: "a/b", frequency: .weekly).shouldSkipAutomaticSync(lastSuccess: now, now: laterMonday, calendar: calendar))
    }
}
