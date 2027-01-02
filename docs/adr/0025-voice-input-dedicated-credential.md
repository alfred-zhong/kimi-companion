# 0025 — 语音输入使用独立的 DeepSeek 凭据

语音输入不再读 `~/.kimi-code/config.toml` 的 `[providers.DeepSeek]`，改用偏好设置「语音输入」section 里的**独立 API Key**与**接口地址**（存 UserDefaults，明文）。未配置独立 Key 时语音输入凭据不可用，任何情况下都不回退共用 Key；余额侧与其他功能仍只读 `config.toml`，互不影响。

## Status

已采纳（Accepted）。修订 [0024](0024-voice-input.md) 里「语音输入只读 `[providers.DeepSeek]` 的 `base_url` 与内联 `api_key`」与「凭据不可用的原因来自 config.toml」两条，并作为 [0008](0008-kimi-balance-scope-and-currency.md) 里「让 app 自存 key」否决项的**语音输入专属例外**（原因见下）。Provider 账目凭据仍遵守 [0002](0002-credentials-from-config-toml.md)：本例外只覆盖语音输入，不改 `config.toml` 的写入键清单，也不开放通用「任意功能可配独立 key」的机制。运行期持久化新增两个 UserDefaults 键（`voiceInputAPIKey`、`voiceInputBaseURL`）。术语见 `GLOSSARY.md`（**语音输入**、**独立凭据**）。

## Context

- 语音输入（转写 + 整理）目前与余额侧共用 `[providers.DeepSeek]` 的内联 `api_key` 和 `base_url`。用户希望语音输入用自己的 DeepSeek API key，与 kimi-code / 余额侧共用的一份分开计费和管理。
- 项目底线是「凭据只读 `config.toml`、本 app 不持有凭据存储、不读 Keychain」，偏好面板此前也没有任何文本 / 密钥输入控件，持久化只有 UserDefaults。
- 用户在访谈里明确选的取舍：偏好面板输入、**存 UserDefaults（明文，不做混淆或加密）**、不存 Keychain；独立 Key 与独立 `base_url` 一起配置；严格独立、不回退共用、不自动迁移旧 Key；只覆盖语音输入，不改 Provider 账目凭据；不做在线连通性校验。

## Considered Options

1. **偏好面板输入 + Keychain**（否决）：更安全的存储，但用户选择 UserDefaults，且项目目前没有 Keychain 代码。
2. **偏好面板输入 + UserDefaults（选定）**：最简单，复用现有偏好持久化与设置面板；代价是密钥明文存在 app 的 plist 里，且撞上 0008 的否决记录——因此在本文明确记录为语音输入的专属例外。
3. **`config.toml` 新增只读段**（否决）：塞自定义段有被 kimi-code 上游校验或重写丢弃的风险。
4. **app 自己的独立凭据文件**（否决）：多一份磁盘文件与创建 / 权限逻辑，用户要手改文件而不想在面板里填。
5. **可选覆盖 / 缺失时回退共用 Key**（否决）：会让「独立」变成静默共用；用户要求语音输入不再使用 config 里的共用 Key。
6. **自动把旧共用 Key 复制到 UserDefaults**（否决）：只是换了存储位置继续用共用 Key，旧 Key 轮换或撤销后独立副本会悄悄失效；升级后由偏好面板提示原因让用户手填。

## Decision

- **凭据来源**：语音输入的转写与整理只从偏好设置取「独立 API Key」与「接口地址」；不再读 `config.toml` 的 `[providers.DeepSeek]` 或其他任何字段（`api_key_env` 等不再相关）。
- **严格独立**：独立 API Key 为空或全空白 → 凭据不可用，文案「未配置独立 DeepSeek API Key」；即使 `config.toml` 里存在共用 Key 也从不读取。不做自动迁移。
- **接口地址**：单独可配；留空 / 全空白回退官方默认 `https://api.deepseek.com`；非空时去首尾空白与尾部 `/`，必须是带 host 的 HTTPS 地址，否则「接口地址不是有效的 HTTPS 地址」。转写端点 `<base_url>/v1/tools/asr`、整理端点 `<base_url>/responses` 不变。
- **存储与录入**：偏好「语音输入」section 内新增「独立 API Key」（密码样式掩码输入框）与「接口地址」（普通输入框，占位显示默认地址）两行，均在**回车或失焦时**提交；提交时去首尾空白，空 / 纯空白即清除该键（从 UserDefaults 移除），读取时不存在即为空字符串且不凭空写盘。密钥明文存 UserDefaults 单键 `voiceInputAPIKey`，地址存 `voiceInputBaseURL`。
- **生效时机**：每次转写 / 整理请求前、以及协调者检查可用性与界面刷新提示时重新读取当前设置，填完 / 改完 / 清空立即生效，无需重启或切换开关。提交后立即刷新偏好 section 的可用性提示。
- **提示与门禁**：偏好面板「启用语音输入」开关在凭据不可用时仍被拦住并显示具体原因（未配置 Key / 地址不可用）；运行期触发录音失败时浮层仍显示统一的「凭据不可用」并沿用现有处理链。`VoiceCredentialIssue` 只剩 `apiKeyMissing` 与 `invalidBaseURL` 两类；`voiceInputNotice` 随可用性刷新。
- **启动对账**：启动时偏好里持久化的启用开关为开、但独立凭据不可用（升级后旧用户即属此类）→ 关闭该开关、不安装触发监听，偏好面板显示原因；不会每次按键都弹「凭据不可用」。
- **作用范围**：只替换语音输入这一个消费方；Provider 账目、余额 / 配额、Web 工具代理等继续读 `config.toml` 原渠道；不做通用凭据覆盖机制。语音输入仍与偏好里 DeepSeek 的启用 / 停用开关无关（对齐 0020）。
- **不做**：在线连通性探测或「测试连接」按钮（只校验格式）；独立子页面或弹窗；迁移旧 Key；混淆 / 加密存储。
- **测试**：`SelfCheck+VoiceInput` 的凭据断言改为基于临时 UserDefaults suite 与 `SettingsStore`：有 Key 时可用与两端点拼接、去空白与去尾斜杠、地址留空回退默认、未填 / 空白 Key 不可用（且 `config.toml` 有共用 Key 时仍不可用）、非 HTTPS / 不可解析地址、旋转与清空即时生效、与 Provider 开关无关；偏好设置断言覆盖默认空值、不写盘、往返与提交归一化 / 清除。

## Consequences

- 语音输入与余额侧彻底解耦：换、撤销共用 Key 不再影响语音输入；语音输入的费用与密钥可以单独管理。
- 升级后旧用户的语音输入会立即变为「未配置独立 DeepSeek API Key」，此前已打开的启用开关会在下次启动时被自动关闭，需要在偏好面板手填一把独立 Key 后重新打开。
- 密钥以明文存储在 app 的 UserDefaults plist 里（`~/Library/Preferences/<bundle-id>.plist`），任何能读该用户 home 目录的进程都能取到；这与 app 现有「运行期持久化只在 UserDefaults」一致，但对密钥而言比 Keychain 弱。本机多用户隔离依赖文件系统权限。
- `AGENTS.md` 底线条文相应更新：语音输入的凭据来源改为独立设置项，偏好持久化范围加上这两个键；0002 / 0008 / 0024 处仅加指向，不改写原文。
- 若将来希望复用「独立 Key」给其他功能，应另开 ADR 评审是否开放通用机制，而不是沿用本文。
