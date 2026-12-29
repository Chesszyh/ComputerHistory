# 006  局部清除越界、摘要外发与请求登记

## 现象

局部清除可能删掉相邻周报告，又留下引用已删记忆的请求。仅元数据模式下日报能发送旧记忆正文。并发分批任务可能同时用掉最后一次请求额度。

## 根因

清除器按段号、起点时间或报告类型分别匹配，遗漏记忆文件名等引用。各生成入口自行判断外发范围。预算快照和请求写入分别加锁，报告只统计最终返回。

## 修复与验证

- 先按事件时间裁剪，再沿段号、记忆文件名和报告期间失效派生数据。损坏行阻止重写。见 [HistoryIntegrityTests](../../Tests/ComputerHistoryCoreTests/HistoryIntegrityTests.swift)。
- 在发送前核对材料类型与外发配置，在同一台账锁内检查并登记请求，解锁后联网。见 [外发与并发测试](../../Tests/ComputerHistoryCoreTests/OutboundPrivacyAndBackupClearTests.swift)。
- [命令行回归](../../scripts/test-history-integrity.py) 使用临时目录和回环模拟服务，同时断言删除范围、零请求、重试统计和预算拦截。
