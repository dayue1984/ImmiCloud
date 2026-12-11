# Changelog

All notable changes to this project. Format loosely follows [Keep a Changelog](https://keepachangelog.com/); versions are stamped at build time as `<base>-<build-date>-<hhmm>`.

---

## 1.0.1 — 2026-12-11

### 中文

**首次公开发布。** 相对上游 Immich-iCloud 的改动：

**稳定性**

- 串行化 `URLSession` delegate queue 并对代理状态加锁，修复首次全量同步时偶发上传崩溃（采用上游 PR #4 的修复思路）。
- 访问受限相册、访问私有 KVC 属性时不再抛异常，失败即降级。
- 强制重传此前实际不上传（run id 未写回 `AppState.syncRunID`，`isCurrentRun` 恒假）：改为单资源上传自持 run id，结束时复位菜单栏动画。
- 上传成功但记账失败不再重试，避免服务器上出现 2–4 份副本。
- 退出改为 `applicationShouldTerminate` + `.terminateLater`，先做 WAL 检查点（最多 3 秒）再退出。
- 重复启动（`open -n`、误开第二份）时，新进程在打开账本之前就让路退出：此前它会调用 `closeOrphanedSyncSessions()`，把正在运行的那一份的同步会话标成「失败」。
- 进程若没走正常退出（崩溃、强退、被系统杀掉），下次启动会在日志里写出上次的「最后活动」，并把面包屑留档为 `runtime-state-last-unclean.txt`；同步进行中按钮禁用，连点不会起第二个同步。

**性能**

- 视频不再整份进内存：先落临时文件，multipart 包体在磁盘上拼装（4 MB 分块），SHA-256 分块流式计算，峰值内存与文件大小无关；新增 `MultipartBodyBuilder` 并做逐字节单测。
- 账本查询分块（800/批）；`stats()` 由 6 次全表 COUNT 改为一次 `GROUP BY`；`addToSelection` 改用 `INSERT OR IGNORE`；补 `status`、`creationDate` 索引。
- 日志按批裁剪、文件按大小轮转、内存事件上限 5,000 条；`LogsView` 每次渲染只过滤一次。
- 菜单栏同步动画的 timer 先 `invalidate()`，多次同步不再叠加。

**数据一致性**

- GRDB 模型改为 `MutablePersistableRecord`：此前 `insert()` 后主键恒为 nil，`updateAlbumMapping` 抛 `recordNotFound`，新建相簿的资源链接被静默跳过。
- 指纹判重与唯一索引对齐：显式处理指纹属主，属主已上传记为内容重复，未上传则释放指纹。
- 服务端校验和真正参与比对：上传时记录 Immich 返回的 base64 SHA-1（v6 迁移 `serverChecksum`）。
- 备份/恢复跟随自定义数据库路径，且恢复前后关闭并重开连接。
- 快照落在数据库同目录、后台复制、复制前先删同名文件，恢复后无需重启应用。
- `config.json` 损坏时先备份为 `config.json.corrupt-<时间戳>` 再逐字段抢救。

**安全**

- API 密钥改为加密文件 `credentials.enc`（AES-256-GCM，密钥由硬件 UUID + 用户名 + Bundle ID 经 HKDF-SHA256 派生），不再写钥匙串、不落明文；移除 `keychain-access-groups` 权限。

**界面**

- 中英双语即时切换（564 条词表，⌥⌘1 / ⌥⌘2），构建前 `check_strings.py --strict` 拦截重复键、占位符不一致与漏译。
- 外观：跟随系统 / 浅色 / 深色，立即生效并记忆。
- 侧栏改用官方 Liquid Glass（`GlassEffectContainer` + `glassEffect(.regular.tint().interactive())` + `glassEffectID`）。
- 新图标：满幅色盘 + 扁平玻璃云（1.0.3 起云体提亮、透明度上调一档，蓝色仍不偏紫）。
- 移除上游的自动更新检查，帮助文档同步改写。
- 概览页「上传进度」此前把「已阻止」（内容重复，永远不会上传）与「已忽略」也算进分母，同步全部完成后仍停在 83% 左右；改为按「可上传资源」计算，并在进度条下给出 `已上传 / 可上传` 的实数。
- 启动路径不再触碰空的 `NSApp`：`AppState` 由 SwiftUI 先于 `NSApplication` 构造，此前在测试宿主里会因强制解包 `NSApp` 直接 trap。
- 新增 GitHub Actions：推送与 PR 自动跑本地化门禁、Release 构建与 84 项测试，打 tag 时附带构建产物。

### English

**Initial public release.** Changes relative to upstream Immich-iCloud:

**Stability**

- Serialised the `URLSession` delegate queue and locked the delegate state, fixing an occasional upload crash during the first full sync (upstream PR #4's approach).
- Limited-access albums and private KVC lookups no longer throw; failures degrade instead.
- Force re-upload was a no-op (the new run id was never written back to `AppState.syncRunID`, so `isCurrentRun` was always false); the per-asset upload now owns its run id and resets the menu-bar animation.
- An upload that succeeds but cannot be recorded is logged, not retried, so the server never ends up with 2–4 copies.
- Termination moved to `applicationShouldTerminate` + `.terminateLater` with a WAL checkpoint (3 s cap).
- A duplicate launch (`open -n`, or a second copy by mistake) now steps aside before it opens the ledger. It used to run `closeOrphanedSyncSessions()` and mark the *running* copy's sync session as failed.
- A process that never exits cleanly (crash, force quit, killed by the system) leaves its last activity behind, and the next launch reports it in the log with the breadcrumb archived as `runtime-state-last-unclean.txt`. The sync buttons are disabled while a sync runs, so a double click cannot start a second one.

**Performance**

- Videos are no longer read into memory: they go to a temp file, the multipart body is assembled on disk (4 MB chunks) and hashed with a streaming SHA-256; `MultipartBodyBuilder` is covered by byte-exact tests.
- Ledger queries batched (800 per batch); `stats()` collapsed from six full-table counts into one `GROUP BY`; `addToSelection` uses `INSERT OR IGNORE`; added `status` and `creationDate` indexes.
- Event log trimmed in batches, rotated by size, capped at 5,000 entries; `LogsView` filters once per render.
- The menu-bar sync timer is invalidated before restarting, so repeated syncs no longer stack animations.

**Data integrity**

- GRDB models are now `MutablePersistableRecord`: previously the primary key stayed nil after `insert()`, `updateAlbumMapping` threw `recordNotFound`, and album links for new albums were silently dropped.
- Fingerprint de-duplication now matches the unique index: ownership is resolved explicitly — an uploaded owner marks a content duplicate, an un-uploaded owner releases the fingerprint.
- Server checksums are actually compared: uploads store Immich's base64 SHA-1 (`serverChecksum`, migration v6).
- Backup and restore follow a custom database path and reopen the connection around the swap.
- Snapshots live beside the database, are copied off the main thread, delete a same-second leftover first, and restore without an app restart.
- A corrupt `config.json` is backed up as `config.json.corrupt-<timestamp>` before fields are salvaged.

**Security**

- The API key now lives in `credentials.enc` (AES-256-GCM, key derived from hardware UUID + username + bundle ID via HKDF-SHA256) — no Keychain, no plaintext; the `keychain-access-groups` entitlement was removed.

**Interface**

- Instant zh/en switching (564 entries, ⌥⌘1 / ⌥⌘2); `check_strings.py --strict` gates duplicate keys, placeholder mismatches and missing translations before build.
- Appearance: system / light / dark, applied immediately and remembered.
- Sidebar rebuilt on the official Liquid Glass APIs (`GlassEffectContainer` + `glassEffect(.regular.tint().interactive())` + `glassEffectID`).
- New icon: full-bleed colour wheel behind a flat blue glass cloud (lighter and slightly more transparent from 1.0.3).
- Removed the upstream auto-update check and rewrote the help guide accordingly.
- The dashboard's upload progress counted blocked (content duplicates that can never upload) and ignored assets in the denominator, so a finished library sat around 83%. It now measures the uploadable set and shows `uploaded / uploadable` under the bar.
- The launch path no longer touches a nil `NSApp`: SwiftUI builds `AppState` before `NSApplication` exists, which used to trap in the test host.
- Added GitHub Actions: every push and PR runs the localisation gate, a Release build and all 84 tests; tag builds also publish the packaged app.
