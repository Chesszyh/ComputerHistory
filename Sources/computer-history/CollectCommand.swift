import AppKit
import ComputerHistoryCore
import Foundation

/// 本地活动持续采集命令（`computer-history collect`）。
enum CollectCommand {

    @MainActor
    private final class RuntimeController {
        let root: URL
        let processLease: CollectorProcessLease
        let session: CollectionSession
        let windowTextSampler = WindowTextSampler()
        let activityWatchSampler = ActivityWatchSampler()
        var collectorConfig: CollectorConfig
        var configurationMonitor: CollectorConfigurationMonitor
        var lastConfigurationError: String?
        var tap: InputTap?
        var recoveringSavedSleep: Bool
        let debugText: Bool
        var lastLogged: String?
        var debugTicks = 0
        var lastInputStatus: InputListeningStatus?
        var lastInputInterruptionCount = 0
        var resourceState = SystemResourceState.current()
        var lastResourceCheck = Date.distantPast
        var lastPeriodicTreePoll = Date.distantPast
        private var shutdownCompleted = false

        init(
            root: URL,
            processLease: CollectorProcessLease,
            collectorConfig: CollectorConfig,
            debugText: Bool
        ) {
            self.root = root
            self.processLease = processLease
            self.collectorConfig = collectorConfig
            self.configurationMonitor = CollectorConfigurationMonitor(root: root)
            self.session = CollectionSession(
                configuration: .init(rootDirectory: root, config: collectorConfig)
            )
            self.session.isPaused = !CollectorControl.load(root: root).recording
            self.recoveringSavedSleep = session.isSystemSleeping
            self.debugText = debugText
        }

        func makeTap() -> InputTap {
            let session = self.session
            return InputTap { event in
                MainActor.assumeIsolated {
                    switch event {
                    case .leftMouseDown(let count, let flags, let location):
                        session.recordClick(
                            button: "left",
                            clickCount: count,
                            modifiers: ModifierNames.names(from: flags),
                            location: location
                        )
                    case .rightMouseDown(let count, let flags, let location):
                        session.recordClick(
                            button: "right",
                            clickCount: count,
                            modifiers: ModifierNames.names(from: flags),
                            location: location
                        )
                    case .otherMouseDown(let count, let flags, let location):
                        session.recordClick(
                            button: "middle",
                            clickCount: count,
                            modifiers: ModifierNames.names(from: flags),
                            location: location
                        )
                    case .mouseUp(let button, let flags, let location):
                        session.recordMouseUp(button: button, flags: flags, location: location)
                    case .mouseDragged(let button, let flags, let location, let tablet):
                        session.recordMouseDragged(
                            button: button,
                            flags: flags,
                            location: location,
                            tablet: tablet
                        )
                    case .tablet(let sample):
                        session.recordTablet(sample)
                    case .scroll(let dx, let dy, let flags, let location):
                        session.recordScroll(
                            deltaX: dx,
                            deltaY: dy,
                            modifiers: ModifierNames.names(from: flags),
                            location: location
                        )
                    case .keyDown(let keyCode, let flags, let isRepeat):
                        if isRepeat {
                            session.noteInputActivity()
                            break
                        }
                        session.recordKeystrokeTiming()
                        // Shift/Option 可参与字符输入，只有操作组合键在此记录。
                        switch InputKey.action(for: keyCode, flags: flags) {
                        case .shortcut:
                            session.recordShortcut(
                                keyEquivalent: InputKey.name(for: keyCode),
                                modifiers: ModifierNames.names(from: flags)
                            )
                        case .submit:
                            session.recordSubmit()
                        case .text:
                            session.noteInputActivity()
                        }
                    case .flagsChanged:
                        break
                    }
                }
            }
        }

        func reconcileSavedSleep() {
            guard recoveringSavedSleep else { return }
            if session.isSystemSleeping && SystemPowerObserver.hasAwakeDisplay {
                session.observePower(.didWake)
            }
            recoveringSavedSleep = session.isSystemSleeping
        }

        @discardableResult
        func shutdown() -> Int32 {
            guard !shutdownCompleted else { return 0 }
            shutdownCompleted = true
            tap?.stop()
            tap = nil
            windowTextSampler.cancel()
            activityWatchSampler.update(enabled: false) { _ in }
            defer { processLease.release() }
            do {
                try session.stop()
                DiagnosticLedger.append(waypoint: .collectorStop, receipt: .ok, root: root)
            } catch {
                DiagnosticLedger.append(waypoint: .collectorStop, receipt: .failed, root: root)
                warn("停止采集时封口失败：\(error)。请检查存储空间和目录权限；该段尚未完成。")
                return 74
            }
            let segmentsPath = root.appendingPathComponent("segments").path
            print("已停止。写入 \(session.totalEventsWritten) 条事件 → \(segmentsPath)")
            if let pruneReport = session.lastPruneReport {
                let freedMB = pruneReport.freedBytes / 1_048_576
                print("已清理 \(pruneReport.removedSegments) 个旧 segment，释放 \(freedMB) MB")
            }
            return 0
        }

        func tick() {
            refreshInputTap()
            persistInputListeningStatus()
            pollConfigurationChanges()

            let now = Date()
            // 每周期读一次运行开关。若定时暂停到期则写回恢复状态并重建基线。
            var control = CollectorControl.load(root: root)
            if !control.recording, control.effectiveRecording(at: now) {
                do {
                    try CollectorControl.update(root: root, recording: true, pauseResumeAt: .some(nil))
                    control.recording = true
                    control.pauseResumeAt = nil
                    print("定时暂停已到期，自动恢复记录。")
                } catch {
                    warn("定时暂停到期后写回恢复状态失败：\(error)")
                }
            }
            let wasPaused = session.isPaused
            session.isPaused = !control.recording
            if wasPaused, !session.isPaused {
                print("已恢复记录。")
            } else if !wasPaused, session.isPaused {
                print("已暂停记录。")
            }

            reconcileSavedSleep()
            if now.timeIntervalSince(lastResourceCheck) >= 30 {
                let nextState = SystemResourceState.current()
                if nextState != resourceState {
                    print("资源状态切换：\(nextState.summary)")
                    DiagnosticLedger.append(waypoint: .powerPace, receipt: .ok, root: root)
                }
                resourceState = nextState
                lastResourceCheck = now
            }
            let pace = SamplingPace.forState(resourceState)
            let pollPeriodicTree = now.timeIntervalSince(lastPeriodicTreePoll) >= pace.frontmostPollInterval
            let debugObservation = session.pollFrontmost(
                now: now,
                debugText: debugText,
                pollPeriodicTree: pollPeriodicTree
            )
            if pollPeriodicTree {
                lastPeriodicTreePoll = now
            }

            let awEnabled = collectorConfig.activityWatchEnabled && session.canSampleContent() && !session.isAway
            activityWatchSampler.update(enabled: awEnabled) { [weak self] snapshot in
                guard let self, CollectorControl.load(root: self.root).recording else { return }
                self.session.recordActivityWatch(snapshot)
            }

            let root = self.root
            let recentInput = InputTap.secondsSinceLastInput.map { $0 < 1.0 } ?? false
            windowTextSampler.update(
                session.windowTextContext,
                now: now,
                interval: pace.windowTextInterval,
                shouldDefer: recentInput,
                read: { [weak self] candidate in
                    guard let pid = candidate.app.processIdentifier else { return nil }
                    return try await WindowTextReader.read(
                        pid: pid,
                        windowID: candidate.window.windowID,
                        frame: candidate.frame,
                        title: candidate.window.title,
                        isAllowed: { [weak self] in
                            await MainActor.run {
                                guard let self else { return false }
                                return CollectorControl.load(root: root).recording
                                    && self.session.allowsWindowTextSampling(candidate)
                            }
                        },
                        validateWindow: { [weak self] in
                            await MainActor.run {
                                self?.session.acceptsWindowTextResult(candidate) ?? false
                            }
                        }
                    )
                },
                accept: { [weak self] context, result in
                    guard let self,
                          CollectorControl.load(root: root).recording,
                          self.session.acceptsWindowTextResult(context) else {
                        return
                    }
                    self.session.recordWindowText(result, context: context)
                }
            )

            if let (app, observation) = debugObservation {
                logDebugTextObservation(app: app, observation: observation)
            }
        }

        private func refreshInputTap() {
            if let currentTap = tap {
                let active = currentTap.ensureActive()
                session.isInputListeningActive = active && currentTap.hasKeyListening
                if currentTap.interruptionCount != lastInputInterruptionCount {
                    session.noteInputListeningInterruption()
                    lastInputInterruptionCount = currentTap.interruptionCount
                }
            } else {
                let created = makeTap()
                tap = created
                if (try? created.start()) != nil {
                    session.isInputListeningActive = created.isEnabled && created.hasKeyListening
                } else {
                    session.isInputListeningActive = false
                }
            }
        }

        private func persistInputListeningStatus() {
            let inputStatus = InputListeningStatus(
                owner: processLease.identity,
                enabled: tap?.isEnabled ?? false,
                keyboard: tap?.hasKeyListening ?? false
            )
            let elapsed = Date().timeIntervalSince(lastInputStatus?.checkedAt ?? .distantPast)
            if lastInputStatus?.enabled != inputStatus.enabled
                || lastInputStatus?.keyboard != inputStatus.keyboard
                || elapsed >= 30 {
                do {
                    try inputStatus.save(root: root)
                    lastInputStatus = inputStatus
                } catch {
                    warn("保存输入监听状态失败：\(error)")
                }
            }
        }

        private func pollConfigurationChanges() {
            do {
                if let updated = try configurationMonitor.poll() {
                    windowTextSampler.cancel()
                    activityWatchSampler.update(enabled: false) { _ in }
                    session.applyConfiguration(updated)
                    collectorConfig = updated
                    DiagnosticLedger.configure(root: root, timeZoneMode: updated.segmentDirectoryTimeZone)
                    if !updated.windowTextApplications.isEmpty {
                        NSApplication.shared.setActivationPolicy(.prohibited)
                    }
                    lastConfigurationError = nil
                    print("采集配置已更新。")
                }
            } catch {
                let message = "采集配置未应用，继续使用上次有效设置：\(error)"
                if message != lastConfigurationError { warn(message) }
                lastConfigurationError = message
            }
        }

        private func logDebugTextObservation(
            app: EventStreamApp,
            observation: TextInputTracker.Observation
        ) {
            let formattedValue = observation.value.map { value in
                let caret = observation.caret.map(String.init) ?? "-"
                let focus = observation.focusIdentity.map(String.init) ?? "-"
                return "\(value)|caret=\(caret)|editable=\(observation.isEditableBuffer)|focus=\(focus)"
            }
            debugTicks += 1
            if debugTicks <= 5 || formattedValue != lastLogged {
                let shown = formattedValue.map { String($0.prefix(70)) } ?? "nil"
                let bundle = app.bundleIdentifier ?? "?"
                let pid = app.processIdentifier.map(String.init) ?? "-"
                warn("TEXT[\(debugTicks)] front=\(bundle) pid=\(pid) value=\(shown)")
                lastLogged = formattedValue
            }
        }
    }

    @MainActor
    static func run(
        cli: CLIArguments,
        managedChildStreams: [Int32],
        supervised: Bool
    ) -> Never {
        let root = cli.outputRoot()
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let processLease: CollectorProcessLease
        do {
            processLease = try CollectorProcessLease(root: root)
        } catch CollectorProcessLease.LeaseError.alreadyRunning {
            warn("目录已有采集实例：\(root.path)。请用 --status --out 查看，或用 --stop --out 停止。")
            exit(73)
        } catch {
            warn("无法取得采集锁（\(root.path)）：\(error)")
            exit(1)
        }

        let collectorConfig = loadConfigOrExit(root: root)
        DiagnosticLedger.configure(root: root, timeZoneMode: collectorConfig.segmentDirectoryTimeZone)
        DispatchQueue.global(qos: .utility).async {
            ObservationPolicy.prewarmBrowserBundleIDs()
        }
        configureLoggingAndAccessibility(
            root: root,
            collectorConfig: collectorConfig,
            managedChildStreams: managedChildStreams
        )

        let debugText = ProcessInfo.processInfo.environment["COMPUTER_HISTORY_DEBUG_TEXT"] == "1"
        let runtime = RuntimeController(
            root: root,
            processLease: processLease,
            collectorConfig: collectorConfig,
            debugText: debugText
        )

        let collectorSignals = TerminationSignals.listen(on: .main) {
            MainActor.assumeIsolated { () -> Void in exit(runtime.shutdown()) }
        }
        let parentLifetime: DispatchSourceRead?
        do {
            parentLifetime = supervised ? try SupervisedLifetime.monitor(on: .main) {
                MainActor.assumeIsolated { () -> Void in exit(runtime.shutdown()) }
            } : nil
        } catch {
            warn("无法监看监督进程：\(error)")
            processLease.release()
            exit(1)
        }

        do {
            try runtime.session.start()
            DiagnosticLedger.append(waypoint: .collectorStart, receipt: .ok, root: root)
        } catch {
            DiagnosticLedger.append(waypoint: .collectorStart, receipt: .failed, root: root)
            warn("无法开始采集：\(error)")
            processLease.release()
            exit(1)
        }

        let collectorPower = observeSystemPower(root: root, runtime: runtime)
        let screenLockObserver = ScreenLockObserver { locked in
            MainActor.assumeIsolated {
                runtime.session.observeScreenLock(locked)
                if locked {
                    runtime.windowTextSampler.cancel()
                    runtime.activityWatchSampler.update(enabled: false) { _ in }
                }
            }
        }
        runtime.reconcileSavedSleep()

        let runSeconds = cli.value(of: "--seconds").flatMap(Double.init)
        startInputTapAndTimers(runtime: runtime, root: root, runSeconds: runSeconds)

        // 停止信号处理已就绪后才发布身份，避免启动期间收到信号而未封口。
        do {
            try processLease.publish()
        } catch {
            warn("无法写入采集进程身份：\(error)")
            runtime.shutdown()
            exit(1)
        }

        if let runSeconds {
            DispatchQueue.main.asyncAfter(deadline: .now() + runSeconds) {
                MainActor.assumeIsolated { () -> Void in exit(runtime.shutdown()) }
            }
        }

        withExtendedLifetime((collectorSignals, parentLifetime, collectorPower, screenLockObserver)) {
            RunLoop.current.run()
        }
        exit(0)
    }

    @MainActor
    private static func configureLoggingAndAccessibility(
        root: URL,
        collectorConfig: CollectorConfig,
        managedChildStreams: [Int32]
    ) {
        if let managed = managedChildStreams.first {
            // 保留启动早期诊断流，随后将未托管的标准流并入监督管道。
            for stream in [STDOUT_FILENO, STDERR_FILENO] where !managedChildStreams.contains(stream) {
                guard dup2(managed, stream) != -1 else {
                    warn("无法接管采集日志：\(String(cString: strerror(errno)))")
                    exit(1)
                }
            }
        } else {
            redirectOutput(to: CollectorLog(url: root.appendingPathComponent("collector.log")))
        }

        do {
            try AccessibilityMessaging.configure(for: .collector)
        } catch {
            warn("\(error)。继续使用系统默认等待时间。")
        }
        print("--- \(EventStreamJSON.timestampString(from: Date())) 启动 ---")

        if !InputTap.hasAccessibilityPermission {
            warn("警告：未授予辅助功能权限，键盘/鼠标事件与 AX 树都无法采集。")
            warn("      运行 computer-history --check 查看详情。")
        }

        if !collectorConfig.windowTextApplications.isEmpty {
            NSApplication.shared.setActivationPolicy(.prohibited)
        }
    }

    @MainActor
    private static func observeSystemPower(
        root: URL,
        runtime: RuntimeController
    ) -> SystemPowerObserver? {
        let observer = SystemPowerObserver(queue: .main) { event in
            MainActor.assumeIsolated {
                runtime.session.isPaused = !CollectorControl.load(root: root).recording
                runtime.session.observePower(event)
                if runtime.session.isSystemSleeping {
                    runtime.windowTextSampler.cancel()
                    runtime.activityWatchSampler.update(enabled: false) { _ in }
                }
            }
        }
        if observer == nil {
            warn("无法监听系统休眠与唤醒，离开时段继续使用锁屏和无操作状态。")
        }
        return observer
    }

    @MainActor
    private static func startInputTapAndTimers(
        runtime: RuntimeController,
        root: URL,
        runSeconds: Double?
    ) {
        print("开始采集 → \(root.appendingPathComponent("segments").path)")
        print("停止：Ctrl-C")
        if let runSeconds {
            print("将在 \(Int(runSeconds)) 秒后自动停止。")
        }

        do {
            let initialTap = runtime.makeTap()
            runtime.tap = initialTap
            try initialTap.start()
            runtime.session.isInputListeningActive = initialTap.isEnabled && initialTap.hasKeyListening
        } catch {
            warn("事件监听未启动：\(error)")
            runtime.session.isInputListeningActive = false
        }

        let sampleTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { _ in
            MainActor.assumeIsolated {
                runtime.tick()
            }
        }
        RunLoop.current.add(sampleTimer, forMode: .common)

        // 独立于 1 秒采样周期高频检测全局安全输入切换，确保密码输入第一时间熔断在途任务。
        let secureInputTimer = Timer(timeInterval: 0.1, repeats: true) { _ in
            MainActor.assumeIsolated {
                if !runtime.session.canSampleContent() {
                    runtime.windowTextSampler.cancel()
                    runtime.activityWatchSampler.update(enabled: false) { _ in }
                    runtime.lastLogged = nil
                }
            }
        }
        RunLoop.current.add(secureInputTimer, forMode: .common)
    }
}
