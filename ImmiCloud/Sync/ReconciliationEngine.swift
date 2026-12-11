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

        var totalIssues: Int {
            orphanedOnServer.count + missingFromServer.count + checksumMismatches.count
        }
    }

    // MARK: - Reconcile

    func reconcile() async throws -> ReconciliationResult {
        Task { @MainActor in
            AppLogger.shared.info("Starting server reconciliation...", category: "Reconciliation")
        }

        // Step 1: Fetch all assets from Immich that we uploaded (deviceId = "Immich-iCloud-macOS")
        let serverAssets = try await client.getAllOurAssets()
        let serverCount = serverAssets.count
        Task { @MainActor in
            AppLogger.shared.info("Found \(serverCount) assets on server with our device ID", category: "Reconciliation")
        }

        // Step 2: Load all uploaded records from our ledger
        let uploadedRecords = try await LedgerStore.shared.records(withStatus: .uploaded)
        let uploadedCount = uploadedRecords.count
        Task { @MainActor in
            AppLogger.shared.info("Found \(uploadedCount) uploaded records in ledger", category: "Reconciliation")
        }

        // Create lookup maps
        let serverById: [String: ImmichAssetSummary] = Dictionary(
            serverAssets.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        let ledgerByImmichId: [String: LedgerRecord] = Dictionary(
            uploadedRecords.compactMap { record -> (String, LedgerRecord)? in
                guard let immichId = record.immichAssetId else { return nil }
                return (immichId, record)
            },
            uniquingKeysWith: { first, _ in first }
        )

        // Step 3: Find orphaned assets (on server, not in ledger)
        var orphanedOnServer: [ImmichAssetSummary] = []
        for serverAsset in serverAssets {
            if ledgerByImmichId[serverAsset.id] == nil {
                orphanedOnServer.append(serverAsset)
            }
        }

        // Step 4: Find missing assets (in ledger, not on server)
        var missingFromServer: [LedgerRecord] = []
        for record in uploadedRecords {
            guard let immichId = record.immichAssetId else { continue }
            if serverById[immichId] == nil {
                missingFromServer.append(record)
            }
        }

        // Step 5: Find checksum mismatches.
        // Compare Immich's own base64 SHA-1 (captured at upload time) against what the
        // server reports now. Records written before that column existed have no stored
        // checksum and are skipped rather than flagged.
        var checksumMismatches: [(LedgerRecord, ImmichAssetSummary)] = []
        for record in uploadedRecords {
            guard let immichId = record.immichAssetId,
                  let serverAsset = serverById[immichId],
                  let serverChecksum = serverAsset.checksum else { continue }

            if !checksumsMatch(record.serverChecksum, serverChecksum) {
                checksumMismatches.append((record, serverAsset))
            }
        }

        let result = ReconciliationResult(
            orphanedOnServer: orphanedOnServer,
            missingFromServer: missingFromServer,
            checksumMismatches: checksumMismatches
        )

        let orphanCount = orphanedOnServer.count
        let missingCount = missingFromServer.count
        let mismatchCount = checksumMismatches.count
        Task { @MainActor in
            AppLogger.shared.info(
                "Reconciliation complete: \(orphanCount) orphaned, \(missingCount) missing, \(mismatchCount) mismatches",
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
