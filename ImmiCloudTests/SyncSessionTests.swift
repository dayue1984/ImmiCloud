import XCTest
@testable import ImmiCloud

/// Regression tests for the two bugs behind "5737 pending but 30 000+ processed,
/// never finishing": the sync session had no primary key after insert (so it could
/// never be finalized), and nothing recorded that a run had been superseded.
final class SyncSessionTests: XCTestCase {

    private var tempDir: URL!
    private var store: LedgerStore!

    override func setUp() async throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SyncSessionTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        store = LedgerStore(testDatabasePath: tempDir.appendingPathComponent("ledger.sqlite").path)
    }

    override func tearDown() async throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    func testCreatedSessionCarriesItsRowId() async throws {
        let session = try await store.createSyncSession(isDryRun: false)
        XCTAssertNotNil(session.id, "without a row id updateSyncSession() can never finalize the run")
    }

    func testSessionCanBeFinalized() async throws {
        var session = try await store.createSyncSession(isDryRun: true)
        let id = try XCTUnwrap(session.id)

        session.completedAt = Date()
        session.status = SyncSessionStatus.completed.rawValue
        session.totalScanned = 12
        session.totalUploaded = 10
        try await store.updateSyncSession(session)

        let stored = try await store.getSyncSession(id: id)
        XCTAssertEqual(stored?.status, "completed")
        XCTAssertEqual(stored?.totalScanned, 12)
        XCTAssertNotNil(stored?.completedAt)
    }

    func testContentDuplicateIsRememberedAndSettled() async throws {
        let fingerprint = String(repeating: "a", count: 64)
        try await store.recordUpload(
            localAssetId: "ORIGINAL/L0/001",
            fingerprint: fingerprint,
            creationDate: Date(),
            mediaType: .photo,
            immichAssetId: "immich-1"
        )
        let match = try await store.recordForFingerprint(fingerprint)
        XCTAssertEqual(match, "immich-1")

        try await store.recordContentDuplicate(
            localAssetId: "DUPLICATE/L0/001",
            fingerprint: fingerprint,
            creationDate: Date(),
            mediaType: .photo,
            matchingAssetId: match
        )

        let settled = try await store.syncedOrIgnoredAssetIds()
        XCTAssertTrue(settled.contains("DUPLICATE/L0/001"),
                      "a known duplicate must be skipped by id, not re-hashed on every sync")

        let duplicate = try await store.record(forLocalAssetId: "DUPLICATE/L0/001")
        XCTAssertEqual(duplicate?.status, "blocked")
        XCTAssertEqual(duplicate?.immichAssetId, "immich-1")
    }

    func testOrphanedSessionsAreClosedOnLaunch() async throws {
        let orphan = try await store.createSyncSession(isDryRun: false)
        XCTAssertEqual(orphan.status, SyncSessionStatus.inProgress.rawValue)

        let closed = try await store.closeOrphanedSyncSessions()
        XCTAssertEqual(closed, 1)

        let orphanID = try XCTUnwrap(orphan.id)
        let stored = try await store.getSyncSession(id: orphanID)
        XCTAssertEqual(stored?.status, SyncSessionStatus.failed.rawValue)
        XCTAssertNotNil(stored?.completedAt)
        XCTAssertNotNil(stored?.errorMessage)
    }
}
