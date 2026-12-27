import XCTest
@testable import ComputerHistoryCore

final class SensitiveTextRedactorTests: XCTestCase {
    func testBuiltinRulesRedactKeysTokensAndPreservePrefixes() {
        let sample = [
            "openai sk-proj-1234567890abcdefghijklmnop",
            "gh ghp_1234567890abcdefghijklmnop",
            "aws AKIAIOSFODNN7EXAMPLE end",
            "Authorization: Bearer abcdefghijklmnopqrstuvwxyz1234.",
            "jwt eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.dozjgNryP4J3jVmNHl0w5N_XgL0n3I9PlFUP0THsR8U",
            #"{"token": "mySuperSecretToken12345", "password": "correct horse battery"}"#,
            "ssn 123-45-6789",
            "-----BEGIN RSA PRIVATE KEY-----\nMIIEowIBAAKCAQEA\n-----END RSA PRIVATE KEY-----",
        ].joined(separator: "\n")

        let result = SensitiveTextRedactor.default.redactWithCount(sample)
        let text = result?.text ?? ""
        XCTAssertGreaterThanOrEqual(result?.count ?? 0, 8)
        XCTAssertFalse(text.contains("sk-proj-1234567890"))
        XCTAssertFalse(text.contains("ghp_1234567890"))
        XCTAssertFalse(text.contains("AKIAIOSFODNN7EXAMPLE"))
        XCTAssertTrue(text.contains("Bearer [REDACTED_BEARER_TOKEN]."))
        XCTAssertFalse(text.contains("eyJhbGciOiJIUzI1NiJ9"))
        XCTAssertTrue(text.contains(#""token": "[REDACTED_SECRET]""#))
        XCTAssertFalse(text.contains("123-45-6789"))
        XCTAssertTrue(text.contains("[REDACTED_PRIVATE_KEY]"))
    }

    func testCreditCardBINAndLuhnToggle() {
        let validVisa = "4532 0151 1283 0366"
        let badLuhnVisa = "4532 0151 1283 0367"
        let orderNumber = "1234567890123456"

        let strict = SensitiveTextRedactor(config: .init(strictCardLuhn: true))
        XCTAssertEqual(strict.redact(validVisa), "[REDACTED_CREDIT_CARD]")
        XCTAssertEqual(strict.redact(badLuhnVisa), badLuhnVisa)
        XCTAssertEqual(strict.redact(orderNumber), orderNumber)

        let loose = SensitiveTextRedactor(config: .init(strictCardLuhn: false))
        XCTAssertEqual(loose.redact(badLuhnVisa), "[REDACTED_CREDIT_CARD]")
        XCTAssertEqual(loose.redact(orderNumber), orderNumber)
    }

    func testZeroMatchFastPathReturnsUnchangedUTF8() throws {
        let payload = Data(#"{"id":1,"kind":"window.changed","ax":{"mode":"fullTree","text":"普通中文界面标题"}}"#.utf8)
        let result = try XCTUnwrap(SensitiveTextRedactor.default.redactUTF8(payload))
        XCTAssertEqual(result.count, 0)
        XCTAssertEqual(result.data, payload)
    }

    func testCustomRulesValidateAndFailClosed() {
        let badJSON = Data(#"{"redaction":{"customRules":["[unclosed"]}}"#.utf8)
        XCTAssertThrowsError(try CollectorConfig.decode(from: badJSON))

        let badRedactor = SensitiveTextRedactor(config: .init(enabled: true, customRules: ["[unclosed"]))
        XCTAssertTrue(badRedactor.hasInvalidCustomRule)
        XCTAssertNil(badRedactor.redact("hello world"))
        XCTAssertNil(badRedactor.redactUTF8(Data("hello world".utf8)))

        let validRedactor = SensitiveTextRedactor(config: .init(enabled: true, customRules: ["SECRET-\\d+"]))
        XCTAssertEqual(validRedactor.redact("code SECRET-42 ok"), "code [REDACTED_CUSTOM] ok")
    }

    func testSanitizeErrorURLsStripsQueryParameters() {
        let raw = "HTTP 401 from https://relay.example.com/v1/chat?api_key=sk-secret123&foo=bar failed"
        let cleaned = SensitiveTextRedactor.sanitizeErrorURLs(raw)
        XCTAssertEqual(cleaned, "HTTP 401 from https://relay.example.com/v1/chat?<redacted> failed")
    }

    func testCollectionSessionAndSegmentWriterRedactPersistedEvents() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("redact-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let session = CollectionSession(configuration: .init(rootDirectory: root))
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        try session.start(now: now)
        let app = EventStreamApp(name: "Editor", processIdentifier: 10, bundleIdentifier: "test.editor")
        session.recordSnapshot(
            roots: [.init(id: 1, text: "文本", detailText: "Value: key=sk-proj-abcdefghijklmnopqrstuvwxyz123")],
            context: .init(app: app, window: .init(title: "Secret sk-1234567890abcdefghijklmnop", windowID: 1)),
            now: now
        )
        try session.stop(now: now.addingTimeInterval(2))
        let segDir = root.appendingPathComponent("segments")
        let files = try FileManager.default.contentsOfDirectory(at: segDir, includingPropertiesForKeys: nil)
        let raw = try String(contentsOf: files[0].appendingPathComponent("events.jsonl"), encoding: .utf8)
        XCTAssertFalse(raw.contains("sk-proj-abcdefghijklmnopqrstuvwxyz"))
        XCTAssertTrue(raw.contains("[REDACTED_API_KEY]"))
    }
}
