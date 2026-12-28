# kimi-companion — Agent 手册

> 面向 AI 助手的协作手册，只保留「改了会坏」的约束与导航；缘由见 `docs/adr/0001-0022`（0018「更换 OpenCode Go session 标识」已废止；0003 已被 0006 取代，0007 的两条被 0009 取代，0009 的注册表文件被 0016 取代，各篇的写盘备份纪律被 0017 取代），术语见 `GLOSSARY.md`，产品背景见 `CONTEXT.md`。

macOS 菜单栏常驻 app（LSUIElement，无 Dock 图标，macOS 13+）：展示 kimi-code desktop 所用第三方 provider 的余额 / 配额，加一份**合并口径**的今日 token、发起请求次数与最近 10 次性能（不区分 provider / model）。每 30 / 60 / 120s 刷新（默认 60s）。

- `DeepSeek`：余额 CNY，金额右侧带峰谷字形 ` 峰` / ` 谷`（ADR-0011）；`OpenCode Go`：5h / 7d / 月度三窗口配额，已用百分比（ADR-0010 Amendments 恢复启用）；`CommandCode`：5h / 7d / 月度三窗口配额，纯百分比（ADR-0019）；`Kimi`：Moonshot 可用余额 CNY，单行 `余额 ¥49.59`，`available_balance ≤ 0` 追加 ` ⚠`。
- 偏好设置的「CommandCode 本地代理」开关（ADR-0021）：在 `127.0.0.1:48620` 跑本机反向代理，给发往 CommandCode 的请求补每对话的 `CommandCode-Session-Id`，并托管 `[providers.CommandCode].base_url` 指向本机。代理随 app 存亡，开启期间需保持 kimi-companion 运行。
- 「菜单栏显示」= 显式选择或用户开启的「自动」（跟随 `default_model`，ADR-0013）。每个受支持 provider 另有一个偏好开关（ADR-0020）：停用后不抓取、不显示，但今日用量仍按合并口径统计。抓取失败永不空白：`?kimi` / `⚠︎<短标签>` / `⚠︎模型` / `⚠︎停用` / `—`，菜单给出可照抄去改配置的中文说明。
- 有意不支持 first-party `managed:kimi-code`（`api_key` 恒空、走 OAuth，本地 `oauth/usage` 只覆盖该账号）。
- 「用量热力图…」（ADR-0022）：菜单合并用量块末尾打开独立窗口，以 53 周 × 7 天展示过去一年每日 token 总量；**历史每日用量**存入 UserDefaults `dailyUsageHistory`，tick 的今日用量与手动「全量扫描」按日逐字段取 max 合并并裁剪到**可见窗口**；不做启动 / 跨零点自动扫描。

## 硬性不变量

- **凭据**：只读 `~/.kimi-code/config.toml` 的内联 `api_key`（ADR-0002）。通用来源 `[providers.<段名>]`；`[services.moonshot_search]` / `[services.moonshot_fetch]` 是**只服务 `Kimi` 的例外**（ADR-0008），不得扩成通用凭据通道。对 `config.toml` 的写入只有一个受控键：`[providers.CommandCode].base_url`（CommandCode 本地代理开关，只设为 `http://127.0.0.1:48620` + 原路径或还原为开启前记录的原上游，ADR-0021）。其余字段不写回、不读 Keychain、不读 `api_key_env`、不碰 kimi-code 本地 HTTP server（`server/instances/*.json`、`server.token`、`mcp.json`）。
- **CommandCode 本地代理**（ADR-0021）：只监听 `127.0.0.1:48620`；只转发**代理上游** `base_url` 路径前缀下的请求（其余 404）；只原样透传请求 / 响应（SSE 逐块、拉取式读取不预取；剥掉 `Accept-Encoding` / `Content-Encoding` / `Content-Length` 以配合 `URLSession` 解压重分块；拒绝含 `.` / `..` 的路径段与 `/alpha/*`），不读 `api_key`、不注入凭据、不写日志、不缓存。仅在请求头没有 `CommandCode-Session-Id` 时，从 JSON 体取 `prompt_cache_key`，其次 `metadata.user_id`，校验 1–256 可打印 ASCII 且非 `null`/`undefined` 后补入；已有头保留；取不到 / 不合法**不补、原样转发**（不生成随机值）。代理上游存在 UserDefaults，CommandCode 配额抓取改直连它；开关持久化，开启时代理先起监听再改写配置，任何失败都不留指向本机的 `base_url`（可还原就还原，开关落回关闭并弹窗）。
- **用量是合并的一份**（ADR-0006 / 0014）：`usage.record`（token）与 `step.begin`（请求次数）无条件求和；`step.end` 只贡献最近 10 次性能观测，token 与请求次数恒 0，**绝不**并入 `TokenStats`。不按 provider / model 分组，`model` / `modelAlias` / `provider` 完全不读。菜单里 provider section 只放余额 / 配额，不放动作项；用量块独立成段放在最后。请求次数是**发起**口径（含被中断的尝试），≥「拿到 usage 的调用数」。
- **无磁盘缓存**：每 tick 实时抓取 + 增量读日志，Read Cursor / 目录项缓存 / 索引提示缓存只在进程内（ADR-0004）；HTTP / 代理上游走 ephemeral 会话，不写 `~/Library/Caches/<bundle-id>/`。运行期持久化只有 UserDefaults（偏好设置 / `disabledProviders` / 代理上游记录 / `dailyUsageHistory` 每日用量存档，ADR-0022）；受控写盘只有清理动作（ADR-0007 / 0009 / 0015）与一个 `config.toml` 键（ADR-0021）。
- **每日用量存档**（ADR-0022）：UserDefaults 单键 `dailyUsageHistory`（`yyyy-MM-dd` → 完整 `TokenStats` JSON），不新增磁盘文件 / 网络请求。任何写入（tick 今日用量 / 全量扫描）都按日**逐字段取 max** 合并（只增不减；清理后 tick 拿到的更小值不缩水），裁剪到可见窗口（53 周网格从含今日那周的周日往前推 52 周起、到今日止），空档移除键；内容未变不写盘、不发布通知；损坏载荷回退为空档。**启动与跨零点不自动扫描历史**，唯一入口是热力图窗口的手动「全量扫描」；扫描器流式读全部 `agents/*/wire.jsonl`、复用 `WireLineParser`，不改 `WireLogReader` 的保留窗口 / 游标 / mtime 剪枝契约。全量扫描协调者独立于窗口（关窗不取消）、单飞（忙碌忽略重复触发）、失败保留存档不动并显示中文原因；后台只算「日期 → TokenStats」，合并 / 裁剪 / 写回在主线程经同一存档对象串行完成。清理 session 前不做额外写档。
- **切换 provider 只由用户触发**（ADR-0005 / 0013 / 0020）：来源只有「菜单栏显示」与偏好开关。默认显式选择，`default_model` 推导只在首启用一次；「自动」模式每 tick 解析并写入 `selectedProvider`，解析失败置 `.unknown`（`⚠︎模型`），解析到停用项置 `.unknown` + `.disabledProvider`（`⚠︎停用`）。**绝不因抓取失败 / 健康度切换**；停用当前展示项时才改选第一个仍启用项（用户动作）。
- **Provider 启用开关**（ADR-0020）：持久化到 UserDefaults `disabledProviders`（rawValue 数组，缺省 = 全启用）。停用 = 不抓取、不做凭据检查、不渲染 section、不进「菜单栏显示」、不留余额状态；启用立即抓一次余额。tick 回包落状态时按**当时**的启用集合过滤，途中被停用的不复活。全停用时菜单栏 `—`、菜单用一行说明替代；`?kimi` 仍压过一切。今日用量 / 最近 N 次性能**不受影响**。
- **不 shell-out 任何上游 CLI**。新增 provider = 枚举 case + `BalanceProvider.fetch` + 在 `LiveBalanceSource.captureOne` 的穷尽 `switch` 里声明凭据来源（漏了编译失败）。
- `ProviderBalanceState.isStale` 是余额侧唯一的退化路径：失败但有旧值时保留并标注。

## 唯一的破坏性能力：清理 session / 空工作区 / 无主附件

`清理 session 文件…` → 后台扫描 → 预览 → 用户点「确定」才执行（「取消」什么都不做）→ 结果弹窗 + 完整刷新。机制是**直接删文件系统 + 受控写 `projects.json` / `file/index.json` / `session_index.jsonl`**，不走 kimi-code HTTP、不 shell-out。**删除与注销不可撤销（写盘也不留 `.bak` 备份）。** 细节见 ADR-0007 / 0009 / 0015 / 0016 / 0017。

- 策略是**合取**：Keep Count（默认 3，0…10；0 = 不保留名额）∧ 30 分钟活跃保护（写死常量）∧ Retention Days（0 不限 / 3 / 5 / 7 / 30 天，默认 7）；参数在偏好面板。
- 空工作区 = 计划执行后其所有 alias bucket 都无 session 目录（`additional_dirs` 也算归属；root 不存在也算空）；预览单独列节，与 session 删除共用一次确认。
- 注销纪律：注册表是 `~/.kimi-code/projects.json`（schema v2），移除同 root 的全部 `projects` 条目并写入 `deleted_project_ids`（含注册表 alias id、`session_index.jsonl` 同 `workDir` 的 bucket id）；有改动才写，`.tmp` 原子替换，**不生成 `.bak` 备份**（ADR-0017），保留 `schema_version` / `migration` / `idempotency_keys` 与未知字段；apply 前重读，只注销「此刻仍注册且仍为空」的。缺失 / 损坏 / `schema_version > 2` 一律跳过，不重建、不回退 `workspaces.json`。
- 无主附件 = `~/.kimi-code/files/` 中无任何现存会话引用的 `f_<id>` blob。判据是扫现存会话文本（`wire.jsonl` / `media/meta/*.json` / `tasks/*/output.log` 等）里的 `f_` token；只被待删会话引用的不算有主；加 30 分钟保护（`created_at` 缺失回退 mtime）。**不按 `media/` 副本判定**；引用读不全 → 整轮跳过。
- 附件**先改 `file/index.json` 再删 blob**：索引写失败整轮放弃。枚举以目录为准，索引只提供原名与 `created_at`。三个受控写入点都只有「有改动才写 + `.tmp` 原子替换」，**不备份**（ADR-0017）。
- `projects.json` / `file/index.json` 缺失 / 损坏 / 不可写：跳过对应阶段并报原因，绝不重建；session 删除照常。
- Kimi Code desktop 运行时**只删 session**，跳过工作区与附件（预览与结果都提示「退出后再次清理」）；desktop 监听 `projects.json`，空工作区通常会自动刷新；renderer 缓存未刷新时等一次 resync。
- `session_index.jsonl` 修剪只摘「有 `sessionDir` 且该目录不存在」的行；墓碑行与不可解析行原样保留；有改动才写，不备份。
- **绝不触碰**：`server/instances/`、`server.token`、`mcp.json`、`search-index/`、`sessions/.index-cache/`、`sessions/.index-dirty/`、`workspace-trust/`、`config.toml`（清理流程语境；受控写入口只在 ADR-0021 的 `base_url` 键）、`server/events/__global__.jsonl`、`file/` 下除 `index.json` 之外的文件。`projects.json` 与 `file/index.json` 是**仅有的两个例外**。`files/` 只删无主 `f_*` blob，不写入、不重命名。

## 架构 / 数据流

```
@main KimiCompanion.main → AppDelegate.applicationDidFinishLaunching（DI 全构造器注入，无单例）
  installMainMenu · KimiConfigSource · SettingsStore · WireLogReader
  LiveBalanceSource（已启用 provider 并发各跑一遍；全停用零请求）· LiveDailyUsageSource
  RefreshController · SessionCleanup · SleepGuard · SettingsWindowController · StatusBarController · CommandCodeProxyCoordinator
  DailyUsageArchive · DailyHistoryScanner · UsageHeatmapCoordinator · UsageHeatmapWindowController

tick: balanceSource.capture → config.load → 逐 provider[凭据来源 → 凭据检查 → fetch] → BalanceCapture
        → MainActor { state.applyBalance(balanceOutcome(for:)) }
      dailySource.capture → reader.events → aggregator.aggregate → MainActor { applyDaily：state.setDaily + onDailyCaptured → archive.recordToday（max 合并 + 裁剪） }
全量扫描: 热力图窗口「全量扫描」→ coordinator.scan()（单飞）→ DailyHistoryScanner.scan（流式读全部 wire.jsonl，后台）
        → MainActor { archive.merge(days, now:)（max 合并 + 裁剪，内容变才写 UserDefaults 并通知窗口） }
代理: Settings 开关 / 启动对账 → CommandCodeProxyConfigurator(planEnable → 起监听 → applyEnable / disable)
        → CommandCodeProxyServer(127.0.0.1:48620, /provider/v1/*) → ProxyUpstream(ephemeral URLSession) → 上游
清理: cleanup.scan(now:policy:) → CleanupPlan → CleanupPresenter.previewContent → NSAlert
        → 「确定」→ cleanup.apply(plan:now:allowWorkspaceRemoval: !isDesktopRunning()) → CleanupOutcome → controller.tick()
```

## 命令

```bash
make build   # = ./build.sh：swift build -c release + 拼 .app + ad-hoc codesign
make run     # build 后 open build/kimi-companion.app
make test    # swift run kimi-companion --self-check（必跑）
make clean   # rm -rf build .build
```

`CONFIG=debug make build` 可编 debug。发布前必跑：`swift build -c release && swift run kimi-companion --self-check`（期望 `[self-check] OK (全部通过)`）`&& ./build.sh`。

## 约定

### 异步 / 状态
- 不引入 `DispatchQueue` / `actor`（`WireLogReader` 用 `NSLock`，`SleepGuard` 用 `@MainActor`）；**唯一例外**是 `CommandCodeProxyServer` 子系统拥有一个私有串行 `DispatchQueue` 供 `Network.framework` 回调（ADR-0021）。fetch 用 `async/await`，回主线程 `await MainActor.run { … }`，Combine 桥接 `MainActor.assumeIsolated`。
- tick 用 `Timer.scheduledTimer`（`.common`，50% `tolerance`），每次 fire 包 `Task { @MainActor in await controller.tick() }`；`StatusBarController.init` 额外 fire 一次首 tick。`WireLogReader.events(now:)` 是阻塞 I/O，不在主线程直接调。
- `AppState`（`ObservableObject, @unchecked Sendable`）9 个 `@Published`：`configMissing` / `balances` / `daily` / `lastDailyError` / `caffeinateSession` / `selectedProvider` / `enabledProviders` / `autoEnabled` / `autoFailure`；修改只经主线程 setter，`balances` / `daily` / `lastDailyError` 值未变不 publish。余额是 per-provider 字典，合并细节封在 `RefreshController.balanceOutcome(for:)`。倒计时不走 `AppState`（菜单侧 in-place 改 `NSMenuItem.title`）。跨任务类型 `Sendable`，跨线程持有者 `@unchecked Sendable` + 命名 setter。

### 错误处理
- `HTTPError`：`timeout | unauthorized(status:) | rateLimited | server(status:) | invalidResponse | missingCredential`，非 2xx 在 `URLSessionHTTPClient` 分类。`humanReadable(_:)` 映射中文文案（`请求超时 (10 秒)` / `鉴权失败 (401)` / `请求过快 (429)` / `服务异常 (5xx)` / `响应解析失败` / `凭据缺失`），缺省回退 `localizedDescription`。
- 各 provider 的 `decode` 宁可 `throw .invalidResponse` 也不展示凭空的 `¥0.00`：DeepSeek `balance_infos` 缺失 / 空 / 不可解析 → 报错；OpenCode Go 三窗口 all-or-nothing；`Kimi` 的 `code != 0` / `status != true` / 三个余额字段任一不可解析 → 报错（`jsonDouble` 兼容字符串与数字）。
- 单 provider 失败被 `captureOne` 收敛成 `ProviderCapture(failure:)`，不 throw 出 Source：一个失败绝不短路另一个。
- `ProviderFailure` 是类型化枚举，短标签（`⚠︎配置` / `⚠︎凭据`）与长文案都由它纯函数派生；`.credentialSection(reason)` 目前只有 `Kimi` 走到，reason 由 `KimiProvider.credentialPreflight` 拼好。

### 命名 / 文案
- 值类型优先（`BalanceResult` / `TokenStats` / `RecentPerformance` / `DailyUsageSnapshot` …），行为 / 纯函数走 `enum` 单例（`BalanceRegistry` / `SelfCheck` / `CompactFormatter` / `StatusBarPresenter` / `LogoCatalog` / `MenuBarSelection` …）。
- `ProviderID.supported`（`[.deepseek, .opencodeGo, .commandCode, .kimi]`）是「编译期受支持 provider」的唯一来源：默认启用集合、抓取循环、子菜单、`default_model` 前缀解析都以它为基；用户侧停用只把它过滤成 `enabledProviders`，不改它本身。其顺序决定已启用 section 的相对顺序；菜单里选中者置顶（ADR-0012），子菜单固定「自动」+ 已启用项原序。`allCases` 含 `.unknown`，作前缀未匹配哨兵 / 自动解析失败值 / 查表缺省。`Kimi` 的 `configSectionName` 只承担展示名与前缀匹配，不代表存在 `[providers.Kimi]` 段。
- `renderTitle` 优先级：`configMissing("?kimi") > 自动解析失败(⚠︎模型 / ⚠︎停用) > 显式选中项不可用("—") > 选中 provider 的 result > 其 failure(⚠︎<短标签>) > "···"`，只看选中 provider。`?kimi` / `⚠︎模型` / `⚠︎停用` / `—` 分支不追加 ☕、不显示 logo。所有分支头部补两个 Thin Space（`\u{2009}\u{2009}`）；caffeinate 激活时余额右侧追加 ` ☕`（咖啡色 `#8B5A2B`）；选 DeepSeek 且余额有值时金额与 ☕ 之间恒有 ` 峰` / ` 谷`（ADR-0011，失败 / `configMissing` / 表外年份不挂）。`renderTitle` / `renderMenu` 接受 `now:`（默认 `Date()`），`SelfCheck` 靠它钉死时刻。
- 时间：`formatHMS(_:)` → `HhMm`；`formatDuration(_:)` ≥24h 用 `XdYh`，否则 `HhMm`，无空格。
- 用量行（`dailyLine`）：`今日 · 请求 N · ↑in · ↓out · ⚡cacheRead · 🎯hit%` + `近N次 · <speed> tok/s · 首字 <x.x>s`，均为合并口径；性能无样本时整行隐藏。菜单只有这两行，无 per-provider 用量行。请求次数走 `CompactFormatter`，与 token 同一进位数。合并用量块末尾另有可点击项「用量热力图…」（action `.showUsageHeatmap`）。
- 本 app **不写日志文件**，也不 `print` 运行时信息（`SelfCheck` 的 `print` 是唯一输出）。错误文案集中在 `ProviderFailure.menuText(provider:)` + `humanReadable(_:)`，新增分支优先复用。

### 用量口径 / 进度条
- `today` 是本地零点到现在的合并合计，保留窗口 = 今日零点。
- `recentPerformance` 只含今日、`finishReason` 非 `error` / `interrupted`、`output > 0` 且 `decodeMs > 0` 的最近 10 个样本；速度 pooled（`Σoutput ÷ ΣdecodeMs`），首字算术平均；不足 10 个写实际数，0 个整行隐藏。
- 事件 `tsMs < todayStartMs` 不算「今日」但仍可进小时桶（窗口可跨零点）；`hoursAgo ∉ [0, 12)` 才丢。去重键 `"\(relPath):\(lineOffset)"`，不要改样式。
- 请求次数与 token 同一今日边界但时间戳来源不同（`step.begin.time` 发起 / `usage.record.time` 返回），跨零点调用会请求记前一天、token 记今天，**不要**引入配对逻辑。
- 请求次数取 `context.append_loop_event` 的 `event.type == "step.begin"`，不取 `llm.request`（桌面版不写，只有 CLI 写）。含被中断尝试；同一 step 内重试（`turn.step.retrying`）不新开 `step.begin`，不计入。`step.end` 只提供性能观测。改计费口径时把 `WireLineParser` 的 `requestCount: 1` 挪到 `usage.record` 分支即可。
- 段色：`isOK == false` → 强制红；否则 `<70` 绿 / `70–90` 黄 / `>90` 红。进度条右区按本行文本实测预留（`trailingReserveWidth(for:)`，无文本也预留下限 `minTrailingRegionWidth` 84pt、右区留白），条长下限 `minBarWidth` 150pt，右缘 `trailingRightMargin` 20pt，视图宽度取 `minimumWidth(hasLeftLabel:trailingWidth:)`。**不要**退回「固定预留 + 240pt 底宽」，也**不要**让无文本行把预留宽灌给进度条。
- 热力图（`UsageHeatmapModel`，纯函数）：可见窗口 53 列 × 7 行（周日 = row 0），右端列是含今日那周；起点 = 含今日那周的周日往前推 52 周，终点 = 今日，未来格不绘制。左侧周几标签 Sun / Tue / Thu。悬停由 SwiftUI `onContinuousHover` 按网格几何命中测试即时触发，自绘深色 GitHub 风格气泡（不用系统 `.help` 延迟 tooltip），悬停格加边框；命中 / 提示定位为纯函数 `UsageHeatmapModel.cell(at:in:)` / `tooltipOrigin(...)`。颜色只看 `realConsumptionTokens`；非零日对可见窗口全部非零日取 p25 / p50 / p75（最近秩法）分四档，0 空档，全相等落第 1 档。裁剪 / 标题合计 / 分位数共用同一可见日集合。`HeatmapPalette` 五档色（浅色 / 深色各一套）。
- 月份柱状图（`UsageHeatmapModel.Snapshot.monthBars`，纯函数）：网格下方、与 `HeatmapGrid` 同宽同起点；按月份标签分带（N = 12 或 13，跨年两个「12月」各一根，末根到第 52 列），柱高按**自然月**汇总可见窗口内该月每日用量线性映射（最大月满高），柱宽 = 列带宽 60% 夹在 10…28pt，统一第 4 档绿、当月柱 50% 透明度；0 合计月不画柱不命中。悬停命中整条月列带 × 柱状图全高，气泡两行同单日结构（首行 `yyyy-MM · 共 X tokens`），网格与柱状图共用一份悬停态、同时只出一个气泡。`Less … More` 图例在网格下方右对齐一行，与柱状图之间留 20pt 间距；窗口 840×320 / 最小 820×320。

### 添加 Provider
1. `ProviderID` 加 `case`（`rawValue` 小写连字符）+ `configSectionName` + `displayName`。
2. `Balance/Providers.swift` 加 `struct XxxProvider: BalanceProvider`，实现 `hasCredential(creds:)` + `fetch(creds:http:) async throws`；凭据经 `CredentialSource`，默认读自己的 `[providers.<段名>]`。刻意偏离（读 `[services.*]` / 写死端点，如 `Kimi`）必须在 `captureOne` 的穷尽 `switch` 显式声明凭据来源，并单独记一条 ADR。
3. `BalanceRegistry.provider(for:config:)` 补路由（`base_url` 经 `normalizeBaseURL` 去尾斜杠 + 强制 HTTPS；写死端点的不读 `base_url`），并加入 `ProviderID.supported`（新 provider 默认启用，`disabledProviders` 里没有它）。
4. percent 型给 `quotaWindows`（自动渲染进度条行）；金额型给 `balance` + `currency`（`isAvailable == false` 自动追加 ` ⚠`）。
5. `LogoCatalog.assetBaseName(for:)` 补基名并落地 `Resources/<基名>@2x.png` / `@3x.png`；`SelfCheck` 补路由 / 解码 / URL / 凭据预检断言。

## 关键文件

- `App.swift`（`@main` + DI 装配 + `--self-check` + 最小主菜单，含「编辑」）、`RefreshController.swift`（tick + `AppState` + 自动模式落位）、`SelfCheck.swift` + `SelfCheck+*.swift`（1400 个 `check(...)`）。
- `Model/Models.swift`：共享值类型（`ProviderID` / `MenuBarSelection` / `BalanceResult` / `QuotaWindow` / `ProviderFailure` / `ProviderBalanceState` / `TokenStats` / `RecentPerformance` / `DailyUsageSnapshot` / `RefreshInterval` …）。
- `Balance/`：`Providers.swift`（协议 + 四个 provider + `BalanceRegistry` + `normalizeBaseURL` + `jsonDouble`）、`CredentialSource`（`[providers.*]` / `[services.*]`）、`HTTPClient`（仅 HTTPS，ephemeral）、`BalanceFormatter`、`DeepSeekPricing`（ADR-0011，固定 `Asia/Shanghai`，内置 2026 / 2027 节假日表）。
- `Config/`：`KimiConfigSource`（`config.toml` 读取 + `TomlCredentialSource`）、`CommandCodeProxyConfigurator` + `CommandCodeBaseURLEditor`（托管 `[providers.CommandCode].base_url`：文本外科手术 + 原子写 + fail-safe，ADR-0021）、`SessionIndex`（`session_index.jsonl` 只读视图，原始行逐字保留）。
- `Proxy/`：`CommandCodeProxyServer`（Network.framework 本机 HTTP/1.1 反代 + 路由 / header 规则 / 流式响应）、`ProxyUpstream`（上游缝 + ephemeral `URLSession` 客户端）、`CommandCodeSessionIdentity`（`CommandCode-Session-Id` 抽取与校验）、`CommandCodeProxyCoordinator` + `CommandCodeProxyAlert`（开关 / 启动对账 / 弹窗）。
- `Refresh/`：`LiveSources`（并发抓取，失败隔离）、`SnapshotError`（源协议与结果类型 + `SessionDirectoryCheck` 会话根目录检查）、`Fakes`（SelfCheck 用）。
- `Usage/`：`WireLineParser`（事件 → `UsageEvent`）、`WireLogReader`（增量 + 进程内缓存 + 索引提示 + 会话结构 mtime 见证，ADR-0004）、`DailyUsageAggregator`、`Formatting`（K/M/B）、`DailyUsageArchive`（每日用量存档：UserDefaults 单键 + 逐字段 max 合并 + 裁剪 + 变更通知）、`DailyHistoryScanner`（全量扫描流式读全部 `wire.jsonl`）、`UsageHeatmapModel`（网格 / 可见窗口 / 分档 / 文案纯函数）、`UsageHeatmapCoordinator`（全量扫描单飞与合并回主线程）。
- `SleepGuard/`：`SleepGuard` / `IOPMAssertionAdapter` / `SessionExpiryTimer` / `CountdownTicker` / `CountdownFormatter`。
- `Cleanup/`：`SessionCleanup` + `SessionCleanup+Workspace.swift` / `SessionCleanup+Attachment.swift`（扫描 + 执行）、`CleanupPresenter`（全部用户可见文案，纯函数、无 AppKit）。
- `UI/`：`StatusBarController`（`NSStatusItem` + `NSMenu` + `Timer` + Combine，同轮更新合并渲染，峰谷切换点挂一次性 `Timer`，清理编排 + `cleanupInFlight` 重入闸）、`StatusBarPresenter`（纯函数 `renderTitle` / `renderChrome` / `renderMenu`）、`UsageBarMenuItemView`、`CleanupAlertPresenter`（LSUIElement 下自己抢焦点）、`SettingsWindow`（`SettingsStore` + 偏好面板：刷新间隔、Provider 启用开关、CommandCode 本地代理开关、清理策略）、`UsageHeatmapWindow`（热力图窗口 + `HeatmapPalette`）。
- `Brand/LogoCatalog.swift`；`Resources/`（`Info.plist` 版本 0.16.0 / build 24，与 `META` 同步；`provider_*.png`；`AppIcon.icns`）；`Tools/make-appicon.swift`（改设计改这里并重新生成 icns）、`Tools/make-provider-logo.swift`（把上游官方图标转成菜单栏 template image：提取白色线条、丢底色）；`docs/adr/0001-0022-*.md`。

## 运行 / 工具链

- macOS 13.0+，Apple Silicon / Intel 均可；纯 Swift in-process，无 Node / Python / 外部进程依赖。
- **构建环境是 Command Line Tools only**，`xcodebuild` 不可用（实测 macOS 27 SDK、Swift 6.4）。链接时两行 `ld: warning: search path '…/CommandLineTools/Developer/…' not found` 是本机 CLT 缺平台目录导致的，**与本仓库无关**（任何 SwiftPM 包都这样）；要消掉就 `sudo mkdir -p /Library/Developer/CommandLineTools/Developer/usr/lib /Library/Developer/CommandLineTools/Developer/Library/Frameworks`，不要往 `Package.swift` 塞 `-Xlinker -w`。
- **SwiftUI 代码不得依赖宏展开的 API**（`@State` / `@StateObject` / `@Environment` / `@Bindable`）：CLT 下缺 `libSwiftUIMacros.dylib` 会编译失败。视图内可变状态用 `ObservableObject` + `@ObservedObject`。
- 包管理 SwiftPM，唯一外部依赖 `TOMLKit` 0.6.0（锁定随仓库提交），不新增其他包管理器。签发只做本机 ad-hoc，不做公证；不新增 `LaunchAgent`，app 不自启。
- provider 请求走 ephemeral `URLSession`，无 ATS 例外，新增出站端点必须 HTTPS。唯一非 HTTPS 的网络地址是 CommandCode 本地代理的本机入站监听 `127.0.0.1:48620`（ADR-0021）；它的上游仍是 HTTPS。`Kimi` 端点写死 `api.moonshot.cn`，不经 `normalizeBaseURL`。`OpenCode Go` 的 `base_url` 可能是 OpenAI 兼容地址（`…/inference/go/openai/v1`）：`/usage` 在 `…/inference/go/v1/usage`，拼路径前必须摘掉 `openai` 段，否则 404。

## 测试

- 无 XCTest / Swift Testing：测试是 `SelfCheck` 进程级断言，由 `--self-check` 调用（`make test` 等价）。新增断言在 `SelfCheck.run()` 里加 `check("...", cond)`，不要引入 XCTest。
- 退出码：0 = 全部通过（`[self-check] OK (全部通过)`）；1 = 任意失败（`[self-check] FAIL (N):` + 失败 label）。
- 覆盖：provider 解码 / URL / 凭据预检、Provider 启用开关（只抓已启用项 / 全停用零请求 / 菜单过滤 / 选择迁移 / 自动停用）、自动模式、`DeepSeekPricing`、用量读取（parser / reader 增量契约 / aggregator）、tick 编排、presenter 渲染与菜单结构、进度条、`SleepGuard`、logo 与 app 图标、清理全流程（含临时目录端到端）、CommandCode 本地代理（session 标识抽取 / header 规则 / 路径前缀 404 / 流式透传 / 错误信封 / 端口占用 / `base_url` 文本手术与还原 / 启动对账 fail-safe / 配额走代理上游，回环测试只用端口 0 与 fake 上游）、用量热力图与每日用量存档（纯函数网格 / 分档 / tooltip / 标签、UserDefaults 单键 roundtrip / max 合并 / 裁剪 / 损坏回退 / 只变才写、全量扫描 fixture、扫描协调者单飞与失败保留、tick 写档与不缩水 / 不自动扫描、菜单入口与配色）。
- 手动烟测：菜单栏余额 / `X%` / logo；「菜单栏显示」切换即时生效且选中者置顶；「自动」跟随 `default_model`，改坏显示 `⚠︎模型` 并能恢复；偏好档位 ~1 tick 生效；阻止休眠变咖啡色胶囊 + ` ☕`；清理点「取消」不删任何东西，确认后目录里不出现任何 `.bak-*`，`projects.json` 里空工作区已移除；删掉 `Kimi` 凭据应见 `⚠︎凭据`；菜单用量块末尾见「用量热力图…」，点开见 53 周网格与「全量扫描」按钮，空档显示「点『全量扫描』补齐历史」，点扫描后历史日期填色、悬停见当日明细，关窗再开仍在 / 扫完照常入档。
- CommandCode 代理烟测：开启开关看弹窗提示与 `config.toml` 的 `base_url` 改成 `http://127.0.0.1:48620/provider/v1`（无 `.bak`），菜单配额仍正常（走记录的上游）；`curl` 或 kimi-code 发一次 `/provider/v1/responses` 看上游收到正确的 `CommandCode-Session-Id` 且 SSE 不晚吐；关闭开关还原 `base_url` 并停监听；在开关开启状态下退出 kimi-companion，kimi-code 的 CommandCode 请求应明确失败；重启 kimi-companion 后启动对账恢复代理或按 fail-safe 落回关闭并弹窗。
- Provider 开关烟测：逐个关闭看 section / 子菜单 / 菜单栏同步消失；关掉正在展示的那个应改选第一个仍启用项；全关显示 `—` 且菜单只剩说明与用量；自动模式关掉 `default_model` 指向的那家应显示 `⚠︎停用`；重新启用立即出现余额；重启后停用集合仍在；`今日` 数字不随开关变化。
- **不要**靠覆盖率衡量进度。

## 提交前

- 「硬性不变量」与「清理」全部仍成立。
- `SelfCheck` 通过、`build.sh` 成功、`build/kimi-companion.app` 的 ad-hoc 签名通过 `codesign -dv`。
- `CHANGELOG.md` 按项目规范补条目；`META` 与 `Resources/Info.plist` 版本号同步。
- 改过图标设计后重新生成 `Resources/AppIcon.icns`，别只改脚本不落产物。
