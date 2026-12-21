import AppKit
import ComputerHistoryCore
import Foundation

/// 权限检查、运行状态、进程停止、密钥管理、行为归档与备份命令。
enum MaintenanceCommands {

    static func runBehaviorRollup(cli: CLIArguments) -> Never {
        let validOut = cli.value(of: "--out").map { !$0.isEmpty && !$0.hasPrefix("--") } == true
        if cli.has("--out") && !validOut {
            warn("用法：computer-history behavior-rollup [--out <目录>]")
            exit(1)
        }
        var rollup = BehaviorRollup(root: cli.outputRoot())
        do {
            let result = try rollup.append()
            print(
                "行为归档：新增封口段 \(result.sealedSegmentsAppended) 个，"
                    + "已归档跳过 \(result.archivedSegmentsSkipped) 个，"
                    + "离开日记录新增或更新 \(result.awayDaysAppended) 条。"
            )
            exit(0)
        } catch {
            warn("行为归档失败：\(error.localizedDescription)")
            exit(1)
        }
    }

    static func runPermissions(cli: CLIArguments) -> Never {
        do {
            if let kind = cli.value(of: "--request") {
                try PermissionStatus.request(kind)
            }
            let data = try JSONEncoder().encode(PermissionStatus.current())
            FileHandle.standardOutput.write(data)
            exit(0)
        } catch {
            warn(String(describing: error))
            exit(1)
        }
    }

    static func runSchemaVersion() -> Never {
        for kind in EventStreamEventKind.allCases {
            print(kind.rawValue)
        }
        exit(0)
    }

    static func runCheck(cli: CLIArguments) -> Never {
        let trusted = InputTap.hasAccessibilityPermission
        let listen = InputTap.hasInputMonitoringPermission
        let screen = CGPreflightScreenCaptureAccess()
        print("辅助功能权限：\(trusted ? "已授予" : "未授予")")
        print("输入监控权限：\(listen ? "已授予" : "未授予")（快捷键与按键需要）")
        print("屏幕录制权限：\(screen ? "已授予" : "未授予")（窗口文字识别需要）")
        if !trusted {
            print("  请在 系统设置 → 隐私与安全性 → 辅助功能 中勾选本程序。")
            print("  缺该权限时键盘/鼠标与 AX 树都采不到。")
        }
        if !listen {
            print("  若需采集快捷键，请在 系统设置 → 隐私与安全性 → 输入监控 中勾选本程序。")
        }
        let root = cli.outputRoot()
        print("落盘目录：\(root.path)")
        let seg = root.appendingPathComponent("segments")
        if FileManager.default.fileExists(atPath: seg.path) {
            let count = (try? FileManager.default.contentsOfDirectory(
                at: seg,
                includingPropertiesForKeys: nil
            ).count) ?? 0
            print("  已有 segment：\(count)")
        } else {
            print("  尚不存在，采集时会自动创建。")
        }
        exit(0)
    }

    static func runStatus(cli: CLIArguments) -> Never {
        let root = cli.outputRoot()
        let running = CollectorProcessLease.runningIdentity(root: root) != nil
        print("采集进程：\(running ? "运行中" : "未运行")")
        print("运行输入监听：\(InputListeningStatus.load(root: root)?.label ?? "状态未知")")
        let seg = root.appendingPathComponent("segments")
        let cfg = loadConfigOrExit(root: root)
        print("落盘目录：\(seg.path)")
        print("保留策略：总量 \(cfg.retention.maxTotalBytes / 1_048_576) MB，最长 \(cfg.retention.maxAgeDays) 天")
        print("屏蔽应用：\(cfg.policy.blocklist.count) 项")

        let data = CollectorStatus.read(root: root).data
        let earliestText = data.earliest.map { DateFormatting.dateHourMinute($0) } ?? "-"
        let latestText = data.latest.map { DateFormatting.dateHourMinute($0) } ?? "-"
        print("segment 数：\(data.segmentCount)")
        print("时间范围：\(earliestText) → \(latestText)")
        print("事件总数：\(data.eventCountIncomplete ? "至少 " : "")\(data.eventCount)")
        print("占用空间：\(data.bytes / 1_048_576) MiB")
        exit(0)
    }

    static func runModelKey(cli: CLIArguments) -> Never {
        let root = cli.outputRoot()
        do {
            if cli.has("--all"), cli.has("--authorize") {
                let groups = try ModelGroups.load(root: root)
                let endpoints = try groups.withExplicitEndpoints().endpoints ?? []
                for endpoint in endpoints where try ModelAPIKey.contains(root: root, groupID: endpoint.id) {
                    try ModelAPIKey.authorize(root: root, groupID: endpoint.id)
                }
                print("已恢复已保存端点的密钥访问。")
                exit(0)
            }
            let settings = try ModelSettings.load(root: root)
            let fallback = cli.has("--fallback")
            let groupID = fallback ? settings?.fallback?.credentialGroupID : settings?.credentialGroupID
            if fallback, settings?.credentialGroupID != nil, settings?.fallback == nil {
                throw ReportError.invalid("请先在 model.json 中选择备用模型组。")
            }
            if cli.has("--check") || cli.has("--authorize") {
                guard !(cli.has("--check") && cli.has("--authorize")) else {
                    throw ReportError.invalid("--check 与 --authorize 不能同时使用。")
                }
                if cli.has("--authorize") {
                    try ModelAPIKey.authorize(root: root, fallback: fallback, groupID: groupID)
                    print("模型密钥访问已恢复。")
                    exit(0)
                }
                guard let key = try ModelAPIKey.load(root: root, fallback: fallback, groupID: groupID),
                      !key.isEmpty else {
                    throw ReportError.invalid("当前模型端点没有保存密钥。")
                }
                print("模型密钥可读取。")
                exit(0)
            }
            let data = FileHandle.standardInput.readDataToEndOfFile()
            guard let rawKey = String(data: data, encoding: .utf8) else {
                throw ReportError.invalid("请从标准输入提供模型密钥。")
            }
            let trimmedKey = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedKey.isEmpty else {
                throw ReportError.invalid("请从标准输入提供模型密钥。")
            }
            try ModelAPIKey.save(trimmedKey, root: root, fallback: fallback, groupID: groupID)
            print("模型密钥已保存到系统钥匙串。")
            exit(0)
        } catch {
            warn(String(describing: error))
            exit(1)
        }
    }

    static func runBackup(cli: CLIArguments) -> Never {
        let root = cli.outputRoot()
        do {
            if cli.has("--disable") {
                if var settings = try BackupSettings.load(root: root) {
                    settings.enabled = false
                    try settings.save(root: root)
                }
                print("GitHub 备份已关闭。")
                exit(0)
            }
            if let repository = cli.value(of: "--repository") {
                try BackupSettings(repository: repository).save(root: root)
                print("已启用 GitHub 私有备份：\(repository)。")
                exit(0)
            }
            let status = try GitHubBackup(root: root).sync(automatic: cli.has("--automatic"))
            if let commit = status.commit {
                print("备份远端已确认：\(commit)")
            } else {
                print("GitHub 备份未启用。")
            }
            exit(0)
        } catch {
            warn(String(describing: error))
            exit(1)
        }
    }

    static func runStop(cli: CLIArguments) -> Never {
        let root = cli.outputRoot()
        do {
            var target: (CollectorProcessIdentity, CollectorProcessLease.Role)?
            let deadline = ProcessInfo.processInfo.systemUptime + 1
            while target == nil {
                var pending: CollectorProcessLease.Role?
                for role in [CollectorProcessLease.Role.supervisor, .collector] {
                    if let identity = CollectorProcessLease.runningIdentity(root: root, role: role) {
                        target = (identity, role)
                        break
                    }
                    if try CollectorProcessLease.isHeld(root: root, role: role) {
                        pending = role
                        break
                    }
                }
                guard let pending else { break }
                guard ProcessInfo.processInfo.systemUptime < deadline else {
                    let label = pending == .supervisor ? "监督进程" : "采集进程"
                    warn("\(label)身份尚未就绪，请稍后重试。")
                    exit(1)
                }
                Thread.sleep(forTimeInterval: 0.02)
            }
            guard let (identity, role) = target else {
                print("未找到运行中的采集或监督进程。")
                exit(0)
            }
            print("正在停止采集（pid \(identity.pid)），等待当前段封口…")
            let signal = role == .supervisor ? SIGTERM : SIGINT
            let code = try identity.stop(signal: signal, timeout: 10)
            guard code == 0 else {
                warn("停止时进程以退出码 \(code) 结束，请检查采集日志。")
                exit(code)
            }
            print("已停止。")
            exit(0)
        } catch {
            warn("无法确认采集已停止：\(error.localizedDescription)")
            exit(1)
        }
    }
}
