import XCTest
@testable import ComputerHistoryCore

final class GenerationLockTests: XCTestCase {
    func testIsLockedAndIsGeneratingReflectActiveLocksWithoutCreatingFiles() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("genlock-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        XCTAssertFalse(GenerationLock.isLocked("memorize", root: root))
        XCTAssertFalse(GenerationLock.isGenerating(root: root))
        XCTAssertFalse(FileManager.default.fileExists(atPath: GenerationLock.lockURL("memorize", root: root).path))

        let memLock = try XCTUnwrap(GenerationLock.memorize(root: root))
        XCTAssertTrue(GenerationLock.isLocked("memorize", root: root))
        XCTAssertTrue(GenerationLock.isGenerating(root: root))
        memLock.release()
        XCTAssertFalse(GenerationLock.isLocked("memorize", root: root))
        XCTAssertFalse(GenerationLock.isGenerating(root: root))

        let narLock = try XCTUnwrap(GenerationLock.narrative(root: root))
        XCTAssertTrue(GenerationLock.isLocked("narrative", root: root))
        XCTAssertTrue(GenerationLock.isGenerating(root: root))
        narLock.release()
        XCTAssertFalse(GenerationLock.isGenerating(root: root))
    }
}
