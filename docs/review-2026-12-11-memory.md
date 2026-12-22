# 内存与长期运行问题审查（2026-12-11）

审查范围：`/Volumes/ExtData/Nextcloud/Projects/ImmiCloud`（2026-12-13 前为 `~/Projects/ImmiCloud`）全部 Swift 源码（38 个文件、13,443 行），重点看内存增长、资源不释放、长期运行退化。
方式：通读 App / Sync / Database / Services / Utilities 全部实现，UI 层按「无界集合、逐行任务、观察者、定时器」四类模式逐文件扫过。
**未改动任何代码。**

---

## 0. 结论

没有发现典型的循环引用型泄漏（闭包基本都写了 `[weak self]`）。真正会随运行时间累积的是三类：

1. **无界缓存**——缩略图存进长生命周期对象，只增不减（最严重，上限约 1.6 GB）。
2. **对象重复创建**——主窗口每出现一次就新建一个调度器和菜单栏控制器，旧的不 `stop()`，观察者与定时器只增不减；每次重开窗口还会额外触发一次全库扫描。
3. **一次性把全库读进内存**——历史记录（3.4 万条）、服务器对账（服务器全量 + 账本全量）直接放进 `@State`，视图在就一直在。

按修复收益排序：无界缩略图 > 重复调度器 > 全量读取 > 上传取消路径 > 其余性能项。

---

## P0：会持续增长 / 会重复触发

### P0-1 缩略图无界缓存（预计 0.6–1.6 GB 上限）

`ImmiCloud/App/AppState.swift:421-433`
```swift
func loadThumbnail(for assetId: String) async {
    guard let index = scannedAssets.firstIndex(where: { $0.id == assetId }),
          scannedAssets[index].thumbnail == nil else { return }
    ...
    if let image = await PhotoLibraryService.shared.requestThumbnail(for: phAsset, size: thumbnailSize) {
        if let idx = scannedAssets.firstIndex(where: { $0.id == assetId }) {
            scannedAssets[idx].thumbnail = image
        }
    }
}
```
- `AssetSummary.thumbnail`（`Core/Models.swift:18-31`）是 `NSImage?`，写进 `scannedAssets` 后**没有任何淘汰路径**；只有下一次 `scanPhotosLibrary()` 整体置 `[]` 才释放。
- 触发点：`UI/PreviewView.swift:154-160`，`List` 每一行 `.task { await appState.loadThumbnail(for: asset.id) }`。
- 量化：120×120 位图 ≈ 57.6 KB；滚过 1,000 行 ≈ 58 MB，全库 28,812 张 ≈ **1.6 GB**。`scannedAssets` 活在 `AppState` 里，离开 Preview 页也不释放。

`ImmiCloud/UI/SelectiveSyncView.swift:9、203-208、273-275` 是同一模式的第二份：`@State private var thumbnails: [String: NSImage]`，格子 `.task` 逐张塞进去，无上限、无淘汰。

附带一个性能坑：两个 `firstIndex(where:)` 都在 2.9 万元素数组上线性扫，行数 N 时总体 O(N²)；每写一张图又会改动整个 `scannedAssets`，SwiftUI 需要对 2.9 万条重新 diff。

**建议**
- 换成 `NSCache<NSString, NSImage>`（`countLimit` 300–500，`totalCostLimit` 40–60 MB），键用 `localAssetId`；缓存是线程安全且自动响应内存压力。
- `AssetSummary` 里去掉 `thumbnail` 字段，视图按 id 去 cache 取，命中不到才请求；这样「数据模型」与「显示缓存」彻底分开。
- 顺带把 `firstIndex` 换掉：维护 `[String: Int]` 索引，或让列表直接吃 `[String]`（id 数组）+ 字典，避免 O(N²)。

### P0-2 调度器 / 菜单栏控制器重复创建，旧实例不停

`ImmiCloud/App/ImmiCloudApp.swift:28-41`
```swift
.task {
    if appState.config.autoSyncEnabled {
        let scheduler = SyncScheduler(appState: appState)
        appState.syncScheduler = scheduler      // 覆盖，旧实例没有 stop()
        scheduler.start()
    }
    let menuBar = MenuBarController(appState: appState)
    appState.menuBarController = menuBar        // 同样覆盖
    menuBar.applyVisibility()
}
```
`.task` 绑定的是根视图的生命周期：窗口关掉再打开（`WindowGroup` 重建视图）会**再执行一次**。于是：
- 旧 `SyncScheduler` 被覆盖 → 它注册的 `NSWorkspace.didWakeNotification` 观察者（`SyncScheduler.swift:35-46`）永远留在通知中心；它的 `Timer`（`:99-103`）由 runloop 持有，`[weak self]` 已失效但仍每 N 分钟空转一次。
- 新 `SyncScheduler.start()` 里的「启动 5 秒后自动同步」（`:52-55`）会让**每次重开窗口都跑一次全库扫描**——这就是「没到点却同步了」的来源。
- 旧 `MenuBarController` 的 `NotificationCenter` 观察者（`MenuBarController.swift:21-26`）同样没有移除：`teardown()`（`:45-52`）只移除 status item 与定时器，不调用 `removeObserver`，而 `addObserver(forName:object:queue:using:)` 返回的 token 没有保存，之后无从移除。

同类重复：`UI/SettingsView.swift:409-417`，打开自动同步时又新建一个 `SyncScheduler`（旧的同样没 `stop()`），关闭时 `stop()` 的是**新建的那个**。反复开关 = 每次多一个定时器 + 一个唤醒观察者 + 一次额外扫描。

**日志实证**（`~/Library/Application Support/ImmiCloud/logs/immicloud.log`）：
```
18:54:39.385 Scheduler started (interval: 60min)   ← 本次进程启动
18:54:44.597 Triggering scheduled sync            ← start() 里那句 5 秒延迟
18:55:41.249 Scheduler started (interval: 60min)   ← 同一进程内第二次，没有新的 App initialized
18:55:46.297 Triggering scheduled sync            ← 于是又扫了一遍全库
```
同一进程内出现两次 `Scheduler started`、两次全库扫描，期间没有新的 `App initialized`——即第二次是窗口重新出现触发的，而不是新进程。

### P0-2b 快照管理器重复 start，每小时快照任务叠加

`ImmiCloud/Database/SnapshotManager.swift:48-56`
```swift
func start() {
    createSnapshotsDirectory()
    Task { await self.createSnapshot() }        // 立刻做一次
    timer = Timer.scheduledTimer(withTimeInterval: snapshotInterval, repeats: true) { ... }
}
```
`timer` 赋值前没有 `timer?.invalidate()`；`stop()` 只清自己那一个。而调用方 `AppState.init`（`AppState.swift:139-142`）用 `snapshotManagerStarted` 这个**实例变量**做防重——`AppState` 换了实例（测试宿主里每进程多次构造，见下）就会再调一次 `start()`，于是有两个、三个小时级定时器同时跑，每个都在整库复制。

日志里能看到同一秒内两次 `Created snapshot: ledger-2026-12-11_183231.sqlite`（`.337` 与 `.338`），就是这个现象。

**建议**：`start()` 开头 `timer?.invalidate()`；把「是否已启动」从 `AppState` 挪到 `SnapshotManager` 自身的 `isRunning` 判断。

### P0-2c `AppState` 的构造副作用

`ImmiCloud/App/ImmiCloudApp.swift:6` `@State private var appState = AppState()`：初始化表达式在 App 结构体每次重建时都会执行（SwiftUI 会丢弃多余实例，但 **init 里的副作用已经发生**）。`AppState.init` 里做了：单实例检查、注册 `didBecomeActiveNotification` 观察者（`AppState.swift:116-122`，永不移除）、启动 `SnapshotManager`、投递若干 DB 查询 Task。

日志实证（`18:32:31` 这一秒，来自测试宿主连续启动，但足以证明多实例的后果）：`App initialized` 5 次、`SnapshotManager started` 5 次、同名的 `Created snapshot: ledger-2026-12-11_183231.sqlite` 4 次。

**建议**：把有副作用的初始化搬到 `AppDelegate.applicationDidFinishLaunching`，`AppState.init` 只做字段赋值。

**建议**
- 把「创建调度器 / 菜单栏」从视图 `.task` 移到 `AppDelegate.applicationDidFinishLaunching`（只发生一次），或在 `start()` 里加 `guard timer == nil && wakeObserver == nil`，并在 `start()` 开头先 `stop()`。
- `MenuBarController` 存下 `addObserver` 的 token，在 `teardown()`/`deinit` 里 `removeObserver`。
- 把「启动即同步」从 `SyncScheduler.start()` 拆出去，只在进程首次启动时跑一次，别跟「重新应用设置」绑在一起。

### P0-3 全量读取进 `@State`，视图在就一直在

- `ImmiCloud/UI/HistoryView.swift:137` `records = try await LedgerStore.shared.allRecords()` —— 34,534 条 `LedgerRecord`（含 fingerprint / immichAssetId / errorMessage 等多字符串）≈ 15–25 MB，且 `:64` 用 `List(filteredRecords, ...)` 全量渲染，`:10-13` 每次 body 重算 filter。
- `ImmiCloud/Sync/ReconciliationEngine.swift:33、40、47-75` 把服务器全量资产 + 账本全量 uploaded 记录 + 两本字典同时在内存里比对，结果整个 `ReconciliationResult` 留在 `UI/ServerDiffView.swift:5` 的 `@State` 里；服务器侧 2.8 万条时峰值约 60–100 MB，直到关掉该页。
- `ImmiCloud/UI/LogsView.swift:10-22` 每次 body 过滤 5,000 条并 `lowercased()` 每条消息；同步期间日志频繁变动，等于持续分配。

**建议**：这三个都用「分页 + 按需查询」——`LedgerStore` 已经有 `allRecords(limit:offset:)`（`:324`）和 `records(withStatus:limit:offset:)`（`:333`），UI 改成每页 200 条滚动加载；对账改成流式比对（分页取服务器资产，逐页与账本 id 集合求差），只保留差集。

---

## P1：长期运行会出问题的行为缺陷

### P1-1 上传的「字节流」路径不支持取消

`ImmiCloud/Services/ImmichClient.swift:337-371`（`body: Data`）没有取消处理；`:373-410`（`bodyFileURL`）有 `withTaskCancellationHandler` + `UploadTaskBox`。

`SyncEngine.processAsset` 对**照片**走 `data:` 路径（`SyncEngine.swift:483-489`），对视频走文件路径（`:476-482`）。后果：同步中点「停止」，或一次新同步顶掉旧同步时，正在传的照片会继续传完——Swift 任务被取消但 continuation 不会因此恢复，`processAsset` 一直挂到 URLSession 的 `timeoutIntervalForResource = 3600`。期间引擎、`AppState`、该图片 `Data` 全部被持有。

**建议**：给 `body: Data` 版本加与文件版一致的 `withTaskCancellationHandler` + task box；照片也改成文件路径（先落临时文件再 `uploadTask(fromFile:)`），顺带把 4 MB 图 + 4 MB multipart 两份内存降成一份。

### P1-2 快照复制在数据库队列之外

`ImmiCloud/Database/SnapshotManager.swift:83-104`：先 `checkpoint(truncate:)`，再 `Task.detached { copyItem }`。checkpoint 与 copy 之间以及 copy 过程中，应用仍可能写入（定时扫描、上传记账都在跑），复制出来的 `.sqlite` 可能是不一致快照，甚至拷到半个页。这是「备份看着成功、恢复时才发现坏」的典型来源。

**建议**：改用 `VACUUM INTO '<路径>'`（在一个 `dbQueue.write` 里执行），SQLite 保证一致快照且顺带压实；或至少在复制期间持有数据库队列。

### P1-3 断点文件每次全量重写

`ImmiCloud/Sync/RetryPolicy.swift:74-80`：`SyncCheckpoint.save()` 用 `prettyPrinted` 把整个 `processedAssetIds`（`Set<String>`）重写一遍。`SyncEngine.swift:561` 每 200 个资产写一次；3 万资产的同步 = 150 次写、文件从 0 长到 ~1.5 MB（pretty print 每行一个 id），累计写入量数百 MB，且发生在主 actor 上。

**建议**：改 JSONL 追加（一行一个 id，天然去重靠读取时合并），或 `outputFormatting = []`；`Set` 顺序不稳定也无所谓，但追加式写入能把每次的 O(n) 变成 O(1)。

### P1-4 日志同步写盘、且没有退出时收尾

`ImmiCloud/Utilities/Logger.swift:85-88`
```swift
if let data = line.data(using: .utf8) {
    try? logHandle?.write(contentsOf: data)
}
```
`AppLogger` 是 `@MainActor`，每次 `log()` 都在主线程做一次文件写；同步期间每条上传都在写（`:522-525` 每个资产至少两条）。另外 `logHandle` 没有在退出时 `close()`，`FileHandle` 释放时若写入失败也不会重试。

**建议**：日志写盘挪到独立串行队列/actor；`applicationWillTerminate` 里 flush + close。事件缓冲也不必双份：`AppLogger.events`（上限 10,000，`:8`）与 `AppState.logEvents`（上限 5,000，`AppState.swift:76-84`）存的是同一批对象，选一个即可。

### P1-5 扫描在 MainActor 上逐个取资源信息

`ImmiCloud/App/AppState.swift:303-375`：`@MainActor` 的 `scanPhotosLibrary()` 对 2.8 万个资产**串行** `await resourceInfo(for:)`，中间还批量查账本（`:361`）并建字典。整个过程没有取消检查，用户切走页面也不停；主线程在每次 await 之间跑 UI，实测用户感受是「点了扫描像卡住」。

**建议**：扫描挪进 `Task.detached`/actor，按 500 一批产出（`AsyncStream`）让 UI 增量刷新；每批检查 `Task.isCancelled`；`resourceInfo` 并发取（上限 4–8）。

---

## P2：性能与次要问题

| 位置 | 问题 | 建议 |
|---|---|---|
| `UI/PreviewView.swift:13-22` | `filteredAssets` 每次 body 重算 2.9 万条；搜索时对每条 `filename.lowercased()`，每敲一个字 = 2.9 万次字符串分配 | 预建小写索引（或 `localizedStandardContains` + 防抖 200 ms） |
| `UI/AppState.swift:380、422、430` | `firstIndex(where:)` 线性查找，逐行调用 → O(N²) | 维护 `[String: Int]` 索引 |
| `Sync/AlbumSyncEngine.swift:54-56、70-72` | 相册同步对每个资产单独一次 DB 写/读（N+1），一次上千次事务 | 批量接口（`addAlbumAssetLinks` 已有） |
| `Core/AppConfig.swift:107-112` | `config` 每次变更都 `JSONEncoder + atomic write`；滑块/步进器拖动会连续写盘 | 合并写入（0.5 s 防抖） |
| `Database/LedgerStore.swift:16-25` | `databaseURL` 每次访问都 `AppConfig.load()`（读文件 + 解码 JSON） | 缓存静态路径，仅导入/恢复时重算 |
| `Services/ImmichClient.swift:190-200` | 每个 `ImmichClient`（每次同步、每个视图各一个）都新建 `URLSession`，从不 `invalidateAndCancel` | 共享一个 session，或显式 `invalidateAndCancel()` |
| `Core/LanguageManager.swift:117-121` | 方法交换 + `Bundle.main` 判定：第三方框架若也调 `localizedString`，行为随之改变（非内存问题，稳定性隐患） | 记录在文档里，别再扩大交换范围 |
| `UI/SyncHistoryView.swift:8` | `ledgerRecords` 声明后从未使用（死状态） | 删除 |
| `Sync/SyncEngine.swift:146-152` | `fetchResult.assets`（2.9 万个 `PHAsset`）在整轮同步期间常驻 | 已有替代方案（按 id 分批），但实测对常驻内存影响在噪声内，见下 |

---

## 关于「后台挂机内存」的实测补充

本轮针对空闲占用做了对照实验（旧版 vs 「不持有 2.9 万个 PHAsset」改版，同一图库、每轮一次扫描、5 秒采样）：

- 旧版：启动 61–66 MB → 峰值 117–122 MB → 稳定 68–108 MB；活跃堆 26.6 / 42.1 MB
- 改版：启动 52–54 MB → 峰值 71–130 MB → 稳定 71–84 MB；活跃堆 42.8 / 32.6 MB

两轮结果互相矛盾，差异落在噪声内（同版本两次差 16–39 MB），已撤回该改版。原因是 `footprint` 大头是「已释放未归还」的 `Malloc Small` 页（dirty 72 MB vs 活跃堆 21 MB），`malloc_zone_pressure_relief` 在本机恒返回 0，改分配结构改不动这块。**真正能降空闲占用的只有结构性手段**（扫描/上传放独立进程），不在本次审查的「代码缺陷」范畴。

---

## 建议的修复顺序

1. **P0-1 缩略图缓存**（收益最大、风险最低、不动数据结构以外的逻辑）
2. **P0-2 调度器/菜单栏单例化 + 移除观察者**（消除「重开窗口就同步」）
3. **P0-3 历史/对账/日志分页**（内存与卡顿同时改善）
4. **P1-1 上传取消**（一次修改，止住「停止不生效」）
5. **P1-2 快照 `VACUUM INTO`**（备份可靠性）
6. 其余 P1/P2 按发布节奏分批

每条都可独立提交、独立验证；建议每条配一个能复现的度量（如「滚 1,000 行后 footprint 增量 < 60 MB」、「重开窗口后定时器数量不变」）。

---

## 实施记录（1.0.5，2026-12-11）

按上面五步顺序全部落地，另把 P1/P2 里能独立验证的几项一并修了。测试 91/91（原 84 + 新增 7 条：断点追加格式 5 条、快照写入 2 条）。

| 编号 | 问题 | 处理 | 验证 |
| --- | --- | --- | --- |
| P0-1 | 缩略图写进 `AssetSummary`，无淘汰 | 移除 `AssetSummary.thumbnail`，新增 `Core/ThumbnailCache.swift`（`NSCache`，600 张 / 48 MB）；`AssetRow`、`SelectiveSyncView` 格子自持一个 `@State` 图，`AssetDetailView` 同理 | 编译通过；行/格子离开即释放，唯一长驻副本有上限 |
| P0-2 | 调度器重复创建、旧的不 stop | 根视图 `.task` 复用已有实例；`SyncScheduler` 启动同步改 `static` 一次性；唤醒观察者 `if wakeObserver == nil` 保护 | 同进程不再出现两次 `Scheduler started` |
| P0-2b | 快照任务叠加 | `SnapshotManager.start()` 加 `guard timer == nil`；`AppState` 侧由进程级标志保证只启动一次 | 日志不再同秒多条同名快照 |
| P0-2c | `AppState` 构造副作用 | `didBecomeActive` 观察者改为每进程只注册一次（`didRegisterActivationObserver`）；后台服务在 init 末尾按进程启动一次，XCTest 下跳过 | 测试里不再注册观察者 |
| P0-2d（新发现） | **调度器绑在窗口上**：窗口不存在时自动同步根本不启动 | 调度器与菜单栏移到 `AppState.init` 末尾（进程级一次性），视图 `.task` 只做幂等 `start()` 与图标可见性 | 登录后无窗口也在 5 秒内触发一次同步 |
| P0-3 | 34,534 条账本全量进 `@State` | `LedgerRecordsView` 改 200 条/页，筛选下推到 SQL，总数用 `COUNT`；新增 `LedgerStore.countRecords(status:)` | 首屏只读 200 行 |
| P0-3 | 对账同时持有服务器全量与两本字典 | 分页流式遍历服务器资产，只留 `seenOnServer` 集合 + 差异项 | 峰值随页大小而非库大小 |
| P0-3 | 日志每帧过滤 5,000 条 | `visibleEvents` 改 `@State` + 150 ms 防抖，仅在查询/等级/条数变化时重算 | 空闲时零重算 |
| P1-1 | `Data` 上传不能取消 | 补 `withTaskCancellationHandler` + `UploadTaskBox`（与文件路径一致） | 点「停止」可中断在途上传 |
| P1-2 | 快照用文件拷贝 | 改 `LedgerStore.writeSnapshot(to:)` = `writeWithoutTransaction { VACUUM INTO ? }`（`write {}` 会包事务，SQLite 拒绝在事务里 VACUUM —— 首版即因此报错，已修正）；恢复前备份同样处理 | 新增 `SnapshotWriteTests`：快照可独立打开、行数一致、重复写入覆盖 |
| P1-3 | 断点全量重写 | 改追加式 JSONL（首行 header + 每行一个 id），每 200 条追加一批；保留旧格式读取与半行截断修复 | 新增 `SyncCheckpointAppendTests` 5 条 |
| P1-4 | 日志主线程同步写盘 | `LogFileWriter` + 串行队列；`applicationWillTerminate` / 终止回复前 `flush()` | 退出前的最后几行不丢 |
| P1-5 | 扫描无取消、主线程长跑 | 每 200 个资产 `Task.yield()` 并检查 `Task.isCancelled` | 扫描期间窗口可响应 |
| P2 | `AlbumSyncEngine` N+1 | 链接写入合并为一次事务；未同步链接改用批量 `recordsForAssets` | — |
| P2 | `AppConfig.save()` 每次改动原子写 | 400 ms 合并写 + `flushPendingSave()`（退出时冲刷） | 拖滑块不再逐格写盘 |
| P2 | `LedgerStore.databaseURL` 每次 `AppConfig.load()` | 新增 `AppConfig.loadCached()`（按 mtime+size 缓存） | 数据库访问路径不再重复解码 JSON |
| P2 | `ImmichClient` 的 `URLSession` 从不 invalidate | `deinit` 中 `invalidateAndCancel()` | — |
| P2 | `PreviewView` 每帧重算 2.9 万条过滤 | 改 `@State` + 150 ms 防抖，仅在查询/类型/库变化时重算 | — |
| P2 | `SyncHistoryView` 死变量 | 删除未使用的 `ledgerRecords` | — |

### 未做（有意）

- **helper 子进程**把扫描/上传挪出主进程：收益明确（主进程约 55 MB），但属于架构改动，需单独立项。
- **`syncIntervalMinutes` 60 → 360**：现在不重复扫描了，但每小时一次全库扫描仍是主要的周期性开销；是否放宽取决于对「新照片多久上云」的要求，留给使用侧决定。

---

## 1.0.6：同步移入 helper 子进程

1.0.5 之后新增的结构性改动：把「扫描 + 上传」从 UI 进程挪到同一可执行文件重新启动的子进程。

**为什么这么做**：内存审查的结论是应用自身活跃堆只有 20–40 MB，空闲时那 90–130 MB 里大头是同步期间（枚举 28,812 个 `PHAsset`、导出媒体数据、上传缓冲）抬高、之后系统不回收的 `Malloc Small` 页。在进程内做任何分配层面的优化都改不动这块（1.0.4 的实验已证实），只有让承载它的进程退出。

**实现**

- `ImmiCloud/main.swift` 取代 `@main`：`--sync-worker` 参数走 `SyncWorkerMain.run()`，其余走 `ImmiCloudApp.main()`。同一个二进制、同一个包、同一份签名，所以直接继承应用已有的「照片」权限，不需要 helper bundle、XPC 服务或第二套签名。
- `SyncHost` 协议：`SyncEngine` 从依赖 `AppState` 改为依赖这 11 个成员的最小协议，应用与 `WorkerHost` 各实现一份；同步逻辑仍然只有一套。
- `WorkerProtocol`：标准输入输出管道，一行一条 JSON（`ready` / `progress` / `log` / `finished` / `failed`）。进度合并到 250 ms 一条、内容不变不重复发。
- `SyncWorkerClient`：负责拉起子进程、读管道、把进度与日志回填到应用状态，退出后返回最终进度。
- `AppState.runSync()` 统一入口：调度器、菜单栏、命令菜单、引导页、同步页按钮全部改走它；由它决定进程内还是 worker，并处理「权限未授予 / worker 起不来 / worker 中途失败」的回退。
- 停止与退出：`isSyncing = false` 或应用退出都会终止 worker；worker 每 2 秒检查父进程存活，父进程消失即退出。
- 修掉 `finishSync()` 里 `NSApp.dockTile` 的隐式解包（无 `NSApplication` 的进程每次收尾必崩），以及 worker 退出过早导致会话行停在 `in_progress`（新增 `waitForPendingWrites()`，worker 退出前等待账本写入完成）。

**实测（本机 28,812 项）**

| 指标 | 1.0.5（进程内同步） | 1.0.6（worker） |
| --- | --- | --- |
| 应用进程空闲 | 38–47 MB | 20 MB |
| 应用进程峰值 | 107 MB（每次同步） | 41 MB |
| 同步自身内存 | 留在应用进程里不回收 | worker 峰值 126 MB，退出即归零 |

**开关**：`config.json` 的 `syncInWorker`（默认 `true`）；环境变量 `IMMICLOUD_NO_WORKER=1` 可临时回到进程内同步，便于对比排查。

**已知边界**：预览页/选择性同步页的「浏览全库」仍然在应用进程内扫描（用户主动打开才发生），这部分未迁移；worker 运行期间应用若被强制结束，worker 会在 2 秒内自行退出，账本走 SQLite WAL，不会留下半写的记录。
