import XCTest
@testable import ComputerHistoryCore

final class SandboxedAgentSummarizerTests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agent-sum-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func testSBPLProfileDeniesWritesAndSensitiveDirectories() {
        let home = URL(fileURLWithPath: "/Users/tester")
        let seg = URL(fileURLWithPath: "/Users/tester/.computer-history/segments/2026-12-27T10-00-00Z")
        let mem = URL(fileURLWithPath: "/Users/tester/.computer-history/memories")
        let profile = SandboxedAgentSummarizer.generateSBPLProfile(
            allowedReadPaths: [seg, mem],
            homeDirectory: home
        )

        XCTAssertTrue(profile.contains("(deny file-write*)"))
        XCTAssertTrue(profile.contains("(allow file-write* (literal \"/dev/null\"))"))
        XCTAssertTrue(profile.contains("(allow file-read* (subpath \"\(seg.path)\"))"))
        XCTAssertTrue(profile.contains("(allow file-read* (subpath \"\(mem.path)\"))"))
        for suffix in SandboxedAgentSummarizer.defaultDeniedReadSuffixes {
            let denied = home.appendingPathComponent(suffix).path
            XCTAssertTrue(profile.contains("(deny file-read* (subpath \"\(denied)\"))"), "缺少拒绝规则：\(suffix)")
        }
    }

    func testCommandArgumentsAreHardLockedReadOnly() {
        let piArgs = SandboxedAgentSummarizer.commandArguments(backend: .pi, prompt: "hello")
        XCTAssertTrue(piArgs.contains("--no-session"))
        XCTAssertTrue(piArgs.contains("--no-mcp"))
        XCTAssertTrue(piArgs.contains("read,grep,find,ls"))
        XCTAssertTrue(piArgs.contains("json"))
        XCTAssertEqual(piArgs.last, "hello")

        let codexArgs = SandboxedAgentSummarizer.commandArguments(backend: .codex, prompt: "hello")
        XCTAssertEqual(Array(codexArgs.prefix(5)), ["exec", "--sandbox", "read-only", "-c", "project_doc_max_bytes=0"])
        XCTAssertEqual(codexArgs.last, "hello")
    }

    func testMockPiScriptValidatesMarkdownAndRejectsBadOutputAndSleepAndTimeout() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let seg = root.appendingPathComponent("segments/s1")
        let mem = root.appendingPathComponent("memories")
        try FileManager.default.createDirectory(at: seg, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: mem, withIntermediateDirectories: true)

        let validScript = root.appendingPathComponent("mock-pi-ok.sh")
        let validBody = """
        #!/bin/sh
        cat <<'EOF'
        {"text":"### Relevant prior context\\n无此前记录。\\n\\n### Important non-obvious context about the user\\n- 本段不足以归纳稳定特征。\\n\\n### 本次活动\\n- **整理文档**：你更新了发布说明。","usage":{"input_tokens":120,"output_tokens":45}}
        EOF
        """
        try validBody.write(to: validScript, atomically: true, encoding: .utf8)
        chmod(validScript.path, 0o755)

        let okSummarizer = SandboxedAgentSummarizer(
            backend: .pi,
            timeoutSeconds: 5,
            executableOverride: validScript,
            useSandboxExec: false,
            canGenerate: { true }
        )
        let result = try okSummarizer.summarize(
            prompt: "test",
            segmentDirectory: seg,
            memoriesDirectory: mem,
            recordingRoot: root,
            segmentID: "s1"
        )
        XCTAssertTrue(result.markdown.contains("### 本次活动"))
        XCTAssertEqual(result.usage?.promptTokens, 120)
        XCTAssertEqual(result.usage?.completionTokens, 45)

        // 格式缺少必需小节时必须拒绝。
        let badScript = root.appendingPathComponent("mock-pi-bad.sh")
        try "#!/bin/sh\necho 'just plain text'\n".write(to: badScript, atomically: true, encoding: .utf8)
        chmod(badScript.path, 0o755)
        let badSummarizer = SandboxedAgentSummarizer(
            backend: .pi,
            timeoutSeconds: 5,
            executableOverride: badScript,
            useSandboxExec: false,
            canGenerate: { true }
        )
        XCTAssertThrowsError(
            try badSummarizer.summarize(
                prompt: "test",
                segmentDirectory: seg,
                memoriesDirectory: mem,
                recordingRoot: root,
                segmentID: "s1"
            )
        ) { error in
            guard case SandboxedAgentSummarizer.SummarizerError.invalidOutput = error else {
                return XCTFail("预期 invalidOutput，实际为 \(error)")
            }
        }

        // 睡眠状态拒绝启动。
        let sleeping = SandboxedAgentSummarizer(
            backend: .pi,
            timeoutSeconds: 5,
            executableOverride: validScript,
            useSandboxExec: false,
            canGenerate: { false }
        )
        XCTAssertThrowsError(
            try sleeping.summarize(
                prompt: "test",
                segmentDirectory: seg,
                memoriesDirectory: mem,
                recordingRoot: root,
                segmentID: "s1"
            )
        ) { error in
            XCTAssertEqual(error as? SandboxedAgentSummarizer.SummarizerError, .sleepDeferred)
        }

        // 超时必须中止子进程。
        let slowScript = root.appendingPathComponent("mock-pi-slow.sh")
        try "#!/bin/sh\nsleep 10\n".write(to: slowScript, atomically: true, encoding: .utf8)
        chmod(slowScript.path, 0o755)
        let slowSummarizer = SandboxedAgentSummarizer(
            backend: .codex,
            timeoutSeconds: 0.5,
            executableOverride: slowScript,
            useSandboxExec: false,
            canGenerate: { true }
        )
        let start = ProcessInfo.processInfo.systemUptime
        XCTAssertThrowsError(
            try slowSummarizer.summarize(
                prompt: "test",
                segmentDirectory: seg,
                memoriesDirectory: mem,
                recordingRoot: root,
                segmentID: "s1"
            )
        ) { error in
            guard case SandboxedAgentSummarizer.SummarizerError.timedOut = error else {
                return XCTFail("预期 timedOut，实际为 \(error)")
            }
        }
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 3.0)
    }

    func testRealSandboxExecBlocksWriteIfAvailable() throws {
        let sandbox = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: sandbox.path), "无 sandbox-exec")
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let profile = SandboxedAgentSummarizer.generateSBPLProfile(
            allowedReadPaths: [root, URL(fileURLWithPath: "/bin"), URL(fileURLWithPath: "/usr")],
            homeDirectory: root.appendingPathComponent("fake-home")
        )
        let sbFile = root.appendingPathComponent("test.sb")
        try profile.write(to: sbFile, atomically: true, encoding: .utf8)
        let target = root.appendingPathComponent("should-not-exist")
        let process = Process()
        process.executableURL = sandbox
        process.arguments = ["-f", sbFile.path, "/usr/bin/touch", target.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        XCTAssertNotEqual(process.terminationStatus, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
    }

    func testRealSandboxExecResolvesSymlinkedExecutableAcrossDirectories() throws {
        let sandbox = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: sandbox.path), "无 sandbox-exec")
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let realDir = root.appendingPathComponent("real-bin")
        let linkDir = root.appendingPathComponent("link-bin")
        let seg = root.appendingPathComponent("segments/s1")
        let mem = root.appendingPathComponent("memories")
        for dir in [realDir, linkDir, seg, mem] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let realScript = realDir.appendingPathComponent("mock-agent.sh")
        let deniedWrite = root.appendingPathComponent("should-not-write")
        let scriptBody = """
        #!/bin/sh
        /usr/bin/touch "\(deniedWrite.path)" 2>/dev/null || true
        printf '%s\\n' '{"text":"### Relevant prior context\\n无。\\n\\n### Important non-obvious context about the user\\n- 无。\\n\\n### 本次活动\\n- **合成验证**：符号链接可执行文件在只读沙箱内正常返回。"}'
        """
        try scriptBody.write(to: realScript, atomically: true, encoding: .utf8)
        chmod(realScript.path, 0o755)
        let linkScript = linkDir.appendingPathComponent("mock-agent")
        try FileManager.default.createSymbolicLink(at: linkScript, withDestinationURL: realScript)

        let summarizer = SandboxedAgentSummarizer(
            backend: .pi,
            timeoutSeconds: 5,
            executableOverride: linkScript,
            useSandboxExec: true,
            canGenerate: { true }
        )
        let result = try summarizer.summarize(
            prompt: "test",
            segmentDirectory: seg,
            memoriesDirectory: mem,
            recordingRoot: root,
            segmentID: "s1"
        )
        XCTAssertTrue(result.markdown.contains("符号链接可执行文件"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: deniedWrite.path))
    }
}
