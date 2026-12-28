import CoreGraphics
import Foundation

/// `CollectionSession` 的前台界面采样、补充来源与交互输入处理扩展。
extension CollectionSession {

    // MARK: - 前台 AX 树同步与异步采样

    /// 采样一次前台应用与 AX 树，产出 `window.changed`（内容有变化时）。
    ///
    /// 调用频率由外部决定；真实服务在窗口/应用切换时触发。
    public func sampleFrontmost(now: Date = Date(), force: Bool = false) {
        windowTextContext = nil
        guard canSampleContent() else { return }
        guard let app = readers.currentApp(),
              observeAvailability(app: app, now: now, idleSeconds: readers.idleSeconds()) else {
            return
        }

        let access = contentAccess()
        guard let context = readContext(for: app, access: access) else {
            if access.communicationFailed { recordAXFailure(pid: app.processIdentifier, now: now) }
            return
        }
        // 命中抑制时直接返回：既为隐私，也省下每帧整棵树的遍历开销。
        // 后台长跑时这是主要的 CPU 成本。
        if config.policy.shouldSuppress(app: app, window: context.window) {
            if config.tracksSuppression { writer?.noteSuppressed() }
            return
        }
        if isAXBackedOff(pid: app.processIdentifier, now: now) { return }

        var roots: [UIElementRender] = []
        if let pid = app.processIdentifier {
            readers.prepare(&accessibilityActivation, pid, now, access)
            guard accept(access) else { return }
            if context.hasWindowIdentity {
                guard let tree = readers.tree(context, config.maxNodesPerSnapshot, { access.canRead }) else {
                    recordAXFailure(pid: pid, now: now)
                    if accept(access), let current = frontmostContext(), context.matches(current) {
                        previousTree = nil
                        lastSnapshotText = nil
                        updateWindowTextContext(roots: [], context: current)
                    }
                    return
                }
                resetAXBackoff(pid: pid)
                roots = tree
            }
        }

        guard accept(access) else { return }
        recordSnapshot(roots: roots, context: context, now: now, force: force)
        updateWindowTextContext(roots: roots, context: context)
    }

    @MainActor
    public func sampleFrontmostAsync(now: Date = Date(), force: Bool = false) {
        _ = pollFrontmost(now: now, force: force, includeText: false, debugText: false)
    }

    @MainActor
    public func pollFrontmost(
        now: Date = Date(),
        debugText: Bool = false,
        pollPeriodicTree: Bool = true
    ) -> (app: EventStreamApp, observation: TextInputTracker.Observation)? {
        pollFrontmost(
            now: now,
            force: false,
            includeText: true,
            debugText: debugText,
            pollPeriodicTree: pollPeriodicTree
        )
    }

    @MainActor
    private func pollFrontmost(
        now: Date,
        force: Bool,
        includeText: Bool,
        debugText: Bool,
        pollPeriodicTree: Bool = true
    ) -> (app: EventStreamApp, observation: TextInputTracker.Observation)? {
        guard canSampleContent() else { return nil }
        let app = readers.currentApp()
        IPhoneMirroringMonitor.shared.noteFrontmost(bundleID: app?.bundleIdentifier)
        let idleSeconds = readers.idleSeconds()
        let access = contentAccess()
        guard observeAvailability(app: app, now: now, idleSeconds: idleSeconds) else { return nil }
        let context = readContext(for: app, access: access)
        guard access.canRead else { return nil }
        let switchedContext = !(context?.matches(treeContext) ?? false)
        if pollPeriodicTree || force || switchedContext {
            sampleFrontmostAsync(
                context: context,
                now: now,
                force: force,
                idleSeconds: idleSeconds,
                prepare: { pid in
                    readers.prepare(&accessibilityActivation, pid, now, access)
                    return accept(access)
                },
                read: readers.tree,
                currentContext: { [weak self] in self?.frontmostContext() }
            )
        }
        guard includeText, access.canRead else { return nil }
        let observation = sampleTextInput(
            context: context,
            readFocused: { readFocusedText(context: context, access: access) },
            now: now
        )
        sampleSelection(context: context, access: access, now: now)
        guard debugText, let app, let observation, canSampleContent(), access.canRead else { return nil }
        return (app, observation)
    }

    @MainActor
    func sampleFrontmostAsync(
        context: FrontmostSnapshotContext?,
        now: Date,
        force: Bool = false,
        idleSeconds: TimeInterval? = nil,
        prepare: (Int32) -> Bool = { _ in true },
        read: @escaping ContentReaders.TreeRead,
        currentContext: @escaping @MainActor @Sendable () -> FrontmostSnapshotContext?,
        completedAt: @escaping @MainActor @Sendable () -> Date = { Date() }
    ) {
        guard canSampleContent() else {
            windowTextContext = nil
            return
        }
        observeWindow(context)
        guard let context,
              observeAvailability(app: context.app, now: now, idleSeconds: idleSeconds) else {
            windowTextContext = nil
            return
        }
        guard !config.policy.shouldSuppress(app: context.app, window: context.window) else {
            windowTextContext = nil
            if config.tracksSuppression { writer?.noteSuppressed() }
            return
        }
        guard !frontmostSampleInFlight else { return }
        if isAXBackedOff(pid: context.app.processIdentifier, now: now) { return }
        if let pid = context.app.processIdentifier, !prepare(pid) { return }
        guard canSampleContent() else { return }
        guard context.hasWindowIdentity else {
            recordSnapshot(roots: [], context: context, now: now, force: force)
            return
        }

        let maxNodes = config.maxNodesPerSnapshot
        let epoch = frontmostSampleEpoch
        let monitor = secureInput
        let secureState = monitor.refresh()
        guard !secureState.enabled else { return }
        frontmostSampleInFlight = true

        // 后台线程只读取捕获的窗口代理；会话可变状态始终留在 MainActor。
        let complete: @MainActor @Sendable ([UIElementRender]?) -> Void = { [weak self] roots in
            guard let self else { return }
            self.frontmostSampleInFlight = false
            guard self.canSampleContent(), self.frontmostSampleEpoch == epoch, !self.isAway else { return }
            guard let current = currentContext(),
                  context.matches(current),
                  self.canSampleContent(),
                  self.frontmostSampleEpoch == epoch,
                  !self.config.policy.shouldSuppress(app: current.app, window: current.window) else {
                return
            }
            guard let roots else {
                self.previousTree = nil
                self.lastSnapshotText = nil
                self.recordAXFailure(pid: context.app.processIdentifier, now: completedAt())
                self.updateWindowTextContext(roots: [], context: current)
                return
            }
            self.resetAXBackoff(pid: context.app.processIdentifier)
            // AX 遍历期间可能已有输入事件写入甚至跨过十分钟段边界，故以完成时刻落盘。
            let finishedAt = completedAt()
            self.recordSnapshot(roots: roots, context: current, now: finishedAt, force: force)
            self.updateWindowTextContext(roots: roots, context: current)
        }
        DispatchQueue.global(qos: .utility).async {
            let isAllowed = { monitor.refresh() == secureState }
            let roots = isAllowed() ? read(context, maxNodes, isAllowed) : nil
            DispatchQueue.main.async { complete(roots) }
        }
    }

    func recordSnapshot(
        roots: [UIElementRender],
        context: FrontmostSnapshotContext,
        now: Date,
        force: Bool = false
    ) {
        let app = context.app
        let window = context.window
        guard canSampleContent(),
              observeAvailability(app: app, now: now),
              !config.policy.shouldSuppress(app: app, window: window) else {
            return
        }
        let numbered = UIElementRenderTree.assignElementIDs(roots)
        let treeLines = UIElementRenderTree.lines(numbered)
        let treeText = treeLines.joined(separator: "\n")
        let expired = writer.map { SegmentClock.isExpired($0.startedAt, now: now) } ?? false
        if !force,
           !expired,
           treeText.isEmpty,
           lastSnapshotText == "",
           context.sameUnresolvedApp(as: treeContext) {
            return
        }
        if !context.matches(treeContext) || expired {
            previousTree = nil
            lastSnapshotText = nil
            windowTextEpoch += 1
            windowTextContext = nil
            lastWindowText = nil
        }
        treeContext = context
        let changed = treeText != lastSnapshotText
        // 相同界面只记录一次，输入事件独立保存动作。
        if !force, !changed { return }

        let ax = makeAXTree(current: numbered, currentLines: treeLines, currentText: treeText)
        if append(
            kind: .windowChanged,
            at: now,
            app: app,
            window: window,
            mouse: nil,
            keyboard: nil,
            selection: nil,
            ax: ax
        ) {
            previousTree = numbered
            lastSnapshotText = treeText
        }
    }

    // MARK: - 窗口文字识别与 ActivityWatch 补充来源

    func updateWindowTextContext(roots: [UIElementRender], context: FrontmostSnapshotContext) {
        let app = context.app
        guard canSampleContent(),
              !isAway,
              let window = context.observedWindow,
              window.hasIdentity,
              let bundleID = app.bundleIdentifier,
              config.windowTextApplications.contains(bundleID),
              !config.windowTextDisabledApplications.contains(bundleID),
              !config.policy.shouldSuppress(app: app, window: window.details),
              !AXTreeReader.hasReadableContent(roots, bundleID: bundleID, windowTitle: window.details.title) else {
            windowTextContext = nil
            return
        }
        let frame = windowTextFrame(window)
        guard canSampleContent(), window.details.windowID != nil || frame != nil else {
            windowTextContext = nil
            return
        }
        windowTextContext = WindowTextContext(
            app: app,
            frame: frame,
            observedWindow: window,
            epoch: windowTextEpoch
        )
    }

    private func windowTextFrame(_ window: ObservedWindow) -> CGRect? {
        guard window.details.windowID == nil, let reference = window.reference else { return nil }
        let access = contentAccess()
        let frame = readers.windowFrame(reference, access)
        return access.canRead ? frame : nil
    }

    public func allowsWindowTextSampling(_ context: WindowTextContext) -> Bool {
        canSampleContent()
            && !isAway
            && context == windowTextContext
            && readers.currentApp()?.processIdentifier == context.app.processIdentifier
    }

    public func acceptsWindowTextResult(_ context: WindowTextContext) -> Bool {
        guard allowsWindowTextSampling(context), let current = frontmostContext() else { return false }
        let owner = FrontmostSnapshotContext(app: context.app, observedWindow: context.observedWindow)
        guard current.matches(owner),
              let window = current.observedWindow,
              !config.policy.shouldSuppress(app: current.app, window: current.window) else {
            return false
        }
        return context.frame == windowTextFrame(window) && canSampleContent() && context == windowTextContext
    }

    public func recordWindowText(
        _ result: WindowTextReader.Result,
        context: WindowTextContext,
        now: Date = Date()
    ) {
        guard canSampleContent(),
              !isAway,
              context == windowTextContext,
              !config.policy.shouldSuppress(app: context.app, window: context.window),
              !result.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return
        }
        var window = context.window
        guard window.windowID == nil || window.windowID == result.windowID else { return }
        window.windowID = result.windowID
        let expired = writer.map { SegmentClock.isExpired($0.startedAt, now: now) } ?? false
        if !expired,
           let lastWindowText,
           lastWindowText.context == context,
           lastWindowText.text == result.text,
           lastWindowText.windowID == result.windowID {
            return
        }
        let lines = result.text.split(separator: "\n").enumerated().map { index, text in
            "\(index) 文本 Value: \(text)"
        }
        let ax = EventStreamAXTree(mode: .fullTree, renderedLines: lines, source: "window_ocr")
        if append(
            kind: .windowChanged,
            at: now,
            app: context.app,
            window: window,
            mouse: nil,
            keyboard: nil,
            selection: nil,
            ax: ax
        ) {
            lastWindowText = (context, result.text, result.windowID)
        }
    }

    public func recordActivityWatch(_ snapshot: ActivityWatchSnapshot, now: Date = Date()) {
        guard canSampleContent(), let current = readers.currentApp() else { return }
        recordActivityWatch(snapshot, current: current, now: now)
    }

    func recordActivityWatch(_ snapshot: ActivityWatchSnapshot, current: EventStreamApp, now: Date) {
        guard config.activityWatchEnabled,
              canSampleContent(),
              !isAway,
              snapshot.application == current.name || snapshot.application == current.bundleIdentifier else {
            return
        }
        let window = EventStreamWindow(title: snapshot.title, url: snapshot.url)
        guard !config.policy.shouldSuppress(app: current, window: window) else { return }
        var evidence = snapshot.evidence
        let floorDate = max(activityWatchSince, activityWatchCursor ?? activityWatchSince)
        evidence.startedAt = max(evidence.startedAt, floorDate)
        evidence.endedAt = min(evidence.endedAt, now)
        guard evidence.endedAt > evidence.startedAt else { return }
        if append(
            kind: .windowChanged,
            at: now,
            app: current,
            window: window,
            mouse: nil,
            keyboard: nil,
            selection: nil,
            ax: nil,
            activityWatch: evidence
        ) {
            activityWatchCursor = evidence.endedAt
        }
    }

    // MARK: - 键鼠事件与聚焦文本跟踪

    /// 只记录交互时间与上下文，不保存原始键码或键入内容。
    public func noteInputActivity(at now: Date = Date()) {
        guard canSampleContent() else { return }
        let app = readers.currentApp()
        guard observeAvailability(app: app, now: now, idleSeconds: 0),
              let baseline = textContext,
              baseline.epoch == windowEpoch,
              let window = baseline.owner.observedWindow else {
            return
        }
        guard let app,
              baseline.owner.app.processIdentifier == app.processIdentifier,
              baseline.owner.app.bundleIdentifier == app.bundleIdentifier else {
            observeWindow(nil)
            return
        }
        let access = contentAccess()
        let matches = readers.inputWindowMatches(app, window, access)
        guard accept(access), matches else {
            // 窗口切换或查询失败后清空观察，等待下一轮采样重新建立上下文。
            observeWindow(nil)
            return
        }
        noteInputActivity(in: baseline.owner, at: now)
    }

    func noteInputActivity(in owner: FrontmostSnapshotContext?, at now: Date) {
        guard canSampleContent(),
              !isAway,
              let baseline = textContext,
              baseline.epoch == windowEpoch,
              owner?.matches(baseline.owner) == true else {
            return
        }
        inputActivity = (baseline.owner, baseline.focus, now)
    }

    /// 记录一次鼠标点击。
    public func recordClick(
        button: String,
        clickCount: Int,
        modifiers: [String],
        location: CGPoint? = nil,
        at now: Date = Date()
    ) {
        guard canSampleContent() else { return }
        let app = readers.currentApp()
        guard observeAvailability(app: app, now: now, idleSeconds: 0) else { return }
        let access = contentAccess()
        let context = readContext(for: app, access: access)
        guard access.canRead else { return }
        recordClick(
            button: button,
            clickCount: clickCount,
            modifiers: modifiers,
            app: app,
            window: context?.window,
            readTarget: {
                let target = location.flatMap {
                    readers.clickedTarget($0, app, context?.observedWindow, access)
                }
                beginDragTracking(
                    button: button,
                    modifiers: modifiers,
                    location: location,
                    app: app,
                    window: context?.window,
                    element: target,
                    at: now
                )
                if button == "left", target != nil {
                    noteInputActivity(in: context, at: now)
                }
                return target
            },
            at: now
        )
    }

    func recordClick(
        button: String,
        clickCount: Int,
        modifiers: [String],
        app: EventStreamApp?,
        window: EventStreamWindow?,
        readTarget: () -> EventStreamAXElement?,
        at now: Date
    ) {
        guard canSampleContent(),
              observeAvailability(app: app, now: now, idleSeconds: 0),
              allowsInteraction(app: app, window: window) else {
            return
        }
        let target = readTarget()
        let mouse = EventStreamMouseInteraction(
            button: button,
            clickCount: clickCount,
            modifiers: modifiers,
            target: target
        )
        append(
            kind: button == "right" ? .mouseContextMenu : .mouseClick,
            at: now,
            app: app,
            window: window,
            mouse: mouse,
            keyboard: nil,
            selection: nil,
            ax: nil
        )
    }

    /// 记录一次触控板/鼠标滚轮滚动。
    public func recordScroll(
        deltaX: Double,
        deltaY: Double,
        modifiers: [String],
        location: CGPoint? = nil,
        at now: Date = Date()
    ) {
        guard canSampleContent(), deltaX != 0 || deltaY != 0 else { return }
        let app = readers.currentApp()
        guard observeAvailability(app: app, now: now, idleSeconds: 0) else { return }
        let access = contentAccess()
        let context = readContext(for: app, access: access)
        guard access.canRead else { return }
        recordScroll(
            deltaX: deltaX,
            deltaY: deltaY,
            modifiers: modifiers,
            context: context,
            readTarget: {
                location.flatMap {
                    readers.clickedTarget($0, app, context?.observedWindow, access)
                }
            },
            at: now
        )
    }

    func recordScroll(
        deltaX: Double,
        deltaY: Double,
        modifiers: [String],
        context: FrontmostSnapshotContext?,
        readTarget: () -> EventStreamAXElement?,
        at now: Date
    ) {
        let app = context?.app
        let window = context?.window
        guard canSampleContent(),
              observeAvailability(app: app, now: now, idleSeconds: 0),
              allowsInteraction(app: app, window: window),
              deltaX != 0 || deltaY != 0 else {
            return
        }

        // 连续滚动进行适度节流（同一应用和窗口内 1.0 秒内只记一次落盘事件），
        // 避免高频滚动手势产生过多冗余事件。
        if let lastScroll,
           context?.matches(lastScroll.owner) == true,
           now.timeIntervalSince(lastScroll.at) < scrollThrottleInterval {
            return
        }
        lastScroll = context.map { ($0, now) }

        let mouse = EventStreamMouseInteraction(
            button: "scroll",
            clickCount: nil,
            modifiers: modifiers,
            target: readTarget()
        )
        let dynamics = scrollDynamicsTracker.record(dx: deltaX, dy: deltaY, at: now)
        append(
            kind: .mouseScroll,
            at: now,
            app: app,
            window: window,
            mouse: mouse,
            keyboard: nil,
            selection: nil,
            ax: nil,
            dynamics: dynamics
        )
    }

    /// 记录一次快捷键。
    public func recordShortcut(
        keyEquivalent: String,
        modifiers: [String],
        at now: Date = Date()
    ) {
        guard canSampleContent() else { return }
        let app = readers.currentApp()
        guard observeAvailability(app: app, now: now, idleSeconds: 0) else { return }
        let access = contentAccess()
        let context = readContext(for: app, access: access)
        let window = context?.window
        guard access.canRead, allowsInteraction(app: app, window: window) else { return }
        noteInputActivity(in: context, at: now)
        let keyboard = EventStreamKeyboardInteraction(
            keyEquivalent: keyEquivalent,
            modifiers: modifiers,
            target: readers.focusedTarget(app, context?.observedWindow, access)
        )
        append(
            kind: .keyboardShortcut,
            at: now,
            app: app,
            window: window,
            mouse: nil,
            keyboard: keyboard,
            selection: nil,
            ax: nil,
            dynamics: consumeKeyDynamics()
        )
    }

    /// 记录一次文本输入。
    public func recordTextInput(_ text: String, at now: Date = Date()) {
        guard canSampleContent(), !text.isEmpty else { return }
        let app = readers.currentApp()
        guard observeAvailability(app: app, now: now, idleSeconds: 0) else { return }
        let access = contentAccess()
        let context = readContext(for: app, access: access)
        let window = context?.window
        guard access.canRead, allowsInteraction(app: app, window: window) else { return }
        let keyboard = EventStreamKeyboardInteraction(
            text: text,
            target: readers.focusedTarget(app, context?.observedWindow, access)
        )
        append(
            kind: .keyboardTextInput,
            at: now,
            app: app,
            window: window,
            mouse: nil,
            keyboard: keyboard,
            selection: nil,
            ax: nil
        )
    }

    /// 记录一次提交（回车）。
    public func recordSubmit(at now: Date = Date()) {
        guard canSampleContent() else { return }
        let app = readers.currentApp()
        guard observeAvailability(app: app, now: now, idleSeconds: 0) else { return }
        let access = contentAccess()
        let context = readContext(for: app, access: access)
        let window = context?.window
        guard access.canRead, allowsInteraction(app: app, window: window) else { return }
        noteInputActivity(in: context, at: now)
        let keyboard = EventStreamKeyboardInteraction(
            keyEquivalent: "\r",
            target: readers.focusedTarget(app, context?.observedWindow, access)
        )
        append(
            kind: .keyboardSubmit,
            at: now,
            app: app,
            window: window,
            mouse: nil,
            keyboard: keyboard,
            selection: nil,
            ax: nil,
            dynamics: consumeKeyDynamics()
        )
    }

    /// 记录一次文本选中变化。
    public func recordSelection(_ selection: EventStreamSelection, at now: Date = Date()) {
        guard canSampleContent() else { return }
        let app = readers.currentApp()
        guard observeAvailability(app: app, now: now) else { return }
        let access = contentAccess()
        let context = readContext(for: app, access: access)
        guard access.canRead else { return }
        append(
            kind: .selectionChanged,
            at: now,
            app: app,
            window: context?.window,
            mouse: nil,
            keyboard: nil,
            selection: selection,
            ax: nil
        )
    }

    public func debugTextObservation() -> (app: EventStreamApp?, observation: TextInputTracker.Observation)? {
        guard canSampleContent(), !isAway else { return nil }
        let app = readers.currentApp()
        guard app?.secureInput != true else { return nil }
        let access = contentAccess()
        let context = readContext(for: app, access: access)
        guard access.canRead,
              !config.policy.shouldSuppress(app: app, window: context?.window),
              let (observation, _) = readFocusedText(context: context, access: access) else {
            return nil
        }
        return (app, observation)
    }

    /// 轮询一次聚焦元素的文本，按需产出 `keyboard.text_input`。
    ///
    /// 为什么是读值而非映射键码：`keyboard.text` 是输入法提交的文本
    /// （实测含拼音串），逐键映射拿不到输入法结果，中文更无从还原。
    public func sampleTextInput(now: Date = Date()) {
        guard canSampleContent() else { return }
        let app = readers.currentApp()
        guard observeAvailability(app: app, now: now) else { return }
        let access = contentAccess()
        let context = readContext(for: app, access: access)
        guard access.canRead else { return }
        sampleTextInput(
            context: context,
            readFocused: { readFocusedText(context: context, access: access) },
            now: now
        )
    }

    private func readFocusedText(
        context: FrontmostSnapshotContext?,
        access: AccessibilityRead
    ) -> (TextInputTracker.Observation, EventStreamAXElement?)? {
        guard let context, context.hasWindowIdentity else { return nil }
        let snapshot = readers.focusedText(context.app, context.observedWindow, access)
        return accept(access) ? snapshot : nil
    }

    @discardableResult
    func sampleTextInput(
        context owner: FrontmostSnapshotContext?,
        readFocused: () -> (TextInputTracker.Observation, EventStreamAXElement?)?,
        now: Date
    ) -> TextInputTracker.Observation? {
        guard canSampleContent(),
              observeAvailability(app: owner?.app, now: now),
              retryPendingText(at: now) else {
            return nil
        }
        observeWindow(owner)
        if textContext?.epoch != windowEpoch || owner?.matches(textContext?.owner) != true {
            guard flushTextInput(at: now) else { return nil }
            textTracker.resetBaseline()
            pendingText = []
            textContext = nil
        }
        guard let owner, owner.hasWindowIdentity else { return nil }
        // 必须在读取控件值之前判断，屏蔽内容不能进入输入缓冲。
        if config.policy.shouldSuppress(app: owner.app, window: owner.window) {
            if config.tracksSuppression { writer?.noteSuppressed() }
            textTracker.resetBaseline()
            pendingText = []
            textContext = nil
            return nil
        }
        guard canSampleContent(), let (snapshot, target) = readFocused(), canSampleContent() else {
            return nil
        }
        var obs = snapshot
        if textContext?.focus != obs.focus {
            guard flushTextInput(at: now) else { return nil }
            textTracker.resetBaseline()
            pendingText = []
            textContext = nil
            inputActivity = nil
        }
        if obs.hasInputActivity == nil, let inputActivity {
            let age = now.timeIntervalSince(inputActivity.at)
            obs.hasInputActivity = owner.matches(inputActivity.owner)
                && inputActivity.focus == obs.focus
                && age >= 0
                && age <= 2
        }
        // 明确 placeholder 仅在没有编辑活动时排除；真正键入相同文字仍保留。
        if let placeholder = obs.placeholder,
           !placeholder.isEmpty,
           obs.value == placeholder,
           obs.hasInputActivity != true {
            obs.isPlaceholder = true
        }
        let context = TextContext(
            owner: owner,
            epoch: windowEpoch,
            focus: obs.focus,
            target: target
        )
        textContext?.owner = owner
        let fragments = textTracker.observe(obs, at: now)
        pendingText = fragments.map { ($0, textContext ?? context) }
        _ = retryPendingText(at: now)
        textContext = context
        return obs
    }

    @discardableResult
    func flushTextInput(at now: Date) -> Bool {
        guard retryPendingText(at: now) else { return false }
        let fragments = textTracker.flush()
        if let context = textContext {
            pendingText = fragments.map { ($0, context) }
        }
        return retryPendingText(at: now)
    }

    private func retryPendingText(at now: Date) -> Bool {
        // 前一批刷出尚未落盘成功时暂停消费新观察，等待重试或策略清空。
        while let pending = pendingText.first {
            let epoch = appliedSecureInputEpoch
            let written = writeTextInput(pending.fragment, context: pending.context, at: now)
            if appliedSecureInputEpoch != epoch { return true }
            guard written else { return false }
            pendingText.removeFirst()
        }
        return true
    }

    private func writeTextInput(
        _ fragment: TextInputTracker.Fragment,
        context: TextContext,
        at now: Date
    ) -> Bool {
        guard !fragment.text.isEmpty else { return true }
        let eventID = nextID
        let keyboard = EventStreamKeyboardInteraction(
            text: fragment.text,
            textEvidence: fragment.evidence,
            focusIdentity: context.focus.hash,
            textReplaces: fragment.replaces,
            target: context.target
        )
        let written = append(
            kind: .keyboardTextInput,
            at: now,
            app: context.owner.app,
            window: context.owner.window,
            mouse: nil,
            keyboard: keyboard,
            selection: nil,
            ax: nil,
            dynamics: consumeKeyDynamics()
        )
        if written, let segment = currentSegmentID {
            textTracker.acknowledge(fragment, reference: "\(segment)#\(eventID)")
        }
        return written
    }
}
