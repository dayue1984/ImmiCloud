import Foundation
import Photos
import AppKit

@MainActor
final class SyncEngine {
    private let host: SyncHost
    private var checkpointCounter = 0
    private var pendingCheckpointIds: [String] = []
    // PERF: the checkpoint rewrites the entire processed-id set each time.
    // Saving every 10 assets meant hundreds of MB–GBs of writes per large sync,
    // all encoded on the main actor. The ledger already records every upload,
    // so a coarser checkpoint only loses a few re-checks on resume.
    private let checkpointInterval = 200
    private var currentSession: SyncSession?
    private var pendingTail: Task<Void, Never>?
    /// Identity of this sync run; see startSync.
    private var runID = UUID()
    var isCurrentRun: Bool { host.isSyncing && host.syncRunID == runID }

    /// True when this loop must stop. A superseded run exits without touching the
    /// shared state — calling finishSync() there would cancel the run that replaced it.
    private func stopIfSuperseded() -> Bool {
        if host.syncRunID != runID { return true }
        if !host.isSyncing {
            handleCancellation()
            return true
        }
        return false
    }
    private var sessionBytesTransferred: Int64 = 0

    init(host: SyncHost) {
        self.host = host
    }

    // MARK: - Photos Preflight

    /// Verify Photos access before every sync, and ask for it when it was never
    /// granted. Rebuilding an app (new signature, new bundle identifier) orphans
    /// the old TCC grant: the app then launches normally but every fetch comes
    /// back empty, which the user only sees as a bare "Sync failed".
    private func ensurePhotosAccess() async -> Bool {
        var status = PhotoLibraryService.shared.currentAuthorizationStatus()

        if status == .notDetermined {
            // NSApp is nil until NSApplication exists; treat "no app object yet" as
            // "cannot show a prompt right now" instead of trapping.
            guard NSApp?.isActive == true else {
                AppLogger.shared.warning(
                    "Sync skipped: Photos access has not been granted yet and the app is not frontmost",
                    category: "Photos")
                return false
            }
            AppLogger.shared.info("Asking for Photos access before sync", category: "Photos")
            status = await PhotoLibraryService.shared.requestAccess()
        }

        host.photosAuthorization = status

        guard status == .authorized || status == .limited else {
            host.photosAccessBlocked = true
            host.syncProgress.phase = .failed
            AppLogger.shared.error(
                "Sync stopped: Photos access is \(status == .denied ? "denied" : "restricted"). " +
                "Enable ImmiCloud in System Settings > Privacy & Security > Photos.",
                category: "Photos")
            notifyPhotosAccessOnce()
            return false
        }

        host.photosAccessBlocked = false
        return true
    }

    /// At most one notification per 12 h: a denied grant would otherwise fire on
    /// every hourly automatic sync.
    private static var lastAccessNotice: Date?
    private func notifyPhotosAccessOnce() {
        if let last = Self.lastAccessNotice, Date().timeIntervalSince(last) < 12 * 3600 { return }
        Self.lastAccessNotice = Date()
        AppDelegate.postSyncFailedNotification(
            error: T("Photos access is off. Open System Settings > Privacy & Security > Photos and enable ImmiCloud."))
    }

    // MARK: - Main Sync Pipeline

    func startSync(resuming: Bool = false) async {
        // Claim the run synchronously, before the first suspension. The permission
        // preflight below awaits, and every start request that arrived during that
        // await slipped past this guard: a dozen upload loops sharing one progress
        // object, "5 737 to go" that never reached the end.
        guard !host.isSyncing else {
            AppLogger.shared.info("Sync already running — start request ignored", category: "Sync")
            return
        }
        guard host.hasValidCredentials else {
            AppLogger.shared.error("Cannot sync: server credentials not configured", category: "Sync")
            return
        }

        host.isSyncing = true
        host.syncProgress = SyncProgress()
        RuntimeStateMarker.note("syncing")

        // Identifies this run. A loop only keeps going while it is still the run the
        // app believes in, so a stale loop left over from an older start exits.
        runID = UUID()
        host.syncRunID = runID

        // Preflight: ask for Photos access instead of failing silently later.
        guard await ensurePhotosAccess() else {
            if host.syncRunID == runID { host.isSyncing = false }
            return
        }
        guard isCurrentRun else { return }
        let isDryRun = host.config.isDryRun
        let filterConfig = host.config.filterConfig
        sessionBytesTransferred = 0
        checkpointCounter = 0
        pendingCheckpointIds.removeAll(keepingCapacity: true)

        if !resuming {
            // A checkpoint left by an earlier run (often a dry run, whose ids were never uploaded)
            // would otherwise be appended to, and "Resume" would skip assets that have no ledger
            // row at all.
            SyncCheckpoint.clear()
        }

        // Create sync session for progress persistence
        do {
            currentSession = try await LedgerStore.shared.createSyncSession(isDryRun: isDryRun)
        } catch {
            AppLogger.shared.warning("Failed to create sync session: \(ErrorText.describe(error))", category: "Sync")
        }

        AppLogger.shared.info("Sync started\(isDryRun ? " [DRY RUN]" : "")", category: "Sync")

        // --- Phase 0: Wake Photos (optional) ---
        if host.config.wakePhotosBeforeSync {
            // Say what the wait is for: opening Photos for a minute is deliberate, but a spinner
            // over the word "Idle" makes this look like the app has hung.
            host.syncProgress.phase = .preparing
            await PhotosWaker.wakeAndWait(seconds: host.config.photosWakeDelay)
            if stopIfSuperseded() { return }
        }

        // --- Phase 1: Scan Photos Library ---
        host.syncProgress.phase = .scanning

        // Access can also be revoked while a sync is running.
        let authStatus = PhotoLibraryService.shared.currentAuthorizationStatus()
        guard authStatus == .authorized || authStatus == .limited else {
            host.photosAccessBlocked = true
            AppLogger.shared.error("Cannot sync: Photos access was revoked", category: "Sync")
            finishSync(phase: .failed)
            return
        }

        // Selection is loaded before fetching: "Selective Only" must not enumerate the whole
        // library first, and "Combined" has to add the selection to whatever the filters return.
        var selectedAssetIds: Set<String> = []
        if filterConfig.syncMode == .selectiveOnly || filterConfig.syncMode == .combined {
            do {
                selectedAssetIds = try await LedgerStore.shared.getSelectedAssetIds()
                AppLogger.shared.info("Selective sync: \(selectedAssetIds.count) assets selected", category: "Sync")
            } catch {
                AppLogger.shared.warning("Failed to load selected assets: \(ErrorText.describe(error))", category: "Sync")
            }
        }

        let fetchResult: PhotoLibraryService.FetchResult
        if filterConfig.syncMode == .selectiveOnly {
            let selected = await PhotoLibraryService.shared.fetchAssets(
                withLocalIdentifiers: Array(selectedAssetIds)
            )
            fetchResult = PhotoLibraryService.FetchResult(
                assets: selected,
                totalInLibrary: selected.count,
                filteredOut: 0
            )
            if selected.isEmpty {
                AppLogger.shared.warning("Selective sync is on but nothing is selected — nothing to do", category: "Sync")
            }
        } else {
            let filtered = await PhotoLibraryService.shared.fetchAssets(
                after: host.config.startDate,
                filterConfig: filterConfig
            )
            if filterConfig.syncMode == .combined, !selectedAssetIds.isEmpty {
                // Selected assets are synced even when a filter would have excluded them.
                let known = Set(filtered.assets.map(\.localIdentifier))
                let extraIds = selectedAssetIds.subtracting(known)
                let extra = await PhotoLibraryService.shared.fetchAssets(withLocalIdentifiers: Array(extraIds))
                if !extra.isEmpty {
                    AppLogger.shared.info("Combined sync: adding \(extra.count) selected assets outside the filters", category: "Sync")
                }
                fetchResult = PhotoLibraryService.FetchResult(
                    assets: filtered.assets + extra,
                    totalInLibrary: filtered.totalInLibrary + extra.count,
                    filteredOut: filtered.filteredOut
                )
            } else {
                fetchResult = filtered
            }
        }

        AppLogger.shared.info(
            "Scanned \(fetchResult.assets.count) assets (\(fetchResult.filteredOut) filtered by Start Date, \(fetchResult.totalInLibrary) total in library)",
            category: "Sync"
        )

        if stopIfSuperseded() { return }

        // --- Phase 2: Filter against ledger ---
        host.syncProgress.phase = .filtering

        var assetsToProcess: [PHAsset] = []

        // Load checkpoint if resuming
        let checkpoint: SyncCheckpoint? = resuming ? SyncCheckpoint.load() : nil
        if let checkpoint {
            AppLogger.shared.info("Resuming from checkpoint: \(checkpoint.processedAssetIds.count) assets already processed", category: "Sync")
        }

        // PERF: one query for the whole ledger instead of one per asset.
        // Previously this loop awaited a SQL lookup per asset — tens of thousands
        // of actor hops and queries on the main actor for a large library.
        let settledAssetIds: Set<String>
        do {
            settledAssetIds = try await LedgerStore.shared.syncedOrIgnoredAssetIds()
        } catch {
            // SAFETY: without ledger state we cannot tell what is already uploaded.
            // Abort rather than risk re-uploading the entire library.
            AppLogger.shared.error("Failed to read ledger state, aborting sync: \(ErrorText.describe(error))", category: "Sync")
            finishSync(phase: .failed)
            return
        }

        ImmichClient.sweepStaleUploadTemps()

        // Close out failures whose asset no longer exists (deleted, or sitting in Recently
        // Deleted). They can never succeed, and left in the ledger they keep the dashboard's
        // "Failed" count up for ever with nothing the user could do about it.
        // Only with full access: under "Limited" the fetch returns a subset, and every failure
        // outside that subset would look deleted and be closed out wrongly.
        if authStatus == .authorized {
            await reconcileVanishedFailures()
        }

        var skippedByFilter = 0

        for phAsset in fetchResult.assets {
            if stopIfSuperseded() { return }

            // Skip if already in checkpoint
            if let checkpoint, checkpoint.processedAssetIds.contains(phAsset.localIdentifier) {
                skippedByFilter += 1
                continue
            }

            // Apply sync mode filter
            switch filterConfig.syncMode {
            case .selectiveOnly:
                // Only process assets that are manually selected
                if !selectedAssetIds.contains(phAsset.localIdentifier) {
                    skippedByFilter += 1
                    continue
                }
            case .combined:
                // Process if either selected or passes filters (filters already applied in fetch)
                // Just proceed - filters were applied during fetch
                break
            case .filterBased:
                // Default behavior - no additional filtering
                break
            }

            if settledAssetIds.contains(phAsset.localIdentifier) {
                skippedByFilter += 1
            } else {
                assetsToProcess.append(phAsset)
            }
        }

        // Publish once instead of one UI notification per asset
        host.syncProgress.skippedAssets += skippedByFilter

        AppLogger.shared.info(
            "\(assetsToProcess.count) new assets to process, \(host.syncProgress.skippedAssets) already in ledger",
            category: "Sync"
        )

        host.syncProgress.totalAssets = assetsToProcess.count

        if stopIfSuperseded() { return }

        if assetsToProcess.isEmpty {
            AppLogger.shared.info("Nothing to upload — all assets already synced", category: "Sync")
            SyncCheckpoint.clear()
            finishSync(phase: .complete)
            return
        }

        // --- Phase 3+4: Fingerprint + Upload (concurrent) ---
        host.syncProgress.phase = .uploading
        host.menuBarController?.startSyncingAnimation()
        let client = ImmichClient(baseURL: host.serverURL, apiKey: host.apiKey)
        let concurrency = max(1, min(host.config.concurrentUploadCount, 5))
        checkpointCounter = 0

        // Track processed asset IDs for checkpoint
        var processedIds = checkpoint?.processedAssetIds ?? Set<String>()

        if concurrency == 1 {
            // Sequential path
            for phAsset in assetsToProcess {
                if stopIfSuperseded() { return }
                let settled = await processAssetWithRetry(phAsset, client: client, isDryRun: isDryRun)
                if settled {
                    processedIds.insert(phAsset.localIdentifier)
                    noteProcessed(phAsset.localIdentifier, totalAssets: fetchResult.assets.count, isDryRun: isDryRun)
                }
            }
        } else {
            // Concurrent path using TaskGroup
            var index = 0
            await withTaskGroup(of: String?.self) { group in
                // Seed the group with initial tasks
                while index < min(concurrency, assetsToProcess.count) {
                    let asset = assetsToProcess[index]
                    index += 1
                    group.addTask { [weak self] in
                        guard let self else { return nil }
                        let settled = await self.processAssetWithRetry(asset, client: client, isDryRun: isDryRun)
                        return settled ? asset.localIdentifier : nil
                    }
                    host.syncProgress.activeUploadCount = min(index, concurrency)
                }

                // As each task completes, add the next one
                for await completedId in group {
                    if stopIfSuperseded() {
                        group.cancelAll()
                        break
                    }
                    // Only assets that actually settled go into the checkpoint. Recording
                    // failures there made a resumed sync skip them for good.
                    if let completedId {
                        processedIds.insert(completedId)
                        noteProcessed(completedId, totalAssets: fetchResult.assets.count, isDryRun: isDryRun)
                    }

                    if index < assetsToProcess.count {
                        let asset = assetsToProcess[index]
                        index += 1
                        host.syncProgress.activeUploadCount = min(host.syncProgress.activeUploadCount + 1, concurrency)
                        group.addTask { [weak self] in
                            guard let self else { return nil }
                            let settled = await self.processAssetWithRetry(asset, client: client, isDryRun: isDryRun)
                            return settled ? asset.localIdentifier : nil
                        }
                    } else {
                        host.syncProgress.activeUploadCount = max(0, host.syncProgress.activeUploadCount - 1)
                    }
                }
            }
        }

        if stopIfSuperseded() { return }

        // Clear checkpoint on successful completion
        SyncCheckpoint.clear()
        host.syncProgress.activeUploadCount = 0

        let p = host.syncProgress
        let summary = "\(p.uploadedAssets) uploaded, \(p.skippedAssets) skipped, \(p.failedAssets) failed"
        AppLogger.shared.info("Sync complete\(isDryRun ? " [DRY RUN]" : ""): \(summary)", category: "Sync")
        finishSync(phase: .complete)
    }

    // MARK: - Per-Asset Processing with Retry

    @discardableResult
    func processAssetWithRetry(_ phAsset: PHAsset, client: ImmichClient, isDryRun: Bool) async -> Bool {
        let retryEnabled = host.config.retryEnabled
        // Comes from config.json with no validation; a negative value makes 0...maxRetries trap.
        let maxRetries = max(0, min(host.config.maxRetries, 10))
        let policy = RetryPolicy(maxRetries: maxRetries)

        // Pre-resolve filename once so retry logs are human-readable
        let resourceInfo = await PhotoLibraryService.shared.resourceInfo(for: phAsset)
        let filename = resourceInfo?.filename ?? phAsset.localIdentifier

        let mediaType: MediaType
        switch phAsset.mediaType {
        case .image: mediaType = .photo
        case .video: mediaType = .video
        default: mediaType = .unknown
        }

        var lastError: Error?

        for attempt in 0...maxRetries {
            guard isCurrentRun else { return false }

            if attempt > 0 {
                if !retryEnabled { break }
                let delay = policy.delay(forAttempt: attempt - 1)
                AppLogger.shared.info(
                    "Retry \(attempt)/\(maxRetries) for '\(filename)' after \(String(format: "%.1f", delay))s — \(lastError?.localizedDescription ?? "unknown error")",
                    category: "Sync"
                )
                host.syncProgress.retryCount += 1
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                guard isCurrentRun else { return false }
            }

            do {
                try await processAsset(phAsset, client: client, isDryRun: isDryRun)
                return true // Success — exit retry loop
            } catch {
                lastError = error
                if !RetryPolicy.isRetryable(error) {
                    break // Non-retryable error — don't retry
                }
            }
        }

        // A cancelled run is not a failure: the upload was stopped on purpose, and writing a
        // failed row (sometimes for bytes the server already had) is worse than writing nothing.
        guard isCurrentRun else { return false }

        // All retries exhausted — record final failure
        if let error = lastError {
            AppLogger.shared.error(
                "Failed after \(maxRetries) retries: '\(filename)' — \(ErrorText.describe(error))",
                category: "Sync"
            )
            await recordFailure(
                localId: phAsset.localIdentifier, fingerprint: nil, date: phAsset.creationDate,
                mediaType: mediaType, error: ErrorText.describe(error), isDryRun: isDryRun
            )
        }
        return false
    }

    // MARK: - Failure Housekeeping

    /// A failed row whose asset has left the library is not a failure any more — nothing will ever
    /// retry it, because Photos will not hand it back. Close it out so the counts stay honest.
    private func reconcileVanishedFailures() async {
        do {
            let failed = try await LedgerStore.shared.failedAssetIds()
            guard !failed.isEmpty else { return }
            let stillThere = await PhotoLibraryService.shared.existingIdentifiers(among: failed)
            let gone = failed.filter { !stillThere.contains($0) }
            guard !gone.isEmpty else { return }
            let closed = try await LedgerStore.shared.ignoreFailedAssets(
                ids: gone,
                reason: "This item is no longer in the photo library"
            )
            AppLogger.shared.info(
                "\(closed) failed assets are no longer in the library — marked as ignored",
                category: "Sync"
            )
        } catch {
            AppLogger.shared.warning(
                "Could not reconcile failed assets: \(ErrorText.describe(error))",
                category: "Sync"
            )
        }
    }

    // MARK: - Per-Asset Processing (throws for retry)

    private func processAsset(_ phAsset: PHAsset, client: ImmichClient, isDryRun: Bool) async throws {
        let localId = phAsset.localIdentifier
        let resourceInfo = await PhotoLibraryService.shared.resourceInfo(for: phAsset)
        let filename = resourceInfo?.filename ?? "unknown"
        let estimatedSize = resourceInfo?.fileSize ?? 0
        host.syncProgress.currentAssetName = filename

        let mediaType: MediaType
        switch phAsset.mediaType {
        case .image: mediaType = .photo
        case .video: mediaType = .video
        default: mediaType = .unknown
        }

        // Step 1: Materialize asset data from iCloud/local storage (with timeout)
        let sizeHint = estimatedSize > 0
            ? " (~\(ByteCountFormatter.string(fromByteCount: estimatedSize, countStyle: .file)))"
            : ""
        AppLogger.shared.debug("Materializing \(filename)\(sizeHint)...", category: "Sync")
        let materializeStart = Date()

        let materialized = try await materializeWithTimeout(phAsset, timeout: 180)

        let materializeElapsed = Date().timeIntervalSince(materializeStart)

        guard let materialized else {
            // Throwing rather than recording-and-returning: a `return` was read as "settled" by
            // the caller, which then wrote the asset into the checkpoint and skipped it on resume.
            AppLogger.shared.warning("Could not materialize \(filename)", category: "Sync")
            throw AppError.assetDataUnavailable("Photos returned no data for \(filename)")
        }
        // Videos live in a temp file owned by this scope.
        defer { materialized.cleanup() }

        AppLogger.shared.debug(
            "Materialized \(filename) in \(String(format: "%.1f", materializeElapsed))s",
            category: "Sync"
        )

        // Step 2: SHA-256 fingerprint (ledger identity) + Immich's own base64 SHA-1.
        // PERF: hashing a large video used to run synchronously on the main actor
        // and froze the UI for seconds. Hash on a background task instead, straight
        // from the file so a 4 GB clip is never loaded into RAM.
        let fingerprint: String
        let serverChecksum: String
        if let fileURL = materialized.fileURL {
            let pair = try await Task.detached(priority: .utility) {
                (try PhotoFingerprint.generate(fromFileAt: fileURL),
                 try PhotoFingerprint.immichChecksum(fromFileAt: fileURL))
            }.value
            fingerprint = pair.0
            serverChecksum = pair.1
        } else {
            let bytes = materialized.data ?? Data()
            let pair = await Task.detached(priority: .utility) {
                (PhotoFingerprint.generate(from: bytes),
                 PhotoFingerprint.immichChecksum(from: bytes))
            }.value
            fingerprint = pair.0
            serverChecksum = pair.1
        }

        // Step 3: Check fingerprint against ledger (content-level dedup)
        if let matchingId = try await LedgerStore.shared.recordForFingerprint(fingerprint) {
            AppLogger.shared.info("Skipping \(filename) — content fingerprint already in ledger", category: "Sync")
            // Remember it: otherwise every sync re-downloads this file just to hash it again.
            try await LedgerStore.shared.recordContentDuplicate(
                localAssetId: localId,
                fingerprint: fingerprint,
                creationDate: phAsset.creationDate,
                mediaType: mediaType,
                matchingAssetId: matchingId
            )
            host.syncProgress.skippedAssets += 1
            host.syncProgress.processedAssets += 1
            return
        }

        // Step 4: Upload or simulate
        let assetSize = materialized.size
        let sizeStr = ByteCountFormatter.string(fromByteCount: assetSize, countStyle: .file)

        if isDryRun {
            AppLogger.shared.info("[DRY RUN] Would upload \(filename) (\(sizeStr))", category: "Sync")
        } else {
            AppLogger.shared.info("Uploading \(filename) (\(sizeStr))...", category: "Sync")
            let uploadStart = Date()

            let response: ImmichUploadResponse
            do {
            if let fileURL = materialized.fileURL {
                response = try await client.uploadAsset(
                    fileURL: fileURL,
                    fileName: materialized.filename,
                    creationDate: phAsset.creationDate,
                    mediaType: mediaType,
                    deviceAssetId: localId
                )
            } else {
                response = try await client.uploadAsset(
                    data: materialized.data ?? Data(),
                    fileName: materialized.filename,
                    creationDate: phAsset.creationDate,
                    mediaType: mediaType,
                    deviceAssetId: localId
                )
            }
            } catch let error as URLError where error.code == .timedOut && assetSize > 500_000_000 {
                // Retrying a multi-gigabyte upload that already timed out once costs another hour
                // and a second full transfer. Report it and leave it for the user.
                throw AppError.uploadTimedOut(
                    "\(filename) (\(sizeStr)) — not retrying a file this large in the same run"
                )
            }

            let uploadElapsed = Date().timeIntervalSince(uploadStart)
            let bytesPerSec = uploadElapsed > 0.001 ? Int64(Double(assetSize) / uploadElapsed) : assetSize
            let speedStr = ByteCountFormatter.string(fromByteCount: bytesPerSec, countStyle: .file)

            // Track bytes transferred for session stats
            sessionBytesTransferred += assetSize

            // Step 5: Record in ledger — this marks the asset as "uploaded forever".
            // The bytes are already on the server at this point: if the ledger write
            // fails we must NOT throw, because the retry loop would upload a second copy.
            do {
                try await LedgerStore.shared.recordUpload(
                    localAssetId: localId,
                    fingerprint: fingerprint,
                    creationDate: phAsset.creationDate,
                    mediaType: mediaType,
                    immichAssetId: response.id,
                    serverChecksum: serverChecksum
                )
            } catch {
                AppLogger.shared.error(
                    "Uploaded \(filename) (\(response.id)) but the ledger write failed: \(ErrorText.describe(error)). The asset is on the server; it will be re-checked on the next sync instead of being uploaded again.",
                    category: "Sync"
                )
                host.syncProgress.uploadedAssets += 1
                host.syncProgress.processedAssets += 1
                return
            }

            let dupNote = response.isDuplicate ? " (Immich duplicate)" : ""
            AppLogger.shared.info(
                "Uploaded \(filename) \u{2192} \(response.id)\(dupNote) [\(String(format: "%.1f", uploadElapsed))s @ \(speedStr)/s]",
                category: "Sync"
            )
        }

        host.syncProgress.uploadedAssets += 1
        host.syncProgress.processedAssets += 1
    }

    // MARK: - Materialization with Timeout

    private func materializeWithTimeout(_ phAsset: PHAsset, timeout: TimeInterval) async throws -> PhotoLibraryService.MaterializedAsset? {
        try await withThrowingTaskGroup(of: PhotoLibraryService.MaterializedAsset?.self) { group in
            group.addTask {
                if phAsset.mediaType == .video {
                    return try await PhotoLibraryService.shared.requestVideoData(for: phAsset)
                } else {
                    return try await PhotoLibraryService.shared.requestImageData(for: phAsset)
                }
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                // Cancelling the Swift task alone does not stop the Photos request:
                // the iCloud download would keep running in the background.
                await PhotoLibraryService.shared.cancelRequests(for: phAsset.localIdentifier)
                throw AppError.materializationTimeout("iCloud download stalled after \(Int(timeout))s")
            }

            let result = try await group.next()!
            group.cancelAll()
            return result
        }
    }

    // MARK: - Checkpoint

    /// Batches newly processed ids and appends them to the checkpoint file. The previous
    /// version re-encoded and rewrote the whole id set every 200 assets.
    private func noteProcessed(_ id: String, totalAssets: Int, isDryRun: Bool) {
        pendingCheckpointIds.append(id)
        checkpointCounter += 1
        guard checkpointCounter % checkpointInterval == 0 else { return }
        let batch = pendingCheckpointIds
        pendingCheckpointIds.removeAll(keepingCapacity: true)
        SyncCheckpoint.append(
            assetIds: batch,
            timestamp: Date(),
            totalAssets: totalAssets,
            isDryRun: isDryRun
        )
    }

    // MARK: - Helpers

    private func recordFailure(
        localId: String, fingerprint: String?, date: Date?,
        mediaType: MediaType, error: String, isDryRun: Bool
    ) async {
        host.syncProgress.failedAssets += 1
        host.syncProgress.processedAssets += 1

        guard !isDryRun else { return }

        do {
            try await LedgerStore.shared.recordFailure(
                localAssetId: localId,
                fingerprint: fingerprint,
                creationDate: date,
                mediaType: mediaType,
                error: error
            )
        } catch {
            AppLogger.shared.error("Failed to record failure in ledger: \(ErrorText.describe(error))", category: "Sync")
        }
    }

    func finishSync(phase: SyncPhase) {
        // A superseded run must not overwrite the state of the current one.
        guard host.syncRunID == runID else {
            currentSession = nil
            return
        }
        host.syncProgress.phase = phase
        host.syncProgress.currentAssetName = nil
        host.syncProgress.activeUploadCount = 0
        host.isSyncing = false
        RuntimeStateMarker.note("idle")

        // Clear dock badge. Nil in the sync worker, which has no NSApplication — this used
        // to be an implicitly-unwrapped optional and crashed every worker run at completion.
        NSApp?.dockTile.badgeLabel = nil

        // Post notification
        let p = host.syncProgress

        // Finalize sync session
        if var session = currentSession {
            session.completedAt = Date()
            session.status = phase == .complete ? SyncSessionStatus.completed.rawValue :
                             phase == .failed ? SyncSessionStatus.failed.rawValue :
                             SyncSessionStatus.cancelled.rawValue
            session.totalScanned = p.totalAssets + p.skippedAssets
            session.totalUploaded = p.uploadedAssets
            session.totalSkipped = p.skippedAssets
            session.totalFailed = p.failedAssets
            session.bytesTransferred = sessionBytesTransferred
            let update = Task {
                do {
                    try await LedgerStore.shared.updateSyncSession(session)
                } catch {
                    AppLogger.shared.warning("Failed to update sync session: \(ErrorText.describe(error))", category: "Sync")
                }
            }
            pendingTail = update
            currentSession = nil
        }

        if phase == .complete {
            AppDelegate.postSyncCompleteNotification(
                uploaded: p.uploadedAssets,
                failed: p.failedAssets,
                isDryRun: host.config.isDryRun
            )
        } else if phase == .failed {
            AppDelegate.postSyncFailedNotification(error: "Sync failed. Check logs for details.")
        }

        // Update menu bar
        host.menuBarController?.stopSyncingAnimation(hadErrors: p.failedAssets > 0)

        let stats = Task {
            await host.refreshLedgerStats()
        }
        pendingTail = pendingTail.map { tail in
            Task { await tail.value; await stats.value }
        } ?? stats
    }

    /// `finishSync` hands its ledger writes to background tasks so the upload loop never
    /// blocks on disk. The sync worker exits as soon as the run is over, which left every
    /// worker-run session "in progress" in the history — it has to wait for these explicitly.
    func waitForPendingWrites() async {
        await pendingTail?.value
    }

    private func handleCancellation() {
        AppLogger.shared.warning("Sync cancelled by user", category: "Sync")
        // Persist what was processed since the last 200-id flush: a resume after Stop used to
        // re-check everything since that boundary.
        flushCheckpointTail()
        finishSync(phase: .idle)
    }

    private func flushCheckpointTail() {
        guard !pendingCheckpointIds.isEmpty else { return }
        let batch = pendingCheckpointIds
        pendingCheckpointIds.removeAll(keepingCapacity: true)
        SyncCheckpoint.append(
            assetIds: batch,
            timestamp: Date(),
            totalAssets: host.syncProgress.totalAssets,
            isDryRun: host.config.isDryRun
        )
    }

    /// Force upload a single asset by localAssetId, bypassing normal sync pipeline.
    func forceUploadSingleAsset(localAssetId: String) async {
        let fetchResult = PHAsset.fetchAssets(withLocalIdentifiers: [localAssetId], options: nil)
        guard let phAsset = fetchResult.firstObject else {
            AppLogger.shared.error("Force re-upload: asset not found in Photos library: \(localAssetId)", category: "Preview")
            return
        }

        let client = ImmichClient(baseURL: host.serverURL, apiKey: host.apiKey)
        let isDryRun = host.config.isDryRun

        // processAssetWithRetry bails out on its first line when the asset does not belong
        // to the *current* run (`isCurrentRun`). A forced single upload never went through
        // startSync, so it used to inherit a stale run id and silently do nothing —
        // the ledger entry was already reset to 'new', so the asset looked pending forever.
        runID = UUID()
        host.syncRunID = runID
        if !host.isSyncing {
            host.isSyncing = true
        }
        defer {
            if host.syncRunID == runID {
                host.isSyncing = false
            }
        }
        AppLogger.shared.info("Force re-uploading asset: \(localAssetId)", category: "Preview")
        let settled = await processAssetWithRetry(phAsset, client: client, isDryRun: isDryRun)
        // finishSync() is what normally stops the menu bar animation, and it is skipped
        // for a standalone upload — without this the icon spins until the next full sync.
        host.menuBarController?.stopSyncingAnimation(hadErrors: !settled)
        if !settled {
            AppLogger.shared.error("Force re-upload failed for asset: \(localAssetId)", category: "Preview")
        }

        Task {
            await host.refreshLedgerStats()
        }
    }

    /// Whether a checkpoint exists for potential resume
    static var hasCheckpoint: Bool {
        SyncCheckpoint.load() != nil
    }
}
