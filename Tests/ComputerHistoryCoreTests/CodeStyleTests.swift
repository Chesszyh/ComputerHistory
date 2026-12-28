import ComputerHistoryCore
import Foundation
import XCTest

/// 源码可读性与规范门禁：在无第三方工具依赖的 `swift test` 中拦截风格退化。
final class CodeStyleTests: XCTestCase {

    private var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private func swiftFiles(under relativePath: String) throws -> [URL] {
        let base = repoRoot.appendingPathComponent(relativePath)
        guard let enumerator = FileManager.default.enumerator(
            at: base,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            XCTFail("无法枚举目录：\(base.path)")
            return []
        }
        var result: [URL] = []
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            result.append(url)
        }
        return result.sorted { $0.path < $1.path }
    }

    /// 剥离单行内的字符串字面量与行尾注释，仅保留代码结构用于分号检查。
    private static func stripStringsAndLineComment(_ line: String) -> String {
        var result = ""
        var inString = false
        var escaped = false
        let chars = Array(line)
        var index = 0
        while index < chars.count {
            let ch = chars[index]
            if inString {
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inString = false
                }
                index += 1
                continue
            }
            if ch == "/", index + 1 < chars.count, chars[index + 1] == "/" {
                break
            }
            if ch == "\"" {
                inString = true
                index += 1
                continue
            }
            result.append(ch)
            index += 1
        }
        return result
    }

    func testNoSemicolonPackedStatementsInSources() throws {
        var violations: [String] = []
        for file in try swiftFiles(under: "Sources") {
            let text = try String(contentsOf: file, encoding: .utf8)
            var inMultilineString = false
            for (offset, rawLine) in text.components(separatedBy: "\n").enumerated() {
                let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
                let tripleQuotes = rawLine.components(separatedBy: "\"\"\"").count - 1
                if tripleQuotes % 2 == 1 {
                    inMultilineString.toggle()
                    continue
                }
                if inMultilineString || trimmed.hasPrefix("//") { continue }
                let code = Self.stripStringsAndLineComment(trimmed)
                if code.contains(";") {
                    let rel = file.path.replacingOccurrences(of: repoRoot.path + "/", with: "")
                    violations.append("\(rel):\(offset + 1)")
                }
            }
        }
        XCTAssertTrue(
            violations.isEmpty,
            "Sources 中仍存在同行分号压行（共 \(violations.count) 处）：\(violations.prefix(20).joined(separator: ", "))"
        )
    }

    func testSourceFileSizesStayMaintainable() throws {
        var oversized: [String] = []
        for file in try swiftFiles(under: "Sources") {
            let lines = try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n").count
            if lines > 950 {
                let rel = file.path.replacingOccurrences(of: repoRoot.path + "/", with: "")
                oversized.append("\(rel) (\(lines) 行)")
            }
        }
        XCTAssertTrue(
            oversized.isEmpty,
            "存在超过 950 行的巨型源文件，请按职责拆分：\(oversized.joined(separator: "、"))"
        )
    }

    func testCoreUsesUnifiedDiagnosticLoggerInsteadOfRawStderr() throws {
        var violations: [String] = []
        for file in try swiftFiles(under: "Sources/ComputerHistoryCore") {
            if file.lastPathComponent == "CollectorLog.swift" { continue }
            let text = try String(contentsOf: file, encoding: .utf8)
            for (offset, line) in text.components(separatedBy: "\n").enumerated() {
                if line.contains("FileHandle.standardError.write") {
                    let rel = file.path.replacingOccurrences(of: repoRoot.path + "/", with: "")
                    violations.append("\(rel):\(offset + 1)")
                }
            }
        }
        XCTAssertTrue(
            violations.isEmpty,
            "ComputerHistoryCore 应通过 CollectorDiagnostics 输出诊断信息，避免直写 standardError：\(violations.joined(separator: ", "))"
        )
    }

    func testMenuBarViewsUseDesignTokensForTypography() throws {
        var violations: [String] = []
        for file in try swiftFiles(under: "Sources/computer-history-menubar") {
            if file.lastPathComponent == "DesignTokens.swift" { continue }
            let text = try String(contentsOf: file, encoding: .utf8)
            for (offset, line) in text.components(separatedBy: "\n").enumerated() {
                if line.contains(".font(.system(") {
                    let rel = file.path.replacingOccurrences(of: repoRoot.path + "/", with: "")
                    violations.append("\(rel):\(offset + 1)")
                }
            }
        }
        XCTAssertTrue(
            violations.isEmpty,
            "菜单栏视图应复用 DesignTokens.Typography，避免裸写 .font(.system(...))：\(violations.joined(separator: ", "))"
        )
    }

    func testAppVersionFallbackMatchesVersionFile() throws {
        let versionURL = repoRoot.appendingPathComponent("VERSION")
        let version = try String(contentsOf: versionURL, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(AppVersion.fallbackVersion, version)
    }
}
