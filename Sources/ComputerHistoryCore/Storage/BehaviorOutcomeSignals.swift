import Foundation

/// 离线零模型任务结果证据线索（不读取报告 `material`，不采信无终端回执的主观声称）。
public struct BehaviorOutcomeSignal: Codable, Sendable, Equatable, Identifiable {
    public enum Status: String, Codable, Sendable, Equatable {
        case completed
        case blocked
        case inProgress = "in_progress"
        case unresolved

        public var label: String {
            switch self {
            case .completed: return "已观测完成回执"
            case .blocked: return "已观测阻断/失败"
            case .inProgress: return "已发起待结果"
            case .unresolved: return "待核实"
            }
        }
    }

    public var id: String
    public var title: String
    public var status: Status
    public var reason: String
    public var sourceFiles: [String]
}

/// 扫描近期十分钟记忆中的终端／构建／提交观察证据，归类任务结果状态。
public struct BehaviorOutcomeAnalyzer: Sendable {
    public let root: URL
    public let maxMemories: Int

    public init(root: URL, maxMemories: Int = 80) {
        self.root = root
        self.maxMemories = max(1, maxMemories)
    }

    private static let completedMarkers = [
        "build complete!", "0 failures", "release published:",
        "exit code 0", "all tests passed",
    ]
    private static let blockedMarkers = [
        " failed", "error:", "fatal error", "build failed", "command exited with code 1",
        "command exited with code 2", "segmentation fault",
    ]
    private static let commandMarkers = [
        "swift test", "swift build", "pytest", "npm test", "cargo test", "$ ", "python3 ",
    ]

    public func analyze(endingOn endDate: Date = Date(), timeZone: TimeZone = .current) -> [BehaviorOutcomeSignal] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let cutoff = calendar.date(byAdding: .day, value: -7, to: calendar.startOfDay(for: endDate))
            ?? endDate.addingTimeInterval(-7 * 86_400)

        let index = MemoryIndex.load(from: root.appendingPathComponent("memories"))
        let recent = index.entries
            .filter { $0.granularity == "10min" && $0.startedAt >= cutoff && !$0.generationFailed }
            .sorted { $0.startedAt > $1.startedAt }
            .prefix(maxMemories)

        var signals: [BehaviorOutcomeSignal] = []
        for entry in recent {
            guard let parsed = MemoryIndex.parse(fileURL: entry.fileURL) else { continue }
            let terminalEvidence = extractTerminalLines(from: parsed)
            let (status, reason) = classify(terminalLines: terminalEvidence)
            signals.append(BehaviorOutcomeSignal(
                id: parsed.id,
                title: parsed.title,
                status: status,
                reason: reason,
                sourceFiles: [parsed.id]
            ))
        }
        return signals
    }

    private func extractTerminalLines(from entry: MemoryIndex.Entry) -> [String] {
        // 只采信记录摘要／终端观察小节，不采信“编辑片段”或模型自述完成声明。
        let recordingSections = entry.sections.filter { section in
            let lower = section.heading.lowercased()
            return section.heading.contains("终端")
                || lower.contains("terminal")
                || lower.contains("iterm")
                || lower.contains("ghostty")
                || lower.contains("xcode")
        }
        var lines: [String] = []
        for section in recordingSections {
            var editing = false
            for raw in section.content.split(whereSeparator: \.isNewline) {
                let line = String(raw).trimmingCharacters(in: .whitespaces)
                if raw.hasPrefix("- ") {
                    editing = line.contains("编辑片段") || line.contains("草稿") || line.contains("控件变化")
                        || line.contains("输入")
                }
                if editing || line.contains("编辑片段") || line.contains("草稿") { continue }
                lines.append(line)
            }
        }
        return lines
    }

    private func classify(terminalLines: [String]) -> (BehaviorOutcomeSignal.Status, String) {
        guard !terminalLines.isEmpty else {
            return (.unresolved, "缺少可归属的终端或构建输出证据")
        }
        let lowered = terminalLines.map { $0.lowercased() }
        if lowered.contains(where: { line in Self.blockedMarkers.contains(where: line.contains) }) {
            return (.blocked, "在记录的终端/构建输出中观察到失败或错误标记")
        }
        if lowered.contains(where: { line in Self.completedMarkers.contains(where: line.contains) }) {
            return (.completed, "在记录的终端/构建输出中观察到通过、构建完成或提交回执")
        }
        if lowered.contains(where: { line in Self.commandMarkers.contains(where: line.contains) }) {
            return (.inProgress, "仅观察到命令调用，未见最终结果回执")
        }
        return (.unresolved, "仅含摘要或普通文本，不足以确认结果状态")
    }
}
