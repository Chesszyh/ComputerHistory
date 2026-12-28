import Darwin
import Foundation

/// GitHub 私有仓库备份开关、频率与目标仓库标识（`backup.json`）。
public struct BackupSettings: Codable, Sendable {
    public enum Frequency: String, Codable, CaseIterable, Sendable, Equatable {
        case hourly = "hourly"
        case everySixHours = "6h"
        case daily = "daily"
        case weekly = "weekly"
        case manual = "manual"

        public var label: String {
            switch self {
            case .hourly: return "每小时"
            case .everySixHours: return "每 6 小时"
            case .daily: return "每天"
            case .weekly: return "每周"
            case .manual: return "仅手动"
            }
        }
    }

    public var repository: String
    public var enabled: Bool
    public var frequency: Frequency

    public init(repository: String, enabled: Bool = true, frequency: Frequency = .daily) {
        self.repository = repository
        self.enabled = enabled
        self.frequency = frequency
    }

    private enum CodingKeys: String, CodingKey {
        case repository, enabled, frequency
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        repository = try values.decode(String.self, forKey: .repository)
        enabled = try values.decode(Bool.self, forKey: .enabled)
        frequency = try values.decodeIfPresent(Frequency.self, forKey: .frequency) ?? .daily
    }

    /// 判断自动备份是否因未到下一周期而应跳过（换仓库或上次失败时由调用方绕过）。
    public func shouldSkipAutomaticSync(
        lastSuccess: Date?,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> Bool {
        if frequency == .manual { return true }
        guard let lastSuccess else { return false }
        switch frequency {
        case .manual:
            return true
        case .hourly:
            return now.timeIntervalSince(lastSuccess) < 3_600
        case .everySixHours:
            return now.timeIntervalSince(lastSuccess) < 6 * 3_600
        case .daily:
            return calendar.isDate(lastSuccess, inSameDayAs: now)
        case .weekly:
            var weeklyCalendar = Calendar(identifier: .gregorian)
            weeklyCalendar.timeZone = calendar.timeZone
            weeklyCalendar.firstWeekday = 2
            return weeklyCalendar.isDate(lastSuccess, equalTo: now, toGranularity: .weekOfYear)
        }
    }

    public func validate() throws {
        let pattern = #"^[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9_.-]+$"#
        guard repository.range(of: pattern, options: .regularExpression) != nil else {
            throw ReportError.invalid("backup.json 的 repository 应为 owner/repository。")
        }
    }

    public static func load(root: URL) throws -> Self? {
        let file = root.appendingPathComponent("backup.json")
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        do {
            let settings = try JSONDecoder().decode(Self.self, from: Data(contentsOf: file))
            try settings.validate()
            return settings
        } catch {
            throw ReportError.invalid("backup.json 无效：\(error)。请在设置的备份页修正配置。")
        }
    }

    public func save(root: URL) throws {
        try validate()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try JSONEncoder().encode(self).write(to: root.appendingPathComponent("backup.json"), options: .atomic)
    }
}

/// 最近一次 GitHub 备份同步的远端确认提交与错误信息（`backup-status.json`）。
public struct BackupStatus: Codable, Sendable {
    public var lastSuccess: Date?
    public var repository: String?
    public var commit: String?
    public var error: String?

    public static func load(root: URL) -> Self {
        let file = root.appendingPathComponent("backup-status.json")
        let decoder = EventStreamJSON.makeDecoder(acceptingLegacyNumericDates: true)
        guard let data = try? Data(contentsOf: file),
              let decoded = try? decoder.decode(Self.self, from: data) else {
            return Self()
        }
        return decoded
    }

    func save(root: URL) throws {
        let file = root.appendingPathComponent("backup-status.json")
        let encoded = try EventStreamJSON.makeEncoder(preservingSubseconds: true).encode(self)
        try encoded.write(to: file, options: .atomic)
    }
}

/// 受监督生命周期托管的本机外部命令（`git` / `gh`）执行器。
public enum LocalCommand {
    public static func executable(_ name: String) throws -> URL {
        if name.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: name) {
            return URL(fileURLWithPath: name)
        }
        let envPaths = (ProcessInfo.processInfo.environment["PATH"] ?? "")
            .split(separator: ":")
            .map(String.init)
        let searchPaths = envPaths + ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"]
        let match = searchPaths
            .map { $0 + "/" + name }
            .first { FileManager.default.isExecutableFile(atPath: $0) }
        guard let path = match else {
            throw ReportError.invalid("找不到 \(name)。请安装后重新运行。")
        }
        return URL(fileURLWithPath: path)
    }

    @discardableResult
    public static func run(
        _ name: String,
        _ arguments: [String],
        directory: URL? = nil,
        timeout: TimeInterval = 120,
        cancelled: () -> Bool = { false }
    ) throws -> String {
        let process = Process()
        process.executableURL = try executable(name)
        process.arguments = arguments
        let handle = try SupervisedLifetime.prepareHelper { try temporaryOutput() }
        defer { try? handle.close() }
        process.currentDirectoryURL = directory
        process.standardOutput = handle
        process.standardError = handle
        process.standardInput = FileHandle.nullDevice

        var environment = ProcessInfo.processInfo.environment
        environment["GIT_TERMINAL_PROMPT"] = "0"
        environment["GH_PROMPT_DISABLED"] = "1"
        environment["PATH"] = (environment["PATH"] ?? "/usr/bin:/bin") + ":/opt/homebrew/bin:/usr/local/bin"
        process.environment = environment

        return try SupervisedLifetime.withHelper(process) {
            let deadline = Date().addingTimeInterval(timeout)
            while process.isRunning && Date() < deadline && !cancelled() {
                Thread.sleep(forTimeInterval: 0.05)
            }
            if process.isRunning {
                process.terminate()
                let grace = Date().addingTimeInterval(2)
                while process.isRunning && Date() < grace {
                    Thread.sleep(forTimeInterval: 0.05)
                }
                if process.isRunning {
                    kill(process.processIdentifier, SIGKILL)
                }
                process.waitUntilExit()
                if cancelled() { throw CancellationError() }
                throw ReportError.invalid("\(name)执行超时，请检查网络后重试。")
            }
            process.waitUntilExit()
            try handle.seek(toOffset: 0)
            guard let text = String(data: try handle.readToEnd() ?? Data(), encoding: .utf8) else {
                throw CocoaError(.fileReadInapplicableStringEncoding)
            }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard process.terminationStatus == 0 else {
                throw ReportError.invalid("\(name)失败：\(trimmed)")
            }
            return trimmed
        }
    }

    private static func temporaryOutput() throws -> FileHandle {
        let template = FileManager.default.temporaryDirectory
            .appendingPathComponent("computer-history-command.XXXXXX")
        var path = Array(template.path.utf8CString)
        let fd = mkostemp(&path, O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        // 监督进程可能在栈展开前结束当前辅助进程，创建后立即 unlink 以免残留临时文件。
        guard unlink(&path) == 0 else {
            let failure = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            close(fd)
            throw failure
        }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }
}

/// 将整理后的便携导出（`archive/activities|daily|weekly`）增量同步至独立的 GitHub 私有仓库。
public struct GitHubBackup {
    public let root: URL

    public init(root: URL) {
        self.root = root
    }

    @discardableResult
    public func sync(
        automatic: Bool = false,
        now: Date = Date(),
        pruneRemovedArchives: Bool = false
    ) throws -> BackupStatus {
        guard let settings = try BackupSettings.load(root: root), settings.enabled else {
            if automatic { return BackupStatus.load(root: root) }
            throw ReportError.invalid("请先设置 GitHub 私有备份仓库并启用备份。")
        }
        guard let lock = ProcessLock(url: GenerationLock.lockURL("backup", root: root)) else {
            throw ReportError.invalid("备份正在运行，请稍后查看结果。")
        }
        defer { lock.release() }

        var status = BackupStatus.load(root: root)
        if automatic {
            if settings.frequency == .manual {
                return status
            }
            if status.repository == settings.repository,
               status.error == nil,
               settings.shouldSkipAutomaticSync(lastSuccess: status.lastSuccess, now: now) {
                return status
            }
        }

        do {
            let visibility = try LocalCommand.run("gh", ["api", "repos/\(settings.repository)", "--jq", ".private"])
            guard visibility == "true" else {
                throw ReportError.invalid("\(settings.repository)不是私有仓库，未上传。请选用独立的私有数据仓库。")
            }
            try ActivityExport.refresh(root: root)

            let checkout = root.appendingPathComponent(".github-backup/\(settings.repository)")
            let httpsRemote = "https://github.com/\(settings.repository).git"
            let sshRemote = "git@github.com:\(settings.repository).git"
            if !FileManager.default.fileExists(atPath: checkout.appendingPathComponent(".git").path) {
                try FileManager.default.createDirectory(
                    at: checkout.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try LocalCommand.run("gh", ["repo", "clone", settings.repository, checkout.path])
            }
            let actual = try LocalCommand.run("git", ["remote", "get-url", "origin"], directory: checkout)
            guard [httpsRemote, sshRemote].contains(actual) else {
                throw ReportError.invalid("备份目录的 origin 与设置不符，请检查 \(checkout.path)。")
            }

            let branch = try LocalCommand.run("git", ["symbolic-ref", "--short", "HEAD"], directory: checkout)
            let credentialArgs = ["-c", "credential.helper=", "-c", "credential.helper=!gh auth git-credential"]
            try LocalCommand.run("git", credentialArgs + ["fetch", "origin"], directory: checkout)
            let remoteRef = "refs/remotes/origin/\(branch)"
            let refs = try LocalCommand.run("git", ["for-each-ref", "--format=%(refname)", remoteRef], directory: checkout)
            if !refs.isEmpty {
                try LocalCommand.run("git", ["merge", "--ff-only", "origin/\(branch)"], directory: checkout)
            }

            let prunedRemoteFiles = try mirrorExports(
                from: root.appendingPathComponent("exports"),
                to: checkout.appendingPathComponent("archive"),
                allowPrune: pruneRemovedArchives && !automatic
            )
            let commit = try commitAndPushArchive(
                checkout: checkout,
                repository: settings.repository,
                branch: branch,
                credentialArgs: credentialArgs,
                allowPrune: pruneRemovedArchives && !automatic,
                prunedRemoteFiles: prunedRemoteFiles
            )
            status = BackupStatus(lastSuccess: now, repository: settings.repository, commit: commit, error: nil)
            try status.save(root: root)
            return status
        } catch {
            status.error = String(describing: error)
            try status.save(root: root)
            throw error
        }
    }

    private func mirrorExports(from source: URL, to destination: URL, allowPrune: Bool) throws -> Bool {
        var prunedRemoteFiles = false
        for folder in ["activities", "daily", "weekly"] {
            let dir = source.appendingPathComponent(folder)
            var liveNames = Set<String>()
            if FileManager.default.fileExists(atPath: dir.path) {
                let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
                for file in files where file.pathExtension == "md" {
                    liveNames.insert(file.lastPathComponent)
                    let target = destination.appendingPathComponent(folder).appendingPathComponent(file.lastPathComponent)
                    try ActivityExport.write(String(contentsOf: file, encoding: .utf8), to: target)
                }
            }
            if allowPrune {
                let targetDir = destination.appendingPathComponent(folder)
                guard FileManager.default.fileExists(atPath: targetDir.path) else { continue }
                let existing = try FileManager.default.contentsOfDirectory(at: targetDir, includingPropertiesForKeys: nil)
                for file in existing where file.pathExtension == "md" && !liveNames.contains(file.lastPathComponent) {
                    try FileManager.default.removeItem(at: file)
                    prunedRemoteFiles = true
                }
            }
        }
        guard FileManager.default.fileExists(atPath: destination.path) || prunedRemoteFiles else {
            throw ReportError.invalid("尚无可备份的文本，请先生成记忆。")
        }
        return prunedRemoteFiles
    }

    private func commitAndPushArchive(
        checkout: URL,
        repository: String,
        branch: String,
        credentialArgs: [String],
        allowPrune: Bool,
        prunedRemoteFiles: Bool
    ) throws -> String {
        let existingDirs = ["archive/activities", "archive/daily", "archive/weekly"].filter { item in
            FileManager.default.fileExists(atPath: checkout.appendingPathComponent(item).path)
        }
        guard !existingDirs.isEmpty else {
            throw ReportError.invalid("尚无可备份的文本，请先生成记忆。")
        }
        let addPrefix = allowPrune ? ["add", "-A", "--"] : ["add", "--"]
        try LocalCommand.run("git", addPrefix + existingDirs, directory: checkout)
        let staged = try LocalCommand.run("git", ["diff", "--cached", "--name-only"], directory: checkout)
        if !staged.isEmpty {
            guard staged.split(separator: "\n").allSatisfy({ $0.hasPrefix("archive/") }) else {
                throw ReportError.invalid("备份目录存在其他已暂存文件，请先检查 \(checkout.path)。")
            }
            let commitMessage = prunedRemoteFiles
                ? "Sync local history deletions to archive"
                : "Archive activity summaries"
            let commitArgs = [
                "-c", "user.name=ComputerHistory",
                "-c", "user.email=computer-history@users.noreply.github.com",
                "commit", "-m", commitMessage,
            ]
            try LocalCommand.run("git", commitArgs, directory: checkout)
        }
        let pushArgs = credentialArgs + ["-c", "push.followTags=false", "push", "origin", "HEAD:refs/heads/\(branch)"]
        try LocalCommand.run("git", pushArgs, directory: checkout)
        let commit = try LocalCommand.run("git", ["rev-parse", "HEAD"], directory: checkout)
        let refEndpoint = "repos/\(repository)/git/ref/heads/\(branch)"
        let remoteTip = try LocalCommand.run("gh", ["api", refEndpoint, "--jq", ".object.sha"])
        guard commit == remoteTip else {
            throw ReportError.invalid("远端提交与本地备份不一致，请重试。")
        }
        return commit
    }
}
