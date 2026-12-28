import CryptoKit
import Foundation

/// `BehaviorRollup` 的封口段事件流式特征提取与哈希脱敏实现。
extension BehaviorRollup {
    static let second: Int64 = 1_000_000
    static let minute = 60 * second
    static let pasteGap = 5 * second
    static let clickGap = 3 * second

    static func validDate(_ date: Date) -> Bool {
        (-62_135_596_800..<253_402_300_800).contains(date.timeIntervalSince1970)
    }

    static func tick(_ date: Date) -> Int64 { Int64((date.timeIntervalSince1970 * Double(second)).rounded()) }
    static func date(_ tick: Int64) -> Date { Date(timeIntervalSince1970: Double(tick) / Double(second)) }

    static func floorDiv(_ value: Int64, by divisor: Int64) -> Int64 {
        let quotient = value / divisor
        return value % divisor < 0 ? quotient - 1 : quotient
    }

    static func timestamp(_ tick: Int64?) -> Any {
        guard let tick else { return NSNull() }
        let seconds = floorDiv(tick, by: second)
        let whole = EventStreamJSON.timestampString(from: date(seconds * second), timeZone: .gmt)
        let fraction = tick - seconds * second
        return fraction == 0 ? whole : whole.dropLast() + String(format: ".%06lldZ", fraction)
    }

    static func token(_ fields: [Any]) throws -> String {
        let json = try JSONSerialization.data(withJSONObject: fields, options: [.withoutEscapingSlashes])
        return SHA256.hash(data: json).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    struct Metadata: Decodable {
        struct Damage: Decodable { var count: Int }
        var endedAt: Date?
        var firstEventAt: Date?
        var endReason: String?
        var eventCount: Int?
        var suppressedEventCount: Int?
        var inputListeningDegraded: Bool?
        var damagedLines: Damage?
    }

    private struct Event: Decodable {
        struct App: Decodable {
            var name: String?
            var bundleIdentifier: String?
        }
        struct Window: Decodable {
            var windowID: UInt32?
        }
        struct Mouse: Decodable {
            struct Target: Decodable {
                var role: String?
                var identifier: String?
                var title: String?
                var description: String?
            }
            var target: Target?
        }
        struct Keyboard: Decodable {
            var text: String?
            var textEvidence: String?
            var textReplaces: [String]?
            var keyEquivalent: String?
            var modifiers: [String]?
        }
        var timestamp: Date
        var kind: String
        var app: App?
        var window: Window?
        var mouse: Mouse?
        var keyboard: Keyboard?
        // 仅判断字段是否存在；旧版 ActivityWatch 记录的载荷子字段可能不同。
        var activityWatch: [String: IgnoredValue]?
    }

    private struct IgnoredValue: Decodable { init(from decoder: Decoder) throws {} }

    private static func decodeEvent(_ data: Data, with decoder: JSONDecoder) -> Event? {
        guard let event = try? decoder.decode(Event.self, from: data), !event.kind.isEmpty,
              validDate(event.timestamp) else { return nil }
        return event
    }

    static func firstEventTick(in directory: URL) throws -> Int64? {
        struct Found: Error { var tick: Int64 }
        let decoder = EventStreamJSON.makeDecoder(acceptingLegacyNumericDates: true)
        return try EventArchive.withReader(at: EventArchive.eventsURL(in: directory), consumesEntireFile: false) { handle in
            do {
                try EventArchive.forEachLine(in: handle) { data, _, _ in
                    if let event = decodeEvent(data, with: decoder) { throw Found(tick: tick(event.timestamp)) }
                }
            } catch let found as Found { return found.tick }
            return nil
        }
    }

    private static let interactions: Set<EventStreamEventKind> = [
        .mouseClick, .mouseContextMenu, .mouseScroll, .mouseDrag,
        .keyboardShortcut, .keyboardSubmit, .tabletGesture,
    ]

    private struct Row {
        var at: Int64
        var line: Int
        var kind: EventStreamEventKind?
        var app: String?
        var boundary: Bool
        var activityWatch: Bool
        var evidence: TextEvidence?
        var length: Int
        var hasText: Bool
        var replaced: Bool
        var paste: Bool
        var undo: Bool
        var context: String?
        var unknownWindow: String?
        var target: String?

        init(_ event: Event, line: Int) throws {
            let kind = EventStreamEventKind(rawValue: event.kind)
            let app = [event.app?.bundleIdentifier, event.app?.name].compactMap { $0 }.first { !$0.isEmpty }
            let keyboard = event.keyboard
            let edit = kind == .keyboardTextInput ? keyboard?.text ?? "" : ""
            let key = kind == .keyboardShortcut && keyboard?.modifiers == ["command"]
                ? keyboard?.keyEquivalent?.lowercased() : nil
            at = tick(event.timestamp)
            self.line = line
            self.kind = kind
            self.app = app
            boundary = event.kind.hasPrefix("session.") || event.kind.hasPrefix("recordingControls.")
            activityWatch = !(event.activityWatch?.isEmpty ?? true)
            evidence = keyboard?.textEvidence.flatMap(TextEvidence.init(rawValue:))
            length = edit.unicodeScalars.count
            hasText = !edit.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            replaced = !(keyboard?.textReplaces?.isEmpty ?? true)
            paste = key == "v"
            undo = key == "z"
            guard let app else { return }
            let window = event.window?.windowID.flatMap { $0 > 0 ? $0 : nil }
            if paste || kind == .keyboardTextInput {
                context = try window.map { try token([app, $0]) }
                unknownWindow = try token([app, "unknown_window"])
            }
            if kind == .mouseClick, let window, let element = event.mouse?.target {
                let fields = [element.role, element.identifier, element.title, element.description]
                    .map { ($0 ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
                if !fields[0].isEmpty, fields.dropFirst().contains(where: { !$0.isEmpty }) {
                    target = try token([app, window] + fields)
                }
            }
        }
    }

    private struct Span {
        var start: Int64
        var end: Int64
        var firstLine: Int
        var lastLine: Int

        init(_ at: Int64, _ line: Int) {
            start = at
            end = at
            firstLine = line
            lastLine = line
        }

        mutating func extend(_ at: Int64, _ line: Int) {
            end = at
            lastLine = line
        }
    }

    private struct ClickRun {
        var target: String?
        var head: [Int64]
        var tail: [Int64]
        var rapid = false

        init(_ target: String?, _ at: Int64) {
            self.target = target
            head = [at]
            tail = [at]
        }
        mutating func extend(_ at: Int64) {
            if head.count < 2 { head.append(at) }
            if tail.count == 2 {
                rapid = rapid || at - tail[0] <= clickGap
                tail.removeFirst()
            }
            tail.append(at)
        }
        var json: [Any] { [target as Any? ?? NSNull(), head, tail, rapid] }
    }

    private struct Part {
        let day: String
        let start: Int64
        let reset: Bool
        var end: Int64
        var nativeMinutes: Set<Int64> = []
        var interactionMinutes: Set<Int64> = []
        var counts: [String: Int] = [:]
        var interactions: [String: Int] = [:]
        var edits: [String: Int] = [:]
        var lengths: [Int: Int] = [:]
        var apps: [(app: String, span: Span)] = []
        var blocks: [(count: Int, span: Span)] = []
        var firstClick: ClickRun?
        var lastClick: ClickRun?
        var innerClickBursts = 0
        var earlyEdits: [[Any]] = []
        var pastes: [String: Int64] = [:]

        init(day: String, at: Int64, reset: Bool) {
            self.day = day
            start = at
            end = at
            self.reset = reset
        }

        mutating func click(_ target: String?, _ at: Int64) {
            if let index = lastClick?.tail.last, lastClick?.target == target {
                if target == nil { return }
                if at - index <= clickGap {
                    lastClick?.extend(at)
                    return
                }
            }
            if firstClick == nil { firstClick = lastClick }
            else if lastClick?.rapid == true { innerClickBursts += 1 }
            lastClick = ClickRun(target, at)
        }

        mutating func add(_ row: Row, origin: Int64) {
            let at = row.at - origin
            let minuteIndex = floorDiv(row.at, by: minute) - floorDiv(origin, by: minute)
            end = at
            nativeMinutes.insert(minuteIndex)
            counts["native_rows", default: 0] += 1

            if let app = row.app {
                if let previous = apps.last, previous.app == app, at - previous.span.end <= minute {
                    apps[apps.count - 1].span.extend(at, row.line)
                } else {
                    if let previous = apps.last, previous.app != app { click(nil, at) }
                    apps.append((app, Span(at, row.line)))
                }
            }

            if row.paste {
                counts["paste_shortcuts", default: 0] += 1
                counts["paste_shortcuts_with_window", default: 0] += row.context == nil ? 0 : 1
                if let key = row.context ?? row.unknownWindow { pastes[key] = at }
            }
            if row.undo { counts["undo", default: 0] += 1 }
            if row.kind == .mouseClick {
                counts["clicks_observed", default: 0] += 1
                counts["clicks_with_matchable_target", default: 0] += row.target == nil ? 0 : 1
            }
            if row.kind == .keyboardTextInput {
                edits[row.evidence?.rawValue ?? "unknown", default: 0] += 1
                if row.evidence == .editedValue { addEdit(row, at: at) }
            }
            if let kind = row.kind, BehaviorRollup.interactions.contains(kind)
                || (kind == .keyboardTextInput && row.evidence == .editedValue && row.hasText) {
                interactions[kind.rawValue, default: 0] += 1
                interactionMinutes.insert(minuteIndex)
                if let last = blocks.last, at - last.span.end <= minute {
                    blocks[blocks.count - 1].span.extend(at, row.line)
                    blocks[blocks.count - 1].count += 1
                } else {
                    blocks.append((1, Span(at, row.line)))
                }
                click(kind == .mouseClick ? row.target : nil, at)
            }
        }

        mutating func addEdit(_ row: Row, at: Int64) {
            counts["replacements", default: 0] += row.replaced ? 1 : 0
            if let context = row.context, let previous = pastes[context], at - previous <= pasteGap {
                counts["paste_adjacent_edits", default: 0] += 1
                return
            }
            let unknownPaste = row.unknownWindow.flatMap { pastes[$0] }
            let ambiguous = row.context == nil || unknownPaste.map { at - $0 <= pasteGap } == true
            let category = "paste_window_unavailable_edits"
            if ambiguous { counts[category, default: 0] += 1 }
            else if row.length > 0 { lengths[row.length, default: 0] += 1 }
            else { counts["confirmed_edits_without_text", default: 0] += 1 }
            if let context = row.context, let unknown = row.unknownWindow, at - start <= pasteGap {
                earlyEdits.append([context, unknown, at, row.length, ambiguous ? category as Any : NSNull()])
            }
        }

        var json: [String: Any] {
            let appRuns: [[Any]] = apps.map { app, span in [app, span.start, span.end, span.firstLine, span.lastLine] }
            let activityBlocks = blocks.map { count, span in
                [span.start, span.end, Int64(count), Int64(span.firstLine), Int64(span.lastLine)]
            }
            let latePastes: [[Any]] = pastes.keys.sorted().compactMap { key in
                guard let at = pastes[key], end - at <= pasteGap else { return nil }
                return [key, at]
            }
            return [
                "day": day, "start": start, "end": end, "reset": reset,
                "native_minutes": nativeMinutes.sorted(), "interaction_minutes": interactionMinutes.sorted(),
                "counts": counts, "interactions": interactions, "edits": edits,
                "edit_lengths": lengths.sorted { $0.key < $1.key }.map { [$0.key, $0.value] },
                "apps": appRuns, "blocks": activityBlocks, "early_edits": earlyEdits, "late_pastes": latePastes,
                "click_edges": [firstClick?.json, lastClick?.json].compactMap { $0 },
                "inner_click_bursts": innerClickBursts,
            ]
        }
    }

    struct SegmentFeature {
        var json: [String: Any]
        var days: Set<String>
        var firstBadLine: Int?
        var damage: Int
    }

    func feature(directory: URL, origin: Int64, metadata: Metadata, endedAt: Date,
                 away: [AwayInterval]) throws -> SegmentFeature {
        var rows: [Row] = []
        var badLines: [Int] = []
        let decoder = EventStreamJSON.makeDecoder(acceptingLegacyNumericDates: true)
        try EventArchive.withReader(at: EventArchive.eventsURL(in: directory)) { handle in
            try EventArchive.forEachLine(in: handle) { data, line, _ in
                if data.allSatisfy({ [9, 10, 13, 32].contains($0) }) { return }
                guard let event = Self.decodeEvent(data, with: decoder) else {
                    badLines.append(line)
                    return
                }
                rows.append(try Row(event, line: line))
            }
        }
        let order = metadata.firstEventAt.map(Self.tick) ?? rows.first?.at ?? origin
        rows.sort { ($0.at, $0.line) < ($1.at, $1.line) }

        let missingRows = max(0, max(0, metadata.eventCount ?? 0) - rows.count - badLines.count)
        let (damage, overflow) = max(metadata.damagedLines?.count ?? 0, badLines.count).addingReportingOverflow(missingRows)
        guard !overflow else { throw CocoaError(.fileReadCorruptFile) }
        let degraded = metadata.inputListeningDegraded == true
        let health = metadata.inputListeningDegraded.map { $0 ? "degraded" : "healthy" } ?? "unknown"
        let ending = !(metadata.endReason?.isEmpty ?? true)
        var awayIndex = Self.partitionIndex(away) { $0.end <= (rows.first?.at ?? origin) }
        var skipped: [String: [String: Int]] = [:]
        var parts: [Part] = []
        var previous: Row?
        var boundary = false
        var startsWithBoundary = false
        var endsWithBoundary = ending

        for row in rows {
            let day = dayLabel(Self.date(row.at))
            if skipped[day] == nil { skipped[day] = [:] }
            if row.activityWatch {
                skipped[day, default: [:]]["activitywatch_rows_skipped", default: 0] += 1
                continue
            }
            if row.boundary {
                startsWithBoundary = startsWithBoundary || previous == nil
                endsWithBoundary = true
                boundary = true
                continue
            }
            while awayIndex < away.count, away[awayIndex].end <= row.at { awayIndex += 1 }
            if awayIndex < away.count, away[awayIndex].start <= row.at {
                skipped[day, default: [:]]["rows_inside_away_skipped", default: 0] += 1
                boundary = true
                continue
            }
            if row.app == "com.apple.loginwindow" {
                skipped[day, default: [:]]["login_window_rows_skipped", default: 0] += 1
                boundary = true
                continue
            }
            let reset = boundary || previous.map {
                (awayIndex > 0 && away[awayIndex - 1].end > $0.at)
                    || damage > badLines.count
                    || Self.hasDamage(badLines, between: $0.line, and: row.line)
            } == true
            if parts.last?.day != day || reset {
                parts.append(Part(day: day, at: row.at - origin, reset: reset))
            }
            parts[parts.count - 1].add(row, origin: origin)
            previous = row
            boundary = false
            endsWithBoundary = ending
        }

        let covered = dayStarts(from: origin, through: max(origin, Self.tick(endedAt) - 1))
        let days = Set(covered.map(dayLabel)).union(skipped.keys)
        let firstApp = parts.lazy.compactMap { $0.apps.first?.app }.first
        let lastApp = parts.reversed().lazy.compactMap { $0.apps.last?.app }.first
        let firstInteraction = parts.lazy.compactMap { $0.blocks.first?.span.start }.first
        let lastInteraction = parts.reversed().lazy.compactMap { $0.blocks.last?.span.end }.first

        let json: [String: Any] = [
            "segment_id": directory.lastPathComponent, "origin": origin, "order": order,
            "days": days.sorted(), "status": "sealed", "input_health": health, "damaged_lines": damage,
            "suppressed_events": max(0, metadata.suppressedEventCount ?? 0), "skipped_rows": skipped,
            "first_event_at": Self.timestamp(rows.first?.at), "last_event_at": Self.timestamp(rows.last?.at),
            "first_app": firstApp as Any? ?? NSNull(), "last_app": lastApp as Any? ?? NSNull(),
            "first_interaction_at": Self.timestamp(firstInteraction.map { origin + $0 }),
            "last_interaction_at": Self.timestamp(lastInteraction.map { origin + $0 }),
            "starts_with_session_boundary": startsWithBoundary, "ends_with_session_boundary": endsWithBoundary,
            "break_before": damage > 0 || degraded || parts.first?.reset == true,
            "break_after": endsWithBoundary || damage > 0 || degraded || boundary || parts.isEmpty,
            "parts": parts.map(\.json),
        ]
        return SegmentFeature(json: json, days: days, firstBadLine: badLines.first, damage: damage)
    }

    private static func hasDamage(_ lines: [Int], between first: Int, and last: Int) -> Bool {
        let (left, right) = (min(first, last), max(first, last))
        let index = partitionIndex(lines) { $0 <= left }
        return index < lines.count && lines[index] < right
    }

    private static func partitionIndex<T>(_ sorted: [T], while precedes: (T) -> Bool) -> Int {
        var low = 0
        var high = sorted.count
        while low < high {
            let mid = (low + high) / 2
            if precedes(sorted[mid]) { low = mid + 1 }
            else { high = mid }
        }
        return low
    }

    static func mergeAway(_ periods: [AwayInterval]) -> [AwayInterval] {
        var union: [AwayInterval] = []
        for period in periods.sorted(by: { $0.start < $1.start }) {
            if let last = union.last, period.start <= last.end {
                union[union.count - 1].end = max(last.end, period.end)
            } else { union.append(period) }
        }
        return union
    }
}
