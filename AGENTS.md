# ComputerHistory 开发约定

本文件适用于整个仓库。目标是维护可独立构建的 macOS 活动记录工具，并让采集、存储、模型外发和菜单栏展示的边界清楚、可验证。

## 开始工作

- 先检查 Git 状态、当前分支及相关代码，保留使用者已有的修改。默认在仓库默认分支开发并提交；另有分支要求时遵循任务说明。
- 从 [README](README.md) 了解使用入口，从 [采集说明](docs/collector.md) 与 [隐私说明](docs/privacy.md) 核对行为契约。修改 `Accessibility`、`Collection`、`Storage`、`Models` 或签名打包前，先核对 [复盘记录](docs/postmortem/README.md)。环境要求以 `Package.swift` 为准，验证方法见 [CONTRIBUTING](CONTRIBUTING.md)。
- 先区分问题属于源码、构建产物还是运行实例。修改代码和通过测试不代表已升级正在运行的服务。
- 交流时先给结论；首次使用不常见术语时简要解释。报告明确区分已验证事实、推断和未覆盖范围。

## 模块边界

| 位置 | 职责与修改原则 |
|---|---|
| `Sources/ComputerHistoryCore/Accessibility` | `AXTreeReader`、`FrontmostApplication`、`InputTap`、`InputDynamicsTracker`、`WindowTextReader`、`ScreenCaptureGuard` 等：macOS 辅助功能、键鼠拖拽／选区／数位板与节奏统计、窗口文字识别与 ScreenCaptureKit 看门狗；系统访问集中在这些模块，避免散入解析和渲染逻辑。 |
| `Sources/ComputerHistoryCore/Collection` | `CollectionSession`、`TextInputTracker`、`CollectorConfig`、`CollectorSupervisor`、`CollectorLog`、`SensitiveTextRedactor`、`PrivateBrowsingDetector`、`SystemResourcePace`、`DiagnosticLedger` 等：采集状态、上下文归属、事件字段脱敏、多语言无痕拦截、电源与温控降频、脱敏足迹账本及监督生命周期；改变状态时同时检查尚未写出的缓冲和差分。 |
| `Sources/ComputerHistoryCore/Storage` | `SegmentWriter`、`SegmentPruner`、`DataRetentionPruner`、`EventArchive`、`BehaviorRollup`、`BehaviorStateEngine`、`SearchIndex`、`HistoryClearer`、`WeeklyInsights`、`GitHubBackup`、`DateFormatting` 等：事件持久化（可选内置 `xz` 与带偏移本地时区段目录）、封口、全类别保留策略、派生 SQLite FTS5 增量索引、级联清除、本地行为归档与个人基线状态引擎、七日洞察、可选私有备份与共享日期格式化缓存；不能以清理或重试覆盖已有记录。 |
| `Sources/ComputerHistoryCore/Models` | `DeepSeekClient`、`ModelSettings`、`ModelGroups`、`ModelAPIKey`、`ModelBudgetIndex`、`ModelUsageAnalytics`、`ModelPricingPresets`、`SummaryPreflightEstimator`、`ModelHealth`、`LocalModelDiscovery` 等：模型端点、任务模板、实报/估算费用、无单价限额与分级限流、用量分析与重算预估、分级故障通知去噪、本机 Ollama／LM Studio 探测，以及同钥匙串助手的管道通信；保持外发入口可识别、可禁用。 |
| `Sources/ComputerHistoryCore/Summaries` | `MemoryGenerator`、`NarrativeGenerator`、`ActivityGrouping`、`ActivityReport`、`ActivityEntities`、`ActivityEvidenceAppAdapters`、`LongTermMemory`、`MemorySleepConsolidator`、`SandboxedAgentSummarizer` 等：十分钟记忆、应用适配噪声过滤、结构化线索、长期记忆与三层睡眠整合、可选沙箱只读 Agent 深度总结、活动归属与叙述、日报周报与材料导出。 |
| `Sources/ComputerHistoryCore/Timeline` | `TraySnapshotLoader`、`TimelineLayout`、`TimelineEdits`、`TimelineCorrections`、`ConfigurationDrafts`、`RecentActivityTargets`、`OnboardingPresets` 等：菜单栏增量快照、卡片布局、用户编辑纠错、设置草稿校验、近期活跃目标摘要与零配置首启预设。 |
| `Sources/ComputerHistoryCore/MCP` | `MCPServer`：零依赖 stdio JSON-RPC 2.0 只读 MCP 服务（状态、带不可信边界标记的检索、七日洞察、定时暂停与恢复），不暴露破坏性清除或密钥读取能力。 |
| `Sources/computer-history` | `main`、`CLIArguments`、`CollectCommand`、`SuperviseCommand`、`SummaryCommands`、`MaintenanceCommands`：命令解析、运行编排和退出状态；新增带值选项须在 `CLIArguments.takesValue` 登记，业务规则尽量由核心模块承担。 |
| `Sources/computer-history-menubar` | `StatusPanel`、`TimelineViews`、`DetailPane`、`ReportsPane`、`ModelUsagePane`、`InsightsPane`、`SettingsPane`、`PrivacyGovernanceViews`、`RetentionAndBackupSettingsViews`、`StatusModel+*`、`DesignTokens` 等：状态、时间线、行为节律与建议、隐私与清理 Danger Zone、保留策略与备份设置及用户操作；不能在界面刷新中隐式启动采集或模型请求。 |
| `Sources/computer-history-credentials` | 独立签名的钥匙串读写助手，不依赖业务模块；升级默认保留已授权二进制，修改协议前须显式安排迁移。 |
| `Tests`、`scripts` | 合成数据回归、代码规范门禁（`CodeStyleTests`）及进程与原生面板集成验证；脚本复用核心的身份与控制机制。 |

新增能力优先扩展现有职责明确的模块。只有实际调用边界需要时才增加抽象、配置项或兼容层，不为假设中的未来平台搭建框架。

## 必须保持的行为

### 隐私与外发

- `collect` 保持本地采集。新增网络路径必须有明确用途和用户可控入口；`--no-model` 必须覆盖监督进程派生的生成任务。
- 尽可能在读取敏感控件值前应用观测策略。缺少 URL、安全输入状态或其他上下文不能被描述为“已确认安全”。
- 暂停必须阻止采样、事件写入及调试内容输出，清理不能跨暂停沿用的缓冲；恢复需重建基线。不要把暂停宣传为内容擦除。
- 缺省配置和错误配置是不同状态。错误隐私字段不能静默退回更宽的采集范围，错误信息应指出字段或文件及修复方式。
- 常规测试和文档示例使用合成数据。本机诊断日志只保留定位问题所需的信息，禁止记录密钥。对外提供日志、截图或问题反馈前，移除真实活动、密钥和个人路径。截断文本不等于脱敏。

### 状态与持久化

- 文本与界面差分必须归属于正确的应用、窗口和控件；比较稳定身份，不把可变标题当作身份。
- 保持完整 Unicode 字符；不要按字节或 UTF-16 片段破坏组合字符。
- 同一时间窗重启不能覆盖旧段；清理必须保护正在写入的段，删除失败不能计作成功。
- 写入、封口、统计和进程启动失败应传播到适当的日志、状态或退出码，不能输出虚假的成功。
- 进程控制使用锁和可验证身份，不能仅依赖 PID 或命令行子串。资源释放必须幂等，并考虑描述符与 PID 复用。
- 记忆前驱按事件顺序选择，重写不能产生自引用或未来引用；模型输出不能直接当作已验证事实。
- 存储格式或配置契约变更应考虑现有数据的读取与升级路径，禁止为通过测试而重写用户数据。
- 归档与段目录读写统一通过 `EventArchive`、`SegmentClock.date(fromSegmentID:)` 与 `MemoryIndex.startedAt(fromFileName:)` 处理，同时兼容混存的 `.jsonl`／`.jsonl.gz`／`.jsonl.xz` 与 20 字符 UTC／24 字符带偏移本地目录；禁止硬编码 `.gz` 后缀或用 `prefix(20)` 字典序比较时间。使用管道流式解压（如 Apple `Compression` `COMPRESSION_LZMA`）时，提前关闭读端路径须设置 `F_SETNOSIGPIPE` 以免触发 `SIGPIPE`。
- 坚持 SwiftPM 零第三方依赖与无应用层加密（依赖 FileVault + `0o600` 保持纯标准库工具明文直读）。无 Apple Developer ID 证书时，不强行接入会绕过 `manage-install.py` 密钥助手保留逻辑的整包覆盖式自动更新框架（如完整 Sparkle）。

### 界面与性能边界

- 积压统计与快捷触发动作必须对齐相同时间窗（例如仅针对今天与昨天），避免把远古历史缺口报作实时积压或由快捷按钮触发无界跨月重算；按钮运行态须探测真实进程锁（如 `GenerationLock.isGenerating`），不用固定秒数定时器冒充后台进度。
- 菜单栏 `@MainActor` 回调（含按钮与浮层打开）禁止同步扫描目录、解析大文件、同步 SQLite 或发起 IOKit／WindowServer IPC（进程间通信）；应复用缓存快照或放入 `Task.detached`，并以原地轻量状态反馈替代界面冻结。
- 菜单栏 `NSPopover` 保持静态固定高度与清晰留白，不内嵌动态展开／收缩列表（避免 macOS `NSPopover` 回缩跳动），也不依赖 `.menuStyle(.borderlessButton)` 保留自定义背景；不可逆清理须置于独立设置页的“危险操作区（Danger Zone）”，明确列出时间范围、将被删除与不受影响的数据清单，并要求二次确认（全量清除须输入确认短语，局部范围须勾选确认框）。
- 高频路径（1 Hz 监督循环、逐事件采集、每帧 AX 遍历）与列表加载须按上千段、上万条记录的长期规模设计：系统状态查询加 TTL（生存时间）缓存、目录扫描用文件戳门控、重型 AX 属性预检仅限 `AXTextArea`（不落到 `AXStaticText`）、账本与日志采用 `O_APPEND` 追加并惰性裁剪、列表与目标读取用轻量解码结构跳过大字段、大文件派生索引按 `doc_id` 哈希增量更新。
- `CGEventType.tabletPointer`／`tabletProximity` 仅覆盖数位板与数位笔，不代表 MacBook 原生触控板多指手势（捏合、旋转、轻扫、Force Touch）；描述支持范围时须明确区分。高频拖拽与数位板回调必须在 RunLoop 投递前按时间窗合并，按键节奏只保留有界毫秒间隔统计，不保存原始键码。

## 验证与运行环境

- 按改动影响选择验证，命令见 [CONTRIBUTING](CONTRIBUTING.md)。纯文档修改检查事实与链接，无需重复所有测试。
- 生命周期、配置、进程、锁和持久化修复应加入真实状态转换或故障场景回归；优先先复现，再修复。
- 涉及进程控制、监督或优化构建语义时，验证 Debug 和 Release。若故障仅出现在 CI，用实际失败的工具链和构建配置复测原用例。报告实际运行结果与跳过项。
- 测试只使用临时目录、合成输入和测试拥有的进程。模型调用使用本地模拟服务；私有样本必须显式指定，不自动发现个人历史目录。
- 测试期间不重启、停止、清理或升级真实服务。真实环境操作依照任务授权。
- 产品代码改动通过验证后，若影响本机已安装且正在运行的实例，默认按 [本地安装流程](CONTRIBUTING.md#本地构建与安装版) 构建、签名并重载受影响的实例，保留配置、历史和已授权的钥匙串助手，并核实新进程身份及运行结果。用户另有指令时以当前指令为准。文档、测试和 CI 配置的改动不触发本机重载。
- 菜单栏构建和静态检查不能替代交互验收；没有执行的 GUI 或系统权限场景要明确说明。
- 修改总结或时间线后，用合成材料核对实际展示的动作、对象、关键内容和所属时段。事件数量和应用列表不能充当活动总结，已有优质摘要应保留。需要检查真实样本时，仅在用户授权范围内只读检查。

## 代码与文档

- 优先小而完整的修改，覆盖必要调用点；不要混入无关格式化或重构。
- 遵守 [.editorconfig](.editorconfig)、[.swift-format](.swift-format)、[.swiftlint.yml](.swiftlint.yml) 与 `CodeStyleTests` 规范门禁：禁止同行分号压行（`;`）、巨型单文件与超长函数，按职责拆分视图、状态扩展与处理步骤。
- 复用统一基础设施：核心库诊断输出通过 `CollectorDiagnostics`（不直写 `FileHandle.standardError`），日期格式化与解析复用线程安全的 `DateFormatting`，菜单栏字号与间距使用 `DesignTokens`（不裸写 `.font(.system(...))`），CoreFoundation 桥接使用 `CFGetTypeID` 校验替代 `as!` 强转。
- 源码注释与公开文档注释（`///`）统一使用中文；注释只解释代码中不明显的原因、约束和平台差异，不保留中间尝试。
- 用户可见文字说明最终行为。界面保持简洁，不把开发任务说明写入产品副标题。
- 每项事实有一个权威位置：使用流程在 README，采集和配置契约在 `docs/collector.md`，隐私边界在 `docs/privacy.md`，开发验证在 CONTRIBUTING。其他文档链接到它，不复制容易失效的表格。
- 版本、默认值、事件类型和当前部署状态优先指向负责它的代码或查询命令，不手工复制成长期不变的事实。
- 行为变更后核对命令帮助、错误消息、文档和相关测试。避免把本机观察推广为所有 macOS 版本或第三方应用的保证。

## 提交与公开发布

- **提交前文档核对门禁（Before-Commit Hook）**：每次执行 `git commit` 前，必须对照待提交改动检查全仓相关文档（`README.md`、`AGENTS.md`、`CONTRIBUTING.md`、`docs/collector.md`、`docs/privacy.md`、`docs/distribution.md`、`docs/agent-skill.md`、`skills/computerhistory-recall/SKILL.md` 与 `docs/postmortem/`；涉及版本发布时另核对 `VERSION`、`AppVersion.fallbackVersion` 与双语 `CHANGELOG`），将已过时的命令、配置项、文件结构、隐私边界、界面入口和复盘记录同步更新，确认相对链接有效且 `AGENTS.md` 不超 24 KB 预算后再提交。
- **版本与发布权限**：遵循 [版本与发布约定](CONTRIBUTING.md#版本与发布约定)（保持 `0.x.y`、小粒度提交、`## [Unreleased]` 累积变更、不强制 Conventional Commits 或自动发版）；日常提交不修改 `VERSION`，未经维护者明确指令不得改版、打标签或触发发布流程。
- 按完整行为组织提交。提交说明统一使用中文（与 `CONTRIBUTING.md` 一致），只写最终行为和理解它所必需的信息，不复述试错过程。
- 提交前检查差异与敏感内容；不要提交密钥、真实活动、构建目录或私人研究材料。尊重 [LICENSE](LICENSE) 与 [来源说明](docs/provenance.md)。
- 本地提交、远端推送、CI（持续集成）通过和服务部署是不同状态，交付时分别报告。推送与发布以任务授权为准，已有授权不重复询问。
- 本仓库的公开产品发布按 [CI 与版本发布](CONTRIBUTING.md#ci-与版本发布) 操作。完整 CI 通过后，用同次运行的产物执行 [发布工作流](.github/workflows/release.yml)，并核实发布标签指向受测提交、发行包可下载。
- 若工作涉及私有开发仓库到公开仓库的发布，使用经审核的文件允许清单、固定源提交和独立公开历史；不得直接推送私有祖先、镜像全部引用或公开私人台账。
- 后续公开更新保留公开历史和公开侧贡献。发现目标漂移先核对差异，不盲目覆盖或删除；推送前后核实目标分支和提交。
- 未验证的能力写成限制或待验证项，不把凭据扫描零发现、构建成功或本地测试通过当作完整安全保证。
