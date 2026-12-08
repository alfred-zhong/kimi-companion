# 0016 — 空工作区清理改用 `projects.json`

清理空工作区时，注册表从 `~/.kimi-code/workspaces.json` 换成 `~/.kimi-code/projects.json`（schema v2）。这是 [0009](0009-empty-workspace-cleanup.md) 的修订：注销规则、写盘纪律与「desktop 运行中跳过」全部沿用，只替换数据源与字段名。

## Status

已采纳（Accepted）。取代 [0009](0009-empty-workspace-cleanup.md) 中「注册表是 `workspaces.json`」与「墓碑写进 `deleted_workspace_ids`」两条；0009 的其余决策继续有效。**不做旧版回退**：用户已删除 `workspaces.json`，清理器只认 `projects.json`。本篇「写前备份 `projects.json.bak-<yyyyMMddHHmmss>`」已被 [0017](0017-no-cleanup-backups.md) 取代。

## Context

- 新版 kimi-code desktop 把工作区注册表迁移到了 `~/.kimi-code/projects.json`：
  - 顶层 `{ schema_version: 2, projects: { <id>: { root, name, kind, additional_dirs?, created_at, last_opened_at } }, deleted_project_ids: [...], idempotency_keys, migration }`；
  - `workspaces.json` 只在 `projects.json` **不存在**时被读取一次用于迁移（迁移后留 `workspaces.json.pre-projects-migration-*.bak`），此后完全不读；
  - desktop 自己的「移除工作区」会删除同 root 的条目并把 id 与 alias id 写进 `deleted_project_ids`；`createOrTouch` 重新打开文件夹时清除对应墓碑；
  - `kind` 区分用户手动添加的 `managed` 与会话自动推导的 `implicit`，两者都会显示在侧边栏，都会以「暂无对话」的形式留在 0 session 状态；
  - 写盘走 `.projects-write-lock` 加锁 + 原子替换；`projects.json` 被主进程的文件监听观察，外部改写会触发 renderer 刷新（不再需要像 `workspaces.json` 那样只能等重启）。
- 实测：本仓库此前仍注销 `workspaces.json`，而该文件已经是迁移前的历史快照，清理后桌面侧边栏的空项目原地不动。用户据此提出「目录还在，想连同目录一起清理」。
- 项目条目可以有 `additional_dirs`；判定「空」时必须把这些 root 也算进去，否则主 root 没会话、附加目录还有会话的项目会被误注销。

## Decision

- **只读写 `projects.json`**：存在时作为唯一工作区注册表；缺失 / 损坏 / 形状不对 / `schema_version` 高于 2 都只报 issue、跳过工作区移除，**绝不重建**。不回退 `workspaces.json`。
- **空工作区的定义不变**：本次删除计划执行后，该 root（含 `additional_dirs`）在所有 alias bucket 里都没有 Chat Session 目录；root 目录不存在也算空。同 root 的多条记录仍算一个工作区，一起注销。**root 目录本身不删**（那是用户的项目源码目录），只删 desktop 注册条目与 `sessions/` 下的空 bucket。
- **墓碑写 `deleted_project_ids`**：注册表同 root 的条目 id、`session_index.jsonl` 里同 `workDir` 推导出的 bucket id 全部追加进去，防止 desktop 启动补录把它们重新加回来。
- **写盘纪律不变**：有改动才写；写前备份为 `projects.json.bak-<yyyyMMddHHmmss>`（同秒追加 `-2`、`-3`…，**备份已被 0017 取代**）；`.tmp` 原子替换；只替换 `projects` / `deleted_project_ids`，`schema_version`、`migration`、`idempotency_keys` 与未知字段原样保留。apply 前重新读取、只注销「此刻仍注册且仍为空」的项目。
- **`additional_dirs` 只参与判定、不参与墓碑**：附加目录属于别的 root，不能把它的 bucket id 当成本项目的 alias 写进墓碑；但它下面仍有 session 时，本项目不算空。
- **空 bucket / 空账本**：本次注销项目的 alias id，以及 `deleted_project_ids` 里仍留在磁盘上的空 bucket，继续按 0009 的规则删除。
- **desktop 运行中仍然跳过全部工作区级动作**：`projects.json` 由 desktop 加锁整文件重写，外部写入仍存在竞态；session 照删，退出 desktop 后再次清理即可。

## Consequences

- 清理后空工作区会从侧边栏消失；`projects.json` 被 desktop 监听，通常不需要重启，若 renderer 缓存未刷新，等一次 session resync 即可。
- 旧版 desktop（只读 `workspaces.json`）不再被本 app 的空工作区清理支持；需要旧版兼容时再单独加分支。
- 清理器对 `projects.json` 的 schema 更敏感：高于 2 的版本整轮跳过，避免用旧语义改写新文件。
- `workspaces.json` 从此不再出现在「受控写入」清单里；它若仍存在，只是普通的历史文件，清理器既不读也不写。
