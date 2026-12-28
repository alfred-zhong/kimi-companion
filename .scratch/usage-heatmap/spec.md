# 用量热力图：历史每日用量与每日用量存档

Status: ready-for-agent

## Problem Statement

菜单里的「今日用量」只回答「今天用了多少」：跨过本地零点，前一天的数字就消失，wire 日志的保留窗口也只到当日零点。用户看不到最近一段时间每天的模型 token 调用量，看不出用量趋势、峰值日与断档。更麻烦的是，用户会定期清理 session 文件（清理会直接删掉 wire 日志），被清理日期的用量如果之前没有归档，就永久统计不到了。

希望像 GitHub 贡献图那样，用一张「过去一年的每日热力图」展示历史每日用量。

## Solution

- 在菜单的合并用量块末尾增加「用量热力图…」，点开一个独立窗口。
- 窗口以 53 周 × 7 天的方格展示过去一年的**历史每日用量**：每格是一个本机时区的自然日，颜色深浅表示该日 token 总量，空日浅灰，非零日按**强度分档**分四档绿。
- 把每日本地汇总的**历史每日用量**写入本机偏好存储（UserDefaults）的单个键，作为**每日用量存档**。
- 写入来源有两处：每个 tick 的**今日用量**与窗口内「全量扫描」按钮读全部历史 Wire Log 后按自然日汇总的**历史每日用量**，两者都以同一规则逐日逐字段取较大值合并进存档（今日值变化时才写）。启动与跨零点都不自动扫描，存档只保留**可见窗口**内的日期，更早的日期裁掉。
- 窗口内没有任何历史数据时提示「点『全量扫描』补齐历史」；全量扫描由独立于窗口的协调者持有，关窗不取消扫描。悬停某格显示该日明细（日期、token 总量、请求次数、↑输入、↓输出、⚡缓存读取、🎯命中率）；标题显示过去一年合计 token；不显示未来日期。

## User Stories

1. As a kimi-companion user, I want a menu entry 「用量热力图…」 at the end of the merged usage block, so that I can open the history view right after seeing today's numbers.
2. As a kimi-companion user, I want a standalone window showing a 53-week × 7-day grid, so that I can see daily token consumption over the past year at a glance.
3. As a kimi-companion user, I want each cell to represent one local-timezone calendar day, so that a day boundary matches what I experience on this machine.
4. As a kimi-companion user, I want the empty day to be light grey and non-zero days shaded in four greens, so that usage intensity is readable without labels.
5. As a kimi-companion user, I want zero-token days to stay blank while any non-zero day gets at least the lightest green, so that "used a little" and "used nothing" are distinguishable.
6. As a kimi-companion user, I want the four intensity levels derived from the percentile thresholds of all non-zero days in the visible window, so that the shading adapts to my own usage scale instead of fixed thresholds.
7. As a kimi-companion user, I want a Less → More legend in the bottom-right corner, so that I can read the shading scale.
8. As a kimi-companion user, I want month labels along the top and Sun / Tue / Thu labels on the left, so that I can orient myself in time.
9. As a kimi-companion user, I want a title reading 「过去一年共 X tokens」, so that I can see the total for the visible window at a glance.
10. As a kimi-companion user, I want to hover over a cell and see a tooltip with the date, token total, request count, ↑input, ↓output, ⚡cache read and 🎯hit rate, so that I can inspect any day's details.
11. As a kimi-companion user, I want future dates within the grid not to be drawn, so that the chart only shows what has happened.
12. As a kimi-companion user, I want the heatmap window to open in light and dark mode with an appropriate green palette, so that it looks right on my system appearance.
13. As a kimi-companion user, I want the heatmap to work when today is the only day with data, so that a fresh install isn't a blank error screen.
14. As a kimi-companion user, I want the app NOT to run any history scan automatically at launch or after the midnight rollover, so that startup and the first tick stay lightweight and no unattended disk-heavy work happens.
15. As a kimi-companion user, I want a 「全量扫描」 button inside the heatmap window, so that I can populate or refresh historical days on demand.
16. As a kimi-companion user, I want a full scan to read all history Wire Logs and merge per-day, per-field maximums into the archive, so that manually scanned days are never shrunk by a smaller re-scan.
17. As a kimi-companion user, I want every tick's today usage to merge with the same per-field maximum rule, so that a smaller value after session cleanup never shrinks or erases today's record.
18. As a kimi-companion user, I want a full scan to never overwrite a larger recorded value, and days already archived to survive session cleanup and post-cleanup ticks, so that the chart doesn't develop holes after cleanup.
19. As a kimi-companion user, I want the archive pruned to the visible one-year window, so that old days don't accumulate forever in preferences.
20. As a kimi-companion user, I want the archive stored as one JSON payload in UserDefaults, so that no new disk file is introduced.
21. As a kimi-companion user, I want a corrupted or undecodable archive to fall back to empty instead of crashing, so that the app keeps working and repopulates on the next tick or full scan.
22. As a kimi-companion user, I want a failed full scan (missing or unreadable session directory) to keep the existing archive untouched, so that a transient disk problem doesn't wipe my history.
23. As a kimi-companion user, I want days deleted by session cleanup to remain in the heatmap if they were already archived, so that the chart doesn't develop holes after cleanup.
24. As a kimi-companion user, I want cleanup to run without an extra synchronous pre-cleanup archive write, so that the cleanup dialog stays responsive and the worst-case loss is bounded to one refresh interval.
25. As a kimi-companion user, I want the heatmap window to update when the archive changes, so that I don't have to close and reopen it to see full-scan results or a new tick's data.
26. As a kimi-companion user, I want the full scan to show a busy state and an inline failure message while it runs / fails, so that I can tell the scan is in progress and why it failed.
27. As a kimi-companion user, I want the history to follow the same merged, provider/model-agnostic scope as today's usage, so that the heatmap is consistent with what the usage block shows.
28. As a kimi-companion user, I want the heatmap color to be driven solely by daily token total (input + cache creation + cache read + output), so that request count doesn't skew the shading.
29. As a kimi-companion user, I want transcript lines from all agents of all sessions counted, so that background agent work isn't missed.
30. As a kimi-companion user, I want the heatmap window to be closed and released when I close it, and to reopen fresh from the menu, so that it doesn't hold state or intercept my input when hidden.
31. As a kimi-companion user, I want a hint 「点『全量扫描』补齐历史」 when the visible window has no history data yet, so that a fresh install doesn't look broken.
32. As a kimi-companion user, I want a running full scan to continue if I close the heatmap window, so that a short accidental close doesn't throw away the work and the result still lands in the archive.
33. As a kimi-companion user, I want the archive written only when today's stats actually changed, so that idle ticks don't rewrite preferences.

## Implementation Decisions

### 口径

- **历史每日用量** = 按本机时区自然日归档的每日**合并口径**完整 Token Stats（输入、输出、缓存创建、缓存读取、请求次数）。沿用 ADR-0006 / 0020，不按 Provider 或模型拆分。
- 日期分桶按事件自带的 epoch 毫秒 `time` 在本机时区归到自然日；`usage.record` 贡献 token，`step.begin` 贡献请求次数，`step.end` 不进入历史每日用量（与现有 WireLineParser 一致，避免双计）。
- 着色只看每日 token 总量，即 `realConsumptionTokens` = 输入（非缓存）+ 缓存创建 + 缓存读取 + 输出；请求次数只进 tooltip。
- 历史扫描遍历全部 `agents/*/wire.jsonl`；单行解析失败 / 非 JSON 跳过，不整轮失败。仅依赖本地文件读取，不写任何 wire 日志。

### 每日用量存档

- 存在 UserDefaults 的单个键里，载荷是「本地日期 `yyyy-MM-dd` → 完整 TokenStats」的 JSON；键名与载荷由独立的存档类型封装。
- **写入规则（统一一条）**：任何写入（tick 的今日用量、全量扫描结果）都按日逐字段取较大值（输入、输出、缓存创建、缓存读取、请求次数各自 max）。只增不减保证清理 session（及其后立即触发的 tick）不回退任何一天；今日用量在不清理时本身单调递增，取 max 等价于覆盖。
- **写档频率**：仅当今日 TokenStats 与存档已有值不同才写，不改变就不碰 UserDefaults。
- **裁剪规则**：只保留**可见窗口**（53 周网格从含今日那周的周日往前推 52 周起、到今日止）内的日期，更早的日期裁掉；存档为空时移除该键，不留空 JSON。
- 存档损坏 / 无法解码 → 回退为空档，下一次 tick 或全量扫描重新填回。

### 全量扫描与 tick 写入

- **不做任何自动历史扫描**：启动与跨零点都不发起读取全部历史的动作；唯一的历史扫描入口是热力图窗口里的「全量扫描」按钮，由用户手动触发。
- 历史读取由独立的历史扫描器完成：流式逐行读全部 `agents/*/wire.jsonl`，复用 `WireLineParser`，不触碰 `WireLogReader` 的保留窗口 / Read Cursor / mtime 剪枝契约（ADR-0004）。
- 全量扫描在后台只负责读日志并算出「日期 → TokenStats」字典；合并 / 裁剪 / 写回在主线程经同一个存档对象完成，与 tick 的写档天然串行，不存在扫描旧值盖掉 tick 新值的竞态。存档对象在内容变化后发布通知，热力图窗口据此刷新。
- 全量扫描由独立于窗口的协调者持有：**关窗不取消扫描**，完成后照常写入存档；重开窗口若仍在扫则显示忙碌态。只允许一个扫描在飞，进行中按钮处于忙碌态且不可重复触发。失败时保留存档不动，并在窗口内给出中文说明。
- 每个 tick 仍照常抓取今日用量；拿到快照就把「今日日期 → 今日 TokenStats」按统一规则合并写入存档（并裁剪），不依赖任何扫描状态；快照缺失 / 本轮报错时不写。
- 清理 session 前不额外刷新 / 写档；最多丢一个刷新间隔的数据。
- 不新增磁盘文件、不新增网络请求、不改 Wire Log 保留窗口与 Read Cursor 契约；唯一新增的持久化就是这一个 UserDefaults 键。

### 热力图窗口与模型

- 独立 `NSWindow`（沿用偏好设置窗口的模式：可关闭、可移动、非模态、关闭即释放、再次从菜单打开时重新读取存档），通过「用量热力图…」打开。
- 网格：53 列（周）× 7 行（周日→周六），右端为包含今日的那一周，**可见窗口**从该周往前推 52 周的周日起、到今日止；范围内晚于今日的格子不绘制。**裁剪、标题合计、分位数统计三者共用这一份可见日集合。**
- **强度分档**：对可见窗口内全部非零日的 token 总量取分位数 p25 / p50 / p75，值 ≤ p25 为第 1 档、≤ p50 为第 2 档、≤ p75 为第 3 档、> p75 为第 4 档；0 为空格。无数据或全零时全部为空档；全相等时全部落入同一档（第 1 档）。
- 配色为固定的五档色（空格浅灰 + 四档绿），支持浅色 / 深色模式。
- 标题：「过去一年共 X tokens」（沿用 CompactFormatter），合计为可见窗口内有值日期之和。
- 可见窗口内没有任何历史数据时，标题下显示一行提示「点『全量扫描』补齐历史」。
- 悬停 tooltip：日期、token 总量、请求次数、↑输入、↓输出、⚡缓存读取、🎯命中率（与现有今日用量行同口径）；自绘 GitHub 风格深色气泡、即时显示、悬停格描边。
- 左侧周几标签 Sun / Tue / Thu，顶部月份标签按列定位，右下 Less → More 图例；窗口里唯一的操作控件是「全量扫描」按钮（忙碌态 + 失败文案）。
- 窗口在存档变化时刷新（tick 写入或全量扫描合并后，经存档对象的变更通知）。
- 菜单入口：`renderMenu` 的合并用量块末尾（今日行、性能行之后、分隔线之前）增加可点击项「用量热力图…」。

## Testing Decisions

- 测试是 `SelfCheck` 进程级断言（`--self-check`，`make test` 等价），不引入 XCTest / Swift Testing。断言只覆盖外部行为与纯函数输出，不测私有实现细节。
- Seams（按最高层优先）：
  1. **tick 编排 seam**（现有 `RefreshController.tick` + Fake `BalanceSource` / Fake `DailyUsageSource` + 临时 UserDefaults suite）：启动首个 tick 与跨零点后的首个 tick 都不发起历史扫描；拿到今日快照后按 max 规则并入存档（沙箱模拟「会话被清理后 tick 拿到更小的今日值」时不回退）；今日 TokenStats 与存档相同则不写；今日用量缺失 / 报错时不写。
  2. **全量扫描 seam**（临时 sessions 目录 fixture，沿用 `WireLogReader` fixture 风格）：多 workspace / 多 session / 多 agent；事件跨多个自然日按本机时区分桶；`usage.record` / `step.begin` / `step.end` 分工；坏行跳过；与存档逐字段取 max 合并；根目录缺失返回失败且存档不变；扫描中 tick 已写入更大今日值时，合并后不被扫描旧值盖小。
  3. **存档 seam**（临时 UserDefaults suite）：JSON roundtrip；统一 max 合并规则；裁剪到可见窗口；空档删键；损坏载荷回退为空；变更通知在内容变化时发布。
  4. **热力图模型 seam**（纯函数）：53 周网格起止与行对齐（含今日那周往前推 52 周）、未来格不出现、裁剪 / 合计 / 分位共用同一可见日集合、分位分档（含全零、全相等、单日数据）、标题合计、空历史提示、tooltip 文案、月份与周几标签位置。
  5. **菜单与窗口 seam**（现有 `StatusBarPresenter.renderMenu` + 热力图窗口的展示状态模型）：用量块末尾出现「用量热力图…」可点击项；窗口的扫描按钮忙碌 / 失败状态文案。

## Out of Scope

- 点击固定 tooltip、拖拽选区、年份切换、按 Provider / 模型拆分、导出数据、清理前自动写档、自动扫描（启动 / 跨零点）、扫描进度百分比、关窗取消扫描。
- 恢复已被裁剪掉的更早日期（存档裁剪掉后不重建）。
- 修改 Wire Log 读取、保留窗口（ADR-0004 / 0014）与清理流程本身。
- 任何新增磁盘文件或网络请求。

## Further Notes

- 本机实测：`~/.kimi-code/sessions` 下 307 个 `wire.jsonl`、约 183 MiB、约 1400 条 `usage.record`，最早事件在 2026-12-09（约 3 周历史）；首屏多数格子为空属正常，全量扫描约 1–2 s，放后台执行。
- 文档：在 `GLOSSARY.md` 已收录 6 个术语（历史每日用量、每日用量存档、可见窗口、全量扫描、用量热力图、强度分档）；实现时补一条 ADR 修订 ADR-0014 的「只看今日」并更新 `docs/backlog.md`、`AGENTS.md`、`CHANGELOG.md`、`META`、`Resources/Info.plist`。
- 已知代价：app 未运行的时段不会自动入档（整天没开、或晚上关掉 app 后继续用 kimi-code），要靠手动全量扫描补；跨零点前最后不足一个 tick 间隔的用量会丢失。
- 约束：SwiftUI 代码不得依赖宏展开属性（`@State` 等），视图内可变状态用 `ObservableObject` + `@ObservedObject`；不新增 `DispatchQueue` / `actor`（除已存在的代理例外）；UI 文案为中文，错误文案复用现有风格。
- Issue tracker：local markdown，本 spec 位于 `.scratch/usage-heatmap/spec.md`。

