# 005：积压口径不一致、主线程同步诊断冻结与热路径写放大

## 现象

1. 菜单栏运行状态长期显示数十条“待归纳”，点击“立即生成”后要么几秒跳回按钮，要么因全量重跑数十个历史日而长时间卡在生成阶段。
2. 点击“复制诊断”后菜单栏主线程卡死。
3. 在 `NSPopover` 内展开/收起“近期活跃治理”会导致整个浮层高度跳动并留下大片黑边；`.menuStyle(.borderlessButton)` 剥离了自定义圆角背景。
4. 数据量达到 760+ 段、4,300+ 份记忆、17 MB `narrative.json` 与 25,000+ 份请求后，1 Hz 监督循环、FTS5 索引同步、`DiagnosticLedger` 追加和列表解码均出现明显放大开销。

## 根因

- 实时待归纳统计扫描全历史，而监督进程默认执行 `narrative --recent`（仅今天与昨天），两者时间窗不一致；改为全量补齐又会触发无界跨月串行模型请求；按钮依赖固定 3 秒定时器而非真实 `flock` 持锁探针。
- `copyRedactedDiagnosis()` 在 `@MainActor` 同步调用 `CollectorStatus.read(root:)` 遍历全盘目录。
- macOS `NSPopover` 不会可靠回缩动态伸缩的内容高度；不可逆数据清除缺少独立 Danger Zone 与二次确认。
- `SearchIndex.sync` 整文件删除重建 15,640 行 FTS5 触发器；`DiagnosticLedger` 每次追加重写整文件；`SuperviseCommand` 每秒全量 `stat()` 与查询电源 IPC。

## 修复机制

- 积压计数与 `narrative --recent` 统一对齐今天与昨天（`StatusModel.isRecentBacklogDate`）；`GenerationLock.isGenerating(root:)` 提供只读非阻塞锁探针驱动按钮真实运行态。
- `DiagnosticReport.render(root:cachedStatusData:)` 复用缓存统计，菜单栏在 `Task.detached` 中异步生成并原地反馈；`DiagnosticLedger` 改为 `O_APPEND` 单行追加并在超过 64 KB 时惰性裁剪。
- `RuntimeStatusPopover` 固定高度移除动态折叠列表与 borderlessButton 菜单；治理与危险清理迁入独立设置页「隐私与清理」，并提供范围说明、不受影响清单与强制二次确认弹窗（`DangerClearConfirmationSheet`）。
- `SearchIndex` 升级 schema v2（`indexed_files` + `content_hash`）按 `doc_id` 增量更新；`SuperviseCommand` 缓存电源状态（30 秒）与 `segments/` 目录戳；`RecentActivityTargets` 与 `ModelRequestLoader` 改用轻量解码结构体跳过巨型正文。

## 验证入口

- `Tests/ComputerHistoryCoreTests/GenerationLockTests.swift`
- `Tests/ComputerHistoryCoreTests/DiagnosticLedgerTests.swift`
- `Tests/ComputerHistoryCoreTests/SearchIndexTests.swift`
- `scripts/test-scheduling.py`
- `bash scripts/test-menubar-panel.sh`
