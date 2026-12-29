import Foundation

/// 本地敏感凭据与 PII（个人身份信息）脱敏器。
///
/// 内置规则采用两步手写 UTF-8 字节状态机（先零堆分配预扫描、命中后单遍线性替换），
/// 彻底规避超大 AX 树上的正则回溯（ReDoS）风险；自定义规则仍使用 `NSRegularExpression`
/// 并在配置损坏时按 fail-closed 拒绝落盘明文。
public struct SensitiveTextRedactor: @unchecked Sendable {

    public struct Config: Codable, Sendable, Equatable {
        public var enabled: Bool
        public var customRules: [String]
        public var strictCardLuhn: Bool

        public init(enabled: Bool = true, customRules: [String] = [], strictCardLuhn: Bool = true) {
            self.enabled = enabled
            self.customRules = customRules
            self.strictCardLuhn = strictCardLuhn
        }
    }

    public struct RedactionResult: Sendable, Equatable {
        public var text: String
        public var count: Int
    }

    public struct ByteRedactionResult: Sendable, Equatable {
        public var data: Data
        public var count: Int
    }

    private struct CustomRule {
        let replacement: String
        let regex: NSRegularExpression
    }

    public static let `default` = SensitiveTextRedactor(config: .init())

    private static let errorURLRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"(https?://[^\s"'<>?#]+)\?[^#\s"'<>]*"#
    )

    public let config: Config
    private let customCompiled: [CustomRule]
    public let hasInvalidCustomRule: Bool

    public init(config: Config = .init()) {
        self.config = config
        var compiled: [CustomRule] = []
        var invalid = false
        for pattern in config.customRules {
            guard !pattern.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let regex = try? NSRegularExpression(pattern: pattern) else {
                invalid = true
                continue
            }
            compiled.append(CustomRule(replacement: "[REDACTED_CUSTOM]", regex: regex))
        }
        self.customCompiled = compiled
        self.hasInvalidCustomRule = invalid
    }

    /// 校验用户自定义正则数组；返回首个非法规则的索引与错误说明。
    public static func validateCustomRules(_ rules: [String]) -> (index: Int, reason: String)? {
        for (index, pattern) in rules.enumerated() {
            guard !pattern.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return (index, "正则不能为空")
            }
            do {
                _ = try NSRegularExpression(pattern: pattern)
            } catch {
                return (index, error.localizedDescription)
            }
        }
        return nil
    }

    /// 脱敏单段文本并返回脱敏命中数。自定义规则非法时返回 nil（fail-closed）。
    public func redactWithCount(_ text: String) -> RedactionResult? {
        guard config.enabled else { return RedactionResult(text: text, count: 0) }
        guard !hasInvalidCustomRule else { return nil }
        guard !text.isEmpty else { return RedactionResult(text: text, count: 0) }

        var totalCount = 0
        var working = text
        for rule in customCompiled {
            let applied = Self.applyCustom(rule, to: working)
            working = applied.text
            totalCount += applied.count
        }
        let bytes = Array(working.utf8)
        let scanned = redactBytes(bytes)
        totalCount += scanned.count
        if scanned.count == 0 {
            return RedactionResult(text: working, count: totalCount)
        }
        return RedactionResult(text: String(decoding: scanned.bytes, as: UTF8.self), count: totalCount)
    }

    public func redact(_ text: String) -> String? {
        redactWithCount(text)?.text
    }

    /// 对已序列化的单行 JSONL UTF-8 字节流执行零拷贝预扫描 + 命中时单遍替换。
    public func redactUTF8(_ data: Data) -> ByteRedactionResult? {
        guard config.enabled else { return ByteRedactionResult(data: data, count: 0) }
        guard !hasInvalidCustomRule else { return nil }
        guard !data.isEmpty else { return ByteRedactionResult(data: data, count: 0) }

        if customCompiled.isEmpty {
            let hasCandidate = data.withUnsafeBytes { rawBuffer -> Bool in
                guard let base = rawBuffer.bindMemory(to: UInt8.self).baseAddress else { return false }
                return hasPotentialBuiltinMatch(UnsafeBufferPointer(start: base, count: rawBuffer.count))
            }
            if !hasCandidate {
                return ByteRedactionResult(data: data, count: 0)
            }
            let bytes = [UInt8](data)
            let result = replaceBuiltin(bytes)
            if result.count == 0 {
                return ByteRedactionResult(data: data, count: 0)
            }
            return ByteRedactionResult(data: Data(result.bytes), count: result.count)
        }
        let text = String(decoding: data, as: UTF8.self)
        guard let redacted = redactWithCount(text) else { return nil }
        if redacted.count == 0 {
            return ByteRedactionResult(data: data, count: 0)
        }
        return ByteRedactionResult(data: Data(redacted.text.utf8), count: redacted.count)
    }

    /// 脱敏事件记录中的可见文本字段；自定义规则损坏时返回 nil 抑制整条写入。
    public func redact(_ record: EventStreamRecord) -> EventStreamRecord? {
        guard config.enabled else { return record }
        guard !hasInvalidCustomRule else { return nil }
        var copy = record
        if var app = copy.app {
            app.name = redactOptional(app.name)
            copy.app = app
        }
        if var diagnostic = copy.diagnostic {
            guard let message = redact(diagnostic.message) else { return nil }
            diagnostic.message = message
            copy.diagnostic = diagnostic
        }
        if var window = copy.window {
            window.title = redactOptional(window.title)
            window.url = redactOptional(window.url)
            copy.window = window
        }
        if var keyboard = copy.keyboard {
            keyboard.text = redactOptional(keyboard.text)
            keyboard.target = keyboard.target.map(redactElement)
            copy.keyboard = keyboard
        }
        if var mouse = copy.mouse {
            mouse.target = mouse.target.map(redactElement)
            mouse.origin = mouse.origin.map(redactEndpoint)
            mouse.destination = mouse.destination.map(redactEndpoint)
            copy.mouse = mouse
        }
        if var selection = copy.selection {
            selection.selectedText = redactOptional(selection.selectedText)
            selection.target = selection.target.map(redactElement)
            selection.selectedItems = selection.selectedItems.map(redactElement)
            copy.selection = selection
        }
        if var tablet = copy.tablet {
            tablet.target = tablet.target.map(redactElement)
            copy.tablet = tablet
        }
        if var ax = copy.ax, let cleaned = redact(ax.text) {
            ax.text = cleaned
            copy.ax = ax
        }
        return copy
    }

    /// 剥离错误信息中 HTTP(S) URL 的查询参数，避免中转站密钥通过报错进入日志或界面。
    public static func sanitizeErrorURLs(_ text: String) -> String {
        guard let regex = errorURLRegex else { return text }
        let range = NSRange(text.startIndex..., in: text)
        return regex.stringByReplacingMatches(in: text, range: range, withTemplate: "$1?<redacted>")
    }

    /// 使用 Luhn（卢恩）算法校验 13–19 位数字序列。
    public static func passesLuhn(_ digits: [UInt8]) -> Bool {
        guard (13...19).contains(digits.count) else { return false }
        var sum = 0
        var shouldDouble = false
        for raw in digits.reversed() {
            var value = Int(raw - 48)
            if shouldDouble {
                value *= 2
                if value > 9 { value -= 9 }
            }
            sum += value
            shouldDouble.toggle()
        }
        return sum % 10 == 0
    }

    public static func passesLuhn(_ candidate: String) -> Bool {
        let digits = candidate.utf8.filter { $0 >= 48 && $0 <= 57 }
        return passesLuhn(digits)
    }

    // MARK: - 内部字节状态机调度

    private func redactBytes(_ bytes: [UInt8]) -> (bytes: [UInt8], count: Int) {
        let hasCandidate = bytes.withUnsafeBufferPointer { hasPotentialBuiltinMatch($0) }
        guard hasCandidate else { return (bytes, 0) }
        return replaceBuiltin(bytes)
    }

    private func bufferStartsWith(_ buf: UnsafeBufferPointer<UInt8>, at index: Int, ascii: StaticString) -> Bool {
        let len = ascii.utf8CodeUnitCount
        guard index + len <= buf.count else { return false }
        let target = ascii.utf8Start
        for offset in 0..<len where buf[index + offset] != target[offset] {
            return false
        }
        return true
    }

    private func bufferStartsWithCI(_ buf: UnsafeBufferPointer<UInt8>, at index: Int, ascii: StaticString) -> Bool {
        let len = ascii.utf8CodeUnitCount
        guard index + len <= buf.count else { return false }
        let target = ascii.utf8Start
        for offset in 0..<len {
            let a = buf[index + offset]
            let lowerA = (a >= 65 && a <= 90) ? (a + 32) : a
            let t = target[offset]
            let lowerT = (t >= 65 && t <= 90) ? (t + 32) : t
            if lowerA != lowerT { return false }
        }
        return true
    }

    /// 第一步：零堆分配预扫描，绝大多数普通活动事件直接原样通过。
    private func hasPotentialBuiltinMatch(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        let count = bytes.count
        var digitRun = 0
        var i = 0
        while i < count {
            let b = bytes[i]
            if b >= 48 && b <= 57 {
                digitRun += 1
                // 最短数字敏感规则为 9 位 SSN（银行卡为 13–19 位），避免误命中年份时间戳。
                if digitRun >= 9 { return true }
            } else if b != 32 && b != 45 {
                digitRun = 0
            }
            if b == 45 && bufferStartsWith(bytes, at: i, ascii: "-----BEGIN ") { return true }
            if b == 115 && i + 3 < count && bytes[i + 1] == 107 && bytes[i + 2] == 45 { return true }
            if b == 103 && (bufferStartsWith(bytes, at: i, ascii: "ghp_")
                || bufferStartsWith(bytes, at: i, ascii: "gho_")
                || bufferStartsWith(bytes, at: i, ascii: "github_pat_")) { return true }
            if b == 120 && i + 4 < count && bytes[i + 1] == 111 && bytes[i + 2] == 120 { return true }
            if b == 65 && (bufferStartsWith(bytes, at: i, ascii: "AKIA")
                || bufferStartsWith(bytes, at: i, ascii: "AIza")) { return true }
            if b == 101 && bufferStartsWith(bytes, at: i, ascii: "eyJ") { return true }
            if (b == 66 || b == 98) && bufferStartsWithCI(bytes, at: i, ascii: "bearer") { return true }
            if (b == 116 || b == 84) && bufferStartsWithCI(bytes, at: i, ascii: "token") { return true }
            if (b == 112 || b == 80) && bufferStartsWithCI(bytes, at: i, ascii: "password") { return true }
            if (b == 115 || b == 83) && bufferStartsWithCI(bytes, at: i, ascii: "secret") { return true }
            if (b == 97 || b == 65) && (bufferStartsWithCI(bytes, at: i, ascii: "api_key")
                || bufferStartsWithCI(bytes, at: i, ascii: "api-key")
                || bufferStartsWithCI(bytes, at: i, ascii: "apikey")) { return true }
            i += 1
        }
        return false
    }

    /// 第二步：单遍线性扫描替换。
    private func replaceBuiltin(_ bytes: [UInt8]) -> (bytes: [UInt8], count: Int) {
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        var replacements = 0
        var i = 0
        let n = bytes.count

        while i < n {
            if let hit = matchPEMPrivateKey(bytes, at: i) {
                out.append(contentsOf: "[REDACTED_PRIVATE_KEY]".utf8)
                replacements += 1
                i = hit
                continue
            }
            if let hit = matchAWSKey(bytes, at: i) {
                out.append(contentsOf: "[REDACTED_AWS_ACCESS_KEY]".utf8)
                replacements += 1
                i = hit
                continue
            }
            if let hit = matchAPIKey(bytes, at: i) {
                out.append(contentsOf: "[REDACTED_API_KEY]".utf8)
                replacements += 1
                i = hit
                continue
            }
            if let hit = matchJWT(bytes, at: i) {
                out.append(contentsOf: "[REDACTED_JWT]".utf8)
                replacements += 1
                i = hit
                continue
            }
            if let hit = matchBearer(bytes, at: i) {
                out.append(contentsOf: bytes[i..<hit.valueStart])
                out.append(contentsOf: "[REDACTED_BEARER_TOKEN]".utf8)
                replacements += 1
                i = hit.valueEnd
                continue
            }
            if let hit = matchKeyValueSecret(bytes, at: i) {
                out.append(contentsOf: bytes[i..<hit.valueStart])
                out.append(contentsOf: "[REDACTED_SECRET]".utf8)
                replacements += 1
                i = hit.valueEnd
                continue
            }
            if let hit = matchCreditCardOrSSN(bytes, at: i, strictLuhn: config.strictCardLuhn) {
                out.append(contentsOf: hit.token.utf8)
                replacements += 1
                i = hit.end
                continue
            }
            out.append(bytes[i])
            i += 1
        }
        return replacements == 0 ? (bytes, 0) : (out, replacements)
    }

    // MARK: - 对象字段与辅助方法

    private func redactOptional(_ value: String?) -> String? {
        guard let value else { return nil }
        return redact(value)
    }

    private func redactElement(_ element: EventStreamAXElement) -> EventStreamAXElement {
        var copy = element
        copy.title = redactOptional(copy.title)
        copy.description = redactOptional(copy.description)
        copy.value = redactOptional(copy.value)
        copy.placeholder = redactOptional(copy.placeholder)
        return copy
    }

    private func redactEndpoint(
        _ endpoint: EventStreamMouseInteractionDragEndpoint
    ) -> EventStreamMouseInteractionDragEndpoint {
        var copy = endpoint
        if var app = copy.app {
            app.name = redactOptional(app.name)
            copy.app = app
        }
        if var window = copy.window {
            window.title = redactOptional(window.title)
            window.url = redactOptional(window.url)
            copy.window = window
        }
        copy.element = copy.element.map(redactElement)
        return copy
    }

    private static func applyCustom(_ rule: CustomRule, to text: String) -> RedactionResult {
        let fullRange = NSRange(text.startIndex..., in: text)
        let matches = rule.regex.matches(in: text, range: fullRange)
        guard !matches.isEmpty else { return RedactionResult(text: text, count: 0) }
        var result = text
        for match in matches.reversed() {
            guard let swiftRange = Range(match.range, in: result) else { continue }
            result.replaceSubrange(swiftRange, with: rule.replacement)
        }
        return RedactionResult(text: result, count: matches.count)
    }
}
