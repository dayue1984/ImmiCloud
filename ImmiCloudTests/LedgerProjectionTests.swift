import XCTest
@testable import ImmiCloud

/// Projection queries used to avoid materialising 29k `LedgerRecord`s where three columns will do.
final class LedgerProjectionTests: XCTestCase {

    private var store: LedgerStore!
    private var tempDir: URL!

    override func setUp() async throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("LedgerProjectionTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        store = LedgerStore(testDatabasePath: tempDir.appendingPathComponent("test.sqlite").path)
    }

    override func tearDown() async throws {
        store = nil
        if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
    }

    func testUploadedStampsCoverOnlyUploadedRows() async throws {
        try await store.recordUpload(
            localAssetId: "a", fingerprint: "fp-a", creationDate: Date(),
            mediaType: .photo, immichAssetId: "immich-a", serverChecksum: "sum-a"
        )
        try await store.recordFailure(
            localAssetId: "b", fingerprint: nil, creationDate: Date(),
            mediaType: .photo, error: "boom"
        )
        try await store.markAsIgnored(localAssetId: "c")

        let stamps = try await store.uploadedStamps()
        XCTAssertEqual(stamps.map(\.localAssetId), ["a"])
        XCTAssertEqual(stamps.first?.immichAssetId, "immich-a")
        XCTAssertEqual(stamps.first?.serverChecksum, "sum-a")
    }

    func testRecordsForIdsSpansChunks() async throws {
        // More than one 500-row chunk, so the IN-list batching is exercised.
        let ids = (0..<640).map { "asset-\($0)" }
        for id in ids {
            try await store.recordUpload(
                localAssetId: id, fingerprint: "fp-\(id)", creationDate: Date(),
                mediaType: .photo, immichAssetId: "immich-\(id)"
            )
        }

        let records = try await store.records(forLocalAssetIds: ids)
        XCTAssertEqual(records.count, 640)

        let missing = try await store.records(forLocalAssetIds: ["nope", "asset-7"])
        XCTAssertEqual(missing.map(\.localAssetId), ["asset-7"])
    }
}
