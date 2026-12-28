import ComputerHistoryCore
import Foundation

/// 后台守护进程与子任务队列监督命令（`computer-history supervise`）。
enum SuperviseCommand {
    private static let detachedLogFlag = "--internal-detached-log"

    private struct GenerationTask {
        var label: String
        var arguments: [String]
    }

    static func run(cli: CLIArguments, inheritedLogFlags: [Int32: String]) -> Never {
        // 脱离会话后 stdout 指向文件，默认全缓冲会让监督进程的日志长时间不可见。
        setvbuf(stdout, nil, _IOLBF, 0)
        setvbuf(stderr, nil, _IONBF, 0)

        let root = cli.outputRoot()
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let logURL = root.appendingPathComponent("collector.log")
        let log = CollectorLog(url: logURL)
        let detached = cli.has(detachedLogFlag)
        let logStreams = detached ? [STDOUT_FILENO, STDERR_FILENO] : log.attachedStandardStreams()
        guard redirectOutput(to: log, streams: logStreams) else { exit(1) }

        guard let exe = CollectorSupervisor.currentExecutablePath() else {
            warn("无法确定可执行文件路径，无法常驻。")
            exit(1)
        }

        if cli.has("--daemon") {
            launchDetachedDaemon(cli: cli, root: root, exe: exe, logURL: logURL)
        }

        let stopRequest = SupervisorStopRequest()
        let supervisorLease: CollectorProcessLease
        let cfg: CollectorConfig
        do {
            supervisorLease = try CollectorProcessLease(root: root, role: .supervisor)
            if CollectorProcessLease.runningIdentity(root: root) != nil {
                supervisorLease.release()
                print("已有采集实例，监督退出。")
                exit(0)
            }
            cfg = loadConfigOrExit(root: root)
            if detached {
                do {
                    try CollectorSupervisor.rotateLog(at: logURL, maxBytes: cfg.maxLogBytes)
                } catch {
                    warn("日志启动轮转失败：\(error)")
                }
            }
            try supervisorLease.publish()
        } catch CollectorProcessLease.LeaseError.alreadyRunning {
            print("已有监督实例，监督退出。")
            exit(0)
        } catch {
            warn("无法登记监督进程：\(error)")
            exit(1)
        }

        runSupervisorLoop(
            cli: cli,
            root: root,
            exe: exe,
            logURL: logURL,
            cfg: cfg,
            logStreams: logStreams,
            inheritedLogFlags: inheritedLogFlags,
            stopRequest: stopRequest,
            supervisorLease: supervisorLease
        )
    }

    private static func launchDetachedDaemon(
        cli: CLIArguments,
        root: URL,
        exe: String,
        logURL: URL
    ) -> Never {
        if CollectorProcessLease.runningIdentity(root: root, role: .supervisor) != nil
            || CollectorProcessLease.runningIdentity(root: root) != nil {
            print("已有采集实例在运行（\(root.path)）。")
            exit(0)
        }
        do {
            var forwarded: [String] = []
            var index = cli.raw.startIndex
            while index < cli.raw.endIndex {
                let arg = cli.raw[index]
                if arg == "--daemon" {
                    index += 1
                    continue
                }
                if arg == "--out" {
                    forwarded.append("--out")
                    forwarded.append(root.path)
                    index = min(cli.raw.endIndex, index + 2)
                    continue
                }
                forwarded.append(arg)
                index += 1
            }
            if !forwarded.contains("--out") {
                forwarded.append(contentsOf: ["--out", root.path])
            }
            if !forwarded.contains("supervise") {
                forwarded.insert("supervise", at: 0)
            }
            _ = loadConfigOrExit(root: root)
            let pid = try CollectorSupervisor.detach(executable: exe, arguments: forwarded + [detachedLogFlag])
            let deadline = ProcessInfo.processInfo.systemUptime + 5
            while CollectorProcessLease.runningIdentity(root: root, role: .supervisor) == nil,
                  CollectorProcessLease.runningIdentity(root: root) == nil {
                if let code = CollectorSupervisor.reap(pid), code != 0 {
                    warn("监督启动失败（退出码 \(code)），请检查日志。")
                    exit(code)
                }
                guard ProcessInfo.processInfo.systemUptime < deadline else {
                    warn("未能确认监督进程已就绪，请检查日志。")
                    exit(1)
                }
                Thread.sleep(forTimeInterval: 0.02)
            }
        } catch {
            warn("常驻启动失败：\(error)")
            exit(1)
        }
        print("已在后台常驻（独立于当前终端会话）。")
        print("  日志：\(logURL.path)")
        print("  停止：computer-history --stop")
        exit(0)
    }

    private struct LoopContext {
        let root: URL
        let exe: String
        let logURL: URL
        let maxLogBytes: Int
        let retryDelay: Double
        let memorizeInterval: Double
        let memorizeBatch: Int
        let noModelArgs: [String]
        let childFlags: [String]
        let stopRequest: SupervisorStopRequest
        let supervisorLease: CollectorProcessLease
        let memoriesDir: URL
        let backlog: MemoryGenerator
        let generationPower: GenerationPowerState

        func spawn(_ arguments: [String]) -> CollectorSupervisor.Child? {
            guard !stopRequest.wait(for: 0) else { return nil }
            do {
                return try CollectorSupervisor.spawnChild(executable: exe, arguments: arguments + childFlags)
            } catch {
                warn("无法启动 \(arguments.first ?? "子进程")：\(error)")
                return nil
            }
        }
    }

    private struct LoopState {
        var child: CollectorSupervisor.Child?
        var restartAt = Double.infinity
        var pending: [GenerationTask] = []
        var running: (child: CollectorSupervisor.Child, label: String)?
        var nextLogCheck = Date()
        var nextMemorize = Date()
        var nextBackground = Date()
        var completedRealtime = false
        var backgroundRequested = false
        var memoryCountAtLaunch = 0
        var pendingBackground: [GenerationTask] = []
        var runningBackground: (child: CollectorSupervisor.Child, label: String)?
        var rollup: BehaviorRollup
        var runningRollup: CollectorSupervisor.Child?
        var nextRetentionPrune = Date().addingTimeInterval(60)
        var runningPrune: CollectorSupervisor.Child?
        var observedSegments: Set<String>
        var lastConsolidationDay: String?
        var cachedPace: SamplingPace = SamplingPace.current()
        var nextPaceCheck = Date().addingTimeInterval(30)
        var segmentsDirStamp: String?
        var cachedSealed: Set<String> = []
        var nextSegmentScan = Date.distantPast
    }

    private static func runSupervisorLoop(
        cli: CLIArguments,
        root: URL,
        exe: String,
        logURL: URL,
        cfg: CollectorConfig,
        logStreams: [Int32],
        inheritedLogFlags: [Int32: String],
        stopRequest: SupervisorStopRequest,
        supervisorLease: CollectorProcessLease
    ) -> Never {
        let configuredRetryDelay = cli.value(of: "--retry-delay").flatMap(Double.init) ?? 30
        let memoriesDir = root.appendingPathComponent("memories")
        let backlog = MemoryGenerator(rootDirectory: root, memoriesDirectory: memoriesDir)
        let ctx = LoopContext(
            root: root,
            exe: exe,
            logURL: logURL,
            maxLogBytes: cfg.maxLogBytes,
            retryDelay: configuredRetryDelay.isFinite ? max(0, configuredRetryDelay) : 30,
            memorizeInterval: cli.value(of: "--memorize-interval").flatMap(Double.init) ?? 600,
            memorizeBatch: cli.value(of: "--memorize-batch").flatMap(Int.init) ?? 6,
            noModelArgs: cli.has("--no-model") ? ["--no-model"] : [],
            childFlags: logStreams.compactMap { inheritedLogFlags[$0] },
            stopRequest: stopRequest,
            supervisorLease: supervisorLease,
            memoriesDir: memoriesDir,
            backlog: backlog,
            generationPower: GenerationPowerState.shared
        )

        var state = LoopState(
            child: ctx.spawn(["collect", "--out", root.path]),
            rollup: BehaviorRollup(root: root),
            observedSegments: autoreleasepool { Set(backlog.completedSegmentIDs()) }
        )

        if let child = state.child {
            print("采集器已启动（pid \(child.pid)）。")
        } else {
            finishSupervisor(code: stopRequest.wait(for: 0) ? 0 : 1, ctx: ctx, state: state)
        }

        while true {
            let waitTime = state.child == nil
                ? min(1, max(0, state.restartAt - ProcessInfo.processInfo.systemUptime))
                : 1
            if stopRequest.wait(for: waitTime) {
                finishSupervisor(code: 0, ctx: ctx, state: state)
            }
            autoreleasepool {
                stepSupervisor(ctx: ctx, state: &state)
            }
        }
    }

    private static func finishSupervisor(code: Int32, ctx: LoopContext, state: LoopState) -> Never {
        state.child?.requestStop()
        let workers = [
            state.running?.child,
            state.runningBackground?.child,
            state.runningRollup,
            state.runningPrune,
        ].compactMap { $0 }
        for worker in workers { worker.requestStop() }
        var status = code
        if let child = state.child { status = CollectorSupervisor.runToCompletion(pid: child.pid) }
        for worker in workers { _ = CollectorSupervisor.runToCompletion(pid: worker.pid) }
        ctx.supervisorLease.release()
        exit(status)
    }

    private static func stepSupervisor(ctx: LoopContext, state: inout LoopState) {
        if Date() >= state.nextLogCheck {
            state.nextLogCheck = Date().addingTimeInterval(60)
            CollectorSupervisor.enforceLogBound(at: ctx.logURL, maxBytes: ctx.maxLogBytes)
        }
        reapCollectorAndWorkers(ctx: ctx, state: &state)
        guard ctx.generationPower.canGenerate, !ctx.stopRequest.wait(for: 0) else { return }
        dispatchPendingTasks(ctx: ctx, state: &state)
    }

    private static func reapCollectorAndWorkers(ctx: LoopContext, state: inout LoopState) {
        let collectArguments = ["collect", "--out", ctx.root.path]
        if let current = state.child, let code = CollectorSupervisor.reap(current.pid) {
            state.child = nil
            switch code {
            case 0, 73, 74:
                if code == 74 {
                    warn("采集器停止时封口失败，请检查日志与存储。")
                } else {
                    print(code == 0 ? "采集器正常停止，监督退出。" : "已有采集实例，监督退出。")
                }
                finishSupervisor(code: code == 73 ? 0 : code, ctx: ctx, state: state)
            default:
                print("采集器异常退出（码 \(code)），\(ctx.retryDelay) 秒后重启…")
                state.restartAt = ProcessInfo.processInfo.systemUptime + ctx.retryDelay
            }
        }
        if state.child == nil, ProcessInfo.processInfo.systemUptime >= state.restartAt {
            state.child = ctx.spawn(collectArguments)
            guard let child = state.child else {
                finishSupervisor(code: ctx.stopRequest.wait(for: 0) ? 0 : 1, ctx: ctx, state: state)
            }
            print("采集器已重启（pid \(child.pid)）。")
        }

        if let current = state.running, let code = CollectorSupervisor.reap(current.child.pid) {
            print(
                code == 0
                    ? "生成任务完成：\(current.label)"
                    : "生成任务失败：\(current.label)（退出码 \(code)），请检查日志。"
            )
            let waypoint: DiagnosticWaypoint = current.label == "叙述层" ? .narrative : .memorize
            DiagnosticLedger.append(waypoint: waypoint, receipt: code == 0 ? .ok : .failed, root: ctx.root)
            if current.label == "叙述层" { state.completedRealtime = true }
            let entries = (try? FileManager.default.contentsOfDirectory(atPath: ctx.memoriesDir.path)) ?? []
            let hasPendingMemories = ctx.backlog.completedSegmentIDs().contains { segID in
                let target = ctx.memoriesDir.appendingPathComponent(MemoryWriter.fileName(segmentID: segID))
                return !FileManager.default.fileExists(atPath: target.path)
            }
            if current.label == "十分钟记忆",
               code == 0,
               entries.count > state.memoryCountAtLaunch,
               ModelHealth.load(root: ctx.root)?.error == nil,
               hasPendingMemories {
                state.nextMemorize = Date()
            }
            state.running = nil
        }

        if let current = state.runningBackground, let code = CollectorSupervisor.reap(current.child.pid) {
            print(
                code == 0
                    ? "生成任务完成：\(current.label)"
                    : "生成任务失败：\(current.label)（退出码 \(code)），请检查日志。"
            )
            let waypoint: DiagnosticWaypoint
            switch current.label {
            case "GitHub 私有备份": waypoint = .backup
            case "长期记忆整合": waypoint = .memorySleep
            default: waypoint = .report
            }
            DiagnosticLedger.append(waypoint: waypoint, receipt: code == 0 ? .ok : .failed, root: ctx.root)
            state.runningBackground = nil
        }

        if let current = state.runningRollup, let code = CollectorSupervisor.reap(current.pid) {
            print(
                code == 0
                    ? "生成任务完成：行为归档"
                    : "生成任务失败：行为归档（退出码 \(code)），请检查日志。"
            )
            state.runningRollup = nil
        }

        if let current = state.runningPrune, let code = CollectorSupervisor.reap(current.pid) {
            print(
                code == 0
                    ? "维护任务完成：保留策略清理"
                    : "维护任务失败：保留策略清理（退出码 \(code)），请检查日志。"
            )
            state.runningPrune = nil
        }
    }

    private static func dispatchPendingTasks(ctx: LoopContext, state: inout LoopState) {
        if state.runningBackground == nil, !state.pendingBackground.isEmpty {
            let task = state.pendingBackground.removeFirst()
            if let spawned = ctx.spawn(task.arguments + ctx.noModelArgs) {
                state.runningBackground = (spawned, task.label)
                print("生成任务启动：\(task.label)")
            }
        }

        if state.running == nil, !state.pending.isEmpty {
            let task = state.pending.removeFirst()
            if task.label == "十分钟记忆" {
                let files = (try? FileManager.default.contentsOfDirectory(atPath: ctx.memoriesDir.path)) ?? []
                state.memoryCountAtLaunch = files.count
            }
            if let spawned = ctx.spawn(task.arguments + ctx.noModelArgs) {
                state.running = (spawned, task.label)
                print("生成任务启动：\(task.label)")
            }
        }

        let control = CollectorControl.load(root: ctx.root)
        let now = Date()
        if now >= state.nextPaceCheck {
            state.cachedPace = SamplingPace.current()
            state.nextPaceCheck = now.addingTimeInterval(30)
        }
        let pace = state.cachedPace
        let manual = control.flushRequested
        if state.runningPrune == nil, !pace.deferBackgroundWork, now >= state.nextRetentionPrune {
            state.nextRetentionPrune = now.addingTimeInterval(3_600)
            state.runningPrune = ctx.spawn(["prune", "--out", ctx.root.path])
            if state.runningPrune != nil { print("维护任务启动：保留策略清理") }
        }
        refreshSegmentsAndRollup(ctx: ctx, state: &state, now: now, pace: pace, manual: manual)

        let canScheduleBackground = !pace.deferBackgroundWork || state.backgroundRequested
        if state.completedRealtime,
           control.summarizing,
           canScheduleBackground,
           ctx.memorizeInterval > 0 || state.backgroundRequested,
           now >= state.nextBackground,
           state.pendingBackground.isEmpty,
           state.runningBackground == nil {
            state.backgroundRequested = false
            state.nextBackground = now.addingTimeInterval(ctx.memorizeInterval)
            var tasks: [GenerationTask] = [
                GenerationTask(label: "日报／周报", arguments: ["report", "--out", ctx.root.path]),
                GenerationTask(label: "GitHub 私有备份", arguments: ["backup", "--automatic", "--out", ctx.root.path]),
            ]
            let todayKey = DateFormatting.day(now)
            if ctx.noModelArgs.isEmpty && !pace.deferBackgroundWork && state.lastConsolidationDay != todayKey {
                state.lastConsolidationDay = todayKey
                tasks.append(GenerationTask(
                    label: "长期记忆整合",
                    arguments: ["memory-consolidate", "--extract", "--sleep", "--out", ctx.root.path]
                ))
            }
            state.pendingBackground = tasks
        }

        if manual || ctx.memorizeInterval > 0, manual || now >= state.nextMemorize {
            guard state.pending.isEmpty, state.running == nil else { return }
            if manual {
                do {
                    try CollectorControl.update(root: ctx.root, flushRequested: false)
                } catch {
                    warn("无法清除立即生成请求：\(error)")
                    return
                }
            }
            guard control.summarizing else { return }
            if manual {
                state.backgroundRequested = true
                state.nextBackground = now
                print("收到立即生成请求。")
            }
            state.nextMemorize = now.addingTimeInterval(ctx.memorizeInterval)
            state.pending = [
                GenerationTask(
                    label: "十分钟记忆",
                    arguments: [
                        "memorize", "--out", ctx.root.path,
                        "--limit", String(ctx.memorizeBatch), "--recent-first",
                    ]
                ),
                GenerationTask(
                    label: "叙述层",
                    arguments: ["narrative", "--out", ctx.root.path, "--recent"]
                ),
            ]
        }
    }

    private static func refreshSegmentsAndRollup(
        ctx: LoopContext,
        state: inout LoopState,
        now: Date,
        pace: SamplingPace,
        manual: Bool
    ) {
        let segmentsURL = ctx.root.appendingPathComponent("segments")
        let currentDirStamp = SearchIndex.stampString(for: segmentsURL)
        let needsSegmentScan = manual
            || state.cachedSealed.isEmpty
            || currentDirStamp != state.segmentsDirStamp
            || now >= state.nextSegmentScan
        guard needsSegmentScan else { return }
        let sealed = Set(ctx.backlog.completedSegmentIDs())
        state.segmentsDirStamp = currentDirStamp
        state.cachedSealed = sealed
        state.nextSegmentScan = now.addingTimeInterval(5)
        if state.runningRollup == nil, !pace.deferBackgroundWork {
            do {
                if try state.rollup.hasPendingSegments(sealed) {
                    state.runningRollup = ctx.spawn(["behavior-rollup", "--out", ctx.root.path])
                    if state.runningRollup != nil { print("生成任务启动：行为归档") }
                }
            } catch {
                warn("无法检查行为归档：\(error.localizedDescription)")
            }
        }
        if !sealed.subtracting(state.observedSegments).isEmpty, ctx.memorizeInterval > 0 {
            state.nextMemorize = now
        }
        state.observedSegments = sealed
    }
}
