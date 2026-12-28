import ComputerHistoryCore
import Foundation

/// 命令行参数解析与通用输出辅助。
///
/// 显式消费带值选项的参数值，避免路径或日期参数值恰好与子命令同名时误触发其他子命令，
/// 同时保留选项出现在子命令之前或之后的调用灵活性。
struct CLIArguments {
    /// 判断指定命令行标志是否携带后继参数值。
    private static func takesValue(_ option: String) -> Bool {
        switch option {
        case "--out",
            "--preview-out",
            "--seconds",
            "--request",
            "--kind",
            "--day",
            "--format",
            "--file",
            "--repository",
            "--frequency",
            "--limit",
            "--memories",
            "--granularity",
            "--segment",
            "--since",
            "--retry-delay",
            "--memorize-interval",
            "--memorize-batch",
            "--query",
            "--from",
            "--to",
            "--app",
            "--source",
            "--timezone",
            "--delete",
            "--scope",
            "--duration",
            "--agent-backend",
            "--tag",
            "--note",
            "--lookback",
            "--min-days":
            return true
        default:
            return false
        }
    }

    let raw: [String]
    private let standaloneTokens: [String]
    private let optionPairs: [(flag: String, value: String)]

    static let defaultRoot = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".computer-history")

    init(arguments: [String] = Array(CommandLine.arguments.dropFirst())) {
        self.raw = arguments
        var tokens: [String] = []
        var pairs: [(flag: String, value: String)] = []
        var index = 0
        while index < arguments.count {
            let current = arguments[index]
            tokens.append(current)
            if Self.takesValue(current), index + 1 < arguments.count {
                let candidate = arguments[index + 1]
                pairs.append((current, candidate))
                if !candidate.hasPrefix("--") {
                    index += 2
                    continue
                }
            }
            index += 1
        }
        self.standaloneTokens = tokens
        self.optionPairs = pairs
    }

    var isEmpty: Bool { raw.isEmpty }

    var firstCommand: String? { raw.first }

    var isSupervisedChild: Bool { raw.last == SupervisedLifetime.argument }

    func has(_ token: String) -> Bool {
        standaloneTokens.contains(token)
    }

    /// 取 `--flag value` 形态的参数值（第一个匹配项）。
    func value(of flag: String) -> String? {
        optionPairs.first(where: { $0.flag == flag })?.value
    }

    /// 取可重复出现的 `--flag value` 形态的全部参数值。
    func values(of flag: String) -> [String] {
        optionPairs.filter { $0.flag == flag }.map(\.value)
    }

    /// 解析 `--out`，缺省用默认目录 `~/.computer-history`。
    func outputRoot() -> URL {
        guard let rawPath = value(of: "--out") else {
            return Self.defaultRoot
        }
        let expanded = (rawPath as NSString).expandingTildeInPath
        return URL(fileURLWithPath: expanded)
    }
}

// MARK: - 通用日志与帮助输出

func warn(_ message: String) {
    CollectorDiagnostics.warn(message)
}

@discardableResult
func redirectOutput(
    to log: CollectorLog,
    streams: [Int32] = [STDOUT_FILENO, STDERR_FILENO]
) -> Bool {
    do {
        try CollectorLogCapture.shared.redirect(to: log, streams: streams)
        return true
    } catch {
        warn("无法接管采集日志：\(error)")
        return false
    }
}

func loadConfigOrExit(root: URL) -> CollectorConfig {
    do {
        return try CollectorConfig.load(rootDirectory: root)
    } catch {
        let path = CollectorConfig.fileURL(rootDirectory: root).path
        warn("无法读取配置 \(path)：\(error)。请修复配置后重试。")
        exit(1)
    }
}

func printUsage() {
    print("""
    computer-history — 本地活动采集

    用法：
      computer-history collect [--out <目录>] [--seconds <秒>]
                                            采集活动并写入 segments/
      computer-history supervise --daemon   后台常驻（脱离终端会话，崩溃自动重启）
      computer-history memorize [--limit N] [--segment <id>] [--print] [--overwrite]
                                [--granularity 10min] [--agent-backend pi|codex]
                                            把已封口的段写成记忆文件（可选沙箱只读 Agent 深度总结）
      computer-history segments             列出可生成记忆的段
      computer-history behavior-rollup [--out <目录>]
                                            在本地追加已封口段和离开时段的行为统计
      computer-history behavior-state [--day yyyy-MM-dd] [--timezone IANA] [--lookback N] [--min-days N]
                                      [--tag <tag>] [--note <说明>] [--clear-tag] [--format text|json] [--out <目录>]
                                            计算个人基线与可观测行为状态信号（不含心理诊断）
      computer-history index [--rebuild] [--out <目录>]
                                            同步或重建本地 SQLite FTS5 检索索引
      computer-history search [--query <词>] [--from yyyy-MM-dd] [--to yyyy-MM-dd]
                              [--app <应用>] [--source summaries|long_term|all] [--raw] [--limit N] [--format text|json]
                                            查询派生本地检索索引（--raw 忽略菜单栏编辑、备注与删除）
      computer-history diagnose [--redact] [--file <路径>] [--copy] [--out <目录>]
                                            生成不含正文、标题、URL 与密钥的脱敏诊断摘要
      computer-history memory-consolidate [--extract] [--sleep] [--dry-run] [--day yyyy-MM-dd]
                                          [--limit N] [--no-model] [--print] [--out <目录>]
                                            高门槛提炼活动长期记忆并执行三层睡眠整合
      computer-history memories-longterm [--archived] [--delete <id>] [--clear] [--format text|json] [--out <目录>]
                                            查看或清理来自屏幕活动的长期记忆
      computer-history local-models [--format text|json]
                                            探测本机 Ollama 或 LM Studio 可用模型
      computer-history insights [--day yyyy-MM-dd] [--format text|json] [--out <目录>]
                                            零 token 本地 7 日行为洞察与跨天重复模式检测
      computer-history mcp [--out <目录>]
                                            启动零依赖 stdio 只读 MCP 服务器
      computer-history pause --duration 30m|1h|tomorrow [--out <目录>]
                                            定时暂停记录并在到期后自动恢复
      computer-history resume [--out <目录>]
                                            立即恢复记录并清空定时暂停
      computer-history clear --scope 10m|1h|today|all [--app <bundleID> --from <iso> --to <iso>] [--yes] [--out <目录>]
                                            彻底清除指定范围的原始段、记忆、叙述与请求快照
      computer-history narrative [--limit N] [--day <yyyy-MM-dd> | --recent] [--print] [--overwrite] [--wait-lock]
                                            把记忆归纳成前端叙述条目
      computer-history report [--kind daily|weekly] [--day yyyy-MM-dd] [--no-model] [--overwrite] [--wait-lock] [--print]
                                            先补齐所需记忆，再生成报告；省略日期补齐已结束时段
      computer-history export --day yyyy-MM-dd [--kind daily|weekly] [--material]
                              [--format md|txt] [--file <路径>] [--copy]
                                            导出报告或给 AI 的活动材料（不调用模型）
      computer-history backup [--repository owner/repo] [--frequency hourly|6h|daily|weekly|manual]
                              [--disable] [--automatic] [--prune-removed]
                                            设置或执行可选 GitHub 私有备份
      computer-history prune [--out <目录>]
                                            按配置清理过期数据（采集器在线时跳过 segments/）
      computer-history permissions [--request accessibility|input|screen]
                                            检查权限或交互式请求指定权限
      computer-history model-key [--all] [--fallback] [--check|--authorize]
                                            保存密钥、静默检查读取或手动请求钥匙串授权
      computer-history verify               校验记忆链完整性
      computer-history --check              检查权限与落盘目录
      computer-history --status             查看长期运行状态
      computer-history --stop               停止后台采集并等待当前段封口
      computer-history --version            显示版本与构建信息
      computer-history --schema-version     打印事件种类清单（非版本号）
      computer-history --help               显示本帮助

    选项：
      --out <目录>     落盘根目录。默认 ~/.computer-history
      --preview-out <目录>  narrative 生成指定日期的独立预览，保留正式结果；请求计入原目录用量
      --seconds <秒>   采集指定时长后自动退出；省略则持续运行直到中断

    collect 仅在本地采集；生成任务使用 model.json 配置的服务或 DeepSeek 环境变量。
    请求输入、输出、用量与估算费用保存在 requests/，可在菜单栏查看。
    --no-model 禁止生成任务调用模型，适用于全部生成入口。
    supervise 在新段封口后生成记忆；日报和备份使用独立队列。--memorize-interval 0 关闭定时生成（仍接受手动请求）。
    行为归档使用独立后台任务，可在关闭总结或模型时运行。
    """)
}
