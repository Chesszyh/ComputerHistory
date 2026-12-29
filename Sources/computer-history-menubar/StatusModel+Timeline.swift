import AppKit
import ComputerHistoryCore
import Foundation

/// `StatusModel` 的时间线交互、复制、运行控制、摘要编辑、任务归属纠错与回收站扩展。
extension StatusModel {

    // MARK: - 外部打开与剪贴板复制

    func openDataDirectory() {
        NSWorkspace.shared.open(root)
    }

    func openLog() {
        let log = root.appendingPathComponent("collector.log")
        if FileManager.default.fileExists(atPath: log.path) {
            NSWorkspace.shared.open(log)
        }
    }

    func open(url: URL) {
        NSWorkspace.shared.open(url)
    }

    /// 复制一条活动或离开记录的标题与摘要。
    func copySummary(of item: TimelineItem) {
        let text = item.leafItems.map { entry in
            entry.summary.isEmpty ? entry.title : "\(entry.title)\n\n\(entry.summary)"
        }.joined(separator: "\n\n")
        writeToPasteboard(text)
        copiedItemID = item.id
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_400_000_000)
            if copiedItemID == item.id { copiedItemID = nil }
        }
    }

    /// 复制某条记录对应的记忆文档全文（含分节标题）。
    func copyDetail() {
        guard let detail else { return }
        var parts: [String] = []
        for file in detail.files {
            if detail.files.count > 1 { parts.append("# \(file.title)") }
            for section in file.sections {
                parts.append("## \(section.heading)")
                parts.append(section.content)
            }
        }
        writeToPasteboard(parts.joined(separator: "\n\n"))
        copiedDetail = true
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_400_000_000)
            copiedDetail = false
        }
    }

    /// 复制一天的全部活动记录。
    func copyDay(_ day: String, items: [TimelineItem]) {
        let body = items.flatMap(\.leafItems).map { entry in
            let header = "[\(DateFormatting.hourMinute(entry.timestamp))] \(entry.title)"
            return entry.summary.isEmpty ? header : "\(header)\n\(entry.summary)"
        }.joined(separator: "\n\n")
        writeToPasteboard("\(day)\n\n\(body)")
    }

    // MARK: - 运行开关与积压生成请求

    /// 请求监督进程立即跑一轮生成。
    func requestFlush() {
        do {
            try CollectorControl.update(root: root, flushRequested: true)
            control.flushRequested = true
            timelineError = nil
        } catch {
            NSLog("写入立即生成请求失败：\(error)")
            timelineError = "写入立即生成请求失败：\(error)"
            return
        }
        flushRequested = true
        Task { @MainActor [weak self] in
            // 1 秒后先探针刷新锁状态，使“已请求生成…”无缝衔接真实的“正在生成…”。
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            self?.refreshSlow(forceHistory: false)
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            self?.flushRequested = false
            self?.refreshSlow(forceHistory: false)
        }
    }

    func setRecording(_ enabled: Bool) {
        do {
            try CollectorControl.update(
                root: root,
                recording: enabled,
                pauseResumeAt: enabled ? .some(nil) : nil
            )
        } catch {
            NSLog("写入运行开关失败：\(error)")
        }
        control = CollectorControl.load(root: root)
    }

    func pauseFor(_ duration: CollectorControl.PauseDuration) {
        let resumeAt = duration.resumeDate()
        do {
            try CollectorControl.update(root: root, recording: false, pauseResumeAt: .some(resumeAt))
        } catch {
            NSLog("写入定时暂停失败：\(error)")
        }
        control = CollectorControl.load(root: root)
    }

    func performClearHistory(scope: HistoryClearScope) {
        guard !isClearingHistory else { return }
        isClearingHistory = true
        clearHistoryMessage = nil
        clearHistoryError = nil
        clearHistoryRemoteBackupWarning = nil
        let targetRoot = root
        Task { [weak self] in
            let report = await Task.detached(priority: .userInitiated) {
                HistoryClearer.clear(root: targetRoot, scope: scope)
            }.value
            guard let self, !self.stopped else { return }
            self.isClearingHistory = false
            self.clearHistoryRemoteBackupWarning = report.remoteBackupWarning
            if report.failures.isEmpty {
                self.clearHistoryMessage = "已清除\(scope.label)：段 \(report.segmentsRemoved)（裁剪 \(report.segmentsTrimmed)）、"
                    + "记忆 \(report.memoriesRemoved)、叙述 \(report.narrativeItemsRemoved)、"
                    + "请求 \(report.requestsRemoved)、报告 \(report.reportsRemoved)，并已重建检索索引。"
            } else {
                self.clearHistoryError = "部分内容清除失败：" + report.failures.prefix(2).joined(separator: "；")
            }
            self.refreshAll(forceHistory: true)
            self.refreshRecentTargets()
        }
    }

    func pruneRemoteBackupArchives() {
        guard !reportBusy else { return }
        runReportCommand(
            ["backup", "--prune-removed"],
            message: "已在新提交中移除远端当前文件树里已删的归档（未改写 Git 历史）。"
        )
    }

    func refreshRecentTargets() {
        let targetRoot = root
        Task { [weak self] in
            let targets = await Task.detached(priority: .utility) {
                RecentActivityTargets.load(root: targetRoot)
            }.value
            self?.recentTargets = targets
        }
    }

    func blockRecentApp(_ bundleID: String) {
        updateCollectorPolicy { policy in
            let rule = ObservationPolicy.Rule.application(bundleID)
            if !policy.blocklist.contains(rule) {
                policy.blocklist.append(rule)
            }
        }
        refreshRecentTargets()
    }

    func blockRecentDomain(_ domain: String) {
        updateCollectorPolicy { policy in
            let rule = ObservationPolicy.Rule.domain(domain)
            if !policy.blocklist.contains(rule) {
                policy.blocklist.append(rule)
            }
        }
        refreshRecentTargets()
    }

    private func updateCollectorPolicy(_ mutate: (inout ObservationPolicy) -> Void) {
        do {
            var config = try CollectorConfig.load(rootDirectory: root)
            let prior = config.policy.blocklist
            mutate(&config.policy)
            try config.jsonData().write(to: CollectorConfig.fileURL(rootDirectory: root), options: .atomic)
            for rule in config.policy.blocklist where !prior.contains(rule) {
                if let app = rule.bundleID, !collectorDraft.blockedApplications.contains(app) {
                    collectorDraft.blockedApplications.append(app)
                }
                if let domain = rule.urlDomain, !collectorDraft.blockedDomains.components(separatedBy: "\n").contains(domain) {
                    collectorDraft.blockedDomains = [collectorDraft.blockedDomains, domain]
                        .filter { !$0.isEmpty }.joined(separator: "\n")
                }
            }
            let saved = CollectorSettingsDraft(config)
            savedCollectorDraft.blockedApplications = saved.blockedApplications
            savedCollectorDraft.blockedDomains = saved.blockedDomains
        } catch {
            NSLog("更新采集屏蔽规则失败：\(error)")
        }
    }

    func setSummarizing(_ enabled: Bool) {
        do {
            try CollectorControl.update(root: root, summarizing: enabled)
        } catch {
            NSLog("写入运行开关失败：\(error)")
        }
        control = CollectorControl.load(root: root)
    }

    func setLoginItem(_ enabled: Bool) {
        if enabled {
            guard let exe = CollectorSupervisor.currentExecutablePath() else { return }
            do {
                try LoginItem.enable(executablePath: exe)
            } catch {
                let alert = NSAlert()
                alert.messageText = "登录启动设置失败"
                alert.informativeText = String(describing: error)
                alert.runModal()
            }
        } else {
            LoginItem.disable()
        }
        loginItemEnabled = LoginItem.isEnabled
    }

    // MARK: - 行内展开与记忆原文详情

    func toggleExpanded(_ id: String) {
        if expandedRows.contains(id) {
            expandedRows.remove(id)
        } else {
            expandedRows.insert(id)
        }
    }

    func isExpanded(_ id: String) -> Bool {
        expandedRows.contains(id)
    }

    func openDetail(for item: TimelineItem) {
        detailTask?.cancel()
        let request = UUID()
        detailRequest = request
        detail = nil
        let version = contentVersion
        detailTask = Task { [weak self] in
            let files = await Task.detached(priority: .userInitiated) {
                item.memoryFiles.compactMap { url -> DetailContent.MemoryFile? in
                    guard let entry = MemoryIndex.parse(fileURL: url) else { return nil }
                    return DetailContent.MemoryFile(
                        url: url,
                        title: entry.title,
                        granularity: entry.granularity,
                        sections: entry.sections
                    )
                }
            }.value
            guard let self,
                  !self.stopped,
                  !Task.isCancelled,
                  self.detailRequest == request,
                  self.contentVersion == version,
                  !files.isEmpty else {
                return
            }
            self.detail = DetailContent(
                id: item.id,
                title: item.title,
                timestamp: item.timestamp,
                apps: item.apps,
                files: files
            )
            self.detailTask = nil
        }
    }

    // MARK: - 回收站删除与恢复

    func deleteTimelineItem(_ item: TimelineItem) {
        guard !item.isAway else { return }
        do {
            try TimelineDeletions.delete(item, root: root)
            expandedRows.remove(item.id)
            timelineError = nil
            let records = try? TimelineDeletions.load(root: root).records
            if let record = records?.first(where: { $0.id == item.deletionID }) {
                lastDeletedRecord = record
                deletionUndoTask?.cancel()
                deletionUndoTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 6_000_000_000)
                    guard !Task.isCancelled else { return }
                    if self?.lastDeletedRecord?.id == record.id {
                        self?.lastDeletedRecord = nil
                    }
                }
            }
            refreshAll()
        } catch {
            timelineError = "删除总结失败：\(error)"
        }
    }

    func undoLastDeletion() {
        guard let record = lastDeletedRecord else { return }
        deletionUndoTask?.cancel()
        lastDeletedRecord = nil
        restoreSummary(record)
    }

    func dismissDeletionUndo() {
        deletionUndoTask?.cancel()
        lastDeletedRecord = nil
    }

    func restoreSummary(_ record: TimelineDeletions.Record) {
        do {
            try TimelineDeletions.restore(id: record.id, root: root, item: record.item)
            if lastDeletedRecord?.id == record.id {
                deletionUndoTask?.cancel()
                lastDeletedRecord = nil
            }
            timelineError = nil
            refreshAll()
        } catch {
            timelineError = "恢复总结失败：\(error)"
        }
    }

    func purgeSummary(_ record: TimelineDeletions.Record) {
        do {
            try TimelineDeletions.purge(id: record.id, root: root)
            timelineError = nil
            refreshAll()
        } catch {
            timelineError = "彻底删除总结失败：\(error)"
        }
    }

    // MARK: - 多选复制、归属纠错、置顶与摘要手动编辑

    func toggleSummarySelection() {
        isSelectingSummaries.toggle()
        selectedSummaryIDs.removeAll()
        lastSelectedSummaryID = nil
        selectionMessage = nil
    }

    func clearSummarySelection() {
        selectedSummaryIDs.removeAll()
        lastSelectedSummaryID = nil
        selectionMessage = nil
    }

    func selectSummary(_ item: TimelineItem) {
        guard !item.isAway else { return }
        if selectedSummaryIDs.insert(item.id).inserted {
            lastSelectedSummaryID = item.id
        } else {
            selectedSummaryIDs.remove(item.id)
            if lastSelectedSummaryID == item.id {
                lastSelectedSummaryID = visibleSelectableSummaries
                    .last { selectedSummaryIDs.contains($0.id) }?
                    .id
            }
        }
        selectionMessage = nil
    }

    func canSelectRange(to item: TimelineItem) -> Bool {
        guard isSelectingSummaries,
              !item.isAway,
              let anchor = lastSelectedSummaryID,
              anchor != item.id else {
            return false
        }
        let items = visibleSelectableSummaries
        return items.contains { $0.id == anchor } && items.contains { $0.id == item.id }
    }

    func selectSummariesThrough(_ target: TimelineItem) {
        guard !target.isAway else { return }
        let items = visibleSelectableSummaries
        guard let anchor = lastSelectedSummaryID,
              let startIndex = items.firstIndex(where: { $0.id == anchor }),
              let endIndex = items.firstIndex(where: { $0.id == target.id }) else {
            selectSummary(target)
            return
        }
        let range = min(startIndex, endIndex)...max(startIndex, endIndex)
        for item in items[range] {
            selectedSummaryIDs.insert(item.id)
        }
        lastSelectedSummaryID = target.id
        selectionMessage = nil
    }

    private var visibleSelectableSummaries: [TimelineItem] {
        timelineGroups.flatMap(\.items).filter { !$0.isAway }
    }

    func copySelectedSummaries() {
        let items = selectedLeafSummaries
        guard !items.isEmpty else { return }
        let formatted = items.map { entry in
            "[\(DateFormatting.dateHourMinute(entry.timestamp))] \(entry.title)\n\(entry.summary)"
        }.joined(separator: "\n\n")
        writeToPasteboard(formatted)
        selectionMessage = "已复制 \(items.count) 条摘要"
    }

    var selectedLeafSummaries: [TimelineItem] {
        allTimelineGroups
            .flatMap(\.items)
            .flatMap { item in
                selectedSummaryIDs.contains(item.id)
                    ? item.leafItems
                    : item.leafItems.filter { selectedSummaryIDs.contains($0.id) }
            }
            .filter { !$0.isAway }
            .sorted { $0.timestamp < $1.timestamp }
    }

    func relatedSummaries(_ item: TimelineItem) -> [TimelineItem] {
        guard let task = item.taskID else { return [] }
        return allTimelineGroups
            .flatMap(\.items)
            .flatMap(\.leafItems)
            .filter { $0.id != item.id && $0.taskID == task }
            .sorted { $0.timestamp < $1.timestamp }
    }

    func correctActivities(_ action: TimelineCorrections.Action, items: [TimelineItem]? = nil) {
        let selected = items ?? selectedLeafSummaries
        guard !selected.isEmpty else { return }
        do {
            let index = MemoryIndex.load(from: root.appendingPathComponent("memories"))
            let groups = selected
                .filter { $0.isNarrative && !$0.isAway }
                .map { item -> [TimelineCorrections.Reference] in
                    var source = ActivityNarrative.Item(
                        id: item.id,
                        timestamp: item.timestamp,
                        title: item.title,
                        summary: item.summary,
                        apps: item.apps,
                        sourceMemories: item.memoryFiles.map(\.lastPathComponent)
                    )
                    source.sourceActivities = item.sourceActivities
                    return TimelineCorrections.references(source, index: index)
                }
                .filter { !$0.isEmpty }
            guard !groups.isEmpty, action == .split || groups.count >= 2 else {
                selectionMessage = "请选择至少两项独立活动。"
                return
            }
            var corrections = try TimelineCorrections.load(root: root)
            corrections.entries.append(.init(action: action, groups: groups))
            try corrections.save(root: root)
            selectedSummaryIDs.removeAll()
            selectionMessage = "已保存活动归属，可撤销。"
            refreshSlow()
        } catch {
            timelineError = "无法保存活动归属：\(error)"
        }
    }

    func undoActivityCorrection() {
        do {
            var corrections = try TimelineCorrections.load(root: root)
            guard !corrections.entries.isEmpty else { return }
            corrections.entries.removeLast()
            try corrections.save(root: root)
            selectionMessage = "已撤销上次归属修改。"
            refreshSlow()
        } catch {
            timelineError = "无法撤销活动归属：\(error)"
        }
    }

    func editTaskTitle(_ item: TimelineItem) {
        guard let task = item.taskID else { return }
        let alert = NSAlert()
        alert.messageText = "编辑任务名称"
        let field = NSTextField(string: item.taskTitle ?? item.title)
        field.frame = NSRect(x: 0, y: 0, width: 280, height: 24)
        alert.accessoryView = field
        alert.addButton(withTitle: "保存")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let title = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }
        do {
            var edits = try TimelineEdits.load(root: root)
            if edits.taskTitles == nil { edits.taskTitles = [:] }
            edits.taskTitles?[task] = title
            for member in [item] + relatedSummaries(item) {
                for anchor in TimelineEdits.taskAnchorKeys(for: member) {
                    edits.taskTitles?[anchor] = title
                }
            }
            try edits.save(root: root)
            refreshSlow()
        } catch {
            timelineError = "无法保存任务名称：\(error)"
        }
    }

    func togglePin(_ item: TimelineItem) {
        do {
            var edits = try TimelineEdits.load(root: root)
            edits.togglePin(item, mode: effectiveTimelineMode)
            try edits.save(root: root)
            timelineError = nil
            refreshSlow()
        } catch {
            timelineError = "无法保存置顶活动：\(error.localizedDescription)"
        }
    }

    func canEditSummary(_ item: TimelineItem) -> Bool {
        TimelineEdits.key(for: item, mode: effectiveTimelineMode) != nil
    }

    func editSummary(_ item: TimelineItem) {
        guard canEditSummary(item) else { return }
        editingSummary = item
        editedTitle = item.title
        editedSummary = item.summary
        editError = nil
    }

    func saveSummaryEdit(restore: Bool = false) {
        guard let item = editingSummary, canEditSummary(item) else { return }
        let title = editedTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let summary = editedSummary.trimmingCharacters(in: .whitespacesAndNewlines)
        if item.isAway {
            guard restore || !title.isEmpty else {
                editError = "请填写离开说明标题。"
                return
            }
        } else {
            guard restore || (!title.isEmpty && !summary.isEmpty) else {
                editError = "请填写标题和内容。"
                return
            }
        }
        do {
            var edits = try TimelineEdits.load(root: root)
            guard let key = TimelineEdits.key(for: item, mode: effectiveTimelineMode) else { return }
            let updated: TimelineEdits.Edit?
            if restore {
                updated = nil
            } else if item.isAway {
                updated = .init(
                    title: title,
                    summary: summary,
                    revisions: nil,
                    startedAtEpoch: item.timestamp.timeIntervalSince1970,
                    endedAtEpoch: item.endTimestamp.timeIntervalSince1970
                )
            } else {
                let revisions = Dictionary(uniqueKeysWithValues: item.memoryFiles.compactMap { file in
                    MemoryIndex.parse(fileURL: file).map { ($0.id, $0.revision) }
                })
                updated = .init(title: title, summary: summary, revisions: revisions)
            }
            try edits.set(updated, for: key, root: root)
            editingSummary = nil
            refreshSlow()
        } catch {
            editError = "无法保存摘要：\(error.localizedDescription)"
        }
    }
}
