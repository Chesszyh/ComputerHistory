# 001：辅助功能超大文本截断与单进程超时退避

## 现象

1. 部分应用（如聊天与 Electron 应用）在滚动或切换消息后，`AXStaticText` 内容无法及时反映新值，或超大编辑器控件一次返回数万字符导致单次采样开销骤增。
2. 某个第三方应用辅助功能（Accessibility，AX）IPC 长时间无响应或连续报错时，采集循环持续高频重试会拖慢整个采集器并淹没日志。

## 根因

- 全量读取 `AXValue` 对超长文本控件没有可见范围裁剪，且部分应用（如 Slack `com.tinyspeck.slackmacgap`）对缓存属性值更新滞后。
- 缺少按 PID（进程标识符）隔离的 AX 失败计数与退避机制，单应用故障会影响正常采样节奏；同时必须保留短期瞬时失败的立即恢复能力（避免误伤前 2 次偶发错误后的窗口文字识别兜底与恢复）。

## 修复机制

- 在 `Sources/ComputerHistoryCore/Accessibility/AXTreeReader.swift` 中，仅针对 `AXTextArea` 在 `AXNumberOfCharacters > 4000` 时通过 `AXVisibleCharacterRange` 读取可见范围并添加 `"[truncated to visible range] "` 前缀（不对 `AXStaticText` 或 `AXTextField` 预检，避免每帧产生大量无效跨进程 IPC）；对 Slack 读取新值避免陈旧缓存。
- 在 `Sources/ComputerHistoryCore/Collection/CollectionSession.swift` 与 `CollectionSession+Sampling.swift` 中，为每个 PID 维护连续 AX 失败计数：从第 3 次连续失败起执行指数退避（30s → 600s），成功读取或切换 PID／窗口时立即清零。

## 验证入口

- `Tests/ComputerHistoryCoreTests/AsyncSnapshotTests.swift`（`testFailedAXTreeAllowsOCRAndNextReadStartsWithAFullTree`）
- `Tests/ComputerHistoryCoreTests/PrivacyAndInjectionTests.swift`
