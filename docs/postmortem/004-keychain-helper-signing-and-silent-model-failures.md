# 004：钥匙串助手升级保留与模型健康状态去噪

## 现象

1. 应用升级时若直接用新编译的 `computer-history-credentials` 覆盖已授权二进制，会改变系统钥匙串对其代码签名的授权绑定，导致后台读取密钥失败或重复弹窗。
2. 模型接口瞬时超时会反复触发系统通知；同时 `model-health.json` 使用含小数秒的 ISO8601 格式编码时，Foundation 在 `format -> parse -> format` 往返中可能因浮点误差向下截断 1 毫秒，导致比较复用通知时间戳时出现假不一致。

## 根因

- 钥匙串 ACL（访问控制列表）绑定特定签名的助手二进制；原地升级必须验证签名与 `--protocol-version` 后保留已授权副本。
- `ModelHealth` 之前缺少硬故障（401/403/404/缺密钥）与瞬时故障分级及连续失败去噪，且子秒级时间戳往返不幂等。

## 修复机制

- `scripts/manage-install.py` 的 `preserve_helper()` 在升级 `.app` 时校验现有 `computer-history-credentials` 的签名与协议版本，将其保留至候选包并执行 `codesign --verify --deep --strict` 复核。
- `Sources/ComputerHistoryCore/Models/ModelHealth.swift` 区分 `.hard`（首次失败通知）与 `.transient`（连续 3 次失败通知），同一连续失败链最多通知一次，成功或配置指纹变更后重置，并通过 `SensitiveTextRedactor.sanitizeErrorURLs` 清除错误 URL 查询参数。
- `model-health.json` 使用 `EventStreamJSON.makeEncoder()`（整秒精度），消除小数秒往返漂移。

## 验证入口

- `Tests/ComputerHistoryCoreTests/ModelHealthTests.swift`
- `scripts/test-build-tools.py`
- `scripts/test-model-fallback.py`
