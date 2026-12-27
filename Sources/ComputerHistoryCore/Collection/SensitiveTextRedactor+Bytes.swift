import Foundation

/// `SensitiveTextRedactor` 的 UTF-8 字节状态机匹配器与 ISO/IEC 7812 卡号 BIN/IIN 校验表。
extension SensitiveTextRedactor {

    struct Span {
        let valueStart: Int
        let valueEnd: Int
    }

    struct TokenHit {
        let token: String
        let end: Int
    }

    func startsWith(_ bytes: [UInt8], at index: Int, ascii: StaticString) -> Bool {
        let target = ascii.utf8Start
        let len = ascii.utf8CodeUnitCount
        guard index + len <= bytes.count else { return false }
        for offset in 0..<len where bytes[index + offset] != target[offset] {
            return false
        }
        return true
    }

    func startsWithCI(_ bytes: [UInt8], at index: Int, ascii: StaticString) -> Bool {
        let target = ascii.utf8Start
        let len = ascii.utf8CodeUnitCount
        guard index + len <= bytes.count else { return false }
        for offset in 0..<len where asciiLower(bytes[index + offset]) != asciiLower(target[offset]) {
            return false
        }
        return true
    }

    private func asciiLower(_ byte: UInt8) -> UInt8 {
        (byte >= 65 && byte <= 90) ? (byte + 32) : byte
    }

    private func isWordByte(_ byte: UInt8) -> Bool {
        (byte >= 48 && byte <= 57)
            || (byte >= 65 && byte <= 90)
            || (byte >= 97 && byte <= 122)
            || byte == 95
    }

    private func isASCIIAlphaNum(_ byte: UInt8) -> Bool {
        (byte >= 48 && byte <= 57)
            || (byte >= 65 && byte <= 90)
            || (byte >= 97 && byte <= 122)
    }

    private func isUpperAlphaNum(_ byte: UInt8) -> Bool {
        (byte >= 48 && byte <= 57) || (byte >= 65 && byte <= 90)
    }

    private func isSpace(_ byte: UInt8) -> Bool {
        byte == 32 || byte == 9 || byte == 10 || byte == 13
    }

    func matchPEMPrivateKey(_ bytes: [UInt8], at index: Int) -> Int? {
        guard startsWith(bytes, at: index, ascii: "-----BEGIN ") else { return nil }
        guard var cursor = findPEMHeaderEnd(bytes, labelStart: index + 11) else { return nil }
        while cursor < bytes.count {
            if bytes[cursor] == 45, startsWith(bytes, at: cursor, ascii: "-----END "),
               let end = findPEMHeaderEnd(bytes, labelStart: cursor + 9) {
                return end
            }
            cursor += 1
        }
        return nil
    }

    private func findPEMHeaderEnd(_ bytes: [UInt8], labelStart: Int) -> Int? {
        var cursor = labelStart
        while cursor < bytes.count {
            let b = bytes[cursor]
            if (b >= 65 && b <= 90) || b == 32 {
                cursor += 1
            } else {
                break
            }
        }
        guard startsWith(bytes, at: cursor, ascii: "-----") else { return nil }
        let suffix: StaticString = "PRIVATE KEY"
        let suffixLen = suffix.utf8CodeUnitCount
        guard cursor - labelStart >= suffixLen,
              startsWith(bytes, at: cursor - suffixLen, ascii: suffix) else {
            return nil
        }
        return cursor + 5
    }

    func matchAWSKey(_ bytes: [UInt8], at index: Int) -> Int? {
        if index > 0 && isWordByte(bytes[index - 1]) { return nil }
        guard startsWith(bytes, at: index, ascii: "AKIA") else { return nil }
        let start = index + 4
        let end = start + 16
        guard end <= bytes.count else { return nil }
        for cursor in start..<end where !isUpperAlphaNum(bytes[cursor]) {
            return nil
        }
        if end < bytes.count && isWordByte(bytes[end]) { return nil }
        return end
    }

    func matchAPIKey(_ bytes: [UInt8], at index: Int) -> Int? {
        if index > 0 && isWordByte(bytes[index - 1]) { return nil }
        let prefixLen: Int
        let minBody: Int
        if startsWith(bytes, at: index, ascii: "sk-") {
            prefixLen = 3
            minBody = 20
        } else if startsWith(bytes, at: index, ascii: "ghp_") || startsWith(bytes, at: index, ascii: "gho_") {
            prefixLen = 4
            minBody = 20
        } else if startsWith(bytes, at: index, ascii: "github_pat_") {
            prefixLen = 11
            minBody = 20
        } else if startsWith(bytes, at: index, ascii: "AIza") {
            prefixLen = 4
            minBody = 35
        } else if startsWith(bytes, at: index, ascii: "xoxb-") || startsWith(bytes, at: index, ascii: "xoxp-")
            || startsWith(bytes, at: index, ascii: "xoxa-") || startsWith(bytes, at: index, ascii: "xoxr-")
            || startsWith(bytes, at: index, ascii: "xoxs-") {
            prefixLen = 5
            minBody = 10
        } else {
            return nil
        }
        var end = index + prefixLen
        while end < bytes.count {
            let b = bytes[end]
            if isASCIIAlphaNum(b) || b == 45 || b == 95 {
                end += 1
            } else {
                break
            }
        }
        return (end - (index + prefixLen)) >= minBody ? end : nil
    }

    func matchJWT(_ bytes: [UInt8], at index: Int) -> Int? {
        if index > 0 && isWordByte(bytes[index - 1]) { return nil }
        guard startsWith(bytes, at: index, ascii: "eyJ") else { return nil }
        var dots = 0
        var segmentLens = [0, 0, 0]
        var cursor = index
        while cursor < bytes.count {
            let b = bytes[cursor]
            if b == 46 {
                dots += 1
                guard dots <= 2 else { break }
                cursor += 1
                continue
            }
            if isASCIIAlphaNum(b) || b == 45 || b == 95 {
                segmentLens[dots] += 1
                cursor += 1
                continue
            }
            break
        }
        guard dots == 2,
              segmentLens[0] >= 10,
              segmentLens[1] >= 10,
              segmentLens[2] >= 10 else {
            return nil
        }
        return cursor
    }

    func matchBearer(_ bytes: [UInt8], at index: Int) -> Span? {
        if index > 0 && isWordByte(bytes[index - 1]) { return nil }
        guard startsWithCI(bytes, at: index, ascii: "bearer") else { return nil }
        var cursor = index + 6
        let spaceStart = cursor
        while cursor < bytes.count && isSpace(bytes[cursor]) {
            cursor += 1
        }
        guard cursor > spaceStart else { return nil }
        let valueStart = cursor
        while cursor < bytes.count {
            let b = bytes[cursor]
            if isASCIIAlphaNum(b) || b == 46 || b == 95 || b == 126 || b == 43 || b == 47 || b == 61 || b == 45 {
                cursor += 1
            } else {
                break
            }
        }
        // 回退尾部标点符号（例如句号或逗号），避免破坏正常句子结构。
        while cursor > valueStart && (bytes[cursor - 1] == 46 || bytes[cursor - 1] == 45) {
            cursor -= 1
        }
        guard cursor - valueStart >= 16 else { return nil }
        return Span(valueStart: valueStart, valueEnd: cursor)
    }

    func matchSecretKey(_ bytes: [UInt8], at index: Int) -> Int? {
        if index > 0 && isWordByte(bytes[index - 1]) { return nil }
        let keys: [StaticString] = ["password", "api_key", "api-key", "apikey", "secret", "token"]
        for key in keys where startsWithCI(bytes, at: index, ascii: key) {
            let end = index + key.utf8CodeUnitCount
            if end < bytes.count && isWordByte(bytes[end]) { continue }
            return end
        }
        return nil
    }

    func matchKeyValueSecret(_ bytes: [UInt8], at index: Int) -> Span? {
        guard var cursor = matchSecretKey(bytes, at: index) else { return nil }
        while cursor < bytes.count && (bytes[cursor] == 32 || bytes[cursor] == 9) { cursor += 1 }
        // 兼容 JSON 字段名收尾引号（含转义引号 \"token\": \"...\"）。
        if cursor < bytes.count && bytes[cursor] == 92 { cursor += 1 }
        if cursor < bytes.count && (bytes[cursor] == 34 || bytes[cursor] == 39) { cursor += 1 }
        while cursor < bytes.count && (bytes[cursor] == 32 || bytes[cursor] == 9) { cursor += 1 }
        guard cursor < bytes.count && (bytes[cursor] == 61 || bytes[cursor] == 58) else { return nil }
        cursor += 1
        while cursor < bytes.count && (bytes[cursor] == 32 || bytes[cursor] == 9) { cursor += 1 }
        if cursor < bytes.count && bytes[cursor] == 92 { cursor += 1 }
        if cursor < bytes.count && (bytes[cursor] == 34 || bytes[cursor] == 39) { cursor += 1 }
        let valueStart = cursor
        // 若值已被替换为占位符则跳过，避免重复计数。
        if startsWith(bytes, at: valueStart, ascii: "[REDACTED_") { return nil }
        var charCount = 0
        while cursor < bytes.count {
            let b = bytes[cursor]
            if isSpace(b) || b == 34 || b == 39 || b == 92 || b == 44 || b == 125 || b == 93 || b == 59 {
                break
            }
            if (b & 0xC0) != 0x80 { charCount += 1 }
            cursor += 1
        }
        guard charCount >= 8 else { return nil }
        return Span(valueStart: valueStart, valueEnd: cursor)
    }

    func matchCreditCardOrSSN(_ bytes: [UInt8], at index: Int, strictLuhn: Bool) -> TokenHit? {
        let first = bytes[index]
        guard first >= 48 && first <= 57 else { return nil }
        if index > 0 && bytes[index - 1] >= 48 && bytes[index - 1] <= 57 { return nil }

        if let ssnEnd = matchSSN(bytes, at: index) {
            return TokenHit(token: "[REDACTED_SSN]", end: ssnEnd)
        }
        if let cardEnd = matchCreditCard(bytes, at: index, strictLuhn: strictLuhn) {
            return TokenHit(token: "[REDACTED_CREDIT_CARD]", end: cardEnd)
        }
        return nil
    }

    private func matchSSN(_ bytes: [UInt8], at index: Int) -> Int? {
        let end = index + 11
        guard end <= bytes.count else { return nil }
        if end < bytes.count && bytes[end] >= 48 && bytes[end] <= 57 { return nil }
        let digitPositions = [0, 1, 2, 4, 5, 7, 8, 9, 10]
        for offset in digitPositions where !(bytes[index + offset] >= 48 && bytes[index + offset] <= 57) {
            return nil
        }
        guard bytes[index + 3] == 45 && bytes[index + 6] == 45 else { return nil }
        return end
    }

    private func matchCreditCard(_ bytes: [UInt8], at index: Int, strictLuhn: Bool) -> Int? {
        var digits: [UInt8] = []
        digits.reserveCapacity(19)
        var cursor = index
        var lastDigitEnd = index
        var sawSeparator = false

        while cursor < bytes.count && digits.count < 19 {
            let b = bytes[cursor]
            if b >= 48 && b <= 57 {
                digits.append(b)
                cursor += 1
                lastDigitEnd = cursor
                sawSeparator = false
            } else if (b == 32 || b == 45) && !sawSeparator && !digits.isEmpty {
                sawSeparator = true
                cursor += 1
            } else {
                break
            }
        }
        if lastDigitEnd < bytes.count && bytes[lastDigitEnd] >= 48 && bytes[lastDigitEnd] <= 57 {
            return nil
        }
        guard Self.matchesISOCardBIN(digits) else { return nil }
        if strictLuhn && !Self.passesLuhn(digits) { return nil }
        return lastDigitEnd
    }

    /// ISO/IEC 7812 卡号前 4 位（BIN/IIN）与合法位数表。
    static func matchesISOCardBIN(_ digits: [UInt8]) -> Bool {
        let len = digits.count
        guard (13...19).contains(len) else { return false }
        let p1 = Int(digits[0] - 48)
        let p2 = p1 * 10 + Int(digits[1] - 48)
        let p4 = p2 * 100 + Int(digits[2] - 48) * 10 + Int(digits[3] - 48)

        if p1 == 4 { return [13, 16, 18, 19].contains(len) }
        if (51...55).contains(p2) || (2221...2720).contains(p4) { return len == 16 }
        if p2 == 34 || p2 == 37 { return len == 15 }
        if (300...305).contains(p4 / 10) || p4 == 3095 || p2 == 36 || p2 == 38 || p2 == 39 {
            return [14, 16, 19].contains(len)
        }
        if (3528...3589).contains(p4) { return (16...19).contains(len) }
        if p4 == 1800 || p4 == 2131 { return (15...19).contains(len) }
        if p2 == 65 || p4 == 6011 || (644...649).contains(p4 / 10) { return len == 16 || len == 19 }
        if p2 == 62 || p2 == 81 { return (14...19).contains(len) }
        if (2200...2204).contains(p4) { return (16...19).contains(len) }
        if p4 == 9792 { return len == 16 }
        if p2 == 50 || (56...58).contains(p2) || (6304...6390).contains(p4) || p4 == 6759 || p4 == 6761 || p4 == 6762 {
            return (12...19).contains(len)
        }
        return false
    }
}
