# 002：段 UUID 排序导致记忆链成环与长期记忆锚点

## 现象

同一时间窗内采集器重启会产生带 UUID 后缀的多个段目录。若按目录名排序选择记忆前驱，可能把较早的段排在较晚的段之后，生成「引用未来记录」甚至成环的记忆链。

## 根因

UUID 后缀字典序与真实事件先后无关（`MemoryGenerator.swift` 注释中记录了实测案例：`…_9716D8E3` 的首条事件早于 `…_257A7455`）。此外，重算或补洞时若允许引用自身或后续段，同样会破坏时间顺序。

## 修复机制

- `Sources/ComputerHistoryCore/Summaries/MemoryGenerator.swift` 中 `orderedSegments()` 按段内真实首条事件时刻 `firstEventAt`（读取 `metadata.json` 或首行事件）排序，仅在完全同时刻时按 `segmentID` 稳定定序。
- `generateMissing()` 只从已遍历的前序段选择 `previousMemoryPath`，确保不会产生自引用或未来引用。
- `Sources/ComputerHistoryCore/Summaries/LongTermMemory.swift` 与 `MemorySleepConsolidator.swift` 为长期记忆保留 `MemoryOriginAnchor` 与 `temporalDuplicateIdentity`，防止睡眠整合合并时丢失原始来源或误并重复事件。
- 命令行提供 `computer-history verify` 显式检测自引用、未来引用与成环。

## 验证入口

- `Sources/ComputerHistoryCore/Summaries/MemoryGenerator.swift`（`validateChain()`）
- `Tests/ComputerHistoryCoreTests/LongTermMemoryTests.swift`
