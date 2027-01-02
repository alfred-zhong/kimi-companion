# kimi-companion

Kimi Code 配套工具：macOS 菜单栏常驻 app（`LSUIElement`，无 Dock 图标），展示 **kimi-code desktop 所用第三方 Provider 的余额 / 配额**，以及一份**合并的** token 消耗统计与最近 10 次性能。

## 功能

- 菜单栏右上角展示**选中 Provider** 的余额 / 配额，左侧带该 Provider 的品牌 logo：
  - DeepSeek → `¥65.92`（CNY 账户余额）
  - OpenCode Go → `16%`（5h 滚动窗口已用百分比）
  - Kimi → `¥49.59`（开放平台可用余额，CNY）
  - 自动 → 按 `config.toml` 的 `default_model` 解析出上述某个 Provider（解析不出显示 `⚠︎模型`）
- 弹出菜单（只列**已启用**的 Provider；菜单栏显示的那个置顶，其余按 DeepSeek → OpenCode Go → CommandCode → Kimi 相对顺序；全部停用时用一行说明替代）：
  - `DeepSeek`：余额行
  - `OpenCode Go`：5h / 7d / 月度三窗口进度条行（各自重置倒计时）
  - `Kimi`：余额行
  - `今日 · 请求 · ↑输入 · ↓输出 · ⚡缓存读取 · 🎯hit%`：**全部会话合并**的一份今日用量，不按 Provider 或模型区分
  - `近N次 · 输出速度 · 首字延迟`：今日最近 10 次成功调用的性能（样本不足时写实际次数，无样本时隐藏整行）
  - `菜单栏显示 ▸`：切换菜单栏展示的 Provider（含「自动」：跟随 `default_model`）
  - `阻止系统休眠 ▸`：30 / 60 / 120 分钟 + 倒计时行 + 取消守护
  - `偏好…` / `立即刷新`
  - `清理 session 文件…`：扫描 `~/.kimi-code` 并弹出预览，确认后删除过老的会话（见下）
  - `退出`
- 自动定时刷新，默认 60s，可在偏好面板调为 30 / 60 / 120s；每次刷新实时查询 Provider 并**增量**读取会话日志，无磁盘缓存。
- 偏好面板为每个 Provider 提供启用开关：关闭后不再抓取它的余额 / 配额、不做凭据检查、不出现在下拉菜单与「菜单栏显示」里；全部关闭时菜单栏显示 `—`。今日用量是全部会话的合并口径，**不受开关影响**（决策见 `docs/adr/0020-provider-enablement.md`）。
- 偏好面板的「CommandCode 本地代理」开关：在 `127.0.0.1:48620` 运行本地反向代理，为发往 CommandCode Provider API 的请求按对话补上 `CommandCode-Session-Id`（值取自请求体里的 `prompt_cache_key` / `metadata.user_id`；已有头保留，取不到则原样透传），并托管 `~/.kimi-code/config.toml` 的 `[providers.CommandCode].base_url` 指向本机。开启期间需保持 kimi-companion 运行；关闭会还原 `base_url`。配额抓取继续直连记录的代理上游（决策见 `docs/adr/0021-commandcode-local-proxy.md`）。
- 偏好面板的「Web 工具本地代理」开关：在 `127.0.0.1:48621` 运行本地代理，把 kimi-code 的 `WebSearch` / `FetchURL` 请求翻译成 DeepSeek Search / Fetch API，并托管 `~/.kimi-code/config.toml` 的 `[services.moonshot_search]` / `[services.moonshot_fetch]` 的 `base_url` 指向本机；鉴权头原样透传（凭据取自这两个段的 `api_key`）。开启期间需保持 kimi-companion 运行；关闭会还原 `base_url`（决策见 `docs/adr/0023-web-tools-local-proxy.md`）。
- 偏好面板的「语音输入」：按住触发键（默认右 ⌘，可改选右 ⌥）说话，松开后把录音交给 DeepSeek 语音识别接口转写并写入当前聚焦输入框；屏幕底部居中显示录音浮层（录音中带计时 → 转写中 → 可选整理中 → 已上屏 / 失败原因），不展示文本，结束或失败约 1 秒后自动消失；开始与结束各响一个短提示音（沿用闪电说音色），录音中按 Esc 取消，120 秒自动结束。上屏用剪贴板 + ⌘V 并恢复剪贴板原内容；「识别后整理文本」默认关闭，开启后先用 `deepseek-flash` 去掉口语词、纠错与断句，整理失败回退原文；最终上屏文本去掉句末标点（保留句中与引号内非末尾标点）。录音自动跟随系统默认输入；若默认输入是蓝牙耳机则改用内置麦克风（输出仍走系统默认，避免把耳机切入 HFP 通话模式弹出音量提示框）。录音与文本只在内存，不落盘、不留历史；转写失败不粘贴、不重试。需要麦克风与辅助功能权限（偏好 section 常驻显示状态与「去开启」）；凭据为偏好面板「语音输入」section 里独立的 DeepSeek API Key 与接口地址（留空地址用官方默认，存 UserDefaults、明文），不读 `config.toml`，与余额侧共用凭据及 Provider 停用开关均无关；未填独立 Key 时不能启用并说明原因（ADR-0025）。
- 错误降级永不空白：`config.toml` 不可读 / 非法时菜单栏显示 `?kimi`；单个 Provider 缺配置、缺凭据或请求失败时显示 `⚠︎配置` / `⚠︎凭据`；「自动」解析不出 Provider 时显示 `⚠︎模型`，解析到已停用的 Provider 时显示 `⚠︎停用`。下拉菜单给出可照抄去改配置的中文说明。

## 清理 session 文件

菜单里的 `清理 session 文件…` 是 app **唯一的破坏性操作**，机制是直接删文件系统 + 受控写 `~/.kimi-code/projects.json`（不走 kimi-code 的本地 HTTP 接口，也不 shell-out 任何外部进程）。点击后的流程是：后台扫描 → 弹出预览（相当于脚本的 dry-run，分别列出**将被删除**的会话与**将被注销**的空工作区）→ 点「确定」才真删 / 真注销、点「取消」什么都不做 → 再弹结果，并触发一次完整刷新。

保留策略是**合取**（三条全部成立才删），参数在偏好面板里：

| 参数 | 默认 | 范围 | 含义 |
|---|---|---|---|
| 工作区保留数 | 3 | 0…10 | 每个工作区保留最近 N 个会话；`0` = 不保留名额（30 分钟保护与保留天数仍生效） |
| 保留天数 | 7 | 0 / 3 / 5 / 7 / 30（`0` = 不限） | 只删除最后更新早于 N 天的会话 |

另有写死的 30 分钟活跃保护（最近 30 分钟内更新过的一律不删）——它是磁盘上唯一能近似「这个会话正在被写」的信号，因此不进偏好设置。

一次清理会一并处理：

1. 会话目录；
2. `server/events/session_*.jsonl` 里不对应任何现存会话的孤儿事件流；
3. `session_index.jsonl` 里指向已消失目录的行；
4. `file-history/<桶>` 里目录已不存在的账本条目；
5. **空工作区**：一个注册工作区在本次删除后所有 alias bucket（含 `additional_dirs`）都没有会话目录时，从 `projects.json` 注销（同 root 的全部项目条目一起移除，id 写进 `deleted_project_ids`），并回收它的空 bucket 与空 `file-history` 账本。root 目录本身不删；重新打开该文件夹可恢复注册。
6. **无主附件**：`~/.kimi-code/files/` 里没有任何现存会话引用的附件（聊天里粘贴 / 拖入的截图与图片），并从 `file/index.json` 摘掉对应条目。判据是「扫现存会话的 `wire.jsonl` / `media/meta` / `tasks` 输出等文本，出现过 `f_<id>` 才算有主」，再叠加一道 30 分钟保护（刚粘贴、日志还没落盘的不删）。只被本次删除的会话引用的附件也会一起回收；索引缺失 / 损坏时整轮跳过、只报原因。会话内 `media/` 的副本随会话目录一起删，不单独处理。

逐项 best-effort（一个删不掉不影响其余的，失败路径在结果弹窗里上报）。`__global__.jsonl` 永不删；`server/instances/`、`server.token`、`mcp.json`、`search-index/`、`sessions/.index-cache/`、`sessions/.index-dirty/`、`workspace-trust/`、`config.toml` 一律不碰。`projects.json` 只在第 5 步受控读写：有改动才写，`.tmp` 原子替换，且 apply 前重新读取、只注销「此刻仍为空」的工作区；文件缺失 / 损坏 / `schema_version` 高于 2 时跳过工作区移除，绝不重建。`session_index.jsonl` 同理，有改动才写、原子替换。`file/index.json` 只在第 6 步受控改写：先改索引再删 blob（索引写失败就整轮放弃，不留指向空文件的条目），保留未知字段。三个文件都**不生成 `.bak` 备份**。

**Kimi Code 桌面端运行时只会删会话**（避免与它的整文件重写竞争）：跳过工作区注销与附件回收，**不写** `projects.json` / `file/index.json`，预览与结果都会说明「退出后再次清理」。desktop 监听 `projects.json`，空工作区通常会自动从侧边栏消失；renderer 缓存未刷新时等一次 session resync 或重启 Kimi Code。

**删除与注销不可撤销**（不进废纸篓、没有 undo，写盘也不留备份；附件删掉后，即使会话还在，那条消息的附件也打不开）。决策与取舍见 `docs/adr/0007-session-cleanup-in-app.md`、`docs/adr/0009-empty-workspace-cleanup.md`、`docs/adr/0015-attachment-cleanup.md` 与 `docs/adr/0017-no-cleanup-backups.md`。

## 支持的 Provider

| Provider | 展示内容 | 端点 |
|---|---|---|
| `DeepSeek` | 账户余额（CNY，形如 `¥65.92`） | `GET https://api.deepseek.com/user/balance` |
| `OpenCode Go` | 5h / 7d / 月度窗口已用百分比 | `GET https://opencode.ai/zen/go/v1/usage` |
| `CommandCode` | 5h / 7d / 月度窗口已用百分比（纯百分比，不显示美元） | `GET https://api.commandcode.ai/alpha/billing/credits` 等三个端点 |
| `Kimi` | 开放平台可用余额（CNY，形如 `¥49.59`） | `GET https://api.moonshot.cn/v1/users/me/balance` |

四个都用 `Authorization: Bearer <api_key>`，超时 10 秒。`DeepSeek` / `OpenCode Go` 的 `base_url` 若在 `config.toml` 里配了则以它为准（去掉尾部 `/` 后拼接路径）；非 HTTPS 或不带 host 的值会被忽略并回退到上表的官方默认地址。**`Kimi` 不适用这条**：地址写死国内站 `api.moonshot.cn`，`base_url` 一律不读——响应里没有 currency 字段，币种由站点隐含（`api.moonshot.cn` = CNY，`api.moonshot.ai` = USD），本 app 只服务国内站。

`OpenCode Go` 的 `base_url` 允许按 **OpenAI 兼容地址**写（`https://opencode.ai/inference/go/openai/v1`，kimi-code 里常见）：配额接口挂在产品路径下，拼接 `/usage` 前会先摘掉 `openai` 段，实际请求 `…/inference/go/v1/usage`；直接拼会得到 404。老写法 `https://opencode.ai/zen/go/v1` 行为不变。

`CommandCode` 的配额取自三个**未公开**的 `/alpha/*` 端点（`billing/credits`、`billing/subscriptions`、`usage/summary`），并发请求：`billing/credits` 失败整段报错，另两个失败只影响月度窗口——`usage/summary` 缺失时月度行退化成 `月度 · 用量统计不可用`，`billing/subscriptions` 缺失时月度条仍显示但没有重置倒计时。三处刻意的处理（决策见 `docs/adr/0019-command-code-alpha-quota.md`）：窗口上限**随所用模型浮动**（实测 $70 额度模型为 5h `14` / 7d `35`），一律用响应里的 `cap` 算百分比；月度窗口服务端不下发，额度由「剩余 + 本账期已花」推导；全局 `limited` 不是限流信号，只认每个窗口自己的 `exceeded`。`/alpha/*` 挂在裸域名下，`base_url` 若写成 OpenAI 兼容地址（`…/provider/v1`）会先摘掉该后缀再拼接。菜单栏 logo 由 `Tools/make-provider-logo.swift` 从官方图标提取白色线条生成（直接拷官方 PNG 会渲染成实心方块）。

`Kimi` 展示的 `data.available_balance` = 现金 + 代金券，就是「还能不能调用推理 API」的那个数：`≤ 0` 时该行会追加 ` ⚠`。`code != 0`、`status != true`、`data` 缺失或三个余额字段（`available_balance` / `voucher_balance` / `cash_balance`）任一不可解析都判为 `响应解析失败`，绝不展示凭空的 `¥0.00`。凭据来源见下「`Kimi` 的凭据例外」。

## 凭据

余额 / 配额侧凭据**只读** kimi-code 自己的 `~/.kimi-code/config.toml`，取 `[providers.<段名>]` 段里的内联 `api_key`；不读 Keychain、不解析 `api_key_env`。对 `config.toml` 的写回仅限两个本地代理开关对应的受控键：`[providers.CommandCode].base_url`（ADR-0021）与 `[services.moonshot_search].base_url` / `[services.moonshot_fetch].base_url`（ADR-0023）。凭据来源的例外是 `Kimi`（见下）。语音输入不用这两处，而是偏好面板里独立的 DeepSeek API Key 与接口地址（存 UserDefaults、明文，ADR-0025）；除此之外本 app 没有自己的凭据存储。

```toml
default_model = "OpenCode Go/deepseek-v4.1-flash"

[providers.DeepSeek]
base_url = "https://api.deepseek.com"
api_key = "sk-..."

[providers."OpenCode Go"]     # 段名含空格，TOML 里需要加引号
base_url = "https://opencode.ai/zen/go/v1"
api_key = "sk-..."
```

- 段名逐字使用（`DeepSeek`、`OpenCode Go`），它同时是配置键与菜单 section 的标题。
- `api_key` 为空 / 全空白视为没有凭据；段里只写了 `api_key_env` 时视为凭据不可解析（菜单里会说明原因）——Finder 启动的 GUI app 不继承用户 shell 环境，读环境变量不可靠。
- 该文件不存在、无权限或 TOML 非法时，菜单栏降级为 `?kimi`。

### `Kimi` 的凭据例外

`Kimi` 是唯一**不读 `[providers.*]`** 的 Provider：它的凭据来自 kimi-code 内置工具服务段 `[services.moonshot_search]`，缺失时回退 `[services.moonshot_fetch]`——也就是 Kimi Code 里配 Moonshot 联网搜索 / 抓取工具用的那把开放平台 key（`sk-…`，与 Kimi Code 控制台的 `sk-kimi-…` 不是一套）。**不需要**为此新增 `[providers.Kimi]` 段：

```toml
[services.moonshot_search]    # kimi-code 内置工具服务段，本 app 只读它的内联 api_key
base_url = "https://api.moonshot.cn/v1"
api_key = "sk-..."
```

- 新增 Kimi 支持本身不需要改任何配置（`config.toml` 的受控写入仅限两个本地代理开关的键，见上）。
- 这把 key 每次刷新（30 / 60 / 120s）随 `Authorization: Bearer` 发往 `https://api.moonshot.cn` 一次，仅此一个用途。
- 代价是与内置搜索 / 抓取工具段耦合：改动或删除该 `api_key` 会让余额一并降级为 `⚠︎凭据`，菜单里给出具体原因（段不存在 / `api_key` 为空 / 只写了 `api_key_env`）。
- 这一例外记录在 `docs/adr/0008-kimi-balance-scope-and-currency.md`。

## 用量数据来源

token 消耗来自 kimi-code 的会话记录：`~/.kimi-code/sessions/<workspace>/<session>/agents/<agent>/wire.jsonl` 里的 `usage.record` 行；请求次数来自 `step.begin`，性能观测来自 `step.end`。

- **不区分 Provider 与模型**：只读记录的 `time`、`usage` 四个计数、`step.begin` 的发起标记与 `step.end` 的耗时字段，`model` 字段完全不被读取。所有记录（含不匹配任何 Provider 的模型标识）都计入同一份合计（决策见 `docs/adr/0006-combined-usage.md` / `0014-today-usage-and-recent-performance.md`）。
- 每条 `usage.record` 是**单次调用的增量**，直接求和，不做差分；`step.end` 的 `usage` 与 `usage.record` 重复，**只取耗时 / 输出量算速度，不并入 token 合计**。
- 读取是增量的：进程内维护每个文件的读取游标，每次只读自上次以来追加的字节；保留窗口为**本机时区当日零点**。游标不落盘，进程重启后首次刷新做一次全量。
- 聚合出「今日」token / 请求，以及今日最近 10 次成功调用的 pooled 输出速度与首字延迟；两者都是全部会话的合计。

## 编译与运行

```bash
# 编译 + 复制 Resources + 拼 .app + ad-hoc 签名（固定指定要求，权限跨构建保留）
./build.sh

# 启动
open build/kimi-companion.app

# 或：直接跑可执行文件
./build/kimi-companion.app/Contents/MacOS/kimi-companion
```

`make build` / `make run` / `make test`（跑自检）/ `make clean` 也可用。需要 debug 编译：`CONFIG=debug make build`。

## 自检

```bash
swift run kimi-companion --self-check
```

输出 `[self-check] OK (全部通过)` 即表示全部断言通过（余额与配额的响应解码、格式化、用量合并口径与去重、增量读取契约、tick 状态机、自动模式解析与跟随、Provider 启用开关、菜单与状态栏渲染、休眠守护路径、清理策略与产物修剪）。**不做任何真实网络请求**，也不触碰真实 UI。

## 切换菜单栏展示的 Provider

打开下拉菜单 →「菜单栏显示 ▸」→ 选中「自动」、`DeepSeek`、`OpenCode Go`、`CommandCode` 或 `Kimi`（当前项带 ✓）。

- 选中的 Provider 的 section 会移到下拉菜单**最上面**（其余保持 DeepSeek → OpenCode Go → CommandCode → Kimi 的相对顺序），下次打开菜单即可看到。「菜单栏显示 ▸」子菜单本身仍按固定顺序排列，不跟着置顶（否则每次点完条目都会跳位）。
- 选择会持久化到 UserDefaults，重启后保持。
- **首次运行**时按 `config.toml` 的 `default_model` 前缀推导一次初值（推导不出则用 `DeepSeek`）；此后由你的显式选择（或「自动」模式）决定。
- 「自动」模式每个刷新周期按 `default_model` 重新解析，在 kimi-code 里换了默认模型后菜单栏会跟着换；解析不出（未设置、或指向本 app 不支持的 Provider，例如 first-party `managed:kimi-code`）时菜单栏显示 `⚠︎模型`，菜单里给出未匹配的前缀，**不会**退回某个 Provider 顶替。解析到已停用的 Provider 时显示 `⚠︎停用`，同样不换源。选任一 Provider 即退出自动。
- 某个 Provider 抓取失败**不会**把菜单栏自动切到其他 Provider；菜单栏只会显示失败短标签，其他 Provider 的 section 仍然正常显示自己的数据。
- 「菜单栏显示 ▸」只列**已启用**的 Provider；停用项要回偏好设置重新打开。

## 启用 / 停用 Provider

偏好面板的「Provider」小节为每个受支持 Provider 提供开关，默认全开。关闭后：

- 不再抓取它的余额 / 配额，也不做凭据检查（全部关闭时一条 Provider 请求都不发）；
- 下拉菜单里它的 section、「菜单栏显示 ▸」里的条目一并消失；
- 关掉当前展示的那个时，菜单栏立即改选第一个仍启用的 Provider；全部关闭时显示 `—`；
- 重新启用后立即抓一次余额；重启后停用集合保持不变；
- **今日用量与最近 N 次性能不受影响**——它们是全部会话的合并口径，不按 Provider 拆分。

决策见 `docs/adr/0020-provider-enablement.md`。

## 已知限制

- **没有成本 / 消费数据**：本地只有 token 计数（输入、输出、缓存创建、缓存读取）与 DeepSeek / Kimi 的账户余额，没有任何价格表或账单数据，因此菜单里不显示「花了多少钱」。
- **first-party kimi-code 账号有意不支持**：`managed:kimi-code` 段的 `api_key` 恒为空、走 OAuth，且本地 `oauth/usage` 端点只覆盖该账号本身，产品上已排除。
- **`Kimi` 只支持国内站**：端点写死 `api.moonshot.cn`（币种 CNY 由站点隐含，响应里没有 currency 字段）。拿国际站（`api.moonshot.ai`）的 key 来查会得到一次响亮的 `鉴权失败 (401)`，而不是静默的错值。
- **不做 Kimi Code 订阅额度**：菜单里的 `Kimi` 余额是**开放平台账户**的可用余额（现金 + 代金券），与 Kimi Code 会员 / 订阅额度是两套账；订阅配额走未公开的 `/coding/v1/usages` 端点，不在支持范围。Kimi Code 控制台 key（`sk-kimi-…`）与开放平台 key（`sk-…`）不是一套，只有后者能查余额。
- **`Kimi` 凭据耦合内置工具段**：复用 `[services.moonshot_search]` / `[services.moonshot_fetch]` 的 `api_key`（见上「`Kimi` 的凭据例外」），改动或删除那把 key 会让余额降级为 `⚠︎凭据`。
- **runtime 覆盖不可见**：菜单栏展示的是用户显式选定的 Provider（或「自动」模式下 config 的默认模型对应的 Provider），不跟随会话内的临时模型切换。
- **不做开机自启**：没有 LaunchAgent，也不写 `~/Library/LaunchAgents/*.plist`。
- **仅本机 ad-hoc 签名**（固定指定要求为 bundle identifier，使麦克风 / 辅助功能授权跨重新构建保留；从旧签名切过来时需重新授权一次），未做 Developer ID 公证，不适合分发。
- **蓝牙耳机作为默认输入时改用内置麦克风**：为避免 macOS 把耳机从 A2DP 切到 HFP 通话模式（16 kHz 单声道、独立的 HFP 音量、系统音量提示框），系统默认输入是蓝牙设备时录音会自动改用内置麦克风，输出仍走系统默认蓝牙耳机；没有内置输入设备时才会回退蓝牙输入并出现 HFP 现象。
- **构建环境是 Command Line Tools only**：`xcodebuild` 不可用；SwiftUI 视图状态用 `ObservableObject` + `@ObservedObject`（`@State` 等宏展开的 property wrapper 在缺少 `libSwiftUIMacros.dylib` 的 CLT 环境下编不过）。
- **日志时间戳依赖时钟**：系统时钟被回拨时，增量读取会丢弃全部游标状态并退化为一次全量重扫。
- **清理不阻止 kimi-code 运行**：磁盘上没有可靠信号能判断一个会话是否正被打开着（`state.json` 没有 busy 字段、会话目录里没有锁文件），只能靠 30 分钟活跃保护缩小概率。检测到 Kimi Code 桌面端在运行时，预览里会给一行警告但不禁用「确定」；同时**跳过工作区注销与附件回收**（不写 `projects.json` / `file/index.json`、不删空 bucket / 空账本、不删 blob），退出 desktop 后再次清理即可。终端里的 CLI 检测不到。
- **空工作区消失会随 `projects.json` 的变更刷新**：desktop 监听该文件，外部改写通常会触发工作区列表刷新；若 renderer 仍有缓存，等一次 session resync 即可。

## 架构

术语表见 `CONTEXT.md`，决策记录见 `docs/adr/`：

- `0001-standalone-menubar-app.md` — 为什么必须是独立菜单栏 app（kimi-code 没有 UI 扩展点）
- `0002-credentials-from-config-toml.md` — 为什么凭据只读 `config.toml`，不做偏好面板凭据存储
- `0003-usage-attribution-by-model-prefix.md` — 为什么按 `model` 前缀归属用量（**已被 0006 取代**）
- `0004-wire-log-read-cursor.md` — wire 日志的增量读取与 Read Cursor
- `0005-menubar-provider-is-explicit.md` — 为什么菜单栏 Provider 是显式选择
- `0006-combined-usage.md` — 为什么用量是合并的一份、不再按 Provider / model 区分
- `0007-session-cleanup-in-app.md` — 为什么在 app 内直接删文件系统做清理，以及保留策略为何是合取
- `0008-kimi-balance-scope-and-currency.md` — `Kimi` 余额的范围与币种：为什么端点写死国内站、币种恒为 CNY，以及为什么凭据取自内置工具服务段而非 `[providers.*]`
- `0009-empty-workspace-cleanup.md` — 为什么允许 Keep Count = 0，以及空工作区注销的基本规则
- `0010-disable-opencode-go.md` — 为什么曾把 OpenCode Go 从 `supported` 摘掉（实现保留），以及恢复启用的方式
- `0011-deepseek-pricing-period.md` — DeepSeek 峰谷计价的菜单栏 / 菜单标记
- `0012-selected-provider-first-in-menu.md` — 为什么菜单里把选中的 Provider 置顶，而选择器子菜单保持固定顺序
- `0013-auto-menubar-provider.md` — 「菜单栏显示」的「自动」模式：跟随 `default_model`，解析失败不做兜底
- `0014-today-usage-and-recent-performance.md` — 只用今日用量 + 最近 10 次性能，删除近 5h / 12 小时桶
- `0015-attachment-cleanup.md` — 无主附件的判据、索引改写顺序与跳过条件
- `0016-empty-workspace-cleanup-projects-json.md` — 为什么注销的目标从 `workspaces.json` 换成 `projects.json`（schema v2）
- `0017-no-cleanup-backups.md` — 清理写盘为什么不再生成 `.bak` 备份
- `0018-rotate-opencode-session-header.md` — 应用内更换 OpenCode Go `x-opencode-session`（已废止，相关功能已移除）
- `0019-command-code-alpha-quota.md` — CommandCode 三窗口配额的数据来源与三处刻意处理
- `0020-provider-enablement.md` — 为什么偏好设置里要有 Provider 启用开关，以及停用 / 全停用 / 自动模式的边界
- `0021-commandcode-local-proxy.md` — CommandCode 本地反向代理：补每对话 `CommandCode-Session-Id` 与托管 `base_url`
- `0022-usage-heatmap-history-archive.md` — 用量热力图：历史每日用量与每日用量存档
- `0023-web-tools-local-proxy.md` — Web 工具本地代理：把 `WebSearch` / `FetchURL` 翻译到 DeepSeek Search / Fetch API 并托管两个 service 的 `base_url`
- `0024-voice-input.md` — 语音输入：按住触发键说话，DeepSeek 转写后写入当前输入框
- `0025-voice-input-dedicated-credential.md` — 语音输入使用独立的 DeepSeek API Key 与接口地址（偏好面板输入，存 UserDefaults）
