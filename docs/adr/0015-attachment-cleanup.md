# 0015 — 回收无主附件（受控改写 `file/index.json`）

一次清理除了删 session，还回收 `~/.kimi-code/files/` 里**没有任何现存会话引用**的附件 blob，并从 `file/index.json` 摘掉对应条目。这是 [0007](0007-session-cleanup-in-app.md) / [0009](0009-empty-workspace-cleanup.md) 的补充：附件仓库从「永不触碰」变成第二个受控写入对象。

## Status

已采纳（Accepted）。其中「写前备份为 `file/index.json.bak-<yyyyMMddHHmmss>`」已被 [0017](0017-no-cleanup-backups.md) 取代；其余决策继续有效。

## Context

- `~/.kimi-code/files/` 是 kimi-code 的**附件 blob 仓库**：聊天里粘贴 / 拖入的文件（截图、手机照片）以 `f_<uuid>` 命名存放，没有扩展名；元数据在 `~/.kimi-code/file/index.json`（`{ version: 1, files: [{ id, name, media_type, size, created_at }] }`）。
- 会话只在 `wire.jsonl` 里保存 `f_<id>` 引用；部分会话会在 `sessions/<桶>/<session>/media/` 复制一份副本。实测本机 63 个 blob 只有 11 个有副本，但 63 个**全部**能在某个 `wire.jsonl` 里找到 —— 副本存在与否不是「有没有主」的判据。
- 清理器此前只碰 session 目录、孤儿事件流、`session_index.jsonl`、`file-history/<桶>`、`workspaces.json`，从不读写附件仓库。于是删掉会话后附件与索引条目永久留在盘上，仓库只增不减（实测 63 个 / 41 MB）。
- 反过来，附件是「历史消息还能不能重新打开」的字节来源：删掉 blob，仍存活的会话里那条消息就只剩引用。所以只有**确认无主**才能删。
- kimi-code desktop 会对 `file/index.json` 做整文件重写（与 `workspaces.json` 同性质），外部写入存在竞态。

## Decision

- **纳入同一次清理**：同一次扫描、同一个 Cleanup Preview、同一次确认。预览单独列一节「附件」，只有点「确定」才删。
- **判定 = 无引用 ∧ 超过保护窗**：
  - 有主 = 任一**现存**会话的文本里出现过该 id：`wire.jsonl`、`media/meta/*.json`、`tasks/*/output.log`、`*.json` / `*.jsonl` / `*.log` / `*.txt` / `*.md` / `*.ndjson`；以 id 命名的媒体文件（`media/f_<id>.png`）也按文件名计入。
  - 「现存」= 本次删除计划执行后仍存活的会话；只被待删会话引用的附件同样回收。
  - 无主之外还要求 `created_at`（缺失时回退文件 mtime）早于 30 分钟 —— 复用 `RetentionPolicy.protectMinutes`，防止「刚粘贴、wire 还没落盘」的窗口。
  - 不按 `media/` 副本判定（见 Context）；不新增 Keep Count / Retention Days / 体积上限等参数。
- **引用读不全就整轮跳过**：任一文本读取失败或会话目录枚举出错，附件阶段整体跳过并报原因。「少认一条引用」意味着多删一个附件，因此宁可这一轮不清理。
- **枚举以 `files/` 目录为准**：索引只提供原始文件名与 `created_at`。索引里缺条目不影响发现 blob（回退 mtime），但索引**缺失 / 损坏 / 不可写**时整轮跳过 —— 与 `workspaces.json` 同一纪律，绝不重建。
- **先改索引、再删 blob**：索引写失败就整轮放弃，不留下「索引里有、磁盘上没有」的条目（desktop UI 会点了才报错）。反过来 blob 删失败只会留下索引里看不到的孤儿文件，下一次扫描仍能从目录枚举里发现并补删。
- **写盘纪律**：有改动才写；写前备份为 `file/index.json.bak-<yyyyMMddHHmmss>`（同一秒追加 `-2`、`-3`…）；`.tmp` 原子替换；保留顶层未知字段与未命中条目原样不动；apply 前重读索引并只摘「此刻仍无引用」的条目。**（备份已被 0017 取代：不再生成 `.bak`。）**
- **Kimi Code desktop 运行时整轮跳过附件阶段**：不删 blob、不写 `file/index.json`，预览与结果都写「退出后再次清理」。
- **文档落点**：本篇 + 同步 `AGENTS.md` / `README.md` / `GLOSSARY.md` / `CHANGELOG.md`。

## Consequences

- **删除不可撤销**：blob 删了，即使会话还在，那条消息的附件也打不开。判定因此宁可漏删：id 只要出现在任何会话文本里就算有主 —— agent 在输出里打印过文件名也会让一个已经无用的附件被保留。
- **扫描变重**：一次扫描要读约 300 MB 的 `wire.jsonl` 文本（本机实测 163 个文件）。只在手动清理时发生、且不在主线程，不进 tick，可接受。
- **桌面端运行中功能再减一档**：与工作区注销一样，附件回收也要退出 desktop 后再清理一次。
- **索引孤儿会自愈**：blob 删除失败留下的孤儿只会在索引里消失，下一次扫描按目录枚举重新发现；索引本身损坏则不清理、只报原因。
- **会话内 `media/` 副本不单独回收**：它属于会话目录，随会话整目录删除；附件阶段只碰全局仓库。
