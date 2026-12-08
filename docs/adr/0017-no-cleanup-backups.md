# 0017 — 清理不再保留 `.bak` 备份

清理器改写 `projects.json` / `file/index.json` / `session_index.jsonl` 前不再复制 `<文件>.bak-<yyyyMMddHHmmss>`。三个受控写入点仍遵守「有改动才写 + `.tmp` 原子替换」，只是不再留回退快照。

## Status

已采纳（Accepted）。取代 [0007](0007-session-cleanup-in-app.md) / [0009](0009-empty-workspace-cleanup.md) / [0015](0015-attachment-cleanup.md) / [0016](0016-empty-workspace-cleanup-projects-json.md) 中「写盘前备份为 `*.bak-<yyyyMMddHHmmss>`」的决策；各篇其余写盘纪律（有改动才写、原子替换、apply 前重读复审、desktop 运行中跳过）继续有效。

## Context

- 清理动作本身**不可撤销**：session 目录、事件流、附件 blob 都是直接删除，没有回收站。此前保留的 `.bak` 只覆盖三个索引 / 注册表文件，无法恢复被删数据，能回退的只是「元数据被改写前的上一版」。
- 备份是写盘的**前置条件**：备份失败就不改原文件。这让一次清理可能仅因为一个元数据文件无法复制而整段放弃，而复制本身并不提高写入的原子性。
- 每次清理（只要三个文件有改动）都会新增一个 `.bak` 文件，且清理器从不轮换或删除它们，`~/.kimi-code` 下的备份会持续累积。
- `.tmp` 原子替换已经保证写失败时原文件不变：不会出现半写、截断或部分更新。备份额外提供的只是「回到上一版内容」的能力。
- 用户明确要求不再备份。

## Decision

- **三个写入点都不备份**：`projects.json`、`file/index.json`、`session_index.jsonl` 有改动才写，先写 `.tmp` 再 `replaceItemAt` 原子替换；不再 `copyItem` 备份，也不再生成 `.bak-<yyyyMMddHHmmss>`。
- **删除备份相关机制**：`backupURL(for:now:)` 与 `timestamp(_:)` 辅助函数移除；「备份失败 → 放弃清理」的分支消失，只剩「序列化失败 / 写入失败 → 原文件不变并上报」。
- **`now` 参数收窄**：`apply(plan:now:)` 的 `now` 只再用于附件 30 分钟保护窗的判定，写盘路径不再接收时间。
- **历史备份不清理**：清理器不扫描、不删除已有的 `.bak-*` 文件（它们不在受控白名单里），需要时手工删除。
- **自检改为反向断言**：`SelfCheck` 断言清理后整棵临时数据树里不存在任何 `.bak-` 文件，替代此前「必须产生一份时间戳备份」的断言。

## Consequences

- **回退能力归零**：误注销的工作区没有旧版 `projects.json` 可对照或手工恢复；重新打开该文件夹会重新注册，但 `created_at` / `last_opened_at` 会重置。`session_index.jsonl` / `file/index.json` 被改写后同样没有快照。
- **写入失败仍然安全**：`.tmp` + `replaceItemAt` 保证失败时原文件保持不变，失败路径照常出现在结果弹窗里；只是不再有「先备份、再写」这一层。
- **不再意外阻断清理**：不会因为备份步骤失败而整段跳过工作区注销或附件回收。
- **磁盘增长更可控**：反复清理不再堆积 `.bak` 文件；历史上已存在的备份保持原地不动。
- 将来若需要「可回退的元数据改写」，应当显式设计（例如把旧版本写入独立目录并明确保留期限），而不是恢复隐式备份。
