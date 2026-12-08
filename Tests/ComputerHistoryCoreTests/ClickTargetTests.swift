import ApplicationServices
import XCTest
@testable import ComputerHistoryCore

final class ClickTargetTests: XCTestCase {
    func testClickQueryUsesForegroundApplicationAndValidatesOwnershipBeforeReadingTarget() {
        let pid: pid_t = 42
        let app = EventStreamApp(name: "Synthetic", processIdentifier: pid, bundleIdentifier: "test.clicks")
        let application = AXUIElementCreateApplication(pid)
        let otherApplication = AXUIElementCreateApplication(43)
        let windowProxy = AXUIElementCreateApplication(101)
        let otherWindow = AXUIElementCreateApplication(102)
        let url = "https://example.test/original"
        let window = ObservedWindow(details: .init(title: "Synthetic", url: url),
                                    reference: .init(element: windowProxy))
        let point = CGPoint(x: 123.5, y: 456.25)

        let cases: [(name: String, hit: AXUIElement?, hitWindow: AXUIElement?, url: String?, reads: [String])] = [
            ("Matching window and URL", application, windowProxy, url, ["hit", "window", "url", "target"]),
            ("No hit", nil, nil, nil, ["hit"]),
            ("Foreign process", otherApplication, windowProxy, url, ["hit"]),
            ("Missing window", application, nil, url, ["hit", "window"]),
            ("Other window", application, otherWindow, url, ["hit", "window"]),
            ("Changed URL", application, windowProxy, "https://example.test/changed", ["hit", "window", "url"]),
            ("Missing URL", application, windowProxy, nil, ["hit", "window", "url"])
        ]
        for fixture in cases {
            var reads: [String] = []
            let access = AccessibilityRead(isAllowed: { true })
            let target = FrontmostApplication.clickedElement(at: point, for: app, window: window, access: access,
                hitTest: { scope, x, y, hit in
                    reads.append("hit")
                    XCTAssertTrue(CFEqual(scope, application), fixture.name)
                    XCTAssertEqual(x, Float(point.x))
                    XCTAssertEqual(y, Float(point.y))
                    hit.pointee = fixture.hit
                    return fixture.hit == nil ? .noValue : .success
                }, readElement: { hit, attribute, _ in
                    reads.append("window")
                    XCTAssertTrue(CFEqual(hit, application), fixture.name)
                    XCTAssertEqual(attribute, kAXWindowAttribute)
                    return fixture.hitWindow
                }, readURL: { hitWindow, _ in
                    reads.append("url")
                    XCTAssertTrue(CFEqual(hitWindow, windowProxy), fixture.name)
                    return fixture.url
                }, readTarget: { hit, _ in
                    reads.append("target")
                    XCTAssertTrue(CFEqual(hit, application), fixture.name)
                    return .init(identifier: "synthetic-target")
                })
            XCTAssertEqual(reads, fixture.reads, fixture.name)
            XCTAssertEqual(target?.identifier, fixture.reads.last == "target" ? "synthetic-target" : nil, fixture.name)
        }
    }
}
