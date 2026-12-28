import CryptoKit
import Foundation
import SQLite3

/// 基于 macOS 系统 `libsqlite3`（FTS5）的派生检索索引（`search-index.sqlite`）。
///
/// JSONL 与 Markdown 仍是唯一事实来源；本索引可随时删除并重建，
/// 不纳入 GitHub 备份，也不受原始段清理策略影响。
public enum SearchIndex {
    public static let fileName = "search-index.sqlite"
    public static let schemaVersion = "3"
    private static let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    public struct SyncResult: Sendable, Equatable {
        public var indexed: Int
        public var removed: Int
        public var rebuilt: Bool

        public init(indexed: Int, removed: Int, rebuilt: Bool) {
            self.indexed = indexed
            self.removed = removed
            self.rebuilt = rebuilt
        }
    }

    public struct Query: Sendable {
        public var terms: [String]
        public var fromDay: String?
        public var toDay: String?
        public var app: String?
        public var kinds: Set<String>
        public var limit: Int
        public var timeZone: TimeZone
        public var includeRaw: Bool

        public init(
            terms: [String] = [],
            fromDay: String? = nil,
            toDay: String? = nil,
            app: String? = nil,
            kinds: Set<String> = [],
            limit: Int = 8,
            timeZone: TimeZone = .current,
            includeRaw: Bool = false
        ) {
            self.terms = terms
            self.fromDay = fromDay
            self.toDay = toDay
            self.app = app
            self.kinds = kinds
            self.limit = min(max(1, limit), 50)
            self.timeZone = timeZone
            self.includeRaw = includeRaw
        }
    }

    public struct Hit: Codable, Sendable, Equatable {
        public var docID: String
        public var kind: String
        public var sourcePath: String
        public var timestamp: Date
        public var localDate: String
        public var title: String
        public var apps: [String]
        public var projects: [String]
        public var generation: String
        public var evidence: String
        public var snippet: String
        public var score: Int
        public var taskTitle: String?
        public var pinned: Bool?
        public var manualEdited: Bool?

        public init(
            docID: String,
            kind: String,
            sourcePath: String,
            timestamp: Date,
            localDate: String,
            title: String,
            apps: [String],
            projects: [String],
            generation: String,
            evidence: String,
            snippet: String,
            score: Int,
            taskTitle: String? = nil,
            pinned: Bool? = nil,
            manualEdited: Bool? = nil
        ) {
            self.docID = docID
            self.kind = kind
            self.sourcePath = sourcePath
            self.timestamp = timestamp
            self.localDate = localDate
            self.title = title
            self.apps = apps
            self.projects = projects
            self.generation = generation
            self.evidence = evidence
            self.snippet = snippet
            self.score = score
            self.taskTitle = taskTitle
            self.pinned = pinned
            self.manualEdited = manualEdited
        }
    }

    struct DocumentRow {
        var docID: String
        var kind: String
        var sourcePath: String
        var startedAt: Double
        var endedAt: Double
        var localDate: String
        var title: String
        var apps: String
        var projects: String
        var topics: String
        var identifiers: String
        var referencesText: String
        var generation: String
        var evidence: String
        var body: String
        var stamp: String
        var taskTitle: String = ""
        var pinned: Bool = false
        var manualEdited: Bool = false
        var contentHash: String {
            let fields = [
                kind, sourcePath, String(startedAt), String(endedAt), localDate,
                title, apps, projects, topics, identifiers, referencesText,
                generation, evidence, body, taskTitle,
                pinned ? "1" : "0", manualEdited ? "1" : "0",
            ].joined(separator: "\u{1F}")
            let digest = SHA256.hash(data: Data(fields.utf8))
            return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
        }
    }

    public static func fileURL(root: URL) -> URL {
        root.appendingPathComponent(fileName)
    }

    private static let schemaSQL = """
    CREATE TABLE IF NOT EXISTS meta (
        key TEXT PRIMARY KEY,
        value TEXT NOT NULL
    )
    """

    private static let indexedFilesSQL = """
    CREATE TABLE IF NOT EXISTS indexed_files (
        source_path TEXT PRIMARY KEY,
        stamp TEXT NOT NULL
    )
    """

    private static let documentsSQL = """
    CREATE TABLE IF NOT EXISTS documents (
        doc_id TEXT PRIMARY KEY,
        kind TEXT NOT NULL,
        source_path TEXT NOT NULL,
        started_at REAL NOT NULL,
        ended_at REAL NOT NULL,
        local_date TEXT NOT NULL,
        title TEXT NOT NULL,
        apps TEXT NOT NULL,
        projects TEXT NOT NULL,
        topics TEXT NOT NULL,
        identifiers TEXT NOT NULL,
        references_text TEXT NOT NULL,
        generation TEXT NOT NULL,
        evidence TEXT NOT NULL,
        body TEXT NOT NULL,
        stamp TEXT NOT NULL,
        content_hash TEXT NOT NULL DEFAULT '',
        task_title TEXT NOT NULL DEFAULT '',
        pinned INTEGER NOT NULL DEFAULT 0,
        manual_edited INTEGER NOT NULL DEFAULT 0
    )
    """

    private static let indexSourcePathSQL = "CREATE INDEX IF NOT EXISTS idx_documents_source_path ON documents(source_path)"

    private static let ftsSQL = """
    CREATE VIRTUAL TABLE IF NOT EXISTS documents_fts USING fts5(
        title, apps, projects, topics, identifiers, references_text, body, task_title,
        content='documents', content_rowid='rowid', tokenize='unicode61'
    )
    """

    private static let triggerStatements = [
        """
        CREATE TRIGGER IF NOT EXISTS documents_ai AFTER INSERT ON documents BEGIN
            INSERT INTO documents_fts(
                rowid, title, apps, projects, topics, identifiers, references_text, body, task_title
            ) VALUES (
                new.rowid, new.title, new.apps, new.projects, new.topics,
                new.identifiers, new.references_text, new.body, new.task_title
            );
        END
        """,
        """
        CREATE TRIGGER IF NOT EXISTS documents_ad AFTER DELETE ON documents BEGIN
            INSERT INTO documents_fts(
                documents_fts, rowid, title, apps, projects, topics, identifiers, references_text, body, task_title
            ) VALUES (
                'delete', old.rowid, old.title, old.apps, old.projects, old.topics,
                old.identifiers, old.references_text, old.body, old.task_title
            );
        END
        """,
        """
        CREATE TRIGGER IF NOT EXISTS documents_au AFTER UPDATE ON documents BEGIN
            INSERT INTO documents_fts(
                documents_fts, rowid, title, apps, projects, topics, identifiers, references_text, body, task_title
            ) VALUES (
                'delete', old.rowid, old.title, old.apps, old.projects, old.topics,
                old.identifiers, old.references_text, old.body, old.task_title
            );
            INSERT INTO documents_fts(
                rowid, title, apps, projects, topics, identifiers, references_text, body, task_title
            ) VALUES (
                new.rowid, new.title, new.apps, new.projects, new.topics,
                new.identifiers, new.references_text, new.body, new.task_title
            );
        END
        """,
    ]

    public static func stampString(for url: URL) -> String? {
        guard let stamp = FileStamp(url) else { return nil }
        let nanos = Int64(stamp.modified.timeIntervalSince1970 * 1_000_000_000)
        return "\(stamp.size):\(nanos):\(stamp.inode)"
    }

    @discardableResult
    public static func sync(
        root: URL,
        rebuild: Bool = false,
        timeZone: TimeZone = .current
    ) throws -> SyncResult {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let dbURL = fileURL(root: root)
        var didRebuild = rebuild
        if rebuild {
            removeDatabaseFiles(at: dbURL)
        }
        var db: OpaquePointer?
        do {
            db = try openAndPrepare(dbURL: dbURL)
        } catch {
            removeDatabaseFiles(at: dbURL)
            didRebuild = true
            db = try openAndPrepare(dbURL: dbURL)
        }
        guard let handle = db else {
            throw ReportError.invalid("无法打开检索索引数据库。")
        }
        defer { sqlite3_close(handle) }

        let existingStamps = try loadExistingStamps(handle)
        let existingOverlayStamp = try? readMeta(handle, key: "overlay_stamp")
        let currentOverlayStamp = overlayStampString(root: root)
        let overlayChanged = didRebuild || existingOverlayStamp != currentOverlayStamp
        let sourceFiles = discoverSourceFiles(root: root)
        let overlay = loadOverlayContext(root: root)
        var indexed = 0
        var removed = 0

        try exec(handle, "BEGIN IMMEDIATE")
        do {
            let livePaths = Set(sourceFiles.keys)
            for (path, _) in existingStamps where !livePaths.contains(path) {
                try deleteBySourcePath(handle, sourcePath: path)
                try deleteIndexedFile(handle, sourcePath: path)
                removed += 1
            }
            for (relPath, info) in sourceFiles.sorted(by: { $0.key < $1.key }) {
                let affectedByOverlay = overlayChanged && (
                    relPath == "narrative.json"
                        || relPath == "timeline-edits.json"
                        || relPath.hasPrefix("memories/")
                )
                if !didRebuild && !affectedByOverlay && existingStamps[relPath] == info.stamp {
                    continue
                }
                let docs = parseDocuments(
                    root: root,
                    relativePath: relPath,
                    fileURL: info.url,
                    stamp: info.stamp,
                    timeZone: timeZone,
                    overlay: overlay
                )
                let changed = try syncFileDocuments(
                    handle,
                    sourcePath: relPath,
                    docs: docs,
                    didRebuild: didRebuild
                )
                indexed += changed
                try upsertIndexedFile(handle, sourcePath: relPath, stamp: info.stamp)
            }
            try setMeta(handle, key: "schema_version", value: schemaVersion)
            try setMeta(handle, key: "overlay_stamp", value: currentOverlayStamp)
            try setMeta(handle, key: "updated_at", value: EventStreamJSON.timestampString(from: Date()))
            try exec(handle, "COMMIT")
        } catch {
            _ = try? exec(handle, "ROLLBACK")
            throw error
        }
        DiagnosticLedger.append(waypoint: .searchIndex, receipt: .ok, root: root)
        return SyncResult(indexed: indexed, removed: removed, rebuilt: didRebuild)
    }

    public static func search(root: URL, query: Query) throws -> [Hit] {
        if query.includeRaw {
            return searchRaw(root: root, query: query)
        }
        let dbURL = fileURL(root: root)
        if !FileManager.default.fileExists(atPath: dbURL.path) {
            try sync(root: root, rebuild: false, timeZone: query.timeZone)
        }
        guard let handle = try openReadOnly(dbURL: dbURL) else { return [] }
        defer { sqlite3_close(handle) }

        let activeKinds = query.kinds.isEmpty
            ? Set(["memory", "narrative", "daily", "weekly", "away"])
            : query.kinds
        let trimmedTerms = query.terms
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
        let useFTS = !trimmedTerms.isEmpty && trimmedTerms.allSatisfy(isPureASCIIToken)

        let rows = try fetchCandidates(
            handle,
            kinds: activeKinds,
            ftsQuery: useFTS ? trimmedTerms.map { "\"\($0)\"" }.joined(separator: " OR ") : nil
        )
        return scoreAndSortRows(rows, query: query)
    }

    static func scoreAndSortRows(_ rows: [DocumentRow], query: Query) -> [Hit] {
        let trimmedTerms = query.terms
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
        let appFilter = query.app?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        var scored: [(score: Int, time: Double, hit: Hit)] = []
        for row in rows {
            let start = Date(timeIntervalSince1970: row.startedAt)
            let end = row.endedAt > row.startedAt ? Date(timeIntervalSince1970: row.endedAt) : nil
            let lastDay = end.map { DateFormatting.day($0.addingTimeInterval(-0.001), timeZone: query.timeZone) }
                ?? DateFormatting.day(start, timeZone: query.timeZone)
            let firstDay = DateFormatting.day(start, timeZone: query.timeZone)
            if let fromDay = query.fromDay, lastDay < fromDay { continue }
            if let toDay = query.toDay, firstDay > toDay { continue }
            if let appFilter, !appFilter.isEmpty, !row.apps.lowercased().contains(appFilter) {
                continue
            }
            let haystack = [
                row.title, row.apps, row.projects, row.topics,
                row.identifiers, row.referencesText, row.body, row.sourcePath, row.taskTitle,
            ].joined(separator: "\n").lowercased()
            let score = trimmedTerms.reduce(0) { count, term in
                count + (haystack.contains(term) ? 1 : 0)
            }
            if !trimmedTerms.isEmpty && score == 0 { continue }
            let hit = Hit(
                docID: row.docID,
                kind: row.kind,
                sourcePath: row.sourcePath,
                timestamp: start,
                localDate: firstDay,
                title: row.title,
                apps: splitList(row.apps),
                projects: splitList(row.projects),
                generation: row.generation,
                evidence: row.evidence,
                snippet: makeSnippet(row.body, terms: trimmedTerms),
                score: score,
                taskTitle: row.taskTitle.isEmpty ? nil : row.taskTitle,
                pinned: row.pinned ? true : nil,
                manualEdited: row.manualEdited ? true : nil
            )
            scored.append((score, row.startedAt, hit))
        }
        scored.sort {
            if $0.score != $1.score { return $0.score > $1.score }
            if $0.time != $1.time { return $0.time > $1.time }
            return ($0.hit.pinned == true) && ($1.hit.pinned != true)
        }
        return Array(scored.prefix(query.limit).map(\.hit))
    }

    private static func isPureASCIIToken(_ text: String) -> Bool {
        text.count >= 2 && text.unicodeScalars.allSatisfy {
            $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "_" || $0 == "-")
        }
    }

    private static func splitList(_ value: String) -> [String] {
        value.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
    }

    private static func makeSnippet(_ body: String, terms: [String]) -> String {
        let flat = body.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !flat.isEmpty else { return "" }
        let limit = 320
        guard flat.count > limit else { return flat }
        let lowered = flat.lowercased()
        let firstHit = terms.compactMap { lowered.range(of: $0)?.lowerBound }.min()
        if let firstHit {
            let offset = lowered.distance(from: lowered.startIndex, to: firstHit)
            let startOffset = max(0, offset - 60)
            let startIndex = flat.index(flat.startIndex, offsetBy: min(startOffset, flat.count))
            let piece = String(flat[startIndex...].prefix(limit))
            return (startOffset > 0 ? "…" : "") + piece + "…"
        }
        return String(flat.prefix(limit)) + "…"
    }

    // MARK: - 文件发现与文档解析

    static func discoverSourceFiles(root: URL) -> [String: (url: URL, stamp: String)] {
        var result: [String: (url: URL, stamp: String)] = [:]
        func addFile(_ relativePath: String) {
            let url = root.appendingPathComponent(relativePath)
            guard let stamp = stampString(for: url) else { return }
            result[relativePath] = (url, stamp)
        }
        func addDirectory(_ relativeDir: String, ext: String) {
            let dir = root.appendingPathComponent(relativeDir)
            guard let items = try? FileManager.default.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) else { return }
            for item in items where item.pathExtension == ext {
                addFile("\(relativeDir)/\(item.lastPathComponent)")
            }
        }
        addDirectory("memories", ext: "md")
        addDirectory("reports/daily", ext: "json")
        addDirectory("reports/weekly", ext: "json")
        addFile("narrative.json")
        addFile("long-term-memories.json")
        addFile("timeline-edits.json")
        return result
    }

    static func parseDocuments(
        root: URL,
        relativePath: String,
        fileURL: URL,
        stamp: String,
        timeZone: TimeZone,
        overlay: TimelineOverlayContext?
    ) -> [DocumentRow] {
        if relativePath.hasPrefix("memories/") {
            return parseMemoryDocument(
                relativePath: relativePath,
                fileURL: fileURL,
                stamp: stamp,
                timeZone: timeZone,
                overlay: overlay
            )
        }
        if relativePath == "narrative.json" {
            return parseNarrativeDocuments(
                root: root,
                relativePath: relativePath,
                stamp: stamp,
                timeZone: timeZone,
                overlay: overlay
            )
        }
        if relativePath == "timeline-edits.json" {
            return parseAwayEditDocuments(
                relativePath: relativePath,
                stamp: stamp,
                timeZone: timeZone,
                overlay: overlay
            )
        }
        if relativePath.hasPrefix("reports/") {
            let decoder = EventStreamJSON.makeDecoder(acceptingLegacyNumericDates: true)
            guard let data = try? Data(contentsOf: fileURL),
                  let report = try? decoder.decode(ActivityReport.self, from: data),
                  let zone = TimeZone(identifier: report.timeZone),
                  let start = try? ReportPeriod.parseDay(report.key, timeZone: zone) else { return [] }
            let period = ReportPeriod(kind: report.kind, date: start, timeZone: zone)
            return [DocumentRow(
                docID: "report:\(period.id)",
                kind: report.kind.rawValue,
                sourcePath: relativePath,
                startedAt: period.start.timeIntervalSince1970,
                endedAt: period.end.timeIntervalSince1970,
                localDate: DateFormatting.day(period.start, timeZone: timeZone),
                title: report.title,
                apps: "",
                projects: "",
                topics: "",
                identifiers: "",
                referencesText: "",
                generation: report.usedModel ? "model" : "factual",
                evidence: "derived_report",
                body: report.body,
                stamp: stamp
            )]
        }
        if relativePath == "long-term-memories.json" {
            return parseLongTermDocuments(fileURL: fileURL, relativePath: relativePath, stamp: stamp, timeZone: timeZone)
        }
        return []
    }

    private static func parseLongTermDocuments(
        fileURL: URL,
        relativePath: String,
        stamp: String,
        timeZone: TimeZone
    ) -> [DocumentRow] {
        let decoder = EventStreamJSON.makeDecoder(acceptingLegacyNumericDates: true)
        guard let data = try? Data(contentsOf: fileURL),
              let items = try? decoder.decode([LongTermMemoryItem].self, from: data) else { return [] }
        return items.map { item in
            let when = item.originAnchors.first?.observedAt ?? item.createdAt
            return DocumentRow(
                docID: "long_term:\(item.id)",
                kind: "long_term",
                sourcePath: relativePath,
                startedAt: when.timeIntervalSince1970,
                endedAt: when.timeIntervalSince1970,
                localDate: DateFormatting.day(when, timeZone: timeZone),
                title: item.category.label,
                apps: "",
                projects: "",
                topics: item.category.rawValue,
                identifiers: "",
                referencesText: "",
                generation: "model",
                evidence: "derived_long_term_memory",
                body: item.content,
                stamp: stamp
            )
        }
    }

    // MARK: - SQLite 原语封装

    private static func removeDatabaseFiles(at dbURL: URL) {
        let manager = FileManager.default
        for suffix in ["", "-wal", "-shm"] {
            try? manager.removeItem(atPath: dbURL.path + suffix)
        }
    }

    private static func openAndPrepare(dbURL: URL) throws -> OpaquePointer {
        var db: OpaquePointer?
        let rc = sqlite3_open_v2(dbURL.path, &db, SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE, nil)
        guard rc == SQLITE_OK, let handle = db else {
            if let db { sqlite3_close(db) }
            throw ReportError.invalid("打开检索索引失败（错误码 \(rc)）。")
        }
        sqlite3_busy_timeout(handle, 5000)
        try exec(handle, "PRAGMA journal_mode = WAL")
        try exec(handle, schemaSQL)
        if let existingVersion = try? readMeta(handle, key: "schema_version"),
           existingVersion != schemaVersion {
            sqlite3_close(handle)
            throw ReportError.invalid("检索索引版本不匹配。")
        }
        try exec(handle, indexedFilesSQL)
        try exec(handle, documentsSQL)
        try exec(handle, indexSourcePathSQL)
        try exec(handle, ftsSQL)
        for statement in triggerStatements {
            try exec(handle, statement)
        }
        return handle
    }

    private static func openReadOnly(dbURL: URL) throws -> OpaquePointer? {
        var db: OpaquePointer?
        let rc = sqlite3_open_v2(dbURL.path, &db, SQLITE_OPEN_READONLY, nil)
        guard rc == SQLITE_OK, let handle = db else {
            if let db { sqlite3_close(db) }
            return nil
        }
        sqlite3_busy_timeout(handle, 5000)
        return handle
    }

    private static func exec(_ db: OpaquePointer, _ sql: String) throws {
        var errMsg: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errMsg)
        if rc != SQLITE_OK {
            let detail = errMsg.map { String(cString: $0) } ?? "code \(rc)"
            if let errMsg { sqlite3_free(errMsg) }
            throw ReportError.invalid("SQLite 操作失败：\(detail)")
        }
    }

    private static func readMeta(_ db: OpaquePointer, key: String) throws -> String? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT value FROM meta WHERE key = ?", -1, &stmt, nil) == SQLITE_OK else {
            return nil
        }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, value: key)
        guard sqlite3_step(stmt) == SQLITE_ROW, let ptr = sqlite3_column_text(stmt, 0) else {
            return nil
        }
        return String(cString: ptr)
    }

    private static func setMeta(_ db: OpaquePointer, key: String, value: String) throws {
        var stmt: OpaquePointer?
        let sql = "INSERT OR REPLACE INTO meta(key, value) VALUES (?, ?)"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw ReportError.invalid("准备 meta 写入失败。")
        }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, value: key)
        bindText(stmt, index: 2, value: value)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw ReportError.invalid("写入 meta 失败。")
        }
    }

    private static func loadExistingStamps(_ db: OpaquePointer) throws -> [String: String] {
        var stmt: OpaquePointer?
        let sql = "SELECT source_path, stamp FROM indexed_files"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw ReportError.invalid("读取索引文件戳失败。")
        }
        defer { sqlite3_finalize(stmt) }
        var map: [String: String] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let path = columnString(stmt, 0), let stamp = columnString(stmt, 1) {
                map[path] = stamp
            }
        }
        return map
    }

    private static func syncFileDocuments(
        _ db: OpaquePointer,
        sourcePath: String,
        docs: [DocumentRow],
        didRebuild: Bool
    ) throws -> Int {
        if didRebuild {
            for doc in docs {
                try insertDocument(db, doc, contentHash: doc.contentHash)
            }
            return docs.count
        }
        let existing = try loadDocumentHashes(db, sourcePath: sourcePath)
        let incomingIDs = Set(docs.map(\.docID))
        for docID in existing.keys where !incomingIDs.contains(docID) {
            try deleteByDocID(db, docID: docID)
        }
        var changedCount = 0
        for doc in docs {
            let hash = doc.contentHash
            if existing[doc.docID] == hash { continue }
            try insertDocument(db, doc, contentHash: hash)
            changedCount += 1
        }
        return changedCount
    }

    private static func loadDocumentHashes(_ db: OpaquePointer, sourcePath: String) throws -> [String: String] {
        var stmt: OpaquePointer?
        let sql = "SELECT doc_id, content_hash FROM documents WHERE source_path = ?"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw ReportError.invalid("读取文档哈希失败。")
        }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, value: sourcePath)
        var hashes: [String: String] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let docID = columnString(stmt, 0), let hash = columnString(stmt, 1) {
                hashes[docID] = hash
            }
        }
        return hashes
    }

    private static func deleteByDocID(_ db: OpaquePointer, docID: String) throws {
        var stmt: OpaquePointer?
        let sql = "DELETE FROM documents WHERE doc_id = ?"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw ReportError.invalid("准备按 doc_id 删除失败。")
        }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, value: docID)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw ReportError.invalid("按 doc_id 删除失败。")
        }
    }

    private static func upsertIndexedFile(_ db: OpaquePointer, sourcePath: String, stamp: String) throws {
        var stmt: OpaquePointer?
        let sql = "INSERT OR REPLACE INTO indexed_files(source_path, stamp) VALUES (?, ?)"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw ReportError.invalid("准备更新索引文件戳失败。")
        }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, value: sourcePath)
        bindText(stmt, index: 2, value: stamp)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw ReportError.invalid("更新索引文件戳失败。")
        }
    }

    private static func deleteIndexedFile(_ db: OpaquePointer, sourcePath: String) throws {
        var stmt: OpaquePointer?
        let sql = "DELETE FROM indexed_files WHERE source_path = ?"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw ReportError.invalid("准备移除索引文件戳失败。")
        }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, value: sourcePath)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw ReportError.invalid("移除索引文件戳失败。")
        }
    }

    private static func deleteBySourcePath(_ db: OpaquePointer, sourcePath: String) throws {
        var stmt: OpaquePointer?
        let sql = "DELETE FROM documents WHERE source_path = ?"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw ReportError.invalid("准备删除陈旧索引失败。")
        }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, value: sourcePath)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw ReportError.invalid("删除陈旧索引失败。")
        }
    }

    private static func insertDocument(_ db: OpaquePointer, _ doc: DocumentRow, contentHash: String) throws {
        let sql = """
        INSERT OR REPLACE INTO documents(
            doc_id, kind, source_path, started_at, ended_at, local_date,
            title, apps, projects, topics, identifiers, references_text,
            generation, evidence, body, stamp, content_hash,
            task_title, pinned, manual_edited
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw ReportError.invalid("准备文档写入失败。")
        }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, value: doc.docID)
        bindText(stmt, index: 2, value: doc.kind)
        bindText(stmt, index: 3, value: doc.sourcePath)
        sqlite3_bind_double(stmt, 4, doc.startedAt)
        sqlite3_bind_double(stmt, 5, doc.endedAt)
        bindText(stmt, index: 6, value: doc.localDate)
        bindText(stmt, index: 7, value: doc.title)
        bindText(stmt, index: 8, value: doc.apps)
        bindText(stmt, index: 9, value: doc.projects)
        bindText(stmt, index: 10, value: doc.topics)
        bindText(stmt, index: 11, value: doc.identifiers)
        bindText(stmt, index: 12, value: doc.referencesText)
        bindText(stmt, index: 13, value: doc.generation)
        bindText(stmt, index: 14, value: doc.evidence)
        bindText(stmt, index: 15, value: doc.body)
        bindText(stmt, index: 16, value: doc.stamp)
        bindText(stmt, index: 17, value: contentHash)
        bindText(stmt, index: 18, value: doc.taskTitle)
        sqlite3_bind_int(stmt, 19, doc.pinned ? 1 : 0)
        sqlite3_bind_int(stmt, 20, doc.manualEdited ? 1 : 0)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw ReportError.invalid("写入检索文档失败。")
        }
    }

    private static func fetchCandidates(
        _ db: OpaquePointer,
        kinds: Set<String>,
        ftsQuery: String?
    ) throws -> [DocumentRow] {
        let placeholders = kinds.map { _ in "?" }.joined(separator: ",")
        let sql: String
        if ftsQuery != nil {
            sql = """
            SELECT d.doc_id, d.kind, d.source_path, d.started_at, d.ended_at, d.local_date,
                   d.title, d.apps, d.projects, d.topics, d.identifiers, d.references_text,
                   d.generation, d.evidence, d.body, d.stamp,
                   d.task_title, d.pinned, d.manual_edited
            FROM documents_fts f
            JOIN documents d ON d.rowid = f.rowid
            WHERE documents_fts MATCH ? AND d.kind IN (\(placeholders))
            """
        } else {
            sql = """
            SELECT doc_id, kind, source_path, started_at, ended_at, local_date,
                   title, apps, projects, topics, identifiers, references_text,
                   generation, evidence, body, stamp,
                   task_title, pinned, manual_edited
            FROM documents
            WHERE kind IN (\(placeholders))
            """
        }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw ReportError.invalid("准备检索查询失败。")
        }
        defer { sqlite3_finalize(stmt) }
        var bindIndex: Int32 = 1
        if let ftsQuery {
            bindText(stmt, index: bindIndex, value: ftsQuery)
            bindIndex += 1
        }
        for kind in kinds.sorted() {
            bindText(stmt, index: bindIndex, value: kind)
            bindIndex += 1
        }
        var rows: [DocumentRow] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            rows.append(DocumentRow(
                docID: columnString(stmt, 0) ?? "",
                kind: columnString(stmt, 1) ?? "",
                sourcePath: columnString(stmt, 2) ?? "",
                startedAt: sqlite3_column_double(stmt, 3),
                endedAt: sqlite3_column_double(stmt, 4),
                localDate: columnString(stmt, 5) ?? "",
                title: columnString(stmt, 6) ?? "",
                apps: columnString(stmt, 7) ?? "",
                projects: columnString(stmt, 8) ?? "",
                topics: columnString(stmt, 9) ?? "",
                identifiers: columnString(stmt, 10) ?? "",
                referencesText: columnString(stmt, 11) ?? "",
                generation: columnString(stmt, 12) ?? "",
                evidence: columnString(stmt, 13) ?? "",
                body: columnString(stmt, 14) ?? "",
                stamp: columnString(stmt, 15) ?? "",
                taskTitle: columnString(stmt, 16) ?? "",
                pinned: sqlite3_column_int(stmt, 17) != 0,
                manualEdited: sqlite3_column_int(stmt, 18) != 0
            ))
        }
        return rows
    }

    private static func bindText(_ stmt: OpaquePointer?, index: Int32, value: String) {
        sqlite3_bind_text(stmt, index, value, -1, sqliteTransient)
    }

    private static func columnString(_ stmt: OpaquePointer?, _ index: Int32) -> String? {
        guard let ptr = sqlite3_column_text(stmt, index) else { return nil }
        return String(cString: ptr)
    }
}
