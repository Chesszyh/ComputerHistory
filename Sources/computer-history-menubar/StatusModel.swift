import AppKit
import Combine
import ComputerHistoryCore
import Foundation
import SwiftUI

/// 将底层文件读写与解码错误映射为用户易读的中文操作提示。
func fileFeedback(
    _ error: Error,
    file: String,
    saving: Bool = false,
    formatAction: String = "请修正文件格式后重试。"
) -> String {
    let action = saving ? "保存" : "读取"
    if error is DecodingError {
        return "「\(file)」的格式无效。\(formatAction)"
    }
    if let error = error as? CocoaError {
        switch error.code {
        case .fileReadCorruptFile, .fileReadInapplicableStringEncoding, .propertyListReadCorrupt:
            return "「\(file)」的格式无效。\(formatAction)"
        case .fileReadNoPermission, .fileWriteNoPermission:
            let operation = error.code == .fileWriteNoPermission ? "写入" : "读取"
            return "无法\(operation)「\(file)」。请检查所在文件夹的\(operation)权限后重试。"
        case .fileReadNoSuchFile, .fileNoSuchFile:
            return "找不到「\(file)」。请确认文件或所在文件夹仍存在后重试。"
        case .fileWriteOutOfSpace:
            return "磁盘空间不足，无法保存「\(file)」。请释放空间后重试。"
        case .fileWriteVolumeReadOnly:
            return "「\(file)」所在磁盘是只读的。请改用可写位置后重试。"
        case .fileReadUnknown, .fileWriteUnknown:
            return "无法\(action)「\(file)」。请检查文件及所在磁盘后重试。"
        default:
            break
        }
    }
    return String(describing: error)
}

/// 独立可观察的实时前台活动状态，避免每秒刷新触发整棵时间线列表重绘。
@MainActor
final class LiveActivity: ObservableObject {
    struct Snapshot: Equatable {
        var app = "—"
        var bundleID: String?
        var window: String?
        var since = Date()
    }

    @Published var snapshot = Snapshot()
}

/// 托盘应用的状态源。
///
/// 分两个刷新节奏：当前活动每秒更新（跟随前台应用），
/// 采集状态与记忆索引由后台加载器定期刷新。
/// 具体操作按领域拆分在 `StatusModel+Timeline`、`StatusModel+ReportsAndUsage` 与 `StatusModel+Settings`。
@MainActor
final class StatusModel: ObservableObject {

    // MARK: - 嵌套定义

    typealias TimelineItem = TrayTimelineItem

    enum SettingsTab: String, CaseIterable {
        case timeline = "时间线"
        case prompts = "提示词"
        case model = "模型"
        case routing = "分配"
        case collector = "采集"
        case backup = "备份"
        case privacy = "清理"
        case access = "授权"
    }

    enum TimelineRecalculation: CaseIterable {
        case today
        case all
        case none

        var label: String {
            switch self {
            case .today: return "重算当天总结"
            case .all: return "重算所有总结"
            case .none: return "不重算"
            }
        }

        func arguments(now: Date = Date()) -> [String] {
            guard self != .none else { return [] }
            let dayArgs = self == .today ? ["--day", ReportPeriod.day(now)] : []
            return ["narrative", "--overwrite", "--wait-lock"] + dayArgs
        }
    }

    enum ModelRoutingMode: String, CaseIterable {
        case unified = "统一模型"
        case template = "按任务分配"
    }

    enum StatusColor {
        case ok
        case warning
        case secondary
    }

    /// 侧栏详情的数据。
    struct DetailContent: Identifiable, Sendable {
        var id: String
        var title: String
        var timestamp: Date
        var apps: [String]
        var files: [MemoryFile]

        struct MemoryFile: Identifiable, Sendable {
            var id: String { url.lastPathComponent }
            var url: URL
            var title: String
            var granularity: String
            var sections: [(heading: String, content: String)]
        }
    }

    // MARK: - 发布状态与内部存储

    /// 此刻的前台应用与窗口。
    let liveActivity = LiveActivity()
    @Published var frontIsLoginWindow = false
    /// 采集器最近一次写入事件的时间。
    @Published var lastEventAt: Date?

    @Published var status: CollectorStatus
    @Published var timelineCount = 0
    @Published var timelineLoading = true
    @Published var modelRequests: [ModelRequest] = []
    @Published var activeModelSettings: ModelSettings?
    @Published var usageLoaded = false
    @Published var routes: [PanelRoute] = []

    @Published var reportKind: ReportKind = .daily
    @Published var reportDate = Date()
    @Published var reportText = ""
    @Published var reportMaterial = ""
    @Published var reportBusy = false
    @Published var reportGenerating = false
    @Published var reportLoading = false
    @Published var reportMessage: String?
    @Published var reportError: String?
    @Published var weeklyInsights: WeeklyInsightsAnalyzer.Report?
    @Published var behaviorStateReport: BehaviorStateReport?
    @Published var outcomeSignals: [BehaviorOutcomeSignal] = []
    @Published var insightsLoading = false
    @Published var copiedSuggestionID: String?
    @Published var effectiveBackupEnabled = false
    @Published var backupRepository = ""
    @Published var backupEnabled = false
    @Published var backupFrequency: BackupSettings.Frequency = .daily
    @Published var backupLoaded = false
    @Published var backupMessage = ""
    var reportTask: Task<Void, Never>?
    var reportLoadTask: Task<Void, Never>?

    @Published var requestDetail: ModelRequest?
    @Published var requestError: String?
    @Published var usageFilter = ModelRequestFilter()
    @Published var expandedRequestGroups: Set<String> = []

    @Published var summaryStage: SummarySettings.Stage = .tenMinute
    @Published var summaryDraft = ""
    @Published var summaryMessage: String?
    @Published var summarySettingsError: String?
    @Published var effectiveTimelineMode: SummarySettings.TimelineMode = .continuous
    @Published var timelineMode: SummarySettings.TimelineMode = .continuous
    @Published var outboundPrivacyLevel: SummarySettings.OutboundPrivacyLevel = .redactedFull
    @Published var localModelMessage: String?
    @Published var recentTargets = RecentActivityTargets()
    @Published var showsTimelineRecalculation = false
    @Published var timelineSettingsLoaded = false
    @Published var timelineRebuilding = false
    @Published var timelineSettingsMessage: String?
    @Published var timelineSettingsError: String?
    var timelineTask: Task<Void, Never>?

    @Published var settingsTab: SettingsTab = .prompts
    @Published var modelGroups: [ModelGroupDraft] = []
    @Published var showsModelLibrary = false
    @Published var showsEndpointEditor = false
    @Published var modelEndpoints: [ModelEndpointDraft] = []
    @Published var editingEndpointID = ""
    @Published var editingGroupID = ""
    @Published var primaryGroupID = ""
    @Published var fallbackGroupID = ""
    @Published var modelRoutingMode: ModelRoutingMode = .unified
    @Published var modelTaskTemplates: [ModelTaskTemplate] = []
    @Published var selectedTaskTemplateID = ""
    @Published var dailyBudget = ""
    @Published var monthlyBudget = ""
    @Published var dailyTokenLimit = ""
    @Published var dailyRequestLimit = ""
    @Published var budgetThrottleMode: BudgetThrottleMode = .hardStop
    @Published var timelinePreflightToday = ""
    @Published var timelinePreflightAll = ""

    @Published var isSelectingSummaries = false
    @Published var selectedSummaryIDs: Set<String> = []
    @Published var lastSelectedSummaryID: String?
    @Published var editingSummary: TimelineItem? {
        didSet {
            if editingSummary != nil {
                if routes.last != .editSummary { push(.editSummary) }
            } else {
                routes.removeAll { $0 == .editSummary }
            }
        }
    }
    @Published var editedTitle = ""
    @Published var editedSummary = ""
    @Published var editError: String?
    @Published var selectionMessage: String?
    @Published var invalidCorrections = 0
    @Published var timelineError: String?

    @Published var deletedSummaries: [TimelineDeletions.Record] = []
    @Published var lastDeletedRecord: TimelineDeletions.Record?
    var deletionUndoTask: Task<Void, Never>?

    @Published var collectorDraft = CollectorSettingsDraft()
    @Published var modelFailure: String?
    @Published var modelSettingsError: String?
    @Published var collectorSettingsError: String?
    @Published var modelSettingsMessage: String?
    @Published var collectorSettingsMessage: String?
    @Published var modelConfigurationLoaded = false
    @Published var collectorConfigurationLoaded = false

    @Published var permissionStatus: PermissionStatus?
    @Published var permissionBusy = false
    @Published var permissionMessage: String?
    @Published var onboardingLocalOnly = false
    @Published var onboardingExcludedPresetIDs: Set<String> = []
    @Published var onboardingMessage: String?
    var setupWindow: NSWindow?
    var settingsWindow: NSWindow?
    var savedSummaryDraft: String = ""
    var savedTimelineMode: SummarySettings.TimelineMode = .continuous
    var savedBackupEnabled: Bool = false
    var savedBackupRepository: String = ""
    var savedBackupFrequency: BackupSettings.Frequency = .daily
    var savedCollectorDraft: CollectorSettingsDraft = CollectorSettingsDraft()

    let requestLoader = ModelRequestLoader()

    @Published var contentVersion = 0
    @Published var timelineGroups: [TrayTimelineGroup] = []
    var allTimelineGroups: [TrayTimelineGroup] = []

    /// 运行开关（记录 / 总结）。
    @Published var control: CollectorControl
    /// 登录自启动是否已登记。
    @Published var loginItemEnabled: Bool
    /// 刚复制过的那一条。按条目记录——共用一个布尔会让所有行同时显示对勾。
    @Published var copiedItemID: String?
    /// 刚复制过全文。
    @Published var copiedDetail = false
    /// 刚请求过立即生成。
    @Published var flushRequested = false
    /// 后台是否存在持锁中的记忆或叙述生成任务。
    @Published var isGenerating = false
    /// 刚复制过脱敏诊断摘要。
    @Published var copiedDiagnosis = false
    /// Danger Zone 数据清理状态与反馈。
    @Published var isClearingHistory = false
    @Published var clearHistoryMessage: String?
    @Published var clearHistoryError: String?
    @Published var clearHistoryRemoteBackupWarning: String?
    /// 侧栏详情。为 nil 时面板保持单栏宽度。
    @Published var detail: DetailContent? {
        didSet {
            if detail != nil {
                if routes.last != .detail { push(.detail) }
            } else {
                routes.removeAll { $0 == .detail }
            }
        }
    }
    /// 原地展开概要的行 id 集合。
    @Published var expandedRows: Set<String> = []
    /// 时间线展示条数上限，避免菜单过长。
    @Published var timelineLimit = 12 {
        didSet { applyTimelineLimit() }
    }

    private var cancellables = Set<AnyCancellable>()
    let root: URL
    let commandExecutable: URL
    private let loader = TraySnapshotLoader()
    private var refreshTask: Task<Void, Never>?
    var usageTask: Task<Void, Never>?
    private var refreshState = TrayRefreshState()
    private var historyRequested = false
    private var liveTask: Task<Void, Never>?
    var detailTask: Task<Void, Never>?
    var detailRequest = UUID()
    var stopped = false
    var panelVisible = false

    // MARK: - 面板路由栈

    func push(_ route: PanelRoute) {
        if routes.last == route { return }
        routes.removeAll { $0 == route }
        routes.append(route)
        if route == .usage { refreshUsage() }
    }

    func pop() {
        guard let popped = routes.popLast() else { return }
        switch popped {
        case .usage:
            detailRequest = UUID()
            detailTask?.cancel()
            detailTask = nil
            requestDetail = nil
        case .detail:
            closeDetail()
        case .editSummary:
            if editingSummary != nil { editingSummary = nil }
        case .reports, .insights, .trash, .settings:
            break
        }
    }

    func setRoute(_ route: PanelRoute, active: Bool) {
        if active {
            push(route)
        } else if routes.contains(route) {
            routes.removeAll { $0 == route }
            if route == .usage {
                detailRequest = UUID()
                detailTask?.cancel()
                detailTask = nil
                requestDetail = nil
            }
        }
    }

    var showsReports: Bool {
        get { routes.contains(.reports) }
        set { setRoute(.reports, active: newValue) }
    }

    var showsUsage: Bool {
        get { routes.contains(.usage) }
        set { setRoute(.usage, active: newValue) }
    }

    var showsSummarySettings: Bool {
        get { routes.contains(.settings) }
        set { setRoute(.settings, active: newValue) }
    }

    var showsTrash: Bool {
        get { routes.contains(.trash) }
        set { setRoute(.trash, active: newValue) }
    }

    func closeDetail() {
        detailRequest = UUID()
        detailTask?.cancel()
        detailTask = nil
        if detail != nil { detail = nil }
    }

    // MARK: - 初始化与定时刷新生命周期

    init(root: URL = CollectorStatus.defaultRoot, commandExecutable: URL? = nil) {
        self.root = root
        self.commandExecutable = commandExecutable
            ?? URL(fileURLWithPath: CommandLine.arguments[0])
                .deletingLastPathComponent()
                .appendingPathComponent("computer-history")
        self.status = .empty(root: root)
        self.control = CollectorControl()
        self.loginItemEnabled = LoginItem.isEnabled
        do {
            try AccessibilityMessaging.configure(for: .menubar)
        } catch {
            CollectorDiagnostics.warn("\(error)。继续使用系统默认等待时间。")
        }
        startTimers()
        NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.shutdown() } }
            .store(in: &cancellables)
        refreshAll(forceHistory: false)
    }

    func setPanelVisible(_ visible: Bool) {
        guard panelVisible != visible else { return }
        panelVisible = visible
        if visible { refreshAll() }
    }

    private func startTimers() {
        // 前台身份留在主线程，跨进程窗口查询由后台 actor 完成。
        Timer.publish(every: 1, on: .main, in: .common).autoconnect()
            .sink { [weak self] _ in
                if self?.panelVisible == true { self?.refreshLive() }
            }
            .store(in: &cancellables)

        // 采集状态与记忆在后台刷新，复用未变化文件的缓存。
        Timer.publish(every: 3, on: .main, in: .common).autoconnect()
            .sink { [weak self] _ in
                self?.refreshSlow(forceHistory: false)
                if self?.panelVisible == true, self?.showsUsage == true {
                    self?.refreshUsage()
                }
            }
            .store(in: &cancellables)
    }

    func refreshLive() {
        guard !stopped, control.recording, liveTask == nil else { return }
        let app = FrontmostApplication.current()
        let bundle = app?.bundleIdentifier
        let isLoginWindow = AwayPeriods.isLoginWindow(app)
        var activity = liveActivity.snapshot
        if bundle != activity.bundleID {
            activity.bundleID = bundle
            activity.since = Date()
        }
        activity.app = isLoginWindow ? "离开电脑" : (app?.name ?? bundle ?? "—")
        if isLoginWindow { activity.window = "登录界面 · 暂停采集" }
        if activity != liveActivity.snapshot { liveActivity.snapshot = activity }
        if isLoginWindow != frontIsLoginWindow { frontIsLoginWindow = isLoginWindow }
        guard panelVisible, !isLoginWindow else { return }
        let pid = app?.processIdentifier
        liveTask = Task { [weak self] in
            let window = await TrayWindowReader.shared.read(pid: pid)
            guard let self else { return }
            self.liveTask = nil
            guard !self.stopped,
                  self.control.recording,
                  FrontmostApplication.current()?.processIdentifier == pid else {
                return
            }
            if self.liveActivity.snapshot.window != window?.title {
                self.liveActivity.snapshot.window = window?.title
            }
        }
    }

    func refreshSlow(forceHistory: Bool = true) {
        historyRequested = historyRequested || forceHistory
        guard !stopped, refreshState.request() else { return }
        startLoad()
    }

    private func startLoad() {
        let root = root
        let loader = loader
        let showHistory = panelVisible || historyRequested
        historyRequested = false
        refreshTask = Task { [weak self] in
            if !showHistory {
                let indicator = await loader.indicatorStatus(root: root)
                let control = await Task.detached { CollectorControl.load(root: root) }.value
                let generating = await Task.detached { GenerationLock.isGenerating(root: root) }.value
                guard let self, !self.stopped else { return }
                if !self.panelVisible {
                    var status = self.status
                    status.process = indicator.process
                    status.inputListening = indicator.inputListening
                    status.awayReason = indicator.awayReason
                    status.data.lastWriteAt = indicator.data.lastWriteAt
                    if status != self.status { self.status = status }
                    if self.control != control { self.control = control }
                    if self.isGenerating != generating { self.isGenerating = generating }
                    self.refreshLive()
                }
                self.finishRefresh()
                return
            }
            if self?.timelineLoading == true {
                let recent = await loader.load(root: root, recentSince: Date().addingTimeInterval(-48 * 60 * 60))
                guard let model = self, !model.stopped else { return }
                if !recent.groups.isEmpty { model.applyTimeline(recent, complete: false) }
            }
            let snapshot = await loader.load(root: root)
            guard let self, !self.stopped else { return }
            self.applyTimeline(snapshot, complete: true)
            let health = await Task.detached { ModelHealth.load(root: root) }.value
            let enabled = await Task.detached { (try? BackupSettings.load(root: root))?.enabled ?? false }.value
            let generating = await Task.detached { GenerationLock.isGenerating(root: root) }.value
            guard !self.stopped else { return }
            if self.modelFailure != health?.error { self.modelFailure = health?.error }
            if self.effectiveBackupEnabled != enabled { self.effectiveBackupEnabled = enabled }
            if self.isGenerating != generating { self.isGenerating = generating }
            self.finishRefresh()
        }
    }

    private func applyTimeline(_ snapshot: TraySnapshot, complete: Bool) {
        if effectiveTimelineMode != snapshot.timelineMode {
            effectiveTimelineMode = snapshot.timelineMode
        }
        if contentVersion != snapshot.contentVersion {
            contentVersion = snapshot.contentVersion
        }
        let count = snapshot.groups.reduce(0) { $0 + $1.items.count }
        if timelineCount != count { timelineCount = count }
        if allTimelineGroups != snapshot.groups {
            allTimelineGroups = snapshot.groups
            applyTimelineLimit()
            if complete {
                let ids = Set(snapshot.groups.flatMap(\.items).flatMap { [$0] + $0.leafItems }.map(\.id))
                expandedRows.formIntersection(ids)
                selectedSummaryIDs.formIntersection(ids)
                if let detail, !ids.contains(detail.id) { closeDetail() }
            }
        }
        if timelineLoading { timelineLoading = false }
        guard complete else { return }
        if invalidCorrections != snapshot.invalidCorrections {
            invalidCorrections = snapshot.invalidCorrections
        }
        if status != snapshot.status { status = snapshot.status }
        if control != snapshot.control { control = snapshot.control }
        if deletedSummaries != snapshot.deletedSummaries {
            deletedSummaries = snapshot.deletedSummaries
        }
        if lastEventAt != snapshot.status.data.lastWriteAt {
            lastEventAt = snapshot.status.data.lastWriteAt
        }
        let login = LoginItem.isEnabled
        if loginItemEnabled != login { loginItemEnabled = login }
    }

    func refreshUsage() {
        guard !stopped, usageTask == nil else { return }
        let root = root
        let loader = requestLoader
        usageTask = Task { [weak self] in
            async let requestsTask = loader.load(root: root)
            let settingsTask = Task.detached(priority: .utility) {
                try? ModelSettings.load(root: root)
            }
            let requests = await requestsTask
            let settings = await settingsTask.value
            guard let self, !self.stopped else { return }
            if self.modelRequests != requests { self.modelRequests = requests }
            self.activeModelSettings = settings
            if !self.usageLoaded { self.usageLoaded = true }
            self.usageTask = nil
        }
    }

    private func finishRefresh() {
        refreshTask = nil
        if refreshState.finished() { startLoad() }
    }

    func applyTimelineLimit() {
        var remaining = timelineLimit
        var visible: [TrayTimelineGroup] = []
        for group in allTimelineGroups where remaining > 0 {
            let items = Array(group.items.prefix(remaining))
            remaining -= items.count
            visible.append(TrayTimelineGroup(day: group.day, items: items))
        }
        if timelineGroups != visible { timelineGroups = visible }
    }

    func shutdown() {
        stopped = true
        refreshState.cancel()
        refreshTask?.cancel()
        usageTask?.cancel()
        liveTask?.cancel()
        detailTask?.cancel()
        reportTask?.cancel()
        reportLoadTask?.cancel()
        timelineTask?.cancel()
        deletionUndoTask?.cancel()
        cancellables.removeAll()
    }

    func refreshAll(forceHistory: Bool = true) {
        refreshLive()
        refreshSlow(forceHistory: forceHistory)
    }

    // MARK: - 菜单栏状态派生与日期时间标签

    var isStalled: Bool {
        status.isStalled && control.recording && !frontIsLoginWindow
    }

    var menuBarSymbol: String {
        if !status.process.running { return "clock.badge.xmark" }
        if !control.recording || frontIsLoginWindow { return "pause.circle" }
        if isStalled || status.inputListening?.enabled == false || status.inputListening?.keyboard == false {
            return "clock.badge.exclamationmark"
        }
        return "clock.arrow.circlepath"
    }

    var stateLabel: String {
        if !status.process.running { return "未采集" }
        if !control.recording { return "已暂停" }
        if frontIsLoginWindow { return "已离开" }
        if status.inputListening?.enabled == false || status.inputListening?.keyboard == false {
            return "输入监听异常"
        }
        if isStalled { return "已停滞" }
        return "采集中"
    }

    var attention: PanelAttention? {
        if !status.process.running { return .collectorStopped }
        if control.recording,
           !frontIsLoginWindow,
           let input = status.inputListening,
           !input.enabled || !input.keyboard {
            return .inputListeningFailed(input.label)
        }
        if isStalled { return .stalled }
        if let error = modelFailure { return .modelFailed(error) }
        if let error = timelineError { return .timelineError(error) }
        return nil
    }

    var stateColor: StatusColor {
        if !status.process.running { return .secondary }
        if !control.recording || frontIsLoginWindow { return .secondary }
        if isStalled || status.inputListening?.enabled == false || status.inputListening?.keyboard == false {
            return .warning
        }
        return .ok
    }

    var isFlushPending: Bool {
        flushRequested || control.flushRequested
    }

    static func isRecentBacklogDate(
        _ date: Date,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> Bool {
        let startOfToday = calendar.startOfDay(for: now)
        let startOfYesterday = calendar.date(byAdding: .day, value: -1, to: startOfToday) ?? startOfToday
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: startOfToday) ?? now
        return date >= startOfYesterday && date < tomorrow
    }

    var unmergedSummaryCount: Int {
        let now = Date()
        let calendar = Calendar.current
        return allTimelineGroups.flatMap(\.items).reduce(0) { count, item in
            let isPending = !item.isAway && !item.isNarrative && Self.isRecentBacklogDate(
                item.timestamp,
                now: now,
                calendar: calendar
            )
            return count + (isPending ? 1 : 0)
        }
    }

    var hasPendingBacklog: Bool {
        status.memories.pendingSegments > 0 || unmergedSummaryCount > 0
    }

    func relativeLabel(_ date: Date?, now: Date = Date()) -> String {
        guard let date else { return "—" }
        let seconds = max(0, Int(now.timeIntervalSince(date)))
        if seconds < 5 { return "刚刚" }
        if seconds < 60 { return "\(seconds) 秒前" }
        if seconds < 3600 { return "\(seconds / 60) 分钟前" }
        if seconds < 86400 { return "\(seconds / 3600) 小时前" }
        return "\(seconds / 86400) 天前"
    }

    func timeLabel(_ date: Date) -> String {
        DateFormatting.hourMinute(date, timeZone: .autoupdatingCurrent)
    }

    func dayLabel(_ day: String) -> String {
        guard let date = DateFormatting.parse(
            day,
            pattern: "yyyy-MM-dd",
            timeZone: .autoupdatingCurrent,
            isLenient: true
        ) else {
            return day
        }
        let cal = Calendar.current
        if cal.isDateInToday(date) { return "今天" }
        if cal.isDateInYesterday(date) { return "昨天" }
        return DateFormatting.format(
            date,
            pattern: "M 月 d 日",
            timeZone: .autoupdatingCurrent,
            localeID: "zh_CN",
            usesGregorianCalendar: false
        )
    }

    func writeToPasteboard(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    func copyRedactedDiagnosis() {
        let targetRoot = root
        let cachedData = status.data
        Task { [weak self] in
            let text = await Task.detached(priority: .userInitiated) {
                DiagnosticReport.render(root: targetRoot, cachedStatusData: cachedData)
            }.value
            guard let self, !self.stopped else { return }
            self.writeToPasteboard(text)
            self.copiedDiagnosis = true
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            if !self.stopped { self.copiedDiagnosis = false }
        }
    }
}

/// 默认 AX 超时在本托盘进程生效；AX 对象在此后台 actor 内创建和使用。
private actor TrayWindowReader {
    static let shared = TrayWindowReader()

    func read(pid: Int32?) -> EventStreamWindow? {
        FrontmostApplication.window(pid: pid)
    }
}
