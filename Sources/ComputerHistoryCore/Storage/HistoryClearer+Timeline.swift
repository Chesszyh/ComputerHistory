import Foundation

extension HistoryClearer {
    static func clearOverlays(
        root: URL, scope: HistoryClearScope, interval: (start: Date, end: Date),
        sources: inout Set<String>, days: inout Set<String>, timeZone: TimeZone
    ) throws {
        var trash = try TimelineDeletions.load(root: root)
        let original = trash
        let range = interval.start...interval.end
        func affected(_ item: TrayTimelineItem) -> Bool {
            if sources.contains(item.id) || item.memoryFiles.contains(where: { sources.contains($0.lastPathComponent) })
                || item.sourceActivities?.keys.contains(where: sources.contains) == true { return true }
            guard item.timestamp <= interval.end && item.endTimestamp >= interval.start else { return false }
            if case .applicationSession(let app, _, _) = scope { return item.apps.contains(app) }
            return true
        }
        for item in trash.records.map(\.item) + trash.restoredItems where item.leafItems.contains(where: affected) {
            sources.insert(item.id)
            sources.insert(item.deletionID)
            if let task = item.taskID { sources.insert(task) }
            days.insert(DateFormatting.day(item.timestamp, timeZone: timeZone))
        }
        func matches(_ key: String) -> Bool {
            if sources.contains(key) { return true }
            for prefix in ["memory:", "narrative:", "activity:", "task-source:"] where key.hasPrefix(prefix) {
                let name = key.dropFirst(prefix.count).prefix { $0 != "#" }
                return sources.contains(String(name))
            }
            if case .applicationSession = scope { return false }
            if let epoch = TimelineEdits.awayStartEpoch(fromKey: key) {
                return range.contains(Date(timeIntervalSince1970: epoch))
            }
            return false
        }
        trash.records.removeAll { matches($0.id) }
        trash.restoredItems.removeAll { matches($0.deletionID) }
        trash.ids = trash.ids.filter { !matches($0) }
        trash.purgedIDs = trash.purgedIDs.filter { !matches($0) }
        if trash != original { try trash.save(root: root) }

        var edits = try TimelineEdits.load(root: root)
        let previous = edits
        edits.removeSources(matches)
        if edits != previous { try edits.save(root: root) }

        var corrections = try TimelineCorrections.load(root: root)
        let count = corrections.entries.count
        corrections.entries.removeAll { correction in
            correction.groups.contains { group in group.contains { matches($0.memory) } }
        }
        if corrections.entries.count != count { try corrections.save(root: root) }
    }
}
