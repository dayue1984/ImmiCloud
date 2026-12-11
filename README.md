# ImmiCloud

**把 macOS 照片库单向、去重地同步到你自建的 [Immich](https://immich.app) 服务器。**
*One-way, de-duplicated sync from the macOS Photos library to a self-hosted Immich server.*

<p align="center">
  <img src="ImmiCloud/Assets.xcassets/AppIcon.appiconset/icon_512x512@2x.png" alt="ImmiCloud" width="160" height="160">
</p>

<p align="center">
  <a href="#中文">中文</a> · <a href="#english">English</a>
</p>

<p align="center">
  <a href="https://github.com/dayue1984/ImmiCloud/actions/workflows/ci.yml"><img src="https://github.com/dayue1984/ImmiCloud/actions/workflows/ci.yml/badge.svg" alt="CI"></a>
</p>

---

<a id="中文"></a>

# 中文

## 项目介绍

ImmiCloud 是一个 macOS 原生应用（SwiftUI + GRDB），把本机「照片」App 里的原始资源上传到 Immich，并用一份**本地账本**保证每个资源只上传一次。它做的事不复杂，但很挑剔：不重复、不丢、可核查、可回滚。

适合这样的场景：照片都在 iCloud 照片库里，Immich 跑在自己的 NAS 上，你希望一次性把多年照片搬过去，以后每天自动补新照片——而不是每跑一次就多出一份副本。

<p align="center">
  <img src="docs/screenshot-overview.png" alt="ImmiCloud 概览界面" width="880">
</p>

## 主要功能

| 功能 | 说明 |
| --- | --- |
| **一次上传，绝不重复** | 每个资源以 Photos local identifier 记账，成功即写入 SQLite 账本；服务器上删掉的资源不会因为「本地还在」被重新上传 |
| **内容级去重** | 对资源流式计算 SHA-256 指纹，同一张照片换名字、换相簿也只上传一次；并与服务器返回的 base64 SHA-1 校验和比对，确认服务端完整 |
| **可控的同步范围** | 起始日期过滤、排除截图、指定相簿、手动挑选资源（选择性同步） |
| **Dry Run 演练** | 只扫描、只记账、不上传，先看清会传多少再决定 |
| **账本可迁移、可快照** | 账本与配置目录可自定义（可放同步盘，但同一时间只允许一台 Mac 运行）；支持手动快照与回滚 |
| **可观察** | 概览看板、实时进度、逐条日志（落盘 2 MB 轮转）、与服务器逐项比对、冲突列表 |
| **中英双语即时切换** | 577 条词表，菜单 ⌥⌘1 / ⌥⌘2 切换，无需重启 |
| **浅色 / 深色 / 跟随系统** | 点击立即生效并记忆 |
| **凭据加密本地存储** | API 密钥存于 `credentials.enc`：AES-256-GCM，密钥由硬件 UUID + 用户名 + Bundle ID 经 HKDF-SHA256 派生；不写钥匙串、不落明文 |
| **无遥测** | 只与你填写的 Immich 地址通信 |

## 系统要求

- macOS 26.0 或更新（侧栏使用 macOS 26 起的 Liquid Glass API）
- 一台可访问的 Immich 服务器与一个 API 密钥
- 首次运行需允许应用访问「照片」

## 安装

从 Releases 下载 `ImmiCloud-<版本>.zip`，解压后把 `ImmiCloud.app` 拖进「应用程序」。

应用使用自签名（未做 Apple 公证），首次打开请在 Finder 里右键 →「打开」，或执行：

```bash
xattr -cr /Applications/ImmiCloud.app
```

## 首次使用

1. 填写 Immich 服务器地址（例如 `http://192.168.1.10:2283`）与 API 密钥，点「测试连接」。
2. 授权访问照片库，选择要同步的相簿（默认全部）。
3. 建议先打开 **Dry Run** 跑一遍，确认数量与范围无误。
4. 关闭 Dry Run，点「开始同步」。之后可开启定时同步，应用常驻菜单栏在后台增量上传。

## 工作原理

- **账本（ledger）**：SQLite（GRDB）里一条资源一行，记录指纹、上传状态、服务器资产 ID、校验和、所属会话。上传成功才落 `uploaded`；「上传成功但记账失败」只记错误、不重试，避免服务器出现副本。
- **判重**：先按 Photos local identifier 查，再按内容指纹查。指纹唯一索引冲突时显式处理属主：属主已上传就记为内容重复，未上传就释放指纹。
- **大库性能**：查询分块（800/批，低于 SQLite 绑定变量上限 32,766），`stats()` 用一次 `GROUP BY`，日志按批裁剪且上限 5,000 条，资源哈希与上传移出主线程。
- **上传**：视频先落临时文件，multipart 包体在磁盘上拼装（4 MB 分块拷贝），哈希分块流式计算，峰值内存与文件大小无关；上传任务可取消。
- **退出**：`applicationShouldTerminate` + `.terminateLater`，先做 WAL 检查点（最多等 3 秒）再退出。
- **快照**：与数据库同目录存放，后台复制；恢复时关闭并重开连接。

## 隐私与安全

- 服务器凭据只存在 `~/Library/Application Support/ImmiCloud/credentials.enc`，AES-256-GCM 加密，密钥由本机硬件信息派生，换机后需重新填写。
- 无账号体系、无遥测、无第三方上报；应用只向你填写的 Immich 地址发请求。
- 日志文件 `~/Library/Application Support/ImmiCloud/logs/immicloud.log` 只记录资源数量、状态与错误，不含密钥。
- 这是自用工具：同步会写你的照片服务器，建议先 Dry Run，并在 Immich 侧做好备份。

## 从源码构建

```bash
brew install xcodegen                     # 或用 release 二进制
xcodegen generate                         # 生成 ImmiCloud.xcodeproj（不入库）
python3 Scripts/check_strings.py --strict # 词表门禁：重复键 / 占位符 / 漏译
python3 Scripts/make_icon.py              # 可选：重出十档图标 PNG

xcodebuild -project ImmiCloud.xcodeproj -scheme ImmiCloud -configuration Release \
  -derivedDataPath build build
xcodebuild -project ImmiCloud.xcodeproj -scheme ImmiCloud -configuration Debug \
  -derivedDataPath build test
```

签名：工程未绑定开发者团队，自签即可（`CODE_SIGN_IDENTITY="ImmiCloud Local" CODE_SIGNING_REQUIRED=YES`）。打包与补图标：

```bash
Scripts/make_icns.sh build/Build/Products/Release/ImmiCloud.app   # 补全 10 档图标并重签
Scripts/build_dmg.sh                                              # 可选：出 DMG
```

版本号由 `Scripts/stamp_version.sh <基版>` 写入，格式 `<基版>-<编译日期>-<时分>`（例如 `1.0.1-20261211-1307`）；`CFBundleVersion` 是纯递增整数。

## 测试

74 项单元测试，覆盖账本安全与迁移、批量查询、指纹分块哈希、multipart 包体逐字节布局、重试策略、同步检查点与调度、Dry Run、本地化完整性。

## 目录结构

```
ImmiCloud/            # App / Core / Database / Services / Sync / UI / Utilities
ImmiCloudTests/       # 单元测试
Scripts/              # 图标生成、icns 合成、词表校验、版本戳、打包
project.yml           # XcodeGen 工程定义（.xcodeproj 由它生成，不入库）
```

## 已知限制

- 只支持从 macOS 照片库**单向**上传到 Immich，不做反向拉取。
- 「隐藏」「最近删除」中的照片不参与同步。
- 同一份账本同一时间只允许一台 Mac 运行（账本放同步盘时请注意）。
- 未做 Apple 公证，换机首次打开需右键 →「打开」。
- 冲突页的「删除服务器版本」「保留两份」只登记决定，不会自动改动服务器；「重新上传本地」会立即重传。
- 应用内帮助指南正文目前只有英文。

## 与上游的关系

本项目 fork 自 [bytePatrol/Immich-iCloud](https://github.com/bytePatrol/Immich-iCloud)，在其基础上完成了上传稳定性、内存占用、账本一致性、服务端校验、退出落盘、界面与本地化等改动，明细见 [CHANGELOG.md](CHANGELOG.md)。服务器端设备标识仍保持 `Immich-iCloud-macOS`——这是 Immich 侧的设备身份，改名会让历史上传变成孤立资源。

## 版权与许可

- 上游项目 **Immich-iCloud**，作者 Byte Patrol，MIT 许可：<https://github.com/bytePatrol/Immich-iCloud>。本仓库保留其原始版权声明。
- 本仓库的修改部分同样以 **MIT** 许可发布，见 [LICENSE](LICENSE)；再分发请保留上述署名。
- 与 [Immich](https://immich.app) 官方无隶属关系，「Immich」名称与商标归其作者所有；本项目只按公开 API 与之通信。
- 按「现状」提供，不附带任何担保。

---

<a id="english"></a>

# English

## What it is

ImmiCloud is a native macOS app (SwiftUI + GRDB) that uploads assets from the Photos library to a self-hosted Immich server and keeps a **local ledger** so every asset is uploaded exactly once. Nothing clever, just strict: no duplicates, nothing lost, everything auditable and reversible.

It is built for the common case: years of photos live in iCloud Photos, Immich runs on your own NAS, and you want one honest migration followed by quiet daily top-ups — not a fresh copy of everything on every run.

<p align="center">
  <img src="docs/screenshot-overview-en.png" alt="ImmiCloud dashboard" width="880">
</p>

## Features

| Feature | Detail |
| --- | --- |
| **Upload once, never twice** | Each asset is keyed by its Photos local identifier and recorded in a SQLite ledger on success; assets deleted on the server are not re-uploaded just because they still exist locally |
| **Content-level de-duplication** | Streaming SHA-256 fingerprint per asset, compared against the server's base64 SHA-1 checksum to confirm integrity |
| **Scoped sync** | Start-date filter, screenshot exclusion, album selection, manual per-asset selection |
| **Dry run** | Scan and record without uploading, so you can see the scope before committing |
| **Portable, snapshot-able ledger** | Config and ledger directory can be customised (e.g. kept on a synced drive — one Mac at a time); manual snapshots and restore |
| **Observable** | Dashboard, live progress, per-event log (rotating at 2 MB on disk), server diff view, conflict list |
| **Instant zh/en switch** | 577-entry string table, ⌥⌘1 / ⌥⌘2, no restart needed |
| **Light / dark / system** | Applied immediately and remembered |
| **Encrypted credentials** | API key stored in `credentials.enc`: AES-256-GCM, key derived from hardware UUID + username + bundle ID via HKDF-SHA256. No Keychain, no plaintext |
| **No telemetry** | It only talks to the Immich URL you enter |

## Requirements

- macOS 26.0 or later (the sidebar uses the macOS 26 Liquid Glass APIs)
- A reachable Immich server and an API key
- Photos access permission

## Install

Download `ImmiCloud-<version>.zip` from Releases, unzip, drag `ImmiCloud.app` into `/Applications`.

The build is self-signed and not notarised, so the first launch needs Finder → right-click → Open, or:

```bash
xattr -cr /Applications/ImmiCloud.app
```

## First run

1. Enter the Immich server URL (e.g. `http://192.168.1.10:2283`) and an API key, then "Test connection".
2. Grant Photos access and choose the albums to sync (all by default).
3. Run once with **Dry run** enabled to verify counts and scope.
4. Disable dry run and start syncing. Enable scheduled sync to keep uploading incrementally from the menu bar.

## How it works

- **Ledger**: one row per asset in SQLite (GRDB) holding fingerprint, status, server asset ID, checksum and sync session. A row becomes `uploaded` only after a successful upload; an upload that succeeds but fails to be recorded is logged as an error and never retried, so the server never receives a duplicate.
- **De-duplication**: lookup by Photos local identifier first, then by content fingerprint. When the unique fingerprint index conflicts, ownership is resolved explicitly — an already-uploaded owner marks the new row as a content duplicate, an un-uploaded owner releases the fingerprint.
- **Large libraries**: batched queries (800 per batch, under SQLite's 32,766 bound-variable limit), `stats()` in a single `GROUP BY`, event log trimmed in batches and capped at 5,000 entries, hashing and uploads off the main thread.
- **Uploads**: videos are materialised to a temp file; the multipart body is assembled on disk (4 MB chunks) and hashed with a streaming SHA-256, so peak memory is independent of file size; upload tasks are cancellable.
- **Termination**: `applicationShouldTerminate` + `.terminateLater` performs a WAL checkpoint (3 s cap) before quitting.
- **Snapshots**: stored next to the database, copied in the background; restoring closes and reopens the connection.

## Privacy and security

- Credentials live only in `~/Library/Application Support/ImmiCloud/credentials.enc`, encrypted with AES-256-GCM under a key derived from this Mac's hardware; moving to another Mac means re-entering the API key.
- No accounts, no telemetry, no third-party calls — only requests to the Immich URL you configure.
- `logs/immicloud.log` records counts, states and errors, never the key.
- Treat it as a personal tool: it writes to your photo server. Run a dry run first and keep backups on the Immich side.

## Build from source

```bash
brew install xcodegen
xcodegen generate
python3 Scripts/check_strings.py --strict
python3 Scripts/make_icon.py            # optional: regenerate icon PNGs

xcodebuild -project ImmiCloud.xcodeproj -scheme ImmiCloud -configuration Release \
  -derivedDataPath build build
xcodebuild -project ImmiCloud.xcodeproj -scheme ImmiCloud -configuration Debug \
  -derivedDataPath build test
```

Signing: the project is not tied to a developer team; a self-signed identity works (`CODE_SIGN_IDENTITY="ImmiCloud Local" CODE_SIGNING_REQUIRED=YES`). Packaging helpers:

```bash
Scripts/make_icns.sh build/Build/Products/Release/ImmiCloud.app   # complete the 10-size icns, re-sign
Scripts/build_dmg.sh                                              # optional DMG
```

`Scripts/stamp_version.sh <base>` writes `<base>-<build-date>-<hhmm>` (e.g. `1.0.1-20261211-1307`); `CFBundleVersion` stays a plain incrementing integer.

## Tests

74 unit tests covering ledger safety and migrations, batched queries, chunked fingerprint hashing, byte-exact multipart layout, retry policy, sync checkpoints and scheduling, dry run, and localisation completeness.

## Layout

```
ImmiCloud/            # App / Core / Database / Services / Sync / UI / Utilities
ImmiCloudTests/       # unit tests
Scripts/              # icon generation, icns assembly, string gate, version stamp, packaging
project.yml           # XcodeGen spec (.xcodeproj is generated, not committed)
```

## Known limitations

- One-way upload from the Photos library to Immich only — no reverse sync.
- Hidden and Recently Deleted photos are not synced.
- A single ledger may only be used by one Mac at a time (relevant if you keep it on a synced drive).
- Not notarised: right-click → Open on first launch.
- In the conflict sheet, "Delete from server" and "Keep both" record the decision only; "Re-upload local" re-uploads immediately.
- The in-app help guide is English-only for now.

## Relationship to upstream

Forked from [bytePatrol/Immich-iCloud](https://github.com/bytePatrol/Immich-iCloud). See [CHANGELOG.md](CHANGELOG.md) for what changed. The server-side device id remains `Immich-iCloud-macOS` — it is Immich's identity for this client, and renaming it would orphan previously uploaded assets.

## Licence

- Upstream **Immich-iCloud** by Byte Patrol, MIT — <https://github.com/bytePatrol/Immich-iCloud>. Its copyright notice is preserved.
- Modifications in this repository are released under **MIT** as well; see [LICENSE](LICENSE). Keep both notices when redistributing.
- Not affiliated with [Immich](https://immich.app); the name and marks belong to its authors. This app only speaks to its public API.
- Provided "as is", without warranty of any kind.
