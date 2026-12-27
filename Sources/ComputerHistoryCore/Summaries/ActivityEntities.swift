import Foundation

/// 从单段事件与模型摘要中提取的结构化活动线索；
/// `identifiers` 与 `references` 必须能在原始证据文本中逐字核对。
public struct ActivityEntities: Codable, Sendable, Equatable {
    public static let sectionHeading = "结构化线索"
    public static let maxItemsPerField = 12

    public var projects: [String]
    public var topics: [String]
    public var identifiers: [String]
    public var references: [String]
    public var decisions: [String]

    public init(
        projects: [String] = [],
        topics: [String] = [],
        identifiers: [String] = [],
        references: [String] = [],
        decisions: [String] = []
    ) {
        self.projects = projects
        self.topics = topics
        self.identifiers = identifiers
        self.references = references
        self.decisions = decisions
    }

    public var isEmpty: Bool {
        projects.isEmpty && topics.isEmpty && identifiers.isEmpty && references.isEmpty && decisions.isEmpty
    }

    public func merged(with other: Self) -> Self {
        Self(
            projects: Self.deduplicated(projects + other.projects),
            topics: Self.deduplicated(topics + other.topics),
            identifiers: Self.deduplicated(identifiers + other.identifiers),
            references: Self.deduplicated(references + other.references),
            decisions: Self.deduplicated(decisions + other.decisions)
        )
    }

    /// 供日报材料使用的紧凑汇总行；全空时返回 nil。
    public var materialLine: String? {
        var parts: [String] = []
        if !projects.isEmpty { parts.append("项目：" + projects.joined(separator: "、")) }
        if !topics.isEmpty { parts.append("主题：" + topics.joined(separator: "、")) }
        if !references.isEmpty { parts.append("引用：" + references.joined(separator: "、")) }
        if !identifiers.isEmpty { parts.append("标识：" + identifiers.prefix(8).joined(separator: "、")) }
        if !decisions.isEmpty { parts.append("决定：" + decisions.joined(separator: "；")) }
        return parts.isEmpty ? nil : "关键线索：" + parts.joined(separator: " | ")
    }

    private static let githubRepoRegex = try? NSRegularExpression(
        pattern: #"https?://github\.com/([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)"#,
        options: [.caseInsensitive]
    )
    private static let pullURLRegex = try? NSRegularExpression(
        pattern: #"github\.com/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+/(pull|issues)/(\d+)"#,
        options: [.caseInsensitive]
    )
    private static let prMentionRegex = try? NSRegularExpression(
        pattern: #"\b(PR|MR|Issue)\s*#(\d{1,7})\b"#,
        options: [.caseInsensitive]
    )
    private static let fileIdentifierRegex = try? NSRegularExpression(
        pattern: #"\b([A-Za-z0-9_][A-Za-z0-9_.-]{0,55}\.(?:swift|py|ts|tsx|js|jsx|go|rs|md|json|yaml|yml|toml|sql|sh))\b"#
    )
    private static let ignoredGitHubOwners: Set<String> = [
        "settings", "orgs", "topics", "explore", "marketplace", "notifications", "issues", "pulls", "features",
    ]

    /// 结合确定性事件抽取与可选模型 `### 结构化线索` 小节（过滤未在证据中逐字出现的标识与引用）。
    public static func extract(
        events: [EventStreamRecord],
        digest: SegmentDigest,
        summaryText: String? = nil
    ) -> Self {
        let corpus = buildEvidenceCorpus(events: events, digest: digest)
        let foldedCorpus = corpus.lowercased()
        var projects: [String] = []
        var references: [String] = []
        var identifiers: [String] = []

        for match in Self.matches(githubRepoRegex, in: corpus) {
            guard match.numberOfRanges >= 2,
                  let range = Range(match.range(at: 1), in: corpus) else { continue }
            var repo = String(corpus[range])
            if repo.hasSuffix(".git") { repo.removeLast(4) }
            let owner = repo.split(separator: "/").first.map { $0.lowercased() } ?? ""
            guard !owner.isEmpty, !ignoredGitHubOwners.contains(owner) else { continue }
            projects.append(repo)
        }

        for match in Self.matches(pullURLRegex, in: corpus) {
            guard match.numberOfRanges >= 3,
                  let kindRange = Range(match.range(at: 1), in: corpus),
                  let numRange = Range(match.range(at: 2), in: corpus) else { continue }
            let label = corpus[kindRange].lowercased() == "pull" ? "PR" : "Issue"
            references.append("\(label) #\(corpus[numRange])")
        }

        for match in Self.matches(prMentionRegex, in: corpus) {
            guard match.numberOfRanges >= 3,
                  let kindRange = Range(match.range(at: 1), in: corpus),
                  let numRange = Range(match.range(at: 2), in: corpus) else { continue }
            let rawKind = corpus[kindRange].uppercased()
            let label = rawKind == "ISSUE" ? "Issue" : rawKind
            references.append("\(label) #\(corpus[numRange])")
        }

        for match in Self.matches(fileIdentifierRegex, in: corpus) {
            guard match.numberOfRanges >= 2,
                  let range = Range(match.range(at: 1), in: corpus) else { continue }
            identifiers.append(String(corpus[range]))
        }

        let deterministic = Self(
            projects: Self.deduplicated(projects),
            topics: [],
            identifiers: Self.deduplicated(identifiers),
            references: Self.deduplicated(references),
            decisions: []
        )

        guard let summaryText else { return deterministic }
        let parsed = parseModelSection(from: summaryText)
        let verifiedIdentifiers = parsed.identifiers.filter { token in
            foldedCorpus.contains(token.lowercased())
        }
        let verifiedReferences = parsed.references.filter { ref in
            let lowered = ref.lowercased()
            if foldedCorpus.contains(lowered) { return true }
            // 兼容模型把 /pull/123 规范化为 PR #123 的写法。
            if let digits = ref.split(whereSeparator: { !$0.isNumber }).last, !digits.isEmpty {
                return foldedCorpus.contains("/pull/\(digits)")
                    || foldedCorpus.contains("/issues/\(digits)")
                    || foldedCorpus.contains("#\(digits)")
            }
            return false
        }
        let verified = Self(
            projects: parsed.projects,
            topics: parsed.topics,
            identifiers: verifiedIdentifiers,
            references: verifiedReferences,
            decisions: parsed.decisions
        )
        return deterministic.merged(with: verified)
    }

    static func parseModelSection(from text: String) -> Self {
        let marker = "### \(sectionHeading)"
        let lines = text.components(separatedBy: "\n")
        guard let startIndex = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == marker }) else {
            return Self()
        }
        var projects: [String] = []
        var topics: [String] = []
        var identifiers: [String] = []
        var references: [String] = []
        var decisions: [String] = []

        for line in lines[(startIndex + 1)...] {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("## ") || trimmed.hasPrefix("### ") { break }
            guard trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") else { continue }
            let body = String(trimmed.dropFirst(2))
            guard let colon = body.firstIndex(where: { $0 == "：" || $0 == ":" }) else { continue }
            let key = body[..<colon].trimmingCharacters(in: .whitespaces)
            let rawValue = String(body[body.index(after: colon)...])
            let items = splitListValues(rawValue)
            switch key {
            case "项目": projects.append(contentsOf: items)
            case "主题": topics.append(contentsOf: items)
            case "标识": identifiers.append(contentsOf: items)
            case "引用": references.append(contentsOf: items)
            case "决定": decisions.append(contentsOf: items)
            default: break
            }
        }
        return Self(
            projects: deduplicated(projects),
            topics: deduplicated(topics),
            identifiers: deduplicated(identifiers),
            references: deduplicated(references),
            decisions: deduplicated(decisions)
        )
    }

    /// 供 `MemoryWriter` 写入单行 frontmatter 方括号列表。
    static func formatFrontmatterList(_ items: [String]) -> String {
        let cleaned = items.map {
            $0.replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: ",", with: " ")
                .replacingOccurrences(of: "[", with: "(")
                .replacingOccurrences(of: "]", with: ")")
                .trimmingCharacters(in: .whitespaces)
        }.filter { !$0.isEmpty }
        return "[" + cleaned.joined(separator: ", ") + "]"
    }

    /// 供 `MemoryIndex` 解析单行 frontmatter 方括号列表。
    static func parseFrontmatterList(in text: String, key: String) -> [String] {
        let prefix = "\(key): "
        var inFrontmatter = false
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if line == "---" {
                if inFrontmatter { break }
                inFrontmatter = true
                continue
            }
            guard inFrontmatter, line.hasPrefix(prefix) else { continue }
            let raw = line.dropFirst(prefix.count)
                .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            return raw.split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
        }
        return []
    }

    private static func buildEvidenceCorpus(events: [EventStreamRecord], digest: SegmentDigest) -> String {
        var chunks: [String] = []
        for activity in digest.activities {
            chunks.append(contentsOf: activity.windowTitles)
            chunks.append(contentsOf: activity.urls)
            chunks.append(contentsOf: activity.typedTexts)
        }
        for event in events {
            if let title = event.window?.title { chunks.append(title) }
            if let url = event.window?.url { chunks.append(url) }
            if let text = event.keyboard?.text { chunks.append(text) }
            if let selected = event.selection?.selectedText { chunks.append(selected) }
            if let ax = event.ax?.text { chunks.append(String(ax.prefix(4000))) }
        }
        return chunks.joined(separator: "\n")
    }

    private static func splitListValues(_ raw: String) -> [String] {
        raw.split(whereSeparator: { ",、，;；".contains($0) })
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " `\"'")) }
            .filter { !$0.isEmpty && $0 != "无" && $0 != "暂无" && $0.lowercased() != "none" }
    }

    private static func deduplicated(_ items: [String]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for item in items {
            let trimmed = item.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.count <= 80 else { continue }
            let key = trimmed.lowercased()
            if seen.insert(key).inserted {
                out.append(trimmed)
                if out.count >= maxItemsPerField { break }
            }
        }
        return out
    }

    private static func matches(_ regex: NSRegularExpression?, in text: String) -> [NSTextCheckingResult] {
        guard let regex else { return [] }
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
    }
}
