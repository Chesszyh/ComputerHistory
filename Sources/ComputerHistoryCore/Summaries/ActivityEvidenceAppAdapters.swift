import Foundation

/// 应用专属的界面噪声过滤与结构化补充证据适配器。
///
/// 将少数高频应用的界面文案与辅助功能树规则从通用取材热路径中拆离，
/// 避免通用层散落特定客户端的按钮文本或树节点假设。
enum ActivityEvidenceAppAdapters {
    /// 聊天应用短更新整条去重，避免同一窗口已出现的联系人名与新消息被拆散。
    static let chatConversationBundles: Set<String> = [
        "com.tencent.qq",
        "com.tencent.xinWeChat",
        "com.tdesktop.Telegram",
        "net.whatsapp.WhatsApp",
    ]

    private static let chromeNoiseByBundle: [String: Set<String>] = {
        let chatGPTChrome: Set<String> = [
            "询问ChatGPT",
            "询问ChatGPT…",
            "询问ChatGPT...",
            "重新生成回复",
            "回答已完成",
        ]
        return [
            "com.google.Chrome": chatGPTChrome,
            "com.openai.chat": chatGPTChrome,
            "com.openai.codex": chatGPTChrome,
        ]
    }()

    private typealias SupplementalExtractor = @Sendable (EventStreamAXTree) -> (facts: [String], priorityBoost: Int)

    private static let supplementalExtractors: [String: SupplementalExtractor] = [
        "com.tencent.qq": extractQQFacts,
    ]

    static func isChromeNoise(_ text: String, app: EventStreamApp) -> Bool {
        guard let bundleID = app.bundleIdentifier,
              let chromeSet = chromeNoiseByBundle[bundleID] else {
            return false
        }
        let value = text.replacingOccurrences(
            of: #"^(?:Title|Value|Description|Placeholder):\s*"#,
            with: "",
            options: .regularExpression
        ).filter { !$0.isWhitespace }
        return chromeSet.contains(value)
    }

    static func supplementalFacts(
        for ax: EventStreamAXTree,
        app: EventStreamApp
    ) -> (facts: [String], priorityBoost: Int) {
        guard let bundleID = app.bundleIdentifier,
              let extractor = supplementalExtractors[bundleID] else {
            return ([], 0)
        }
        return extractor(ax)
    }

    private static func extractQQFacts(_ ax: EventStreamAXTree) -> (facts: [String], priorityBoost: Int) {
        guard ax.source == nil, ax.text.contains("在线状态") || ax.text.contains("我戳了戳") else {
            return ([], 0)
        }
        let continuations = Set(ax.continuationLineIndices ?? [])
        var button: (depth: Int, name: String)?
        var title: String?
        var recipient: String?
        var pokeDepth: Int?
        for (index, raw) in AXTextParser.rawLines(ax.text).enumerated() {
            guard !continuations.contains(index),
                  case let .element(marker, depth, .some, role, detail) = AXTextParser.parseLine(String(raw), mode: ax.mode),
                  marker != "-" else {
                pokeDepth = nil
                button = nil
                continue
            }
            let value = detail ?? ""
            if depth == pokeDepth, marker == "+", role == "文本", value.hasPrefix("Value: ") {
                let name = String(value.dropFirst("Value: ".count))
                if !name.isEmpty {
                    recipient = name
                    break
                }
            }
            pokeDepth = marker == "+" && role == "文本" && value == "Value: 我戳了戳" ? depth : nil
            // 私聊标题按钮与在线状态同级，名称中的表情可能另有子节点。
            if let previous = button, depth <= previous.depth {
                if depth == previous.depth, role == "按钮", value.hasPrefix("Description: 在线状态") {
                    title = previous.name
                }
                button = nil
            }
            if role == "按钮", value.hasPrefix("Description: "), !value.hasPrefix("Description: 在线状态") {
                button = (depth, String(value.dropFirst("Description: ".count)))
            }
        }
        var facts: [String] = []
        var priorityBoost = 0
        if let title { facts.append("会话标题：" + title) }
        if let recipient {
            facts.append("QQ 提示：我戳了戳「" + recipient + "」")
            priorityBoost = 2
        }
        return (facts, priorityBoost)
    }
}
