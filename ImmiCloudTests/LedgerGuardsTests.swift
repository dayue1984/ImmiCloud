import XCTest
@testable import ImmiCloud

/// Guards added after the review: settled rows must stay settled, and update tags must be real
/// versions ordered by number rather than by publish date.
final class LedgerGuardsTests: XCTestCase {

    private var store: LedgerStore!
    private var tempDir: URL!

    override func setUp() async throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("LedgerGuardsTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        store = LedgerStore(testDatabasePath: tempDir.appendingPathComponent("test.sqlite").path)
    }

    override func tearDown() async throws {
        store = nil
        if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
    }

    func testRecordUploadDoesNotUndoNeverUpload() async throws {
        try await store.markAsIgnored(localAssetId: "asset-1")

        // An upload already in flight finishes after the user said "Never Upload".
        try await store.recordUpload(
            localAssetId: "asset-1", fingerprint: "fp-1", creationDate: Date(),
            mediaType: .photo, immichAssetId: "immich-1"
        )

        let record = try await store.record(forLocalAssetId: "asset-1")
        XCTAssertEqual(record?.status, AssetStatus.ignored.rawValue)
    }

    func testRecordFailureDoesNotReopenAClosedAsset() async throws {
        try await store.markAsIgnored(localAssetId: "asset-2")

        try await store.recordFailure(
            localAssetId: "asset-2", fingerprint: nil, creationDate: Date(),
            mediaType: .photo, error: "boom"
        )

        let record = try await store.record(forLocalAssetId: "asset-2")
        XCTAssertEqual(record?.status, AssetStatus.ignored.rawValue)
        XCTAssertEqual(record?.uploadAttemptCount, 0)
    }

    func testBlockedRowsCountAsSettledInBothQueries() async throws {
        try await store.recordContentDuplicate(
            localAssetId: "dup-1", fingerprint: "fp-x", creationDate: Date(),
            mediaType: .photo, matchingAssetId: "immich-x"
        )

        let perAsset = try await store.isIgnoredOrUploaded(localAssetId: "dup-1")
        let batch = try await store.syncedOrIgnoredAssetIds()

        XCTAssertTrue(perAsset, "a blocked duplicate is settled")
        XCTAssertTrue(batch.contains("dup-1"))
    }
}

/// Release tags: only plain versions are updates, and the highest one wins.
final class ReleaseTagTests: XCTestCase {

    func testPlainVersionsAreAccepted() {
        XCTAssertTrue(UpdateService.isReleaseTag("v1.0.12"))
        XCTAssertTrue(UpdateService.isReleaseTag("1.2.0"))
        XCTAssertTrue(UpdateService.isReleaseTag("2"))
    }

    func testEverythingElseIsRejected() {
        for tag in ["1.2.0-rc1", "v1.1.0-beta2", "2026-12-22", "release-2.0.0", "", "v", "v1.0.x"] {
            XCTAssertFalse(UpdateService.isReleaseTag(tag), "should reject \(tag)")
        }
    }

    func testOrderingPutsTheNewestFirst() {
        let tags = ["v1.0.9", "v1.0.12", "v1.0.10"]
        let sorted = tags.sorted { UpdateService.isNewer($0, than: $1) }
        XCTAssertEqual(sorted, ["v1.0.12", "v1.0.10", "v1.0.9"])
    }
}
