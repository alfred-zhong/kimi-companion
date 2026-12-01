# 0006 — 用量合并统计（不再按 Provider 归属）

token 用量只保留**一份**合并的数字，不再按 provider / model 区分。两个 provider 的菜单 section 只放各自的余额 / 配额，用量块（`今日` / `近 5h`）作为独立的一段放在两个 section 之后、「菜单栏显示」之前。取代 [0003](0003-usage-attribution-by-model-prefix.md)。

## Status

已采纳（Accepted）。取代 [0003](0003-usage-attribution-by-model-prefix.md)。

## Context

- 用户的要求：**用量统计不需要根据 provider 或者 model 区分，只显示一份，全部合在一起**。用户关心的是「今天用了多少」，而不是「每个 provider 各用了多少」——后者是把统计口径的复杂度转嫁给了读者。
- 归属本来就脆弱：唯一能用的依据是 `usage.record.model` 的 `<Provider>/<model>` **字符串前缀**（见 0003）。看起来更「正确」的 `llm.request.provider` 恒为 wire 协议类型 `"openai"`，两个 provider 都是它，根本不能用于归属。也就是说，归属从来不是协议给出的事实，而是对模型标识格式的一个约定。
- 那个约定会静默失效：kimi-code 换一种模型标识格式，或用户接了本 app 不支持的 provider，归属就整体落到「其他」桶。0003 已经承认这个风险（症状是尾行突然出现大量用量）。
- 归属带来的复杂度是实打实的：`UsageEvent.provider`、`WireLineParser` 里的前缀解析、`HourlyAggregator` 的 `order = supported + [.unknown]` 与按 provider 分键的字典、`UsageGroup`、菜单里的「其他」尾行，以及「其他桶非空才显示」的分支。

## Considered Options

1. **保留 per-provider 归属，只是把几份用量并排放在一起**（否决）：仍是按 provider 分组，只是显示上凑近一点；「其他」行也还得留着，没有真正满足「只显示一份」。
2. **保留归属，但只在展示层合并**（否决）：一行代码都删不掉——`model` 仍被读取、`UsageGroup` 仍在、未匹配桶仍然存在，只是把复杂度藏到 `StatusBarPresenter` 后面。
3. **彻底去掉归属，用量只算一份合计**（选定）：`UsageEvent` 只留时间戳 + 四个计数，parser 不读 `model`，聚合器只产出一份 `today` + 12 个合并小时桶，菜单里只有一个用量块。

## Decision

- `UsageEvent` 不再有 `provider` 字段；`WireLineParser` 完全不读 `model`，也不再依赖 `ProviderID`。去重键仍是 `"\(相对路径):\(行起始字节偏移)"`（未变）。
- `HourlyAggregator.aggregate` 返回**一份** `DailyUsageSnapshot`：`today: TokenStats` + 12 个合并的 `HourBucket`。桶不变量与 0003 时期完全一致：索引 0 最旧、末位最新、区间左开右闭 `(startMs, endMs]`、`HOUR_BUCKET_COUNT = 12`、`HOUR_MS = 3_600_000`、末桶是结束于 `nowMs` 的完整一小时。
- `DailyUsageSnapshot.last5h` = `hourly.suffix(5)` 的并集，等价 `[now − 5h, now]`。
- `UsageGroup` 删除；「其他」尾行删除（已经没有「未匹配」这个概念，也就没有需要兜底的桶）。
- 菜单结构：两个 provider section（只有余额 / 配额行）→ 合并用量块（`今日` / `近 5h`）→ 「菜单栏显示」→ 阻止休眠 → 底部动作。
- `ProviderID.fromModelPrefix(_:)` 保留，但唯一用途变成 `fromDefaultModel`（首启菜单栏 provider 推导，见 [0005](0005-menubar-provider-is-explicit.md)）；它不再参与任何用量计算。

## Consequences

- **再也分不出一个 token 是哪个 provider 花的。** 这是直接代价：菜单里的「今日」是两个 provider 的合计，无法拆开，也不打算提供拆分开关。
- `model` 字段在本 app 里**完全不再被读取**：模型标识格式怎么变都不影响用量统计，「其他」桶那类静默少算的失败模式一并消失。
- 0003 里仍然成立、继续承重的两条事实被原样继承：
  1. 每个 agent 的 `wire.jsonl` 完全独立、**跨文件零重复**（实测 600 条记录 600 个不同签名，0 条出现在多个文件里）——因此必须遍历全部 `agents/*/wire.jsonl`，只读 `main` 会严重漏计。这与归属无关，是读取层的不变量。
  2. `usage.record` 是**单次 LLM 调用的增量**而不是累计快照（同一 session 的 `output` 序列实测非单调：187 → 165 → 170 → 1654 → …）——因此直接按字段求和，不做差分。合并统计不会改变这一点。
- 0003 里「`llm.request.provider` 恒为 `"openai"`」的实测结论仍然成立，但现在只是**历史依据**：既然不做归属，这个字段连考虑都不需要考虑。
- 若将来又要按 provider 拆开用量，需要重新引入一个归属依据；现有的 `model` 前缀方案已被判定为「不值得为它维护一整套分组代码」。

## Amendments

### 请求次数并入同一份合并统计（2026-10-10）

菜单的 `今日` / `近 5h` 两行在 token 计数之外增加**模型请求次数**，仍是合并口径、不按 provider / model 区分——理由与 token 完全一致：读者要的是「今天用了多少」，不是「每个 provider 各用了多少」。

- `WireLineParser` 现在认两种行：`usage.record`（贡献 token 四项，`requestCount = 0`）与 `llm.request`（`requestCount = 1`，token 全 0）。一条行只产出一个 `UsageEvent`，两种事实各自求和；去重键、保留窗口、mtime 剪枝、桶边界一律不变。
- 口径是**尝试**而非**计费**：`llm.request` 在请求发起前落盘，重试（`turn.step.retrying`）与被中断（`turn.step.interrupted` / `turn.cancel` / `prompt.aborted`）的尝试只有它、没有对应的 `usage.record`（实测某 session：一个 step 重试 5 次共 6 条 `llm.request`、1 条 `usage.record`）。因此这个数**大于**「拿到 usage 的调用数」——本机全量实测 3133 : 3103。要改成计费口径，把 `requestCount: 1` 从 `llm.request` 分支挪到 `usage.record` 分支即可（单点改动）。
- `kind: "compaction"` 的上下文压缩调用也计入——它同样是一次真实的模型请求。
- `TokenStats` 因此从「纯 token 聚合」扩为「窗口用量聚合」（token + 请求次数）。请求次数不参与 `cacheHitRate` / `totalInputTokens` / `realConsumptionTokens` 等任何 token 派生量；`isEmpty` 把它算作「有内容」（只有请求、没有 token 的窗口不是空窗口）。
- 已知偏差：`llm.request.time` 是发起时刻、`usage.record.time` 是返回时刻，一次跨零点或跨桶边界的调用会把「请求」记在前一个窗口、「token」记在后一个窗口。偏差量级是单次调用的时长（秒级），不影响日 / 小时粒度。**不为此引入配对逻辑**——配对会把重试与中断的尝试重新变成不可见的量，正好丢掉这个指标最有价值的部分。

### 请求次数的信号换成 `step.begin`（2026-11-13）

上面那条改动了计数来源，理由只有一个：**`llm.request` 不再是一个跨客户端可靠的信号**。

- 实测（2026-11-13，本机 18 个当日 wire 文件）：Kimi Code **桌面版** session 当日写出 **498 条 `usage.record`、0 条 `llm.request`**，菜单里的「今日请求」因此塌到 5（那 5 条来自唯一的 CLI session）。同一客户端在 11-07…11-12 的 `llm.request` 与 `usage.record` 还接近 1:1，是当天的版本变更把它变成了只由 CLI 写。
- `context.append_loop_event` 的 `event.type == "step.begin"` 是两种客户端都写的「发起一次模型调用」标记：全量 67 个 wire 文件核过，**每个有请求的文件都有它**，且几乎总是 ≥ `usage.record`（实测某桌面 session 133 : 123、CLI session 5 : 5）。
- 因此 `WireLineParser` 只认两种行：`usage.record`（token 四项、`requestCount = 0`）与 `step.begin`（`requestCount = 1`、token 全 0）。`llm.request` **不再计入**——CLI 也同时写 `step.begin`，两个都数必然双计。同一行族的 `content.part` / `tool.call` / `step.end` 一律不计（`content.part` 正文里出现 `step.begin` 字样也不能误计）。
- 口径从「尝试」收窄为「发起」：被打断（`turn.cancel` / `prompt.aborted`）的尝试仍计入，但同一 step 内的重试（`turn.step.retrying`）不新开 `step.begin`，这部分不再单独计数。代价可忽略（全量实测只有一个旧文件 394 条 `llm.request` vs 391 条 `step.begin`），换来的是跨客户端不再归零。
- 保留窗口、mtime 剪枝、去重键、桶边界、跨零点偏差与「不为配对引入逻辑」全部沿用上面那条；`step.begin.time` 与 `usage.record.time` 同样是「发起 / 返回」两个时刻。

### 用量块收窄为今日 + 最近 10 次性能（2026-12-01）

菜单不再展示「近 5h」：12 小时桶与 `last5h` 删除，`DailyUsageSnapshot` 只留 `today` 与 `recentPerformance`。后者来自 `step.end` 的最近 10 次成功调用（输出速度 / 首字延迟），不并入 `TokenStats`，仍不按 provider / model 区分。决策见 [0014](0014-today-usage-and-recent-performance.md)。
