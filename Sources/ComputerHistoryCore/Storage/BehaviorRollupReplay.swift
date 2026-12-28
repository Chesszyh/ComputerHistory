import Foundation

/// 从 `behavior-rollup.jsonl` 纯本地重建逐日行为特征（与 `Research/BehaviorReplay/rollup.py` 语义一致）。
enum BehaviorRollupReplay {
    private static let second: Int64 = 1_000_000
    private static let minute: Int64 = 60 * second
    private static let tenMinutes: Int64 = 10 * minute
    private static let clickGap: Int64 = 3 * second
    private static let pasteGap: Int64 = 5 * second

    struct AwaySpan {
        var start: Int64
        var end: Int64
    }

    struct ClickRun {
        var key: String?
        var head: [Int64]
        var tail: [Int64]
        var rapid: Bool
    }

    struct PartSlice {
        var day: String
        var start: Int64
        var end: Int64
        var reset: Bool
        var nativeMinutes: [Int64]
        var interactionMinutes: [Int64]
        var counts: [String: Int]
        var edits: [String: Int]
        var editLengths: [(length: Int, count: Int)]
        var apps: [(app: String, start: Int64, end: Int64)]
        var blocks: [(start: Int64, end: Int64, count: Int)]
        var clickEdges: [ClickRun]
        var innerClickBursts: Int
        var earlyEdits: [(key: String, unknown: String, at: Int64, length: Int, category: String?)]
        var latePastes: [(key: String, at: Int64)]
    }

    struct SegmentRow {
        var segmentID: String
        var timeZoneID: String
        var hashAlgorithm: String
        var status: String
        var inputHealth: String
        var damagedLines: Int
        var origin: Int64
        var order: Int64
        var firstEventAt: Int64?
        var lastEventAt: Int64?
        var days: [String]
        var breakBefore: Bool
        var breakAfter: Bool
        var parts: [PartSlice]
        var archiveCoverage: [String: (rebucketed: Int, omitted: Int)] = [:]
    }

    struct Archive {
        var segments: [SegmentRow] = []
        var awaySpans: [AwaySpan] = []
    }

    static func loadArchive(root: URL) -> Archive {
        let url = root.appendingPathComponent(BehaviorRollup.filename)
        guard let content = try? String(contentsOf: url, encoding: .utf8) else { return Archive() }
        var segmentsByID: [String: SegmentRow] = [:]
        var awayByKey: [String: [AwaySpan]] = [:]

        for raw in content.split(whereSeparator: \.isNewline) {
            guard let data = raw.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  int64(object["schema_version"]) == 1,
                  let type = object["type"] as? String,
                  let tzID = object["timezone"] as? String,
                  parseTimeZone(tzID) != nil else {
                continue
            }
            if type == "segment", let seg = parseSegment(object, timeZoneID: tzID) {
                segmentsByID[seg.segmentID] = seg
            } else if type == "away", let date = object["date"] as? String {
                let periods = (object["periods"] as? [[Any]]) ?? []
                let spans = periods.compactMap { entry -> AwaySpan? in
                    guard entry.count >= 2,
                          let start = int64(entry[0]),
                          let end = int64(entry[1]),
                          end > start else { return nil }
                    return AwaySpan(start: start, end: end)
                }
                awayByKey["\(tzID)|\(date)"] = spans
            }
        }
        let mergedAway = mergeSpans(awayByKey.values.flatMap { $0 })
        return Archive(segments: Array(segmentsByID.values), awaySpans: mergedAway)
    }

    static func reconstruct(
        archive: Archive,
        dates: [String],
        timeZone: TimeZone
    ) -> [String: BehaviorDailyMetrics] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let requested = Set(dates)
        var extended = requested
        for day in dates {
            if let prev = previousDay(of: day, calendar: calendar) {
                extended.insert(prev)
            }
        }
        let rezoned = archive.segments.map { rezone($0, to: timeZone, calendar: calendar) }
            .sorted { ($0.order, $0.segmentID) < ($1.order, $1.segmentID) }

        var states: [String: DayAccumulator] = [:]
        for day in extended { states[day] = DayAccumulator() }

        var previousEnd: Int64?
        var previousDayKey: String?
        var interrupted = true
        for seg in rezoned {
            if extended.isDisjoint(with: seg.days) { continue }
            interrupted = interrupted || seg.breakBefore
            for part in seg.parts {
                guard extended.contains(part.day) else {
                    interrupted = true
                    continue
                }
                let start = seg.origin + part.start
                let end = seg.origin + part.end
                let reset = interrupted || part.reset || previousEnd == nil
                    || start < (previousEnd ?? 0)
                    || awayCrosses(archive.awaySpans, start: previousEnd ?? 0, end: start)
                var current = states[part.day] ?? DayAccumulator()
                if previousDayKey != part.day && !reset, let prevKey = previousDayKey, let prev = states[prevKey] {
                    current.carry(from: prev)
                }
                current.add(segment: seg, part: part, reset: reset)
                states[part.day] = current
                previousEnd = end
                previousDayKey = part.day
                interrupted = false
            }
            interrupted = interrupted || seg.breakAfter
        }

        var coverageByDay: [String: BehaviorCoverageStats] = [:]
        for seg in rezoned {
            for day in seg.days where extended.contains(day) {
                var cov = coverageByDay[day, default: BehaviorCoverageStats()]
                switch seg.status {
                case "sealed":
                    cov.sealedSegments += 1
                    if seg.inputHealth == "healthy" { cov.healthySegments += 1 }
                    if seg.inputHealth == "degraded" { cov.degradedSegments += 1 }
                case "unsealed":
                    cov.unsealedSegments += 1
                default:
                    cov.unreadableSegments += 1
                }
                cov.damagedLines += seg.damagedLines
                if let extra = seg.archiveCoverage[day] {
                    cov.crossTimezoneSegmentsRebucketed += extra.rebucketed
                    cov.crossTimezonePartsOmitted += extra.omitted
                }
                coverageByDay[day] = cov
            }
        }

        var results: [String: BehaviorDailyMetrics] = [:]
        for day in dates {
            let acc = states[day] ?? DayAccumulator()
            let cov = coverageByDay[day, default: BehaviorCoverageStats()]
            let prevLast = previousDay(of: day, calendar: calendar).flatMap { states[$0]?.lastInteraction }
            results[day] = buildMetrics(
                day: day,
                timeZone: timeZone,
                acc: acc,
                coverage: cov,
                previousDayLastInteraction: prevLast,
                awaySpans: archive.awaySpans
            )
        }
        return results
    }

    // MARK: - 解析与时区映射

    static func parseTimeZone(_ identifier: String) -> TimeZone? {
        if let zone = TimeZone(identifier: identifier) { return zone }
        let pattern = #"^GMT([+-])(\d{2})([0-5]\d)$"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(
                in: identifier,
                range: NSRange(identifier.startIndex..., in: identifier)
              ),
              let signRange = Range(match.range(at: 1), in: identifier),
              let hourRange = Range(match.range(at: 2), in: identifier),
              let minRange = Range(match.range(at: 3), in: identifier),
              let hours = Int(identifier[hourRange]),
              let mins = Int(identifier[minRange]) else {
            return nil
        }
        let sign = identifier[signRange] == "+" ? 1 : -1
        return TimeZone(secondsFromGMT: sign * (hours * 3600 + mins * 60))
    }

    private static func parseSegment(_ obj: [String: Any], timeZoneID: String) -> SegmentRow? {
        guard let segID = obj["segment_id"] as? String,
              let origin = int64(obj["origin"]),
              let status = obj["status"] as? String else { return nil }
        let hashAlgorithm = (obj["hash_algorithm"] as? String) ?? "blake2b"
        let order = int64(obj["order"]) ?? origin
        let health = (obj["input_health"] as? String) ?? "unknown"
        let damaged = Int(int64(obj["damaged_lines"]) ?? 0)
        let days = (obj["days"] as? [String]) ?? []
        let rawParts = (obj["parts"] as? [[String: Any]]) ?? []
        let parts = rawParts.compactMap(parsePart)
        return SegmentRow(
            segmentID: segID,
            timeZoneID: timeZoneID,
            hashAlgorithm: hashAlgorithm,
            status: status,
            inputHealth: health,
            damagedLines: damaged,
            origin: origin,
            order: order,
            firstEventAt: parseISOTick(obj["first_event_at"] as? String),
            lastEventAt: parseISOTick(obj["last_event_at"] as? String),
            days: days,
            breakBefore: (obj["break_before"] as? Bool) ?? false,
            breakAfter: (obj["break_after"] as? Bool) ?? false,
            parts: parts
        )
    }

    private static func parsePart(_ obj: [String: Any]) -> PartSlice? {
        guard let day = obj["day"] as? String,
              let start = int64(obj["start"]),
              let end = int64(obj["end"]) else { return nil }
        let counts = ((obj["counts"] as? [String: Any]) ?? [:]).compactMapValues { int64($0).map(Int.init) }
        let edits = ((obj["edits"] as? [String: Any]) ?? [:]).compactMapValues { int64($0).map(Int.init) }
        let editLengths = ((obj["edit_lengths"] as? [[Any]]) ?? []).compactMap { pair -> (Int, Int)? in
            guard pair.count >= 2, let len = int64(pair[0]), let count = int64(pair[1]) else { return nil }
            return (Int(len), Int(count))
        }
        let apps = ((obj["apps"] as? [[Any]]) ?? []).compactMap { item -> (String, Int64, Int64)? in
            guard item.count >= 3, let app = item[0] as? String,
                  let s = int64(item[1]), let e = int64(item[2]) else { return nil }
            return (app, s, e)
        }
        let blocks = ((obj["blocks"] as? [[Any]]) ?? []).compactMap { item -> (Int64, Int64, Int)? in
            guard item.count >= 3, let s = int64(item[0]), let e = int64(item[1]), let c = int64(item[2]) else {
                return nil
            }
            return (s, e, Int(c))
        }
        let clickEdges = ((obj["click_edges"] as? [[Any]]) ?? []).compactMap { item -> ClickRun? in
            guard item.count >= 4, let headRaw = item[1] as? [Any], let tailRaw = item[2] as? [Any] else {
                return nil
            }
            let head = headRaw.compactMap(int64)
            let tail = tailRaw.compactMap(int64)
            guard !head.isEmpty, !tail.isEmpty else { return nil }
            return ClickRun(key: item[0] as? String, head: head, tail: tail, rapid: (item[3] as? Bool) ?? false)
        }
        let earlyEdits = ((obj["early_edits"] as? [[Any]]) ?? []).compactMap {
            item -> (String, String, Int64, Int, String?)? in
            guard item.count >= 5, let key = item[0] as? String, let unknown = item[1] as? String,
                  let at = int64(item[2]), let len = int64(item[3]) else { return nil }
            return (key, unknown, at, Int(len), item[4] as? String)
        }
        let latePastes = ((obj["late_pastes"] as? [[Any]]) ?? []).compactMap { item -> (String, Int64)? in
            guard item.count >= 2, let key = item[0] as? String, let at = int64(item[1]) else { return nil }
            return (key, at)
        }
        return PartSlice(
            day: day,
            start: start,
            end: end,
            reset: (obj["reset"] as? Bool) ?? false,
            nativeMinutes: ((obj["native_minutes"] as? [Any]) ?? []).compactMap(int64),
            interactionMinutes: ((obj["interaction_minutes"] as? [Any]) ?? []).compactMap(int64),
            counts: counts,
            edits: edits,
            editLengths: editLengths,
            apps: apps,
            blocks: blocks,
            clickEdges: clickEdges,
            innerClickBursts: Int(int64(obj["inner_click_bursts"]) ?? 0),
            earlyEdits: earlyEdits,
            latePastes: latePastes
        )
    }

    private static func rezone(_ row: SegmentRow, to zone: TimeZone, calendar: Calendar) -> SegmentRow {
        if row.timeZoneID == zone.identifier { return row }
        var copy = row
        let firstTick = [row.origin, row.firstEventAt ?? row.origin].min() ?? row.origin
        let lastTick = [row.origin + tenMinutes - 1, row.lastEventAt ?? row.origin].max() ?? row.origin
        var allDays = Set(labelsBetween(start: firstTick, end: lastTick, timeZone: zone, calendar: calendar))
        var mappedParts: [PartSlice] = []
        var coverage: [String: (rebucketed: Int, omitted: Int)] = [:]
        var afterOmission = false

        for part in row.parts {
            let labels = labelsBetween(
                start: row.origin + part.start,
                end: row.origin + part.end,
                timeZone: zone,
                calendar: calendar
            )
            allDays.formUnion(labels)
            if labels.count != 1 {
                for label in labels {
                    var entry = coverage[label] ?? (0, 0)
                    entry.omitted += 1
                    coverage[label] = entry
                }
                afterOmission = true
                continue
            }
            var updated = part
            updated.day = labels[0]
            updated.reset = part.reset || afterOmission
            mappedParts.append(updated)
            afterOmission = false
        }
        for label in allDays {
            var entry = coverage[label] ?? (0, 0)
            entry.rebucketed += 1
            coverage[label] = entry
        }
        copy.days = allDays.sorted()
        copy.parts = mappedParts
        copy.breakAfter = row.breakAfter || afterOmission
        copy.archiveCoverage = coverage
        return copy
    }

    // MARK: - 跨段流式累计与指标计算

    private struct DayAccumulator {
        var nativeMinutes: Set<Int64> = []
        var interactionMinutes: Set<Int64> = []
        var healthyMinutes: Set<Int64> = []
        var counts: [String: Int] = [:]
        var edits: [String: Int] = [:]
        var lengths: [Int: Int] = [:]
        var dwell: [String: Int64] = [:]
        var switches: [String: Int] = [:]
        var microBlocks: [(start: Int64, end: Int64)] = []
        var sustainedBlocks: [(start: Int64, end: Int64)] = []
        var microBarrier = true
        var sustainedBarrier = true
        var lastApp: (app: String, at: Int64)?
        var lastClick: (algo: String, run: ClickRun)?
        var transitions: [(from: String, to: String, firstAt: Int64, lastAt: Int64)] = []
        var pastes: [String: Int64] = [:]
        var firstInteraction: Int64?
        var lastInteraction: Int64?

        mutating func carry(from previous: DayAccumulator) {
            lastApp = previous.lastApp
            lastClick = previous.lastClick
            transitions = previous.transitions
            pastes = previous.pastes
        }

        mutating func add(segment: SegmentRow, part: PartSlice, reset: Bool) {
            let origin = segment.origin
            let algo = segment.hashAlgorithm
            let originMin = BehaviorRollup.floorDiv(origin, by: minute)
            if reset {
                lastApp = nil
                lastClick = nil
                transitions.removeAll()
                pastes.removeAll()
                microBarrier = true
                sustainedBarrier = true
            }
            for m in part.nativeMinutes {
                nativeMinutes.insert(originMin + m)
                if segment.inputHealth == "healthy" && segment.damagedLines == 0 {
                    healthyMinutes.insert(originMin + m)
                }
            }
            for m in part.interactionMinutes { interactionMinutes.insert(originMin + m) }
            for (k, v) in part.counts { counts[k, default: 0] += v }
            for (k, v) in part.edits { edits[k, default: 0] += v }
            for (len, cnt) in part.editLengths { lengths[len, default: 0] += cnt }
            appendBlocks(part.blocks, origin: origin)
            if let prev = lastApp, let first = part.apps.first, prev.app != first.app {
                lastClick = nil
            }
            for run in part.apps {
                recordApp(run.app, start: origin + run.start, end: origin + run.end)
            }
            counts["same_control_click_bursts", default: 0] += part.innerClickBursts
            mergeClickEdges(part.clickEdges, algo: algo, origin: origin)
            reclassifyEarlyEdits(part.earlyEdits, algo: algo, origin: origin)
            let partEnd = origin + part.end
            pastes = pastes.filter { partEnd - $0.value <= pasteGap && partEnd >= $0.value }
            for late in part.latePastes { pastes["\(algo):\(late.key)"] = origin + late.at }
        }

        private mutating func appendBlocks(_ blocks: [(start: Int64, end: Int64, count: Int)], origin: Int64) {
            for block in blocks {
                let s = origin + block.start
                let e = origin + block.end
                firstInteraction = min(firstInteraction ?? s, s)
                lastInteraction = max(lastInteraction ?? e, e)
                if microBarrier || microBlocks.isEmpty || s - microBlocks[microBlocks.count - 1].end > minute {
                    microBlocks.append((s, e))
                } else {
                    microBlocks[microBlocks.count - 1].end = max(microBlocks[microBlocks.count - 1].end, e)
                }
                microBarrier = false
                if sustainedBarrier || sustainedBlocks.isEmpty
                    || s - sustainedBlocks[sustainedBlocks.count - 1].end > 5 * minute {
                    sustainedBlocks.append((s, e))
                } else {
                    sustainedBlocks[sustainedBlocks.count - 1].end = max(sustainedBlocks[sustainedBlocks.count - 1].end, e)
                }
                sustainedBarrier = false
            }
        }

        private mutating func recordApp(_ app: String, start: Int64, end: Int64) {
            dwell[app, default: 0] += max(0, end - start)
            if let prev = lastApp, start >= prev.at, start - prev.at <= minute {
                dwell[prev.app, default: 0] += start - prev.at
                if app != prev.app {
                    switches["\(prev.app)\u{1F}\(app)", default: 0] += 1
                    transitions.append((prev.app, app, prev.at, start))
                    if transitions.count > 3 { transitions.removeFirst() }
                    if transitions.count == 3 {
                        let (a, b, c) = (transitions[0], transitions[1], transitions[2])
                        if a.from == c.from && a.to == c.to && b.from == a.to && b.to == a.from
                            && c.lastAt - a.firstAt <= 3 * minute {
                            counts["ping_pong_loops", default: 0] += 1
                        }
                    }
                }
            } else {
                transitions.removeAll()
            }
            lastApp = (app, end)
        }

        private mutating func mergeClickEdges(_ edges: [ClickRun], algo: String, origin: Int64) {
            for (index, raw) in edges.enumerated() {
                let run = ClickRun(
                    key: raw.key,
                    head: raw.head.map { origin + $0 },
                    tail: raw.tail.map { origin + $0 },
                    rapid: raw.rapid
                )
                if index == 0, let prev = lastClick, prev.algo == algo,
                   let merged = joinClicks(prev.run, run) {
                    counts["same_control_click_bursts", default: 0] += (merged.rapid ? 1 : 0) - (prev.run.rapid ? 1 : 0)
                    lastClick = (algo, merged)
                } else {
                    if run.rapid { counts["same_control_click_bursts", default: 0] += 1 }
                    lastClick = (algo, run)
                }
            }
        }

        private mutating func reclassifyEarlyEdits(
            _ earlyEdits: [(key: String, unknown: String, at: Int64, length: Int, category: String?)],
            algo: String,
            origin: Int64
        ) {
            for item in earlyEdits {
                let at = origin + item.at
                let knownKey = "\(algo):\(item.key)"
                let unknownKey = "\(algo):\(item.unknown)"
                let nextCategory: String?
                if let p = pastes[knownKey], at >= p, at - p <= pasteGap {
                    nextCategory = "paste_adjacent_edits"
                } else if let p = pastes[unknownKey], at >= p, at - p <= pasteGap {
                    nextCategory = "paste_window_unavailable_edits"
                } else {
                    nextCategory = nil
                }
                guard let nextCategory, nextCategory != item.category else { continue }
                if let old = item.category {
                    counts[old, default: 0] -= 1
                } else if item.length > 0 {
                    lengths[item.length, default: 0] -= 1
                    if (lengths[item.length] ?? 0) <= 0 { lengths.removeValue(forKey: item.length) }
                } else {
                    counts["confirmed_edits_without_text", default: 0] -= 1
                }
                counts[nextCategory, default: 0] += 1
            }
        }
    }

    private static func joinClicks(_ left: ClickRun, _ right: ClickRun) -> ClickRun? {
        guard let lk = left.key, lk == right.key,
              let leftLast = left.tail.last, let rightFirst = right.head.first,
              rightFirst >= leftLast, rightFirst - leftLast <= clickGap else {
            return nil
        }
        let edge = left.tail + right.head
        var cross = false
        if edge.count >= 3 {
            for i in 0..<(edge.count - 2) where edge[i + 2] - edge[i] <= clickGap {
                cross = true
                break
            }
        }
        let head = Array((left.head + right.head).prefix(2))
        let tail = Array((left.tail + right.tail).suffix(2))
        return ClickRun(key: lk, head: head, tail: tail, rapid: left.rapid || right.rapid || cross)
    }

    private static func buildMetrics(
        day: String,
        timeZone: TimeZone,
        acc: DayAccumulator,
        coverage: BehaviorCoverageStats,
        previousDayLastInteraction: Int64?,
        awaySpans: [AwaySpan]
    ) -> BehaviorDailyMetrics {
        var cov = coverage
        cov.healthyObservedMinutes = acc.healthyMinutes.count
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        var obsByHour = Array(repeating: 0, count: 24)
        var intByHour = Array(repeating: 0, count: 24)
        for m in acc.nativeMinutes {
            let hour = calendar.component(.hour, from: Date(timeIntervalSince1970: Double(m * 60)))
            obsByHour[hour] += 1
        }
        for m in acc.interactionMinutes {
            let hour = calendar.component(.hour, from: Date(timeIntervalSince1970: Double(m * 60)))
            intByHour[hour] += 1
        }
        var totalSwitches = 0
        var withinSphere = 0
        for (pair, count) in acc.switches {
            totalSwitches += count
            let parts = pair.split(separator: "\u{1F}", maxSplits: 1)
            if parts.count == 2,
               WorkingSphere.classify(app: String(parts[0])) == WorkingSphere.classify(app: String(parts[1])) {
                withinSphere += count
            }
        }
        var sphereWeights: [String: Double] = [:]
        for (app, duration) in acc.dwell {
            sphereWeights[WorkingSphere.classify(app: app), default: 0] += Double(duration)
        }
        let obsCount = acc.nativeMinutes.count
        let intCount = acc.interactionMinutes.count
        let nonPasteFragments = acc.lengths.values.reduce(0, +)
        let nonPasteCodepoints = acc.lengths.reduce(0) { $0 + ($1.key * $1.value) }
        let knownEdits = acc.edits["edited_value"] ?? 0
        let replacements = acc.counts["replacements"] ?? 0
        let undoCount = acc.counts["undo"] ?? 0
        var silenceSeconds: Double?
        var knownAwaySeconds: Double?
        if let prev = previousDayLastInteraction, let first = acc.firstInteraction, first >= prev {
            silenceSeconds = Double(first - prev) / Double(second)
            let awayMicros = overlapMicros(awaySpans, start: prev, end: first)
            knownAwaySeconds = Double(awayMicros) / Double(second)
        }
        return BehaviorDailyMetrics(
            date: day,
            timeZone: timeZone.identifier,
            coverage: cov,
            activeObservationMinutes: obsCount,
            activeInteractionMinutes: intCount,
            rhythm24hObserved: obsByHour,
            rhythm24hInteraction: intByHour,
            switchesCount: totalSwitches,
            withinSphereSwitches: withinSphere,
            crossSphereSwitches: totalSwitches - withinSphere,
            switchesPerActiveObservationHour: obsCount > 0 ? Double(totalSwitches) * 60.0 / Double(obsCount) : nil,
            switchesPerActiveInteractionHour: intCount > 0 ? Double(totalSwitches) * 60.0 / Double(intCount) : nil,
            observedDwellSeconds: Double(acc.dwell.values.reduce(0, +)) / Double(second),
            appEntropyBits: shannonEntropy(acc.dwell.values.map(Double.init)),
            sphereEntropyBits: shannonEntropy(Array(sphereWeights.values)),
            undoCount: undoCount,
            undoPerActiveInteractionHour: intCount > 0 ? Double(undoCount) * 60.0 / Double(intCount) : nil,
            sameControlClickBursts: acc.counts["same_control_click_bursts"] ?? 0,
            pingPongLoops: acc.counts["ping_pong_loops"] ?? 0,
            clicksObserved: acc.counts["clicks_observed"] ?? 0,
            clicksWithMatchableTarget: acc.counts["clicks_with_matchable_target"] ?? 0,
            nonPasteEditCodepoints: nonPasteCodepoints,
            nonPasteEditFragments: nonPasteFragments,
            pasteAdjacentEdits: acc.counts["paste_adjacent_edits"] ?? 0,
            pasteWindowUnavailableEdits: acc.counts["paste_window_unavailable_edits"] ?? 0,
            replacementFraction: knownEdits > 0 ? Double(replacements) / Double(knownEdits) : nil,
            microBlockCount: acc.microBlocks.count,
            longestMicroBlockSeconds: acc.microBlocks.map { Double($0.end - $0.start) / Double(second) }.max(),
            sustainedSessionCount: acc.sustainedBlocks.count,
            longestSustainedSessionSeconds: acc.sustainedBlocks.map { Double($0.end - $0.start) / Double(second) }.max(),
            overnightSilenceSeconds: silenceSeconds,
            overnightKnownAwaySeconds: knownAwaySeconds
        )
    }

    private static func shannonEntropy(_ weights: [Double]) -> Double? {
        let total = weights.reduce(0, +)
        guard total > 0 else { return nil }
        return -weights.reduce(0.0) { sum, w in
            guard w > 0 else { return sum }
            let p = w / total
            return sum + p * log2(p)
        }
    }

    private static func mergeSpans(_ spans: [AwaySpan]) -> [AwaySpan] {
        var result: [AwaySpan] = []
        for span in spans.sorted(by: { $0.start < $1.start }) {
            if let last = result.last, span.start <= last.end {
                result[result.count - 1].end = max(last.end, span.end)
            } else {
                result.append(span)
            }
        }
        return result
    }

    private static func awayCrosses(_ spans: [AwaySpan], start: Int64, end: Int64) -> Bool {
        spans.contains { $0.end >= start && $0.start <= end }
    }

    private static func overlapMicros(_ spans: [AwaySpan], start: Int64, end: Int64) -> Int64 {
        spans.reduce(0) { sum, span in
            guard span.start < end && span.end > start else { return sum }
            return sum + (min(span.end, end) - max(span.start, start))
        }
    }

    private static func labelsBetween(start: Int64, end: Int64, timeZone: TimeZone, calendar: Calendar) -> [String] {
        let startDay = calendar.startOfDay(for: Date(timeIntervalSince1970: Double(start) / Double(second)))
        let endDay = calendar.startOfDay(for: Date(timeIntervalSince1970: Double(max(start, end)) / Double(second)))
        var result: [String] = []
        var cursor = startDay
        while cursor <= endDay {
            result.append(DateFormatting.day(cursor, timeZone: timeZone))
            guard let next = calendar.date(byAdding: .day, value: 1, to: cursor) else { break }
            cursor = next
        }
        return result
    }

    private static func previousDay(of day: String, calendar: Calendar) -> String? {
        guard let date = DateFormatting.parse(day, pattern: "yyyy-MM-dd", timeZone: calendar.timeZone, isLenient: false),
              let prev = calendar.date(byAdding: .day, value: -1, to: date) else { return nil }
        return DateFormatting.day(prev, timeZone: calendar.timeZone)
    }

    private static func parseISOTick(_ raw: String?) -> Int64? {
        guard let raw, !raw.isEmpty else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: raw) { return BehaviorRollup.tick(date) }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: raw).map(BehaviorRollup.tick)
    }

    private static func int64(_ raw: Any?) -> Int64? {
        guard let raw else { return nil }
        if let value = raw as? Int64 { return value }
        if let value = raw as? Int { return Int64(value) }
        if let number = raw as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return nil }
            return number.int64Value
        }
        return nil
    }
}
