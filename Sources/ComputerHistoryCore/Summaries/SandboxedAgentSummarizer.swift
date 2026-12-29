import Darwin
import Foundation

/// 可选的只读沙箱 Agent 深度总结后端。
public enum AgentSummaryBackend: String, Codable, Sendable, CaseIterable {
    case pi
    case codex

    public var executableName: String { rawValue }
}

/// 在 macOS `sandbox-exec` 只读沙箱内调用外部 Agent CLI 生成十分钟记忆摘要。
///
/// 该路径默认关闭，仅在用户显式传入 `--agent-backend pi|codex` 时启用；
/// 禁止写入文件系统（除 `/dev/null`）并屏蔽常见隐私目录读取。
public struct SandboxedAgentSummarizer: Sendable {
    public enum SummarizerError: Error, CustomStringConvertible, Equatable {
        case disabledByNoModel
        case disabledByLocalOnly
        case sleepDeferred
        case executableNotFound(String)
        case sandboxUnavailable
        case timedOut(seconds: TimeInterval)
        case nonZeroExit(code: Int32, detail: String)
        case invalidOutput(String)
        case launchFailed(String)

        public var description: String {
            switch self {
            case .disabledByNoModel:
                return "已指定 --no-model，禁止启动 Agent 深度总结。"
            case .disabledByLocalOnly:
                return "当前外发隐私档位禁止启动需要正文的 Agent 深度总结。"
            case .sleepDeferred:
                return "系统处于睡眠或合盖状态，已延后 Agent 总结。"
            case .executableNotFound(let name):
                return "未在 PATH 中找到 \(name) 可执行文件。"
            case .sandboxUnavailable:
                return "未找到 /usr/bin/sandbox-exec，拒绝在无沙箱保护下运行 Agent。"
            case .timedOut(let seconds):
                return "Agent 深度总结超过 \(Int(seconds)) 秒未完成，已终止进程。"
            case .nonZeroExit(let code, let detail):
                return detail.isEmpty ? "Agent 退出码为 \(code)。" : "Agent 退出码为 \(code)：\(detail)"
            case .invalidOutput(let reason):
                return "Agent 输出未通过格式校验：\(reason)"
            case .launchFailed(let detail):
                return "无法启动 Agent 进程：\(detail)"
            }
        }
    }

    public struct Result: Sendable {
        public var markdown: String
        public var usage: DeepSeekClient.Usage?
        public var durationSeconds: Double
    }

    public let backend: AgentSummaryBackend
    public let timeoutSeconds: TimeInterval
    public let executableOverride: URL?
    public let useSandboxExec: Bool
    public let canGenerate: @Sendable () -> Bool

    public static let requiredSections = [
        "### Relevant prior context",
        "### Important non-obvious context about the user",
        "### 本次活动"
    ]

    public static let defaultDeniedReadSuffixes = [
        "Desktop",
        "Documents",
        "Downloads",
        "Library/CloudStorage",
        "Library/Mobile Documents",
        ".ssh",
        ".aws",
        ".gnupg",
        "Library/Keychains"
    ]

    public init(
        backend: AgentSummaryBackend,
        timeoutSeconds: TimeInterval = 120,
        executableOverride: URL? = nil,
        useSandboxExec: Bool = true,
        canGenerate: @escaping @Sendable () -> Bool = { GenerationPowerState.shared.canGenerate }
    ) {
        self.backend = backend
        self.timeoutSeconds = max(0.5, timeoutSeconds)
        self.executableOverride = executableOverride
        self.useSandboxExec = useSandboxExec
        self.canGenerate = canGenerate
    }

    /// 返回针对指定后端硬锁的只读命令行参数列表。
    public static func commandArguments(backend: AgentSummaryBackend, prompt: String) -> [String] {
        switch backend {
        case .pi:
            return [
                "-p", "--no-session", "--no-mcp", "-nc", "-np", "-na",
                "-t", "read,grep,find,ls", "--mode", "json", prompt
            ]
        case .codex:
            return [
                "exec", "--sandbox", "read-only",
                "-c", "project_doc_max_bytes=0", prompt
            ]
        }
    }

    /// 生成只读 SBPL 沙箱策略，仅放行目标段、记忆目录与运行时依赖，并显式拒绝隐私目录与写入。
    public static func generateSBPLProfile(
        allowedReadPaths: [URL],
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> String {
        var lines: [String] = [
            "(version 1)",
            "(allow default)",
            "(deny file-write*)",
            "(allow file-write* (literal \"/dev/null\"))",
            "(deny file-read* (subpath \"\(escapeSBPL(homeDirectory.path))\"))"
        ]
        // 先收敛整个主目录，再单独拒绝关键隐私子目录，确保即使外层放行宽路径也仍受拦截。
        for suffix in defaultDeniedReadSuffixes {
            let path = homeDirectory.appendingPathComponent(suffix).path
            lines.append("(deny file-read* (subpath \"\(escapeSBPL(path))\"))")
        }
        for url in allowedReadPaths {
            lines.append("(allow file-read* (subpath \"\(escapeSBPL(url.standardizedFileURL.path))\"))")
        }
        for suffix in defaultDeniedReadSuffixes {
            let path = homeDirectory.appendingPathComponent(suffix).path
            lines.append("(deny file-read* (subpath \"\(escapeSBPL(path))\"))")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private static func escapeSBPL(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    /// 调用沙箱 Agent 生成并通过校验后返回记忆正文。
    public func summarize(
        prompt: String,
        segmentDirectory: URL,
        memoriesDirectory: URL,
        recordingRoot: URL,
        segmentID: String,
        noModel: Bool = false
    ) throws -> Result {
        guard !noModel else { throw SummarizerError.disabledByNoModel }
        guard canGenerate() else { throw SummarizerError.sleepDeferred }

        let privacyLevel = try SummarySettings.load(root: recordingRoot).outboundPrivacyLevel
        guard privacyLevel.permitsBody else {
            throw SummarizerError.disabledByLocalOnly
        }
        let executable = try resolveExecutable()
        let rawRedaction = try CollectorConfig.load(rootDirectory: recordingRoot).redaction
        let redactor = SensitiveTextRedactor(config: .init(
            enabled: true,
            customRules: rawRedaction.customRules,
            strictCardLuhn: rawRedaction.strictCardLuhn
        ))
        let redactedPrompt: String
        if privacyLevel == .unredactedFull {
            redactedPrompt = prompt
        } else {
            guard let redactedPromptResult = redactor.redactWithCount(prompt) else {
                throw SummarizerError.invalidOutput("敏感词脱敏配置无效，已拒绝向 Agent 发送内容。")
            }
            redactedPrompt = redactedPromptResult.text
        }

        var profileURL: URL?
        defer {
            if let profileURL {
                try? FileManager.default.removeItem(at: profileURL)
            }
        }

        let launchURL: URL
        let arguments: [String]
        let agentArgs = Self.commandArguments(backend: backend, prompt: redactedPrompt)
        if useSandboxExec {
            let sandboxBinary = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
            guard FileManager.default.isExecutableFile(atPath: sandboxBinary.path) else {
                throw SummarizerError.sandboxUnavailable
            }
            let resolvedExecutable = executable.resolvingSymlinksInPath()
            var allowed: [URL] = [
                segmentDirectory,
                memoriesDirectory,
                executable.deletingLastPathComponent()
            ]
            let resolvedParent = resolvedExecutable.deletingLastPathComponent()
            if resolvedParent.standardizedFileURL.path != executable.deletingLastPathComponent().standardizedFileURL.path {
                allowed.append(resolvedParent)
            }
            let profile = Self.generateSBPLProfile(allowedReadPaths: allowed)
            let tmp = FileManager.default.temporaryDirectory
                .appendingPathComponent("ch-agent-\(UUID().uuidString).sb")
            try profile.write(to: tmp, atomically: true, encoding: .utf8)
            chmod(tmp.path, 0o600)
            profileURL = tmp
            launchURL = sandboxBinary
            arguments = ["-f", tmp.path, resolvedExecutable.path] + agentArgs
        } else {
            launchURL = executable
            arguments = agentArgs
        }

        let startedAt = Date()
        let rawOutput = try runProcess(launchURL: launchURL, arguments: arguments)
        let duration = Date().timeIntervalSince(startedAt)

        let extracted = Self.extractTextAndUsage(from: rawOutput, backend: backend)
        let sanitized: String
        if privacyLevel == .unredactedFull {
            sanitized = extracted.text
        } else {
            guard let sanitizedResult = redactor.redactWithCount(extracted.text) else {
                throw SummarizerError.invalidOutput("敏感词脱敏配置无效，已拒绝写入输出。")
            }
            sanitized = sanitizedResult.text
        }
        let validated = try Self.validateMemoryMarkdown(sanitized)

        recordRequest(
            root: recordingRoot,
            segmentID: segmentID,
            startedAt: startedAt,
            duration: duration,
            prompt: redactedPrompt,
            output: validated,
            usage: extracted.usage
        )
        return Result(markdown: validated, usage: extracted.usage, durationSeconds: duration)
    }

    /// 针对指定已封口段运行沙箱 Agent 并将校验后的记忆写入 `memoriesDirectory`。
    public func generateSegment(
        segmentID: String,
        generator: MemoryGenerator,
        root: URL,
        memoriesDirectory: URL,
        noChain: Bool = false
    ) throws -> MemoryGenerator.Outcome {
        let segmentDir = root.appendingPathComponent("segments").appendingPathComponent(segmentID)
        let eventsURL = EventArchive.eventsURL(in: segmentDir)
        let (events, damage) = try EventArchive.readSegment(at: eventsURL)
        guard !events.isEmpty else {
            throw MemoryGenerator.GenerateError.noEvents(segmentID: segmentID)
        }
        let digest = SegmentDigest.make(events: events, segmentID: segmentID)
        let previous = noChain ? nil : generator.previousMemoryPath(before: segmentID)
        let evidence = ActivityEvidence.material(events: events, segmentID: segmentID)
        let prompt = """
        \(MemoryGenerator.systemPrompt)

        请仅依据以下观察材料总结本段活动：
        时段：\(segmentID)，应用：\(digest.applications.joined(separator: ", "))，事件数：\(digest.eventCount)。
        \(evidence)
        """
        let result = try summarize(
            prompt: prompt,
            segmentDirectory: segmentDir,
            memoriesDirectory: memoriesDirectory,
            recordingRoot: root,
            segmentID: segmentID
        )
        try FileManager.default.createDirectory(at: memoriesDirectory, withIntermediateDirectories: true)
        let memoryURL = memoriesDirectory.appendingPathComponent(MemoryWriter.fileName(segmentID: segmentID))
        let entities = ActivityEntities.extract(events: events, digest: digest, summaryText: result.markdown)
        let markdown = MemoryWriter.render(
            digest: digest,
            eventsPath: eventsURL.path,
            previousMemoryPath: previous,
            enrichment: result.markdown,
            evidenceMaterial: evidence,
            integrityNote: damage?.description,
            entities: entities
        )
        try markdown.write(to: memoryURL, atomically: true, encoding: .utf8)
        return MemoryGenerator.Outcome(
            segmentID: segmentID,
            memoryURL: memoryURL,
            usedModel: true,
            usage: result.usage
        )
    }

    /// 校验输出是否包含全部 3 个必需 Markdown 小节且长度合理。
    public static func validateMemoryMarkdown(_ text: String) throws -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw SummarizerError.invalidOutput("输出为空。")
        }
        guard trimmed.count <= 24_000 else {
            throw SummarizerError.invalidOutput("输出超出 24000 字符上限。")
        }
        for section in requiredSections where !trimmed.contains(section) {
            throw SummarizerError.invalidOutput("缺少必需小节：\(section)")
        }
        return trimmed
    }

    /// 从 `pi --mode json` 或纯文本输出中提取最终摘要文本与可选 token 用量。
    public static func extractTextAndUsage(
        from raw: String,
        backend: AgentSummaryBackend
    ) -> (text: String, usage: DeepSeekClient.Usage?) {
        guard backend == .pi else {
            return (raw, nil)
        }
        let lines = raw.split(whereSeparator: \.isNewline).map(String.init)
        var textParts: [String] = []
        var promptTokens = 0
        var completionTokens = 0
        var sawUsage = false
        var sawJSON = false

        for line in lines {
            guard let data = line.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                continue
            }
            sawJSON = true
            if let text = extractJSONText(from: object) {
                textParts.append(text)
            }
            if let usage = extractJSONUsage(from: object) {
                promptTokens = max(promptTokens, usage.promptTokens)
                completionTokens = max(completionTokens, usage.completionTokens)
                sawUsage = true
            }
        }
        let usage = sawUsage
            ? DeepSeekClient.Usage(
                promptTokens: promptTokens,
                completionTokens: completionTokens,
                totalTokens: promptTokens + completionTokens,
                reasoningTokens: 0
            )
            : nil
        if sawJSON {
            let joined = textParts.last ?? textParts.joined(separator: "\n")
            return (joined, usage)
        }
        return (raw, nil)
    }

    private static func extractJSONText(from object: [String: Any]) -> String? {
        if let result = object["result"] as? String, !result.isEmpty { return result }
        if let text = object["text"] as? String, !text.isEmpty { return text }
        if let content = object["content"] as? String, !content.isEmpty { return content }
        if let message = object["message"] as? [String: Any],
           let content = message["content"] as? String, !content.isEmpty {
            return content
        }
        return nil
    }

    private static func extractJSONUsage(from object: [String: Any]) -> DeepSeekClient.Usage? {
        guard let usage = object["usage"] as? [String: Any] else { return nil }
        let input = (usage["input_tokens"] as? Int) ?? (usage["prompt_tokens"] as? Int) ?? 0
        let output = (usage["output_tokens"] as? Int) ?? (usage["completion_tokens"] as? Int) ?? 0
        guard input > 0 || output > 0 else { return nil }
        return DeepSeekClient.Usage(
            promptTokens: input,
            completionTokens: output,
            totalTokens: input + output,
            reasoningTokens: 0
        )
    }

    private func resolveExecutable() throws -> URL {
        if let executableOverride {
            guard FileManager.default.isExecutableFile(atPath: executableOverride.path) else {
                throw SummarizerError.executableNotFound(executableOverride.path)
            }
            return executableOverride
        }
        let searchPaths = (ProcessInfo.processInfo.environment["PATH"] ?? "")
            .split(separator: ":")
            .map(String.init)
            + ["/opt/homebrew/bin", "/usr/local/bin"]
        for dir in searchPaths where !dir.isEmpty {
            let candidate = URL(fileURLWithPath: dir).appendingPathComponent(backend.executableName)
            if FileManager.default.isExecutableFile(atPath: candidate.path) {
                return candidate
            }
        }
        throw SummarizerError.executableNotFound(backend.executableName)
    }

    private func runProcess(launchURL: URL, arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = launchURL
        process.arguments = arguments
        process.currentDirectoryURL = FileManager.default.temporaryDirectory
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        process.standardInput = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            throw SummarizerError.launchFailed(error.localizedDescription)
        }

        var outData = Data()
        var errData = Data()
        let stdout = stdoutPipe.fileHandleForReading.fileDescriptor
        let stderrFD = stderrPipe.fileHandleForReading.fileDescriptor
        guard fcntl(stdout, F_SETFL, O_NONBLOCK) == 0, fcntl(stderrFD, F_SETFL, O_NONBLOCK) == 0 else {
            terminate(process)
            throw SummarizerError.launchFailed("无法设置非阻塞管道")
        }
        let deadline = ProcessInfo.processInfo.systemUptime + timeoutSeconds
        while process.isRunning {
            if !canGenerate() {
                terminate(process)
                throw SummarizerError.sleepDeferred
            }
            if ProcessInfo.processInfo.systemUptime >= deadline {
                terminate(process)
                throw SummarizerError.timedOut(seconds: timeoutSeconds)
            }
            let received = drain(stdout, into: &outData, limit: Int.max)
            let errors = drain(stderrFD, into: &errData, limit: 4096)
            if !received && !errors { Thread.sleep(forTimeInterval: 0.01) }
        }

        while drain(stdout, into: &outData, limit: Int.max) {}
        while drain(stderrFD, into: &errData, limit: 4096) {}
        let output = String(data: outData, encoding: .utf8) ?? ""
        let stderr = String(data: errData, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if process.terminationStatus != 0 {
            throw SummarizerError.nonZeroExit(code: process.terminationStatus, detail: String(stderr.prefix(400)))
        }
        return output
    }

    private func drain(_ fd: Int32, into data: inout Data, limit: Int) -> Bool {
        var bytes = [UInt8](repeating: 0, count: 65536)
        let count = read(fd, &bytes, bytes.count)
        guard count > 0 else { return false }
        data.append(contentsOf: bytes.prefix(min(count, limit - data.count)))
        return true
    }

    private func terminate(_ process: Process) {
        let pid = process.processIdentifier
        if process.isRunning {
            kill(pid, SIGTERM)
        }
        let graceEnd = ProcessInfo.processInfo.systemUptime + 0.5
        while process.isRunning && ProcessInfo.processInfo.systemUptime < graceEnd {
            Thread.sleep(forTimeInterval: 0.02)
        }
        if process.isRunning {
            kill(pid, SIGKILL)
        }
        process.waitUntilExit()
    }

    private func recordRequest(
        root: URL,
        segmentID: String,
        startedAt: Date,
        duration: Double,
        prompt: String,
        output: String,
        usage: DeepSeekClient.Usage?
    ) {
        let request = ModelRequest(
            id: UUID().uuidString,
            startedAt: startedAt,
            finishedAt: Date(),
            model: backend.rawValue,
            endpoint: "sandbox-exec:\(backend.rawValue)",
            task: "10min",
            sources: [segmentID],
            status: "success",
            system: "sandboxed-agent:\(backend.rawValue)",
            input: prompt,
            output: output,
            usage: usage,
            durationSeconds: duration
        )
        try? request.save(root: root)
    }
}
