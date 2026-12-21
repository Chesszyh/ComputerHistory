import AppKit
import ComputerHistoryCore
import Foundation

/// 十分钟记忆、时间线叙述、日报周报、材料导出与链条校验命令。
enum SummaryCommands {

    static func runVerify(cli: CLIArguments) -> Never {
        let root = cli.outputRoot()
        let generator = MemoryGenerator(
            rootDirectory: root,
            memoriesDirectory: root.appendingPathComponent("memories")
        )
        let issues = generator.validateChain()
        let segments = generator.orderedSegments()
        print("已排序段：\(segments.count)")
        if issues.isEmpty {
            print("✅ 记忆链完整：无自引用、未来引用或成环。")
        } else {
            print("❌ 发现 \(issues.count) 处链条问题：")
            for issue in issues.prefix(20) {
                print("  [\(issue.kind.rawValue)] \(issue.memory)")
                print("      → \(issue.referenced)")
            }
        }
        exit(issues.isEmpty ? 0 : 1)
    }

    static func runSegments(cli: CLIArguments) -> Never {
        let root = cli.outputRoot()
        let memories = cli.value(of: "--memories").map { URL(fileURLWithPath: $0) }
            ?? root.appendingPathComponent("memories")
        let generator = MemoryGenerator(rootDirectory: root, memoriesDirectory: memories)
        let ids = generator.completedSegmentIDs()
        print("可生成记忆的段（已封口）：\(ids.count)")
        for id in ids {
            let name = MemoryWriter.fileName(segmentID: id)
            let done = FileManager.default.fileExists(
                atPath: memories.appendingPathComponent(name).path
            )
            print("  \(done ? "✅" : "  ") \(id)")
        }
        exit(0)
    }

    static func runReportOrExport(cli: CLIArguments) -> Never {
        let root = cli.outputRoot()
        let isReport = cli.has("report") && !cli.has("export")
        do {
            guard let kind = ReportKind(rawValue: cli.value(of: "--kind") ?? "daily") else {
                throw ReportError.invalid("--kind 只支持 daily 或 weekly。")
            }
            if cli.has("export") {
                try executeExport(cli: cli, root: root, kind: kind)
            } else {
                try executeReport(cli: cli, root: root, kind: kind)
            }
            exit(0)
        } catch DeepSeekClient.ClientError.missingAPIKey where isReport {
            warn("\(DeepSeekClient.ClientError.missingAPIKey)\n\(ReportError.offlineModelHint)")
            exit(1)
        } catch {
            warn(String(describing: error))
            exit(1)
        }
    }

    private static func executeExport(cli: CLIArguments, root: URL, kind: ReportKind) throws {
        let date = try cli.value(of: "--day").map { try ReportPeriod.parseDay($0) } ?? Date()
        let period = ReportPeriod(kind: kind, date: date)
        let text: String
        if cli.has("--material") {
            text = try ActivityExport.aiMaterial(root: root, period: period)
        } else {
            guard let report = try ActivityReport.load(root: root, period: period) else {
                throw ReportError.invalid("尚无\(period.title)，请先生成报告，或使用 --material 导出活动材料。")
            }
            text = report.markdown
        }
        let format = cli.value(of: "--format") ?? "md"
        guard ["md", "txt"].contains(format) else {
            throw ReportError.invalid("--format 只支持 md 或 txt。")
        }
        let formatted = ActivityExport.formatted(text, format: format)
        if let path = cli.value(of: "--file") {
            let fileURL = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
            try ActivityExport.write(formatted, to: fileURL)
        } else if !cli.has("--copy") {
            print(formatted)
        }
        if cli.has("--copy") {
            NSPasteboard.general.clearContents()
            guard NSPasteboard.general.setString(formatted, forType: .string) else {
                throw ReportError.invalid("写入剪贴板失败，请重试。")
            }
        }
    }

    private static func executeReport(cli: CLIArguments, root: URL, kind: ReportKind) throws {
        let client = cli.has("--no-model") ? nil : try DeepSeekClient.fromEnvironment(rootDirectory: root)
        let generator = ReportGenerator(root: root, client: client)
        if let day = cli.value(of: "--day") {
            let period = ReportPeriod(kind: kind, date: try ReportPeriod.parseDay(day))
            let report = try generator.generate(
                period: period,
                overwrite: cli.has("--overwrite"),
                waitForLock: cli.has("--wait-lock") ? 120 : 0
            )
            let summaryLine = "已生成\(report.title)\(report.preview ? "（截至当前）" : "")。"
            print(cli.has("--print") ? report.markdown : summaryLine)
        } else {
            guard let lock = ProcessLock(url: GenerationLock.lockURL("report", root: root)) else {
                throw ReportError.pending("后台报告批次正在运行。")
            }
            defer { lock.release() }
            let count = try generator.generateMissing()
            print("已补齐 \(count) 份日报／周报。")
        }
    }

    static func runNarrative(cli: CLIArguments) -> Never {
        let sourceRoot = cli.outputRoot()
        var root = sourceRoot
        if let directory = cli.value(of: "--preview-out") {
            guard let day = cli.value(of: "--day") else {
                warn("预览需要 --day yyyy-MM-dd。")
                exit(1)
            }
            do {
                root = try NarrativePreview.prepare(
                    source: sourceRoot,
                    destination: URL(fileURLWithPath: directory),
                    day: day
                )
            } catch {
                warn("无法准备预览：\(error)")
                exit(1)
            }
        }

        // 与 memorize 同理：并发会让两个进程各写一份相同的条目。
        var lock = GenerationLock.narrative(root: root)
        if cli.has("--wait-lock") {
            let deadline = Date().addingTimeInterval(300)
            while lock == nil, Date() < deadline {
                Thread.sleep(forTimeInterval: 0.2)
                lock = GenerationLock.narrative(root: root)
            }
        }
        guard let generationLock = lock else {
            warn("已有一个叙述生成任务在运行，本次跳过。")
            exit(cli.has("--overwrite") ? 75 : 0)
        }
        defer { generationLock.release() }

        let client = resolveOptionalModelClient(cli: cli, root: sourceRoot)
        let generator = NarrativeGenerator(
            rootDirectory: root,
            client: client,
            recordingDirectory: sourceRoot
        )
        let overwrite = cli.has("--overwrite")
        let limit = cli.value(of: "--limit").flatMap(Int.init)
        // Swift 6.1 的优化构建会破坏此处在分支内直接构造的单元素结果数组。
        var outcomes: [NarrativeGenerator.Outcome] = []
        do {
            if let day = cli.value(of: "--day") {
                let outcome = try generator.generate(day: day, overwrite: overwrite)
                outcomes.append(outcome)
            } else if cli.has("--recent") {
                outcomes = try generator.generateRecent(limit: limit, overwrite: overwrite)
            } else {
                outcomes = try generator.generateMissing(limit: limit, overwrite: overwrite)
            }
        } catch {
            warn("生成失败：\(error)")
            exit(1)
        }

        if outcomes.isEmpty {
            print("没有需要归纳的日期。")
        } else {
            var tokens = 0
            for outcome in outcomes {
                tokens += outcome.usage?.totalTokens ?? 0
                print("  \(outcome.day)  新增 \(outcome.newItems) 条，该日共 \(outcome.totalItems) 条")
            }
            if tokens > 0 {
                print("本次用量 \(tokens) tokens")
            }
        }

        if cli.has("--print") {
            let narrative = ActivityNarrative.load(root: root)
            for group in narrative.groupedByDay().prefix(2) {
                print("\n【\(group.day)】")
                for item in group.items.prefix(12) {
                    print("  \(DateFormatting.hourMinute(item.timestamp))  \(item.title)")
                    print("          \(item.summary)")
                }
            }
        }
        exit(0)
    }

    static func runMemorize(cli: CLIArguments) -> Never {
        if let granularity = cli.value(of: "--granularity"), granularity != "10min" {
            warn("不支持的记忆粒度：\(granularity)。仅支持 10min。")
            exit(1)
        }

        let root = cli.outputRoot()
        guard let generationLock = GenerationLock.memorize(root: root) else {
            warn("已有一个记忆生成任务在运行，本次跳过。")
            exit(0)
        }
        defer { generationLock.release() }

        let memories = cli.value(of: "--memories").map { URL(fileURLWithPath: $0) }
            ?? root.appendingPathComponent("memories")
        let client = resolveOptionalModelClient(cli: cli, root: root)

        do {
            try EventArchive.archiveCompleted(root: root)
        } catch {
            warn("事件归档失败，保留原始文件：\(error)")
        }

        let limit = cli.value(of: "--limit").flatMap(Int.init)
        let generator = MemoryGenerator(
            rootDirectory: root,
            memoriesDirectory: memories,
            client: client
        )
        let overwrite = cli.has("--overwrite")
        var outcomes: [MemoryGenerator.Outcome] = []

        if let segment = cli.value(of: "--segment") {
            do {
                let previous = generator.previousMemoryPath(before: segment)
                let outcome = try generator.generate(
                    segmentID: segment,
                    previousMemoryPath: cli.has("--no-chain") ? nil : previous,
                    overwrite: overwrite
                )
                outcomes.append(outcome)
            } catch {
                warn("生成失败：\(error)")
                exit(1)
            }
        } else {
            var since: Date?
            if let raw = cli.value(of: "--since") {
                since = DateFormatting.parse(raw, pattern: "yyyy-MM-dd'T'HH:mm:ss", isLenient: true)
                if since == nil {
                    warn("--since 需形如 2026-10-14T16:00:00")
                    exit(1)
                }
            }
            outcomes = generator.generateMissing(
                limit: limit,
                overwrite: overwrite,
                since: since,
                recentFirst: cli.has("--recent-first")
            )
        }

        if outcomes.isEmpty {
            print("没有需要生成的段。")
        } else {
            var tokens = 0
            for outcome in outcomes {
                let mark = outcome.usedModel ? "模型" : "事实"
                print("  \(outcome.segmentID)  [\(mark)]  \(outcome.memoryURL.lastPathComponent)")
                tokens += outcome.usage?.totalTokens ?? 0
            }
            print("共生成 \(outcomes.count) 份记忆 → \(memories.path)")
            if tokens > 0 {
                print("本次用量 \(tokens) tokens")
            }
            if cli.has("--print"),
               let last = outcomes.last,
               let text = try? String(contentsOf: last.memoryURL, encoding: .utf8) {
                print("\n" + String(repeating: "─", count: 60) + "\n")
                print(text)
            }
        }

        if client != nil,
           outcomes.contains(where: { MemoryIndex.parse(fileURL: $0.memoryURL)?.generationStatus == "failed" }) {
            warn("模型总结失败，已保留带失败标记的事实摘要；请检查请求详情。")
            exit(1)
        }
        exit(0)
    }

    private static func resolveOptionalModelClient(cli: CLIArguments, root: URL) -> DeepSeekClient? {
        guard !cli.has("--no-model") else { return nil }
        do {
            return try DeepSeekClient.fromEnvironment(rootDirectory: root)
        } catch DeepSeekClient.ClientError.missingAPIKey {
            if FileManager.default.fileExists(atPath: root.appendingPathComponent("model.json").path) {
                warn("模型配置缺少密钥，请在模型设置中填写或使用 --no-model。")
                exit(1)
            }
            warn("未配置模型，使用本地事实摘要。")
            return nil
        } catch {
            warn("模型初始化失败：\(error)")
            exit(1)
        }
    }
}
