import Foundation

/// 近期活跃应用与域名摘要，供菜单栏快捷屏蔽和一键清除上次会话使用。
public struct RecentActivityTargets: Sendable, Equatable {
    public struct AppSession: Sendable, Equatable, Identifiable {
        public var id: String { bundleID }
        public var bundleID: String
        public var name: String
        public var start: Date
        public var end: Date
        public var eventCount: Int
    }

    public struct DomainEntry: Sendable, Equatable, Identifiable {
        public var id: String { domain }
        public var domain: String
        public var lastSeen: Date
        public var eventCount: Int
    }

    public var apps: [AppSession]
    public var domains: [DomainEntry]

    public init(apps: [AppSession] = [], domains: [DomainEntry] = []) {
        self.apps = apps
        self.domains = domains
    }

    private struct LightweightEvent: Decodable {
        struct App: Decodable {
            var name: String?
            var bundleIdentifier: String?
        }
        struct Window: Decodable {
            var url: String?
        }
        var timestamp: Date
        var app: App?
        var window: Window?
    }

    public static func load(root: URL, maxSegments: Int = 6, limit: Int = 6) -> Self {
        let segDir = root.appendingPathComponent("segments")
        guard let dirs = try? FileManager.default.contentsOfDirectory(
            at: segDir,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return Self() }

        let recentDirs = dirs
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .compactMap { url in SegmentClock.date(fromSegmentID: url.lastPathComponent).map { ($0, url) } }
            .sorted { $0.0 > $1.0 }
            .prefix(maxSegments)

        let decoder = EventStreamJSON.makeDecoder(acceptingLegacyNumericDates: true)
        var appMap: [String: AppSession] = [:]
        var domainMap: [String: DomainEntry] = [:]
        var previousBundle: String?
        for (_, dir) in recentDirs.reversed() {
            let eventsURL = EventArchive.eventsURL(in: dir)
            _ = try? EventArchive.withReader(at: eventsURL) { handle in
                try EventArchive.forEachLine(in: handle) { lineData, _, _ in
                    guard let record = try? decoder.decode(LightweightEvent.self, from: lineData) else { return }
                    Self.accumulate(record, previousBundle: &previousBundle, appMap: &appMap, domainMap: &domainMap)
                }
            }
        }
        let sortedApps = Array(appMap.values.sorted { $0.end > $1.end }.prefix(limit))
        let sortedDomains = Array(domainMap.values.sorted { $0.lastSeen > $1.lastSeen }.prefix(limit))
        return Self(apps: sortedApps, domains: sortedDomains)
    }

    private static func accumulate(
        _ record: LightweightEvent,
        previousBundle: inout String?,
        appMap: inout [String: AppSession],
        domainMap: inout [String: DomainEntry]
    ) {
        if let bundle = record.app?.bundleIdentifier, !bundle.isEmpty {
            let display = record.app?.name?.isEmpty == false ? (record.app?.name ?? bundle) : bundle
            defer { previousBundle = bundle }
            if previousBundle == bundle, var existing = appMap[bundle] {
                existing.start = min(existing.start, record.timestamp)
                existing.end = max(existing.end, record.timestamp)
                existing.eventCount += 1
                appMap[bundle] = existing
            } else {
                appMap[bundle] = AppSession(
                    bundleID: bundle,
                    name: display,
                    start: record.timestamp,
                    end: record.timestamp,
                    eventCount: 1
                )
            }
        }
        if let urlString = record.window?.url,
           let host = ObservationPolicy.host(from: urlString)?.lowercased() {
            if var existing = domainMap[host] {
                existing.lastSeen = max(existing.lastSeen, record.timestamp)
                existing.eventCount += 1
                domainMap[host] = existing
            } else {
                domainMap[host] = DomainEntry(domain: host, lastSeen: record.timestamp, eventCount: 1)
            }
        }
    }
}
