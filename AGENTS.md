# kimi-companion — Agent 手册

macOS 13+ 菜单栏常驻 app（`LSUIElement`，无 Dock 图标）：展示 kimi-code desktop 所用第三方 Provider 的余额 / 配额，加一份合并口径的今日 token、请求次数与最近 10 次性能。刷新间隔 30 / 60 / 120s（默认 60s）。

- **Provider**：`DeepSeek`（CNY 余额，金额旁带 ` 峰` / ` 谷`）、`OpenCode Go`（5h / 7d / 月度配额百分比）、`CommandCode`（同三窗口配额，纯百分比）、`Kimi`（Moonshot 可用余额 CNY，单行 `余额 ¥49.59`，`available_balance ≤ 0` 追加 ` ⚠`）。first-party `managed:kimi-code` 有意不支持。
- **菜单栏显示**：显式选择，或用户开启的「自动」（跟随 `default_model`）。每个 Provider 另有偏好启用开关（持久化于 UserDefaults `disabledProviders`，缺省全启用）。
- **CommandCode 本地代理**（偏好开关）：监听 `127.0.0.1:48620`，为发往 CommandCode 的请求补每对话 `CommandCode-Session-Id`（请求体 `prompt_cache_key` 或 `metadata.user_id`），并托管 `[providers.CommandCode].base_url` 指向本机；开关关闭或 app 退出后代理停止。
- **用量热力图**：菜单用量块末尾打开独立窗口，53 周 × 7 天展示过去一年每日 token，下方月份柱状图；历史每日用量存 UserDefaults `dailyUsageHistory`（tick 合并今日，手动「全量扫描」补齐；启动与跨零点不自动扫描）。

「改了会坏」的约束与缘由见 `docs/adr/0001-0022`（0018 已废止；0003→0006、0007 两条→0009、0009 注册表→0016、各篇写盘备份→0017 已取代），术语见 `GLOSSARY.md`，产品背景见 `CONTEXT.md`。

## 硬性不变量

- **凭据**：只读 `~/.kimi-code/config.toml` 内联 `api_key`。通用来源 `[providers.<段名>]`；`[services.moonshot_search]` / `[services.moonshot_fetch]` 是只服务 `Kimi` 的例外，不得扩成通用凭据通道。对 `config.toml` 的唯一写入键是 `[providers.CommandCode].base_url`（设为 `http://127.0.0.1:48620` + 原路径，或还原为开启前记录的原上游）。不读 Keychain、不读 `api_key_env`、不碰 kimi-code 本地 HTTP server（`server/instances/*.json`、`server.token`、`mcp.json`）。
- **CommandCode 代理**：只监听 `127.0.0.1:48620`；只转发代理上游 `base_url` 路径前缀下的请求（其余 404）；原样透传（SSE 逐块、拉取式读取；剥掉 `Accept-Encoding` / `Content-Encoding` / `Content-Length` 以配合 `URLSession` 解压重分块；拒绝 `.` / `..` 路径段与 `/alpha/*`）；不读 `api_key`、不注入凭据、不写日志、不缓存。仅在请求头缺 `CommandCode-Session-Id` 时，从 JSON 体取 `prompt_cache_key`，其次 `metadata.user_id`，校验 1–256 可打印 ASCII 且非 `null`/`undefined` 后补入；已有头保留；取不到或不合法原样转发（不生成随机值）。配额抓取直连记录的代理上游；开关持久化，开启时先起监听再改写配置，任何失败都不留指向本机的 `base_url`（可还原就还原，开关落回关闭并弹窗）。
- **用量是一份合并口径**：`usage.record`（token）与 `step.begin`（请求次数）无条件求和；`step.end` 只贡献最近 10 次性能观测，token 与请求次数恒 0。不按 provider / model 分组，不读 `model` / `modelAlias` / `provider`。菜单里 provider section 只放余额 / 配额，用量块独立成段放在最后。请求次数是发起口径（含被中断的尝试），≥ 拿到 usage 的调用数。
- **无磁盘缓存**：每 tick 实时抓取 + 增量读日志，游标 / 缓存只在进程内；HTTP 与代理上游走 ephemeral 会话，不写 `~/Library/Caches/<bundle-id>/`。运行期持久化只有 UserDefaults（偏好设置 / `disabledProviders` / 代理上游记录 / `dailyUsageHistory`）；受控写盘只有清理动作与一个 `config.toml` 键。
- **每日用量存档**：UserDefaults 单键 `dailyUsageHistory`（`yyyy-MM-dd` → `TokenStats` JSON），不新增文件或网络请求。任何写入（tick 今日 / 全量扫描）按日逐字段取 max 合并（只增不减，清理后不缩水），裁剪到可见窗口（含今日那周的周日往前 52 周起、到今日止），空档移除键；内容未变不写盘、不通知；损坏载荷回退为空档。启动与跨零点不自动扫描；唯一入口是热力图窗口的手动「全量扫描」：单飞（忙碌忽略）、关窗不取消、失败保留存档并显示中文原因；后台只算「日期 → TokenStats」，合并 / 裁剪 / 写回在主线程经同一存档对象串行完成。
- **切换 provider 只由用户触发**：来源只有「菜单栏显示」与偏好开关。默认显式选择，`default_model` 推导只在首启用一次；「自动」每 tick 解析 `default_model`，解析失败置 `.unknown`（`⚠︎模型`），解析到停用项置 `.unknown` + `.disabledProvider`（`⚠︎停用`）。绝不因抓取失败 / 健康度切换；仅停用当前展示项时改选第一个仍启用项。
- **Provider 启用开关**：停用 = 不抓取、不做凭据检查、不渲染 section、不进「菜单栏显示」、不留余额状态；启用立即抓一次。tick 回包落状态时按当时的启用集合过滤，途中被停用的不复活。全停用菜单栏显示 `—`，`?kimi` 仍优先；今日用量与性能不受影响。
- **不 shell-out 任何上游 CLI**。新增 provider = `ProviderID` 加 case + `BalanceProvider` 实现 + 在 `LiveBalanceSource.captureOne` 的穷尽 `switch` 里声明凭据来源（漏了编译失败）。
- `ProviderBalanceState.isStale` 是余额侧唯一的退化路径：失败但有旧值时保留并标注。

## 唯一的破坏性能力：清理 session / 空工作区 / 无主附件

`清理 session 文件…` → 后台扫描 → 预览 → 用户点「确定」才执行（「取消」什么都不做）→ 结果弹窗 + 完整刷新。机制是直接删文件系统 + 受控写 `projects.json` / `file/index.json` / `session_index.jsonl`，不走 kimi-code HTTP。删除与注销不可撤销，写盘不留 `.bak` 备份（ADR-0007 / 0009 / 0015 / 0016 / 0017）。

- 策略是合取：Keep Count（默认 3，0…10；0 = 不保留名额）∧ 30 分钟活跃保护（写死）∧ Retention Days（0 不限 / 3 / 5 / 7 / 30 天，默认 7），参数在偏好面板。
- 空工作区 = 计划执行后其所有 alias bucket 都无 session 目录（`additional_dirs` 也算归属；root 不存在也算空），与 session 删除共用一次确认。
- 注销注册表 `~/.kimi-code/projects.json`（schema v2）：移除同 root 的全部 `projects` 条目并写入 `deleted_project_ids`（含注册表 alias id 与 `session_index.jsonl` 同 `workDir` 的 bucket id）；有改动才写、`.tmp` 原子替换、保留 `schema_version` / `migration` / `idempotency_keys` 与未知字段；apply 前重读，只注销此刻仍注册且仍为空的。缺失 / 损坏 / `schema_version > 2` 一律跳过，不重建、不回退 `workspaces.json`。
- 无主附件 = `~/.kimi-code/files/` 中无任何现存会话引用的 `f_<id>` blob；判据是扫现存会话文本里的 `f_` token（`wire.jsonl` / `media/meta/*.json` / `tasks/*/output.log` 等），只被待删会话引用的不算有主；加 30 分钟保护（`created_at` 缺失回退 mtime）；不按 `media/` 副本判定；引用读不全整轮跳过。先改 `file/index.json` 再删 blob，索引写失败整轮放弃；枚举以目录为准，索引只提供原名与 `created_at`。
- `projects.json` / `file/index.json` 缺失 / 损坏 / 不可写：跳过对应阶段并报原因，不重建；session 删除照常。受控写入点均「有改动才写 + `.tmp` 原子替换」。
- Kimi Code desktop 运行时只删 session，跳过工作区与附件（预览与结果提示「退出后再次清理」）；desktop 监听 `projects.json`，空工作区通常会自动刷新。
- `session_index.jsonl` 只摘「有 `sessionDir` 且该目录不存在」的行；墓碑行与不可解析行原样保留；有改动才写。
- **绝不触碰**：`server/instances/`、`server.token`、`mcp.json`、`search-index/`、`sessions/.index-cache/`、`sessions/.index-dirty/`、`workspace-trust/`、`config.toml`（清理语境；受控写入口只在 `base_url` 键）、`server/events/__global__.jsonl`、`file/` 下除 `index.json` 之外的文件。`projects.json` 与 `file/index.json` 是仅有的两个例外。`files/` 只删无主 `f_*` blob，不写入、不重命名。

## 架构 / 数据流

```
@main → AppDelegate.applicationDidFinishLaunching（DI 全构造器注入，无单例）
  LiveBalanceSource（已启用 provider 并发；全停用零请求）· LiveDailyUsageSource
  RefreshController · SessionCleanup · SleepGuard · SettingsWindowController · StatusBarController
  CommandCodeProxyCoordinator · DailyUsageArchive · DailyHistoryScanner · UsageHeatmapCoordinator · UsageHeatmapWindowController

tick: balanceSource.capture → 逐 provider[凭据来源 → 凭据检查 → fetch] → MainActor { state.applyBalance }
      dailySource.capture → reader.events → aggregator.aggregate → MainActor { applyDaily + archive.recordToday }
全量扫描: 热力图「全量扫描」→ coordinator.scan → DailyHistoryScanner.scan（后台流式读全部 wire.jsonl）→ MainActor { archive.merge }
代理: Settings 开关 / 启动对账 → CommandCodeProxyConfigurator（起监听 → 改配置）→ CommandCodeProxyServer → ProxyUpstream → 上游
清理: cleanup.scan → CleanupPlan → CleanupPresenter 预览 → NSAlert → 「确定」→ cleanup.apply → CleanupOutcome → tick
```

## 命令

```bash
make build   # ./build.sh：swift build -c release + 拼 .app + ad-hoc codesign
make run     # build 后 open
make test    # swift run kimi-companion --self-check（必跑）
make clean
```

发布前必跑：`swift build -c release && swift run kimi-companion --self-check`（期望 `[self-check] OK (全部通过)`）`&& ./build.sh`。

## 约定

### 异步 / 状态
- 不引入 `DispatchQueue` / `actor`（`WireLogReader` 用 `NSLock`，`SleepGuard` 用 `@MainActor`）；唯一例外是 `CommandCodeProxyServer` 的私有串行队列（`Network.framework` 回调）。fetch 用 `async/await`，回主线程 `await MainActor.run { … }`。
- tick 用 `Timer.scheduledTimer`（`.common`，50% `tolerance`），每次 fire 包 `Task { @MainActor in await controller.tick() }`，首 tick 额外 fire 一次；`WireLogReader.events(now:)` 是阻塞 I/O，不在主线程直接调。
- `AppState`（`ObservableObject, @unchecked Sendable`）修改只经主线程 setter，值未变不 publish；余额是 per-provider 字典，合并细节封在 `RefreshController.balanceOutcome(for:)`。倒计时不走 `AppState`（菜单侧 in-place 改 `NSMenuItem.title`）。

### 错误处理
- `HTTPError` 非 2xx 在 `URLSessionHTTPClient` 分类；`humanReadable(_:)` 映射中文文案，缺省回退 `localizedDescription`。
- 各 provider 的 `decode` 宁可 `throw .invalidResponse` 也不展示凭空的 `¥0.00`：DeepSeek `balance_infos` 缺失 / 空 / 不可解析报错；OpenCode Go 三窗口 all-or-nothing；`Kimi` 的 `code != 0` / `status != true` / 余额字段不可解析报错。
- 单 provider 失败被 `captureOne` 收敛成 `ProviderCapture(failure:)`，一个失败绝不短路另一个。
- `ProviderFailure` 的短标签与长文案由它纯函数派生；错误文案集中在 `ProviderFailure.menuText(provider:)` + `humanReadable(_:)`，新增分支优先复用。

### 命名 / 文案
- 值类型优先（`BalanceResult` / `TokenStats` / `RecentPerformance` …），纯函数走 `enum` 单例（`BalanceRegistry` / `StatusBarPresenter` / `CompactFormatter` …）。
- `ProviderID.supported`（`[.deepseek, .opencodeGo, .commandCode, .kimi]`）是编译期受支持 provider 的唯一来源；顺序决定已启用 section 的相对顺序；菜单里选中者置顶（ADR-0012）；`allCases` 含 `.unknown` 作哨兵 / 缺省。用户停用只把它过滤成 `enabledProviders`，不改它本身。
- `renderTitle` 优先级：`configMissing("?kimi") > 自动解析失败(⚠︎模型 / ⚠︎停用) > 显式选中项不可用("—") > 选中 provider 的 result > 其 failure(⚠︎<短标签>) > "···"`，只看选中 provider。头部补两个 Thin Space（`\u{2009}\u{2009}`）；caffeinate 激活时余额右侧追加 ` ☕`（咖啡色 `#8B5A2B`）；选 DeepSeek 且余额有值时金额与 ☕ 之间恒有 ` 峰` / ` 谷`（失败 / `configMissing` / 表外年份不挂）。`renderTitle` / `renderMenu` 接受 `now:`，`SelfCheck` 靠它钉死时刻。
- 时间：`formatHMS` → `HhMm`；`formatDuration` ≥24h 用 `XdYh`，否则 `HhMm`，无空格。
- 用量行（`dailyLine`）：`今日 · 请求 N · ↑in · ↓out · ⚡cacheRead · 🎯hit%` + `近N次 · <speed> tok/s · 首字 <x.x>s`，合并口径；性能无样本时整行隐藏。菜单只有这两行，无 per-provider 用量行。合并用量块末尾另有「用量热力图…」（action `.showUsageHeatmap`）。
- 本 app 不写日志文件、不 `print` 运行时信息（`SelfCheck` 的 `print` 是唯一输出）。

### 用量口径 / 进度条
- `today` 是本地零点到现在的合并合计，保留窗口 = 今日零点。`recentPerformance` 只含今日、`finishReason` 非 `error` / `interrupted`、`output > 0` 且 `decodeMs > 0` 的最近 10 个样本；速度 pooled（`Σoutput ÷ ΣdecodeMs`），首字算术平均；不足 10 个写实际数。
- 事件 `tsMs < todayStartMs` 不算「今日」但仍可进小时桶；`hoursAgo ∉ [0, 12)` 才丢。去重键 `"\(relPath):\(lineOffset)"`，不要改样式。
- 请求次数取 `context.append_loop_event` 的 `step.begin`，不取 `llm.request`（桌面版不写）；含被中断尝试；同一 step 内重试不新开 `step.begin`，不计入。请求次数与 token 今日边界相同但时间戳来源不同（发起 / 返回），跨零点不配对。
- 段色：`isOK == false` → 强制红；否则 `<70` 绿 / `70–90` 黄 / `>90` 红。进度条右区按文本实测预留（无文本也取 `minTrailingRegionWidth` 84pt），条长下限 `minBarWidth` 150pt，右缘 `trailingRightMargin` 20pt，视图宽度取 `minimumWidth(hasLeftLabel:trailingWidth:)`；不要退回固定预留 + 240pt 底宽。
- 热力图（`UsageHeatmapModel`，纯函数）：53 列 × 7 行（周日 = row 0），右端列是含今日那周，起点 = 含今日那周的周日往前 52 周，终点 = 今日，未来格不绘制。悬停由 SwiftUI `onContinuousHover` 按网格几何命中即时触发，自绘深色 GitHub 风格气泡（不用系统 `.help`），悬停格加边框；`cell(at:in:)` / `tooltipOrigin(pointer:tooltipSize:containerSize:)` 为纯函数。气泡以指针为锚点：默认指针右下方（本体距指针 12pt），放不下按轴独立翻到左 / 上，两侧都放不下夹紧到内容区边缘；落间隙 / 未来格 / 0 合计月时隐藏。颜色只看 `realConsumptionTokens`；对可见窗口全部非零日取 p25 / p50 / p75（最近秩法）分四档，0 空档，全相等落第 1 档；裁剪 / 标题合计 / 分位数共用同一可见日集合；`HeatmapPalette` 五档色（浅 / 深各一套）。
- 月份柱状图（`Snapshot.monthBars`，纯函数）：网格下方、与 `HeatmapGrid` 同宽同起点；按月份标签分带（N = 12 或 13，跨年两个「12月」各一根，末根到第 52 列）；柱高按自然月汇总可见窗口内该月用量线性映射（最大月满高），柱宽 = 列带宽 60% 夹在 10…28pt，统一第 4 档绿、当月柱 50% 透明度；0 合计月不画柱不命中。悬停命中整条月列带 × 柱状图全高，气泡两行同单日结构（首行 `yyyy-MM · 共 X tokens`），与网格共用一份悬停态、同时只出一个气泡。`Less … More` 图例在网格下方右对齐，与柱状图间距 20pt；窗口 840×320 / 最小 820×320。

### 添加 Provider
1. `ProviderID` 加 `case`（`rawValue` 小写连字符）+ `configSectionName` + `displayName`，并加入 `ProviderID.supported`。
2. `Balance/Providers.swift` 加 `BalanceProvider` 实现，凭据经 `CredentialSource`（默认读自己的 `[providers.<段名>]`）；刻意偏离（读 `[services.*]` / 写死端点）须在 `captureOne` 的穷尽 `switch` 显式声明，并单独记一条 ADR。
3. `BalanceRegistry.provider(for:config:)` 补路由（`base_url` 经 `normalizeBaseURL` 去尾斜杠 + 强制 HTTPS；写死端点的不读 `base_url`）。
4. percent 型给 `quotaWindows`（自动渲染进度条行）；金额型给 `balance` + `currency`（`isAvailable == false` 自动追加 ` ⚠`）。
5. `LogoCatalog.assetBaseName(for:)` 补基名并落地 `Resources/<基名>@2x.png` / `@3x.png`；`SelfCheck` 补路由 / 解码 / URL / 凭据预检断言。

## 关键文件

- `App.swift`、`RefreshController.swift`、`SelfCheck.swift` + `SelfCheck+*.swift`（进程级断言）
- `Model/Models.swift`：共享值类型（`ProviderID` / `MenuBarSelection` / `BalanceResult` / `QuotaWindow` / `ProviderFailure` / `ProviderBalanceState` / `TokenStats` / `RecentPerformance` / `DailyUsageSnapshot` / `RefreshInterval` …）
- `Balance/`：`Providers.swift`（协议 + provider + `BalanceRegistry` + `normalizeBaseURL` + `jsonDouble`）、`CredentialSource`、`HTTPClient`、`BalanceFormatter`、`DeepSeekPricing`（ADR-0011，固定 `Asia/Shanghai`，内置 2026 / 2027 节假日表）
- `Config/`：`KimiConfigSource`、`CommandCodeProxyConfigurator` + `CommandCodeBaseURLEditor`（`base_url` 文本手术 + 原子写 + fail-safe）、`SessionIndex`
- `Proxy/`：`CommandCodeProxyServer`、`ProxyUpstream`、`CommandCodeSessionIdentity`、`CommandCodeProxyCoordinator` + `CommandCodeProxyAlert`
- `Refresh/`：`LiveSources`、`SnapshotError`、`Fakes`
- `Usage/`：`WireLineParser`、`WireLogReader`（增量 + 进程内缓存 + mtime 剪枝，ADR-0004）、`DailyUsageAggregator`、`Formatting`、`DailyUsageArchive`、`DailyHistoryScanner`、`UsageHeatmapModel`、`UsageHeatmapCoordinator`
- `SleepGuard/`：`SleepGuard` / `IOPMAssertionAdapter` / `SessionExpiryTimer` / `CountdownTicker` / `CountdownFormatter`
- `Cleanup/`：`SessionCleanup` + `SessionCleanup+Workspace.swift` / `SessionCleanup+Attachment.swift`、`CleanupPresenter`（用户可见文案，纯函数、无 AppKit）
- `UI/`：`StatusBarController`、`StatusBarPresenter`、`UsageBarMenuItemView`、`CleanupAlertPresenter`、`SettingsWindow`、`UsageHeatmapWindow`
- `Brand/LogoCatalog.swift`；`Resources/`（`Info.plist` 版本与 `META` 同步；`provider_*.png`；`AppIcon.icns`）；`Tools/make-appicon.swift`、`Tools/make-provider-logo.swift`；`docs/adr/0001-0022-*.md`

## 运行 / 工具链

- macOS 13.0+，纯 Swift in-process（无 Node / Python / 外部进程）；SwiftPM，唯一外部依赖 `TOMLKit` 0.6.0，不新增其他包管理器。签发只做本机 ad-hoc，不新增 `LaunchAgent`，app 不自启。
- 构建环境是 Command Line Tools only，`xcodebuild` 不可用；链接时 `ld: warning: search path '…/CommandLineTools/Developer/…' not found` 是本机 CLT 缺平台目录，与本仓库无关（任何 SwiftPM 包都这样），不要往 `Package.swift` 塞 `-Xlinker -w`。
- SwiftUI 代码不得依赖宏展开的 API（`@State` / `@StateObject` / `@Environment` / `@Bindable`）：CLT 下缺 `libSwiftUIMacros.dylib` 会编译失败；视图内可变状态用 `ObservableObject` + `@ObservedObject`。
- provider 请求走 ephemeral `URLSession`，无 ATS 例外，新增出站端点必须 HTTPS；唯一非 HTTPS 地址是 CommandCode 代理的本机入站 `127.0.0.1:48620`（上游仍是 HTTPS）。`Kimi` 端点写死 `api.moonshot.cn`，不经 `normalizeBaseURL`。`OpenCode Go` 的 `base_url` 可能是 OpenAI 兼容地址（`…/inference/go/openai/v1`）：`/usage` 在 `…/inference/go/v1/usage`，拼路径前必须摘掉 `openai` 段，否则 404。

## 测试

- 无 XCTest / Swift Testing：测试是 `SelfCheck` 进程级断言，由 `--self-check` 调用（`make test` 等价）。新增断言在 `SelfCheck.run()` 里加 `check("...", cond)`。退出码：0 = 全部通过；1 = 任意失败（`[self-check] FAIL (N):` + 失败 label）。不靠覆盖率衡量进度。
- 覆盖范围含：provider 解码 / URL / 凭据预检、Provider 启用开关与自动模式、`DeepSeekPricing`、用量读取（parser / reader 增量契约 / aggregator）、tick 编排、presenter 渲染与菜单结构、进度条、`SleepGuard`、logo 与图标、清理全流程（含临时目录端到端）、CommandCode 代理（session 标识抽取 / header 规则 / 路径前缀 404 / 流式透传 / 错误信封 / 端口占用 / `base_url` 文本手术与还原 / 启动对账 fail-safe，回环测试只用端口 0 与 fake 上游）、热力图与每日用量存档（纯函数网格 / 分档 / tooltip、archive roundtrip / max 合并 / 裁剪 / 损坏回退 / 只变才写、全量扫描 fixture、协调者单飞与失败保留、tick 写档不缩水、菜单入口与配色）。
- 手动烟测要点：菜单栏各 Provider 余额 / `X%` / logo；「菜单栏显示」切换即时生效且选中者置顶；「自动」跟随 `default_model`，改坏显示 `⚠︎模型` 并能恢复；偏好档位 ~1 tick 生效；阻止休眠变咖啡色胶囊 + ` ☕`；清理点「取消」不删任何东西，确认后不出现 `.bak-*`、空工作区已从 `projects.json` 移除；删掉 `Kimi` 凭据应见 `⚠︎凭据`；热力图窗口见 53 周网格与「全量扫描」，空档提示「点『全量扫描』补齐历史」，扫描后历史日期填色、悬停见当日明细、关窗再开仍在；代理开关改 `base_url` 为 `http://127.0.0.1:48620/provider/v1` 且菜单配额仍正常、请求带上 `CommandCode-Session-Id` 且 SSE 不晚吐、关闭还原并停监听、开着开关退出 kimi-companion 时 kimi-code 请求明确失败、重启后启动对账恢复或 fail-safe 落回关闭并弹窗；逐个关闭 Provider 开关看 section / 子菜单 / 菜单栏同步消失，关掉当前展示项改选第一个仍启用项，全关显示 `—`，自动模式关掉 `default_model` 指向项显示 `⚠︎停用`，重启后停用集合仍在。

## 提交前

- 「硬性不变量」与「清理」全部仍成立。
- `SelfCheck` 通过、`build.sh` 成功、`build/kimi-companion.app` 的 ad-hoc 签名通过 `codesign -dv`。
- `CHANGELOG.md` 按项目规范补条目；`META` 与 `Resources/Info.plist` 版本号同步。
- 改过图标设计后重新生成 `Resources/AppIcon.icns`。
