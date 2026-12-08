import Foundation
import XCTest
@testable import ComputerHistoryCore

final class AccessibilityActivationTests: XCTestCase {
    func testKnownChromiumBundleIdentifiersRequestEnhancedAccessibility() {
        for identifier in ["com.google.Chrome", "org.chromium.Chromium", "com.microsoft.edgemac",
                           "com.brave.Browser", "company.thebrowser.Browser", "com.vivaldi.Vivaldi",
                           "com.operasoftware.Opera"] {
            XCTAssertEqual(AccessibilityActivation.activationAttribute(bundleIdentifier: identifier, bundleURL: nil),
                           "AXEnhancedUserInterface", identifier)
        }
    }

    func testEmbeddedFrameworksSelectOnlyTheMatchingActivationAttribute() throws {
        let fixtures: [(name: String, directories: [String], identifier: String?, attribute: String?)] = [
            ("Chrome", ["Google Chrome Framework.framework"], nil, "AXEnhancedUserInterface"),
            ("Chromium", ["Chromium Framework.framework"], "test.chromium", "AXEnhancedUserInterface"),
            ("CEF with renderer", ["Chromium Embedded Framework.framework", "Fixture Helper (Renderer).app"],
             "test.cef", "AXEnhancedUserInterface"),
            ("Standard Electron", ["Electron Framework.framework", "Chromium Framework.framework"], "com.google.Chrome",
             "AXManualAccessibility"),
            ("Renamed Electron", ["Custom Framework.framework", "Fixture Helper (Renderer).app"],
             "test.electron", "AXManualAccessibility"),
            ("Flutter", ["FlutterMacOS.framework"], "test.flutter", nil),
            ("Flutter with Chromium and renderer",
             ["FlutterMacOS.framework", "Chromium Embedded Framework.framework", "Fixture Helper (Renderer).app"],
             "com.google.Chrome", nil),
            ("Flutter with standard Electron", ["FlutterMacOS.framework", "Electron Framework.framework"], nil, nil),
            ("Native", ["Native Framework.framework"], "test.native", nil),
            ("Empty Frameworks", [], "test.empty", nil)
        ]
        for fixture in fixtures {
            let (bundle, frameworks) = try makeBundle()
            for name in fixture.directories {
                try FileManager.default.createDirectory(at: frameworks.appendingPathComponent(name),
                                                        withIntermediateDirectories: true)
            }
            XCTAssertEqual(AccessibilityActivation.activationAttribute(bundleIdentifier: fixture.identifier,
                                                                         bundleURL: bundle),
                           fixture.attribute, fixture.name)
        }
    }

    func testRenamedChromiumFrameworksUseCrashpadBeforeRendererHelpers() throws {
        for helpersPath in ["Helpers", "Versions/A/Helpers"] {
            for handler in ["browser_crashpad_handler", "chrome_crashpad_handler"] {
                let (bundle, frameworks) = try makeBundle()
                let framework = frameworks.appendingPathComponent("Custom Framework.framework")
                let helpers = framework.appendingPathComponent(helpersPath)
                try FileManager.default.createDirectory(at: helpers, withIntermediateDirectories: true)
                try Data().write(to: helpers.appendingPathComponent(handler))
                if helpersPath.hasPrefix("Versions/") {
                    try FileManager.default.createSymbolicLink(atPath: framework.path + "/Versions/Current",
                                                               withDestinationPath: "A")
                }
                try FileManager.default.createDirectory(at: frameworks.appendingPathComponent("Fixture Helper (Renderer).app"),
                                                        withIntermediateDirectories: true)
                XCTAssertEqual(AccessibilityActivation.activationAttribute(bundleIdentifier: "test.custom", bundleURL: bundle),
                               "AXEnhancedUserInterface", "\(helpersPath)/\(handler)")
            }
        }
    }

    func testNonDirectoryEntriesDoNotMatchFrameworkOrRendererNames() throws {
        let (bundle, frameworks) = try makeBundle()
        for name in ["FlutterMacOS.framework", "Electron Framework.framework", "Google Chrome Framework.framework",
                     "Chromium Framework.framework", "Chromium Embedded Framework.framework", "Fixture Helper (Renderer).app"] {
            try Data().write(to: frameworks.appendingPathComponent(name))
        }
        XCTAssertNil(AccessibilityActivation.activationAttribute(bundleIdentifier: "test.native", bundleURL: bundle))
        XCTAssertEqual(AccessibilityActivation.activationAttribute(bundleIdentifier: "com.google.Chrome", bundleURL: bundle),
                       "AXEnhancedUserInterface")
    }

    func testUnknownOrSimilarBundleIdentifiersDoNotRequestActivation() {
        for identifier in [nil, "test.native", "com.google.Chrome.example"] {
            XCTAssertNil(AccessibilityActivation.activationAttribute(bundleIdentifier: identifier, bundleURL: nil))
        }
    }

    private func makeBundle() throws -> (bundle: URL, frameworks: URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let bundle = root.appendingPathComponent("Fixture.app")
        let frameworks = bundle.appendingPathComponent("Contents/Frameworks")
        try FileManager.default.createDirectory(at: frameworks, withIntermediateDirectories: true)
        return (bundle, frameworks)
    }
}
