import Foundation

/// 生成前端叙述条目：把十分钟记忆汇总成便于扫读的活动索引。
///
/// 与 `MemoryGenerator` 的分工：那个产出可追溯的记忆文件（含事件路径、完整分节），
/// 本类型产出面向快速回忆的条目（标题 + 一两句 + 时刻 + 应用）。
/// 两者都写盘，托盘优先展示叙述条目，缺失时回退到记忆标题。
public struct NarrativeGenerator: Sendable {

    /// 一次生成的结果。
    ///
    /// `newItems` 与 `totalItems` 分开：增量模式下两者差异很大，
    /// 混用会让「本次归纳了几条」的汇报变成「缓存里一共有几条」。
    public struct Outcome: Sendable {
        public var day: String
        /// 本次新增或重写的条目数。
        public var newItems: Int
        /// 该日在缓存中的条目总数。
        public var totalItems: Int
        public var usedModel: Bool
        public var usage: DeepSeekClient.Usage?
    }

    public enum GenerateError: Error, CustomStringConvertible {
        case noSourceMemories
        case modelFailed(String)
        case sourceMemoriesFailed([String])

        public var description: String {
            switch self {
            case .noSourceMemories:
                return "没有可用于归纳的记忆文件"
            case .modelFailed(let detail):
                return "模型调用失败：\(detail)"
            case .sourceMemoriesFailed(let names):
                return "活动归纳跳过了 \(names.count) 份生成失败的来源记忆（\(names.joined(separator: "、"))）。"
            }
        }
    }

    public let rootDirectory: URL
    public let memoriesDirectory: URL
    public let client: DeepSeekClient?
    public let recordingDirectory: URL

    public init(rootDirectory: URL, client: DeepSeekClient?, recordingDirectory: URL? = nil) {
        self.rootDirectory = rootDirectory
        self.memoriesDirectory = rootDirectory.appendingPathComponent("memories")
        self.client = client
        self.recordingDirectory = recordingDirectory ?? rootDirectory
    }

    // MARK: - 按日增量与全量生成

    /// 为指定日期（本地时区的 `yyyy-MM-dd`）生成叙述条目。
    ///
    /// 只归纳该日的十分钟记忆；六小时记忆是更粗的层次，不参与——否则同一段活动
    /// 会被写两遍。
    public func generate(day: String, overwrite: Bool = false) throws -> Outcome {
        try generateDay(day, overwrite: overwrite, index: MemoryIndex.load(from: memoriesDirectory))
    }

    private struct DayPreparation {
        let sources: [MemoryIndex.Entry]
        let pending: [MemoryIndex.Entry]
        let failedNames: [String]
        let failedSources: Set<String>
        let revisions: [String: String]
        var narrative: ActivityNarrative
    }

    private func generateDay(_ day: String, overwrite: Bool, index: MemoryIndex) throws -> Outcome {
        let settings = try SummarySettings.load(root: rootDirectory)
        let mode = settings.timelineMode
        let away = AwayPeriods.load(root: rootDirectory)
        let corrections = try TimelineCorrections.load(root: rootDirectory)

        guard var prepared = try prepareDaySources(
            day: day,
            overwrite: overwrite,
            index: index,
            away: away,
            corrections: corrections
        ) else {
            let current = corrections.applying(
                to: ActivityNarrative.load(root: rootDirectory),
                index: index,
                away: away
            )
            return Outcome(
                day: day,
                newItems: 0,
                totalItems: Self.countItems(current, on: day),
                usedModel: false,
                usage: nil
            )
        }

        guard let client else {
            return try saveOfflineFallback(
                day: day,
                mode: mode,
                away: away,
                prepared: &prepared
            )
        }

        let prompt = settings[.narrative] + "\n" + SummarySettings.readingEvidence
        let deletedIDs = try TimelineDeletions.load(root: rootDirectory).ids
        let sourceTimes = Dictionary(uniqueKeysWithValues: prepared.sources.map { ($0.id, $0.startedAt) })
        let positions = Dictionary(
            uniqueKeysWithValues: prepared.sources.enumerated().map { ($0.element.id, $0.offset) }
        )
        var added = 0
        var totalUsage: DeepSeekClient.Usage?
        var usedModel = false

        // 小批次逐次保存，长日历史不会超出远端小模型的上下文，失败也不重付已保存批次。
        var offset = 0
        while offset < prepared.pending.count {
            let currentEntry = prepared.pending[offset]
            if currentEntry.noClearActivity || currentEntry.inputListeningDegraded {
                try recordPassiveItem(
                    entry: currentEntry,
                    mode: mode,
                    away: away,
                    overwrite: overwrite,
                    prepared: &prepared
                )
                added += 1
                offset += 1
                continue
            }
            let batchResult = try processActiveBatch(
                day: day,
                offset: offset,
                mode: mode,
                prompt: prompt,
                overwrite: overwrite,
                index: index,
                away: away,
                corrections: corrections,
                positions: positions,
                sourceTimes: sourceTimes,
                deletedIDs: deletedIDs,
                client: client,
                prepared: &prepared
            )
            usedModel = true
            added += batchResult.added
            Self.mergeUsage(batchResult.usage, into: &totalUsage)
            offset = batchResult.nextOffset
        }

        if overwrite {
            try prepared.narrative.save(root: rootDirectory)
            try? FileManager.default.removeItem(at: rootDirectory.appendingPathComponent("narrative-work/" + day))
        }
        if !prepared.failedNames.isEmpty {
            throw GenerateError.sourceMemoriesFailed(prepared.failedNames)
        }
        return Outcome(
            day: day,
            newItems: added,
            totalItems: Self.countItems(prepared.narrative, on: day),
            usedModel: usedModel,
            usage: totalUsage
        )
    }

    private func processActiveBatch(
        day: String,
        offset: Int,
        mode: SummarySettings.TimelineMode,
        prompt: String,
        overwrite: Bool,
        index: MemoryIndex,
        away: AwayPeriods,
        corrections: TimelineCorrections,
        positions: [String: Int],
        sourceTimes: [String: Date],
        deletedIDs: Set<String>,
        client: DeepSeekClient,
        prepared: inout DayPreparation
    ) throws -> (added: Int, usage: DeepSeekClient.Usage?, nextOffset: Int) {
        let end = Self.nextBatchEnd(
            from: offset,
            pending: prepared.pending,
            mode: mode,
            away: away,
            positions: positions
        )
        let batch = Array(prepared.pending[offset..<end])
        let batchNames = Set(batch.map(\.id))
        let firstPosition = positions[batch[0].id] ?? 0
        let priorItems = Self.selectContinuationItems(
            narrativeItems: prepared.narrative.items,
            sources: prepared.sources,
            batch: batch,
            batchNames: batchNames,
            firstPosition: firstPosition,
            mode: mode,
            away: away,
            positions: positions,
            revisions: prepared.revisions,
            sourceTimes: sourceTimes,
            failedSources: prepared.failedSources,
            deletedIDs: deletedIDs,
            usesFullInput: client.usesFullInput
        )
        let (batchItems, batchUsage) = try summarizeBatch(
            day: day,
            batch: batch,
            batchNames: batchNames,
            firstPosition: firstPosition,
            sources: prepared.sources,
            positions: positions,
            narrative: prepared.narrative,
            priorItems: priorItems,
            mode: mode,
            prompt: prompt,
            overwrite: overwrite,
            client: client
        )
        try applyBatchItems(
            batchItems,
            day: day,
            firstBatchID: batch[0].id,
            mode: mode,
            overwrite: overwrite,
            index: index,
            away: away,
            corrections: corrections,
            prepared: &prepared
        )
        return (batchItems.count, batchUsage, end)
    }

    // MARK: - 批次准备与续接筛选

    private func prepareDaySources(
        day: String,
        overwrite: Bool,
        index: MemoryIndex,
        away: AwayPeriods,
        corrections: TimelineCorrections
    ) throws -> DayPreparation? {
        let sources: [MemoryIndex.Entry] = index.entries
            .filter { $0.granularity == "10min" && $0.dayLabel() == day }
            .map { entry in
                var adjusted = entry
                adjusted.startedAt = away.activityStart(for: entry)
                return adjusted
            }
            .sorted { $0.startedAt == $1.startedAt ? $0.id < $1.id : $0.startedAt < $1.startedAt }
        guard !sources.isEmpty else { throw GenerateError.noSourceMemories }

        var narrative = corrections.applying(
            to: ActivityNarrative.load(root: rootDirectory),
            index: index,
            away: away
        )
        let revisions = Dictionary(uniqueKeysWithValues: sources.map { ($0.id, $0.revision) })
        let failedSources = Set(sources.filter(\.generationFailed).map(\.id))
        let currentItems = narrative.items.filter { item in
            !item.sourceMemories.isEmpty && item.sourceMemories.allSatisfy { name in
                guard let revision = revisions[name] else { return false }
                return item.sourceRevisions?[name] == revision && !failedSources.contains(name)
            }
        }
        let covered = Set(currentItems.flatMap(\.sourceMemories))
        var pending = sources
        if !overwrite {
            pending = sources.filter { !covered.contains($0.fileURL.lastPathComponent) }
            if pending.isEmpty { return nil }
        }

        // 重算某个已合并条目的局部来源时，必须一并纳入其同组其余来源，避免丢失未重算片段。
        var pendingNames = Set(pending.map(\.id))
        var expanded = true
        while expanded {
            let before = pendingNames
            for item in narrative.items where !pendingNames.isDisjoint(with: item.sourceMemories) {
                pendingNames.formUnion(item.sourceMemories.filter { revisions[$0] != nil })
            }
            expanded = pendingNames != before
        }
        pending = sources.filter { pendingNames.contains($0.id) }

        let failedNames = pending.filter(\.generationFailed).map(\.id)
        pending.removeAll(where: \.generationFailed)
        pendingNames = Set(pending.map(\.id))
        if pending.isEmpty, !failedNames.isEmpty {
            throw GenerateError.sourceMemoriesFailed(failedNames)
        }

        narrative.items = try Self.splitMergedPlaceholders(
            items: narrative.items,
            sources: sources,
            pendingNames: pendingNames,
            away: away
        )
        return DayPreparation(
            sources: sources,
            pending: pending,
            failedNames: failedNames,
            failedSources: failedSources,
            revisions: revisions,
            narrative: narrative
        )
    }

    private static func splitMergedPlaceholders(
        items: [ActivityNarrative.Item],
        sources: [MemoryIndex.Entry],
        pendingNames: Set<String>,
        away: AwayPeriods
    ) throws -> [ActivityNarrative.Item] {
        // 逐批替换已合并条目时，将尚未轮到的来源先拆为独立占位条目保留。
        var expanded = try items.flatMap { item -> [ActivityNarrative.Item] in
            guard !pendingNames.isDisjoint(with: item.sourceMemories) else { return [item] }
            let entries = sources.filter { item.sourceMemories.contains($0.id) }
            guard entries.count == item.sourceMemories.count else {
                throw GenerateError.modelFailed("旧活动的来源记忆不完整，已保留原总结。")
            }
            return entries.flatMap { entry -> [ActivityNarrative.Item] in
                guard let numbers = item.sourceActivities?[entry.id] else {
                    return [ActivityNarrative.sourceItem([entry], away: away, previous: item)]
                }
                return ActivityFragment.fragments(in: entry)
                    .filter { numbers.contains($0.number) }
                    .map { fragment in
                        var placeholder = ActivityNarrative.sourceItem([entry], away: away, previous: item)
                        placeholder.taskID = item.taskID
                        placeholder.taskTitle = item.taskTitle
                        placeholder.id = Self.itemID(for: [entry.id + ":\(fragment.number)"])
                        placeholder.sourceActivities = [entry.id: [fragment.number]]
                        if item.sourceSteps?[entry.id]?.contains(fragment.number) == true {
                            placeholder.sourceSteps = [entry.id: [fragment.number]]
                        }
                        if item.sourceIncidental?[entry.id]?.contains(fragment.number) == true {
                            placeholder.sourceIncidental = [entry.id: [fragment.number]]
                        }
                        placeholder.summary = ActivityExport.formatted(fragment.text, format: "txt")
                        return placeholder
                    }
            }
        }
        // 旧版整份来源条目在任务拆分后可能共享同一记忆文件，此处去重占位条目。
        var placeholders = Set<String>()
        expanded.removeAll { item in
            pendingNames.isSuperset(of: item.sourceMemories) && !placeholders.insert(item.id).inserted
        }
        return expanded
    }

    private func saveOfflineFallback(
        day: String,
        mode: SummarySettings.TimelineMode,
        away: AwayPeriods,
        prepared: inout DayPreparation
    ) throws -> Outcome {
        let fallback = prepared.pending.map { entry in
            var item = ActivityNarrative.sourceItem([entry], away: away)
            item.generationMode = mode
            return item
        }
        Self.replace(fallback, revisions: prepared.revisions, in: &prepared.narrative)
        prepared.narrative.items.sort { $0.timestamp > $1.timestamp }
        prepared.narrative.generatedAt = Date()
        try prepared.narrative.save(root: rootDirectory)
        if !prepared.failedNames.isEmpty {
            throw GenerateError.sourceMemoriesFailed(prepared.failedNames)
        }
        return Outcome(
            day: day,
            newItems: fallback.count,
            totalItems: Self.countItems(prepared.narrative, on: day),
            usedModel: false,
            usage: nil
        )
    }

    private static func nextBatchEnd(
        from offset: Int,
        pending: [MemoryIndex.Entry],
        mode: SummarySettings.TimelineMode,
        away: AwayPeriods,
        positions: [String: Int]
    ) -> Int {
        let session = away.sessionStart(at: pending[offset].startedAt)
        var end = offset + 1
        guard mode == .continuous else { return end }
        while end < min(offset + 4, pending.count),
              !pending[end].noClearActivity,
              !pending[end].inputListeningDegraded,
              away.sessionStart(at: pending[end].startedAt) == session,
              positions[pending[end].id] == positions[pending[end - 1].id].map({ $0 + 1 }),
              !hasCollectionBoundary(pending[end - 1], pending[end]) {
            end += 1
        }
        return end
    }

    private static func selectContinuationItems(
        narrativeItems: [ActivityNarrative.Item],
        sources: [MemoryIndex.Entry],
        batch: [MemoryIndex.Entry],
        batchNames: Set<String>,
        firstPosition: Int,
        mode: SummarySettings.TimelineMode,
        away: AwayPeriods,
        positions: [String: Int],
        revisions: [String: String],
        sourceTimes: [String: Date],
        failedSources: Set<String>,
        deletedIDs: Set<String>,
        usesFullInput: Bool
    ) -> [ActivityNarrative.Item] {
        let session = away.sessionStart(at: batch[0].startedAt)
        let continuationCandidates = continuationItems(narrativeItems, positions: positions, before: firstPosition)
        let candidates = continuationCandidates.filter { item in
            guard mode == .continuous,
                  firstPosition > 0,
                  !hasCollectionBoundary(sources[firstPosition - 1], batch[0]),
                  !item.isIncidentalOnly,
                  (item.generationMode ?? .continuous) == .continuous,
                  item.sourceMemories.contains(sources[firstPosition - 1].id) else {
                return false
            }
            let allIDs = [item.id] + (item.previousIDs ?? [])
            guard !item.sourceMemories.isEmpty,
                  batchNames.isDisjoint(with: item.sourceMemories),
                  !allIDs.contains(where: { deletedIDs.contains("narrative:" + $0) }) else {
                return false
            }
            let owned = item.sourceMemories.compactMap { positions[$0] }.sorted()
            guard let first = owned.first,
                  let last = owned.last,
                  last == firstPosition - 1,
                  owned == Array(first...last) else {
                return false
            }
            let precedingID = sources[firstPosition - 1].id
            let maxFragmentNumber = ActivityFragment.fragments(in: sources[firstPosition - 1]).last?.number
            guard let ownedActivities = item.sourceActivities,
                  let lastActivities = ownedActivities[precedingID],
                  lastActivities.max() == maxFragmentNumber else {
                return false
            }
            let material = sources.filter { item.sourceMemories.contains($0.id) }.flatMap { entry in
                ActivityFragment.fragments(in: entry).filter { fragment in
                    ownedActivities[entry.id]?.contains(fragment.number) == true
                        && item.sourceIncidental?[entry.id]?.contains(fragment.number) != true
                }
            }
            let charCount = material.reduce(0) { $0 + $1.text.count }
            guard usesFullInput || charCount <= 12000 else { return false }
            return item.sourceMemories.allSatisfy { name in
                guard let revision = revisions[name], let time = sourceTimes[name] else { return false }
                return !failedSources.contains(name)
                    && item.sourceRevisions?[name] == revision
                    && time <= batch[0].startedAt
                    && away.sessionStart(at: time) == session
            }
        }
        return candidates.count == 1 ? candidates : []
    }

    private func summarizeBatch(
        day: String,
        batch: [MemoryIndex.Entry],
        batchNames: Set<String>,
        firstPosition: Int,
        sources: [MemoryIndex.Entry],
        positions: [String: Int],
        narrative: ActivityNarrative,
        priorItems: [ActivityNarrative.Item],
        mode: SummarySettings.TimelineMode,
        prompt: String,
        overwrite: Bool,
        client: DeepSeekClient
    ) throws -> ([ActivityNarrative.Item], DeepSeekClient.Usage?) {
        if mode == .continuous {
            var seenTasks = Set<String>()
            let tasks = narrative.items
                .filter { item in
                    !item.sourceMemories.isEmpty && item.sourceMemories.allSatisfy { name in
                        guard let position = positions[name], position < firstPosition else { return false }
                        let source = sources[position]
                        return !source.generationFailed && !source.noClearActivity && !source.inputListeningDegraded
                    }
                }
                .sorted { $0.timestamp > $1.timestamp }
                .filter { seenTasks.insert($0.taskID ?? $0.id).inserted }
                .prefix(8)
            let history = sources.filter { !$0.generationFailed && !batchNames.contains($0.id) }
            return try groupedItems(
                day: day,
                sources: batch,
                history: history,
                prior: priorItems,
                tasks: Array(tasks),
                writingPrompt: prompt,
                client: client,
                reuseSummaries: !overwrite
            )
        }

        let userMaterial = Self.userPrompt(
            day: day,
            sources: batch,
            priorItems: priorItems,
            mode: mode,
            historySources: sources.filter { !$0.generationFailed }
        )
        let completion = try client.complete(
            system: prompt,
            user: userMaterial,
            recordingAt: recordingDirectory,
            task: "narrative",
            sources: priorItems.flatMap(\.sourceMemories) + batch.map(\.id)
        )
        let text = completion.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, completion.finishReason != "length" else {
            let reason = completion.finishReason == "length" ? "输出达到长度上限" : "模型返回空内容"
            throw GenerateError.modelFailed(reason)
        }
        let items = Self.parseItems(text, sources: batch, claimed: batch, priorItems: priorItems, mode: mode)
        guard !items.isEmpty else {
            throw GenerateError.modelFailed(
                "活动编号或任务归属无效；请逐项认领来源，用 + 标记同一任务的步骤，或恢复活动整理的默认提示词。"
            )
        }
        return (items, completion.usage)
    }

    private static func mergeUsage(_ delta: DeepSeekClient.Usage?, into total: inout DeepSeekClient.Usage?) {
        guard let delta else { return }
        guard var current = total else {
            total = delta
            return
        }
        current.promptTokens += delta.promptTokens
        current.completionTokens += delta.completionTokens
        current.totalTokens += delta.totalTokens
        current.reasoningTokens += delta.reasoningTokens
        total = current
    }

    private static func replace(
        _ items: [ActivityNarrative.Item],
        revisions: [String: String],
        in narrative: inout ActivityNarrative
    ) {
        func overlaps(_ left: ActivityNarrative.Item, _ right: ActivityNarrative.Item) -> Bool {
            left.sourceMemories.contains { name in
                guard right.sourceMemories.contains(name) else { return false }
                guard let a = left.sourceActivities?[name], let b = right.sourceActivities?[name] else {
                    return true
                }
                return !Set(a).isDisjoint(with: b)
            }
        }
        let names = Set(items.flatMap(\.sourceMemories))
        let previous = narrative.items.filter { !names.isDisjoint(with: $0.sourceMemories) }
        let updated = items.map { item in
            var item = item
            let related = previous.filter { overlaps(item, $0) }
            if let same = related.first(where: {
                Set($0.sourceMemories) == Set(item.sourceMemories) && $0.sourceActivities == item.sourceActivities
            }) {
                item.id = same.id
            }
            let aliases = related.flatMap { [$0.id] + ($0.previousIDs ?? []) }.filter { $0 != item.id }
            item.previousIDs = aliases.isEmpty ? nil : Array(Set(aliases)).sorted()
            item.sourceRevisions = Dictionary(uniqueKeysWithValues: item.sourceMemories.compactMap { name in
                revisions[name].map { (name, $0) }
            })
            return item
        }
        narrative.items.removeAll { previous in items.contains { overlaps(previous, $0) } }
        narrative.items.append(contentsOf: updated)
    }

    /// 短暂插曲保持独立展示，仅当后续来源实际恢复前序主任务时才合并候选上下文。
    private static func continuationItems(
        _ items: [ActivityNarrative.Item],
        positions: [String: Int],
        before firstPosition: Int
    ) -> [ActivityNarrative.Item] {
        func end(_ item: ActivityNarrative.Item) -> (Int, Int) {
            let last = item.sourceMemories
                .compactMap { name -> (Int, String)? in positions[name].map { ($0, name) } }
                .max { $0.0 < $1.0 }
            return (last?.0 ?? -1, last.flatMap { item.sourceActivities?[$0.1]?.max() } ?? 0)
        }
        let prior = items
            .filter { item in
                !item.sourceMemories.isEmpty
                    && item.sourceMemories.allSatisfy { positions[$0].map { $0 < firstPosition } == true }
            }
            .sorted { end($0) < end($1) }
        guard let index = prior.lastIndex(where: { !$0.isIncidentalOnly }),
              index + 1 < prior.count,
              prior[index].sourceActivities != nil else {
            return items
        }
        var candidate = prior[index]
        for aside in prior[(index + 1)...] {
            for (name, numbers) in aside.sourceActivities ?? [:] {
                candidate.sourceActivities?[name, default: []].append(contentsOf: numbers)
                if !candidate.sourceMemories.contains(name) {
                    candidate.sourceMemories.append(name)
                }
            }
            for (name, numbers) in aside.sourceIncidental ?? [:] {
                if candidate.sourceIncidental == nil { candidate.sourceIncidental = [:] }
                candidate.sourceIncidental?[name, default: []].append(contentsOf: numbers)
            }
            for (name, revision) in aside.sourceRevisions ?? [:] {
                if candidate.sourceRevisions == nil { candidate.sourceRevisions = [:] }
                candidate.sourceRevisions?[name] = revision
            }
            candidate.apps = Array(Set(candidate.apps + aside.apps)).sorted()
            let mergedAliases = (candidate.previousIDs ?? []) + [aside.id] + (aside.previousIDs ?? [])
            candidate.previousIDs = Array(Set(mergedAliases)).sorted()
        }
        candidate.sourceMemories.sort { (positions[$0] ?? 0) < (positions[$1] ?? 0) }
        return items.filter { $0.id != candidate.id } + [candidate]
    }

    // MARK: - 跨日期批量调度

    /// 为所有有十分钟记忆、但尚无叙述条目的日期补写。
    public func generateMissing(limit: Int? = nil, overwrite: Bool = false) throws -> [Outcome] {
        let index = MemoryIndex.load(from: memoriesDirectory)
        let days = Set(
            index.entries
                .filter { $0.granularity == "10min" }
                .map { $0.dayLabel() }
        ).sorted()
        return try generateDays(days, index: index, limit: limit, overwrite: overwrite)
    }

    public func generateRecent(now: Date = Date(), limit: Int? = nil, overwrite: Bool = false) throws -> [Outcome] {
        let calendar = Calendar.current
        let yesterday = calendar.date(byAdding: .day, value: -1, to: now) ?? now
        let days = [ReportPeriod.day(now), ReportPeriod.day(yesterday)]
        let index = MemoryIndex.load(from: memoriesDirectory)
        return try generateDays(days, index: index, limit: limit, overwrite: overwrite)
    }

    private func generateDays(_ days: [String], index: MemoryIndex, limit: Int?, overwrite: Bool) throws -> [Outcome] {
        var outcomes: [Outcome] = []
        var failure: Error?
        for day in days {
            if let limit, outcomes.count >= limit { break }
            do {
                let outcome = try generateDay(day, overwrite: overwrite, index: index)
                // 无新增的日期不计入结果——否则「处理了几天」会被误读为「生成了几条」。
                if outcome.newItems > 0 { outcomes.append(outcome) }
            } catch GenerateError.noSourceMemories {
                continue
            } catch {
                failure = error
                CollectorDiagnostics.warn("\(day) 叙述生成失败：\(error)")
            }
        }
        if let failure { throw failure }
        return outcomes
    }

    static func hasCollectionBoundary(_ previous: MemoryIndex.Entry, _ next: MemoryIndex.Entry) -> Bool {
        if previous.endReason != nil { return true }
        guard let end = previous.endedAt else { return false }
        return (next.firstEventAt ?? next.startedAt).timeIntervalSince(end) >= 60
    }

    /// 某日在缓存中的条目数。
    static func countItems(_ narrative: ActivityNarrative, on day: String) -> Int {
        narrative.items.filter { DateFormatting.day($0.timestamp) == day }.count
    }

    static func itemID(for sourceMemories: [String]) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for name in sourceMemories.sorted() {
            for byte in name.utf8 {
                hash ^= UInt64(byte)
                hash = hash &* 0x0000_0100_0000_01b3
            }
        }
        return String(format: "%016llx", hash)
    }

    private func recordPassiveItem(
        entry: MemoryIndex.Entry,
        mode: SummarySettings.TimelineMode,
        away: AwayPeriods,
        overwrite: Bool,
        prepared: inout DayPreparation
    ) throws {
        var item = ActivityNarrative.sourceItem([entry], away: away)
        item.generationMode = mode
        Self.replace([item], revisions: prepared.revisions, in: &prepared.narrative)
        prepared.narrative.items.sort { $0.timestamp > $1.timestamp }
        prepared.narrative.generatedAt = Date()
        if !overwrite { try prepared.narrative.save(root: rootDirectory) }
    }

    private func applyBatchItems(
        _ batchItems: [ActivityNarrative.Item],
        day: String,
        firstBatchID: String,
        mode: SummarySettings.TimelineMode,
        overwrite: Bool,
        index: MemoryIndex,
        away: AwayPeriods,
        corrections: TimelineCorrections,
        prepared: inout DayPreparation
    ) throws {
        var items = batchItems
        let linkedTasks = Set(items.compactMap(\.taskID))
        for idx in prepared.narrative.items.indices
            where prepared.narrative.items[idx].taskID == nil
                && linkedTasks.contains(prepared.narrative.items[idx].id) {
            prepared.narrative.items[idx].taskID = prepared.narrative.items[idx].id
            prepared.narrative.items[idx].taskTitle = prepared.narrative.items[idx].title
        }
        for idx in items.indices { items[idx].generationMode = mode }
        Self.replace(items, revisions: prepared.revisions, in: &prepared.narrative)
        prepared.narrative = corrections.applying(to: prepared.narrative, index: index, away: away)
        prepared.narrative.items.sort { $0.timestamp > $1.timestamp }
        prepared.narrative.generatedAt = Date()
        if !overwrite { try prepared.narrative.save(root: rootDirectory) }
        if mode == .continuous, !overwrite {
            let workURL = ActivityGroupingWork.file(root: rootDirectory, day: day, batch: firstBatchID)
            try? FileManager.default.removeItem(at: workURL)
        }
    }
}
