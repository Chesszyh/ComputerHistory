import CoreGraphics
import Foundation

/// 采集会话：把输入事件与 AX 树组装成 `EventStreamRecord`，按 10 分钟切段落盘。
///
/// 与真实服务的行为对齐点（均由 88 段样本 + 反编译确认）：
///   - 事件 `id` 在**会话内**自增、跨 segment 连续，会话重启后归 1。
///   - 段按钟表对齐到 10 分钟边界；`startedAt` 是边界值，段内首个事件可显著晚于它。
///   - 超出行预算的差分**回退为整树**（`fullTree`），这正是样本中该模式在段中间出现的成因。
///   - 命中抑制策略的事件只累加 `suppressedEventCount`，不落主文件。
///
/// 线程约束：所有公开方法须在同一线程调用（CLI 中即主 runloop 线程），
/// 因为 `CGEventTap` 回调与 `SegmentWriter` 都不是线程安全的。
public final class CollectionSession {

    // MARK: - 配置与依赖注入

    public struct Configuration: Sendable {
        /// 落盘根目录；其下生成 `segments/<id>/{events.jsonl,metadata.json}`。
        public var rootDirectory: URL
        /// AX 树单帧节点上限。
        public var maxNodesPerSnapshot: Int
        /// 是否在抑制命中时仍统计（关闭后 `suppressedEventCount` 恒为 0）。
        public var tracksSuppression: Bool
        /// 观测策略。
        public var policy: ObservationPolicy
        /// 落盘保留策略。
        public var retention: CollectorConfig.Retention
        public var windowTextApplications: [String]
        public var windowTextDisabledApplications: [String]
        public var activityWatchEnabled: Bool
        public var segmentDirectoryTimeZone: CollectorConfig.SegmentDirectoryTimeZone
        public var redaction: SensitiveTextRedactor.Config

        public init(
            rootDirectory: URL,
            maxNodesPerSnapshot: Int = 4000,
            tracksSuppression: Bool = true,
            policy: ObservationPolicy = .init(),
            retention: CollectorConfig.Retention = .init(),
            windowTextApplications: [String] = [],
            windowTextDisabledApplications: [String] = [],
            activityWatchEnabled: Bool = false,
            segmentDirectoryTimeZone: CollectorConfig.SegmentDirectoryTimeZone = .utc,
            redaction: SensitiveTextRedactor.Config = .init()
        ) {
            self.rootDirectory = rootDirectory
            self.maxNodesPerSnapshot = maxNodesPerSnapshot
            self.tracksSuppression = tracksSuppression
            self.policy = policy
            self.retention = retention
            self.windowTextApplications = windowTextApplications
            self.windowTextDisabledApplications = windowTextDisabledApplications
            self.activityWatchEnabled = activityWatchEnabled
            self.segmentDirectoryTimeZone = segmentDirectoryTimeZone
            self.redaction = redaction
        }

        /// 由配置文件构造。
        public init(
            rootDirectory: URL,
            config: CollectorConfig,
            tracksSuppression: Bool = true
        ) {
            self.init(
                rootDirectory: rootDirectory,
                maxNodesPerSnapshot: config.maxNodesPerSnapshot,
                tracksSuppression: tracksSuppression,
                policy: config.policy,
                retention: config.retention,
                windowTextApplications: config.windowTextApplications,
                windowTextDisabledApplications: config.windowTextDisabledApplications,
                activityWatchEnabled: config.activityWatchEnabled,
                segmentDirectoryTimeZone: config.segmentDirectoryTimeZone,
                redaction: config.redaction
            )
        }
    }

    struct ContentReaders {
        typealias TreeRead = @Sendable (FrontmostSnapshotContext, Int, @escaping () -> Bool) -> [UIElementRender]?
        var currentApp = FrontmostApplication.current
        var window: (EventStreamApp, AccessibilityRead) -> ObservedWindow? = { app, access in
            FrontmostApplication.observedWindow(pid: app.processIdentifier, access: access)
        }
        var inputWindowMatches: (EventStreamApp, ObservedWindow, AccessibilityRead) -> Bool =
            FrontmostApplication.focusedWindowMatches
        var tree: TreeRead = { context, limit, isAllowed in
            guard let reference = context.observedWindow?.reference else { return nil }
            return AXTreeReader.snapshot(window: reference, maxNodes: limit, isAllowed: isAllowed)
        }
        var focusedText = FrontmostApplication.focusedTextSnapshot(for:window:access:)
        var focusedTarget = FrontmostApplication.focusedElement(for:window:access:)
        var focusedSelection = FrontmostApplication.focusedSelection(for:window:access:)
        var clickedTarget = FrontmostApplication.clickedElement(at:for:window:access:)
        var idleSeconds: () -> TimeInterval? = { InputTap.secondsSinceLastInput }
        var isScreenLocked: () -> Bool = { false }
        var prepare: (inout AccessibilityActivation, Int32, Date, AccessibilityRead) -> Void = { state, pid, now, access in
            state.prepare(pid: pid, now: now, access: access)
        }
        var windowFrame: (AXElementReference, AccessibilityRead) -> CGRect? = FrontmostApplication.windowFrame
    }

    public struct WindowTextContext: Sendable, Equatable {
        public var app: EventStreamApp
        public var window: EventStreamWindow { observedWindow.details }
        public let frame: CGRect?
        let observedWindow: ObservedWindow
        var epoch: Int

        public static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.epoch == rhs.epoch
                && lhs.app.processIdentifier == rhs.app.processIdentifier
                && lhs.app.bundleIdentifier == rhs.app.bundleIdentifier
                && lhs.observedWindow.matches(rhs.observedWindow)
                && lhs.frame == rhs.frame
        }
    }

    struct FrontmostSnapshotContext: Sendable {
        var app: EventStreamApp
        var observedWindow: ObservedWindow?

        init(app: EventStreamApp, observedWindow: ObservedWindow?) {
            self.app = app
            self.observedWindow = observedWindow
        }

        init(app: EventStreamApp, window: EventStreamWindow?) {
            self.init(app: app, observedWindow: window.map { .init(details: $0) })
        }

        var window: EventStreamWindow? { observedWindow?.details }
        var hasWindowIdentity: Bool { observedWindow?.hasIdentity == true }

        func matches(_ other: Self?) -> Bool {
            guard sameApp(as: other) else { return false }
            return observedWindow?.matches(other?.observedWindow) == true
        }

        func sameUnresolvedApp(as other: Self?) -> Bool {
            !hasWindowIdentity
                && other?.hasWindowIdentity == false
                && sameApp(as: other)
                && window?.url == other?.window?.url
        }

        private func sameApp(as other: Self?) -> Bool {
            guard let other else { return false }
            return app.processIdentifier == other.app.processIdentifier
                && app.bundleIdentifier == other.app.bundleIdentifier
        }
    }

    struct TextContext {
        var owner: FrontmostSnapshotContext
        var epoch: Int
        var focus: TextInputTracker.Focus
        var target: EventStreamAXElement?
    }

    // MARK: - 会话状态

    let readers: ContentReaders
    let secureInput: SecureInputMonitor
    var appliedSecureInputEpoch = 0
    var redactor: SensitiveTextRedactor
    var screenLockUntil: Date?
    var axFailureCounts: [Int32: Int] = [:]
    var axBackoffUntil: [Int32: Date] = [:]
    static let axBackoffSchedule: [TimeInterval] = [30, 60, 120, 240, 480, 600]

    var activityWatchSince = Date()
    var activityWatchCursor: Date?
    var accessibilityActivation = AccessibilityActivation()
    var frontmostSampleInFlight = false
    var frontmostSampleEpoch = 0
    var frontmostSampleContext: FrontmostSnapshotContext?
    var windowEpoch = 0
    var config: Configuration
    var writer: SegmentWriter?
    var nextID = 1
    /// 上一帧已编号的树，直接用于差分；避免"渲染再反解"的绕行。
    var previousTree: [UIElementRender]?
    var lastSnapshotText: String?
    var treeContext: FrontmostSnapshotContext?
    var isRunning = false
    public internal(set) var windowTextContext: WindowTextContext?
    var windowTextEpoch = 0
    var lastWindowText: (context: WindowTextContext, text: String, windowID: UInt32)?
    var away: AwayPeriods
    var behaviorRollup: BehaviorRollup
    public internal(set) var isSystemSleeping = false
    public var isAway: Bool { away.startedAt != nil }

    /// 最近一次清理结果，供 CLI 汇报。
    public internal(set) var lastPruneReport: PruneReport?

    /// 是否暂停记录。由调用方按运行开关设置——会话本身不读文件，
    /// 保持它与存储布局无关，也便于测试。
    public var isPaused = false {
        didSet {
            guard isPaused != oldValue else { return }
            if isPaused { finishIdlePeriod(at: Date()) }
            invalidateContent()
        }
    }

    /// 输入监听是否处于有效状态。由外部采样循环按周期同步。
    public var isInputListeningActive: Bool = true {
        didSet {
            if !isInputListeningActive {
                hadDegradedInputListening = true
            }
        }
    }
    var hadDegradedInputListening: Bool = false
    public func noteInputListeningInterruption() { hadDegradedInputListening = true }

    /// 文本输入聚合。观察聚焦元素的值变化，按停顿切块。
    let textTracker = TextInputTracker()
    var textContext: TextContext?
    var pendingText: [(fragment: TextInputTracker.Fragment, context: TextContext)] = []
    var inputActivity: (owner: FrontmostSnapshotContext, focus: TextInputTracker.Focus, at: Date)?
    var lastScroll: (owner: FrontmostSnapshotContext, at: Date)?
    let scrollThrottleInterval: TimeInterval = 1.0
    var dragTracker = DragTracker()
    var keyCadenceTracker = KeyCadenceTracker()
    var scrollDynamicsTracker = ScrollDynamicsTracker()
    var tabletClassifier = TabletGestureClassifier()
    var lastSelectionKey: String?
    var lastSelectionSampleAt = Date.distantPast
    let selectionThrottleInterval: TimeInterval = 0.5

    /// 供外部观察状态。
    public internal(set) var currentSegmentID: String?
    public internal(set) var totalEventsWritten = 0
    public internal(set) var writeFailureCount = 0
    public internal(set) var lastWriteError: String?

    public convenience init(configuration: Configuration) {
        var defaultReaders = ContentReaders()
        defaultReaders.isScreenLocked = ScreenLockMonitor.isSessionScreenLocked
        self.init(
            configuration: configuration,
            readers: defaultReaders,
            secureInput: FrontmostApplication.secureInputState
        )
    }

    init(
        configuration: Configuration,
        readers: ContentReaders,
        secureInput: @escaping @Sendable () -> Bool
    ) {
        self.config = configuration
        self.redactor = SensitiveTextRedactor(config: configuration.redaction)
        self.readers = readers
        self.secureInput = SecureInputMonitor(read: secureInput)
        self.away = AwayPeriods.load(root: configuration.rootDirectory)
        self.behaviorRollup = BehaviorRollup(root: configuration.rootDirectory)
        self.isSystemSleeping = away.systemSleep == true
    }

    public var isRecording: Bool { isRunning }

    // MARK: - 生命周期与配置更新

    public func canSampleContent() -> Bool {
        let state = secureInput.refresh()
        if appliedSecureInputEpoch != state.epoch {
            appliedSecureInputEpoch = state.epoch
            invalidateContent()
        }
        return isRunning && !isPaused && !isSystemSleeping && !state.enabled
    }

    public func applyConfiguration(_ updated: CollectorConfig) {
        invalidateContent()
        config = Configuration(
            rootDirectory: config.rootDirectory,
            config: updated,
            tracksSuppression: config.tracksSuppression
        )
        redactor = SensitiveTextRedactor(config: updated.redaction)
    }

    public func observeScreenLock(_ locked: Bool, at now: Date = Date()) {
        screenLockUntil = locked ? now.addingTimeInterval(2) : nil
        if locked && isRunning && !isPaused {
            updateAwayPeriod(to: .locked, at: now)
        }
    }

    func isAXBackedOff(pid: Int32?, now: Date) -> Bool {
        guard let pid, let until = axBackoffUntil[pid] else { return false }
        return now < until
    }

    func recordAXFailure(pid: Int32?, now: Date) {
        guard let pid else { return }
        let count = (axFailureCounts[pid] ?? 0) + 1
        axFailureCounts[pid] = count
        // 连续三次及以上通信失败再指数退避，避免短暂界面重绘抖动延迟恢复。
        guard count >= 3 else { return }
        let index = min(count - 3, Self.axBackoffSchedule.count - 1)
        let delay = Self.axBackoffSchedule[index]
        axBackoffUntil[pid] = now.addingTimeInterval(delay)
        DiagnosticLedger.append(waypoint: .axBackoff, receipt: .failed, root: config.rootDirectory, at: now)
    }

    func resetAXBackoff(pid: Int32?) {
        guard let pid else { return }
        axFailureCounts[pid] = nil
        axBackoffUntil[pid] = nil
    }

    func invalidateAXSnapshot() {
        frontmostSampleEpoch += 1
        windowTextEpoch += 1
        windowTextContext = nil
        lastWindowText = nil
        previousTree = nil
        lastSnapshotText = nil
        treeContext = nil
    }

    func invalidateContent() {
        invalidateAXSnapshot()
        frontmostSampleContext = nil
        activityWatchSince = Date()
        activityWatchCursor = nil
        textTracker.resetBaseline()
        pendingText = []
        textContext = nil
        inputActivity = nil
        lastScroll = nil
        dragTracker.reset()
        keyCadenceTracker.reset()
        scrollDynamicsTracker.reset()
        tabletClassifier.reset()
        lastSelectionKey = nil
        lastSelectionSampleAt = .distantPast
    }

    /// 开始采集。写一条 `session.started`，并开启第一个 segment。
    public func start(now: Date = Date()) throws {
        guard !isRunning else { return }
        frontmostSampleEpoch += 1
        nextID = 1
        if !isAway { try rotateIfNeeded(now: now, force: true) }
        try EventArchive.recoverUnsealed(root: config.rootDirectory, excluding: currentSegmentID ?? "")
        isRunning = true
        textTracker.resetBaseline()
        pendingText = []
        textContext = nil
        previousTree = nil
        lastSnapshotText = nil
        append(
            kind: .sessionStarted,
            at: now,
            app: nil,
            window: nil,
            mouse: nil,
            keyboard: nil,
            selection: nil,
            ax: nil
        )
    }

    /// 结束采集。写 `session.ended` 并封口当前 segment。
    public func stop(now: Date = Date()) throws {
        guard isRunning else { return }
        frontmostSampleEpoch += 1
        windowTextEpoch += 1
        windowTextContext = nil
        lastWindowText = nil
        _ = canSampleContent()
        // 收尾前把未满一个停顿周期的输入落盘，避免丢尾部。
        guard flushTextInput(at: now) else { throw CocoaError(.fileWriteUnknown) }
        textTracker.resetBaseline()
        pendingText = []
        textContext = nil
        if !isPaused,
           !isAway,
           !append(
               kind: .sessionEnded,
               at: now,
               app: nil,
               window: nil,
               mouse: nil,
               keyboard: nil,
               selection: nil,
               ax: nil
           ) {
            throw CocoaError(.fileWriteUnknown)
        }
        defer {
            writer = nil
            currentSegmentID = nil
            isRunning = false
        }
        try writer?.close(endedAt: now, endReason: .stopped, inputListeningDegraded: hadDegradedInputListening)
        finishIdlePeriod(at: now)
    }

    func contentAccess() -> AccessibilityRead {
        let monitor = secureInput
        let state = monitor.refresh()
        return AccessibilityRead { !state.enabled && monitor.refresh() == state }
    }

    func accept(_ access: AccessibilityRead) -> Bool {
        guard canSampleContent() else { return false }
        if access.communicationFailed { invalidateAXSnapshot() }
        return access.canRead
    }

    func observeWindow(_ context: FrontmostSnapshotContext?) {
        let same = context.map {
            $0.matches(frontmostSampleContext) || $0.sameUnresolvedApp(as: frontmostSampleContext)
        } ?? (frontmostSampleContext == nil)
        if !same {
            keyCadenceTracker.reset()
            if let oldPID = frontmostSampleContext?.app.processIdentifier,
               oldPID != context?.app.processIdentifier {
                resetAXBackoff(pid: oldPID)
            } else if let currentPID = context?.app.processIdentifier {
                resetAXBackoff(pid: currentPID)
            }
            invalidateAXSnapshot()
            windowEpoch += 1
            inputActivity = nil
        }
        frontmostSampleContext = context
    }

    func readContext(for app: EventStreamApp?, access: AccessibilityRead) -> FrontmostSnapshotContext? {
        let observed = app.flatMap { readers.window($0, access) }
        guard accept(access) else {
            if access.communicationFailed { observeWindow(nil) }
            return nil
        }
        let context = app.map { FrontmostSnapshotContext(app: $0, observedWindow: observed) }
        observeWindow(context)
        return context
    }

    func frontmostContext() -> FrontmostSnapshotContext? {
        guard canSampleContent() else { return nil }
        let app = readers.currentApp()
        guard app?.secureInput != true else { return nil }
        return readContext(for: app, access: contentAccess())
    }

    // MARK: - 电源与离开时段管理

    public func observePower(_ event: SystemPowerObserver.Event) {
        guard isRunning else { return }
        switch event {
        case .willSleep(let at):
            guard !isSystemSleeping else { return }
            if !isPaused {
                away.systemSleep = true
                updateAwayPeriod(to: .locked, at: at, saveWhenUnchanged: true)
            }
            isSystemSleeping = true
        case .didWake:
            guard isSystemSleeping else { return }
            isSystemSleeping = false
            if away.systemSleep == true {
                // 唤醒后可能仍处于锁屏界面；保持离开时段开启，待下一次前台可用性检查确认。
                away.systemSleep = nil
                saveAway()
            }
        }
    }

    @discardableResult
    func observeAvailability(app: EventStreamApp?, now: Date, idleSeconds: TimeInterval? = nil) -> Bool {
        guard canSampleContent(), app?.secureInput != true else { return false }
        let reason: AwayPeriods.Reason?
        let sessionLocked = (screenLockUntil.map { now < $0 } ?? false) || readers.isScreenLocked()
        if AwayPeriods.isLoginWindow(app) || sessionLocked {
            reason = .locked
        } else if let idleSeconds, idleSeconds.isFinite, idleSeconds >= AwayPeriods.idleThreshold {
            reason = .idle
        } else if isAway && (app == nil || (away.startedReason == .idle && idleSeconds == nil)) {
            return false
        } else {
            reason = nil
        }
        updateAwayPeriod(to: reason, at: now)
        return !isAway
    }

    private func updateAwayPeriod(to reason: AwayPeriods.Reason?, at now: Date, saveWhenUnchanged: Bool = false) {
        let currentReason = away.startedAt.map { _ in away.startedReason ?? .locked }
        guard reason != currentReason else {
            if saveWhenUnchanged { saveAway() }
            return
        }
        if let start = away.startedAt {
            away.periods.append(.init(start: start, end: max(start, now), reason: away.startedReason))
            away.startedAt = nil
            away.startedReason = nil
        }
        if let reason {
            _ = flushTextInput(at: now)
            away.startedAt = now
            away.startedReason = reason
            do {
                try writer?.close(endedAt: now, endReason: nil, inputListeningDegraded: hadDegradedInputListening)
                writer = nil
                currentSegmentID = nil
            } catch {
                CollectorDiagnostics.warn("封口离开前的事件段失败：\(error)")
            }
        }
        invalidateContent()
        saveAway()
    }

    private func saveAway() {
        do {
            try away.save(root: config.rootDirectory)
        } catch {
            CollectorDiagnostics.warn("保存离开时段失败：\(error)")
        }
    }

    private func finishIdlePeriod(at now: Date) {
        guard away.startedReason == .idle, let start = away.startedAt else { return }
        away.periods.append(.init(start: start, end: max(start, now), reason: .idle))
        away.startedAt = nil
        away.startedReason = nil
        saveAway()
    }

    // MARK: - 策略判定、落盘与段轮转

    func allowsInteraction(app: EventStreamApp?, window: EventStreamWindow?) -> Bool {
        guard config.policy.shouldSuppress(app: app, window: window) else { return true }
        if config.tracksSuppression { writer?.noteSuppressed() }
        return false
    }

    /// 生成差分 ax：有上一帧则为 `diffFromPrevious`，否则整树。
    /// 超预算时 `lines(...)` 返回 nil，回退为整树——与实测行为一致。
    func makeAXTree(
        current: [UIElementRender],
        currentLines: [String],
        currentText: String
    ) -> EventStreamAXTree? {
        guard !current.isEmpty else { return nil }
        if let previous = previousTree,
           !previous.isEmpty,
           let diff = UIElementRenderDifference.lines(
               from: previous,
               to: current,
               includesUnchangedContext: false
           ) {
            return EventStreamAXTree(mode: .diffFromPrevious, renderedLines: diff)
        }
        return EventStreamAXTree(mode: .fullTree, renderedLines: currentLines, text: currentText)
    }

    @discardableResult
    func append(
        kind: EventStreamEventKind,
        at date: Date,
        app: EventStreamApp?,
        window: EventStreamWindow?,
        mouse: EventStreamMouseInteraction?,
        keyboard: EventStreamKeyboardInteraction?,
        selection: EventStreamSelection?,
        ax: EventStreamAXTree?,
        activityWatch: ActivityWatchEvidence? = nil,
        tablet: EventStreamTabletInteraction? = nil,
        dynamics: EventStreamInputDynamics? = nil
    ) -> Bool {
        // 暂停期间一律不写入。输入事件由事件监听回调触发，不经过采样入口，
        // 因此这里也要挡一次。
        guard !isPaused, !isAway else { return false }

        // 抑制判定：命中则只计数，不落主文件。
        if kind != .sessionStarted, kind != .sessionEnded {
            guard canSampleContent(), app?.secureInput != true else { return false }
            if config.policy.shouldSuppress(app: app, window: window) {
                if config.tracksSuppression { writer?.noteSuppressed() }
                return false
            }
        }
        do {
            try rotateIfNeeded(now: date, force: false)
            guard let writer else { return false }
            let rawRecord = EventStreamRecord(
                id: nextID,
                timestamp: date,
                kind: kind,
                app: app,
                window: window,
                mouse: mouse,
                keyboard: keyboard,
                selection: selection,
                ax: ax,
                activityWatch: activityWatch,
                tablet: tablet,
                dynamics: dynamics
            )
            // 自定义脱敏规则损坏时采用失效关闭策略，拒绝明文落盘。
            guard let record = redactor.redact(rawRecord) else {
                if config.tracksSuppression { writer.noteSuppressed() }
                CollectorDiagnostics.warn("脱敏规则无效，已拒绝写入该事件。")
                return false
            }
            try writer.appendRedacted(record)
            nextID += 1
            totalEventsWritten += 1
            if lastWriteError != nil {
                CollectorDiagnostics.warn("事件写入已恢复。")
                lastWriteError = nil
            }
            return true
        } catch {
            writeFailureCount += 1
            lastWriteError = String(describing: error)
            previousTree = nil
            lastSnapshotText = nil
            lastWindowText = nil
            CollectorDiagnostics.warn("写入事件失败：\(error)")
            return false
        }
    }

    /// 按需切段。跨过 10 分钟边界时封口旧段、开新段。
    private func rotateIfNeeded(now: Date, force: Bool) throws {
        if !force, let writer, !SegmentClock.isExpired(writer.startedAt, now: now) {
            return
        }
        if let writer {
            try writer.close(endedAt: now, endReason: nil, inputListeningDegraded: hadDegradedInputListening)
        }
        let nextWriter = try SegmentWriter(
            rootDirectoryURL: config.rootDirectory,
            start: now,
            redactor: redactor,
            directoryTimeZone: config.segmentDirectoryTimeZone
        )
        writer = nextWriter
        currentSegmentID = nextWriter.segmentID
        hadDegradedInputListening = !isInputListeningActive
        previousTree = nil
        lastSnapshotText = nil

        // 借轮转时机清理旧段：后台长跑时轮转每 10 分钟一次，足够及时，
        // 又不必额外起定时器。清理失败不影响采集。
        if behaviorRollup.zone != .current {
            behaviorRollup = BehaviorRollup(root: config.rootDirectory)
        }
        let report = SegmentPruner.prune(
            rootDirectory: config.rootDirectory,
            retention: config.retention,
            now: now,
            activeSegmentID: nextWriter.segmentID,
            rollup: &behaviorRollup
        )
        if report.removedWithoutSummary > 0 {
            CollectorDiagnostics.warn("保留上限已淘汰 \(report.removedWithoutSummary) 个未完成总结的段。")
        }
        lastPruneReport = report.removedSegments > 0 || !report.failures.isEmpty ? report : nil
        for failure in report.failures {
            let label = failure.operation == .behaviorRollup
                ? "清理前行为归档警告"
                : "清理失败（\(failure.operation.rawValue)）"
            CollectorDiagnostics.warn("\(label)：\(failure.directory.path)：\(failure.message)")
        }
    }
}
