import XCTest
@testable import ImmiCloud

/// Covers the batch/migration paths added for 1.0.0: chunked lookups, fingerprint
/// ownership hand-off on re-upload, checksum storage and grouped stats.
final class LedgerBatchTests: XCTestCase {

    private var store: LedgerStore!
    private var tempDir: URL!

    override func setUp() async throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("LedgerBatchTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        store = LedgerStore(testDatabasePath: tempDir.appendingPathComponent("test.sqlite").path)
    }

    override func tearDown() async throws {
        store = nil
        try? FileManager.default.removeItem(at: tempDir)
    }

    // MARK: - Chunked IN(...) queries

    /// `recordsForAssets` used to build one IN(...) with every id. SQLite caps bound
    /// variables (32,766 here), so a large library threw and the caller treated every
    /// asset as new. It now queries in chunks of 800.
    func testRecordsForAssetsHandlesMoreIdsThanSQLiteAllows() async throws {
        let ids = (0..<1_900).map { "asset-\($0)" }
        for id in ids where Int(id.split(separator: "-")[1])! % 100 == 0 {
            try await store.recordUpload(
                localAssetId: id, fingerprint: "fp-\(id)", creationDate: nil,
                mediaType: .photo, immichAssetId: "immich-\(id)"
            )
        }

        let records = try await store.recordsForAssets(localAssetIds: ids)

        XCTAssertEqual(records.count, 19, "Every stored id must come back, across chunk boundaries")
        XCTAssertEqual(records["asset-100"]?.immichAssetId, "immich-asset-100")
        XCTAssertEqual(records["asset-1800"]?.immichAssetId, "immich-asset-1800",
                       "Ids in the last chunk must be fetched too")
        XCTAssertNil(records["asset-101"])
    }

    func testUpdateLastSeenHandlesLargeBatches() async throws {
        for index in 0..<1_700 {
            try await store.recordFailure(
                localAssetId: "seen-\(index)", fingerprint: nil, creationDate: nil,
                mediaType: .photo, error: "x"
            )
        }
        let ids = (0..<1_700).map { "seen-\($0)" }
        try await store.updateLastSeen(localAssetIds: ids)

        let records = try await store.recordsForAssets(localAssetIds: ids)
        for record in records.values {
            XCTAssertNotNil(record.lastSeenInICloudAt)
        }
    }

    // MARK: - Fingerprint ownership

    /// A failed row still owns its fingerprint because the unique index only checks
    /// `fingerprint IS NOT NULL`. Uploading again must not throw or clobber that row.
    func testUploadReclaimsFingerprintFromFailedRecord() async throws {
        try await store.recordFailure(
            localAssetId: "old-id", fingerprint: "shared-fp", creationDate: nil,
            mediaType: .photo, error: "boom"
        )

        try await store.recordUpload(
            localAssetId: "new-id", fingerprint: "shared-fp", creationDate: nil,
            mediaType: .photo, immichAssetId: "immich-new"
        )

        let newRecord = try await store.record(forLocalAssetId: "new-id")
        XCTAssertEqual(newRecord?.status, AssetStatus.uploaded.rawValue)
        XCTAssertEqual(newRecord?.fingerprint, "shared-fp")

        let oldRecord = try await store.record(forLocalAssetId: "old-id")
        XCTAssertEqual(oldRecord?.status, AssetStatus.failed.rawValue,
                       "The previously failed row must survive untouched apart from its fingerprint")
        XCTAssertNil(oldRecord?.fingerprint, "The fingerprint must be released to the new owner")
    }

    /// resetForReUpload has to clear the fingerprint too, otherwise the very next
    /// recordUpload trips over the unique index.
    func testResetForReUploadAllowsImmediateReupload() async throws {
        try await store.recordUpload(
            localAssetId: "asset-1", fingerprint: "fp-1", creationDate: nil,
            mediaType: .photo, immichAssetId: "immich-1"
        )

        try await store.resetForReUpload(localAssetId: "asset-1")
        let reset = try await store.record(forLocalAssetId: "asset-1")
        XCTAssertEqual(reset?.status, AssetStatus.new.rawValue)
        XCTAssertNil(reset?.fingerprint)
        XCTAssertNil(reset?.immichAssetId)

        try await store.recordUpload(
            localAssetId: "asset-1", fingerprint: "fp-1", creationDate: nil,
            mediaType: .photo, immichAssetId: "immich-2"
        )
        let reuploaded = try await store.record(forLocalAssetId: "asset-1")
        XCTAssertEqual(reuploaded?.immichAssetId, "immich-2")
        XCTAssertEqual(reuploaded?.status, AssetStatus.uploaded.rawValue)
    }

    // MARK: - Server checksum

    func testServerChecksumRoundTrips() async throws {
        try await store.recordUpload(
            localAssetId: "asset-cs", fingerprint: "fp-cs", creationDate: nil,
            mediaType: .video, immichAssetId: "immich-cs",
            serverChecksum: "q83vEjRWeJA="
        )

        let record = try await store.record(forLocalAssetId: "asset-cs")
        XCTAssertEqual(record?.serverChecksum, "q83vEjRWeJA=",
                       "Reconciliation compares this value against the server, so it must persist")
    }

    // MARK: - Grouped stats

    func testStatsCountsEveryStatusInOnePass() async throws {
        try await store.recordUpload(
            localAssetId: "u1", fingerprint: "ufp", creationDate: nil,
            mediaType: .photo, immichAssetId: "i1"
        )
        try await store.recordFailure(
            localAssetId: "f1", fingerprint: nil, creationDate: nil,
            mediaType: .photo, error: "x"
        )
        try await store.markAsIgnored(localAssetId: "i1")

        let stats = try await store.stats()
        XCTAssertEqual(stats.totalAssets, 3)
        XCTAssertEqual(stats.uploadedCount, 1)
        XCTAssertEqual(stats.failedCount, 1)
        XCTAssertEqual(stats.ignoredCount, 1)
        XCTAssertEqual(stats.blockedCount, 0)
        XCTAssertEqual(stats.pendingCount, 0)
    }

    // MARK: - Immich checksum algorithm

    func testImmichChecksumMatchesServerAlgorithm() {
        // Immich stores base64(SHA-1(bytes)). "abc" is the canonical test vector.
        let checksum = PhotoFingerprint.immichChecksum(from: Data("abc".utf8))
        XCTAssertEqual(checksum, "qZk+NkcGgWq6PiVxeFDCbJzQ2J0=")

        // The fingerprint stays hex SHA-256, used only as the ledger identity.
        let fingerprint = PhotoFingerprint.generate(from: Data("abc".utf8))
        XCTAssertEqual(fingerprint.count, 64)
        XCTAssertNotEqual(fingerprint, checksum)
    }
}
