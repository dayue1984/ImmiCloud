import Foundation
import GRDB

actor LedgerStore {
    private var dbQueue: DatabaseQueue?

    static let shared = LedgerStore()

    static var databaseDirectoryURL: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = AppPaths.dataDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static var databaseURL: URL {
        // Check for custom database path
        if let customPath = AppConfig.loadCached().customDatabasePath,
           !customPath.isEmpty {
            let customDir = URL(fileURLWithPath: customPath)
            try? FileManager.default.createDirectory(at: customDir, withIntermediateDirectories: true)
            return customDir.appendingPathComponent("ledger.sqlite")
        }
        return databaseDirectoryURL.appendingPathComponent("ledger.sqlite")
    }

    /// Validates that the given directory is writable.
    static func validateDatabaseLocation(at url: URL) -> Bool {
        let testFile = url.appendingPathComponent(".immich-icloud-write-test")
        do {
            try "test".write(to: testFile, atomically: true, encoding: .utf8)
            try FileManager.default.removeItem(at: testFile)
            return true
        } catch {
            return false
        }
    }

    // MARK: - Initialization

    private init() {
        do {
            try openDatabase(path: Self.databaseURL.path)
        } catch {
            print("[LedgerStore] FATAL: Failed to open database: \(error)")
        }
    }

    /// Internal initializer for testing with an isolated database.
    init(testDatabasePath path: String) {
        do {
            try openDatabase(path: path)
        } catch {
            print("[LedgerStore] FATAL: Failed to open test database: \(error)")
        }
    }

    private func openDatabase(path: String) throws {
        var config = Configuration()
        // The app and the sync worker are two processes on one file. GRDB's default is to fail
        // immediately with SQLITE_BUSY; a failed post-upload write means the asset is uploaded but
        // unrecorded, and the next run uploads it again.
        config.busyMode = .timeout(5)
        config.prepareDatabase { db in
            // Enable WAL mode for better concurrent read/write performance
            try db.execute(sql: "PRAGMA journal_mode = WAL")
            try db.execute(sql: "PRAGMA synchronous = NORMAL")
            try db.execute(sql: "PRAGMA foreign_keys = ON")
        }

        let dbQueue = try DatabaseQueue(path: path, configuration: config)

        // Run migrations
        var migrator = DatabaseMigrator()
        LedgerMigrations.registerMigrations(&migrator)
        try migrator.migrate(dbQueue)

        self.dbQueue = dbQueue
    }

    private func db() throws -> DatabaseQueue {
        guard let dbQueue else {
            throw AppError.ledgerDatabaseError("Database not initialized")
        }
        return dbQueue
    }

    // MARK: - Safety Queries (CRITICAL: These enforce the "never re-upload" rule)

    /// Check if an asset has EVER been uploaded by its local Photos identifier.
    /// If true, this asset must NEVER be uploaded again.
    func hasBeenUploaded(localAssetId: String) throws -> Bool {
        try db().read { db in
            let count = try LedgerRecord
                .filter(Column("localAssetId") == localAssetId)
                .filter(Column("status") == AssetStatus.uploaded.rawValue)
                .fetchCount(db)
            return count > 0
        }
    }

    /// Check if an asset has EVER been uploaded by its content fingerprint.
    /// If true, this asset must NEVER be uploaded again (even if local ID differs).
    func hasBeenUploaded(fingerprint: String) throws -> Bool {
        try db().read { db in
            let count = try LedgerRecord
                .filter(Column("fingerprint") == fingerprint)
                .filter(Column("status") == AssetStatus.uploaded.rawValue)
                .fetchCount(db)
            return count > 0
        }
    }

    /// The Immich id of the asset that already holds this content, if any.
    func recordForFingerprint(_ fingerprint: String) throws -> String? {
        try db().read { db in
            try LedgerRecord
                .filter(Column("fingerprint") == fingerprint)
                .filter(Column("status") == AssetStatus.uploaded.rawValue)
                .fetchOne(db)?
                .immichAssetId
        }
    }

    /// Check if an asset exists in the ledger at all (any status).
    func exists(localAssetId: String) throws -> Bool {
        try db().read { db in
            try LedgerRecord
                .filter(Column("localAssetId") == localAssetId)
                .fetchCount(db) > 0
        }
    }

    // MARK: - Record Management

    /// Record a successful upload. This is the WRITE that makes an asset "uploaded forever."
    /// SAFETY: Will refuse to overwrite an existing "uploaded" record.
    func recordUpload(
        localAssetId: String,
        fingerprint: String?,
        creationDate: Date?,
        mediaType: MediaType,
        immichAssetId: String,
        serverChecksum: String? = nil
    ) throws {
        try db().write { db in
            // SAFETY CHECK: If already uploaded under this local id, refuse to modify
            if let existing = try LedgerRecord
                .filter(Column("localAssetId") == localAssetId)
                .fetchOne(db),
               existing.status == AssetStatus.uploaded.rawValue {
                // Already uploaded — do NOT overwrite. This is intentional.
                return
            }

            // The user may have said "Never Upload" while this asset was already queued for
            // upload (the settled set is a scan-time snapshot). Their choice wins.
            if let existing = try LedgerRecord
                .filter(Column("localAssetId") == localAssetId)
                .fetchOne(db),
               existing.status == AssetStatus.ignored.rawValue {
                return
            }

            // idx_ledger_fingerprint is UNIQUE over every non-NULL fingerprint, not only
            // over uploaded rows. A failed/blocked row from an earlier attempt can own
            // this value; inserting anyway would throw, and ON CONFLICT would rewrite
            // that other asset's row. Deal with the owner explicitly first.
            if let fp = fingerprint,
               let owner = try LedgerRecord
                .filter(Column("fingerprint") == fp)
                .fetchOne(db),
               owner.localAssetId != localAssetId {
                if owner.status == AssetStatus.uploaded.rawValue {
                    // Same content is already on the server under another local id:
                    // remember this asset as a duplicate instead of uploading it twice.
                    var duplicate = LedgerRecord(
                        id: nil,
                        localAssetId: localAssetId,
                        fingerprint: nil,
                        creationDate: creationDate,
                        mediaType: mediaType.rawValue,
                        immichAssetId: owner.immichAssetId ?? immichAssetId,
                        status: AssetStatus.blocked.rawValue,
                        firstUploadedAt: nil,
                        lastSeenInICloudAt: Date(),
                        errorMessage: nil,
                        uploadAttemptCount: 0
                    )
                    try duplicate.upsert(db)
                    return
                }
                // Owner is not uploaded — free the value so this upload can claim it.
                try db.execute(
                    sql: "UPDATE ledger SET fingerprint = NULL WHERE id = ?",
                    arguments: [owner.id]
                )
            }

            var record = LedgerRecord(
                id: nil,
                localAssetId: localAssetId,
                fingerprint: fingerprint,
                creationDate: creationDate,
                mediaType: mediaType.rawValue,
                immichAssetId: immichAssetId,
                status: AssetStatus.uploaded.rawValue,
                firstUploadedAt: Date(),
                lastSeenInICloudAt: Date(),
                errorMessage: nil,
                uploadAttemptCount: 1,
                serverChecksum: serverChecksum
            )

            // Upsert: insert or update if the local asset ID already exists (e.g., was "new" or "failed")
            try record.upsert(db)
        }
    }

    /// Record a failed upload attempt.
    func recordFailure(localAssetId: String, fingerprint: String?, creationDate: Date?, mediaType: MediaType, error: String) throws {
        try db().write { db in
            // Don't overwrite a settled record with a failure. `ignored` covers an explicit
            // "Never Upload" and the failed-asset reconciler's "no longer in the library".
            if let existing = try LedgerRecord
                .filter(Column("localAssetId") == localAssetId)
                .fetchOne(db),
               existing.status == AssetStatus.uploaded.rawValue
                || existing.status == AssetStatus.ignored.rawValue
                || existing.status == AssetStatus.blocked.rawValue {
                return
            }

            if let existing = try LedgerRecord
                .filter(Column("localAssetId") == localAssetId)
                .fetchOne(db) {
                var updated = existing
                updated.status = AssetStatus.failed.rawValue
                updated.errorMessage = error
                updated.uploadAttemptCount += 1
                updated.lastSeenInICloudAt = Date()
                try updated.update(db)
            } else {
                var record = LedgerRecord(
                    id: nil,
                    localAssetId: localAssetId,
                    // Null on purpose: idx_ledger_fingerprint is UNIQUE over non-null
                    // values, and the original row already owns this fingerprint.
                    fingerprint: nil,
                    creationDate: creationDate,
                    mediaType: mediaType.rawValue,
                    immichAssetId: nil,
                    status: AssetStatus.failed.rawValue,
                    firstUploadedAt: nil,
                    lastSeenInICloudAt: Date(),
                    errorMessage: error,
                    uploadAttemptCount: 1
                )
                try record.insert(db)
            }
        }
    }

    /// Remembers an asset whose *content* is already on the server under another id.
    /// Without this row the next sync materialises and hashes the file again — thousands
    /// of full-size iCloud downloads that always end in the same "already in ledger" skip.
    func recordContentDuplicate(
        localAssetId: String,
        fingerprint: String,
        creationDate: Date?,
        mediaType: MediaType,
        matchingAssetId: String?
    ) throws {
        try db().write { db in
            if let existing = try LedgerRecord
                .filter(Column("localAssetId") == localAssetId)
                .fetchOne(db) {
                if existing.status == AssetStatus.uploaded.rawValue
                    || existing.status == AssetStatus.ignored.rawValue { return }
                var updated = existing
                updated.status = AssetStatus.blocked.rawValue
                updated.immichAssetId = updated.immichAssetId ?? matchingAssetId
                updated.lastSeenInICloudAt = Date()
                try updated.update(db)
            } else {
                var record = LedgerRecord(
                    id: nil,
                    localAssetId: localAssetId,
                    // Null on purpose: idx_ledger_fingerprint is UNIQUE over non-null
                    // values, and the original row already owns this fingerprint.
                    fingerprint: nil,
                    creationDate: creationDate,
                    mediaType: mediaType.rawValue,
                    immichAssetId: matchingAssetId,
                    status: AssetStatus.blocked.rawValue,
                    firstUploadedAt: nil,
                    lastSeenInICloudAt: Date(),
                    errorMessage: nil,
                    uploadAttemptCount: 0
                )
                try record.insert(db)
            }
        }
    }

    /// Update lastSeenInICloudAt for a batch of asset IDs (to track which assets still exist in iCloud).
    func updateLastSeen(localAssetIds: [String]) throws {
        guard !localAssetIds.isEmpty else { return }
        try db().write { db in
            let now = Date()
            // One UPDATE per 800 ids instead of one per asset: a full-library sweep used
            // to issue tens of thousands of single-row statements.
            let chunkSize = 800
            var start = 0
            while start < localAssetIds.count {
                let end = min(start + chunkSize, localAssetIds.count)
                let chunk = Array(localAssetIds[start..<end])
                var args: [DatabaseValueConvertible] = [now]
                args.append(contentsOf: chunk)
                try db.execute(
                    sql: "UPDATE ledger SET lastSeenInICloudAt = ? WHERE localAssetId IN (\(chunk.map { _ in "?" }.joined(separator: ", ")))",
                    arguments: StatementArguments(args)
                )
                start = end
            }
        }
    }

    // MARK: - Fetch

    /// Paged variant for the history list: a 35k-row table should not be materialised
    /// into an array of structs just to show the first screen.
    func allRecords(limit: Int, offset: Int) throws -> [LedgerRecord] {
        try db().read { db in
            try LedgerRecord
                .order(Column("creationDate").desc)
                .limit(limit, offset: offset)
                .fetchAll(db)
        }
    }

    func records(withStatus status: AssetStatus, limit: Int, offset: Int) throws -> [LedgerRecord] {
        try db().read { db in
            try LedgerRecord
                .filter(Column("status") == status.rawValue)
                .order(Column("creationDate").desc)
                .limit(limit, offset: offset)
                .fetchAll(db)
        }
    }

    /// Row count for the paged history footer. Counts in SQL; the UI no longer needs the
    /// full table in memory just to show "x of y".
    func countRecords(status: AssetStatus?) throws -> Int {
        try db().read { db in
            if let status {
                return try LedgerRecord.filter(Column("status") == status.rawValue).fetchCount(db)
            }
            return try LedgerRecord.fetchCount(db)
        }
    }

    func records(withStatus status: AssetStatus) throws -> [LedgerRecord] {
        try db().read { db in
            try LedgerRecord
                .filter(Column("status") == status.rawValue)
                .order(Column("creationDate").desc)
                .fetchAll(db)
        }
    }

    func record(forLocalAssetId id: String) throws -> LedgerRecord? {
        try db().read { db in
            try LedgerRecord
                .filter(Column("localAssetId") == id)
                .fetchOne(db)
        }
    }

    /// Batch-fetch ledger records keyed by localAssetId.
    /// SQLite allows at most 32,766 bound variables per statement (GRDB ships a
    /// SQLite built with that default), so a 34k-photo library used to blow up here
    /// and the caller's `try?` turned every asset back into "new". Query in chunks.
    func recordsForAssets(localAssetIds: [String]) throws -> [String: LedgerRecord] {
        guard !localAssetIds.isEmpty else { return [:] }
        return try db().read { db in
            var result: [String: LedgerRecord] = [:]
            result.reserveCapacity(localAssetIds.count)
            let chunkSize = 800
            var start = 0
            while start < localAssetIds.count {
                let end = min(start + chunkSize, localAssetIds.count)
                let chunk = Array(localAssetIds[start..<end])
                let placeholders = chunk.map { _ in "?" }.joined(separator: ", ")
                let args: [DatabaseValueConvertible] = chunk
                let records = try LedgerRecord
                    .filter(sql: "localAssetId IN (\(placeholders))", arguments: StatementArguments(args))
                    .fetchAll(db)
                for record in records {
                    result[record.localAssetId] = record
                }
                start = end
            }
            return result
        }
    }

    /// Mark an asset as ignored (Never Upload). Will not overwrite an uploaded record.
    func markAsIgnored(localAssetId: String) throws {
        try db().write { db in
            // Don't overwrite an uploaded record
            if let existing = try LedgerRecord
                .filter(Column("localAssetId") == localAssetId)
                .fetchOne(db),
               existing.status == AssetStatus.uploaded.rawValue {
                return
            }

            if let existing = try LedgerRecord
                .filter(Column("localAssetId") == localAssetId)
                .fetchOne(db) {
                var updated = existing
                updated.status = AssetStatus.ignored.rawValue
                try updated.update(db)
            } else {
                var record = LedgerRecord(
                    id: nil,
                    localAssetId: localAssetId,
                    fingerprint: nil,
                    creationDate: nil,
                    mediaType: MediaType.unknown.rawValue,
                    immichAssetId: nil,
                    status: AssetStatus.ignored.rawValue,
                    firstUploadedAt: nil,
                    lastSeenInICloudAt: Date(),
                    errorMessage: nil,
                    uploadAttemptCount: 0
                )
                try record.insert(db)
            }
        }
    }

    /// Reset a record back to 'new' for force re-upload. Intentional bypass of upload safety check.
    func resetForReUpload(localAssetId: String) throws {
        try db().write { db in
            // Drop the fingerprint too: leaving it set would make the next recordUpload
            // trip over idx_ledger_fingerprint while this row owns the value.
            try db.execute(
                sql: "UPDATE ledger SET status = 'new', immichAssetId = NULL, errorMessage = NULL, fingerprint = NULL, serverChecksum = NULL WHERE localAssetId = ?",
                arguments: [localAssetId]
            )
        }
    }

    /// Check if an asset is ignored or uploaded (should be skipped during sync).
    func isIgnoredOrUploaded(localAssetId: String) throws -> Bool {
        try db().read { db in
            let count = try LedgerRecord
                .filter(Column("localAssetId") == localAssetId)
                .filter(sql: "status IN ('ignored', 'uploaded', 'blocked')")
                .fetchCount(db)
            return count > 0
        }
    }

    /// Batch variant of `isIgnoredOrUploaded`: every local id the ledger already
    /// considers settled. One query per sync run instead of one per asset —
    /// a large library used to fire tens of thousands of awaited SQL lookups.
    func syncedOrIgnoredAssetIds() throws -> Set<String> {
        try db().read { db in
            // Straight into a Set: fetching Rows and then mapping them held three copies of
            // 35k strings at peak (Rows, [String], Set) for no reason.
            Set(try String.fetchAll(
                db,
                sql: """
                    SELECT localAssetId FROM ledger
                     WHERE status IN ('ignored', 'uploaded', 'blocked')
                        OR (status = 'failed' AND uploadAttemptCount >= \(Self.automaticRetryLimit))
                    """
            ))
        }
    }

    // MARK: - Projections

    /// The three columns reconciliation actually reads from uploaded rows.
    ///
    /// Matching 29k rows against paged server results used to materialise every `LedgerRecord` —
    /// 184 bytes of struct plus four heap strings each, ~15 MB — to compare one checksum.
    struct UploadedStamp: Sendable {
        let localAssetId: String
        let immichAssetId: String
        let serverChecksum: String?
    }

    func uploadedStamps() throws -> [UploadedStamp] {
        try db().read { db in
            let cursor = try Row.fetchCursor(
                db,
                sql: """
                    SELECT localAssetId, immichAssetId, serverChecksum
                      FROM ledger
                     WHERE status = 'uploaded' AND immichAssetId IS NOT NULL
                    """
            )
            var stamps: [UploadedStamp] = []
            while let row = try cursor.next() {
                stamps.append(UploadedStamp(
                    localAssetId: row["localAssetId"],
                    immichAssetId: row["immichAssetId"],
                    serverChecksum: row["serverChecksum"]
                ))
            }
            return stamps
        }
    }

    /// Full records for a known set of ids, in chunks so the SQL never carries 29k placeholders.
    func records(forLocalAssetIds ids: [String]) throws -> [LedgerRecord] {
        guard !ids.isEmpty else { return [] }
        return try db().read { db in
            var records: [LedgerRecord] = []
            records.reserveCapacity(ids.count)
            var index = 0
            let chunk = 500
            while index < ids.count {
                let slice = Array(ids[index..<min(index + chunk, ids.count)])
                let placeholders = Self.placeholders(count: slice.count)
                records += try LedgerRecord.fetchAll(
                    db,
                    sql: "SELECT * FROM ledger WHERE localAssetId IN (\(placeholders))",
                    arguments: StatementArguments(slice)
                )
                index += chunk
            }
            return records
        }
    }

    // MARK: - Failed Assets

    /// Every row still marked failed, newest first. Small in practice — a handful of items, not
    /// the whole ledger — so loading it eagerly for the failure list is fine.
    func failedRecords() throws -> [LedgerRecord] {
        try db().read { db in
            try LedgerRecord
                .filter(Column("status") == AssetStatus.failed.rawValue)
                .order(Column("creationDate").desc)
                .fetchAll(db)
        }
    }

    /// Just the ids, for the reconciliation pass at sync start.
    func failedAssetIds() throws -> [String] {
        try db().read { db in
            try String.fetchAll(db, sql: "SELECT localAssetId FROM ledger WHERE status = 'failed'")
        }
    }

    /// Put failed rows back in the queue: status 'new', attempts zeroed, old error dropped.
    /// Returns how many rows changed.
    @discardableResult
    func requeueFailedAssets(ids: [String]? = nil) throws -> Int {
        try db().write { db in
            let failed = AssetStatus.failed.rawValue
            let sql = """
                UPDATE ledger
                   SET status = 'new', errorMessage = NULL, uploadAttemptCount = 0
                 WHERE status = ?
                """
            if let ids {
                guard !ids.isEmpty else { return 0 }
                try db.execute(
                    sql: sql + " AND localAssetId IN (" + Self.placeholders(count: ids.count) + ")",
                    arguments: StatementArguments([failed] + ids)
                )
                return db.changesCount
            }
            try db.execute(sql: sql, arguments: [failed])
            return db.changesCount
        }
    }

    /// Stop retrying failed rows, keeping the reason so the failure list can explain itself.
    @discardableResult
    func ignoreFailedAssets(ids: [String]? = nil, reason: String? = nil) throws -> Int {
        try db().write { db in
            let failed = AssetStatus.failed.rawValue
            let ignored = AssetStatus.ignored.rawValue
            if let ids {
                guard !ids.isEmpty else { return 0 }
                try db.execute(
                    sql: """
                        UPDATE ledger SET status = ?, errorMessage = COALESCE(?, errorMessage)
                         WHERE status = ? AND localAssetId IN (\(Self.placeholders(count: ids.count)))
                        """,
                    arguments: StatementArguments([ignored, reason, failed] + ids)
                )
                return db.changesCount
            }
            try db.execute(
                sql: "UPDATE ledger SET status = ?, errorMessage = COALESCE(?, errorMessage) WHERE status = ?",
                arguments: [ignored, reason, failed]
            )
            return db.changesCount
        }
    }

    /// After this many failed attempts an asset is left alone until the user asks for a retry;
    /// otherwise a corrupt file is re-downloaded from iCloud on every single sync.
    static let automaticRetryLimit = 5

    private static func placeholders(count: Int) -> String {
        Array(repeating: "?", count: count).joined(separator: ",")
    }

    // MARK: - Stats

    func stats() throws -> LedgerStats {
        try db().read { db in
            // One grouped scan instead of six full-table COUNTs. With a 35k-row ledger
            // and no index on status this used to be the slowest thing on the dashboard.
            let rows = try Row.fetchAll(
                db,
                sql: "SELECT status, COUNT(*) AS c FROM ledger GROUP BY status"
            )
            var counts: [String: Int] = [:]
            var total = 0
            for row in rows {
                let status: String = row["status"]
                let count: Int = row["c"]
                counts[status] = count
                total += count
            }

            return LedgerStats(
                totalAssets: total,
                uploadedCount: counts[AssetStatus.uploaded.rawValue] ?? 0,
                blockedCount: counts[AssetStatus.blocked.rawValue] ?? 0,
                failedCount: counts[AssetStatus.failed.rawValue] ?? 0,
                pendingCount: counts[AssetStatus.new.rawValue] ?? 0,
                ignoredCount: counts[AssetStatus.ignored.rawValue] ?? 0
            )
        }
    }

    /// Writes a consistent copy of the database using SQLite's own `VACUUM INTO`.
    ///
    /// The snapshot used to be a `FileManager.copyItem` of the live file from a detached
    /// task: any write landing between the checkpoint and the copy (or during it) produced a
    /// torn or stale backup that only showed up when someone tried to restore it. `VACUUM
    /// INTO` runs inside the database queue, so no writer can be mid-transaction, and the
    /// result is a compacted single file.
    func writeSnapshot(to destinationURL: URL) throws {
        // Write beside the destination and move once it is complete: a crash or a full disk
        // during VACUUM used to leave a truncated file under the final name, which the snapshot
        // list then offered as a restore point.
        let temporaryURL = destinationURL.appendingPathExtension("tmp")
        let temporaryPath = temporaryURL.path
        try db().writeWithoutTransaction { db in
            try? FileManager.default.removeItem(atPath: temporaryPath)
            // `write {}` wraps the block in a transaction and SQLite refuses to VACUUM inside one;
            // `writeWithoutTransaction` keeps GRDB's exclusive access without opening one.
            try db.execute(sql: "VACUUM INTO ?", arguments: [temporaryPath])
        }
        let fm = FileManager.default
        try? fm.removeItem(at: destinationURL)
        try fm.moveItem(at: temporaryURL, to: destinationURL)
    }

    // MARK: - WAL Checkpoint

    func checkpoint(truncate: Bool = false) throws {
        try db().writeWithoutTransaction { db in
            try db.execute(sql: truncate ? "PRAGMA wal_checkpoint(TRUNCATE)" : "PRAGMA wal_checkpoint(PASSIVE)")
        }
    }

    /// Drops the connection so the files on disk can be replaced (snapshot restore,
    /// backup import, database relocation). Call `reopenDatabase()` afterwards.
    func closeDatabase() {
        dbQueue = nil
    }

    func reopenDatabase() throws {
        try openDatabase(path: Self.databaseURL.path)
    }

    /// Checkpoint and truncate WAL file. Call before app quit to ensure
    /// all changes are merged into the main database file for cloud sync.
    func checkpointAndClose() throws {
        try db().writeWithoutTransaction { db in
            try db.execute(sql: "PRAGMA wal_checkpoint(TRUNCATE)")
        }
    }

    // MARK: - Reset (Danger Zone)

    func resetLedger() throws {
        try db().write { db in
            try db.execute(sql: "DELETE FROM ledger")
        }
    }

    // MARK: - Sync Sessions (F8: Progress Persistence)

    func createSyncSession(isDryRun: Bool = false) throws -> SyncSession {
        var session = SyncSession(isDryRun: isDryRun)
        try db().write { db in
            try session.insert(db)
            // SyncSession is a plain PersistableRecord, so GRDB never calls the
            // mutating didInsert hook. Without the id, updateSyncSession() fails with
            // a RecordError and every run stays "in progress" in the history.
            if session.id == nil { session.id = db.lastInsertedRowID }
        }
        return session
    }

    /// A crash or a force-quit leaves a session with no completedAt forever. Close
    /// them on launch so the history does not accumulate phantom "in progress" runs.
    @discardableResult
    /// Closes sessions left in progress. A run the user stopped is not a failure, so the caller
    /// says which it was.
    func closeOrphanedSyncSessions(
        status: SyncSessionStatus = .failed,
        reason: String = "Interrupted before it could finish"
    ) throws -> Int {
        try db().write { db in
            try db.execute(
                sql: """
                    UPDATE sync_sessions
                       SET status = ?, completedAt = ?, errorMessage = ?
                     WHERE status = ?
                    """,
                arguments: [
                    status.rawValue,
                    Date(),
                    reason,
                    SyncSessionStatus.inProgress.rawValue
                ]
            )
            return db.changesCount
        }
    }

    func updateSyncSession(_ session: SyncSession) throws {
        try db().write { db in
            try session.update(db)
        }
    }

    func getSyncSession(id: Int64) throws -> SyncSession? {
        try db().read { db in
            try SyncSession.fetchOne(db, key: id)
        }
    }

    func getSyncSessions(limit: Int = 50) throws -> [SyncSession] {
        try db().read { db in
            try SyncSession
                .order(SyncSession.Columns.startedAt.desc)
                .limit(limit)
                .fetchAll(db)
        }
    }

    func getSyncSessionSummary() throws -> SyncSessionSummary {
        try db().read { db in
            let totalSessions = try SyncSession.fetchCount(db)
            let totalUploaded = try Int.fetchOne(
                db,
                sql: "SELECT COALESCE(SUM(totalUploaded), 0) FROM sync_sessions"
            ) ?? 0
            let totalBytes = try Int64.fetchOne(
                db,
                sql: "SELECT COALESCE(SUM(bytesTransferred), 0) FROM sync_sessions"
            ) ?? 0
            let lastSync = try Date.fetchOne(
                db,
                sql: "SELECT MAX(completedAt) FROM sync_sessions WHERE status = ?",
                arguments: [SyncSessionStatus.completed.rawValue]
            )

            return SyncSessionSummary(
                totalSessions: totalSessions,
                totalUploaded: totalUploaded,
                totalBytesTransferred: totalBytes,
                lastSyncDate: lastSync
            )
        }
    }

    func deleteSyncSession(id: Int64) throws {
        try db().write { db in
            try SyncSession.deleteOne(db, key: id)
        }
    }

    func deleteAllSyncSessions() throws {
        try db().write { db in
            try SyncSession.deleteAll(db)
        }
    }

    // MARK: - Selected Assets (F6: Selective Sync)

    func addToSelection(localAssetId: String, syncPriority: Int = 0) throws {
        try db().write { db in
            // Check if already selected
            if try SelectedAsset.filter(SelectedAsset.Columns.localAssetId == localAssetId).fetchCount(db) > 0 {
                return
            }
            var asset = SelectedAsset(localAssetId: localAssetId, syncPriority: syncPriority)
            try asset.insert(db)
        }
    }

    func addToSelection(localAssetIds: [String], syncPriority: Int = 0) throws {
        guard !localAssetIds.isEmpty else { return }
        try db().write { db in
            // localAssetId is UNIQUE, so INSERT OR IGNORE replaces the old
            // "COUNT then INSERT" pair — 2N statements became N.
            let now = Date()
            for localAssetId in localAssetIds {
                try db.execute(
                    sql: """
                        INSERT OR IGNORE INTO selected_assets (localAssetId, addedAt, syncPriority)
                        VALUES (?, ?, ?)
                        """,
                    arguments: [localAssetId, now, syncPriority]
                )
            }
        }
    }

    func removeFromSelection(localAssetId: String) throws {
        try db().write { db in
            try SelectedAsset
                .filter(SelectedAsset.Columns.localAssetId == localAssetId)
                .deleteAll(db)
        }
    }

    func removeFromSelection(localAssetIds: [String]) throws {
        guard !localAssetIds.isEmpty else { return }
        try db().write { db in
            try SelectedAsset
                .filter(localAssetIds.contains(SelectedAsset.Columns.localAssetId))
                .deleteAll(db)
        }
    }

    func clearSelection() throws {
        try db().write { db in
            try SelectedAsset.deleteAll(db)
        }
    }

    func getSelectedAssetIds() throws -> Set<String> {
        try db().read { db in
            let ids = try SelectedAsset
                .select(SelectedAsset.Columns.localAssetId)
                .fetchAll(db)
                .map { $0.localAssetId }
            return Set(ids)
        }
    }

    func getSelectedAssets() throws -> [SelectedAsset] {
        try db().read { db in
            try SelectedAsset
                .order(SelectedAsset.Columns.syncPriority.desc, SelectedAsset.Columns.addedAt.desc)
                .fetchAll(db)
        }
    }

    func getSelectionCount() throws -> Int {
        try db().read { db in
            try SelectedAsset.fetchCount(db)
        }
    }

    func isSelected(localAssetId: String) throws -> Bool {
        try db().read { db in
            try SelectedAsset
                .filter(SelectedAsset.Columns.localAssetId == localAssetId)
                .fetchCount(db) > 0
        }
    }

    // MARK: - Album Mappings (F9: Album Creation on Immich)

    func createAlbumMapping(localAlbumId: String, localAlbumTitle: String) throws -> AlbumMapping {
        var mapping = AlbumMapping(localAlbumId: localAlbumId, localAlbumTitle: localAlbumTitle)
        try db().write { db in
            try mapping.insert(db)
        }
        return mapping
    }

    func updateAlbumMapping(_ mapping: AlbumMapping) throws {
        try db().write { db in
            try mapping.update(db)
        }
    }

    func getAlbumMapping(localAlbumId: String) throws -> AlbumMapping? {
        try db().read { db in
            try AlbumMapping
                .filter(AlbumMapping.Columns.localAlbumId == localAlbumId)
                .fetchOne(db)
        }
    }

    func getAlbumMapping(id: Int64) throws -> AlbumMapping? {
        try db().read { db in
            try AlbumMapping.fetchOne(db, key: id)
        }
    }

    func getAllAlbumMappings() throws -> [AlbumMapping] {
        try db().read { db in
            try AlbumMapping
                .order(AlbumMapping.Columns.localAlbumTitle.asc)
                .fetchAll(db)
        }
    }

    func deleteAlbumMapping(id: Int64) throws {
        try db().write { db in
            try AlbumMapping.deleteOne(db, key: id)
        }
    }

    func addAlbumAssetLink(albumMappingId: Int64, localAssetId: String) throws {
        try addAlbumAssetLinks(albumMappingId: albumMappingId, localAssetIds: [localAssetId])
    }

    /// Batch variant: one transaction, one INSERT per id, no read-before-write.
    /// The (albumMappingId, localAssetId) pair is UNIQUE, so OR IGNORE is equivalent
    /// to the old "check then insert" and is what makes a 20k-photo album sync usable.
    func addAlbumAssetLinks(albumMappingId: Int64, localAssetIds: [String]) throws {
        guard !localAssetIds.isEmpty else { return }
        try db().write { db in
            for localAssetId in localAssetIds {
                try db.execute(
                    sql: """
                        INSERT OR IGNORE INTO album_asset_links (albumMappingId, localAssetId, addedToImmichAt)
                        VALUES (?, ?, NULL)
                        """,
                    arguments: [albumMappingId, localAssetId]
                )
            }
        }
    }

    func markAlbumAssetLinksAsSynced(albumMappingId: Int64, localAssetIds: [String]) throws {
        guard !localAssetIds.isEmpty else { return }
        try db().write { db in
            let now = Date()
            // Chunk the IN(...) list: SQLite accepts at most 32,766 variables and an
            // album can carry more ids than that.
            let chunkSize = 800
            var start = 0
            while start < localAssetIds.count {
                let end = min(start + chunkSize, localAssetIds.count)
                let chunk = Array(localAssetIds[start..<end])
                var args: [DatabaseValueConvertible] = [now, albumMappingId]
                args.append(contentsOf: chunk)
                try db.execute(
                    sql: """
                        UPDATE album_asset_links
                        SET addedToImmichAt = ?
                        WHERE albumMappingId = ? AND localAssetId IN (\(chunk.map { _ in "?" }.joined(separator: ", ")))
                        """,
                    arguments: StatementArguments(args)
                )
                start = end
            }
        }
    }

    func getUnSyncedAlbumAssetLinks(albumMappingId: Int64) throws -> [AlbumAssetLink] {
        try db().read { db in
            try AlbumAssetLink
                .filter(AlbumAssetLink.Columns.albumMappingId == albumMappingId)
                .filter(AlbumAssetLink.Columns.addedToImmichAt == nil)
                .fetchAll(db)
        }
    }

    func getAlbumAssetCount(albumMappingId: Int64) throws -> Int {
        try db().read { db in
            try AlbumAssetLink
                .filter(AlbumAssetLink.Columns.albumMappingId == albumMappingId)
                .fetchCount(db)
        }
    }

    // MARK: - Sync Conflicts (F10: Conflict Resolution)

    func createConflict(
        localAssetId: String,
        immichAssetId: String?,
        conflictType: ConflictType,
        localFingerprint: String? = nil,
        serverChecksum: String? = nil
    ) throws -> SyncConflict {
        var conflict = SyncConflict(
            localAssetId: localAssetId,
            immichAssetId: immichAssetId,
            conflictType: conflictType,
            localFingerprint: localFingerprint,
            serverChecksum: serverChecksum
        )
        try db().write { db in
            try conflict.insert(db)
        }
        return conflict
    }

    /// Records a detected conflict, unless an unresolved one of the same kind is already there.
    ///
    /// Reconciliation runs on demand, so the same mismatch is found again on every run; without this
    /// the conflict list would grow by one duplicate row each time.
    @discardableResult
    func recordConflictIfNew(
        localAssetId: String,
        immichAssetId: String?,
        conflictType: ConflictType,
        localFingerprint: String? = nil,
        serverChecksum: String? = nil
    ) throws -> Bool {
        try db().write { db in
            let existing = try SyncConflict
                .filter(SyncConflict.Columns.localAssetId == localAssetId)
                .filter(SyncConflict.Columns.conflictType == conflictType.rawValue)
                .filter(SyncConflict.Columns.resolvedAt == nil)
                .fetchCount(db)
            guard existing == 0 else { return false }

            var conflict = SyncConflict(
                localAssetId: localAssetId,
                immichAssetId: immichAssetId,
                conflictType: conflictType,
                localFingerprint: localFingerprint,
                serverChecksum: serverChecksum
            )
            try conflict.insert(db)
            return true
        }
    }

    func resolveConflict(id: Int64, resolution: ConflictResolution) throws {
        try db().write { db in
            guard var conflict = try SyncConflict.fetchOne(db, key: id) else { return }
            conflict.resolvedAt = Date()
            conflict.resolution = resolution.rawValue
            try conflict.update(db)
        }
    }

    func getConflict(id: Int64) throws -> SyncConflict? {
        try db().read { db in
            try SyncConflict.fetchOne(db, key: id)
        }
    }

    func getUnresolvedConflicts(limit: Int = 200, offset: Int = 0) throws -> [SyncConflict] {
        try db().read { db in
            try SyncConflict
                .filter(SyncConflict.Columns.resolvedAt == nil)
                .order(SyncConflict.Columns.detectedAt.desc)
                .limit(limit, offset: offset)
                .fetchAll(db)
        }
    }

    func getUnresolvedConflictCount() throws -> Int {
        try db().read { db in
            try SyncConflict
                .filter(SyncConflict.Columns.resolvedAt == nil)
                .fetchCount(db)
        }
    }

    func getAllConflicts(limit: Int = 100) throws -> [SyncConflict] {
        try db().read { db in
            try SyncConflict
                .order(SyncConflict.Columns.detectedAt.desc)
                .limit(limit)
                .fetchAll(db)
        }
    }

    func deleteConflict(id: Int64) throws {
        try db().write { db in
            try SyncConflict.deleteOne(db, key: id)
        }
    }

    func clearResolvedConflicts() throws {
        try db().write { db in
            try SyncConflict
                .filter(SyncConflict.Columns.resolvedAt != nil)
                .deleteAll(db)
        }
    }

    // MARK: - Export / Import

    func exportDatabase(to destinationURL: URL) throws {
        // Checkpoint WAL to ensure all data is in the main db file
        try checkpoint(truncate: true)

        // Follow the database that is actually open — it may live at a custom path.
        let dbURL = Self.databaseURL
        let dbDir = dbURL.deletingLastPathComponent()
        let configURL = AppConfig.configURL

        // Create a zip archive with .immich-icloud-backup extension
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Copy database files
        let dbFile = dbURL
        let walFile = URL(fileURLWithPath: dbURL.path + "-wal")
        let shmFile = URL(fileURLWithPath: dbURL.path + "-shm")

        guard FileManager.default.fileExists(atPath: dbFile.path) else {
            throw AppError.migrationExportFailed("Ledger database not found at \(dbFile.path)")
        }
        try FileManager.default.copyItem(at: dbFile, to: tempDir.appendingPathComponent("ledger.sqlite"))
        if FileManager.default.fileExists(atPath: walFile.path) {
            try FileManager.default.copyItem(at: walFile, to: tempDir.appendingPathComponent("ledger.sqlite-wal"))
        }
        if FileManager.default.fileExists(atPath: shmFile.path) {
            try FileManager.default.copyItem(at: shmFile, to: tempDir.appendingPathComponent("ledger.sqlite-shm"))
        }

        // Copy config (non-secret settings only)
        if FileManager.default.fileExists(atPath: configURL.path) {
            try FileManager.default.copyItem(at: configURL, to: tempDir.appendingPathComponent("config.json"))
        }

        // Create zip. Copy errors used to be swallowed by `try?`, so the function
        // reported success while the destination never received the archive.
        let coordinator = NSFileCoordinator()
        var coordinationError: NSError?
        var copyError: Error?
        coordinator.coordinate(readingItemAt: tempDir, options: .forUploading, error: &coordinationError) { zipURL in
            do {
                try? FileManager.default.removeItem(at: destinationURL)
                try FileManager.default.copyItem(at: zipURL, to: destinationURL)
            } catch {
                copyError = error
            }
        }
        if let coordinationError {
            throw AppError.migrationExportFailed(coordinationError.localizedDescription)
        }
        if let copyError {
            throw AppError.migrationExportFailed("Could not write the backup: \(copyError.localizedDescription)")
        }
        let written = (try? FileManager.default.attributesOfItem(atPath: destinationURL.path)[.size] as? Int64) ?? 0
        guard written > 0 else {
            throw AppError.migrationExportFailed("The backup file is empty: \(destinationURL.lastPathComponent)")
        }
    }

    func importDatabase(from sourceURL: URL) throws {
        // Unzip the backup
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Unzip using NSFileCoordinator
        try FileManager.default.unzipItem(at: sourceURL, to: tempDir)

        // Validate: must contain ledger.sqlite
        let importedDB = tempDir.appendingPathComponent("ledger.sqlite")
        guard FileManager.default.fileExists(atPath: importedDB.path) else {
            throw AppError.invalidBackupFile
        }

        // Validate the imported database is a valid SQLite file
        do {
            let testDB = try DatabaseQueue(path: importedDB.path)
            defer { try? testDB.close() }
            _ = try testDB.read { db in
                try LedgerRecord.fetchCount(db)
            }
        } catch {
            throw AppError.migrationImportFailed("Invalid database: \(ErrorText.describe(error))")
        }

        // Resolve the destination *before* the config file is replaced: reopening via
        // Self.databaseURL re-reads config.json and could land somewhere else entirely.
        let targetURL = Self.databaseURL
        let dbDir = targetURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dbDir, withIntermediateDirectories: true)

        // Close current database so the files can be swapped
        closeDatabase()

        func reopenAfterFailure() {
            if dbQueue == nil { try? openDatabase(path: targetURL.path) }
        }

        // Replace database files
        let filesToReplace = ["ledger.sqlite", "ledger.sqlite-wal", "ledger.sqlite-shm"]
        do {
            for file in filesToReplace {
                let dest = dbDir.appendingPathComponent(file)
                let source = tempDir.appendingPathComponent(file)
                try? FileManager.default.removeItem(at: dest)
                if FileManager.default.fileExists(atPath: source.path) {
                    try FileManager.default.copyItem(at: source, to: dest)
                }
            }
        } catch {
            reopenAfterFailure()
            throw AppError.migrationImportFailed("Could not restore the database: \(ErrorText.describe(error))")
        }

        // Replace config if present
        let importedConfig = tempDir.appendingPathComponent("config.json")
        if FileManager.default.fileExists(atPath: importedConfig.path) {
            let configDest = AppConfig.configURL
            try? FileManager.default.removeItem(at: configDest)
            try? FileManager.default.copyItem(at: importedConfig, to: configDest)
        }

        // Reopen the exact file we just restored
        do {
            try openDatabase(path: targetURL.path)
        } catch {
            reopenAfterFailure()
            throw AppError.migrationImportFailed("Restored, but the database could not be reopened: \(ErrorText.describe(error))")
        }
    }
}

// MARK: - FileManager Zip Helpers

private extension FileManager {
    func unzipItem(at sourceURL: URL, to destinationURL: URL) throws {
        // Use Process to call ditto for unzipping (standard macOS tool)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = ["-xk", sourceURL.path, destinationURL.path]
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw AppError.migrationImportFailed("Failed to extract backup archive")
        }
    }
}
