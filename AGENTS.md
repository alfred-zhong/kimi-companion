# kimi-companion — Agent 手册

> 面向 AI 助手的仓库协作手册。补充人类规范；不重复常识。决策缘由见 `docs/adr/0001-0015`（0003 已被 0006 取代；0007 的两条被 0009 取代）。

macOS 菜单栏常驻 app（LSUIElement，无 Dock 图标），展示 kimi-code desktop 所用第三方 provider 的余额 / 配额，加一份**合并的** token 用量、模型请求次数与最近 10 次性能（不区分 provider / model）。每 30 / 60 / 120s 刷新（默认 60s）。抓取失败永不空白：菜单栏显示 `?kimi` / `⚠︎<短标签>` / `⚠︎模型`，菜单给出可照抄去改配置的中文说明。「菜单栏显示 ▸」除三个 provider 外还有「自动」：跟随 `default_model` 解析（ADR-0013）。

- **Provider**：当前生效三个 —— `DeepSeek`（账户余额 CNY，金额右侧带峰谷字形 ` 峰` / ` 谷`，ADR-0011）、`OpenCode Go`（5h / 7d / 月度三窗口配额，已用百分比，ADR-0010 的 Amendments 恢复了启用）与 `Kimi`（Moonshot 开放平台可用余额 CNY，单行 `余额 ¥49.59`，`available_balance ≤ 0` 时该行追加 ` ⚠`）。
- 有意不支持 first-party `managed:kimi-code` 账号（`api_key` 恒空、走 OAuth，本地 `oauth/usage` 端点只覆盖该账号）。

## 硬性不变量

- **凭据**：只读 `~/.kimi-code/config.toml` 的内联 `api_key`（ADR-0002）。通用来源 `[providers.<段名>]`；`[services.moonshot_search]` / `[services.moonshot_fetch]` 是**只服务 `Kimi` 的例外**（ADR-0008），不得扩展成通用凭据通道。不写回该文件、不读 Keychain、不读 `api_key_env`（不 `getenv`）、不碰 kimi-code 本地 HTTP server（`server/instances/*.json`、`server.token`、`mcp.json`）。
- **用量是合并的一份**（ADR-0006、ADR-0014）：`usage.record`（token）与 `step.begin`（请求次数）无条件求和；`step.end` 只贡献最近 10 次性能观测（输出速度 / 首字延迟），token 与请求次数恒为 0，**绝不**并入 `TokenStats`。不按 provider / model 分组，`model` / `modelAlias` / `provider` 字段完全不读。菜单里 provider section 只放余额 / 配额；用量块（`今日` + `近N次` 性能行）独立成段，放在所有 section 之后。请求次数是**发起**口径（含被中断的尝试），因此大于或等于「拿到 usage 的调用数」。
- **无磁盘缓存**：每 tick 实时查 provider + 增量读会话日志，Read Cursor 与目录项缓存只在进程内（ADR-0004）。不写 `~/Library/Caches/<bundle-id>/`（`URLSessionHTTPClient` 用 ephemeral 会话，`urlCache == nil`）。运行期持久化只有 UserDefaults（刷新间隔 / 选中 provider / 清理策略）；清理动作的受控写盘是唯一例外（`workspaces.json` / `session_index.jsonl` / `file-history` / `file/index.json`，ADR-0007 / 0009 / 0015）。
- **菜单栏 provider 是显式选择，或用户显式开启的「自动」**（ADR-0005、ADR-0013）：`default_model` 推导只在首启用一次；默认显式选择，此后用户选择优先；「自动」模式下每 tick 按 `default_model` 解析并写入 `selectedProvider`，解析失败置 `.unknown`（标题 `⚠︎模型`），**绝不因抓取失败 / 健康度切换 provider**。
- **不 shell-out 任何上游 CLI**。新增 provider 只需枚举 case + `BalanceProvider.fetch`，外加在 `LiveBalanceSource.captureOne` 的穷尽 `switch` 里声明凭据来源（漏了会编译失败）。
- `ProviderBalanceState.isStale` 是余额侧唯一的退化路径：失败但有旧值时保留旧值并标注。

## 唯一的破坏性能力：清理 Chat Session / 空工作区 / 无主附件（ADR-0007、ADR-0009、ADR-0015）

菜单 `清理 session 文件…` → 后台扫描 → Cleanup Preview → 用户点「确定」才真删 / 真注销（点「取消」什么都不做）→ 结果弹窗 + 完整刷新一次。机制是**直接删文件系统 + 受控写 `workspaces.json` / `file/index.json`**，不走 kimi-code 本地 HTTP 删除接口、不 shell-out 任何外部进程。策略是**合取**（Keep Count ∧ 30 分钟活跃保护 ∧ Retention Days），参数在偏好面板，30 分钟活跃保护是写死的常量。**删除与注销不可撤销**（重新打开文件夹可恢复工作区注册，但 session 与附件不会回来）。

- Keep Count 默认 3、范围 0…20；`0` 只取消保留名额，30 分钟活跃保护与 Retention Days 仍生效。
- 空工作区 = 本次删除计划执行后，其所有 alias bucket 都没有任何 Chat Session 目录；root 不存在也算空。预览单独列节，与 session 删除共用一次确认。
- 注销纪律：只移除同 root 的全部注册条目并写入 `deleted_workspace_ids`（含注册表 alias id、`session_index.jsonl` 同 `workDir` 的 bucket id、扫描时捕获的 alias id）；有改动才写，写前备份为 `workspaces.json.bak-<时间戳>`，`.tmp` 原子替换；apply 前重新读取并只注销「此刻仍注册且仍为空」的工作区。
- **无主附件**：`~/.kimi-code/files/` 里没有任何现存会话引用的 `f_<id>` blob（ADR-0015）。判据 = 扫现存会话文本（`wire.jsonl` / `media/meta/*.json` / `tasks/*/output.log` 等）抽出 `f_` token，出现即视为有主；只被待删会话引用的不算主人；再加 30 分钟保护（`created_at` 缺失回退文件 mtime）。**不按 `media/` 副本判定**（实测多数 blob 没有副本）。引用读不全 → 整轮跳过。
- 附件执行顺序是**先改 `file/index.json` 再删 blob**：索引写失败就整轮放弃（不留指向空文件的条目）；blob 删失败只留下索引里看不到的孤儿，下次扫描仍能从 `files/` 目录枚举里发现。索引缺失 / 损坏 / 不可写 → 整轮跳过并报原因，绝不重建。枚举以目录为准，索引只提供原名与 `created_at`。
- Kimi Code desktop 运行时**只删 session**，跳过工作区级动作与附件阶段（不写 `workspaces.json` / `file/index.json`、不删空 bucket / 空账本、不删 blob），预览与结果都明说「退出后再次清理」。desktop 的 renderer 不会立即刷新工作区列表，通常需要重启 / resync 才看到消失。
- `workspaces.json` / `file/index.json` 缺失 / 损坏 / 不可写：跳过对应阶段并报原因，绝不重建或覆盖；session 删除照常。

绝不触碰：`server/instances/`、`server.token`、`mcp.json`、`search-index/`、`sessions/.index-cache/`、`sessions/.index-dirty/`、`workspace-trust/`、`config.toml`、`server/events/__global__.jsonl`、`file/` 下除 `index.json` 以外的任何文件。`workspaces.json` 与 `file/index.json` 是**仅有的两个例外**：只允许上述注销 / 附件回收路径读写，且遵守备份 / 原子写 / 复审纪律。`files/` 只允许删除判定为无主的 `f_*` blob，不写入、不重命名。`session_index.jsonl` 修剪只摘「有 `sessionDir` 字段且该目录不存在」的行；墓碑行（无 `sessionDir`）与不可解析的行原样保留；有改动才写，写前备份为 `…bak-<时间戳>`。

## 架构 / 数据流

```
@main KimiCompanion.main → AppDelegate.applicationDidFinishLaunching（DI 装配）
  installMainMenu · KimiConfigSource · SettingsStore · WireLogReader
  LiveBalanceSource（ProviderID.supported 并发各跑一遍）· LiveDailyUsageSource
  RefreshController · SessionCleanup · SleepGuard · SettingsWindowController · StatusBarController

tick: balanceSource.capture → config.load → 逐 provider[凭据来源判定 → 凭据检查 → fetch] → BalanceCapture
        → MainActor.run { state.applyBalance(balanceOutcome(for:)) }
      dailySource.capture → reader.events → aggregator.aggregate → (DailyUsageSnapshot, nil)
        → MainActor.run { applyDaily(snap:err:) }
清理: cleanup.scan(now:policy:) → CleanupPlan（session 判定 + 空工作区 / 空 bucket + 注册表问题）
        → CleanupPresenter.previewContent(desktopRunning:) → NSAlert
        → 用户「确定」→ cleanup.apply(plan:now:allowWorkspaceRemoval: !isDesktopRunning())
        → CleanupOutcome → 结果 → controller.tick()
```

DI 全走构造器注入，无 Service Locator / 全局单例。

## 命令

```bash
make build   # = ./build.sh：swift build -c release + 拼 .app + ad-hoc codesign
make run     # build 后 open build/kimi-companion.app
make test    # swift run kimi-companion --self-check（必跑）
make clean   # rm -rf build .build
```

`CONFIG=debug make build` 可编 debug。发布前必跑：`swift build -c release && swift run kimi-companion --self-check`（期望 `[self-check] OK (全部通过)`）`&& ./build.sh`。

## 约定

### 异步
- 不引入 `DispatchQueue` / `actor`（`WireLogReader` 用 `NSLock`，`SleepGuard` 用 `@MainActor`）。fetch 用 `async/await`，回主线程 `await MainActor.run { … }`，Combine 桥接 `MainActor.assumeIsolated`。
- tick 在 `Timer.scheduledTimer`（`RunLoop.main` + `.common`）上调度，带 50% `tolerance`（60s 档实际 60–90s 触发，允许 timer coalescing / App Nap 合并唤醒），每次 fire 包 `Task { @MainActor in await controller.tick() }`。`StatusBarController.init` 额外 fire 一次首次 tick；timer 首次 fire 在 interval 之后，不构成重复。
- `WireLogReader.events(now:)` 是同步阻塞 I/O：调用方保证不在主线程直接调。

### 错误处理
- `HTTPError`：`timeout | unauthorized(status:) | rateLimited | server(status:) | invalidResponse | missingCredential`；非 2xx 在 `URLSessionHTTPClient` 里就分类。
- 各 provider 的 `decode` 宁可 `throw .invalidResponse` 也不展示凭空的 `¥0.00`：DeepSeek 的 `balance_infos` 缺失 / 为空 / 不可解析 → 报错；OpenCode Go 三窗口 all-or-nothing；`Kimi` 的 `code != 0` / `status != true` / 三个余额字段（`available_balance` / `voucher_balance` / `cash_balance`）任一不可解析 → 报错（`jsonDouble` 兼容字符串与数字两种数值形状）。
- 单 provider 失败被 `LiveBalanceSource.captureOne` 收敛成 `ProviderCapture(failure:)`，**不 throw 出 Source**：一个 provider 的失败绝不短路另一个。
- `LiveBalanceSource.humanReadable(_:)` 把 `HTTPError` 映射成中文文案（`请求超时 (10 秒)` / `鉴权失败 (401)` / `请求过快 (429)` / `服务异常 (5xx)` / `响应解析失败` / `凭据缺失`），缺省回退 `localizedDescription`。
- `ProviderFailure` 是类型化枚举而非裸字符串：菜单栏短标签（`⚠︎配置` / `⚠︎凭据`）与菜单长文案都由它纯函数派生。`.credentialSection(reason)` 目前只有 `Kimi` 走到（段不存在 / `api_key` 为空 / 只用 `api_key_env`），中文 reason 由 `KimiProvider.credentialPreflight` 拼好，短标签仍是 `⚠︎凭据`。

### 状态 / DI
- `AppState`（`final class : ObservableObject, @unchecked Sendable`）持 8 个 `@Published`：`configMissing` / `balances` / `daily` / `lastDailyError` / `caffeinateSession` / `selectedProvider` / `autoEnabled` / `autoFailure`。所有修改必须经过 setter，setter 都在主线程被调用；`balances` / `daily` / `lastDailyError` 的 setter 在值未变时直接 return、不 publish（每分钟一次 tick 多数时候没有新事实）。`selectedProvider` 在自动模式下是每 tick 解析出的值，解析失败时为 `.unknown`（只存在于内存）。
- 余额是 **per-provider 字典** `[ProviderID: ProviderBalanceState]`，不是单个快照；逐 provider 的合并细节封在 `RefreshController.balanceOutcome(for:)`。
- 倒计时不走 `AppState`：菜单侧 `CountdownTicker` 按秒 in-place 改 `NSMenuItem.title`，`SleepGuard` 只用一次性到期定时器。
- 所有跨任务类型 `Sendable`；跨线程持有者用 `@unchecked Sendable` + 命名 setter。

### 命名 / 模板
- 值类型优先（`struct BalanceResult` / `TokenStats` / `StepPerformance` / `RecentPerformance` / `DailyUsageSnapshot`），行为 / 纯函数走 `enum` 单例（`BalanceRegistry` / `SelfCheck` / `CompactFormatter` / `BalanceFormatter` / `DailyUsageAggregator` / `StatusBarPresenter` / `LogoCatalog` / `MenuBarSelection`）。
- `ProviderID.supported`（`[.deepseek, .opencodeGo, .kimi]`）是「菜单里永远都在的 provider」的唯一来源；抓取循环、「菜单栏显示」子菜单、`default_model` 前缀解析都只读它。它的顺序只是**其余** provider section 的相对顺序：菜单里选中者置顶（`StatusBarPresenter.orderedProviders(selected:)`，ADR-0012），子菜单保持固定顺序（「自动」+ `supported` 原序）以免条目跳位。`allCases` 含 `.unknown`，作 `default_model` 前缀未匹配的哨兵、自动解析失败时 `selectedProvider` 的内存值、以及 logo / 查表缺省分支。`Kimi` 的 `configSectionName`（`"Kimi"`）只承担展示名与前缀匹配，**不代表存在 `[providers.Kimi]` 段**（凭据走 `[services.*]`）。

### 文案 / 标题
- 错误文案集中在 `ProviderFailure.menuText(provider:)` + `LiveBalanceSource.humanReadable(_:)`，新增错误显示分支优先复用。
- `renderTitle` 优先级：`configMissing("?kimi") > 自动解析失败(⚠︎模型) > 选中 provider 的 result > 其 failure(⚠︎<短标签>) > "···"`，**只看选中 provider**。`?kimi` / `⚠︎模型` 两个「无 provider」分支不追加 ☕、也不显示 logo。所有分支头部补两个 Thin Space（`\u{2009}\u{2009}`）拉开 logo 与文字间距；caffeinate 激活时余额右侧追加 ` ☕`（`\u{2615}`，咖啡色 `#8B5A2B`）。选中 DeepSeek 且余额有值时，金额与 ` ☕` 之间恒定追加峰谷字形 ` 峰` / ` 谷`（ADR-0011）：失败、`configMissing`、节假日表未覆盖的年份一律不挂；`renderTitle` / `renderMenu` 都接受 `now:` 参数（默认 `Date()`），`SelfCheck` 靠它把断言钉死在固定时刻。
- 时间：`formatHMS(_:)` → `HhMm`；`formatDuration(_:)` → `≥24h` 用 `XdYh`、否则 `HhMm`，全程无空格。
- 用量行（`StatusBarPresenter.dailyLine`）：`今日 · 请求 N · ↑in · ↓out · ⚡cacheRead · 🎯hit%` 与 `近N次 · <speed> tok/s · 首字 <x.x>s`，两份都是**合并口径**；性能行没有可用样本时整行隐藏。菜单里只有这两行，没有 per-provider 用量行，也没有「其他」行。请求次数走 `CompactFormatter`，与 token 同一进位数。
- 本 app **不写日志文件**，也不 `print` 运行时信息（`SelfCheck` 的 `print` 是唯一输出）。

### 用量窗口 / 进度条不变量
- `DailyUsageSnapshot.today` 是本地零点到现在的合并合计；保留窗口 = 今日零点，跨零点后从零开始。
- `recentPerformance` 只含今日、`finishReason` 不是 `error` / `interrupted`、`output > 0` 且 `decodeMs > 0` 的最近 10 个样本；速度用 pooled（`Σoutput ÷ ΣdecodeMs`），首字用算术平均；样本不足 10 个时行首写实际数，0 个时隐藏整行。
- 事件 `tsMs < todayStartMs` 不算「今日」但**仍可**进小时桶（窗口可跨零点）；`hoursAgo ∉ [0, 12)` 才丢。去重键 `"\(relPath):\(lineOffset)"`，不要改成其它样式。
- 请求次数与 token 走**同一套今日边界**（同一个 `TokenStats` 上求和），但时间戳来源不同：`step.begin.time` 是发起时刻、`usage.record.time` 是返回时刻。因此一次跨零点的调用会把请求记在前一天、token 记在今天（偏差量级 = 单次调用时长）。不要为此引入配对逻辑。
- 请求次数取 `context.append_loop_event` 的 `event.type == "step.begin"`，**不取** `llm.request`：Kimi Code 桌面版不写 `llm.request`（2026-11-13 实测当日 0 行 / 498 行 `usage.record`），只有 CLI 写；`step.begin` 两种客户端都写，是唯一客户端无关的「发起一次模型调用」标记。该口径含被中断的尝试（只有 `step.begin`、没有 `usage.record`），但同一 step 内的重试（`turn.step.retrying`）不新开 `step.begin`，这部分尝试不计入。`step.end` 同样不计为请求，它只提供性能观测。要改成计费口径（= `usage.record` 行数）只需把 `WireLineParser` 里的 `requestCount: 1` 挪到 `usage.record` 分支。
- 段色：`isOK == false` → 强制红；否则 `<70` 绿 / `70–90` 黄 / `>90` 红。
- 进度条行宽：右区（状态串 / 重置倒计时）按本行文本实测预留（`trailingWidth(for:)`，无文本 0，下限 `minTrailingRegionWidth` 84pt），条长下限 `minBarWidth` 150pt，右区文本距视图右缘 `trailingRightMargin` 20pt；视图宽度取 `minimumWidth(hasLeftLabel:trailingWidth:)`，整行铺满、三窗口正常形态条长一致。**不要**退回「固定预留宽度 + 240pt 底宽」的写法。

### 添加 Provider
1. `ProviderID` 加 `case`（`rawValue` 小写连字符，如 `opencode-go`）+ `configSectionName`（逐字段名）+ `displayName`。像 `Kimi` 一样没有 `[providers.*]` 段时，`configSectionName` 只承担展示名与前缀匹配。
2. `Balance/Providers.swift` 加 `struct XxxProvider: BalanceProvider`，实现 `hasCredential(creds:)` + `fetch(creds:http:) async throws`。凭据经 `CredentialSource`（`TomlCredentialSource` 实现，只读 config.toml），默认读自己的 `[providers.<段名>]`。**provider 可以刻意偏离**（`Kimi` 读 `[services.*]`、端点写死，ADR-0008），但偏离必须（a）在 `captureOne` 的穷尽 `switch` 里显式声明凭据来源，（b）单独记一条 ADR。
3. `BalanceRegistry.provider(for:config:)` 补路由（`base_url` 从 `config?.provider(id.configSectionName)?.baseURL` 取，经 `normalizeBaseURL` 去尾斜杠 + 强制 HTTPS；写死端点的 provider 不读 `base_url`）。
4. 加入 `ProviderID.supported`（决定其余 section 的相对顺序与子菜单里 provider 的顺序；子菜单第一项固定是「自动」；菜单里选中者置顶，ADR-0012）。
5. percent 型给 `quotaWindows`（`StatusBarPresenter.valueItems` 自动渲染成进度条行）；金额型给 `balance` + `currency`，`isAvailable == false` 时余额行自动追加 ` ⚠`。
6. `LogoCatalog.assetBaseName(for:)` 补 logo 基名，并把 `Resources/<基名>@2x.png` / `@3x.png` 落地（`build.sh` 自动复制）。
7. `SelfCheck` 补路由 / 解码 / URL / 凭据预检断言（`Kimi` 的解码与凭据预检三分支、config `[services.*]` 解析是现成模板）。

## 关键文件

| 文件 | 角色 |
|---|---|
| `App.swift` | `@main` 入口 + DI 装配 + `--self-check` 分派 + 最小主菜单（含「编辑」，偏好窗口才能 Cmd+V） |
| `RefreshController.swift` | tick 编排 + `AppState`（`ObservableObject`，8 个 `@Published`）+ 自动模式解析落位（`setAutoEnabled` / `enableAuto` / `selectProvider` 退出自动，ADR-0013） |
| `SelfCheck.swift` | 进程级断言入口（`static run() -> Int`，968 个 `check(...)` 调用点） |
| `Model/Models.swift` | 共享值类型：`ProviderID` / `MenuBarSelection`（含 `resolveAuto`）/ `MenuBarAutoResolution` / `MenuBarAutoFailure` / `BalanceResult` / `QuotaWindow` / `ProviderFailure` / `ProviderCapture` / `ProviderBalanceState` / `TokenStats` / `StepPerformance` / `RecentPerformance` / `DailyUsageSnapshot` / `CaffeinateBucket` / `CaffeinateSession` / `RefreshInterval` |
| `Balance/Providers.swift` | `BalanceProvider` 协议 + `DeepSeekProvider` + `OpenCodeGoProvider` + `KimiProvider` + `jsonDouble` + `BalanceRegistry` + `normalizeBaseURL` |
| `Balance/CredentialSource.swift` | 凭据路径解析（`resolve(_ name:)`）：裸段名查 `[providers.*]`，`services.<段名>` 查 `[services.*]`（`Kimi` 专用） |
| `Balance/HTTPClient.swift` | `HTTPClient` 协议 + `URLSessionHTTPClient`（仅 HTTPS，ephemeral 会话不落盘）+ `HTTPError` |
| `Balance/BalanceFormatter.swift` | 状态栏 / 菜单文案：`statusBarText` / `menuBarText` / `formatHMS` / `formatDuration` |
| `Config/KimiConfigSource.swift` | `config.toml` 读取（`KimiConfigLoad` / `KimiConfig.credentialSection(_:)`，`[providers.*]` 与 `[services.*]` 两张表）+ `TomlCredentialSource` |
| `Refresh/LiveSources.swift` | 生产 `LiveBalanceSource`（三 provider 并发抓取，失败隔离）/ `LiveDailyUsageSource` + `humanReadable(_:)` |
| `Refresh/SnapshotError.swift` | `SnapshotError` + `BalanceCapture` / `BalanceSource` / `BalanceRefreshOutcome` / `DailyUsageSource` |
| `Refresh/Fakes.swift` | `FakeBalanceSource` / `FakeDailyUsageSource`（SelfCheck 用） |
| `Usage/WireLineParser.swift` | 单行 `usage.record`（token 四项）/ `step.begin`（`requestCount = 1`）/ `step.end`（性能观测，token 与请求恒 0）→ `UsageEvent`；只取 `time` 与各自的事实字段，不读 `model` / `modelAlias` / `provider`；`llm.request` 不再计入 |
| `Usage/WireLogReader.swift` | 增量读取 + 进程内 Read Cursor + 目录项缓存 + 保留窗口（ADR-0004 与其 Amendment）；对三种事件行一视同仁 |
| `Usage/DailyUsageAggregator.swift` | 今日合并 `today`（token 与请求次数同轴求和）+ 最近 10 次性能（pooled 速度 / 首字均值）；不按 provider 分组 |
| `Usage/Formatting.swift` | `CompactFormatter.format(Int)` K/M/B + `999_500 → "1.0M"` |
| `SleepGuard/*.swift` | `SleepGuard`（单会话 IOPMAssertion）/ `IOPMAssertionAdapter`（system + display 成对）/ `SessionExpiryTimer`（一次性到期）/ `CountdownTicker`（1Hz，只在菜单打开期间启停）/ `CountdownFormatter` |
| `Cleanup/SessionCleanup.swift` | 扫描 + 执行清理（唯一破坏性能力，ADR-0007 / 0009 / 0015）：session 目录 / 孤儿事件 / 索引 / 账本 + 空工作区注销与空 bucket / 空账本 + 无主附件回收与 `file/index.json` 修剪；纯 Foundation，`Sendable` 值类型上的 `async` 包装 |
| `Cleanup/CleanupPresenter.swift` | 清理的全部用户可见文案（纯函数、无 AppKit）：`humanBytes` / `previewContent` / `noDeletionDiagnostic` / `workspaceListing` / `attachmentListing` / `completionContent` |
| `UI/StatusBarController.swift` | `NSStatusItem` + `NSMenu` + `Timer`（50% tolerance）+ Combine sink；同一轮 run loop 的状态更新合并成一次渲染，title / chrome / logo / boundary `Timer` 值未变则不重设；按下一个峰谷切换点挂一次性 `Timer` 只重绘标题（ADR-0011）；`cleanupSessions()` 编排「扫描 → 预览 → 执行 → 结果」，带 `cleanupInFlight` 重入闸 |
| `UI/StatusBarPresenter.swift` | 纯函数展示层：`renderTitle` / `renderChrome` / `renderMenu` + `orderedProviders(selected:)`（选中者置顶，ADR-0012）+ 自动模式子菜单与 `⚠︎模型` 分支（ADR-0013）+ `MenuItemSpec` / `UsageBarSpec` |
| `Balance/DeepSeekPricing.swift` | 峰谷纯函数（ADR-0011）：固定 `Asia/Shanghai`，工作日 `09:00–12:00` / `14:00–18:00` 为峰时，周末与节假日全天空闲；内置 2026 / 2027 放假日期表，表外年份返回 `.unknown`；含下一次切换点与文案（`高峰` / `低谷`、`峰` / `谷`） |
| `UI/UsageBarMenuItemView.swift` | 自绘用量进度条菜单项（轨道 + 段色填充 + 重置倒计时） |
| `UI/CleanupAlertPresenter.swift` | `NSAlert` 接线（预览 / 结果 / 固定 220pt 可滚动等宽详情区）；LSUIElement 下弹窗前自己抢焦点（`positionWindow` 先 `layout()` + `center()` 摆位，否则窗口停在 alert 默认 frame 的屏幕左上） |
| `UI/SettingsWindow.swift` | `SettingsStore`（`@Published` × 镜像 UserDefaults；`selectedProvider` = 最后一次显式选择，`menuBarAuto` = 自动开关，ADR-0013）+ `NSHostingController<SettingsView>`（刷新间隔 + 清理策略两项 `Stepper`；Keep Count 范围 `0…20`，`0` 显示「不保留」） |
| `Brand/LogoCatalog.swift` | `ProviderID` → `NSImage` 查表 + template 标记；未知 provider 返回 nil |
| `Resources/Info.plist` | **`LSUIElement=true`**、`CFBundleIdentifier=com.alfred-zhong.kimi-companion`、`CFBundleIconFile=AppIcon`、`LSMinimumSystemVersion=13.0`、版本 `0.9.1`（build `14`，与 `META` 同步） |
| `Resources/provider_*.png` | 菜单栏 logo（`@2x` / `@3x`，无 `.color.png` 兜底） |
| `Resources/AppIcon.icns` | app 图标（`CFBundleIconFile` 指向；Finder / `NSAlert` 用）。由 `Tools/make-appicon.swift` 生成，勿手改 |
| `Tools/make-appicon.swift` | 图标生成脚本（不在 SwiftPM target 里，`swift Tools/make-appicon.swift` 直接跑；改设计改这里再重新生成） |
| `docs/adr/0001-0014-*.md` | 现行决策记录（见文首；0007 的两条被 0009 取代） |
| `Package.swift` / `Package.resolved` / `Makefile` / `build.sh` | SwiftPM 入口（`swift-tools-version: 5.9`，macOS `.v13`，唯一外部依赖 `TOMLKit`）/ 锁定 TOMLKit 0.6.0（随仓库提交）/ 常用命令 / 构建 + 拼 `.app`（复制 `Resources/*.png` + `*.icns`）+ ad-hoc 签名 |

## 运行 / 工具链

- macOS 13.0+，Apple Silicon / Intel 均可。纯 Swift in-process，无 Node / Python / 外部进程依赖。
- **构建环境是 Command Line Tools only**（`xcode-select -p` → `/Library/Developer/CommandLineTools`），`xcodebuild` 不可用。实测工具链：macOS 27 SDK、Swift 6.4。
- CLT-only 下每次链接都会有两行 `ld: warning: search path '…/CommandLineTools/Developer/…' not found`（`…/Developer/usr/lib` 与 `…/Developer/Library/Frameworks`）：`xcrun --show-sdk-platform-path` 在只装 CLT 的机器上查不到（`unable to lookup item 'PlatformPath' from command line tools installation`），SwiftPM 于是拿 `xcode-select -p` 当平台目录拼出这两个并不存在的路径。**与本仓库代码无关**——同一台机器上任何 SwiftPM 包（含 `swift build` 新建的空包）都这样。要真修掉，一次性把目录建出来即可（ld 只对「不存在」的搜索路径告警，建出来的空目录没有任何副作用）：`sudo mkdir -p /Library/Developer/CommandLineTools/Developer/usr/lib /Library/Developer/CommandLineTools/Developer/Library/Frameworks`。不要为了消这两行往 `Package.swift` 塞 `-Xlinker -w`（那是压掉**全部**链接告警，在有 Xcode 的机器上纯属多余）。
- **SwiftUI 代码不得依赖宏展开的 API**（`@State` / `@StateObject` / `@Environment` / `@Bindable`）：macOS 27 SDK 起它们是外部宏，插件 `libSwiftUIMacros.dylib` 只随 Xcode 提供，CLT 下编译会以 `plugin for module 'SwiftUIMacros' not found` 失败。视图内可变状态一律用 `ObservableObject` + `@ObservedObject`。
- 包管理 SwiftPM；唯一外部依赖 `TOMLKit`（`from: 0.6.0`）。不新增 Conan / CocoaPods / Carthage。
- 签发只做本机 ad-hoc（`codesign --force --deep --sign -`），不做 Developer ID 公证。不新增 `LaunchAgent` plist，app 不自启。
- provider 请求走 ephemeral `URLSession`（无 URLCache / cookie / 凭据持久化），未配 `NSAppTransportSecurity` 例外；新增端点必须 HTTPS 且经 `normalizeBaseURL`（去尾斜杠 + 强制 https + 回退官方默认）。`Kimi` 的端点是写死的 https 国内站 `api.moonshot.cn`，不经 `normalizeBaseURL`。`OpenCode Go` 的 `base_url` 可能是 **OpenAI 兼容地址**（末尾 `…/inference/go/openai/v1`，kimi-code 就是这个写法）：`/usage` 挂在 `…/inference/go/v1/usage`，拼路径前必须摘掉 `openai` 段（`OpenCodeGoProvider.usageBaseURL`），否则 404。

## 测试

- 无 XCTest / Swift Testing：测试以 **`SelfCheck` 进程级断言**形式存在，由 `--self-check` 调用（`make test` 等价）。
- 新增断言：在 `SelfCheck.run()` 内追加 `check("...", cond)`（纯函数 + `Bool` 条件）。不要引入 XCTest。
- 退出码：0 = 全部通过（`[self-check] OK (全部通过)`）；1 = 任意失败（`[self-check] FAIL (N):` + 失败 label）。
- 覆盖：各 provider 解码 / URL / 凭据预检（含 `Kimi` 三分支与 config `[services.*]` 解析）、`TokenStats`（含请求次数不参与 token 派生量）/ `CompactFormatter` / `BalanceFormatter` 边界、`MenuBarSelection`（首启推导 + `resolveAuto` 的三 provider / 小写 rawValue / 缺失 / 无 `/` / 未匹配前缀 / first-party）、自动模式（`⚠︎模型` 标题与 `?kimi` 优先级、子菜单 ✓ 语义与失败后缀、`.unknown` 回落原序、tick 跟随 / 抓取失败不换源 / configMissing 保持 / 显式选择退出、`menuBarAuto` 持久化）、`DeepSeekPricing`（峰时窗口左闭右开 / 午间低谷 / 周末与调休上班日 / 节假日 / 表外年份 / 切换点跳过周末 / 字形与文案）、`DailyUsageAggregator` 今日边界与最近 10 次性能（截断 / 过滤 / pooled 速度 / 首字均值）、`WireLineParser` / `WireLogReader` 增量契约（含三种事件行混排、目录项缓存的失效与等价全量）、`RefreshController.tick` 编排（成功 / 失败 / 恢复 / stale / 配置缺失）、`StatusBarPresenter` 三渲染函数与菜单结构、`UsageBarMenuItemView` 段色与最小条宽、`SleepGuard` 到期与取消、`LogoCatalog` 资源、app 图标（icns 落地 / magic / `CFBundleIconFile` 同名 / 尺寸档位）、清理（合取四分支 / Keep Count 0 / `humanBytes` / 预览与完成文案 / `session_index.jsonl` 修剪 / 空工作区注销与复审 / alias tombstone / `workspaces.json` 备份与未知字段保留 / 损坏注册表跳过 / 无主附件判定与 30 分钟保护 / `file/index.json` 修剪与备份 / 索引缺失与损坏整轮跳过 / 桌面端跳过附件 / 临时目录端到端）。
- 手动烟测：`open build/kimi-companion.app` 看菜单栏是否渲染出选中 provider 的余额 / `¥X.XX` / `X%` 与 logo；Finder 里 `build/kimi-companion.app` 是否显示自绘图标（不是通用图标）；「菜单栏显示」四个选项切换是否即时生效并带 ✓、重新打开菜单后选中的 Provider 是否排在第一段（子菜单条目位置不应跳动）；选「自动」后菜单栏是否在一个 tick 内变成 `default_model` 对应的 provider，把它改成不支持的 provider（如 `zenmux/foo`）是否显示 `⚠︎模型` 且子菜单给出未匹配前缀，改回后是否自动恢复，自动模式下点任一 provider 是否退出自动；「立即刷新」是否即时重抓；偏好面板档位是否 ~1 个 tick 内生效（工作区保留数能减到「不保留」）；「阻止系统休眠」是否变咖啡色胶囊 + ` ☕`、倒计时是否只在菜单打开时走动；「清理 session 文件…」是否弹出预览、点「取消」是否什么都没删；预览里是否单独列出空工作区、确认后 `workspaces.json` 是否留下 `.bak-<时间戳>`、重启 Kimi Code 后空工作区是否从侧边栏消失。`Kimi` 凭据来自 `[services.moonshot_search]`：改掉 / 删掉那把 `api_key` 应看到 `⚠︎凭据` + 中文说明，而不是空白或 `¥0.00`。
- **不要**靠 unit test 覆盖率衡量进度；当前靠 `SelfCheck` + 人工菜单栏检查。

## 提交前

- 上文「硬性不变量」「清理」全部仍成立。
- `SelfCheck` 通过、`build.sh` 成功、`build/kimi-companion.app` ad-hoc 签名通过 `codesign -dv` 校验。
- `CHANGELOG.md` 已按项目规范补条目（只写新增特性 / 变更 / Bug 修复，不写常规版本迭代与依赖更新）；`META` 与 `Resources/Info.plist` 的版本号同步。
- 改过图标设计（`Tools/make-appicon.swift`）后重新生成 `Resources/AppIcon.icns`，别只改脚本不落产物。
