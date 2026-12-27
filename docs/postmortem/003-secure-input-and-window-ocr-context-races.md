# 003：安全输入、多语言无痕窗口与窗口文字识别看门狗

## 现象

1. 单靠英文标题匹配无法识别非英文浏览器无痕窗口；仅靠通知监听锁屏可能遗漏启动时已锁屏或通知丢失的场景。
2. 启用本地窗口文字识别（OCR）时，`ScreenCaptureKit` 在部分系统状态下可能卡死或拖慢前台输入响应。
3. 大段界面文本若依赖正则脱敏，存在回溯（ReDoS）风险；若仅在发送模型前脱敏，明文密钥仍可能落盘或泄漏在错误 URL 查询参数中。

## 根因

- 观测策略缺少跨语种无痕词表、锁屏双重校验以及 `com.apple.ScreenContinuity`（iPhone 镜像）等保守隔离规则。
- `ScreenCaptureKit` 调用缺少超时熔断、退避与输入让路保护。
- 凭据脱敏需要同时覆盖本地落盘路径、模型外发路径与错误消息 URL 参数。

## 修复机制

- `Sources/ComputerHistoryCore/Collection/PrivateBrowsingDetector.swift` 覆盖 30+ 语种无痕窗口特征，并在 `ObservationPolicy.swift` 中将 `privateBrowsing` 置于最高拦截优先级，同时纳入 iPhone 镜像与身份验证界面保守规则。
- `Sources/ComputerHistoryCore/Collection/AwayPeriods.swift` 增加 `ScreenLockMonitor.isSessionScreenLocked()`（`CGSessionCopyCurrentDictionary`）与 `DistributedNotificationCenter` 双重锁屏检测。
- `Sources/ComputerHistoryCore/Accessibility/ScreenCaptureGuard.swift` 引入 `ScreenCaptureWatchdog`（8s 繁忙提示、15s 超时熔断、45s 卡死判定、30/60/120/300s 指数退避）与 2s 窗口缓存 `ShareableContentCache`；输入发生时让路避免争抢。
- `Sources/ComputerHistoryCore/Collection/SensitiveTextRedactor.swift` 与 `SensitiveTextRedactor+Bytes.swift` 使用两阶段手写 UTF-8 字节状态机完成零分配预扫描与单遍线性替换，并在 `SegmentWriter`、`DeepSeekClient` 与 `ModelHealth` 中统一执行。

## 验证入口

- `Tests/ComputerHistoryCoreTests/PrivateBrowsingAndClearTests.swift`
- `Tests/ComputerHistoryCoreTests/SensitiveTextRedactorTests.swift`
- `scripts/benchmark-privacy-and-perf.py`
