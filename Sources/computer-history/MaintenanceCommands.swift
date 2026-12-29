import AppKit
import ComputerHistoryCore
import Foundation

/// 权限检查、运行状态、进程停止、密钥管理、行为归档与备份命令。
enum MaintenanceCommands {

    static func runBehaviorRollup(cli: CLIArguments) -> Never {
        let validOut = cli.value(of: "--out").map { !$0.isEmpty && !$0.hasPrefix("--") } == true
        if cli.has("--out") && !validOut {
            warn("用法：computer-history behavior-rollup [--out <目录>]")
            exit(1)
        }
        var rollup = BehaviorRollup(root: cli.outputRoot())
        do {
            let result = try rollup.append()
            print(
                "行为归档：新增封口段 \(result.sealedSegmentsAppended) 个，"
                    + "已归档跳过 \(result.archivedSegmentsSkipped) 个，"
                    + "离开日记录新增或更新 \(result.awayDaysAppended) 条。"
            )
            exit(0)
        } catch {
            warn("行为归档失败：\(error.localizedDescription)")
            exit(1)
        }
    }

    static func runPermissions(cli: CLIArguments) -> Never {
        do {
            if let kind = cli.value(of: "--request") {
                try PermissionStatus.request(kind)
            }
            let data = try JSONEncoder().encode(PermissionStatus.current())
            FileHandle.standardOutput.write(data)
            exit(0)
        } catch {
            warn(String(describing: error))
            exit(1)
        }
    }

    static func runVersion() -> Never {
        print(AppVersion.cliDescription)
        exit(0)
    }

    static func runSchemaVersion() -> Never {
        for kind in EventStreamEventKind.allCases {
            print(kind.rawValue)
        }
        exit(0)
    }

    static func runCheck(cli: CLIArguments) -> Never {
        let trusted = InputTap.hasAccessibilityPermission
        let listen = InputTap.hasInputMonitoringPermission
        let screen = CGPreflightScreenCaptureAccess()
        print("辅助功能权限：\(trusted ? "已授予" : "未授予")")
        print("输入监控权限：\(listen ? "已授予" : "未授予")（快捷键与按键需要）")
        print("屏幕录制权限：\(screen ? "已授予" : "未授予")（窗口文字识别需要）")
        if !trusted {
            print("  请在 系统设置 → 隐私与安全性 → 辅助功能 中勾选本程序。")
            print("  缺该权限时键盘/鼠标与 AX 树都采不到。")
        }
        if !listen {
            print("  若需采集快捷键，请在 系统设置 → 隐私与安全性 → 输入监控 中勾选本程序。")
        }
        let root = cli.outputRoot()
        print("落盘目录：\(root.path)")
        let seg = root.appendingPathComponent("segments")
        if FileManager.default.fileExists(atPath: seg.path) {
            let count = (try? FileManager.default.contentsOfDirectory(
                at: seg,
                includingPropertiesForKeys: nil
            ).count) ?? 0
            print("  已有 segment：\(count)")
        } else {
            print("  尚不存在，采集时会自动创建。")
        }
        exit(0)
    }

    static func runStatus(cli: CLIArguments) -> Never {
        let root = cli.outputRoot()
        let running = CollectorProcessLease.runningIdentity(root: root) != nil
        print("采集进程：\(running ? "运行中" : "未运行")")
        print("运行输入监听：\(InputListeningStatus.load(root: root)?.label ?? "状态未知")")
        let seg = root.appendingPathComponent("segments")
        let cfg = loadConfigOrExit(root: root)
        print("落盘目录：\(seg.path)")
        var retentionParts = [
            "原始段总量 \(cfg.retention.maxTotalBytes / 1_048_576) MB",
            "最长 \(cfg.retention.maxAgeDays) 天",
        ]
        if cfg.retention.requestsMaxAgeDays > 0 {
            retentionParts.append("请求 \(cfg.retention.requestsMaxAgeDays) 天")
        }
        if cfg.retention.requestsMaxTotalBytes > 0 {
            retentionParts.append("请求上限 \(cfg.retention.requestsMaxTotalBytes / 1_048_576) MB")
        }
        if cfg.retention.memoriesMaxAgeDays > 0 {
            retentionParts.append("记忆 \(cfg.retention.memoriesMaxAgeDays) 天")
        }
        if cfg.retention.reportsMaxAgeDays > 0 {
            retentionParts.append("报告 \(cfg.retention.reportsMaxAgeDays) 天")
        }
        if cfg.retention.behaviorRollupMaxAgeDays > 0 {
            retentionParts.append("归档 \(cfg.retention.behaviorRollupMaxAgeDays) 天")
        }
        print("保留策略：" + retentionParts.joined(separator: "，"))
        print("屏蔽应用：\(cfg.policy.blocklist.count) 项")

        let data = CollectorStatus.read(root: root).data
        let earliestText = data.earliest.map { DateFormatting.dateHourMinute($0) } ?? "-"
        let latestText = data.latest.map { DateFormatting.dateHourMinute($0) } ?? "-"
        print("segment 数：\(data.segmentCount)")
        print("时间范围：\(earliestText) → \(latestText)")
        print("事件总数：\(data.eventCountIncomplete ? "至少 " : "")\(data.eventCount)")
        print("占用空间：\(data.bytes / 1_048_576) MiB")
        exit(0)
    }

    static func runModelKey(cli: CLIArguments) -> Never {
        let root = cli.outputRoot()
        do {
            if cli.has("--all"), cli.has("--authorize") {
                let groups = try ModelGroups.load(root: root)
                let endpoints = try groups.withExplicitEndpoints().endpoints ?? []
                for endpoint in endpoints where try ModelAPIKey.contains(root: root, groupID: endpoint.id) {
                    try ModelAPIKey.authorize(root: root, groupID: endpoint.id)
                }
                print("已恢复已保存端点的密钥访问。")
                exit(0)
            }
            let settings = try ModelSettings.load(root: root)
            let fallback = cli.has("--fallback")
            let groupID = fallback ? settings?.fallback?.credentialGroupID : settings?.credentialGroupID
            if fallback, settings?.credentialGroupID != nil, settings?.fallback == nil {
                throw ReportError.invalid("请先在 model.json 中选择备用模型组。")
            }
            if cli.has("--check") || cli.has("--authorize") {
                guard !(cli.has("--check") && cli.has("--authorize")) else {
                    throw ReportError.invalid("--check 与 --authorize 不能同时使用。")
                }
                if cli.has("--authorize") {
                    try ModelAPIKey.authorize(root: root, fallback: fallback, groupID: groupID)
                    print("模型密钥访问已恢复。")
                    exit(0)
                }
                guard let key = try ModelAPIKey.load(root: root, fallback: fallback, groupID: groupID),
                      !key.isEmpty else {
                    throw ReportError.invalid("当前模型端点没有保存密钥。")
                }
                print("模型密钥可读取。")
                exit(0)
            }
            let data = FileHandle.standardInput.readDataToEndOfFile()
            guard let rawKey = String(data: data, encoding: .utf8) else {
                throw ReportError.invalid("请从标准输入提供模型密钥。")
            }
            let trimmedKey = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedKey.isEmpty else {
                throw ReportError.invalid("请从标准输入提供模型密钥。")
            }
            try ModelAPIKey.save(trimmedKey, root: root, fallback: fallback, groupID: groupID)
            print("模型密钥已保存到系统钥匙串。")
            exit(0)
        } catch {
            warn(String(describing: error))
            exit(1)
        }
    }

    static func runBackup(cli: CLIArguments) -> Never {
        let root = cli.outputRoot()
        do {
            if cli.has("--disable") {
                if var settings = try BackupSettings.load(root: root) {
                    settings.enabled = false
                    try settings.save(root: root)
                }
                print("GitHub 备份已关闭。")
                exit(0)
            }
            let parsedFrequency: BackupSettings.Frequency?
            if let rawFrequency = cli.value(of: "--frequency") {
                guard let freq = BackupSettings.Frequency(rawValue: rawFrequency) else {
                    throw ReportError.invalid("--frequency 只支持 hourly、6h、daily、weekly 或 manual。")
                }
                parsedFrequency = freq
            } else {
                parsedFrequency = nil
            }
            if let repository = cli.value(of: "--repository") {
                let frequency = try parsedFrequency ?? BackupSettings.load(root: root)?.frequency ?? .daily
                try BackupSettings(repository: repository, frequency: frequency).save(root: root)
                print("已启用 GitHub 私有备份：\(repository)（频率：\(frequency.label)）。")
                exit(0)
            }
            if let parsedFrequency {
                guard var settings = try BackupSettings.load(root: root) else {
                    throw ReportError.invalid("请先通过 --repository 配置 GitHub 私有备份仓库。")
                }
                settings.frequency = parsedFrequency
                try settings.save(root: root)
                print("已更新 GitHub 备份频率为：\(parsedFrequency.label)。")
                exit(0)
            }
            if cli.has("--automatic") && cli.has("--prune-removed") {
                throw ReportError.invalid("--prune-removed 只能手动执行，不能与 --automatic 同时使用。")
            }
            let status = try GitHubBackup(root: root).sync(
                automatic: cli.has("--automatic"),
                pruneRemovedArchives: cli.has("--prune-removed")
            )
            if let commit = status.commit {
                print("备份远端已确认：\(commit)")
            } else {
                print("GitHub 备份未启用。")
            }
            exit(0)
        } catch {
            warn(String(describing: error))
            exit(1)
        }
    }

    static func runPrune(cli: CLIArguments) -> Never {
        let root = cli.outputRoot()
        guard let lock = ProcessLock(url: GenerationLock.lockURL("prune", root: root)) else {
            print("已有数据清理任务正在运行，本次跳过。")
            exit(0)
        }
        defer { lock.release() }
        let cfg = loadConfigOrExit(root: root)
        let collectorRunning = CollectorProcessLease.runningIdentity(root: root) != nil
        let report: DataRetentionReport
        if collectorRunning {
            report = DataRetentionPruner.pruneDerived(rootDirectory: root, retention: cfg.retention)
        } else {
            report = DataRetentionPruner.pruneAll(rootDirectory: root, retention: cfg.retention)
        }
        let segSummary = collectorRunning
            ? "原始段由运行中采集器管理"
            : "原始段 \(report.segments.removedSegments)（释放 \(report.segments.freedBytes / 1_048_576) MiB）"
        print(
            "保留清理完成：\(segSummary)、"
                + "请求 \(report.removedRequests)（释放 \(report.freedRequestBytes / 1_048_576) MiB，"
                + "当月保护 \(report.protectedCurrentMonthRequests)）、"
                + "记忆 \(report.removedMemories)、报告/导出 \(report.removedReports)、"
                + "行为归档行 \(report.removedRollupLines)。"
        )
        if !report.failures.isEmpty {
            for failure in report.failures { warn(failure) }
            exit(1)
        }
        exit(0)
    }

    static func runStop(cli: CLIArguments) -> Never {
        let root = cli.outputRoot()
        do {
            var target: (CollectorProcessIdentity, CollectorProcessLease.Role)?
            let deadline = ProcessInfo.processInfo.systemUptime + 1
            while target == nil {
                var pending: CollectorProcessLease.Role?
                for role in [CollectorProcessLease.Role.supervisor, .collector] {
                    if let identity = CollectorProcessLease.runningIdentity(root: root, role: role) {
                        target = (identity, role)
                        break
                    }
                    if try CollectorProcessLease.isHeld(root: root, role: role) {
                        pending = role
                        break
                    }
                }
                guard let pending else { break }
                guard ProcessInfo.processInfo.systemUptime < deadline else {
                    let label = pending == .supervisor ? "监督进程" : "采集进程"
                    warn("\(label)身份尚未就绪，请稍后重试。")
                    exit(1)
                }
                Thread.sleep(forTimeInterval: 0.02)
            }
            guard let (identity, role) = target else {
                print("未找到运行中的采集或监督进程。")
                exit(0)
            }
            print("正在停止采集（pid \(identity.pid)），等待当前段封口…")
            let signal = role == .supervisor ? SIGTERM : SIGINT
            let code = try identity.stop(signal: signal, timeout: 10)
            guard code == 0 else {
                warn("停止时进程以退出码 \(code) 结束，请检查采集日志。")
                exit(code)
            }
            print("已停止。")
            exit(0)
        } catch {
            warn("无法确认采集已停止：\(error.localizedDescription)")
            exit(1)
        }
    }

    static func runIndex(cli: CLIArguments) -> Never {
        let root = cli.outputRoot()
        do {
            let result = try SearchIndex.sync(root: root, rebuild: cli.has("--rebuild"))
            let mode = result.rebuilt ? "已重建" : "已增量更新"
            print("检索索引\(mode)：写入 \(result.indexed) 条，移除 \(result.removed) 个过期来源。")
            exit(0)
        } catch {
            warn("同步检索索引失败：\(error)")
            exit(1)
        }
    }

    static func runSearch(cli: CLIArguments) -> Never {
        let root = cli.outputRoot()
        let zone = cli.value(of: "--timezone").flatMap(TimeZone.init(identifier:)) ?? .current
        let source = cli.value(of: "--source") ?? "summaries"
        let includeRaw = cli.has("--raw")
        let kinds: Set<String>
        switch source {
        case "summaries":
            kinds = includeRaw
                ? ["memory", "narrative", "daily", "weekly"]
                : ["memory", "narrative", "daily", "weekly", "away"]
        case "long_term":
            kinds = ["long_term"]
        case "all":
            kinds = includeRaw
                ? ["memory", "narrative", "daily", "weekly", "long_term"]
                : ["memory", "narrative", "daily", "weekly", "away", "long_term"]
        default:
            warn("--source 只支持 summaries、long_term 或 all。")
            exit(1)
        }
        let limit = cli.value(of: "--limit").flatMap(Int.init) ?? 8
        let query = SearchIndex.Query(
            terms: cli.values(of: "--query"),
            fromDay: cli.value(of: "--from"),
            toDay: cli.value(of: "--to"),
            app: cli.value(of: "--app"),
            kinds: kinds,
            limit: limit,
            timeZone: zone,
            includeRaw: includeRaw
        )
        do {
            let hits = try SearchIndex.search(root: root, query: query)
            if (cli.value(of: "--format") ?? "text") == "json" {
                let data = try EventStreamJSON.makeEncoder().encode(hits)
                FileHandle.standardOutput.write(data)
                FileHandle.standardOutput.write(Data("\n".utf8))
            } else if hits.isEmpty {
                print("未找到匹配记录。")
            } else {
                for hit in hits {
                    print("[\(hit.localDate)] \(hit.kind) · \(hit.title) (\(hit.sourcePath))")
                    print("  \(hit.snippet)")
                }
            }
            exit(0)
        } catch {
            warn("检索失败：\(error)")
            exit(1)
        }
    }

    static func runDiagnose(cli: CLIArguments) -> Never {
        let root = cli.outputRoot()
        let report = DiagnosticReport.render(root: root)
        do {
            if let path = cli.value(of: "--file") {
                let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
                try ActivityExport.write(report, to: url)
            } else if !cli.has("--copy") {
                FileHandle.standardOutput.write(Data(report.utf8))
            }
            if cli.has("--copy") {
                NSPasteboard.general.clearContents()
                guard NSPasteboard.general.setString(report, forType: .string) else {
                    throw ReportError.invalid("写入剪贴板失败，请重试。")
                }
            }
            exit(0)
        } catch {
            warn("导出诊断报告失败：\(error)")
            exit(1)
        }
    }

    static func runPause(cli: CLIArguments) -> Never {
        let root = cli.outputRoot()
        guard let rawDuration = cli.value(of: "--duration"),
              let duration = CollectorControl.PauseDuration(rawValue: rawDuration) else {
            warn("用法：computer-history pause --duration 30m|1h|tomorrow [--out <目录>]")
            exit(1)
        }
        let resumeAt = duration.resumeDate()
        do {
            try CollectorControl.update(root: root, recording: false, pauseResumeAt: .some(resumeAt))
            print("已\(duration.label)，将在 \(DateFormatting.dateHourMinute(resumeAt)) 自动恢复。")
            exit(0)
        } catch {
            warn("设置定时暂停失败：\(error)")
            exit(1)
        }
    }

    static func runResume(cli: CLIArguments) -> Never {
        let root = cli.outputRoot()
        do {
            try CollectorControl.update(root: root, recording: true, pauseResumeAt: .some(nil))
            print("已恢复记录。")
            exit(0)
        } catch {
            warn("恢复记录失败：\(error)")
            exit(1)
        }
    }

    static func runClear(cli: CLIArguments) -> Never {
        let root = cli.outputRoot()
        guard cli.has("--yes") else {
            warn("彻底清除不可撤销，请显式传入 --yes 确认。")
            exit(1)
        }
        let filters = ["--app", "--from", "--to"]
        let options = filters + ["--scope"]
        guard !cli.raw.contains(where: { token in options.contains { token.hasPrefix($0 + "=") } }),
              options.allSatisfy({ flag in cli.raw.filter { $0 == flag }.count <= 1 }) else {
            warn("清除条件不可重复，请使用 --选项 值 格式。")
            exit(1)
        }
        if filters.contains(where: cli.has) {
            guard filters.allSatisfy({ flag in
                cli.value(of: flag).map {
                    !$0.hasPrefix("--") && !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                } == true
            }),
                ["10m", "1h", "today", "all"].contains(cli.value(of: "--scope") ?? "today") else {
                warn("--app、--from 和 --to 必须同时提供且各指定一次。")
                exit(1)
            }
        }
        let scope: HistoryClearScope
        if let appID = cli.value(of: "--app"),
           let fromRaw = cli.value(of: "--from"),
           let toRaw = cli.value(of: "--to") {
            let parser = Date.ISO8601FormatStyle(includingFractionalSeconds: false)
            guard let start = try? parser.parse(fromRaw), let end = try? parser.parse(toRaw), end >= start else {
                warn("--from 与 --to 需为合法 ISO8601 时间戳且结束不早于开始。")
                exit(1)
            }
            scope = .applicationSession(bundleID: appID, start: start, end: end)
        } else {
            switch cli.value(of: "--scope") {
            case "10m": scope = .lastTenMinutes
            case "1h": scope = .lastHour
            case "today": scope = .today
            case "all": scope = .all
            default:
                warn("用法：computer-history clear --scope 10m|1h|today|all --yes [--out <目录>]")
                exit(1)
            }
        }
        let report = HistoryClearer.clear(root: root, scope: scope)
        let status = report.failures.isEmpty ? "已清除" : "清除未完成"
        print(
            "\(status)（\(scope.label)）：段 \(report.segmentsRemoved)（裁剪 \(report.segmentsTrimmed)）、"
                + "记忆 \(report.memoriesRemoved)、叙述 \(report.narrativeItemsRemoved)、"
                + "请求 \(report.requestsRemoved)、报告 \(report.reportsRemoved)、"
                + "跳过活动段 \(report.skippedActiveSegments)。"
        )
        if let warning = report.remoteBackupWarning {
            warn(warning)
        }
        if !report.failures.isEmpty {
            for failure in report.failures { warn(failure) }
            exit(1)
        }
        exit(0)
    }

    static func runLocalModels(cli: CLIArguments) -> Never {
        final class ResultBox: @unchecked Sendable {
            var services: [LocalModelDiscovery.Service] = []
        }
        let semaphore = DispatchSemaphore(value: 0)
        let box = ResultBox()
        Task.detached {
            box.services = await LocalModelDiscovery.discover()
            semaphore.signal()
        }
        _ = semaphore.wait(timeout: .now() + 5)
        let services = box.services
        if (cli.value(of: "--format") ?? "text") == "json" {
            if let data = try? EventStreamJSON.makeEncoder().encode(services) {
                FileHandle.standardOutput.write(data)
                FileHandle.standardOutput.write(Data("\n".utf8))
            }
        } else if services.isEmpty {
            print("未探测到运行中的本机 Ollama（11434）或 LM Studio（1234）服务。")
        } else {
            for service in services {
                print("\(service.provider)（\(service.baseURL.absoluteString)）：")
                for model in service.models {
                    print("  - \(model)")
                }
            }
        }
        exit(0)
    }

    static func runInsights(cli: CLIArguments) -> Never {
        let root = cli.outputRoot()
        let endDate: Date
        if let rawDay = cli.value(of: "--day") {
            guard let parsed = DateFormatting.parse(rawDay, pattern: "yyyy-MM-dd", isLenient: false) else {
                warn("--day 需形如 yyyy-MM-dd。")
                exit(1)
            }
            endDate = parsed
        } else {
            endDate = Date()
        }
        let report = WeeklyInsightsAnalyzer(root: root).analyze(endingOn: endDate)
        if (cli.value(of: "--format") ?? "text") == "json" {
            if let data = try? EventStreamJSON.makeEncoder().encode(report) {
                FileHandle.standardOutput.write(data)
                FileHandle.standardOutput.write(Data("\n".utf8))
            }
        } else {
            FileHandle.standardOutput.write(Data(report.renderText().utf8))
        }
        exit(0)
    }

    static func runMCP(cli: CLIArguments) -> Never {
        MCPServer(root: cli.outputRoot()).runStdio()
        exit(0)
    }

    static func runBehaviorState(cli: CLIArguments) -> Never {
        let root = cli.outputRoot()
        let zone = cli.value(of: "--timezone").flatMap(TimeZone.init(identifier:)) ?? .current
        let day: String
        if let rawDay = cli.value(of: "--day") {
            guard DateFormatting.parse(rawDay, pattern: "yyyy-MM-dd", timeZone: zone, isLenient: false) != nil else {
                warn("--day 需形如 yyyy-MM-dd。")
                exit(1)
            }
            day = rawDay
        } else {
            day = DateFormatting.day(Date(), timeZone: zone)
        }
        do {
            if cli.has("--clear-tag") {
                try BehaviorTagStore.remove(date: day, root: root)
            } else if let rawTag = cli.value(of: "--tag"), !rawTag.isEmpty {
                let preset = BehaviorSelfTag.preset(for: rawTag)
                let tag = BehaviorSelfTag(
                    date: day,
                    tag: rawTag,
                    note: cli.value(of: "--note"),
                    suppressDeviationInference: preset?.suppressesDeviation ?? false
                )
                try BehaviorTagStore.set(tag, root: root)
            }
        } catch {
            warn("保存用户标记失败：\(error)")
            exit(1)
        }
        let options = BehaviorBaselineOptions(
            lookbackDays: cli.value(of: "--lookback").flatMap(Int.init) ?? 90,
            minDays: cli.value(of: "--min-days").flatMap(Int.init) ?? 7
        )
        let report = BehaviorStateEngine(root: root, timeZone: zone, options: options).evaluate(day: day)
        if (cli.value(of: "--format") ?? "text") == "json" {
            if let data = try? EventStreamJSON.makeEncoder().encode(report) {
                FileHandle.standardOutput.write(data)
                FileHandle.standardOutput.write(Data("\n".utf8))
            }
        } else {
            FileHandle.standardOutput.write(Data(report.renderText().utf8))
        }
        exit(0)
    }
}
