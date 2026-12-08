# 0019 — CommandCode 的三窗口配额（未公开 `/alpha/*` 接口）

新增第四个 provider `CommandCode`，形态与 `OpenCode Go` 一致（三窗口已用百分比），但额度是美元、上限随模型浮动，而且接口没有官方文档。

## Status

已采纳（Accepted）。

## Context

- 用户订阅了 Command Code 的 GOAT 套餐（`individual-goat`）。kimi-code 里已有 `[providers.CommandCode]`，`base_url = https://api.commandcode.ai/provider/v1`，内联 `api_key` 可用，因此不需要新的凭据机制。
- 官方文档只公开了 `/provider/v1/{chat/completions,responses,messages,models}`，**没有**额度查询接口。额度数据在未公开的 `/alpha/*` 系列上（社区项目 `cmdcode2api`、`commandcode-usage` 已逆向使用）。
- 三类值得记录的实测事实（2026-12 实测）：
  1. **没有月度窗口对象**。`windowLimits` 只有 `fiveHour` / `weekly`；月度额度只能由 `credits.monthlyCredits`（剩余）加 `/alpha/usage/summary` 的 `totalMonthlyCredits`（本期已花）推导。实测 `69.9369 + 0.0631 = 70.00`，正是该模型的 $70 额度。
  2. **上限随模型浮动**。同一账号实测 5h `cap 14`、7d `cap 35`，恰为 $70 的 20% / 50%；换到 $100 额度模型会变成 20 / 50。任何硬编码都会在换模型后给出错误的百分比。
  3. **全局 `limited` 不是限流信号**。实测 `limited: true` 而两窗 `exceeded: false`、全局 `exceeded: null`。把它接成红色会让进度条常驻红色。
- 两个额外的工程坑：`/alpha/*` 挂在裸域名下（不在 `base_url` 的 `/provider/v1` 前缀下）；Cloudflare 按 User-Agent 拦截（`Python-urllib/*` 返回 1010，`curl/*` 与 app 自身 UA 均 200）。
- 官网的额度卡片是三个窗口的**纯百分比**进度条（5 小时 / 每周 / 每月），不显示美元金额。

## Considered Options

1. **只显示 5h / 7d 两条**（否决）：结构上少一个窗口，会被读成「这个套餐只有两个限额」。
2. **用 `planId` 查静态表得到月度上限**（否决）：上限随所用模型浮动，静态表在换模型后必然错，且错得无声无息。
3. **所有窗口 all-or-nothing**（否决）：月度依赖另外两个端点，一个抖动就把 5h / 7d 的可用数据一起丢掉。
4. **三窗口纯百分比 + 分层降级**（选定）：与官网一致，月度分母来自真实服务端数据，缺失时如实说明。

## Decision

- 菜单形态：三条进度条 `5h` / `7d` / `月度`，标签沿用 `OpenCode Go` 的短词（不是官网的「5 小时限额」——进度条左侧空间有限，且两个 provider 同词形便于横比）。条尾只有百分比，**不显示任何美元金额**（对齐官网）。
- 菜单栏标题：5h 窗口的已用百分比，与 `OpenCode Go` 同形。
- 百分比一律 `used / cap × 100`，`cap` 全部取自响应，**绝不硬编码**。`cap <= 0` 或 `used` 不可解析 → 该响应判 `invalidResponse`，不画 `0 / 0` 的假条。
- 月度分母 = `credits.monthlyCredits + usage.summary.totalMonthlyCredits`；`purchasedCredits` / `freeCredits` **不计入**（那是窗口外的独立余额，混进来会让月度条在充值时突变）。
- 月度重置时间取 `subscriptions.data.currentPeriodEnd`（账期结束，如 2027-01-08），不是 `sandboxMinutes.resetAt`（那是沙箱额度）。
- 端点分工与降级：
  - `/alpha/billing/credits` 是**硬依赖**，失败 → 整段 `⚠︎<短标签>`，与其它 provider 一致。
  - `/alpha/usage/summary` 失败 → 月度条退化成一行 `月度 · 用量统计不可用`（`QuotaWindowGap`），5h / 7d 照常。
  - `/alpha/billing/subscriptions` 失败 → 月度条仍然画，只是没有倒计时（`QuotaWindow.resetsAt` 允许为 nil）。
  - 三个请求并发发出（互不依赖），总耗时等于最慢的那个。
  - **不调** `/alpha/whoami`：单账号账号的 `org` 为 null，三个端点不带 `orgId` 均正常返回。
- `isOK` 只看**每个窗口自己的** `exceeded`；全局 `limited` / `exceeded` / `belowThreshold` 一律忽略。`status` 由 `exceeded` 派生为 `"ok"` / `"exceeded"`，`QuotaWindow.isOK` 的既有契约不变。
- URL：从 `base_url` 剥掉 `/provider/v1`（或 `/provider`）再拼 `/alpha/*`；请求显式带 `User-Agent`（Cloudflare 1010）。
- 解析宽松：camelCase / snake_case、数字或字符串、epoch 秒 / 毫秒 / ISO 全收（未公开接口的字段漂移是常态）。
- **Logo 需要加工才能用**：官网 favicon 是「不透明圆角方块 + 白色绳结」。菜单栏 logo 以 template 方式渲染（AppKit 只看 alpha），直接拷过去会得到一整块实心方块。故新增 `Tools/make-provider-logo.swift`：从官方 PNG 里按亮度阈值提取白色线条、丢底色，裁到线条外接正方形后高质量缩放出 `provider_commandcode@2x/@3x.png`。它与 `make-appicon.swift` 同类——改设计改脚本并重新生成产物，不要只改脚本。
- 位置：`ProviderID.supported` 插在 `.opencodeGo` 与 `.kimi` 之间（两个订阅型配额相邻，两个余额型分居两端）。

## Consequences

- 引入一个未公开接口依赖。它的字段一旦变动，5h / 7d 会整段报 `响应解析失败`（而不是静默错值），月度会退化成说明行；`SelfCheck` 用真实响应快照 + cap 缩放断言守住这两条。
- `QuotaWindow.resetsAt` 从 `Date` 变为 `Date?`：所有消费方（presenter 的 `windowItem`）都要处理「有百分比、无重置时间」。月度窗是第一个产生 nil 的窗口。
- `BalanceResult` 新增 `quotaWindowGaps`；只有 `CommandCode` 会产生非空值，但它对展示层是通用概念（「结构上应该有、这次没拿到」）。
- ADR-0010 曾经的「provider section 只放余额 / 配额」在本 provider 上依然成立：三条进度条与一条 gap 说明都属于配额。
