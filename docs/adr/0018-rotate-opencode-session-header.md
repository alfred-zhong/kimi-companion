# 0018 — 应用内更换 OpenCode Go 的 `x-opencode-session`

> **已废止**：功能「更换 OpenCode Go session 标识」已整体移除——菜单项、写 `config.toml` 的代码（`OpenCodeSessionRotator`）与 `opencodeSessionLastRotated` 持久化都不再存在；app 对 `config.toml` 的写入口只剩两个本地代理的托管键（ADR-0021 的 CommandCode `base_url`，ADR-0023 的两个 `[services.moonshot_*]` `base_url`）。本文保留为历史决策。

菜单里提供「更换 OpenCode Go session 标识」，把 `~/.kimi-code/config.toml` 的 `[providers."OpenCode Go".custom_headers]` 下的 `x-opencode-session` 换成新的 UUID。这是本 app **第一次**写 `config.toml`，范围锁死到这一个键。

## Status

已废止（Removed）：移除该功能，菜单与写盘路径均已删除。原状态：已采纳（Accepted），部分修订 [0002](0002-credentials-from-config-toml.md)：该 ADR 的「只读、绝不写回」在凭据语境下仍成立，但不再是整个文件的绝对约束。

## Context

- kimi-code desktop 通过 `[providers."OpenCode Go".custom_headers]` 给聊天请求附带 `x-opencode-session`，用来兼容 OpenCode Go 网关。当前配置里是一个写死的 UUID。
- 用户担心固定值会让后续请求变慢，希望**手动**点一下换掉（不自动轮换、不改其他字段）。对「固定值是否真的拖慢请求」没有实测结论，本轮先按用户决定实现，记录在案。
- 本项目此前对 `config.toml` 只读（ADR-0002），且清理流程把它列为「绝不触碰」。允许写入需要明确的边界与记录。
- 该值只对聊天请求有意义；余额查询（`/usage`）带不带这个 header 响应一致，本 app 的抓取逻辑不受影响。

## Considered Options

1. **只产出新值 + 让用户手工粘贴**（否决）：零风险，但不是「点一下」的体验；用户明确要按钮。
2. **给 kimi-code 提需求，让 session 值每次启动随机 / 支持环境变量**（否决）：最干净，但不在本项目控制范围内，也不能满足当下需求。
3. **本地代理，由代理替换 header**（否决）：多一个常驻进程与故障点，收益不对等。
4. **本 app 直接改 `config.toml` 的单个键**（选定）：复用已有配置，一次点击完成；风险用最小写盘面 + 原子替换 + 不备份控制。

## Decision

- 菜单项位置：OpenCode Go provider section **最下方**（余额 / 配额 / 失败行之后），标题「更换 OpenCode Go session 标识」，后缀显示「上次更换 MM-dd HH:mm」（UserDefaults，`opencodeSessionLastRotated`；从未换过不带后缀）。这是「provider section 只放余额 / 配额」的**唯一例外**。
- 纯手动触发，不自动轮换、不做定时提醒；点击不二次确认。
- 只改 `[providers."OpenCode Go".custom_headers].x-opencode-session` 一个键：
  - 文本外科手术，不重新序列化 TOML（保留注释、键顺序与未知字段）；
  - 兼容双引号 / 单引号段名与值、点号键 `custom_headers.x-opencode-session`；
  - 子表缺失但 provider 段存在 → 文件末尾追加子表；
  - provider 段缺失，或 `custom_headers` 写成内联表 → 报错，不动文件；
  - 值不是带引号的字符串 → 报错，不动文件。
- 新值：`UUID()`（v4，大写），与现有值风格一致。
- 写盘：`.tmp` + `replaceItemAt` 原子替换，保留原文件权限位，**不生成 `.bak` 备份**（ADR-0017）。写入前再读一次文件，字节与读到的内容不一致就重试，最多 3 次，仍不一致则放弃。
- 成功后：`NSAlert` 显示旧值 → 新值，新值自动复制到剪贴板，提示「若桌面端未生效，请重启 Kimi Code」。失败后：`NSAlert` 说明具体原因并明确「未做任何修改」。
- **不**自动重启 Kimi Code，也**不**发校验请求（header 只影响聊天请求，本 app 不发起）。

## Consequences

- `config.toml` 不再严格只读；「可写字段清单」只有这一项。后续若要再写别的键，必须新增 ADR 并复核与 0002 的冲突。
- kimi-code desktop 可能同时重写 `config.toml`：依靠「写前二次读 + 字节一致才落盘 + 重试」缩小竞争窗口，不做跨进程锁，也不保证 100% 不覆盖。
- 桌面端是否热加载配置未确认；因此结果文案只提示重启，不代为重启。
- 内联表形式的配置会被拒绝（必须改写成子表），这是为「不重写整份 TOML」付出的代价。
- 「固定值拖慢请求」的前提未经验证；若后续证明无关，这个按钮的存在价值仅剩「主动换标识」本身，可原样保留（无后台行为）。
