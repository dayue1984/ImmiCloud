import XCTest
@testable import ImmiCloud

/// The failed-uploads list needs three things from the ledger: read the failures, put them back in
/// the queue, or stop retrying them. These pin all three.
final class FailedAssetsTests: XCTestCase {

    private var store: LedgerStore!
    private var tempDir: URL!

    override func setUp() async throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("FailedAssetsTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        store = LedgerStore(testDatabasePath: tempDir.appendingPathComponent("test.sqlite").path)
    }

    override func tearDown() async throws {
        store = nil
        if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
    }

    private func fail(_ id: String, reason: String = "Could not connect to the server") async throws {
        try await store.recordFailure(
            localAssetId: id,
            fingerprint: nil,
            creationDate: Date(),
            mediaType: .photo,
            error: reason
        )
    }

    func testFailedRecordsReturnOnlyFailures() async throws {
        try await store.recordUpload(
            localAssetId: "done-1", fingerprint: "fp-1", creationDate: Date(),
            mediaType: .photo, immichAssetId: "immich-1"
        )
        try await fail("failed-1")
        try await fail("failed-2")

        let records = try await store.failedRecords()
        XCTAssertEqual(Set(records.map(\.localAssetId)), ["failed-1", "failed-2"])
        let failedIds = try await store.failedAssetIds()
        XCTAssertEqual(failedIds.count, 2)
    }

    func testRequeuePutsFailuresBackInTheQueue() async throws {
        try await fail("failed-1")
        try await fail("failed-2")

        let changed = try await store.requeueFailedAssets()
        XCTAssertEqual(changed, 2)

        // No longer failed, no stale error, and the attempt counter is reset so the retry policy
        // starts from zero rather than giving up on the first try.
        let remaining = try await store.failedRecords()
        XCTAssertEqual(remaining.count, 0)
        for id in ["failed-1", "failed-2"] {
            let record = try await store.record(forLocalAssetId: id)
            XCTAssertEqual(record?.status, AssetStatus.new.rawValue)
            XCTAssertNil(record?.errorMessage)
            XCTAssertEqual(record?.uploadAttemptCount, 0)
        }
    }

    func testRequeueSubsetLeavesTheRestFailed() async throws {
        try await fail("failed-1")
        try await fail("failed-2")

        let changed = try await store.requeueFailedAssets(ids: ["failed-1"])
        XCTAssertEqual(changed, 1)
        let stillFailed = try await store.failedAssetIds()
        XCTAssertEqual(stillFailed, ["failed-2"])
    }

    func testIgnoreKeepsTheReasonAndStopsCountingAsFailure() async throws {
        try await fail("failed-1", reason: "This item is no longer in the photo library")

        let changed = try await store.ignoreFailedAssets(reason: "This item is no longer in the photo library")
        XCTAssertEqual(changed, 1)
        let remaining = try await store.failedRecords()
        XCTAssertEqual(remaining.count, 0)

        let record = try await store.record(forLocalAssetId: "failed-1")
        XCTAssertEqual(record?.status, AssetStatus.ignored.rawValue)
        XCTAssertEqual(record?.errorMessage, "This item is no longer in the photo library")
    }
}
