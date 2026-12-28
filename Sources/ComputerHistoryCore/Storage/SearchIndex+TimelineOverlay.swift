import Foundation

extension SearchIndex {
    static let overlayFileNames = [
        "timeline-edits.json",
        "timeline-corrections.json",
        "timeline-deletions.json",
        "away.json",
        "summary.json",
    ]

    struct TimelineOverlayContext {
        var edits: TimelineEdits
        var corrections: TimelineCorrections
        var deletions: TimelineDeletions
        var away: AwayPeriods
        var mode: SummarySettings.TimelineMode
        var memoryIndex: MemoryIndex
    }

    static func overlayStampString(root: URL) -> String {
        overlayFileNames.map { name in
            stampString(for: root.appendingPathComponent(name)) ?? ""
        }.joined(separator: "|")
    }

    static func loadOverlayContext(root: URL) -> TimelineOverlayContext {
        let edits = (try? TimelineEdits.load(root: root)) ?? TimelineEdits()
        let corrections = (try? TimelineCorrections.load(root: root)) ?? TimelineCorrections()
        let deletions = (try? TimelineDeletions.load(root: root)) ?? TimelineDeletions()
        let away = AwayPeriods.load(root: root)
        let mode = (try? SummarySettings.load(root: root))?.timelineMode ?? .continuous
        let memoryIndex = MemoryIndex.load(from: root.appendingPathComponent("memories"))
        return TimelineOverlayContext(
            edits: edits,
            corrections: corrections,
            deletions: deletions,
            away: away,
            mode: mode,
            memoryIndex: memoryIndex
        )
    }

    static func parseMemoryDocument(
        relativePath: String,
        fileURL: URL,
        stamp: String,
        timeZone: TimeZone,
        overlay: TimelineOverlayContext?
    ) -> [DocumentRow] {
        guard let entry = MemoryIndex.parse(fileURL: fileURL) else { return [] }
        if let overlay, overlay.deletions.ids.contains("memory:\(entry.id)") {
            return []
        }
        let duration = entry.granularity == "10min" ? 600.0 : (entry.granularity == "6h" ? 21_600.0 : 0.0)
        let bodySections = entry.sections.filter {
            $0.heading != "Relevant prior context" && $0.heading != "Important non-obvious context about the user"
        }.map { "\($0.heading)\n\($0.content)" }.joined(separator: "\n")
        var title = entry.title
        var body = bodySections.isEmpty ? entry.body : bodySections
        var manualEdited = false

        if let overlay, let edit = overlay.edits.entries[entry.id], revisionsMatch(edit, entry: entry) {
            title = edit.title
            body = edit.summary.isEmpty ? body : (edit.summary + "\n" + body)
            manualEdited = true
        }
        return [DocumentRow(
            docID: "memory:\(entry.id)",
            kind: "memory",
            sourcePath: relativePath,
            startedAt: entry.startedAt.timeIntervalSince1970,
            endedAt: entry.startedAt.timeIntervalSince1970 + duration,
            localDate: DateFormatting.day(entry.startedAt, timeZone: timeZone),
            title: title,
            apps: entry.applications.joined(separator: "\n"),
            projects: entry.projects.joined(separator: "\n"),
            topics: entry.topics.joined(separator: "\n"),
            identifiers: entry.identifiers.joined(separator: "\n"),
            referencesText: entry.references.joined(separator: "\n"),
            generation: entry.generationStatus ?? "unknown",
            evidence: "derived_memory",
            body: body,
            stamp: stamp,
            taskTitle: "",
            pinned: false,
            manualEdited: manualEdited
        )]
    }

    static func parseNarrativeDocuments(
        root: URL,
        relativePath: String,
        stamp: String,
        timeZone: TimeZone,
        overlay: TimelineOverlayContext?
    ) -> [DocumentRow] {
        var narrative = ActivityNarrative.load(root: root)
        guard let overlay else {
            return narrative.items.map { item in
                DocumentRow(
                    docID: "narrative:\(item.id)",
                    kind: "narrative",
                    sourcePath: relativePath,
                    startedAt: item.timestamp.timeIntervalSince1970,
                    endedAt: item.timestamp.timeIntervalSince1970,
                    localDate: DateFormatting.day(item.timestamp, timeZone: timeZone),
                    title: item.title,
                    apps: item.apps.joined(separator: "\n"),
                    projects: "",
                    topics: "",
                    identifiers: "",
                    referencesText: "",
                    generation: "unknown",
                    evidence: "derived_narrative",
                    body: item.title + "\n" + item.summary,
                    stamp: stamp,
                    taskTitle: item.taskTitle ?? "",
                    pinned: false,
                    manualEdited: false
                )
            }
        }

        if overlay.mode == .continuous, !overlay.corrections.entries.isEmpty {
            narrative = overlay.corrections.applying(
                to: narrative,
                index: overlay.memoryIndex,
                away: overlay.away
            )
        }
        let existingIDs = Set(narrative.items.map { "narrative:" + $0.id })
            .union(narrative.items.flatMap { ($0.previousIDs ?? []).map { "narrative:" + $0 } })
        for restored in overlay.deletions.restoredItems
            where restored.isNarrative
                && !existingIDs.contains(restored.deletionID)
                && !overlay.deletions.ids.contains(restored.deletionID) {
            var item = ActivityNarrative.Item(
                id: restored.id,
                timestamp: restored.timestamp,
                title: restored.title,
                summary: restored.summary,
                apps: restored.apps,
                sourceMemories: restored.memoryFiles.map(\.lastPathComponent)
            )
            item.sourceActivities = restored.sourceActivities
            item.sourceSteps = restored.sourceSteps
            item.sourceIncidental = restored.sourceIncidental
            item.sourceRevisions = restored.sourceRevisions
            item.taskID = restored.taskID
            item.taskTitle = restored.taskTitle
            narrative.items.append(item)
        }

        let lookup = Dictionary(uniqueKeysWithValues: overlay.memoryIndex.entries.map { ($0.id, $0) })
        let pins = overlay.edits.pinEntries
        return narrative.items.compactMap { item -> DocumentRow? in
            makeNarrativeRow(
                item,
                relativePath: relativePath,
                stamp: stamp,
                timeZone: timeZone,
                overlay: overlay,
                lookup: lookup,
                pins: pins
            )
        }
    }

    private static func makeNarrativeRow(
        _ item: ActivityNarrative.Item,
        relativePath: String,
        stamp: String,
        timeZone: TimeZone,
        overlay: TimelineOverlayContext,
        lookup: [String: MemoryIndex.Entry],
        pins: [String: String]
    ) -> DocumentRow? {
        if overlay.deletions.ids.contains("narrative:" + item.id)
            || (item.previousIDs ?? []).contains(where: { overlay.deletions.ids.contains("narrative:" + $0) }) {
            return nil
        }
        let revisions = Dictionary(uniqueKeysWithValues: item.sourceMemories.compactMap { name in
            lookup[name].map { (name, $0.revision) }
        })
        let timelineItem = TrayTimelineItem(
            id: item.id,
            timestamp: item.timestamp,
            title: item.title,
            summary: item.summary,
            apps: item.apps,
            isNarrative: true,
            memoryFiles: item.sourceMemories.compactMap { lookup[$0]?.fileURL },
            coveredCount: max(1, item.sourceMemories.count),
            eventCount: nil,
            endTimestamp: item.timestamp,
            sourceActivities: item.sourceActivities,
            sourceSteps: item.sourceSteps,
            sourceIncidental: item.sourceIncidental,
            sourceRevisions: revisions.isEmpty ? item.sourceRevisions : revisions,
            taskID: item.taskID,
            taskTitle: item.taskTitle
        )
        let applied = overlay.edits.applying(to: timelineItem, mode: overlay.mode, index: overlay.memoryIndex)
        let periodKey = "\(overlay.mode.rawValue):\(timelineItem.timestamp.timeIntervalSince1970)"
        let expectedAnchor = TimelineEdits.taskAnchorKeys(for: timelineItem).first ?? timelineItem.deletionID
        let isPinned = pins[periodKey] == expectedAnchor
        let manualEdited = applied.manualEdit == true
        return DocumentRow(
            docID: "narrative:\(item.id)",
            kind: "narrative",
            sourcePath: relativePath,
            startedAt: item.timestamp.timeIntervalSince1970,
            endedAt: item.timestamp.timeIntervalSince1970,
            localDate: DateFormatting.day(item.timestamp, timeZone: timeZone),
            title: applied.title,
            apps: item.apps.joined(separator: "\n"),
            projects: "",
            topics: "",
            identifiers: "",
            referencesText: "",
            generation: manualEdited ? "manual" : "unknown",
            evidence: "derived_narrative",
            body: applied.title + "\n" + applied.summary,
            stamp: stamp,
            taskTitle: applied.taskTitle ?? "",
            pinned: isPinned,
            manualEdited: manualEdited
        )
    }

    static func parseAwayEditDocuments(
        relativePath: String,
        stamp: String,
        timeZone: TimeZone,
        overlay: TimelineOverlayContext?
    ) -> [DocumentRow] {
        guard let overlay else { return [] }
        return overlay.edits.entries.sorted(by: { $0.key < $1.key }).compactMap { key, edit -> DocumentRow? in
            guard key.hasPrefix("away:") else { return nil }
            guard let startedAt = edit.startedAtEpoch ?? TimelineEdits.awayStartEpoch(fromKey: key) else {
                return nil
            }
            let matchedEnd = overlay.away.periods.first {
                abs($0.start.timeIntervalSince1970 - startedAt) < 1
            }?.end.timeIntervalSince1970
            let endedAt = edit.endedAtEpoch ?? matchedEnd ?? startedAt
            let startDate = Date(timeIntervalSince1970: startedAt)
            let body = edit.summary.isEmpty ? edit.title : (edit.title + "\n" + edit.summary)
            return DocumentRow(
                docID: key,
                kind: "away",
                sourcePath: relativePath,
                startedAt: startedAt,
                endedAt: max(startedAt, endedAt),
                localDate: DateFormatting.day(startDate, timeZone: timeZone),
                title: edit.title,
                apps: "",
                projects: "",
                topics: "",
                identifiers: "",
                referencesText: "",
                generation: "manual",
                evidence: "user_away_note",
                body: body,
                stamp: stamp,
                taskTitle: "",
                pinned: false,
                manualEdited: true
            )
        }
    }

    private static func revisionsMatch(_ edit: TimelineEdits.Edit, entry: MemoryIndex.Entry) -> Bool {
        guard let revisions = edit.revisions else { return true }
        return revisions.allSatisfy { name, revision in
            name == entry.id && entry.revision == revision
        }
    }

    static func searchRaw(root: URL, query: Query) -> [Hit] {
        let activeKinds = query.kinds.isEmpty
            ? Set(["memory", "narrative", "daily", "weekly"])
            : query.kinds
        let files = discoverSourceFiles(root: root)
        var rows: [DocumentRow] = []
        for (relPath, info) in files.sorted(by: { $0.key < $1.key }) where relPath != "timeline-edits.json" {
            rows.append(contentsOf: parseDocuments(
                root: root,
                relativePath: relPath,
                fileURL: info.url,
                stamp: info.stamp,
                timeZone: query.timeZone,
                overlay: nil
            ))
        }
        let filteredRows = rows.filter { activeKinds.contains($0.kind) }
        return scoreAndSortRows(filteredRows, query: query)
    }
}
