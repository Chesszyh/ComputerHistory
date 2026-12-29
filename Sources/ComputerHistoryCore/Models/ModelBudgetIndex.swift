import Foundation
import Darwin
import CryptoKit

enum ModelBudgetIndex {
    struct Totals: Equatable {
        var daily: Double = 0
        var monthly: Double = 0
    }

    public struct Snapshot: Sendable, Equatable {
        public var dailyCost: Double = 0
        public var monthlyCost: Double = 0
        public var dailyTokens: Int = 0
        public var monthlyTokens: Int = 0
        public var dailyRequests: Int = 0
        public var monthlyRequests: Int = 0
        var dailyIncomparable = false
        var monthlyIncomparable = false
        public var dailyUnknownCostCount: Int = 0
        public var consecutiveUnknownCostCount: Int = 0

        public init() {}
    }

    private struct Fingerprint: Codable, Equatable {
        let device: Int32
        let inode: UInt64
        let size: Int64
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
        let changedSeconds: Int
        let changedNanoseconds: Int

        init?(_ file: URL) {
            var info = stat()
            guard stat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
            device = info.st_dev
            inode = info.st_ino
            size = info.st_size
            modifiedSeconds = info.st_mtimespec.tv_sec
            modifiedNanoseconds = info.st_mtimespec.tv_nsec
            // In-place edits can restore mtime and keep the original file length.
            changedSeconds = info.st_ctimespec.tv_sec
            changedNanoseconds = info.st_ctimespec.tv_nsec
        }
    }

    private struct Charge: Codable {
        struct Pricing: Codable { let currency: String }
        struct Usage: Codable { let totalTokens: Int }
        let startedAt: Date
        let pricing: Pricing?
        let estimatedCost: Double?
        let budgetEstimate: Double?
        let costCurrency: String?
        let usage: Usage?
        let status: String?
    }

    private struct Entry: Codable {
        let fingerprint: Fingerprint
        let charge: Charge
    }

    static func fileURL(root: URL) -> URL {
        ModelRequest.ledgerDirectory(root: root).appendingPathComponent(".budget-index-v2")
    }

    static func totals(root: URL, currency: String, at started: Date,
                       calendar: Calendar = .current) throws -> Totals {
        let snap = try snapshot(root: root, currency: currency, at: started, calendar: calendar)
        return Totals(daily: snap.dailyCost, monthly: snap.monthlyCost)
    }

    public static func snapshot(
        root: URL,
        currency: String?,
        at started: Date,
        calendar: Calendar = .current
    ) throws -> Snapshot {
        try ModelRequest.withLedgerLock(root: root) {
            try snapshotLocked(root: root, currency: currency, at: started, calendar: calendar)
        }
    }

    static func snapshotLocked(root: URL, currency: String?, at started: Date,
                               calendar: Calendar = .current) throws -> Snapshot {
        let dir = ModelRequest.ledgerDirectory(root: root)
        let files: [(name: String, url: URL)]
        do {
            files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "json" }
                .map { (name: $0.lastPathComponent, url: $0) }
                .sorted { $0.name < $1.name }
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return Snapshot()
        } catch {
            throw ModelSettings.SettingsError.invalid("无法核对总结预算，请检查请求台账目录 requests/。")
        }

        let indexURL = fileURL(root: root)
        let cached = load(at: indexURL)
        let decoder = EventStreamJSON.makeDecoder(acceptingLegacyNumericDates: true)
        var entries = cached ?? [:]
        var changed = cached?.count != files.count
        var result = Snapshot()
        let day = calendar.dateInterval(of: .day, for: started)
        let month = calendar.dateInterval(of: .month, for: started)
        var completedForStreak: [(date: Date, unknown: Bool)] = []

        for (name, file) in files {
            guard let fingerprint = Fingerprint(file) else { throw ledgerError(file) }
            let entry: Entry
            if let existing = entries[name], existing.fingerprint == fingerprint {
                entry = existing
            } else {
                do {
                    let charge = try autoreleasepool {
                        try decoder.decode(Charge.self, from: Data(contentsOf: file))
                    }
                    guard Fingerprint(file) == fingerprint else { throw ledgerError(file) }
                    entry = Entry(fingerprint: fingerprint, charge: charge)
                    entries[name] = entry
                    changed = true
                } catch { throw ledgerError(file) }
            }
            let charge = entry.charge
            let date = charge.startedAt
            let effectiveCurrency = charge.costCurrency ?? charge.pricing?.currency
            let amount = currency == nil || effectiveCurrency == currency
                ? charge.estimatedCost : (charge.pricing?.currency == currency ? charge.budgetEstimate : nil)
            let tokens = charge.usage?.totalTokens ?? 0
            let inDay = day.map { date >= $0.start && date < $0.end } ?? false
            let inMonth = month.map { date >= $0.start && date < $0.end } ?? false

            if amount == nil, charge.estimatedCost != nil, currency != nil {
                if inDay { result.dailyIncomparable = true }
                if inMonth { result.monthlyIncomparable = true }
            }
            if inDay {
                result.dailyRequests += 1
                result.dailyTokens += tokens
                if amount == nil && charge.status != "running" {
                    result.dailyUnknownCostCount += 1
                }
            }
            if inMonth {
                result.monthlyRequests += 1
                result.monthlyTokens += tokens
            }
            if currency != nil, let amount {
                if inDay { result.dailyCost += amount }
                if inMonth { result.monthlyCost += amount }
            }
            if charge.status != "running" {
                completedForStreak.append((date, amount == nil))
            }
        }
        for charge in completedForStreak.sorted(by: { $0.date > $1.date }) {
            if charge.unknown {
                result.consecutiveUnknownCostCount += 1
            } else {
                break
            }
        }
        if changed {
            if entries.count > files.count {
                let names = Set(files.map(\.name))
                entries = entries.filter { names.contains($0.key) }
            }
            // 即使缓存文件落盘失败，已校验的统计快照仍可安全返回。
            try? save(entries, at: indexURL)
        }
        return result
    }

    private static func load(at url: URL) -> [String: Entry]? {
        guard let data = try? Data(contentsOf: url), data.count >= SHA256.Digest.byteCount else { return nil }
        let payload = data.dropFirst(SHA256.Digest.byteCount)
        // A small integrity check avoids re-reading ledger bodies to verify otherwise decodable amounts.
        guard data.prefix(SHA256.Digest.byteCount).elementsEqual(SHA256.hash(data: payload)) else { return nil }
        return try? JSONDecoder().decode([String: Entry].self, from: payload)
    }

    private static func save(_ entries: [String: Entry], at url: URL) throws {
        let payload = try JSONEncoder().encode(entries)
        var data = Data(SHA256.hash(data: payload))
        data.append(payload)
        try data.write(to: url, options: .atomic)
    }

    private static func ledgerError(_ file: URL) -> ModelSettings.SettingsError {
        .invalid("无法核对总结预算，请检查请求台账文件 \(file.lastPathComponent)。")
    }

    /// 清理已删除请求文件对应的预算索引条目（调用方须已持有 `ModelRequest.withLedgerLock`）。
    static func pruneRemovedEntries(root: URL, removedFileNames: Set<String>) {
        guard !removedFileNames.isEmpty else { return }
        let indexURL = fileURL(root: root)
        guard var entries = load(at: indexURL) else { return }
        let before = entries.count
        for name in removedFileNames {
            entries.removeValue(forKey: name)
        }
        guard entries.count != before else { return }
        try? save(entries, at: indexURL)
    }
}
