import XCTest
@testable import ComputerHistoryCore

final class DiagnosticLedgerTests: XCTestCase {
    func testReceiptMergesMonotonicallyAndUsesMinuteStamp() {
        XCTAssertEqual(DiagnosticReceipt.ok.merged(with: .unknown), .unknown)
        XCTAssertEqual(DiagnosticReceipt.unknown.merged(with: .failed), .failed)
        XCTAssertEqual(DiagnosticReceipt.failed.merged(with: .ok), .failed)

        let date = Date(timeIntervalSince1970: 1_800_000_045)
        let entry = DiagnosticEntry(at: date, waypoint: .ocrRead, receipt: .ok)
        XCTAssertEqual(entry.minute.count, 17)
        XCTAssertTrue(entry.minute.hasSuffix("Z"))
        XCTAssertEqual(entry.line, "\(entry.minute)  ocr_read ✓")
    }

    func testLedgerPersistsBoundedClosedVocabularyAndReportOmitsSecrets() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("diag-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let writer = try SegmentWriter(rootDirectoryURL: root, start: Date())
        try writer.append(.init(
            id: 1,
            timestamp: Date(),
            kind: .windowChanged,
            app: .init(name: "SecretApp", bundleIdentifier: "com.secret.app"),
            window: .init(title: "TOP_SECRET_WINDOW_TITLE", url: "https://private.example.test/doc")
        ))
        try writer.close(endedAt: Date())

        DiagnosticLedger.append(waypoint: .collectorStart, receipt: .ok, root: root)
        DiagnosticLedger.append(waypoint: .ocrTimeout, receipt: .failed, root: root)

        let report = DiagnosticReport.render(root: root)
        XCTAssertTrue(report.contains("版本：\(AppVersion.version)"))
        XCTAssertTrue(report.contains("collector_start ✓"))
        XCTAssertTrue(report.contains("ocr_timeout !"))
        XCTAssertFalse(report.contains("TOP_SECRET_WINDOW_TITLE"))
        XCTAssertFalse(report.contains("private.example.test"))
        XCTAssertFalse(report.contains(root.path))

        // 验证传入 cachedStatusData 时直接复用该概况且不漏字段。
        let cached = CollectorStatus.DataStats(
            segmentCount: 42,
            eventCount: 12345,
            eventCountIncomplete: false,
            bytes: 10 * 1_048_576,
            earliest: nil,
            latest: nil,
            lastWriteAt: nil,
            sealedSegmentIDs: []
        )
        let cachedReport = DiagnosticReport.render(root: root, cachedStatusData: cached)
        XCTAssertTrue(cachedReport.contains("segments=42 events=12345 incomplete=false"))
        XCTAssertTrue(cachedReport.contains("占用空间：10 MiB"))
    }

    func testLedgerAppendAndTrimOverThreshold() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("diag-trim-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let totalWrites = 1300
        for idx in 0..<totalWrites {
            DiagnosticLedger.append(
                waypoint: .axRead,
                receipt: idx.isMultiple(of: 2) ? .ok : .failed,
                root: root,
                at: Date(timeIntervalSince1970: 1_800_000_000 + Double(idx * 60))
            )
        }
        let entries = DiagnosticLedger.load(root: root)
        XCTAssertLessThan(entries.count, totalWrites)
        XCTAssertGreaterThanOrEqual(entries.count, DiagnosticLedger.maxEntries)
        let size = (try? Data(contentsOf: DiagnosticLedger.fileURL(root: root)).count) ?? 0
        XCTAssertLessThanOrEqual(size, DiagnosticLedger.trimThresholdBytes)
    }
}
