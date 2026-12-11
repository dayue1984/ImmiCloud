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

        // Step 1: Load our uploaded records first. This is the smaller side (one row per
        // upload, no per-page JSON decode) and it is what the server pages are matched against.
        let uploadedRecords = try await LedgerStore.shared.records(withStatus: .uploaded)
        let uploadedCount = uploadedRecords.count
        Task { @MainActor in
            AppLogger.shared.info("Found \(uploadedCount) uploaded records in ledger", category: "Reconciliation")
        }

        var ledgerByImmichId: [String: LedgerRecord] = [:]
        ledgerByImmichId.reserveCapacity(uploadedRecords.count)
        for record in uploadedRecords {
            guard let immichId = record.immichAssetId else { continue }
            ledgerByImmichId[immichId] = record
        }

        // Step 2: Walk the server page by page instead of materialising every asset first.
        // The old version held the whole server list plus two lookup dictionaries (≈60–100 MB
        // for a 28k-asset library) at the same time, and the whole result then stayed alive in
        // the SwiftUI view state.
        var orphanedOnServer: [ImmichAssetSummary] = []
        var checksumMismatches: [(local: LedgerRecord, server: ImmichAssetSummary)] = []
        var seenOnServer = Set<String>()
        seenOnServer.reserveCapacity(uploadedRecords.count)

        let pageSize = 1_000
        var page = 1
        var serverCount = 0
        while true {
            try Task.checkCancellation()
            let result = try await client.searchAssets(page: page, pageSize: pageSize)
            serverCount += result.items.count

            for serverAsset in result.items {
                seenOnServer.insert(serverAsset.id)
                if let record = ledgerByImmichId[serverAsset.id] {
                    if let serverChecksum = serverAsset.checksum,
                       !checksumsMatch(record.serverChecksum, serverChecksum) {
                        checksumMismatches.append((local: record, server: serverAsset))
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

        // Step 3: Anything still marked uploaded in the ledger but absent from the server.
        var missingFromServer: [LedgerRecord] = []
        for record in uploadedRecords {
            guard let immichId = record.immichAssetId else { continue }
            if !seenOnServer.contains(immichId) {
                missingFromServer.append(record)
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
