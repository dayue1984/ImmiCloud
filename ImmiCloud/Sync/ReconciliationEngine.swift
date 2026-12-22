import Foundation

actor ReconciliationEngine {
    private let client: ImmichClient

    init(baseURL: String, apiKey: String) {
        self.client = ImmichClient(baseURL: baseURL, apiKey: apiKey)
    }

    // MARK: - Reconciliation Result

    struct ReconciliationResult {
        /// Assets on Immich server that are not in our ledger (may have been uploaded by another device)
        let orphanedOnServer: [ImmichAssetSummary]
        /// Assets in our ledger marked as uploaded but no longer on Immich server
        let missingFromServer: [LedgerRecord]
        /// Assets where local fingerprint doesn't match server checksum
        let checksumMismatches: [(local: LedgerRecord, server: ImmichAssetSummary)]
        /// How many assets this device has on the server — the denominator for "is this a mass
        /// delete?" questions.
        let serverAssetCount: Int

        var totalIssues: Int {
            orphanedOnServer.count + missingFromServer.count + checksumMismatches.count
        }
    }

    // MARK: - Reconcile

    func reconcile() async throws -> ReconciliationResult {
        Task { @MainActor in
            AppLogger.shared.info("Starting server reconciliation...", category: "Reconciliation")
        }

        // Step 1: three columns per uploaded row, not whole records. Matching 29k rows against
        // paged server results used to materialise every LedgerRecord — 184 bytes of struct plus
        // four heap strings each, ~15 MB — just to compare one checksum per asset.
        let stamps = try await LedgerStore.shared.uploadedStamps()
        let uploadedCount = stamps.count
        Task { @MainActor in
            AppLogger.shared.info("Found \(uploadedCount) uploaded records in ledger", category: "Reconciliation")
        }

        var stampsByImmichId: [String: LedgerStore.UploadedStamp] = [:]
        stampsByImmichId.reserveCapacity(stamps.count)
        for stamp in stamps {
            stampsByImmichId[stamp.immichAssetId] = stamp
        }

        // Step 2: Walk the server page by page instead of materialising every asset first.
        // The old version held the whole server list plus two lookup dictionaries (≈60–100 MB
        // for a 28k-asset library) at the same time, and the whole result then stayed alive in
        // the SwiftUI view state.
        var orphanedOnServer: [ImmichAssetSummary] = []
        var mismatchedStamps: [(stamp: LedgerStore.UploadedStamp, server: ImmichAssetSummary)] = []
        var seenOnServer = Set<String>()
        seenOnServer.reserveCapacity(stamps.count)

        let pageSize = 1_000
        var page = 1
        var serverCount = 0
        while true {
            try Task.checkCancellation()
            let result = try await client.searchAssets(page: page, pageSize: pageSize)
            serverCount += result.items.count

            for serverAsset in result.items {
                seenOnServer.insert(serverAsset.id)
                if let stamp = stampsByImmichId[serverAsset.id] {
                    if let serverChecksum = serverAsset.checksum,
                       !checksumsMatch(stamp.serverChecksum, serverChecksum) {
                        mismatchedStamps.append((stamp: stamp, server: serverAsset))
                    }
                } else {
                    orphanedOnServer.append(serverAsset)
                }
            }

            if result.items.count < pageSize || result.nextPage == nil { break }
            page += 1
        }

        Task { @MainActor in
            AppLogger.shared.info("Found \(serverCount) assets on server with our device ID", category: "Reconciliation")
        }

        // Step 3: anything still marked uploaded but absent from the server. Full records are
        // fetched only for these ids — normally none or a handful.
        let missingIds = stamps.filter { !seenOnServer.contains($0.immichAssetId) }.map(\.localAssetId)
        let missingFromServer = try await LedgerStore.shared
            .records(forLocalAssetIds: missingIds)
            .sorted { ($0.creationDate ?? .distantPast) > ($1.creationDate ?? .distantPast) }

        let mismatchIds = mismatchedStamps.map(\.stamp.localAssetId)
        let mismatchRecords = try await LedgerStore.shared.records(forLocalAssetIds: mismatchIds)
        let recordById = Dictionary(mismatchRecords.map { ($0.localAssetId, $0) }, uniquingKeysWith: { first, _ in first })
        let checksumMismatches: [(local: LedgerRecord, server: ImmichAssetSummary)] = mismatchedStamps.compactMap { item in
            guard let record = recordById[item.stamp.localAssetId] else { return nil }
            return (local: record, server: item.server)
        }

        // Mismatches become conflict rows so they can be resolved one by one. Deduplicated, so a
        // repeated reconciliation does not pile up copies of the same finding.
        var newConflicts = 0
        for mismatch in checksumMismatches {
            do {
                let inserted = try await LedgerStore.shared.recordConflictIfNew(
                    localAssetId: mismatch.local.localAssetId,
                    immichAssetId: mismatch.server.id,
                    conflictType: .checksumMismatch,
                    localFingerprint: mismatch.local.fingerprint,
                    serverChecksum: mismatch.server.checksum
                )
                if inserted { newConflicts += 1 }
            } catch {
                let message = "Could not record a conflict for \(mismatch.local.localAssetId): \(ErrorText.describe(error))"
                Task { @MainActor in AppLogger.shared.warning(message, category: "Reconciliation") }
            }
        }

        let result = ReconciliationResult(
            orphanedOnServer: orphanedOnServer,
            missingFromServer: missingFromServer,
            checksumMismatches: checksumMismatches,
            serverAssetCount: serverCount
        )

        let orphanCount = orphanedOnServer.count
        let missingCount = missingFromServer.count
        let mismatchCount = checksumMismatches.count
        Task { @MainActor in
            AppLogger.shared.info(
                "Reconciliation complete: \(orphanCount) orphaned, \(missingCount) missing, \(mismatchCount) mismatches (\(newConflicts) new conflict records)",
                category: "Reconciliation"
            )
        }

        return result
    }

    // MARK: - Actions

    func deleteOrphanedAssets(ids: [String]) async throws {
        guard !ids.isEmpty else { return }
        let count = ids.count
        Task { @MainActor in
            AppLogger.shared.warning("Deleting \(count) orphaned assets from server", category: "Reconciliation")
        }
        try await client.deleteAssets(ids: ids, force: false)
    }

    func reUploadMissingAsset(record: LedgerRecord) async throws {
        // Hand the asset back to the sync engine: status 'new' + cleared fingerprint and
        // server checksum, so the next run re-materialises and uploads it for real.
        try await LedgerStore.shared.resetForReUpload(localAssetId: record.localAssetId)
        let assetId = record.localAssetId
        Task { @MainActor in
            AppLogger.shared.info("Queued \(assetId) for re-upload on the next sync", category: "Reconciliation")
        }
    }

    // MARK: - Helpers

    private func checksumsMatch(_ local: String?, _ server: String) -> Bool {
        // Both values are base64 SHA-1 (Immich's own algorithm), captured at upload time.
        guard let local, !local.isEmpty else { return true }
        return local == server
    }
}
