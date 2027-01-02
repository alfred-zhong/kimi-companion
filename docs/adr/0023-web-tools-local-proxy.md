# 0023 — Web 工具本地代理：把 `WebSearch` / `FetchURL` 迁到 DeepSeek Search / Fetch API

kimi-code 内置的 `WebSearch` / `FetchURL` 走 `[services.moonshot_search]` / `[services.moonshot_fetch]` 两个服务段，协议是 Moonshot 专用格式，不能直接把 `base_url` 改成 DeepSeek 地址。本 app 在 `127.0.0.1:48621` 增加第二个本地代理，把这两个服务段的请求翻译成 DeepSeek Search / Fetch API，并托管它们的 `base_url` 指向本机。

## Status

已废止（Removed）：移除「Web 工具本地代理」功能——偏好开关、`WebToolsProxyConfigurator` / `WebToolsProxyCoordinator` / `WebToolsProxyServer` / `DeepSeekWebToolsTranslator`、`SelfCheck` 覆盖与相关 UserDefaults 键均已删除；app 不再写 `[services.moonshot_search].base_url` / `[services.moonshot_fetch].base_url`，对 `config.toml` 的写入只剩 `[providers.CommandCode].base_url`（ADR-0021）。本文保留为历史决策。原状态：已采纳（Accepted），扩展 [0002](0002-credentials-from-config-toml.md) / [0021](0021-commandcode-local-proxy.md) 的 `config.toml` 可写字段清单：新增受控写入 `[services.moonshot_search].base_url` 与 `[services.moonshot_fetch].base_url`。新增本 app 第二个入站网络服务（独立端口与 `DispatchQueue`，沿用 0021 的并发例外）。术语见 `GLOSSARY.md`（**Web 工具本地代理**、**Web 工具代理上游**、**服务地址**）。

## Context

- kimi-code desktop 的 `WebSearch` 把请求发到 `[services.moonshot_search].base_url`，请求体 `{"text_query": "<query>", "search_mode": "links"}`，带 `Authorization: Bearer <services.moonshot_search.api_key>` 与 `X-Msh-Tool-Call-Id`，只读响应 `search_results[].{title,url,snippet,date,site_name}`；`FetchURL` 把请求发到 `[services.moonshot_fetch].base_url`，请求体 `{"url": "<url>"}`，把响应体**原样当 markdown 文本**。
- `[services.*]` 的字段只有 `base_url` / `api_key` / `oauth` / `custom_headers`（另有环境变量 `KIMI_WEB_SEARCH_BASE_URL` / `KIMI_WEB_SEARCH_API_KEY` / `KIMI_WEB_FETCH_BASE_URL` / `KIMI_WEB_FETCH_API_KEY` 可覆盖）；`[providers.<名>].search_url` 走同一套 Moonshot 请求格式，也不能直接接 DeepSeek。官方文档把 `[services]` 列为改完需重启 CLI 才生效。
- DeepSeek 提供独立的 Search / Fetch API：`POST https://api.deepseek.com/v1/tools/search`（体 `{"query": "...", "count": N}`，响应 `{"type":"text","results":[{"title","url","snippet","summary","content","site_name","date","authority",...}]}`）与 `POST https://api.deepseek.com/v1/tools/fetch`（体 `{"url": "..."}`，响应 JSON `{"title","content"}`）。两者同为 Bearer 鉴权。实测：Kimi 形状的 `text_query` 打到 DeepSeek search 返回 `400 'query' must not be empty`；fetch 用 DeepSeek key 返回 200 的 `{content,title}`。
- 用户要求把 search 与 fetch 都改用 DeepSeek，不再用 Moonshot；`services.*.api_key` 预先手动复制一份 `[providers.DeepSeek].api_key` 进去（不在 app 功能里做复制）。
- `[services.moonshot_search|fetch].api_key` 换 key 之后，本 app 的 `Kimi` 余额 Provider 用同一把 key 请求 `api.moonshot.cn` 会 401；用户选择接受，自己在偏好设置里停用 `Kimi` Provider，不做代码改动。
- 本 app 已有 0021 的本地反向代理（CommandCode）与「设置开关 + 启动对账 + fail-safe」的编排形态，可直接对照。

## Considered Options

1. **只改 `base_url` + `api_key`**（否决）：协议不兼容，kimi-code 的 Moonshot 请求打到 DeepSeek 必失败（实测 400）；fetch 的 JSON 响应会被当作 markdown 原文贴给模型。
2. **独立外部代理进程 / 新包**（否决）：与「纯 Swift in-process，无外部依赖，不新增 LaunchAgent」冲突（同 0021）。
3. **本期同时支持 `[providers.<名>].search_url`**（否决）：同一套 Moonshot 格式，收益低且要拆到 provider 级别与 credential 绑定，本期只做两个固定 `[services]` 段。
4. **读 `[providers.DeepSeek].api_key` 或 `[providers.DeepSeek].base_url` 自取凭据 / 上游**（否决）：延续 0021「本 app 不读凭据、只透传 `Authorization`」的纪律；上游地址固定写死 `https://api.deepseek.com/v1/tools/{search,fetch}`（同 ADR-0008 对 Kimi 余额「地址写死」的口径），避免 `providers.DeepSeek.base_url` 被其他托管改指本机时连环出错。
5. **拆成 search / fetch 两个开关**（否决）：两个服务同生共死，一个开关和一份状态说明足够。
6. **kimi-companion 内置本地协议翻译代理**（选定）：复用常驻 app 与 0021 的编排形态。

## Decision

- **开关与默认**：只在偏好设置加「Web 工具本地代理」开关（默认关闭，持久化 UserDefaults `webToolsProxyEnabled` 与 `webToolsProxyUpstreams.search` / `webToolsProxyUpstreams.fetch`），开关下方显示一行运行 / 失败状态（不持久化）。开启时同时托管两个 service 的 `base_url`，关闭时同时还原。
- **监听**：只绑定 `127.0.0.1:48621`（固定端口，不提供端口设置）；无鉴权——代理不注入凭据，原样转发客户端自带的 `Authorization`（为空也照传，让 DeepSeek 自己报 401）。只接受 `POST /search` 与 `POST /fetch`；其他路径 404、其他方法 405、缺字段 / 非法 JSON 400，均不打上游。
- **请求翻译**：
  - search：`{"text_query","search_mode"}` → `{"query","count": 10}`（`search_mode` 丢弃；`count` 固定 10），转发到 `https://api.deepseek.com/v1/tools/search`，请求头 `Authorization`（原样）、`Content-Type: application/json`、`Accept: application/json`。
  - fetch：`{"url"}` → `{"url"}`（形状相同，仍按 JSON 重新序列化校验），转发到 `https://api.deepseek.com/v1/tools/fetch`。
- **响应翻译**：
  - search：DeepSeek `results[]` → Moonshot `search_results[]`；`title` / `url` 原样；`snippet` 优先取 `summary`（长摘要，给模型读），`summary` 为空时退回 `snippet`；非空 `date` / `site_name` 原样；其余 DeepSeek 字段（`summary`、`content`、`authority` 等）不输出。非 JSON 或异常响应回 `{"search_results":[]}`。
  - fetch：DeepSeek `{"title","content"}` → 纯文本 markdown，`content` 原样；`title` 非空时拼成 `# {title}\n\n{content}`（`content` 为空时只给 `# {title}`）；响应非 JSON 时原样透传。
  - 200 响应的 Content-Type：search `application/json; charset=utf-8`，fetch `text/markdown; charset=utf-8`。
- **错误透传**：上游非 200 状态码与错误体原样透传（402 / 401 / 403 / 404 / 429 等由 kimi-code 客户端按原始原因分类展示）；代理自身连不上上游 / 读响应失败时合成 502 / 504 的 OpenAI 形态错误信封（`proxy_upstream_unreachable` / `proxy_upstream_timeout`）。请求超时 60s、资源超时 120s。
- **配置托管**：开启时把原 `[services.moonshot_search].base_url` 与 `[services.moonshot_fetch].base_url` 记为**Web 工具代理上游**（UserDefaults），再把两键分别改为 `http://127.0.0.1:48621/search` 与 `http://127.0.0.1:48621/fetch`。文本外科手术（`TOMLBaseURLEditor`，不重新序列化 TOML、保留注释 / 键顺序 / CRLF），`.tmp` 原子替换、保留权限位、不生成 `.bak`（ADR-0017），写前二次读校验、最多 3 次重试。关闭时仅当两键仍等于本机托管地址才还原为记录的原服务地址；否则视为用户手动改过、不动文件并停用开关。弹窗提示「若 Kimi Code 未生效请重启 Kimi Code」（`[services]` 改完需重启生效）。
- **启动对账 / fail-safe**：开关持久为开启时，启动先起监听，再确保配置指向代理（已是托管本机地址则跳过）；任何一步失败（端口被占、配置损坏、段 / 键缺失、`base_url` 是既非托管本机地址也非有效 HTTPS 上游、两个 service 状态不一致——一个是本机地址另一个不是、还原失败）都按 0021 的口径处理：能还原就还原、开关落回关闭，绝不留下「指向本机却无人监听」的配置，弹窗说明。运行时监听意外失败同样尽力还原配置、停用开关并弹窗。
- **不猜原服务地址**：开启时代理按原地址推导本机地址后立即记录；若发现配置已指向本机托管地址却没有记录（例如上次还原失败后记录丢失），拒绝开启并提示「无法确认原服务地址」，不拿官方默认值顶替；关闭时无记录也不改写。
- **`[services]` 缺段 / 缺键**：只有两个 service 段都存在且各带 `base_url`、值都是带引号字符串、且都是合法 HTTPS 上游或都是托管的本地地址时才允许开启；否则报具体段名与原因、不改文件。不全量重写 TOML，不碰 `api_key` / `oauth` / `custom_headers`。
- **生命周期**：代理与 app 同生共死；退出 / 崩溃后配置保持指向本机，`WebSearch` 请求直接失败、`FetchURL` 退回 kimi-code 本地抓取器；不做退出确认、不在退出时还原（延续 0021 的取舍）。
- **测试**：`SelfCheck` 新增 section52–54 覆盖翻译层纯函数、HTTP 端到端（fake 上游）、配置托管 / 协调器 / fail-safe（含端口被占与还原失败）。

## Consequences

- kimi-code 的 `WebSearch` / `FetchURL` 在代理开启期间依赖 kimi-companion 常驻；app 不在时 search 连不上 `127.0.0.1:48621`。
- `config.toml` 可写字段清单新增 `[services.moonshot_search].base_url` 与 `[services.moonshot_fetch].base_url`（另加 UserDefaults 记录原服务地址）。
- `Kimi` 余额 Provider 与被复制成 DeepSeek key 的 `[services.*].api_key` 冲突：用户需自行在偏好设置里停用 `Kimi` Provider；停用后本 app「不支持 Kimi 余额」不改变，只是该 provider 不再抓取。
- 翻译层只覆盖 kimi-code 现用的最小字段子集；kimi-code 升级若改动请求 / 响应形状（如给 search 增加参数或开始读取结果里的其他字段），本 ADR 与翻译层需要重审。
- 新增第二个本地入站 HTTP 服务器与翻译层；`SelfCheck` 覆盖见上。
