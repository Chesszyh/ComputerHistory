import XCTest
@testable import ComputerHistoryCore

final class SummaryQualityTests: XCTestCase {
    private let app = EventStreamApp(name: "Chrome", bundleIdentifier: "com.google.Chrome")

    func testChatUpdateKeepsPreviouslyVisibleNameWithNewText() {
        for bundle in ["com.tencent.qq", "com.tencent.xinWeChat", "com.tdesktop.Telegram", "net.whatsapp.WhatsApp"] {
            let app = EventStreamApp(bundleIdentifier: bundle)
            let events = [
                EventStreamRecord(id: 1, timestamp: Date(), kind: .windowChanged, app: app,
                    ax: .init(mode: .fullTree, text: "1 文本 Value: 甲\n2 文本 Value: 乙")),
                EventStreamRecord(id: 2, timestamp: Date(), kind: .windowChanged, app: app,
                    ax: .init(mode: .diffFromPrevious, text: "+3 文本 Value: 乙\n+4 文本 Value: 新消息"))
            ]
            for budget: Int? in [nil, 8000] {
                let material = ActivityEvidence.material(events: events, segmentID: "fixture", characterBudget: budget)
                XCTAssertTrue(material.contains("Value: 乙；Value: 新消息"), bundle)
            }
        }
    }

    func testQQKeepsRepeatedRecipientWithActionAcrossChats() {
        let screens = [
            "1 文本 Value: 联系人乙\n2 按钮 Description: 联系人甲\n\t3 文本 Value: 联系人甲\n4 按钮 Description: 在线状态 忙碌",
            "+2 按钮 Description: 联系人乙\n+3 按钮 Description: 在线状态 在线",
            "+5 文本 Value: 我戳了戳\n+6 文本 Value: 联系人乙\n+7 组\n+\t8 文本 Value: 撤回",
            "+5 文本 Value: 我戳了戳\n+6 文本 Value: 联系人乙\n+7 组\n+\t8 文本 Value: 撤回",
            "+5 文本 Value: 我戳了戳\n+\t6 文本 Value: 无关文本"
        ]
        let events = screens.enumerated().map { index, text in
            EventStreamRecord(id: index, timestamp: Date(timeIntervalSince1970: Double(index)),
                kind: .windowChanged, app: .init(name: "QQ", bundleIdentifier: "com.tencent.qq"),
                ax: .init(mode: index == 0 ? .fullTree : .diffFromPrevious, text: text))
        }
        for budget: Int? in [nil, 8000] {
            let material = ActivityEvidence.material(events: events, segmentID: "fixture", characterBudget: budget)
            XCTAssertTrue(material.contains("会话标题：联系人甲"))
            XCTAssertTrue(material.contains("会话标题：联系人乙"))
            XCTAssertEqual(material.components(separatedBy: "我戳了戳「联系人乙」").count, 3)
            XCTAssertFalse(material.contains("我戳了戳「无关文本」"))
        }
    }

    func testWindowMetadataDoesNotDisplaceCapturedBody() {
        let music = EventStreamApp(name: "Music", bundleIdentifier: "example.music")
        let events: [EventStreamRecord] = (0..<120).map { n in
            let timestamp = Date(timeIntervalSince1970: Double(n))
            let tree: EventStreamAXTree? = n == 60
                ? EventStreamAXTree(mode: .fullTree, text: "0 文本 Value: Synthetic track and artist") : nil
            let observation: ActivityWatchEvidence? = n == 60 ? nil : ActivityWatchEvidence(
                startedAt: timestamp, endedAt: timestamp.addingTimeInterval(1),
                windowBucket: "fixture", windowEventID: n)
            return EventStreamRecord(id: n, timestamp: timestamp, kind: .windowChanged,
                app: music, ax: tree, activityWatch: observation)
        }
        let material = ActivityEvidence.material(events: events, segmentID: "fixture", characterBudget: 8000)
        XCTAssertTrue(material.contains("Synthetic track and artist"))
        XCTAssertLessThanOrEqual(material.count, 8000)
    }

    func testRepeatedScreensRetainPreviouslyUnsampledNodes() {
        let text = (0..<24).map { "\($0) 文本 Value: Synthetic track \($0) end" }.joined(separator: "\n")
        let events = (0..<4).map { n in
            EventStreamRecord(id: n, timestamp: Date(timeIntervalSince1970: Double(n)),
                kind: .windowChanged, app: .init(name: "Music", bundleIdentifier: "example.music"),
                ax: .init(mode: .fullTree, text: text, source: "window_ocr"))
        }
        let material = ActivityEvidence.material(events: events, segmentID: "fixture")
        for n in 0..<24 { XCTAssertTrue(material.contains("Synthetic track \(n) end"), "node \(n) was discarded before selection") }
    }

    func testShortScreenTextFitsAcrossTheWholeWindow() {
        let lines = (0..<92).map { "\($0) 文本 Value: \($0 == 41 ? "Synthetic track and artist" : "Label \($0)")" }
        for source in [nil, "window_ocr"] as [String?] {
            let event = EventStreamRecord(id: 1, timestamp: Date(), kind: .windowChanged,
                app: .init(name: "Music", bundleIdentifier: "example.music"),
                ax: .init(mode: .fullTree, text: lines.joined(separator: "\n"), source: source))
            let material = ActivityEvidence.material(events: [event], segmentID: "fixture", characterBudget: 8000)
            XCTAssertTrue(material.contains("Synthetic track and artist"))
            XCTAssertTrue(material.contains("Label 0"))
            XCTAssertTrue(material.contains("Label 91"))
            XCTAssertLessThanOrEqual(material.count, 8000)
        }
    }

    func testSparseTreeDoesNotBecomeActivityContent() {
        let event = EventStreamRecord(id: 1, timestamp: Date(), kind: .windowChanged,
            app: .init(name: "Music", bundleIdentifier: "example.music"),
            ax: .init(mode: .fullTree, text: "0 标准窗口\n\t1 菜单项 (disabled) ID: _zoomBottom:\n\t2 菜单项 ID: selectNextTab:"))
        let material = ActivityEvidence.material(events: [event], segmentID: "fixture")
        XCTAssertFalse(material.contains("0 标准窗口"))
        XCTAssertFalse(material.contains("_zoomBottom"))
        XCTAssertFalse(material.contains("selectNextTab"))
        XCTAssertTrue(material.contains("未读取到有效正文"))
    }

    func testChatChromeAndNavigationDoNotDisplaceConversation() {
        let events = [
            EventStreamRecord(id: 1, timestamp: Date(), kind: .mouseClick, app: app,
                mouse: .init(target: .init(role: "AXTextArea", description: "询问 ChatGPT"))),
            EventStreamRecord(id: 2, timestamp: Date(), kind: .keyboardShortcut, app: app,
                keyboard: .init(keyEquivalent: "Left", modifiers: ["function"])),
            EventStreamRecord(id: 3, timestamp: Date(), kind: .windowChanged, app: app,
                ax: .init(mode: .fullTree, text: "0 标准窗口\n\t1 文本框 Value: 询问 ChatGPT\n\t2 按钮 重新生成回复\n\t3 文本 回答已完成\n\t4 文本 讨论训练计划和击打节奏"))]
        let material = ActivityEvidence.material(events: events, segmentID: "fixture")
        XCTAssertFalse(material.contains("点击：询问 ChatGPT"))
        XCTAssertFalse(material.contains("按键："))
        XCTAssertFalse(material.contains("重新生成回复"))
        XCTAssertFalse(material.contains("回答已完成"))
        XCTAssertTrue(material.contains("讨论训练计划和击打节奏"))
    }

    func testLongEditedContentRetainsEndingAndLiteralPromptWords() {
        let text = String(repeating: "训练过程记录。", count: 90) + "结束时准确率约九成。询问 ChatGPT"
        let event = EventStreamRecord(id: 1, timestamp: Date(), kind: .keyboardTextInput,
            app: app, keyboard: .init(text: text, textEvidence: .editedValue))
        let material = ActivityEvidence.material(events: [event], segmentID: "fixture")
        XCTAssertTrue(material.contains("结束时准确率约九成。询问 ChatGPT"))
    }

    func testLongEarlyTextDoesNotConsumeLaterFileResult() {
        let events = (0..<24).map { n in
            EventStreamRecord(id: n, timestamp: Date(timeIntervalSince1970: Double(n)),
                kind: .keyboardTextInput, app: app,
                keyboard: .init(text: n == 23 ? "文档导出完成" : String(repeating: "合成内容", count: 600),
                                textEvidence: .editedValue))
        }
        let material = ActivityEvidence.material(events: events, segmentID: "fixture", characterBudget: 8000)
        XCTAssertTrue(material.contains("文档导出完成"))
        XCTAssertLessThanOrEqual(material.count, 8000)
    }

    func testIndentedTerminalContentSurvivesStructureFiltering() {
        let event = EventStreamRecord(id: 1, timestamp: Date(), kind: .windowChanged,
            app: .init(name: "Terminal"), ax: .init(mode: .fullTree,
                text: "0 文本 Value: terminal output\n\tprint('retained')\n\tindented continuation\n1 标准窗口"))
        let material = ActivityEvidence.material(events: [event], segmentID: "fixture")
        XCTAssertTrue(material.contains("print('retained')"))
        XCTAssertTrue(material.contains("indented continuation"))
        XCTAssertFalse(material.contains("1 标准窗口"))
    }

    func testUncertainChatHintIsOmittedButGenuineEditedWordsRemain() {
        let hint = EventStreamRecord(id: 1, timestamp: Date(), kind: .keyboardTextInput,
            app: app, keyboard: .init(text: "询问 ChatGPT", textEvidence: .uncertainValueChange))
        let digest = SegmentDigest.make(events: [hint], segmentID: "fixture")
        XCTAssertFalse(MemoryGenerator.userPrompt(digest: digest, events: [hint], priorMemory: nil).contains("询问 ChatGPT"))
        var edited = hint
        edited.keyboard?.textEvidence = .editedValue
        XCTAssertTrue(ActivityEvidence.material(events: [edited], segmentID: "fixture").contains("询问 ChatGPT"))
    }
}
