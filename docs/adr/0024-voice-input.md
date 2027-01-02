# 0024 — 语音输入：按住触发键说话，DeepSeek 转写后写入当前输入框

用户原先用**闪电说**做语音输入，但不信任它：闭源，语音与文本处理路径不完全由用户掌控。本 app 内置自己的**语音输入**：按住**触发键**说话，松开后把这段录音交给 DeepSeek 语音识别接口**转写**成文字，可选经**整理**再写入当前聚焦应用的光标处。录音与文本只在内存里，不落盘、不留历史。

## Status

已采纳（Accepted）。不修改 [0002](0002-credentials-from-config-toml.md) 的 `config.toml` 写入键清单（本功能只读 `[providers.DeepSeek]`）；不改变 [0020](0020-provider-enablement.md) 的 Provider 启用语义；沿用 [0004](0004-wire-log-read-cursor.md) / [0022](0022-usage-heatmap-history-archive.md) 的「运行期持久化只在 UserDefaults」约束。术语见 `GLOSSARY.md`（**语音输入**、**触发键**、**录音浮层**、**转写**、**整理**）。

## Context

- 闪电说（探未（武汉）科技有限公司）闭源、端侧优先，有本地 / 自接 / 会员三条路径；用户担心隐私泄露，希望由自己维护的常驻工具接管语音输入。
- DeepSeek 于 2026-11-13 开放语音识别接口：`POST https://api.deepseek.com/v1/tools/asr`，`Authorization: Bearer <api_key>`，`multipart/form-data` 的单个 `file` 字段；接受 16 位 PCM WAV（8000–48000 Hz）或 Ogg Opus；单 / 双声道（双声道只识左声道）；≤8 MiB、≤120 秒；无语言参数（自动判断 20 余种语言）；非流式，响应 `request_id` / `text` / `duration_ms`；错误 400 / 408 / 413 / 429 / 503 / 504。按音频时长计费。Kimi API 官方不支持 ASR / TTS。
- 现有 `config.toml` 已有 `[providers.DeepSeek]`（`base_url = "https://api.deepseek.com"`、`type = "openai_responses"`、内联 `api_key`），`default_model = "DeepSeek/deepseek-flash"`；本功能不需要新增任何凭据。
- kimi-companion 已是菜单栏常驻 app（`LSUIElement`），已有偏好设置、菜单栏图标、`SelfCheck` 自检体系。用户此前明确选择：只做 DeepSeek 云端识别（不做本地识别）、按住说话（push-to-talk）、剪贴板 + 模拟 ⌘V 上屏并恢复剪贴板、可选的「识别后整理文本」开关（默认关）、短提示音、屏幕底部居中的**录音浮层**。

## Considered Options

1. **用 macOS 本地 `SpeechAnalyzer` 识别**（否决）：用户明确选择只走 DeepSeek 云端识别，不维护第二套识别路径与语言/模型配置。
2. **接入闪电说或复用其音频资源 / 系统音效做提示音**（先否决、后采纳其音色）：用户不信任闪电说运行时，但喜欢它的提示音；闪电说不提供独立音频文件（提示音由程序内合成并原生播放），因此从它实际播放采集开始 / 结束两段短音，重采样为 16 kHz 单声道 WAV 内嵌在 kimi-companion 里，不依赖闪电说运行时，不用系统音效。
3. **流式识别 / 实时上屏**（否决）：DeepSeek 接口非流式，第一版只做按住说话、松开后一次请求、一次上屏。
4. **录音或转写文本落盘 / 保留历史 / 失败重试**（否决）：与用户隐私诉求冲突；录音与文本只在内存，失败不粘贴、不重试、不留历史、不写日志。
5. **独立进程 / 新 app / 新第三方依赖**（否决）：与「纯 Swift in-process、无外部依赖、不新增 LaunchAgent」冲突（同 0021 / 0023）；复用 kimi-companion 的常驻生命周期、偏好设置与自检。
6. **在偏好设置之外增加下拉菜单入口 / 独立窗口**（否决）：菜单保持余额与用量焦点（用户明确不要菜单入口）；设置集中在偏好设置的「语音输入」section。
7. **kimi-companion 内置语音输入（选定）**：独立协调者状态机 + 薄系统适配器，只依赖自有 DeepSeek 凭据。

## Decision

- **宿主与边界**：在 kimi-companion 内新增**语音输入**能力，不新增磁盘文件、不新增后台服务、不新增第三方依赖。功能只含**转写**、写入光标、可选**整理**；不做知识库、屏幕感知、帮我说、AI 建议、会议录音或对话。
- **触发**：**触发键**默认右 Command，可在八个单侧修饰键（左/右 Command、Option、Control、Shift）中单选，存 UserDefaults。按下立刻开始缓冲录音；按住满 200ms 且期间未按其他键才确认**录音中**；期间按了其他键（成为组合键）或不足 200ms 松开 → 丢弃并按普通修饰键处理，全程静默、不发请求。确认进入录音时响开始音，松开结束录音时响结束音；误触、取消、转写、整理、失败一律静默。录音中按 Esc 取消并丢弃本轮；到达 120 秒自动结束并进入**转写**。转写 / 整理进行中再次按住触发键直接忽略、不排队。
- **录音与音频**：麦克风采集只在录音中开启，始终跟随系统默认输入设备、不指定固定设备：每轮录音新建 `AVAudioEngine`，录音中默认输入设备变化或引擎因配置变化被停掉 / 换格式时按当前默认输入设备重建采集；16 kHz、单声道、16 位 PCM WAV（120 秒约 3.8 MiB，低于 8 MiB 上限）；数据只在内存，轮次结束即丢弃。实时采集经 `AVAudioEngine` + `AVAudioConverter` 转成 16 kHz 单声道 Int16 PCM，再封 WAV。
- **转写**：端点由 `[providers.DeepSeek].base_url` 去尾部 `/` 后拼 `/v1/tools/asr`；`POST`、`Authorization: Bearer <api_key>`、`multipart/form-data` 单个 `file` 字段（文件名 `audio.wav`、`Content-Type: audio/wav`）；无语言参数、非流式；响应读 `text`（`duration_ms` 仅参与解码校验）。不走任何代理或本地服务，直连 DeepSeek；网络会话用 ephemeral 配置（无 URL 缓存 / cookie / 凭据存储），避免落盘。结果去首尾空白并去掉句末标点后为空视为失败。`base_url` 缺失或空白时回退官方默认 `https://api.deepseek.com`，非 HTTPS 或不可解析才算 `base_url` 不可用。失败映射为中文短句终态：400→音频无效、401/403→鉴权失败、408→上传超时、413→音频过大、429→请求过多、503→服务繁忙、超时或 504→识别超时、网络错误→网络不可用、非 JSON / 其他状态码→转写失败、配置段缺失 / `api_key` 为空空白 / `api_key_env` / `base_url` 不可用→凭据不可用。失败不粘贴、不重试、音频丢弃。
- **整理**：偏好开关「识别后整理文本」，默认关闭，存 UserDefaults。开启且转写非空时，调用 DeepSeek Responses 接口（`<base_url>/responses`，与 `[providers.DeepSeek]` 的 `type = "openai_responses"` 一致），模型固定 `deepseek-flash`，Bearer 同 `api_key`，非流式，输入为系统提示 + 转写文本。提示目标：去掉口语赘词、纠正口误/错字、断句并在句中补标点（句末不加标点），保持原意，不扩写、不翻译、不解释；系统提示明确转写文本只是待整理材料，即便文本本身是提问、请求或指令也照整理规则改写，不回答、不执行、不复述提示词。只取最终文本（从 Responses 输出的 `output_text` 提取，去首尾空白，空结果或命中系统提示词片段（≥16 字）的回显视为整理失败）。整理失败（网络 / 状态码 / 解析 / 空结果）不展示失败态：回退为原文上屏。不做模型选择器、提示词、词典或风格配置。
- **上屏**：最终文本确定后保存当前剪贴板内容 → 写入最终文本 → 模拟 ⌘V 粘贴到当前聚焦应用 → 约 0.15 秒后恢复先前剪贴板内容。不管是否经过整理，上屏文本都在去首尾空白后去掉句末标点（含末尾闭合引号/括号内的句末标点，保留句中与引号内非末尾标点；转写原文同样处理，去标点后为空按转写为空处理）。只粘贴一次；失败终态不触摸剪贴板、不粘贴；不读取、不上传剪贴板内容（只暂存用于恢复）。需要辅助功能授权。
- **录音浮层与菜单栏图标**：**录音浮层**是不激活（不抢焦点）的浮动面板，固定在主屏底部居中，覆盖全屏应用与所有桌面，不接收鼠标事件；只展示阶段文案（录音中 / 转写中 / 整理中 / 已上屏 / 失败原因）与录音计时（`m:ss`，仅录音中显示），不展示文本；已上屏 / 失败原因显示约 1 秒后自动消失并回到 idle。菜单栏图标在录音中 / 处理中换成对应状态图标，回到 idle 恢复常规图标；下拉菜单项不变。
- **提示音**：开始音（确认进入录音）与结束音（松开结束录音）为内嵌的 16 kHz WAV（采集自闪电说实际播放的两段短音，约 10 KB，经 `AVAudioPlayer` 播放），每次播放按当时的系统默认输出设备新建播放器、音量跟随系统；无单独静音开关。
- **权限与偏好**：两项权限：麦克风（`AVCaptureDevice.authorizationStatus(for: .audio)` / 系统请求）与辅助功能（`AXIsProcessTrusted()`，缺权限时打开系统设置对应页）。偏好设置新增「语音输入」section：启用开关、触发键选择器（八个选项）、「识别后整理文本」开关；顶部常驻显示两项权限状态，缺失项旁有「去开启」按钮（麦克风触发系统请求或打开设置页，辅助功能打开系统设置对应页）。打开启用开关时先触发麦克风系统请求、辅助功能缺权限时打开对应设置页；缺任一权限或 DeepSeek 凭据不可用时开关不能打开并写明原因。运行期凭据变得不可用时，触发录音在浮层显示「凭据不可用」且不粘贴。偏好设置窗口补 `NSMicrophoneUsageDescription`。设置变更立即生效（关闭启用后触发键不响应；改触发键后旧键立即失效；关闭整理后下一次跳过整理）。偏好项存 UserDefaults，不写 `config.toml`；键不存在时按默认值（关 / 右 Command / 关）读取且不写盘。
- **与 Provider 停用开关的关系**：语音输入只读 `[providers.DeepSeek]` 的 `base_url` 与内联 `api_key`，与偏好里 DeepSeek 的启用/停用开关无关（对齐 0020「启用开关只影响余额侧」）。
- **组装**：`AppDelegate` 启动时用真实适配器组装协调者并保持存活；无需打开任何窗口，空闲时不发任何网络请求。权限判断、凭据判定、阶段状态机与展示模型为纯逻辑；真实系统边界（全局触发监听、`AVAudioEngine`、`CGEvent` 模拟粘贴、剪贴板、音频播放、浮动面板、网络）各一层薄适配器。
- **测试**：沿用 `SelfCheck` 进程级断言，不引入 XCTest / Swift Testing，不做真实网络请求、不碰真实 UI 与真实麦克风。三个 seam：语音输入编排（真实协调者 + 替身端口与可控调度器）、DeepSeek 边界（WAV 编码纯函数、URLProtocol 替身验证真实 URLSession 客户端、临时配置验证凭据读取）、偏好与展示模型（临时 UserDefaults suite、权限 / 启用判定、浮层与菜单栏状态映射）。覆盖见 `SelfCheck+VoiceInput.swift`（section55–58）。

## Consequences

- 语音输入与 kimi-companion 同生共死：app 未运行时触发键不工作；偏好设置里开启后需保持 app 常驻。
- 语音与转写文本会发送给 DeepSeek（用户已选择接受），不经过其他第三方；录音与文本只驻留内存。
- 触发键监听与模拟 ⌘V 需要辅助功能权限，麦克风采集需要麦克风权限；未授权时启用开关打不开并显示缺哪项。
- 本地构建的 ad-hoc 签名把指定要求固定为 bundle identifier（而非每次构建都会变化的 cdhash），使 TCC 的麦克风 / 辅助功能授权跨重新构建保留；从旧签名切过来时需重新授权一次。
- 蓝牙耳机同时作为麦克风时，系统会把耳机从 A2DP 切到 HFP 通话模式（16 kHz 单声道、独立的 HFP 音量），提示音会走 HFP 音量并可能触发系统音量提示框，这是 macOS / 蓝牙行为。
- `Info.plist` 新增 `NSMicrophoneUsageDescription`；`SettingsStore` 新增三个 UserDefaults 键（`voiceInputEnabled`、`voiceInputTriggerKey`、`voiceInputOrganizeEnabled`）与运行期状态字段；`StatusBarController` 在录音 / 处理期间临时替换图标。
- DeepSeek 语音识别接口按音频时长计费，且单次 ≤120 秒 / ≤8 MiB；若接口契约变化（端点、字段、错误码），转写客户端与失败映射需要重审。
