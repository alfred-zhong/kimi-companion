# kimi-companion

macOS 13+ 菜单栏常驻 app：展示 kimi-code desktop 所用第三方 Provider（DeepSeek / OpenCode Go / CommandCode / Kimi）的余额与配额，合并统计今日 token / 请求次数与近期性能，另有 CommandCode / Web 工具本地代理、用量热力图、语音输入与 session 清理能力。

## 导览

- `docs/adr/0001-0025-*.md`：每项功能的决策、约束与缘由，动手前按编号查对应 ADR；`CONTEXT.md` 产品背景，`GLOSSARY.md` 术语。
- `Sources/kimi-companion/`：`Balance/`（Provider 抓取与凭据）、`Config/`（`config.toml` 读取与代理配置托管）、`Proxy/`（CommandCode 本机代理、Web 工具本地代理）、`VoiceInput/`（语音输入协调者、DeepSeek 转写 / 整理、录音 / 触发 / 上屏 / 提示音 / 录音浮层适配器）、`Usage/`（日志读取、聚合、每日存档、热力图）、`Cleanup/`（清理扫描与执行）、`SleepGuard/`、`UI/`（菜单栏、偏好面板、热力图窗口）、`Refresh/`（抓取编排）、`Brand/`（logo）、`Model/`；`App.swift` 与 `RefreshController.swift` 是入口与 tick 主循环。
- `SelfCheck*.swift`：进程级断言测试；`Tools/` 是图标生成脚本；`Resources/` 是资源产物。

## 底线（细节见 ADR）

- 余额 / 配额侧凭据只读 `~/.kimi-code/config.toml` 内联 `api_key`；对该文件的写入键只有 `[providers.CommandCode].base_url` 与 `[services.moonshot_search].base_url` / `[services.moonshot_fetch].base_url`（ADR-0002 / 0008 / 0021 / 0023）。
- 用量是一份合并口径，不按 provider / model 分组；无磁盘缓存，运行期持久化只在 UserDefaults（含语音输入的独立 API Key / 接口地址，明文，ADR-0004 / 0006 / 0014 / 0022 / 0025）。
- 删除与注销不可撤销，不留 `.bak` 备份；只有用户确认的清理才删文件 / 改 `projects.json` 等注册表（ADR-0007 / 0009 / 0015 / 0016 / 0017）。
- 切换菜单栏展示的 Provider 只由用户触发；Provider 启用开关只影响余额侧，今日用量与语音输入都不受影响（ADR-0013 / 0020 / 0024）。
- 语音输入的凭据只读偏好设置里的独立 DeepSeek API Key 与接口地址（存 UserDefaults 明文），不读 `config.toml`、未配置时不回退共用 Key、不自动迁移（ADR-0025）；录音、转写与整理文本只在内存，不落盘、不留历史、不写日志、失败不重试（ADR-0024）。
- 不 shell-out 上游 CLI，不写日志文件，不引入外部进程依赖。

## 构建与测试

```bash
make build   # swift build + 拼 .app + ad-hoc 签名（固定指定要求，权限跨构建保留）
make run
make test    # swift run kimi-companion --self-check（必跑）
```

- 构建环境是 Command Line Tools only：SwiftUI 视图避免 `@State` / `@StateObject` 等宏展开 API。
- 发布前：`make test` 通过、`./build.sh` 成功；按规范补 `CHANGELOG.md`，`META` 与 `Resources/Info.plist` 版本同步；改过图标设计要重新生成 `Resources/AppIcon.icns`。
