# Changelog

All notable changes to this project. Format loosely follows [Keep a Changelog](https://keepachangelog.com/); versions are stamped at build time as `<base>-<build-date>-<hhmm>`.

## 发布纪律 / Release discipline

1.5 起应用自带更新器，装在地上的版本会自己升级——所以**发版是一个对外动作，不能顺手做**。

- 每个版本是否发布，先问项目所有者，得到明确同意才打 tag、建 Release。
- 没有发布的改动，全部累积在下面的「未发布 / Unreleased」里，按主题分组，写清用户能看到的变化。
- 发布时才把「未发布」整段提成正式版本号（`## X.Y.Z — 日期`），一次写全——包括期间所有中间改动，不遗漏、不拆成几次补写。
- 打 tag 前必须：本地测试全绿、`check_strings.py --strict` 通过、Release 构建并装机自测通过。
- 一旦发布，资产保留；旧版本 Release 可以删（应用只读 `/releases/latest`），但 git tag 永久保留。

Since 1.5 the app updates itself, so shipping a release is an outward-facing act, not a side
effect of a commit. Whether to publish is always the owner's decision; unreleased work accumulates
under "Unreleased" and is written into the next version in one pass.

---

## 1.0.13 — 2026-12-22

### 中文

**失败的上传终于有个去处。** 概览页「失败」卡片可以点开：逐条列出失败原因与已尝试次数，提供「全部重试」（重新排队并立即开始同步）和「全部忽略」。同步开始时还会自动核对——素材如果已经不在照片库里（删除或在「最近删除」），结清为忽略，不再让失败数永远挂着。

**逻辑复核，修掉一批会导致数据错乱的问题：**

- 取消同步不再立刻用本进程重跑一遍（原来「取消」反而会启动一次全量同步）。
- 素材取不到数据不再被当成「处理成功」写进检查点——那会让这张照片在续跑时被永久跳过。
- 取消中的上传不再记成失败（有时服务器其实已经收下了字节，下一轮会重复上传）。
- 上传的 `deviceAssetId` 改用照片唯一标识而不是文件名：两个 `IMG_0001.JPG` 曾互相顶掉，第二张永远传不上去。
- 「忽略 / 已阻塞」的记录不再被后到的上传或失败覆盖。
- 从服务器删除前必须确认；同步运行中禁止重置账本、恢复快照、导入账本（worker 有自己的一条数据库连接，换文件会让它写进已删除的 inode）。
- 快照先校验再替换，并写到临时文件再改名——恢复失败不再毁掉现有账本。
- 同素材失败 5 次后不再每轮自动重下；「全部重试」会清零重来。
- 更新检查按版本号挑最高版本而不是按发布时间；预发布与日期 tag 不再被当成正式版；安装包除了验签名者，还校验内容封印。
- worker 的 stderr 始终被读取（否则管道写满会死锁成「永远在同步」）；SQLite 加 5 秒忙等；服务器地址不带 `https://` 也能识别；凭据保存与重置账本不再谎报成功。

**凭据与隐私：**

- 凭据密钥改为「独立密钥文件 + 本机绑定」：32 字节随机密钥在 `credentials.key`（0600），与本机硬件标识一起派生 AES-256-GCM 密钥。单拿 `credentials.enc` 解不开，两个文件一起拷到别的 Mac 也解不开。
- 读不出凭据时概览页顶部有红色横幅，不再只是日志里一行、然后每 6 小时静默跳过同步。
- 服务器填明文 HTTP 时，设置里提示 API Key 会明文传输。

**同步范围接上了：** 设置里新增「同步范围」三选一（按筛选条件 / 只同步选中的 / 选中 + 筛选条件）。「只同步选中的」不再先枚举整个图库，直接按选中标识取素材；选择性同步页会显示「选择已生效 / 同步尚未使用」。

**服务器核对：** 发现校验和不符会写入冲突记录（去重），可在「冲突」页逐条处理——从服务器删除、重新上传、两个都保留都是真实执行。批量删除服务器素材加了护栏：一次最多删除服务器素材总数 5%（至少 25 项）。

**内存与磁盘：** 核对只读三列而不是 2.9 万行完整记录；历史列表保留 2,000 行窗口；差异页懒加载并限量 500 行；选择性同步筛选结果缓存；预览页离开即释放；缩略图缓存 600 张/48 MB → 200 张/16 MB；日志页改为轮询。照片上传改为落临时文件流式上传（不再同时留三份字节），上传体拼好后立即删源文件（4 GB 视频不再占两份磁盘），每次同步清扫上次中断留下的临时文件。

### English

**Failed uploads are finally actionable.** The dashboard's Failed tile opens a list: reason and attempt count per item, with Retry All (re-queue and sync now) and Ignore All. At the start of every sync, failures whose asset has left the library (deleted, or in Recently Deleted) are closed out as ignored instead of sitting there for ever.

**A logic review fixed a batch of ways this could corrupt data:**

- Cancel no longer restarts the whole sync in-process (it used to: the killed worker looked like a crash).
- An asset that Photos will not hand over is no longer recorded as "settled" — that put it in the checkpoint, where a resume skipped it for ever.
- An upload cancelled by Stop is no longer recorded as a failure, sometimes for bytes the server already had.
- `deviceAssetId` is the Photos identifier, not the file name: two `IMG_0001.JPG` used to collide and the second photo was never uploaded.
- Ignored and blocked rows can no longer be overwritten by a late upload or failure.
- Server deletes ask first; reset/restore/import refuse to run while a sync is writing (the worker has its own database connection, and swapping files under it made every upload unrecorded).
- Snapshots are validated before the live ledger is touched, and written to a temp name first.
- An asset that failed five times is left alone until you ask; Retry All resets the count.
- Update checks pick the highest version rather than the most recently published, ignore pre-release and date tags, and validate the bundle's signature seal rather than only its signer.
- The worker's stderr is drained (a full pipe deadlocked the app), SQLite has a busy timeout, plain LAN hosts work without `https://`, and saving credentials or resetting the ledger no longer claims success blindly.

**Credentials and privacy:**

- The wrapping key is now a random 32-byte secret in `credentials.key` (0600), combined with the machine-bound material. `credentials.enc` alone cannot be opened, and the pair cannot be opened on another Mac.
- Unreadable credentials raise a banner on the dashboard instead of a log line and six-hourly silent skips.
- A plain-HTTP server address warns that the API key travels unencrypted.

**Sync scope is connected:** Settings has a What to Sync picker (everything that passes the filters / only the assets I selected / my selection plus everything that passes the filters). Selective mode fetches only the selected identifiers, and the Selective Sync screen says whether the selection is in effect.

**Server reconciliation:** a checksum mismatch now writes a conflict record (deduplicated) that can be resolved from the Conflicts screen — delete from server, re-upload, or keep both are real actions. Bulk server deletes are refused above 5% of the library (minimum 25).

**Memory and disk:** reconciliation reads three columns instead of 29k full records; history keeps a 2,000-row window; the diff list is lazy and capped; the selective-sync filter is memoised; the preview tab releases its list on leave; thumbnail cache 600/48 MB → 200/16 MB; the logs view polls. Photos upload from a temp file (no three copies of the same bytes), the source is removed once the body is built (a 4 GB video no longer occupies two copies), and stale temp files are swept at the start of each run.

---

## 1.0.12 — 2026-12-11

### 中文

- **英文界面里会冒出中文报错**：换到英文后，网络失败仍显示系统语言的中文，例如自动更新超时会写「请求超时。」。原因是错误信息取的是 `localizedDescription`，由**系统区域**决定，与应用内语言无关。现在统一走一层错误文案映射：断网、超时、找不到主机、连接失败、证书不受信任、磁盘不足、权限不足等，按界面语言显示；更新器的 10 类错误（含 HTTP 状态码）也一并补了中文。
- **概览页「下次同步」倒计时**：英文界面原显示 `5小时59分钟`，现在按语言显示 `5 hr, 58 min`（`Text(date, style: .relative)` 同样跟随系统区域，已由根视图注入 `locale` 修正）。
- GitHub 主页补界面截图：中文区中文界面，English 区英文界面。
- **更新检查更可靠**：原来读 `/releases/latest` 的跳转结果，那一步会被 CDN 缓存很久——删掉的版本还能被指回来，已是最新的判断随之错乱。现在改读仓库的 Atom 源，按发布时间从新到旧挑**第一个确实还有 zip 资产**的版本，全都没有才退回跳转与 API。

### English

- **Chinese error text leaked into the English interface**: network failures kept showing the system locale, e.g. a timed-out update check read `请求超时。` The app used `localizedDescription`, which is formatted by the system locale rather than the in-app language. All user-facing errors now go through one translator — offline, timeout, host not found, connection failure, untrusted certificate, disk full, permission denied — including the update installer's ten error cases and HTTP status codes.
- **Dashboard countdown**: English now reads `5 hr, 58 min` instead of `5小时59分钟` (same root cause, fixed by injecting the language's `locale` into the root view).
- Screenshots: Chinese UI in the Chinese section, English UI in the English one.
- **More reliable update checks**: the check used to read the `/releases/latest` redirect, which a CDN caches for a long time — a deleted release could still be resolved, and the "already up to date" verdict went with it. It now reads the repository's Atom feed and picks the newest entry that still has an actual zip asset, falling back to the redirect and then the API only if none do.

---

## 1.0.11 — 2026-12-11

### 中文

- 补上 1.0.10 的漏项：唤醒「照片」的那一分钟，状态文字原来要等同步进程回报才变，**界面上仍然先显示「空闲」**。现在由界面进程自己先置为「正在唤醒「照片」准备同步」，点下去立刻就变。
- 日志里同时写明还要等多少秒（`Waking Photos first — waiting 60s for iCloud originals`）。

### English

- Completes 1.0.10: the status text for the wake minute only changed after the sync worker reported back, so the UI still showed "Idle" first. The UI process now sets "Waking Photos" itself, the moment the button is pressed, and the log says how long the wait is.

---

## 1.0.10 — 2026-12-11

### 中文

- **修复：开了「同步前唤醒照片」时，界面显示「空闲」+ 转圈，看起来像卡死。** 这一分钟是在等「照片」把 iCloud 上未下载的原件拉下来（默认 60 秒，可在设置里改），现在进度区直接写「正在唤醒「照片」准备同步」，不再叫「空闲」。
- 唤醒时长与开关仍在「设置 → 同步」里，可随时关掉或调到 15/30 秒。

### English

- **Fixed: with "wake Photos before syncing" on, the status read "Idle" plus a spinner for a minute, which looks like a hang.** That minute is Photos downloading iCloud originals (60 s by default, adjustable). The progress line now says "Waking Photos" instead of "Idle".
- The wake toggle and delay remain under Settings → Sync.

---

## 1.0.9 — 2026-12-11

### 中文

- **修复：运行测试会改写已安装应用的配置。** 测试里改了同步间隔等设置，而配置保存是即时的，于是 `config.json` 被写入测试用的值——同步间隔在「你设置的值」和「测试里的 60 分钟」之间来回跳。现在测试环境的数据目录被重定向到临时目录，测试不再碰真实账本与配置。
- **修复：日志里出现两条「Scheduler started」。** 进程级启动与窗口出现各调用了一次 `start()`，现在只认第一次，重复调用直接返回。
- 新增 `IMMICLOUD_DATA_DIR` 环境变量，可把数据目录指到任意位置（排查和演练用）。

### English

- **Fixed: running the test suite rewrote the installed app's config.** Tests changed settings such as the sync interval, and config persistence is immediate, so `config.json` was overwritten with test values — the interval flip-flopped between the user's value and the fixture's 60 minutes. The data directory is now redirected to a temporary folder under XCTest, so tests no longer touch the real ledger or config.
- **Fixed: two "Scheduler started" lines per launch.** Process-level startup and the root view's `.task` both called `start()`; only the first call now takes effect.
- New `IMMICLOUD_DATA_DIR` environment variable to point the data directory elsewhere (debugging and rehearsals).

---

## 1.0.8 — 2026-12-11

### 中文

- 启动约 12 秒后**静默检查一次更新**：不弹窗、不打断，结果只显示在「设置 → 关于」，同时写入日志。菜单栏应用不会因为你忘了点按钮就一直用旧版本。
- 每个启动周期只检查一次；「检查更新」按钮随时可手动触发。

### English

- One **silent update check** about 12 seconds after launch: no alert, no interruption; the result appears under Settings → About and in the log. A menu-bar app should not stay on an old build only because nobody pressed a button.
- At most once per launch; the button still checks on demand.

---

## 1.0.7 — 2026-12-11

### 中文

**应用内检查并安装更新。** 之前每次更新都要：下载 zip、退出应用、拖进「应用程序」。现在在「设置 → 关于」里点「检查更新」即可。

- 读取本项目 GitHub Release（`api.github.com/repos/dayue1984/ImmiCloud/releases/latest`），按版本号逐段数字比较（`1.0.10` 正确判为大于 `1.0.9`）。
- 「下载并安装」= 下载 zip → `ditto` 解压 → **校验签名证书** → 由一个脱离的脚本等应用退出后替换 `.app`、重新启动；复制失败会自动回滚到旧版本。
- 安全：不是"HTTPS 就信"。下载的包必须由与本应用**同一个签名证书**签发（钉住证书 SHA-256），证书不符、bundle id 不符、未签名一律拒绝安装。
- 同步进行中拒绝安装（不会打断正在上传的 worker）。
- 新增无界面入口，便于验证与排障：`ImmiCloud --update-check`（只检查）、`ImmiCloud --update-install`（检查并安装）。

### English

**Check for and install updates from inside the app.** Until now updating meant: download the zip, quit, drag the new app into Applications. Now it is one button under Settings → About.

- Reads this project's GitHub release (`/releases/latest`) and compares dotted version numbers numerically, so `1.0.10` correctly ranks above `1.0.9`.
- "Download and Install" downloads the zip, extracts it with `ditto`, **verifies the signing certificate**, then a detached script waits for the app to quit, swaps the bundle and relaunches; a failed copy rolls back to the previous version.
- Security: HTTPS is not treated as proof. The downloaded build must carry the same signing certificate as the running app (SHA-256 pinned); a different certificate, a different bundle identifier or an unsigned build is refused.
- Refuses to install while a sync is running, so an upload is never cut off mid-file.
- New headless entry points for testing: `ImmiCloud --update-check` and `ImmiCloud --update-install`.

---

## 1.0.6 — 2026-12-11

### 中文

**同步移入独立进程。** 一次完整同步要枚举两万九千个 `PHAsset`、导出图片/视频数据、持有上传缓冲；这些分配抬高的是「已释放但未归还」的分配器水位，macOS 不会收回，于是长期挂机的应用稳定停在 90–130 MB。现在同步在这个应用的**另一个进程**里跑，跑完进程退出，内存随之消失。

- 新增 `--sync-worker` 模式：与应用同一个可执行文件、同一个包、同一份签名，重建时只是启动参数不同，因此继承应用已有的「照片」权限，不需要额外的 helper bundle、XPC 服务或独立签名。
- 应用与 worker 之间走标准输入输出管道，一行一条 JSON：`ready` / `progress` / `log` / `finished` / `failed`。进度合并到每 250 ms 一条、内容不变不重复发，避免每次进度变化都把主线程叫醒。
- worker 的日志通过管道回传给应用，由应用统一写日志文件并在「日志」页显示（两个进程同时写同一个文件会互相覆盖轮转）。
- 应用的调度器、菜单栏、命令菜单、首屏引导、同步页按钮统一走 `AppState.runSync()`，由它决定这次同步在进程内还是交给 worker。
- **失败自动回退**：照片权限尚未授权（只有应用能弹权限框）、worker 起不来、worker 中途出错时，自动改由应用进程内完成这次同步，不会出现「点了同步什么都没发生」。
- 停止同步、退出应用都会终止 worker 进程；worker 每 2 秒检查父进程是否还在，父进程消失就自行退出，不会留在后台继续上传。
- `SyncEngine` 不再直接依赖 `AppState`，改为依赖 `SyncHost` 协议（应用与 worker 各实现一份），同步逻辑只有一套。
- 新增配置项 `syncInWorker`（默认 `true`）；设 `false` 或环境变量 `IMMICLOUD_NO_WORKER=1` 可回到进程内同步。
- 修掉一个只在 worker 里才暴露的崩溃：`finishSync()` 里 `NSApp.dockTile` 是隐式解包，无 `NSApplication` 的进程一收尾就崩。

实测（本机 28,812 项图库，一次全库同步）：应用进程空闲 20 MB、**峰值 41 MB**（1.0.5 每次同步峰值 107 MB 且水位不再回落）；worker 自身峰值 126 MB，退出后归零。

### English

**Sync moved into its own process.** A full sync enumerates ~29,000 `PHAsset`s, exports image/video data and holds upload buffers; those allocations raise the malloc high-water mark, and macOS does not hand the pages back — an app syncing hourly sat at 90–130 MB until relaunch. Sync now runs in a second process of the same app and its memory dies with it.

- `--sync-worker` mode: the same executable, bundle and signature, just a different argument. It inherits the app's Photos permission, so no helper bundle, XPC service or second signing identity is involved.
- The app and the worker talk over a stdout pipe, one JSON object per line: `ready` / `progress` / `log` / `finished` / `failed`. Progress is coalesced to at most one message per 250 ms and dropped when nothing changed, so the app's main actor is not woken 28,000 times.
- Worker log events travel back over the pipe and are written by the app, so the log file and the Logs tab stay complete (two processes appending to one rotating file loses lines).
- Every entry point — scheduler, menu bar, menu command, onboarding, sync buttons — now goes through `AppState.runSync()`, which decides whether the run goes to the worker.
- **Automatic fallback**: an ungranted Photos permission (only the app can show the prompt), a worker that fails to launch, or a worker that dies mid-run all fall back to an in-process sync instead of doing nothing.
- Stopping a sync and quitting the app terminate the worker; the worker also exits within 2 s if its parent disappears, so it can never keep uploading unwatched.
- `SyncEngine` no longer depends on `AppState` but on a `SyncHost` protocol, implemented by the app and by the worker — one sync implementation, not two.
- New `syncInWorker` setting (default `true`); `false` or `IMMICLOUD_NO_WORKER=1` restores in-process sync.
- Fixed a crash that only the worker could hit: `finishSync()` touched `NSApp.dockTile` through an implicitly-unwrapped optional, and a process without `NSApplication` crashed at the end of every run.

Measured on this machine (28,812 items, one full sync): app idle footprint 20 MB, **peak 41 MB** (1.0.5 peaked at 107 MB per sync and never gave the pages back); the worker itself peaks at 126 MB and returns to zero when it exits.

---

## 1.0.5 — 2026-12-11

### 中文

**长期挂机稳定性与内存（一轮代码审查后的修复）。** 1.0.2 / 1.0.3 为过渡版本，1.0.4 的内存实验改动因收益不可复现已回滚，未发布。

- 缩略图不再存进数据模型：`AssetSummary.thumbnail` 移除，改由 `ThumbnailCache`（`NSCache`，上限 600 张 / 48 MB）统一持有；列表行只在自己存活期间持有一份。此前每张 120×120 缩略图都写进 `scannedAssets`，28,812 张全滚过约 1.6 GB，且不离开页面不释放。
- 调度器、菜单栏、快照三个后台组件不再重复创建：根视图 `.task` 重跑时复用已有实例，`SyncScheduler.start()`、`SnapshotManager.start()` 幂等，唤醒观察者只注册一次，启动后那次自动同步整个进程只做一次。日志里「同一进程两次 Scheduler started、两次全库扫描」「同一秒 4 次同名快照」的现象消失。
- `MenuBarController` 的语言变更观察者改为保存 token 并在 `deinit` 移除；`AppState` 的 `didBecomeActive` 观察者每进程只注册一次（块式观察者会被通知中心长期持有）。
- 历史记录分页：账本列表按 200 条/页从 SQL 读取（筛选也下推到 SQL），总数用 `COUNT`；此前一次性把 34,534 条读进 `@State` 再在 Swift 里过滤。
- 服务器对账改为分页流式比对：遍历服务器资产页，只保留已见 id 集合与差异项，不再同时持有全量服务器列表与两本字典。
- 上传支持取消：`Data` 路径补上 `withTaskCancellationHandler`（此前点「停止」仍会传完，直到 3600 秒资源超时，期间引擎与图数据全部被持有）。
- 快照改用 SQLite `VACUUM INTO` 在数据库队列内生成：一致性快照，不再有「检查点与文件拷贝之间又被写入」的窗口；恢复前的自动备份同样处理。
- 断点改为追加式 JSONL：每 200 个资产只追加一行一条 id，不再整份 `prettyPrinted` 重写（3 万资产同步时反复重编码约 1.5 MB）。旧格式仍可读。
- 日志文件写入移到串行队列，退出时 `flush()`；配置写入合并为 400 ms 一次并在退出时冲刷（此前拖动滑块每格都原子写一次 `config.json`）。
- 相簿同步批量化：本地相册资产链接改为一次事务写入，未同步链接的账本查询改为批量查询（此前每张照片一次往返）。
- 扫描循环每 200 个资产 `Task.yield()` 并检查取消，扫描期间窗口不再卡住；`LogsView` / `PreviewView` 的过滤改为按需重算（搜索 150 ms 防抖）。

### English

**Long-run stability and memory, after a code review pass.** 1.0.2 / 1.0.3 were interim builds; the 1.0.4 memory experiment was reverted (no reproducible gain) and never released.

- Thumbnails no longer live in the data model: `AssetSummary.thumbnail` is gone, replaced by `ThumbnailCache` (`NSCache`, 600 items / 48 MB); rows hold one image only while on screen. Previously every 120×120 thumbnail was written into `scannedAssets` — about 1.6 GB after scrolling all 28,812 assets, never released until the next full scan.
- The scheduler, menu bar controller and snapshot manager are no longer rebuilt on every root-view `.task` run: existing instances are reused, `start()` is idempotent, the wake observer is registered once, and the launch sync runs once per process. The log no longer shows two `Scheduler started` lines or four same-second snapshots per process.
- `MenuBarController` keeps and removes its language observer; `AppState` registers its activation observer once per process.
- Ledger history is paged (200 rows, filtering pushed into SQL, count via `COUNT`) instead of loading 34,534 rows into `@State`.
- Server reconciliation streams pages and keeps only a seen-id set plus the differences, instead of the full server list plus two dictionaries.
- Uploads on the `Data` path can be cancelled (`withTaskCancellationHandler`); "Stop" previously waited out the 3600 s resource timeout.
- Snapshots are produced with SQLite `VACUUM INTO` inside the database queue — consistent, with no window between checkpoint and copy.
- The sync checkpoint is append-only JSONL (one id per line) instead of a pretty-printed document re-encoded every 200 assets; the old format still loads.
- Log file writes moved to a serial queue with a flush on quit; config writes are coalesced over 400 ms and flushed on quit.
- Album sync batches link inserts into one transaction and looks up ledger records in one query.
- The scan loop yields every 200 assets and honors cancellation; `LogsView` / `PreviewView` filtering is recomputed on change with a 150 ms debounce.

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
