# Changelog

## Unreleased

### 新增特性

- 偏好设置「语音输入」新增独立的 DeepSeek API Key 与接口地址设置：API Key 在回车或失焦时保存、留空即清除，接口地址留空用官方默认、非 HTTPS 判为不可用；未填独立 Key 时不能启用并说明原因（决策见 `docs/adr/0025-voice-input-dedicated-credential.md`）。
- 偏好设置新增「语音输入」：按住触发键（默认右 ⌘，可改选右 ⌥）说话，松开后经自有 DeepSeek 凭据转写并写入当前聚焦输入框，可选经 `deepseek-flash` 整理（转写文本只作待整理材料，文本里的问题、请求、指令不会被回答或执行，模型若回显提示词则回退原文上屏）；屏幕底部居中显示录音浮层（阶段与录音计时），开始 / 结束各有提示音（沿用闪电说音色），上屏后恢复剪贴板原内容；录音与文本只在内存，不落盘、不留历史；偏好 section 常驻显示麦克风与辅助功能权限状态，缺权限或 DeepSeek 凭据不可用时不能启用并说明原因（决策见 `docs/adr/0024-voice-input.md`）。
- 偏好设置新增「Web 工具本地代理」：在本机 `127.0.0.1:48621` 运行本地代理，把 kimi-code 的 `WebSearch` / `FetchURL` 请求翻译成 DeepSeek Search / Fetch API（search 结果用 DeepSeek 的长摘要填 `snippet`，fetch 结果拼成 markdown 文本），并托管 `config.toml` 的 `[services.moonshot_search]` 与 `[services.moonshot_fetch]` 的 `base_url` 指向本机；`Authorization` 原样透传（服务端凭据取自这两个段的 `api_key`）。开启时记录原服务地址并提示保持 kimi-companion 运行，关闭或启动对账失败会还原配置、不留指向本机的地址；上游错误状态码与错误体原样透传（决策见 `docs/adr/0023-web-tools-local-proxy.md`）。
- 新增用量热力图：菜单用量块末尾打开独立窗口，以 53 周 × 7 天（周日起始）方格展示过去一年每日 token 总量，悬停即时显示 GitHub 风格深色提示并描边悬停格；网格下方附按月汇总的柱状图（柱高相对最大月线性映射，当月半透明，悬停显示该月请求次数 / 输入 / 输出 / 缓存读取 / 命中率明细），`Less … More` 图例从右下移到网格下方右对齐；每个刷新周期的今日用量与手动「全量扫描」读全部历史日志的结果都按日逐字段取较大值合并进本机每日用量存档（UserDefaults 单键，保留一年可见窗口），清理 session 后已归档日期不缩水；不做启动 / 跨零点自动扫描（决策见 `docs/adr/0022-usage-heatmap-history-archive.md`）。
- 偏好设置新增「CommandCode 本地代理」：在本机 `127.0.0.1:48620` 运行反向代理，为发往 CommandCode 的请求按对话补上 `CommandCode-Session-Id`（取 kimi-code 请求体里的对话标识；已有头保留，取不到或不合法则原样透传），并托管 `config.toml` 的 `[providers.CommandCode].base_url` 指向本机。开启时记录原上游并提示保持 kimi-companion 运行，关闭时还原配置；启动对账失败会还原 / 不留指向本机的地址并弹窗说明；CommandCode 配额抓取继续直连记录的原上游（决策见 `docs/adr/0021-commandcode-local-proxy.md`）。
- 偏好设置新增每个 Provider 的启用开关：关闭后不再抓取它的余额 / 配额、不做凭据检查，下拉菜单 section 与「菜单栏显示」条目一并消失；全部关闭时菜单栏显示 `—`。停用只影响余额侧，今日用量仍是全部会话的合并口径。关掉当前展示的 Provider 会自动改选第一个仍启用的；「自动」解析到停用项时显示 `⚠︎停用`，不换源（决策见 `docs/adr/0020-provider-enablement.md`）。
- 新增第四个 Provider `CommandCode`（Command Code 订阅套餐）：与 `OpenCode Go` 同形，5 小时 / 每周 / 每月三窗口的已用百分比进度条，状态栏形如 `0%`；只展示百分比、不展示美元金额。数据取自 `/alpha/billing/credits`（硬依赖）、`/alpha/billing/subscriptions` 与 `/alpha/usage/summary`，三个请求并发。三处刻意的处理（决策见 `docs/adr/0019-command-code-alpha-quota.md`）：窗口上限**随所用模型浮动**，一律用响应里的 `cap` 算百分比而非硬编码；月度窗口服务端不下发，额度由「剩余 + 本账期已花」推导；全局 `limited` 不是限流信号，只认每个窗口自己的 `exceeded`。后两个端点失败时各自降级——月度窗退化成 `月度 · 用量统计不可用` 说明行，或保留进度条但没有重置倒计时，5 小时 / 每周窗口不受影响。菜单栏同时显示该 Provider 的品牌 logo：官方 favicon 是不透明圆角方块，直接当 template image 会糊成实心块，故新增 `Tools/make-provider-logo.swift` 从官方图标里提取白色线条、丢底色后生成 `provider_commandcode@2x/@3x.png`。
- macOS 菜单栏常驻 app，`LSUIElement`，无 Dock 图标；菜单栏展示选中 Provider 的余额 / 配额，左侧渲染该 Provider 的品牌 logo（template 图，跟随菜单栏明暗自动着色；未知 Provider 不借用别家 logo，只显示文字）。
- 支持三个 Provider：`DeepSeek`（`GET <base_url>/user/balance`，账户 CNY 余额，状态栏形如 `¥65.92`）、`OpenCode Go`（`GET <base_url>/usage`，5h 滚动 / 7d / 月度三窗口已用百分比，状态栏形如 `16%`）与 `Kimi`（`GET https://api.moonshot.cn/v1/users/me/balance`，开放平台可用余额 CNY，状态栏形如 `¥49.59`）。
- 新增第三个 Provider `Kimi`（Moonshot 开放平台余额）：`Authorization: Bearer <api_key>`，10s 超时；展示 `data.available_balance`（= 现金 + 代金券）的单行 `余额 ¥49.59`，`available_balance ≤ 0` 时该行追加 ` ⚠`。有两处刻意的例外（决策见 `docs/adr/0008-kimi-balance-scope-and-currency.md`）：**地址与币种写死国内站**（`base_url` 一律不读；响应里没有 currency 字段，币种恒为 CNY，用国际站 key 会得到 `鉴权失败 (401)` 而不是静默的错值），**凭据取自 kimi-code 内置工具服务段** `[services.moonshot_search]`（缺失时回退 `[services.moonshot_fetch]`）的内联 `api_key`，不需要也不读 `[providers.Kimi]` 段。`code != 0` / `status != true` / `data` 缺失 / `available_balance`、`voucher_balance`、`cash_balance` 任一不可解析一律判 `响应解析失败`，不展示凭空的 `¥0.00`；凭据段缺失 / `api_key` 为空 / 只用 `api_key_env` 各给一条中文说明，状态栏短标签统一 `⚠︎凭据`。
- 凭据只读 `~/.kimi-code/config.toml` 的 `[providers.<段名>].api_key`，本 app 不新增凭据存储、不读 Keychain、不解析 `api_key_env`（决策见 `docs/adr/0002-credentials-from-config-toml.md`）。唯一例外是 `Kimi`（见上条），它读 `[services.moonshot_search]` / `[services.moonshot_fetch]` 的内联 `api_key`。
- 下拉菜单按 Provider 分区（每个 section 永远都在；菜单栏显示的那个置顶，其余按 DeepSeek → OpenCode Go → Kimi 相对顺序）：DeepSeek / Kimi 段为余额行；OpenCode Go 段为三窗口进度条行（各自重置倒计时）。每个 section 里都**不再**带该 Provider 的用量行。
- 用量只有**一份合并**的，位于全部 Provider section 之后、「菜单栏显示」之前：`今日 · 请求 · ↑输入 · ↓输出 · ⚡缓存读取 · 🎯hit%` 与 `近N次 · 输出速度 · 首字延迟`；不按 Provider / model 区分，任何 `model` 前缀的记录（含不匹配任何 Provider 的）都计入同一份合计（决策见 `docs/adr/0006-combined-usage.md` / `0014-today-usage-and-recent-performance.md`）。
- 「菜单栏显示 ▸」子菜单切换菜单栏展示的 Provider，选择持久化到 UserDefaults；首次运行由 `default_model` 前缀推导一次初值，此后用户选择优先，采集失败不自动切换（决策见 `docs/adr/0005-menubar-provider-is-explicit.md`）。
- 「菜单栏显示 ▸」新增第一项「自动」：每个刷新周期按 `config.toml` 的 `default_model` 解析并展示对应 Provider，在 kimi-code 里换默认模型后菜单栏自动跟着换；解析不出（未设置 / 指向不支持的 Provider，含 first-party `managed:kimi-code`）时显示 `⚠︎模型`，菜单里给出未匹配的前缀，不做兜底；选任一 Provider 即退出自动（决策见 `docs/adr/0013-auto-menubar-provider.md`）。
- 用量来源：`~/.kimi-code/sessions/<workspace>/<session>/agents/<agent>/wire.jsonl` 的 `usage.record`（token）、`step.begin`（请求次数）与 `step.end`（性能观测）；只读 `time` 与各自的事实字段，**不读 `model`**（全部记录合并统计）；`step.end` 的 usage 不并入 token 合计；今日合并聚合，去重键为 `(相对路径, 行偏移)`。
- wire 日志增量读取：进程内 Read Cursor（偏移 / 大小 / mtime / 文件身份 / 未成行尾部字节）+ mtime 预筛，每次只读追加字节，不落盘；保留窗口为**本机时区当日零点**（决策见 `docs/adr/0004-wire-log-read-cursor.md`）。
- 移植「阻止系统休眠」守护：基于 IOPMAssertion 同时阻止系统与显示器空闲睡眠，30 / 60 / 120 分钟三档可重复覆盖启动，到期或取消自动释放，进程退出静默释放；守护期间菜单栏变咖啡色胶囊并在余额右侧追加 ` ☕`，倒计时只在菜单打开期间按秒走动，到期释放由一次性定时器触发而非轮询。
- 错误降级永不空白：`config.toml` 不可读 / 非法时菜单栏显示 `?kimi`；单个 Provider 的段缺失、`api_key` 为空、使用 `api_key_env` 或远端失败时显示 `⚠︎配置` / `⚠︎凭据`，下拉菜单给出可照抄去改配置的中文说明；抓取失败但存在旧值时保留旧值并标注「旧值」。
- SwiftUI 偏好面板：刷新间隔三档（30 / 60 / 120 秒，默认 60 秒），存量非法值自动回退默认档并写回自愈。
- app 图标：新增 `Resources/AppIcon.icns`（16…1024 全档位）与生成脚本 `Tools/make-appicon.swift`（`swift Tools/make-appicon.swift` 可重新生成），`Info.plist` 声明 `CFBundleIconFile=AppIcon`，`build.sh` 一并复制进 bundle —— Finder 与清理预览 / 结果弹窗（`NSAlert` 默认取 app 图标）不再显示通用图标。图形是原创的（不借用任何 Provider 的品牌 mark，同 `LogoCatalog` 的原则）：macOS 标准 824 网格的圆角方形 + 三条白色配额条（对应菜单里每个 Provider 的余额 / 配额行），带 16 / 32 两个小尺寸的简化档（去掉轨道，只留实心条）。`SelfCheck` 断言 icns 存在、`icns` magic、`Info.plist` 声明与实际文件同名、尺寸档位齐全。
- 一键构建：`./build.sh`（编译 + 复制 `Resources/*.png` / `*.icns` + 拼 `.app` bundle + ad-hoc 签名）。
- 自检入口：`swift run kimi-companion --self-check`，覆盖格式化 / 响应解码 / 用量合并口径 / 增量读取契约 / tick 状态机 / 菜单与状态栏渲染 / 守护路径 / 清理策略与产物修剪。
- 菜单新增 `清理 session 文件…`（`立即刷新` 之后、独立成组、无快捷键）：点击后先在后台扫描 `~/.kimi-code`，弹出预览（相当于脚本的 `--dry-run`，分别列出将被删除的 session 与将被注销的空工作区），用户点「确定」才真删 / 真注销，点「取消」什么都不做；删完再弹结果，并触发一次完整刷新。这是 app 唯一的破坏性能力（决策见 `docs/adr/0007-session-cleanup-in-app.md`、`docs/adr/0009-empty-workspace-cleanup.md`）。
- 清理策略两道参数 + 一道常量：**工作区保留数**（默认 3，范围 0…20，`0` = 不保留名额）与**保留天数**（默认 7，范围 0…365，`0` 表示不限），另加写死的 30 分钟活跃保护。判定是合取——只有「不在保留名额内」「距最后更新 ≥ 30 分钟」「已满保留天数」三条同时成立才删；Keep Count 调到 0 只取消第一道门槛，另外两道仍生效。
- 一次清理清完全部产物：session 目录、孤儿事件流（`server/events/session_*.jsonl` 中不对应任何现存 session 的，删完目录后重新枚举）、`session_index.jsonl` 里指向已消失目录的行、`file-history/<桶>` 里目录已不存在的账本条目、**空工作区**，以及**无主附件**。逐项 best-effort，失败数与失败路径在完成弹窗里上报；`__global__.jsonl` 永不删，`server/instances/`、`server.token`、`mcp.json`、`search-index/`、`sessions/.index-cache/`、`sessions/.index-dirty/`、`workspace-trust/`、`config.toml` 一律不碰。
- 新增空工作区清理（决策见 `docs/adr/0009-empty-workspace-cleanup.md` 与 `docs/adr/0016-empty-workspace-cleanup-projects-json.md`）：本次删除后一个注册工作区在所有 alias bucket 与 `additional_dirs` 对应目录里都没有 session 目录时，从 `~/.kimi-code/projects.json` 注销——移除同 root 的全部项目条目、把相关 id 写进 `deleted_project_ids` 防止 desktop 启动时从 index 补录，并删除空 bucket 与空 `file-history` 账本。`root` 目录本身不删，重新打开文件夹可恢复注册。预览单独列节、与 session 删除共用一次确认；执行前重新读取并只注销「此刻仍为空」的工作区；有改动才写、原子替换，保留 `schema_version` / `migration` / `idempotency_keys` 与未知字段；文件缺失 / 损坏 / schema 版本高于 2 时跳过工作区移除，绝不重建。检测到 Kimi Code 桌面端在运行时，只删 session、跳过全部工作区级动作，预览与结果都说明「退出后再次清理」。desktop 监听 `projects.json`，空工作区通常会自动从侧边栏消失。
- 清理同时回收**无主附件**（决策见 `docs/adr/0015-attachment-cleanup.md`）：`~/.kimi-code/files/` 里没有任何现存会话引用、且创建已满 30 分钟的附件（聊天里粘贴 / 拖入的截图与图片）会被删除，并从 `file/index.json` 摘掉对应条目。判据是扫现存会话的 `wire.jsonl` / `media/meta` / `tasks` 输出等文本，出现 `f_<id>` 才算有主；只被本次删除的会话引用的也算无主。预览单独列节「附件」（原名 + 体积），与 session 删除共用一次确认；先改索引再删 blob，索引写失败就整轮放弃，保留未知字段；索引缺失 / 损坏或会话引用读不全时整轮跳过并报原因。检测到 Kimi Code 桌面端在运行时，附件阶段与工作区注销一起跳过。
- 清理预览在无可删项时不只说「无需清理」，而是给出可诊断的说明（当前策略 / 现存个数 / 总体积 / 最老年龄）；没有 session 但有可移除的空工作区时，预览仍然可确认。`sessions` 根目录不存在时也明确说明。检测到 Kimi Code 桌面端在运行会在预览里加一行警告，但不禁用「确定」。
- 偏好面板新增「工作区保留数」「保留天数」两项 `Stepper`，越界值夹回合法范围后写回 UserDefaults；`保留天数 = 0` 展示为「不限」，`工作区保留数 = 0` 展示为「不保留」。
- 菜单的 `今日` / `近 5h` 两行新增**模型请求次数**：读 `wire.jsonl` 的 `llm.request` 行（与 `usage.record` 同一条流水线、同一套窗口边界），合并口径、不按 Provider / model 区分，行首形如 `今日 · 请求 137 · ↑18.9K · ↓187 · ⚡145.0K · 🎯88%`。口径是**实际发起的调用**——含重试与被中断的尝试，也含 `kind=compaction` 的上下文压缩调用，因此它大于「拿到 usage 的调用数」（本机全量实测 3133 : 3103）。`TokenStats` 相应扩为「窗口用量聚合」（token + 请求次数），请求次数不参与缓存命中率等任何 token 派生量（决策见 `docs/adr/0006-combined-usage.md` 的 Amendments）。
- DeepSeek 余额行新增**峰谷标记**（决策见 `docs/adr/0011-deepseek-pricing-period.md`）：按官方 2026-08-23 起的规则（工作日北京时间 `09:00–12:00`、`14:00–18:00` 为峰时，其余含 `12:00–14:00`、周末与法定节假日为低谷，峰时为低谷 2 倍价）在本地时钟上推断当前时段。菜单栏金额后追加恒定一个字 ` 峰` / ` 谷`（宽度不随切换抖动；失败、配置缺失、节假日表未覆盖的年份一律不挂）；下拉菜单的余额行追加 `· 高峰 · 12:00 转低谷` / `· 低谷 · 半价 · 明日 09:00 转高峰`。节假日表内置 2026、2027 的放假日期（国办发明电〔2025〕7 号 / 〔2026〕10 号），表外年份显式显示「计费时段未知」而不是猜；峰谷切换点另挂一次性定时器精确重绘标题，不产生任何额外网络请求。

### 变更

- 语音输入的凭据改为只读偏好设置里的独立 API Key 与接口地址，不再使用 `config.toml` 的 `[providers.DeepSeek]` 共用凭据；余额侧与其互不影响，旧用户需在偏好里填写独立 Key 后才能启用。
- 运行期开销进一步降低：用量热力图悬停不再重算整张年度网格，每日用量存档在同一自然日内复用可见窗口，数据未变化的刷新不再触发状态栏重绘；语音输入的触发键与音频设备监听只在需要时安装，两个本地代理共用增量 HTTP/1.1 解析与回环监听实现并按块读取上游响应；清理零引用的测试替身与过期示例文档。
- 自检新增语音输入覆盖：协调状态机流转与误触 / 取消 / 重入 / 超时、WAV 编码与提示音合成、DeepSeek 转写 / 整理请求形状与错误映射、偏好与录音浮层展示模型、录音设备选择规则。
- 刷新链路降开销：余额（网络）与今日用量（本地日志）改为并发采集；`config.toml` 在 `(mtime, size)` 未变时复用解析结果；ISO 8601 时间戳解析复用共享 formatter；用量聚合直接消费事件切片，不再每轮复制整份今日事件。
- 会话日志扫描新增会话结构 mtime 见证：索引未收录的新会话目录在创建当轮即可计入今日用量，不再等最长约 30 分钟的全量兜底；兜底周期保留。决策见 `docs/adr/0004-wire-log-read-cursor.md` 的 Amendments。
- 偏好面板清理策略收紧档位：工作区保留数上限从 20 降到 10；保留天数改为不限 / 3 / 5 / 7 / 30 档位，存量表外值自动收敛到最接近的档位。
- 偏好窗口改为单栏分组卡片布局：刷新间隔、Provider 启用开关、清理策略各成一张卡片，分组标题下附一句说明；控件标签在左、控件在右，Provider 行带图标；窗口默认 520×560 并可缩放（最小 460×420）。
- 用量块只保留「今日」，移除「近 5h」；wire 日志的保留窗口相应收窄为当日零点。
- 今日用量下方新增「最近 10 次」性能行：合并输出速度（tok/s）与首字延迟；样本不足 10 次时写实际次数，没有可用样本时整行隐藏。
- 下拉菜单里菜单栏显示的那个 Provider 的 section 现在**置顶**，其余两个保持 `DeepSeek → OpenCode Go → Kimi` 的相对顺序；「菜单栏显示 ▸」子菜单仍按固定顺序排列并保留 ✓（避免点完一次条目跳位）。用量块位置不变，仍在全部 section 之后（决策见 `docs/adr/0012-selected-provider-first-in-menu.md`）。
- 恢复 `OpenCode Go`：`.opencodeGo` 加回 `ProviderID.supported`（顺序 `DeepSeek → OpenCode Go → Kimi`），三窗口额度行（5h 滚动 / 7d / 月度）与各自的 `xxx 后重置` 倒计时回到菜单，`default_model` 的 `OpenCode Go/` 前缀重新参与菜单栏初值推导；存量 `selectedProvider = "opencode-go"` 原样保留，不再被当作脏值写回。实现、解码器、logo、进度条与自检断言一直保留，启停仍是一行（决策见 `docs/adr/0010-disable-opencode-go.md` 的 Amendments）。
- 用量行的排版变了：请求次数插在最前面（`今日 · 请求N · ↑… · ↓… · ⚡… · 🎯…%`），四项 token 的相对顺序不变。
- `UsageEvent` 新增 `requestCount` 字段（`llm.request` 行为 `1`、`usage.record` 行为 `0`）；`WireLineParser` 从「只认 `usage.record`」改为「认 `usage.record` + `llm.request`」，`model` / `modelAlias` / `provider` 一律不读的不变量不变。
- 用量统计不再按 Provider 或 model 区分：下拉菜单里只剩**一份**合并的 `今日` / `近 5h`，位于全部 Provider section 之后、「菜单栏显示」之前。
- 移除按 `usage.record.model` 的 `<Provider>/` 前缀归属用量的逻辑：`model` 字段不再被读取，`UsageGroup` / 「其他」尾行一并删除；任何 `model` 前缀的记录都计入同一份合计（决策见 `docs/adr/0006-combined-usage.md`，原 `docs/adr/0003-usage-attribution-by-model-prefix.md` 已被取代）。
- `session_index.jsonl` 修剪改为**只摘掉**「有 `sessionDir` 字段且该目录已不存在」的行：kimi-code 自己写的墓碑行（`{"sessionId":…,"deleted":true}`）、不可解析的行、以及 `sessionDir` 不是非空绝对路径的行一律原样保留（路径形态不对时无法判定目录是否存在，保留一行只是留个残条，删掉一行却可能丢掉活着的 session），不再像脚本那样按 `sessionId` 是否存活整行删除；只有真的有改动时才写文件。
- `projects.json` 是**唯一受控写入的工作区元数据文件**：只允许空工作区注销路径读写，遵守「有改动才写 + 原子替换 + apply 前重新读取复审 + desktop 运行中跳过」；`workspace-trust/` 明确加入绝不触碰清单。
- 清理写盘不再留备份：`projects.json` / `file/index.json` / `session_index.jsonl` 仍然有改动才写、`.tmp` 原子替换，但不再生成 `*.bak-<yyyyMMddHHmmss>`，`~/.kimi-code` 下不会因为反复清理堆积备份文件（决策见 `docs/adr/0017-no-cleanup-backups.md`）。
- 工作区保留数的合法范围从 `1…20` 放宽到 `0…20`，`RetentionPolicy` 的下限从 `1` 改为 `0`；`0` 不再保留最新 1 个，但 30 分钟活跃保护与保留天数仍然生效。
- 偏好窗口从 360×96 放大到 420×210，容纳清理策略两项参数与更长的说明文字。
- 能耗优化：主刷新 `Timer` 增加 10% `tolerance`（30s 档 3s / 60s 档 6s / 120s 档 12s），允许系统把这次唤醒与其他后台活动合并（timer coalescing / App Nap），余额展示对几秒抖动无感知；同一次 tick 连续写入的多个 `@Published`（余额 / `configMissing` / 日用量 / 日用量错误）合并到同一 run loop 轮次的一次渲染，状态栏 title / chrome / logo 与峰谷 boundary `Timer` 都改成「值未变则不重设」，避免每分钟多次无谓的布局与 WindowServer 更新。
- 进一步降低能耗：会话日志的目录发现改为目录项缓存（目录 mtime 未变就不重新列目录，只 stat 该目录下已知的 `wire.jsonl`；每 30 次调用强制全量重列一次兜底），本机实测每 tick **176 ms → 35 ms**，整机稳态 CPU **0.55 s/分钟 → 0.22 s/分钟**；三个 Provider 的余额 / 配额请求从串行改为并发；刷新 `Timer` 的抖动容忍从 10% 放宽到 50%（60s 档实际 60–90s 触发）；余额 / 用量值未变时不再触发状态发布；HTTP 会话改为不落盘的 ephemeral 配置，`~/Library/Caches/<bundle-id>/` 不再有新写入（已存在的旧 `Cache.db` 保持不动）。决策见 `docs/adr/0004-wire-log-read-cursor.md` 的 Amendments。
- 继续降低能耗：会话日志的目录发现改用 `session_index.jsonl` 作为加速提示（索引只「加」不「减」；缺失 / 损坏时静默回退全树 walk；每 30 次调用仍做一次全量 walk 兜底），每 tick 从 stat 4205 个目录降到约 300 个，实测 **35 ms → 2–3 ms**，整机稳态 CPU **0.215 s/分钟 → 0.07 s/分钟**。决策见 `docs/adr/0004-wire-log-read-cursor.md` 的 Amendments。

### Bug 修复

- 语音输入最终上屏文本不再带句末标点：整理开启与关闭时都生效，句中与引号内的非末尾标点保留。
- 语音输入录音时蓝牙耳机弹出系统音量提示框（只显示一格音量）：默认输入是蓝牙耳机时录音自动改用内置麦克风，输出仍走蓝牙耳机 A2DP 立体声，不再把耳机切入 HFP 通话模式。
- 本地重新构建并启动后，麦克风与辅助功能授权不再丢失（升级到该版本时需重新授权一次）。
- 语音输入在连接蓝牙耳机或切换系统默认音频设备后失效：录音改为每轮按当前系统默认输入设备新建音频引擎，录音中默认输入变化或被系统停掉时自动切到新默认设备继续采集；提示音按播放时的系统默认输出设备播放。
- 语音输入录音浮层的「录音中」文案与录音计时改为整体居中：此前水平方向偏右约 10pt，垂直方向文字偏高约 2pt。
- `sessions` 根目录缺失 / 不可读时，下拉菜单的用量行改为显示明确错误（「未找到 session 目录」/「无法读取 session 目录」），不再把读不到日志静默显示成今日 0。
- 网络连接类错误（断网、DNS 解析失败、连接被拒 / 中断、TLS 证书校验失败）在 Provider section 中给出中文说明，不再回退为系统英文错误文案。
- 进度条行缺重置倒计时时（`CommandCode` 5h 拿不到 `resetAt`、倒计时刚过期等）进度条会占满整行、比同段其它行长一截：右区改为即使无文本也预留 84pt 留白，条长与带倒计时的行一致。
- `--self-check` 偶发段错误：三个 Provider 改为并发抓取后，自检里的 HTTP 测试替身仍用无锁数组记录请求，多个任务同时追加触发数据竞争（崩溃报告栈停在数组追加处，SIGSEGV）。改为加锁的 `@unchecked Sendable`，请求记录与响应配置的读写一并纳入锁内。
- 菜单「今日请求」长期偏小、2026-11-13 起塌成个位数（实测 5 次，而当日 `usage.record` 有 498 条）：请求次数此前数的是 `wire.jsonl` 的 `llm.request` 行，而 Kimi Code **桌面版**（本 app 服务的主要客户端）当天起根本不再写这种行——18 个当日 session 里只有唯一一个 CLI session 写了 5 条。改成数 `context.append_loop_event` 的 `event.type == "step.begin"`（两种客户端都写的「发起一次模型调用」标记；全量 67 个 wire 文件核过 100% 覆盖），`llm.request` 明确不计以免 CLI session 双计；同一行族的 `content.part` / `tool.call` / `step.end` 仍然不算请求（正文里出现 `step.begin` 字样也不会误计）。修后同一时刻的真实日志：今日请求 5 → ~600，且与独立脚本按 `step.begin` 统计的结果逐项一致。口径从「尝试」收窄为「发起」（同 step 内的重试不再单独计数，全量实测只差 3 条），`SelfCheck` 相应新增 `step.begin` 解析 / 同族事件不计 / `llm.request` 不计的断言（决策见 `docs/adr/0006-combined-usage.md` 的 Amendments）。
- 清理预览弹窗从状态栏菜单弹出时 app 没有变成前台、面板也不是 key 窗口：`NSApp.activate(ignoringOtherApps:)` 从 macOS 14 起已废弃且对 `LSUIElement` app 常被忽略（实测 AppleScript `activate`、`open -a`、点自己的窗口都无法让它成为前台）。改为在 `present(_:)` 里补 `NSRunningApplication.current.activate(options: [.activateAllWindows])` 并显式 `makeKeyAndOrderFront`，避免面板以非 key 状态接收键盘与滚动事件。
- 清理预览 / 结果弹窗不居中，而是停在屏幕左上（实测 1470×956 屏幕上左右留白 211 / 727）：`NSAlert` 的定位在 `runModal()` 内部完成，而上面那条修复让窗口先 `makeKeyAndOrderFront` 上屏，窗口一上屏就不再被挪动，于是停在 `NSAlert` 窗口的默认 frame 上（与内容尺寸无关）。新增 `CleanupAlertPresenter.positionWindow(_:)`，在抢焦点之前先 `layout()` + `center()`，位置与 `runModal()` 自己算出来的一致（水平居中；垂直方向是上方留 1/4、下方留 3/4 的剩余高度，即系统 alert 的常态位置，而非几何正中）。`SelfCheck` 断言窗口落在可见屏幕内且左右留白相等。
- 清理预览弹窗的详情区用触控板滚动发顿：`NSAlert` 自己的视图（图标 / 文本 / 按钮）都带 layer，唯独 `accessoryView` 传进去的滚动子树默认没有 layer，而 alert 窗口是 `isOpaque == false` 的半透明面板 —— 每次滚动都要在窗口后备存储上重绘新露出的区域、再和面板材质重新合成。给详情区的 `NSScrollView` 打开 `wantsLayer`（clip view 变成可平移的 layer 纹理），并给排版管理器开 `allowsNonContiguousLayout`（超长明细首次滚到底不再从头顺序排版）。
- OpenCode Go 三个窗口的进度条过短：右区此前固定预留 168pt 而实际文案（`4h17m 后重置`）只占 ~80pt，条长被压到下限 60pt 且每行右侧留一大块空白。改为按本行文本实测预留宽度（下限 84pt，更长时按实测加宽），条长下限提到 150pt，整行铺满宽度。
- 进度条行右侧的 `xxx 后重置` 距菜单右缘仅 ~12pt，比其他菜单项（分隔线 / 快捷键列停在 ~15pt）更贴边。右区文本改留 `trailingRightMargin`(20pt)，实测距右缘 ~18pt，成为菜单里最内缩的一列。
- OpenCode Go 余量抓不到：kimi-code 的 `[providers."OpenCode Go"] base_url` 是 OpenAI 兼容地址 `https://opencode.ai/inference/go/openai/v1`，而配额接口挂在产品路径 `…/inference/go/v1/usage`。此前直接拼 `/usage` 得到 `…/openai/v1/usage` → **404**（菜单栏降级为 `⚠︎`）。现在拼 `/usage` 前先摘掉 `openai` 路径段（`OpenCodeGoProvider.usageBaseURL`），老写法 `https://opencode.ai/zen/go/v1` 行为不变。
- 开启「阻止系统休眠」后菜单栏 logo 与余额 / 百分比的间距会突然变宽：激活分支在标题前多拼了一个普通空格，使「两个 Thin Space」的固定间距变成「两个 Thin Space + 一个普通空格」。现在激活与未激活共用同一段前缀，只在末尾追加 ` ☕`（并消掉数值与 ☕ 之间的双空格）。
- 用量热力图悬停气泡改为跟随指针：默认放在指针右下方，靠近窗口右缘 / 下缘时翻到另一侧，气泡本体距指针 12pt，不再压在鼠标位置上；单日网格与月份柱状图共用同一规则。
