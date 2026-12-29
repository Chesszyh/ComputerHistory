# 复盘记录（Postmortem）

本目录记录本仓库已发生并已通过代码与回归测试修复的典型问题。修改 `Accessibility`、`Collection`、`Storage`、`Models` 或签名打包脚本前，应先核对相关条目，避免重复引入同类故障。

| 编号 | 主题 | 涉及模块 |
|---|---|---|
| [001](001-ax-static-text-wechat-scroll-and-timeouts.md) | 辅助功能超大文本截断与单进程超时退避 | `Accessibility`、`Collection` |
| [002](002-segment-uuid-ordering-and-memory-cycles.md) | 段 UUID 排序导致记忆链成环与长期记忆锚点 | `Storage`、`Summaries` |
| [003](003-secure-input-and-window-ocr-context-races.md) | 安全输入、多语言无痕窗口与窗口文字识别看门狗 | `Accessibility`、`Collection` |
| [004](004-keychain-helper-signing-and-silent-model-failures.md) | 钥匙串助手升级保留与模型健康状态去噪 | `Models`、`scripts` |
| [005](005-backlog-scope-mismatch-mainthread-freeze-and-hotpaths.md) | 积压口径不一致、主线程同步诊断冻结与热路径写放大 | `Collection`、`Storage`、`menubar` |
| [006](006-history-and-request-boundaries.md) | 局部清除越界、摘要外发与请求登记 | `Storage`、`Summaries`、`Models` |

## 编写约定

- 只记录已在仓库源码、测试或运行日志中证实的现象和原因。
- 每篇保持简短：现象、根因、修复机制、对应验证入口。
- 禁止写入真实活动正文、密钥或个人路径。
