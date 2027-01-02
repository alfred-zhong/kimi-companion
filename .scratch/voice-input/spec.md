# 语音输入：按住触发键说话，DeepSeek 转写后写入当前输入框

Status: ready-for-agent

## Problem Statement

用户用闪电说做语音输入，但不信任它：闪电说闭源，语音与文本的处理路径不完全由用户掌控，担心隐私泄露。用户希望有一个自己维护的语音输入工具，语音只发给自己已经配置了凭据的 DeepSeek，转写和可选整理都不经过任何其他第三方；录音与文本不落盘、不保留历史，用完即丢。

现有 kimi-companion 只能看余额 / 配额 / 用量和清理会话，没有任何语音输入能力。

## Solution

- 在 kimi-companion 里内置**语音输入**：按住**触发键**说话（默认右 ⌘，可改选右 ⌥），松开后把这段录音交给 DeepSeek 语音识别接口**转写**成文字，写入当前聚焦应用的光标处。
- 屏幕底部居中显示**录音浮层**：录音中（带计时）→ 转写中 →（整理中）→ 已上屏或失败原因；不展示文字，结束或失败后约 1 秒自动消失。
- 录音确认开始时与松开结束时各播放一个短提示音（闪电说同款音色）；误触取消、转写、整理、失败都静默。
- 偏好设置新增「语音输入」section：启用开关、触发键选择、识别后「整理」开关（默认关闭）；常驻显示麦克风与辅助功能两项权限状态及「去开启」按钮；缺权限或 DeepSeek 凭据不可用时禁止启用并说明原因。
- 「整理」开启时，转写文本先经 DeepSeek 的 `deepseek-flash` 去掉口语赘词、纠错、断句，再上屏；整理失败时回退为原文上屏。
- 最终上屏文本去掉句末标点（保留句中与引号内非末尾标点），无论是否经过整理。
- 上屏用剪贴板 + 模拟 ⌘V，随后恢复剪贴板原内容。录音和文本只在内存里，失败不粘贴、不重试，不留历史。

## User Stories

1. As a kimi-companion user, I want voice input built into kimi-companion, so that I can dictate text into any app without relying on 闪电说.
2. As a privacy-conscious user, I want my recordings sent only to DeepSeek using my own `[providers.DeepSeek]` credential, so that no third-party app or server sees my voice.
3. As a user, I want to hold down the right Command key (⌘) to speak and release it to finish, so that I can dictate with one hand.
4. As a user, I want to choose between right Command (⌘) and right Option (⌥) as the trigger key, so that I can avoid conflicts with my other apps.
5. As a user, I want right Command combined with another key (such as ⌘C) to keep working as a normal shortcut, so that enabling voice input doesn't break my existing shortcuts.
6. As a user, I want a tap shorter than 200ms of the trigger key to be ignored as an accidental touch, so that I don't send snippets by mistake.
7. As a user, I want recording to start buffering the moment I press the trigger key, so that my first words aren't lost.
8. As a user, I want to hear a start tone once recording is confirmed, so that I know the app is listening.
9. As a user, I want to hear an end tone when I release the trigger key, so that I know recording stopped and processing began.
10. As a user, I want no sound for accidental taps, cancelled recordings, or failures, so that the app stays quiet unless it is really recording.
11. As a user, I want a recording overlay at the bottom center of the screen with an elapsed timer while recording, so that I can see how long I have been speaking.
12. As a user, I want the overlay to progress through 录音中 → 转写中 → 整理中 → 已上屏 / 失败原因, so that I always know which stage my dictation is in.
13. As a user, I want the overlay to never show my dictated text, so that sensitive text isn't flashed on screen.
14. As a user, I want the overlay to appear above full-screen apps and across all desktops without stealing focus, so that I can dictate in any context without interrupting my work.
15. As a user, I want to press Esc while recording to cancel and discard the recording, so that I can abort a mistaken recording.
16. As a user, I want the recording to stop and transcribe automatically at 120 seconds, so that long monologues still succeed within the DeepSeek limit.
17. As a user, I want Chinese/English mixed speech transcribed automatically without choosing a language, so that I don't have to configure a language.
18. As a user, I want the transcribed text inserted at the cursor of whatever app is focused, so that dictation works everywhere like a keyboard.
19. As a user, I want the insertion to use the clipboard plus ⌘V and then restore my previous clipboard contents, so that it works reliably without leaving my dictated text on the clipboard.
20. As a user, I want an optional 「识别后整理文本」 switch in Preferences, off by default, so that raw transcription is the default and I opt in to cleanup.
21. As a user, when 整理 is on, I want filler words removed, speech errors corrected and sentences punctuated, so that the pasted text reads clean.
22. As a user, I want 整理 to use DeepSeek `deepseek-flash` with my existing DeepSeek credential, so that I need no extra key or model picker.
23. As a user, when 整理 fails, I want the raw transcription pasted instead, so that I still get my text.
24. As a user, I want my recording and transcript to stay in memory only, never written to disk and no history kept, so that nothing is left behind.
25. As a user, I want a failed 转写 to paste nothing, discard the audio and not retry, so that errors never produce surprise text or hidden uploads.
26. As a user, I want the overlay to show a short Chinese failure reason (such as 无网络, 鉴权失败, 超时), so that I know why nothing was pasted.
27. As a user, I want any press of the trigger key while 转写 or 整理 is still running to be ignored, so that the same text isn't pasted twice.
28. As a user, I want the 转写 text inserted as-is when 整理 is off, except trimming whitespace and trailing punctuation, so that what I said is what lands.
29. As a user, I want a 「语音输入」 section in Preferences with an enable switch, trigger-key selector and 整理 switch, so that all voice settings live in one place.
30. As a user, I want voice input settings stored in UserDefaults, so that they survive restarts and `config.toml` is not modified.
31. As a user, I want the Preferences section to always show microphone and accessibility permission status with a 「去开启」 button for whichever is missing, so that I can fix permissions without guessing.
32. As a user, I want the enable switch to refuse to turn on when either permission is missing, with the reason shown, so that voice input never half-works.
33. As a user, I want enabling to trigger the macOS microphone request and open the Accessibility pane in System Settings, so that I can grant permissions in one pass.
34. As a user, I want voice input to read the existing `[providers.DeepSeek]` `api_key` and `base_url`, so that I don't configure credentials twice.
35. As a user, I want disabling DeepSeek in Preferences to affect only the balance side, not voice input, so that the two features stay independent.
36. As a user, I want voice input to refuse to enable with a clear reason when the `[providers.DeepSeek]` section or its `api_key` is missing, so that misconfiguration is obvious.
37. As a user, I want no voice input entry in the status bar dropdown menu, so that the menu stays focused on balance and usage.
38. As a user, I want the menu bar icon to reflect recording/processing state, so that I get a second cue even if I miss the overlay.
39. As a user, I want the overlay and menu bar icon to return to idle about 1 second after the result or failure message, so that the screen stays uncluttered.
40. As a user, I want the overlay timer to count up while recording and stop when recording ends, so that the shown duration matches what was recorded.
41. As a user, I want voice input to work while kimi-companion only sits in the menu bar with no window open, so that dictation is always available.
42. As a user, I want zero network requests while idle, so that enabling voice input adds no background traffic.
43. As a user, I want the 转写 request to upload a single 16-bit PCM WAV in a multipart `file` field, so that it matches the DeepSeek ASR contract.
44. As a user, I want DeepSeek ASR errors 400/413/429/503/504 mapped to readable Chinese reasons, so that failures are actionable.
45. As a user, I want microphone permission requested only when I enable voice input, so that no surprise permission prompts appear.
46. As a user, I want text pasted exactly once after 转写 (and 整理, if enabled) completes, so that the final text lands in a single insertion.
47. As a user, I want the trigger key to work globally in any app, including full-screen apps and other Spaces, so that dictation is always available.
48. As a user, I want the start and end tones played through the system default output at system volume, so that cue volume behaves like other sounds on my Mac.
49. As a user, I want audio and text never routed through kimi-companion's local proxies or any other server, so that DeepSeek is the only recipient.
50. As a user, I want settings changes (enable, trigger key, 整理 switch) to take effect immediately without restarting, so that I can tune without relaunching.
51. As a user, I want the app to not log or store my audio, transcript or clipboard contents, so that nothing sensitive is written anywhere.
52. As a user, I want voice input to show a clear failure reason and paste nothing when the DeepSeek credential becomes unavailable at runtime, so that I know to fix `config.toml`.
53. As a user, I want the final inserted text to have no trailing punctuation mark, so that I can keep typing naturally after dictation.

## Implementation Decisions

### 范围与模块

- 在 kimi-companion 内新增语音输入能力，不引入第三方依赖、不新增磁盘文件、不新增后台服务。
- 新增一个**语音输入协调者**作为唯一编排入口，持有阶段状态机，通过端口与薄适配器交互：触发监听（全局修饰键事件）、录音器（麦克风采集）、转写客户端（DeepSeek ASR）、整理客户端（DeepSeek 模型）、上屏器（剪贴板 + ⌘V + 恢复）、提示音播放、录音浮层展示、权限查询、`SettingsStore`、时钟。
- `AppDelegate` 在启动时用真实适配器组装协调者并保持其存活；无需打开任何窗口。
- 偏好项新增到现有 `SettingsStore`（UserDefaults），不写 `config.toml`，遵守 ADR-0002 的写入键限制；运行期持久化只在 UserDefaults，遵守 ADR-0004 / 0022 的无磁盘缓存约束。
- 语音输入与 `[providers.DeepSeek]` 凭据绑定：不受偏好里 DeepSeek 停用开关影响（对齐 ADR-0020「启用开关只影响余额侧」）。
- 记录 ADR-0024 说明本功能的路径取舍；`GLOSSARY.md` 已收录**语音输入**、**触发键**、**录音浮层**、**转写**、**整理**五个术语。

### 阶段状态机

- 阶段：`idle` → `录音中` → `转写中` →（整理开启时）`整理中` → `已上屏` 或 `失败原因` → 约 1 秒后 `idle`。
- **录音中**：显示阶段文案与录音计时（`m:ss` 向上计时，上限 120 秒）；不展示文字；按 Esc 取消并丢弃本轮录音，直接回 `idle`、无提示音。
- **转写中**：录音已结束，正在请求 DeepSeek ASR；不展示文字。
- **整理中**：仅当「识别后整理文本」开启时出现；正在请求 `deepseek-flash`。
- **已上屏** / **失败原因**：显示约 1 秒后自动消失；失败文案为中文短句，映射见下。
- 转写或整理进行中再次按住触发键：直接忽略，不打断当前阶段，不排队。
- 录音到达 120 秒上限：自动结束录音并按松开流程进入转写。
- 转写结果去除首尾空白并去掉句末标点后为空：视为失败（不粘贴、不重试、显示失败原因）。
- 设置变更立即生效：关闭启用开关后触发键不再响应；改触发键后旧键立即失效；关闭整理后下一次语音输入跳过整理。

### 触发键

- 默认右 ⌘；可改选右 ⌘ / 右 ⌥，单选；已下线的其他存量键值读取时回退默认并写回自愈。
- 手势判定：按下触发键立刻开始缓冲录音；按住满 200ms 且期间未按其他键视为确认录音；期间按了其他键（成为组合键）或按住不足 200ms 松开，则取消并丢弃录音，按普通修饰键处理，全程静默、不发任何请求。
- 确认录音时播放开始提示音；松开结束录音时播放结束提示音。
- 触发监听与上屏模拟都需要辅助功能授权；录音需要麦克风授权。缺任一权限时无法开始录音（启用开关本身也被门禁挡住）。

### 录音与音频

- 麦克风采集只在**录音中**开启，自动选择输入设备：默认跟随系统默认输入；若系统默认输入是蓝牙设备则改用内置麦克风，避免蓝牙耳机切入 HFP 通话模式（系统音量提示框、单声道）；没有内置输入时回退蓝牙输入。输出设备始终跟随系统默认，不受输入设备选择影响。录音期间输入设备变化时重建采集并保留已录内容；录音数据只在内存里，不写临时文件、不留历史，轮次结束（成功或失败）即丢弃。
- 上传格式为 16 位 PCM WAV、单声道、16 kHz（符合 DeepSeek 接受的 8k–48k 采样率与 16 位 PCM WAV 要求；在 120 秒内约 3.8 MiB，低于 8 MiB 上限）。
- 不提供输入设备选择、采样率选择或音频导出；输入设备由上述自动规则决定。

### 转写（DeepSeek 语音识别）

- 端点由 `[providers.DeepSeek].base_url` 去掉尾部 `/` 后拼接 `/v1/tools/asr` 得到（现有配置 `https://api.deepseek.com` → `https://api.deepseek.com/v1/tools/asr`）。
- `POST`，`Authorization: Bearer <api_key>`，`multipart/form-data` 单个 `file` 字段；无语言参数（语种自动判断）；非流式，一次请求返回完整文本。
- 响应 JSON 读取 `text`（`duration_ms` 仅用于解码校验，不展示）。
- 不使用 DeepSeek 代理或任何本地代理，直接连 DeepSeek。
- 网络会话使用 ephemeral 配置（无 URL 缓存、无 cookie 存储、无凭据存储），避免在 `~/Library/Caches` 落盘（与 ADR-0004 约束一致）。
- 不记录请求/响应体、音频或转写文本到日志。
- 失败映射（**失败终态**，不粘贴、不重试、音频丢弃，浮层显示原因）：
  - 无网络 / 连接失败 / 非 JSON 响应 / 其他未列出状态码 → 转写失败（或对应网络原因）
  - 请求超时或 HTTP 504 → 识别超时
  - HTTP 401 / 403 → 鉴权失败
  - HTTP 400 → 音频无效
  - HTTP 413 → 音频过大
  - HTTP 429 → 请求过多
  - HTTP 503 → 服务繁忙
  - HTTP 408 → 上传超时
  - 配置段缺失 / `api_key` 为空或空白 / `base_url` 不可用 → 凭据不可用（同样不上屏）

### 整理

- 偏好开关「识别后整理文本」，默认关闭，键名与默认值由 `SettingsStore` 管理，键不存在时不写盘。
- 整理开启且转写非空时，调用 DeepSeek Responses 接口（与 `[providers.DeepSeek]` 的 `type = "openai_responses"` 一致），模型固定 `deepseek-flash`，Bearer 同 `api_key`，非流式，输入为系统提示 + 转写文本。
- 提示目标：去掉口语赘词、纠正口误/错字、断句并在句中补标点（句末不加标点），保持原意，不扩写、不翻译、不解释；只取最终文本。
- 整理失败（网络/状态码/解析/空结果）不展示失败态：**回退为原文上屏**，浮层从「整理中」转「已上屏」。
- 不做模型选择器、不做提示词/词典/风格配置。

### 上屏

- 最终文本确定后：去首尾空白并去掉句末标点（含末尾闭合引号/括号内的句末标点，保留句中与引号内非末尾标点），再保存当前剪贴板内容 → 写入最终文本 → 模拟 ⌘V 粘贴到当前聚焦应用 → 恢复先前剪贴板内容。
- 只粘贴一次；失败终态不触摸剪贴板、不粘贴。
- 整理开启时，粘贴发生在整理完成（或回退）之后。
- 不读取、不上传剪贴板内容，只为恢复而暂存。

### 提示音

- 两个短提示音（开始音与结束音）：从闪电说实际播放采集后内嵌为 16 kHz WAV，不使用系统音效。
- 开始音：确认进入录音时（按住满 200ms 且未按其他键）；结束音：松开结束录音时。
- 误触取消、转写中、整理中、失败均静默。
- 每次播放按当时的系统默认输出设备自动选择、音量跟随系统；第一版不提供单独静音开关或音量调节。

### 录音浮层与菜单栏图标

- 录音浮层：不激活（不抢焦点）的浮动面板，固定在主屏底部居中，覆盖全屏应用与所有桌面，不接收鼠标事件。
- 内容只有阶段文案与录音计时（仅录音中显示计时）；不显示文本。
- 已上屏 / 失败原因显示约 1 秒后自动消失并回到 idle。
- 菜单栏图标在录音中 / 处理中呈现对应状态，回到 idle 时恢复常规图标；不改动下拉菜单项。

### 权限与偏好设置

- 两项权限：麦克风（系统麦克风授权状态）与辅助功能（`AXIsProcessTrusted` 类查询）。
- 偏好设置新增「语音输入」section：启用开关、触发键选择器（右 ⌘ / 右 ⌥ 两个选项）、「识别后整理文本」开关；顶部常驻显示两项权限状态，缺失项旁有「去开启」按钮。
- 打开启用开关时：先触发麦克风系统请求；辅助功能则打开系统设置对应页面。缺任一权限时开关不能打开，并写明缺哪项。
- DeepSeek 凭据不可用（段缺失 / `api_key` 为空或空白）时同样不能打开启用开关并写明原因；运行期凭据变得不可用时，触发录音会在浮层显示「凭据不可用」且不粘贴。
- 偏好设置窗口需补 `NSMicrophoneUsageDescription` 文案（麦克风权限用途说明）。

## Testing Decisions

- 测试沿用 `SelfCheck` 进程级断言（`--self-check`，`make test` 等价），不引入 XCTest / Swift Testing，不做真实网络请求、不碰真实 UI 与真实麦克风。断言只覆盖外部行为、状态流转与纯函数输出，不测私有实现细节。
- 真实系统边界（HAL 音频单元录音、全局修饰键监听、`CGEvent` 模拟 ⌘V、剪贴板读写、音频播放、`NSPanel` 展示、真实网络）只各有一层薄适配器；自检用替身覆盖其上层逻辑，不验证这些系统边界的真实行为。
- Seams（按最高层优先，共四个）：
  1. **语音输入编排 seam**：以真实协调者为被测对象，注入替身触发事件源、录音器（返回 WAV 数据或失败）、转写端口、整理端口、上屏端口（记录粘贴文本与剪贴板恢复调用）、提示音端口、浮层观察者与可控时钟。
     - 覆盖：误触（<200ms、期间按其他键）无提示音/无请求/无上屏；确认（≥200ms）播开始音并进入录音中；松开播结束音并进入转写中；转写成功后上屏；整理关闭时不出现整理中、粘贴原文；整理开启时出现整理中并粘贴整理文本；整理失败回退原文；最终文本去掉句末标点（含引号内末尾标点，仅标点视为空）；转写失败不粘贴不重试并显示原因；120 秒上限自动结束转写；录音中按 Esc 取消丢弃且静默；转写/整理中重入被忽略；已上屏/失败约 1 秒后回 idle；启用关闭时触发键无响应；不支持/无效/已下线触发键值回退右 ⌘；凭据不可用时触发显示原因且不粘贴；上屏后调用剪贴板恢复；全程不暴露文件依赖（不写盘）。
     - 先例：`RefreshController` 用 Fake 源驱动的 tick 状态机测试；CommandCode / Web 工具代理协调器用 Fake 上游与替身测试开关对账。
  2. **DeepSeek 边界 seam**：
     - WAV 编码纯函数：从 16 kHz 单声道 PCM 采样生成 16 位 PCM WAV，校验 RIFF/WAVE 头、声道、位深、采样率、数据长度与 120 秒/8 MiB 约束边界。
     - 转写客户端：经 URLProtocol 替身验证真实 URLSession 客户端发出的端点（由 `base_url` 派生 `/v1/tools/asr`）、方法、Bearer 头、multipart `file` 字段；响应 `text` / `duration_ms` 解码；400/401/403/408/413/429/503/504、超时、非 JSON、空文本与网络错误的映射；凭据段缺失/空 `api_key`/`base_url` 派生。
     - 整理客户端：请求形状（Responses、`deepseek-flash`、Bearer、系统提示 + 转写文本）、输出提取、失败传播（由编排 seam 验证回退）。
     - 凭据读取：`[providers.DeepSeek]` 缺失 / `api_key` 空白时给出不可用原因；DeepSeek 在偏好中被停用时仍可读取凭据。
     - 先例：`SelfCheck+Proxy` / `SelfCheck+WebTools` 的 URLProtocol 替身验证真实 `URLSession` 客户端解码；`DeepSeekWebToolsTranslator` 的纯函数测试；`KimiConfigSource` 临时配置测试。
  3. **偏好与展示模型 seam**：
     - `SettingsStore` 新键（启用、触发键、整理开关）经临时 UserDefaults suite 测试默认值（关 / 右 ⌘ / 关）、往返读写、键不存在不凭空写盘、非法或已下线触发键值回退默认。
     - 「语音输入」偏好 section 的状态模型：两项权限状态与缺失原因、DeepSeek 凭据不可用原因、能否打开启用开关的组合判断、"去开启" 动作的目标。
     - 录音浮层展示模型：阶段到文案、计时 `m:ss` 格式化（0:00、0:07、1:59、2:00 边界）、已上屏/失败文案的约 1 秒自动消失；菜单栏图标状态映射。
     - 先例：`StatusBarPresenter.renderMenu` 展示模型测试；清理偏好与 Web 工具设置使用临时 UserDefaults suite 的测试。
  4. **录音设备选择 seam**：
     - 纯规则输入默认设备列表与候选设备（是否内置、是否蓝牙、是否有输入），覆盖默认非蓝牙跟随、默认蓝牙回退内置麦克风、无内置输入回退蓝牙输入、忽略只有输出的内置设备、无默认输入时返回空。
     - 先例：本文件其他纯函数断言（如 WAV 编码、触发键解析）。

## Out of Scope

- 本机 / 离线语音识别、DeepSeek 之外的识别服务、可配置的 ASR 端点或语言参数。
- 知识库、记忆、屏幕感知、读取聊天上下文、"帮我说"、AI 建议、会议录音、AI 对话。
- 流式识别、实时上屏、识别中间结果预览。
- 语音输入历史记录、录音回放、音频或文本落盘 / 缓存、失败重试 / 重发、草稿恢复。
- 整理模型选择器、多套提示词 / 风格 / 用户词典。
- 提示音单独静音开关、音量调节、更换音效。
- 任意组合键作为触发键、音频输入设备选择。
- 多屏定位策略（当前设备只有一块内建屏，固定在主屏底部居中）。
- 菜单栏下拉菜单中的语音输入入口。
- 修改 `config.toml`（不新增任何写入键，保留 ADR-0002 的两处 `base_url` 写入限制），不改变 Provider 停用开关语义（ADR-0020）。
- 卸载或检测闪电说本身（由用户自行处理）。

## Further Notes

- 已核实事实：
  - 本机 Apple M2、macOS 27.3.1、Command Line Tools only、Swift 6.4.4、SDK 27.3、单块内建屏；闪电说 app 已安装但当前未运行；仓库目前无任何语音 / 麦克风 / 辅助功能相关代码。
  - DeepSeek 语音识别接口：`POST https://api.deepseek.com/v1/tools/asr`，multipart `file`；16 位 PCM WAV（采样率 8000–48000）或 Ogg Opus；单/双声道（双声道只识左声道）；≤8 MiB、≤120 秒；无语言参数（自动判断 20 余种语言）；非流式；返回 `request_id` / `text` / `duration_ms`；错误 400/408/413/429/503/504；按音频时长计费（限时 0.39 元/小时）；每账号最多 50 并发。参考：https://api-docs.deepseek.com/zh-cn/guides/asr/
  - Kimi API 官方不支持 ASR / TTS。参考：https://www.kimi.com/help/kimi-api/api-model-capabilities
  - 现有 `config.toml` 的 `[providers.DeepSeek]`：`base_url = "https://api.deepseek.com"`、`type = "openai_responses"`、已配置 `api_key`；`default_model = "DeepSeek/deepseek-flash"`。
- 默认假设（实现时若需调整再改）：
  - 录音采样 16 kHz、单声道、16 位 PCM WAV；上传体积在 120 秒内约 3.8 MiB。
  - 转写请求超时与整理请求超时采用短超时（不超过 60 秒），超时归入「超时」类原因。
  - 浮层计时格式 `m:ss`（如 `0:07`）；已上屏 / 失败原因停留约 1 秒。
  - 提示音为内嵌短音（闪电说同款音色），无单独静音开关。
  - 偏好项键名：启用 / 触发键 / 整理开关三个 UserDefaults 键；键不存在时按默认值（关 / 右 ⌘ / 关）读取且不写盘。
  - 录音中切换应用或焦点变化不影响本轮；上屏目标为松开后粘贴时刻的当前聚焦应用。
- 文档：实现时写 `docs/adr/0024-voice-input.md`；按项目规范更新 `CHANGELOG.md`、`META` 与 `Resources/Info.plist` 版本；必要时更新 `AGENTS.md` 导览。`GLOSSARY.md` 已收录本功能五个术语。
- 约束：SwiftUI 代码避免 `@State` / `@StateObject` 等宏展开 API（CLT-only 构建环境）；不新增 `DispatchQueue` / `actor`（除已有代理例外）；UI 文案为中文；不写日志文件；不 shell-out 外部进程。
- Issue tracker：local markdown，本 spec 位于 `.scratch/voice-input/spec.md`。
