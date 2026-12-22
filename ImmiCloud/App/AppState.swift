import SwiftUI
import Photos

@Observable
@MainActor
final class AppState: SyncHost {
    // MARK: - Navigation
    var selectedTab: SidebarTab? = .dashboard

    // MARK: - Config (persisted)
    var config: AppConfig {
        didSet { config.save() }
    }

    // MARK: - Server credentials (in-memory, loaded from encrypted local storage)
    var serverURL: String {
        didSet {
            config.serverURL = serverURL
        }
    }
    var apiKey: String = ""
    /// True when credentials.enc exists but would not open. The wrapping key comes from this Mac's
    /// hardware UUID, so a file carried over from another machine can never be read — the user has
    /// to enter the API key again. Surfaced as a banner, not just a log line: silently skipping
    /// every scheduled sync for days is not acceptable.
    var credentialsUnreadable = false
    /// The API key travels in a header. Over plain HTTP on a LAN that is readable by anything on
    /// the path — allowed, because a NAS on your own network is a normal setup, but not silent.
    var usesPlainHTTP: Bool {
        guard let url = URL(string: serverURL.trimmingCharacters(in: .whitespaces)),
              url.scheme?.lowercased() == "http" else { return false }
        let host = (url.host ?? "").lowercased()
        return !(host == "localhost" || host == "127.0.0.1" || host == "::1")
    }
    var hasValidCredentials: Bool {
        !serverURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    // MARK: - Sync Status
    /// Setting this to `false` is how the Stop buttons cancel a run. When the sync is
    /// running in the worker process, flipping the flag only stops the UI from updating —
    /// the child keeps uploading unless it is told to stop, so kill it here.
    var isSyncing = false {
        didSet {
            guard !isSyncing else { return }
            // Supersede the run before anything else. The worker exits on SIGTERM without a
            // `finished` message, which looks exactly like a crash — without this the failure
            // branch immediately restarted the whole sync in-process, so "Cancel" started a sync.
            syncRunID = UUID()
            if SyncWorkerClient.isRunning {
                SyncWorkerClient.terminateAll()
                AppLogger.shared.info("Sync worker stopped on request", category: "Sync")
                // The worker cannot write its own closing row, and left in progress it showed up in
                // History as "Failed — 0 uploaded" even after a clean stop.
                Task { [weak self] in
                    _ = try? await LedgerStore.shared.closeOrphanedSyncSessions(
                        status: .cancelled,
                        reason: "Stopped by the user"
                    )
                    _ = self
                }
            }
        }
    }
    var syncProgress = SyncProgress()
    /// Bumped by every sync run; loops compare it to stop when they are superseded.
    var syncRunID = UUID()

    // MARK: - Ledger Stats
    var ledgerStats = LedgerStats()
    /// Rows the sync could not upload, newest first — what the "Failed" tile opens.
    var failedRecords: [LedgerRecord] = []

    // MARK: - Photos Library
    var photosAuthorization: PHAuthorizationStatus = .notDetermined
    /// Set when a sync was stopped because Photos access is missing, so the UI can
    /// offer the fix instead of a generic "check the logs".
    var photosAccessBlocked = false
    var scannedAssets: [AssetSummary] = []
    /// Bumped whenever a row inside `scannedAssets` changes. The array's `count` does not move on
    /// a per-asset edit, so views that copy it could not tell they were stale.
    var scanRevision = 0
    var isScanning = false
    var totalInLibrary: Int = 0
    var filteredOutCount: Int = 0
    var availableAlbums: [AlbumInfo] = []

    // MARK: - Selective Sync
    var selectedAssetCount: Int = 0
    var unresolvedConflictCount: Int = 0

    // MARK: - Scheduler, Menu Bar, Updater & Snapshots
    var syncScheduler: SyncScheduler?
    var menuBarController: MenuBarController?
    var snapshotManagerStarted = false

    // MARK: - Logs

    /// Set once the legacy Keychain migration has been attempted; keeps the app away
    /// from the Keychain entirely from then on.
    static let keychainMigrationKey = "immicloud.keychainMigrationAttempted"

    // MARK: - Initialization

    init() {
        // Before anything else: if another copy already owns the ledger, this launch must
        // not touch it (see InstanceGuard). Exiting here is safe — nothing has been opened.
        if InstanceGuard.standsAsideForRunningCopy() {
            exit(0)
        }

        let loaded = AppConfig.load()
        self.config = loaded
        self.serverURL = loaded.serverURL

        // Credentials live in an encrypted local file — no Keychain, no prompts.
        if let stored = CredentialStore.shared.load() {
            if !stored.apiKey.isEmpty { self.apiKey = stored.apiKey }
            if !stored.serverURL.isEmpty { self.serverURL = stored.serverURL }
            AppLogger.shared.info("Credentials loaded from encrypted local storage", category: "Credentials")
        } else if CredentialStore.shared.fileExists {
            // The file is there but did not open — see `credentialsUnreadable`.
            self.credentialsUnreadable = true
        } else if !UserDefaults.standard.bool(forKey: Self.keychainMigrationKey) {
            // One-time migration from the legacy Keychain item (best effort; if the
            // user dismisses the prompt the key can simply be re-entered in Settings).
            // Guarded by a persistent flag so the Keychain is never touched again —
            // otherwise macOS would keep prompting for a password on every launch.
            UserDefaults.standard.set(true, forKey: Self.keychainMigrationKey)
            Task { [weak self] in
                guard let self else { return }
                guard let legacy = try? await KeychainService.shared.loadAPIKey(),
                      !legacy.isEmpty else { return }
                self.apiKey = legacy
                try? CredentialStore.shared.save(ServerCredentials(serverURL: self.serverURL, apiKey: legacy))
                AppLogger.shared.info("Migrated API key from Keychain to encrypted local storage", category: "Credentials")
            }
        }

        // Check current Photos authorization
        self.photosAuthorization = PhotoLibraryService.shared.currentAuthorizationStatus()

        // A fresh install — or any build with a new bundle identifier, which macOS
        // treats as a different app — starts with no Photos grant at all. Ask once at
        // launch so the first automatic sync has a library to read, instead of
        // failing an hour later with "Sync failed". Guarded by isActive because a
        // prompt that cannot be shown (locked screen, launch at login) is recorded
        // as a refusal.
        // One registration per process: block-based observers are retained by the centre
        // until removed, and a second AppState (tests, or a rebuilt App struct) would add a
        // second registration that outlives every instance it points at.
        if !Self.didRegisterActivationObserver {
            Self.didRegisterActivationObserver = true
            NotificationCenter.default.addObserver(
                forName: NSApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in self?.promptForPhotosIfNeeded() }
            }
        }
        promptForPhotosIfNeeded()

        // Load ledger stats
        Task { [weak self] in
            _ = try? await LedgerStore.shared.closeOrphanedSyncSessions()
            await self?.refreshLedgerStats()
            await self?.refreshSelectionCount()
            await self?.refreshConflictCount()
        }

        AppLogger.shared.info("App initialized. Dry Run: \(loaded.isDryRun)", category: "App")
        if let startDate = loaded.startDate {
            AppLogger.shared.info("Start Date filter: \(Self.dateFormatter.string(from: startDate))", category: "App")
        }

        // Start SnapshotManager if enabled
        if loaded.snapshotsEnabled {
            SnapshotManager.shared.start()
            snapshotManagerStarted = true
        }

        // Background services belong to the process, not to a window. Started here because
        // the root view's `.task` only runs once a window exists — launching to the menu bar
        // (or with the window closed) left automatic sync switched off entirely.
        if !Self.isRunningTests && !Self.backgroundServicesStarted {
            Self.backgroundServicesStarted = true
            let scheduler = SyncScheduler(appState: self)
            syncScheduler = scheduler
            scheduler.start()

            let menuBar = MenuBarController(appState: self)
            menuBarController = menuBar
            menuBar.applyVisibility()

            // One silent update check a few seconds after launch, so an available release is
            // already visible when Settings is opened — and so a menu-bar-only app is not
            // dependent on the user remembering to press a button. No alert, no popup: the
            // result lands in Settings and in the log.
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(12))
                guard let self else { return }
                await UpdateService.shared.checkForUpdates(userInitiated: false)
            }
        }
    }

    private static var didRegisterActivationObserver = false
    private static var backgroundServicesStarted = false
    private static var isRunningTests: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || NSClassFromString("XCTestCase") != nil
    }

    // MARK: - Snapshots

    func setSnapshotsEnabled(_ enabled: Bool) {
        config.snapshotsEnabled = enabled
        if enabled && !snapshotManagerStarted {
            SnapshotManager.shared.start()
            snapshotManagerStarted = true
        } else if !enabled && snapshotManagerStarted {
            SnapshotManager.shared.stop()
            snapshotManagerStarted = false
        }
    }

    // MARK: - Credential Management

    @discardableResult
    func saveAPIKey(_ key: String) async -> Bool {
        self.apiKey = key
        do {
            try CredentialStore.shared.save(ServerCredentials(serverURL: serverURL, apiKey: key))
            credentialsUnreadable = false
            AppLogger.shared.info("Credentials saved to encrypted local storage", category: "Credentials")
            return true
        } catch {
            AppLogger.shared.error("Failed to save credentials: \(ErrorText.describe(error))", category: "Credentials")
            return false
        }
    }

    func deleteAPIKey() async {
        self.apiKey = ""
        CredentialStore.shared.delete()
        AppLogger.shared.info("Credentials removed from encrypted local storage", category: "Credentials")
    }

    // MARK: - Ledger

    func refreshLedgerStats() async {
        do {
            let stats = try await LedgerStore.shared.stats()
            self.ledgerStats = stats
        } catch {
            AppLogger.shared.error("Failed to load ledger stats: \(ErrorText.describe(error))", category: "Ledger")
        }
    }

    // MARK: - Conflict Resolution

    /// Carries out a resolution and then records it.
    ///
    /// The two destructive options used to only stamp `resolution` on the row, so the sheet closed
    /// with a green "Resolved" while nothing had happened on the server. This returns false when the
    /// server call fails, so the sheet can say so instead of dismissing.
    func resolveConflict(_ conflict: SyncConflict, with resolution: ConflictResolution) async -> Bool {
        guard let conflictId = conflict.id else { return false }

        do {
            switch resolution {
            case .skip:
                break

            case .deleteServer:
                guard let immichId = conflict.immichAssetId, !immichId.isEmpty else {
                    throw AppError.conflictResolutionFailed("This conflict has no server asset to delete")
                }
                let client = ImmichClient(baseURL: serverURL, apiKey: apiKey)
                try await client.deleteAssets(ids: [immichId], force: false)
                // Recorded as ignored so the next sync does not put it straight back.
                try await LedgerStore.shared.markAsIgnored(localAssetId: conflict.localAssetId)

            case .reUpload:
                if let immichId = conflict.immichAssetId, !immichId.isEmpty {
                    let client = ImmichClient(baseURL: serverURL, apiKey: apiKey)
                    try await client.deleteAssets(ids: [immichId], force: false)
                }
                try await LedgerStore.shared.resetForReUpload(localAssetId: conflict.localAssetId)

            case .keepBoth:
                // Local becomes uploadable again; the server copy stays where it is.
                try await LedgerStore.shared.resetForReUpload(localAssetId: conflict.localAssetId)
            }

            try await LedgerStore.shared.resolveConflict(id: conflictId, resolution: resolution)
            AppLogger.shared.info("Conflict \(conflictId) resolved with: \(resolution.rawValue)", category: "Conflict")
            await refreshLedgerStats()
            await refreshConflictCount()
            return true
        } catch {
            AppLogger.shared.error(
                "Conflict \(conflictId) could not be resolved (\(resolution.rawValue)): \(ErrorText.describe(error))",
                category: "Conflict"
            )
            return false
        }
    }

    // MARK: - Failed Assets

    func loadFailedRecords() async {
        do {
            failedRecords = try await LedgerStore.shared.failedRecords()
        } catch {
            AppLogger.shared.error("Failed to load failed assets: \(ErrorText.describe(error))", category: "Ledger")
        }
    }

    /// Re-queue every failed asset and start a sync straight away — the server may simply have been
    /// down when they were first tried.
    func retryFailedAssets() async {
        do {
            let count = try await LedgerStore.shared.requeueFailedAssets()
            guard count > 0 else { return }
            AppLogger.shared.info("\(count) failed assets re-queued for upload", category: "Ledger")
            await loadFailedRecords()
            await refreshLedgerStats()
            // Not awaited: the caller is a sheet button, and a sync can run for an hour.
            Task { await runSync() }
        } catch {
            AppLogger.shared.error("Failed to re-queue failed assets: \(ErrorText.describe(error))", category: "Ledger")
        }
    }

    /// Stop retrying them: they stay in the ledger, counted as ignored.
    func ignoreFailedAssets() async {
        do {
            let count = try await LedgerStore.shared.ignoreFailedAssets(reason: "Ignored from the failed-uploads list")
            guard count > 0 else { return }
            AppLogger.shared.info("\(count) failed assets marked as ignored", category: "Ledger")
            await loadFailedRecords()
            await refreshLedgerStats()
        } catch {
            AppLogger.shared.error("Failed to ignore failed assets: \(ErrorText.describe(error))", category: "Ledger")
        }
    }

    @discardableResult
    func resetLedger() async -> Bool {
        guard !isSyncing else {
            AppLogger.shared.warning("Refusing to reset the ledger while a sync is running", category: "Ledger")
            return false
        }
        do {
            try await LedgerStore.shared.resetLedger()
            await refreshLedgerStats()
            AppLogger.shared.warning("Ledger has been reset", category: "Ledger")
            return true
        } catch {
            AppLogger.shared.error("Failed to reset ledger: \(ErrorText.describe(error))", category: "Ledger")
            return false
        }
    }

    func refreshSelectionCount() async {
        do {
            selectedAssetCount = try await LedgerStore.shared.getSelectionCount()
        } catch {
            AppLogger.shared.error("Failed to load selection count: \(ErrorText.describe(error))", category: "Ledger")
        }
    }

    func refreshConflictCount() async {
        do {
            unresolvedConflictCount = try await LedgerStore.shared.getUnresolvedConflictCount()
        } catch {
            // Silently ignore - conflicts feature may not be used yet
        }
    }

    func exportLedger(to url: URL) async -> Bool {
        do {
            try await LedgerStore.shared.exportDatabase(to: url)
            AppLogger.shared.info("Ledger exported to \(url.lastPathComponent)", category: "Ledger")
            return true
        } catch {
            AppLogger.shared.error("Export failed: \(ErrorText.describe(error))", category: "Ledger")
            return false
        }
    }

    func importLedger(from url: URL) async -> Bool {
        // The worker has its own connection to the file this is about to replace.
        guard !isSyncing, !SyncWorkerClient.isRunning else {
            AppLogger.shared.warning("Refusing to import a ledger while a sync is running", category: "Ledger")
            return false
        }
        do {
            try await LedgerStore.shared.importDatabase(from: url)
            // Reload config after import (config.json may have been replaced)
            self.config = AppConfig.load()
            self.serverURL = config.serverURL
            await refreshLedgerStats()
            AppLogger.shared.info("Ledger imported from \(url.lastPathComponent)", category: "Ledger")
            return true
        } catch {
            AppLogger.shared.error("Import failed: \(ErrorText.describe(error))", category: "Ledger")
            return false
        }
    }

    // MARK: - Data Folder

    static var dataDirectoryURL: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return AppPaths.dataDirectory
    }

    func showDataFolderInFinder() {
        let url = Self.dataDirectoryURL
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        NSWorkspace.shared.open(url)
    }

    // MARK: - Photos Library

    func requestPhotosAccess() async {
        let status = await PhotoLibraryService.shared.requestAccess()
        self.photosAuthorization = status
        switch status {
        case .authorized:
            AppLogger.shared.info("Photos library access granted", category: "Photos")
        case .limited:
            AppLogger.shared.warning("Photos library access limited", category: "Photos")
        case .denied:
            AppLogger.shared.error("Photos library access denied", category: "Photos")
        case .restricted:
            AppLogger.shared.error("Photos library access restricted", category: "Photos")
        default:
            AppLogger.shared.warning("Photos library authorization: \(status.rawValue)", category: "Photos")
        }
    }

    /// Sends the user to the Photos privacy pane so they can grant full library
    /// access. macOS offers no in-app picker for expanding a limited selection,
    /// so sync otherwise silently covers only the subset picked at first launch.
    func managePhotoAccess() {
        if PhotoLibraryService.shared.openPhotosPrivacySettings() {
            AppLogger.shared.info("Opened Photos privacy settings", category: "Photos")
        } else {
            AppLogger.shared.warning("Could not open Photos privacy settings", category: "Photos")
        }
    }

    /// Ask for Photos access the first time the app is actually in front of the
    /// user. The sync preflight cannot do this from a background launch: macOS only
    /// shows the prompt for an active app, and an unanswered request is recorded as
    /// a refusal — which would silently break every later sync.
    private var isAskingForPhotos = false
    func promptForPhotosIfNeeded() {
        // NSApp is an implicitly unwrapped optional: it is nil until NSApplication
        // exists. AppState is built by SwiftUI (and by the XCTest host) before that,
        // so touching it unguarded traps on launch — and the trap lands before the
        // test bundle can connect, killing the whole run.
        guard photosAuthorization == .notDetermined, NSApp?.isActive == true, !isAskingForPhotos else { return }
        isAskingForPhotos = true
        Task { [weak self] in
            let status = await PhotoLibraryService.shared.requestAccess()
            guard let self else { return }
            self.isAskingForPhotos = false
            self.photosAuthorization = status
            AppLogger.shared.info("Photos access prompt answered: \(status.rawValue)", category: "Photos")
        }
    }

    func scanPhotosLibrary() async {
        guard !isScanning else { return }
        isScanning = true
        scannedAssets = []

        AppLogger.shared.info("Scanning Photos library...", category: "Photos")

        // Ensure authorization
        if photosAuthorization != .authorized && photosAuthorization != .limited {
            await requestPhotosAccess()
        }

        guard photosAuthorization == .authorized || photosAuthorization == .limited else {
            AppLogger.shared.error("Cannot scan: Photos access not authorized", category: "Photos")
            isScanning = false
            return
        }

        let result = await PhotoLibraryService.shared.fetchAssets(after: config.startDate, filterConfig: config.filterConfig)
        totalInLibrary = result.totalInLibrary
        filteredOutCount = result.filteredOut

        AppLogger.shared.info(
            "Found \(result.assets.count) assets (\(result.filteredOut) filtered by Start Date, \(result.totalInLibrary) total)",
            category: "Photos"
        )

        // Build AssetSummary list with resource info
        var summaries: [AssetSummary] = []
        summaries.reserveCapacity(result.assets.count)

        for (index, phAsset) in result.assets.enumerated() {
            // 28k sequential resource lookups on the main actor left the window unresponsive
            // during a scan. Yield regularly so the run loop can draw, and stop early when the
            // caller's task was cancelled (quitting, or a newer scan started).
            if index % 200 == 0 {
                if Task.isCancelled {
                    AppLogger.shared.info("Scan cancelled after \(index) assets", category: "Photos")
                    isScanning = false
                    return
                }
                await Task.yield()
            }
            let resourceInfo = await PhotoLibraryService.shared.resourceInfo(for: phAsset)

            let mediaType: MediaType
            switch phAsset.mediaType {
            case .image: mediaType = .photo
            case .video: mediaType = .video
            default: mediaType = .unknown
            }

            let summary = AssetSummary(
                id: phAsset.localIdentifier,
                localAssetId: phAsset.localIdentifier,
                filename: resourceInfo?.filename ?? "Unknown",
                creationDate: phAsset.creationDate,
                mediaType: mediaType,
                fileSize: resourceInfo?.fileSize,
                pixelWidth: phAsset.pixelWidth,
                pixelHeight: phAsset.pixelHeight,
                duration: phAsset.duration > 0 ? phAsset.duration : nil,
                status: .new
            )
            summaries.append(summary)
        }

        // Batch-fetch ledger records to populate real status, fingerprint, and immichAssetId
        let allIds = summaries.map { $0.localAssetId }
        let ledgerRecords = (try? await LedgerStore.shared.recordsForAssets(localAssetIds: allIds)) ?? [:]
        for i in summaries.indices {
            let id = summaries[i].localAssetId
            if let record = ledgerRecords[id] {
                summaries[i].status = AssetStatus(rawValue: record.status) ?? .new
                summaries[i].fingerprint = record.fingerprint
                summaries[i].immichAssetId = record.immichAssetId
            }
        }

        scannedAssets = summaries
        isScanning = false

        AppLogger.shared.info("Scan complete: \(summaries.count) assets ready", category: "Photos")
    }

    func markNeverUpload(localAssetId: String) async {
        do {
            try await LedgerStore.shared.markAsIgnored(localAssetId: localAssetId)
            if let idx = scannedAssets.firstIndex(where: { $0.localAssetId == localAssetId }) {
                scannedAssets[idx].status = .ignored
                scannedAssets[idx].immichAssetId = nil
                scanRevision += 1
            }
            AppLogger.shared.info("Marked asset as Never Upload: \(localAssetId)", category: "Preview")
        } catch {
            AppLogger.shared.error("Failed to mark asset as ignored: \(ErrorText.describe(error))", category: "Preview")
        }
    }

    // MARK: - Sync Entry Point

    /// The one place that starts a sync. Everything (scheduler, menu bar, commands, views)
    /// goes through here, so the decision "who runs this sync" lives in one spot.
    ///
    /// A full sync enumerates the whole library and holds upload buffers; in the app process
    /// those pages are never returned to the system, which is what kept the idle footprint at
    /// 90–130 MB. The default is therefore to hand the run to a separate process and let its
    /// memory disappear when it exits. It falls back to an in-process run whenever the worker
    /// cannot be used (Photos permission not granted yet — only the app can show the prompt —
    /// or the worker failed to start), so a sync never silently does nothing.
    func runSync(resuming: Bool = false) async {
        guard !isSyncing else {
            AppLogger.shared.info("Sync already running — start request ignored", category: "Sync")
            return
        }
        guard hasValidCredentials else {
            AppLogger.shared.error("Cannot sync: server credentials not configured", category: "Sync")
            return
        }

        guard Self.shouldRunSyncInWorker(config: config) else {
            await SyncEngine(host: self).startSync(resuming: resuming)
            return
        }

        await runSyncInWorker(resuming: resuming)
    }

    private static func shouldRunSyncInWorker(config: AppConfig) -> Bool {
        guard config.syncInWorker else { return false }
        if ProcessInfo.processInfo.environment["IMMICLOUD_NO_WORKER"] == "1" { return false }
        // Read the live authorization rather than the cached one: `.notDetermined` means the
        // prompt still has to be shown, and only the app can show it. Anything not granted
        // runs in-process so the existing "Photos access blocked" UI appears.
        let status = PhotoLibraryService.shared.currentAuthorizationStatus()
        return status == .authorized || status == .limited
    }

    private func runSyncInWorker(resuming: Bool) async {
        isSyncing = true
        syncProgress = SyncProgress()
        let runID = UUID()
        syncRunID = runID
        menuBarController?.startSyncingAnimation()
        AppLogger.shared.info("Sync started (worker process)", category: "Sync")

        // The worker opens Photos and waits for iCloud originals before it scans, and it reports
        // nothing until that wait is over — a minute of spinner over the word "Idle" reads as a
        // hang. The phase is set here, in the UI process, so it shows up immediately.
        if config.wakePhotosBeforeSync {
            syncProgress.phase = .preparing
            AppLogger.shared.info(
                "Waking Photos first — waiting \(config.photosWakeDelay)s for iCloud originals",
                category: "Sync"
            )
        }

        let outcome = await SyncWorkerClient.run(
            resuming: resuming,
            onProgress: { [weak self] progress in
                guard let self, self.syncRunID == runID, self.isSyncing else { return }
                self.syncProgress = progress
            },
            onLog: { event in
                AppLogger.shared.log(event.message, level: event.level, category: event.category)
            }
        )

        // A newer run took over (or the user stopped this one): leave its state alone.
        guard syncRunID == runID else { return }

        switch outcome {
        case .finished(let result):
            syncProgress = result.progress
            AppLogger.shared.info(
                "Worker sync finished — \(result.progress.uploadedAssets) uploaded, " +
                "\(result.progress.failedAssets) failed, \(result.progress.skippedAssets) already synced",
                category: "Sync"
            )
            photosAccessBlocked = result.photosAccessBlocked
            isSyncing = false
            menuBarController?.stopSyncingAnimation(hadErrors: syncProgress.failedAssets > 0)
            await refreshLedgerStats()
            await refreshSelectionCount()

        case .failed(let reason):
            isSyncing = false
            menuBarController?.stopSyncingAnimation(hadErrors: true)
            AppLogger.shared.warning(
                "Worker sync failed (\(reason)) — retrying in this process",
                category: "Sync"
            )
            await SyncEngine(host: self).startSync(resuming: resuming)
        }
    }

    func forceReUpload(localAssetId: String) async {
        guard !isSyncing else {
            AppLogger.shared.warning("Cannot force re-upload while sync is in progress", category: "Preview")
            return
        }
        guard hasValidCredentials else {
            AppLogger.shared.error("Cannot force re-upload: server credentials not configured", category: "Preview")
            return
        }
        do {
            try await LedgerStore.shared.resetForReUpload(localAssetId: localAssetId)
            AppLogger.shared.info("Reset ledger record for re-upload: \(localAssetId)", category: "Preview")

            // isSyncing must be true so processAssetWithRetry's guard passes
            isSyncing = true
            let syncEngine = SyncEngine(host: self)
            await syncEngine.forceUploadSingleAsset(localAssetId: localAssetId)
            isSyncing = false

            // Refresh status from ledger
            if let record = try? await LedgerStore.shared.record(forLocalAssetId: localAssetId),
               let idx = scannedAssets.firstIndex(where: { $0.localAssetId == localAssetId }) {
                scannedAssets[idx].status = AssetStatus(rawValue: record.status) ?? .new
                scannedAssets[idx].immichAssetId = record.immichAssetId
                scanRevision += 1
            }
        } catch {
            isSyncing = false
            AppLogger.shared.error("Force re-upload failed: \(ErrorText.describe(error))", category: "Preview")
        }
    }

    /// Kept for callers that only have the id at hand; the cache owns the storage and the
    /// eviction policy, so no image ever ends up in `scannedAssets`.
    func loadThumbnail(for assetId: String) async {
        _ = await ThumbnailCache.shared.thumbnail(for: assetId)
    }

    // MARK: - Helpers

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .none
        return f
    }()
}

// MARK: - SidebarTab

enum SidebarTab: String, CaseIterable, Identifiable {
    case dashboard = "Dashboard"
    case sync = "Sync"
    case selectiveSync = "Selective"
    case albums = "Albums"
    case history = "History"
    case serverDiff = "Server Diff"
    case conflicts = "Conflicts"
    case preview = "Preview"
    case logs = "Logs"
    case settings = "Settings"

    var id: Self { self }

    var icon: String {
        switch self {
        case .dashboard: return "square.grid.2x2"
        case .sync: return "arrow.triangle.2.circlepath"
        case .selectiveSync: return "checkmark.square.fill"
        case .albums: return "rectangle.stack"
        case .history: return "clock"
        case .serverDiff: return "arrow.left.arrow.right"
        case .conflicts: return "exclamationmark.triangle"
        case .preview: return "photo.on.rectangle"
        case .logs: return "doc.text"
        case .settings: return "gear"
        }
    }
}
