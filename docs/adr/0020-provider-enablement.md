# 0020 — 偏好设置里的 Provider 启用开关

每个受支持 Provider 在偏好设置里有一个开关。停用后它不参与余额 / 配额抓取、不出现在下拉菜单与「菜单栏显示」里，也不做凭据检查；今日用量是合并口径，**不受影响**。这是运行期、按用户的启停，取代「改 `ProviderID.supported` 一行再发版」这个只属于开发者的手段（[0010](0010-disable-opencode-go.md)）。

## Status

已采纳（Accepted）。修订 [0005](0005-menubar-provider-is-explicit.md) 的「菜单是 provider 选择的唯一入口」与 [0012](0012-selected-provider-first-in-menu.md) 的排序前提；废止 [0013](0013-auto-menubar-provider.md) 的「偏好面板不加开关」一句。菜单位于展示选择，开关位于配置——两者不再共用同一个入口。

## Context

- 四个 Provider 的 section 永远都在菜单里（[0005](0005-menubar-provider-is-explicit.md) / [0012](0012-selected-provider-first-in-menu.md)），每 tick 也为四家都发请求。只配了其中一两家的用户，会长期看到另外几家的 `⚠︎配置` / `⚠︎凭据`，并持续为不用的服务付网络请求与 TLS 握手。
- 此前唯一的停用方式是改 `ProviderID.supported` 再发版（[0010](0010-disable-opencode-go.md)），它服务的是「功能整体下线」，不是「这个用户不用这一家」。
- 「菜单栏显示」回答的是「看哪一家」，不是「要不要这一家」。把启停塞进那个子菜单会让一个 radio 列表同时承担两种语义，且停用项仍会占位。
- 用量是合并口径、完全不读 provider / model（[0006](0006-combined-usage.md) / [0014](0014-today-usage-and-recent-performance.md)），因此「停用某家」在用量侧没有可过滤的维度；把开关延伸到用量等于推翻 0006。
- 统计口径上必须区分三个概念：编译期「受支持」、运行期「已启用」、菜单栏「正在展示」。混用会出现「停用了却被自动模式选回来」这类状态。

## Considered Options

1. **继续只靠改源码停用**（否决）：需要重新构建发版，无法按用户配置；也无法解释「我只是没配这一家」。
2. **把启停放进「菜单栏显示 ▸」子菜单**（否决）：选择器同时表达「展示谁」与「要不要」，停用项还要占一个不可选的行；配置项应该待在偏好面板。
3. **偏好面板每个 Provider 一个开关**（选定）：配置归配置、展示归展示；菜单只列已启用项，状态没有歧义。
4. **全停用时禁止关闭最后一个**（否决）：锁住一个合法设置比显示明确的空态更意外，也逼用户先选别家才能关当前项。

## Decision

- 持久化：UserDefaults 键 `disabledProviders`（rawValue 数组，写入时排序）。**缺省 / 空数组 = 全启用**；未知 rawValue 读取时忽略，初始化不凭空写盘，等用户动开关时再收敛。
- 抓取：`BalanceSource.capture` 接收本次的已启用集合，只对它们做「凭据来源判定 → 凭据检查 → fetch」。`config.toml` 仍然每 tick 读（`default_model` 与 `?kimi` 需要），全部停用时**零 provider 请求**。
- 状态：停用即从 `AppState.balances` 丢弃该家状态；重新启用立即触发一次**仅余额**的抓取（不等下个 tick），抓完前显示 `···`。tick 途中被停用的 provider，其回包在落状态时按当时的已启用集合丢弃。
- 菜单：只渲染已启用 section，选中者仍置顶；停用项段末的「更换 OpenCode Go session 标识」一并消失。「菜单栏显示 ▸」=「自动」+ 已启用项。全停用时用一行「所有 provider 已停用，可在偏好设置中启用」替代全部 section，合并用量块照旧。
- 菜单栏标题优先级：`configMissing("?kimi") > 自动失败("⚠︎模型" / "⚠︎停用") > 显式选中项不可用("—") > 余额 > ⚠︎<短标签> > "···"`。`?kimi` 压过一切，配置是否可读不被开关掩盖。
- 显式模式：停用当前展示项时，立即改选第一个仍启用的 provider（按 `supported` 相对顺序）并写回 `selectedProvider`；一个都不剩时保持 `.selectedProvider` 不变、渲染 `—`。启动时若恢复出的选择已被停用，自愈到第一个已启用项。全部停用后再启用，改选**刚启用的那个**（连续启用以最后一次为准）。
- 自动模式：`default_model` 前缀解析**照旧**认出停用项（模型归属是事实），但展示层判定不可用 → `selectedProvider = .unknown` + `MenuBarAutoFailure.disabledProvider(pid)`，菜单栏 `⚠︎停用`，自动项后缀 `· "DeepSeek" 已停用`。不换源、不静默启用、不假装未匹配。
- 今日用量 / 最近 N 次性能不参与开关：开关只影响余额侧。
- `ProviderID.supported` 的含义收窄为「编译期实现了抓取与展示的全集」，仍是排序、前缀解析与「新增 Provider」的单一来源；用户侧启停不再改它。

## Consequences

- 新增词汇「已启用 Provider」与「停用」，必须与「受支持」「菜单栏展示」分开使用（见 `GLOSSARY.md`）。
- [0005](0005-menubar-provider-is-explicit.md) 的「抓取失败绝不切换」继续成立；但「选择只由菜单改写」不再成立，改写来源增加「偏好开关」这一用户动作。失败 / 健康度仍绝不换源。
- [0012](0012-selected-provider-first-in-menu.md) 的排序改为在已启用集合内进行；`supported` 只决定相对顺序。
- [0013](0013-auto-menubar-provider.md) 的「偏好面板不加开关」作废；自动解析到停用项时新增 `⚠︎停用`，不兜底。
- [0010](0010-disable-opencode-go.md) 的「启停一行」退化为开发者手段（例如功能整体下线），用户侧启停走偏好开关。
- 用户可能长期只看到两三个 section；这是用户自己的配置结果，不是抓取失败。`?kimi` 仍会在配置真正不可读时出现，并给出可照抄的说明。
- 菜单栏 / 菜单新增两种「没有可展示 provider」的形态：`—`（用户关掉了全部）与 `⚠︎停用`（自动模式指向被关掉的那家）。两者都不显示 logo、不追加 ☕。
- `SelfCheck` 覆盖：开关默认与持久化、非法值忽略、只抓已启用项、全停用零请求、标题优先级、菜单过滤、选择迁移与落盘、启用即抓、tick 途中停用不复活、自动模式停用 / 恢复。
