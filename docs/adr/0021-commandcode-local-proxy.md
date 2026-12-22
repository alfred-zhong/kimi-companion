# 0021 — CommandCode 本地代理补 `CommandCode-Session-Id`

从 2026-12-23 00:00 UTC 起，CommandCode 的 Provider API 要求 GOAT / Pro / Max 的推理请求按对话带稳定的 session ID。kimi-code 官方不打算自动支持，本 app 在设置里提供一个本地反向代理，从请求体取 kimi-code 的对话标识补成 `CommandCode-Session-Id` 再转发，并把 `config.toml` 的 `[providers.CommandCode].base_url` 托管改成指向本机。

## Status

已采纳（Accepted）。扩展 [0002](0002-credentials-from-config-toml.md) / [0018](0018-rotate-opencode-session-header.md) 的 `config.toml` 可写字段清单（新区：`[providers.CommandCode].base_url` 与开启时记录代理上游）；新增本 app 第一个入站网络服务，并给「不引入 `DispatchQueue` / `actor`」的约定开一个仅限代理子系统的例外。

## Context

- CommandCode 文档（`https://commandcode.ai/docs/provider#session-id`）：`/provider/v1/{responses,chat/completions,messages}` 优先读 `CommandCode-Session-Id`，没有时回退若干 agent 自带的 session header；从 2026-12-23 00:00 UTC 起缺失返回 `400 session_id_required`（不扣费）。要求「同一对话每请求同值、下一个对话换新值」。
- kimi-code 的 `[providers.<段名>.custom_headers]` 可以静态补 header，但那样所有对话共用一个值。用户在 OpenCode Go 上验证过：共享 UUID 能用，但影响缓存并可能拖慢速度，故不采用静态值。
- kimi-code desktop 的请求构造里，`openai` / `openai_responses` 把会话标识放在请求体 `prompt_cache_key`，`anthropic` 放在 `metadata.user_id`，来源是 Chat Session 的 sessionId（同一会话稳定、换对话变化）。代理无需自己维护会话映射。
- 当前 `config.toml` 的 `[providers.CommandCode]` 是 `type = "openai_responses"`、`base_url = "https://api.commandcode.ai/provider/v1"`，`default_model` 指向 CommandCode。kimi-companion 自己的 CommandCode 配额抓取从 `base_url` 推导 `/alpha/*` 地址。
- kimi-companion 是常驻菜单栏 app（LSUIElement、不自启、无 LaunchAgent），通常一直在运行；它已经是唯一会写少量受控配置键的进程。

## Considered Options

1. **在 `custom_headers` 里写死一个 UUID**（否决）：零代码，但所有对话共享同一 session，影响缓存并可能拖慢速度（用户实测过同形态的 OpenCode Go）。
2. **等 kimi-code 官方支持**（否决）：请求已明确不做，不在控制范围内。
3. **独立的外部代理进程 / 新包（如 `cmdcode2api`）**（否决）：多一个进程、依赖与启动方式；与「纯 Swift in-process，无外部依赖，不新增 LaunchAgent」冲突。
4. **kimi-companion 内置本地反向代理**（选定）：复用常驻 app；能从请求体拿到真正的每对话标识；可一并托管配置开关。

## Decision

- **开关位置**：只在设置窗口加「CommandCode 本地代理」开关（与刷新间隔、Provider 开关、清理策略并列；开关下方可显示一行运行 / 失败状态说明），菜单栏 layout 与 provider section 不变。持久化到 UserDefaults。默认关闭。
- **监听**：代理只绑定 `127.0.0.1:48620`（固定端口，不提供端口设置项）。无鉴权——它不注入凭据，只原样转发客户端自带的 `Authorization`。开启时先起监听；绑定失败则弹窗报错、不改配置、开关不生效。
- **配置托管**：开启时把原 `[providers.CommandCode].base_url` 记为**代理上游**（UserDefaults），再用文本外科手术只改 `base_url` 为 `http://127.0.0.1:48620` + 原路径（当前即 `/provider/v1`）；`.tmp` 原子替换、保留权限位、不生成 `.bak`（沿 ADR-0017 / 0018 的写盘纪律，写前二次读校验）。弹窗提示「若 Kimi Code 未生效请重启」。关闭时：仅当当前 `base_url` 仍等于本机代理地址才还原为代理上游，否则视为用户手动改过、不动文件并停用开关。
- **启动对账 / fail-safe**：开关持久为开启时，启动先起监听，再确保配置指向代理（当前是代理上游则自动改写，已是本机地址则跳过）。任何一步失败——端口被占、配置损坏、段 / 键缺失、`base_url` 是既非代理上游也非本机地址的第三方值——都不留下「指向本机却无人监听」的配置：可还原则还原代理上游，开关落回关闭，弹窗说明。
- **路由范围**：反代代理上游 `base_url` 路径前缀下的全部请求（当前 `/provider/v1/*`，含 `/responses`、`/chat/completions`、`/messages`、`/models`）；前缀之外本地 404；即便上游配成裸域名也不转发 `/alpha/*`。路径含 `.` / `..` 段（含百分号编码）一律 400，防止前缀绕过。方法、路径、查询串、请求体、除 hop-by-hop 外的请求头（含 `Authorization`、`x-cmd-zdr`）原样转发；响应状态码、响应头与响应体逐块回传，不整包缓冲（上游读取是拉取式，不预取）；客户端断开即取消上游。为配合 `URLSession` 透明解压并重新分块，刻意剥掉请求的 `Accept-Encoding` 与响应的 `Content-Encoding` / `Content-Length`。上游用 ephemeral HTTPS `URLSession`（ADR-0004），停止时 `invalidateAndCancel`。
- **补 header 规则**：
  - 仅在请求头尚无 `CommandCode-Session-Id`（或为空）时补；已有值原样保留（未来官方支持或用户 `custom_headers` 可无缝接管）。
  - 值从 JSON 请求体抽取：先 `prompt_cache_key`，其次 `metadata.user_id`；每个候选必须是 1–256 个可打印 ASCII 字符且不是字面量 `null` / `undefined`，无效则继续看下一个候选。
  - 取不到或值不合法：**不补 header，原样转发**（由 CommandCode 判断），不生成 UUID。
- **错误透传**：上游返回的任何状态码 / 流原样透传。代理自身连不上上游（DNS / TLS / 超时 / 拒绝连接）时合成 502 / 504 错误信封：OpenAI 形态用于 `/responses`、`/chat/completions`，Anthropic 形态用于 `/messages`；文案说明是本地代理连不上上游。
- **配额抓取**：kimi-companion 的 CommandCode 配额抓取改用**代理上游**直连 HTTPS，不读被改写成 localhost 的 `base_url`（缺失记录时回退 `https://api.commandcode.ai/provider/v1`）；代理不转发 `/alpha/*`。
- **生命周期**：代理与 app 同生共死。退出 / 崩溃后配置保持指向本机，kimi-code 请求会失败；开启时弹窗警告「需保持 kimi-companion 运行」，不做登录自启、不做退出确认、不在退出时还原（ADR-0005 延续：切换只由用户动作触发）。监听 ready 后若意外失败，同样尽力还原配置、停用开关并弹窗，避免留空监听。
- **本 app 不读也不写凭据**：代理不解析 `api_key`、不查 Keychain，只透传请求头；不缓存、不写日志文件。
- **并发例外**：代理子系统允许拥有一个私有串行 `DispatchQueue` 供 `NWListener` / `NWConnection` 回调使用；其余代码继续遵守不引入 `DispatchQueue` / `actor` 的约定。

## Consequences

- kimi-code 默认模型在代理开启期间依赖 kimi-companion 常驻；app 不在时连不上 `127.0.0.1`。监听启动 / 运行期失败的还原若本身写盘失败，会保留代理上游记录并在弹窗里明确要求手动检查 `config.toml`。
- `config.toml` 可写字段清单新增 `[providers.CommandCode].base_url`（另加 UserDefaults 记录代理上游）。kimi-code 同时重写配置的竞争窗口沿用 0018 的「写前二次读 + 字节一致 + 重试」缩小，不做跨进程锁。
- 新增本地入站 HTTP 服务器、SSE 流式转发与取消、体解析；`SelfCheck` 需覆盖路由 / 抽取校验 / 头规则 / 配置手术 / 与上游 mock 的端到端流。
- 术语见 `GLOSSARY.md`：**CommandCode Session 标识**、**CommandCode 本地代理**、**代理上游**；「Session 标识」一词今后只指 OpenCode Go 的那一个。
