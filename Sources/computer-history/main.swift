import ComputerHistoryCore
import Foundation

// 本地活动采集命令行入口。需要 Accessibility 权限（系统设置 → 隐私与安全性 → 辅助功能），
// 默认读取辅助功能文本；显式配置的窗口文字识别只在本机处理图像，不保存截图。

let cli = CLIArguments()

func generatingHistory(_ action: (CLIArguments) -> Never) -> Never {
    guard let lock = GenerationLock.history(root: cli.outputRoot()) else {
        warn("无法取得历史生成锁，请在清除完成后重试。")
        exit(1)
    }
    // 命令以 exit 结束，不能依赖 Never 调用后的栈清理维持锁的生命周期。
    guard atexit_b({ lock.release() }) == 0 else {
        warn("无法注册历史生成锁的退出清理，已取消生成。")
        exit(1)
    }
    action(cli)
}

if cli.isEmpty || cli.has("--help") || cli.has("-h") {
    printUsage()
    exit(0)
}
if cli.has("--version") {
    MaintenanceCommands.runVersion()
}

let inheritedLogFlags = [
    STDOUT_FILENO: "--internal-log-stdout",
    STDERR_FILENO: "--internal-log-stderr",
]
let supervised = cli.isSupervisedChild
let managedChildStreams = supervised
    ? inheritedLogFlags.compactMap { cli.has($0.value) ? $0.key : nil }
    : []

if !managedChildStreams.isEmpty {
    let log = CollectorLog(url: cli.outputRoot().appendingPathComponent("collector.log"))
    // 继承自监督进程的原始输出流在接管失败时仍可用于打印诊断错误。
    guard redirectOutput(to: log, streams: managedChildStreams) else { exit(1) }
}

do {
    if supervised && !cli.has("collect") {
        try SupervisedLifetime.monitorWorker()
    }
} catch {
    warn("无法监看监督进程：\(error)")
    exit(1)
}

if cli.firstCommand == "behavior-rollup" {
    MaintenanceCommands.runBehaviorRollup(cli: cli)
}
if cli.firstCommand == "behavior-state" {
    MaintenanceCommands.runBehaviorState(cli: cli)
}
if cli.firstCommand == "index" {
    MaintenanceCommands.runIndex(cli: cli)
}
if cli.firstCommand == "search" {
    MaintenanceCommands.runSearch(cli: cli)
}
if cli.firstCommand == "diagnose" {
    MaintenanceCommands.runDiagnose(cli: cli)
}
if cli.firstCommand == "memory-consolidate" {
    if cli.has("--dry-run") { SummaryCommands.runMemoryConsolidate(cli: cli) }
    generatingHistory(SummaryCommands.runMemoryConsolidate)
}
if cli.firstCommand == "memories-longterm" {
    generatingHistory(SummaryCommands.runLongTermMemories)
}
if cli.firstCommand == "pause" {
    MaintenanceCommands.runPause(cli: cli)
}
if cli.firstCommand == "resume" {
    MaintenanceCommands.runResume(cli: cli)
}
if cli.firstCommand == "clear" {
    MaintenanceCommands.runClear(cli: cli)
}
if cli.firstCommand == "local-models" {
    MaintenanceCommands.runLocalModels(cli: cli)
}
if cli.firstCommand == "insights" {
    MaintenanceCommands.runInsights(cli: cli)
}
if cli.firstCommand == "mcp" {
    MaintenanceCommands.runMCP(cli: cli)
}
if cli.has("permissions") {
    MaintenanceCommands.runPermissions(cli: cli)
}
if cli.has("--schema-version") {
    MaintenanceCommands.runSchemaVersion()
}
if cli.has("--check") && !cli.has("model-key") {
    MaintenanceCommands.runCheck(cli: cli)
}
if cli.has("--status") {
    MaintenanceCommands.runStatus(cli: cli)
}
if cli.has("verify") {
    SummaryCommands.runVerify(cli: cli)
}
if cli.has("model-key") {
    MaintenanceCommands.runModelKey(cli: cli)
}
if cli.has("report") || cli.has("export") {
    generatingHistory(SummaryCommands.runReportOrExport)
}
if cli.has("backup") {
    generatingHistory(MaintenanceCommands.runBackup)
}
if cli.firstCommand == "prune" {
    MaintenanceCommands.runPrune(cli: cli)
}
if cli.has("narrative") {
    generatingHistory(SummaryCommands.runNarrative)
}
if cli.has("segments") {
    SummaryCommands.runSegments(cli: cli)
}
if cli.has("memorize") {
    generatingHistory(SummaryCommands.runMemorize)
}
if cli.has("supervise") {
    SuperviseCommand.run(cli: cli, inheritedLogFlags: inheritedLogFlags)
}
if cli.has("--stop") {
    MaintenanceCommands.runStop(cli: cli)
}
if cli.has("collect") {
    CollectCommand.run(cli: cli, managedChildStreams: managedChildStreams, supervised: supervised)
}

printUsage()
exit(1)
