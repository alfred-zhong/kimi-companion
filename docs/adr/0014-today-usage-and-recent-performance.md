# 0014 — 只用今日用量 + 最近 10 次性能

菜单的用量块只保留「今日」，并增加一行「最近 10 次」的输出速度与首字延迟；5h 窗口与 12 小时桶一并删除，wire 日志保留窗口收窄为当日零点。

## Status

已采纳（Accepted）。修订 [0004](0004-wire-log-read-cursor.md) 的保留窗口与 [0006](0006-combined-usage.md) 的用量块结构。

## Context

- 「近 5h」和「今日」不是一个尺度：日累计回答「今天花了多少」，5h 回答「最近忙不忙」。实际使用里后者很少被读，却让读取层每 tick 保留 12 小时事件、聚合器维护 12 个滑动桶。
- 「今天平均速度」同样不好读：上午的一次慢调用会把整天的均值拖住，数字变化迟钝。读者要的是「最近几次快不快」。
- `step.end` 已带 `llmServerDecodeMs` / `llmFirstTokenLatencyMs` / `finishReason`，但当前 parser 刻意跳过它；这些字段足够算输出速度与首字延迟，且不需要读 `model`。

## Considered Options

1. 保留 5h、只加性能行（否决）：5h 仍然要求 12 小时保留窗口与小时桶，收益却很小。
2. 用「今日按小时」替代 5h（否决）：还是维护桶，只是换个展示，和「只保留今日」的方向相反。
3. 删 5h / 12 桶，性能用今日平均（否决）：实现最简单，但今日平均响应迟钝，正是这次要摆脱的东西。
4. 删 5h / 12 桶，性能取最近 10 次（选定）：保留窗口收窄到今日零点，性能行随最近调用滚动；每天开头不足 10 次时按实际次数显示。

## Decision

- `DailyUsageSnapshot` 只留 `today` 与 `recentPerformance`；`HourBucket`、`last5h`、12 小时桶聚合删除，`HourlyAggregator` 更名为 `DailyUsageAggregator`。
- `WireLogReader` 的保留窗口 = 本机时区当日零点；mtime 剪枝、Read Cursor、去重键、时钟回拨处理不变。
- `WireLineParser` 新增 `step.end`：token 与请求次数恒为 0，只带 `output` / `llmServerDecodeMs` / `llmFirstTokenLatencyMs` / `finishReason`。`usage.record` 仍是 token 的唯一来源，避免同一次调用双计。
- 性能样本：今日、`finishReason` 不是 `error` / `interrupted`、`output > 0` 且 `decodeMs > 0`；按时间取最近 10 个。
- 速度 = `Σoutput ÷ ΣdecodeMs`（pooled）；首字 = 这 10 个 `llmFirstTokenLatencyMs` 的算术平均。菜单行 `近N次 · <speed> tok/s · 首字 <x.x>s`；`N = 0` 时整行隐藏。
- 今日 token / 请求口径不变：`usage.record` 与 `step.begin` 无条件求和，不按 provider / model 区分。

## Amendments

- [0022](0022-usage-heatmap-history-archive.md)：今日用量仍只看今日，但新增独立的**历史每日用量**与**每日用量存档**（UserDefaults 单键，tick 的今日用量与手动「全量扫描」按日逐字段取 max 合并，不做启动 / 跨零点自动扫描）；`WireLogReader` 的保留窗口不变。

## Consequences

- 跨零点后用量与性能都从零开始，前一天的数据不再保留——这是「只看今日」的直接代价。
- 性能样本只覆盖今日；凌晨不足 10 次时行首写实际次数。需要跨日滚动时必须重新引入跨日保留（本次明确不做）。
- 性能行依赖 `step.end` 的延迟字段；字段缺失的调用不进入分母，速度与首字只反映可测量的调用。
- 失败 / 中断调用仍计入「请求」次数，但不进入性能均值——两个指标回答不同问题。
