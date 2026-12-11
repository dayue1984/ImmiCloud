import XCTest
import GRDB
@testable import ImmiCloud

/// The snapshot used to be a `FileManager.copyItem` of the live database from a detached
/// task, which could capture a torn or half-written file. It is now `VACUUM INTO`.
final class SnapshotWriteTests: XCTestCase {

    private var store: LedgerStore!
    private var tempDir: URL!

    override func setUp() async throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SnapshotWriteTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        store = LedgerStore(testDatabasePath: tempDir.appendingPathComponent("test.sqlite").path)
    }

    override func tearDown() async throws {
        store = nil
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    func testWriteSnapshotProducesReadableDatabaseWithSameRows() async throws {
        for index in 0..<5 {
            try await store.recordUpload(
                localAssetId: "asset-\(index)",
                fingerprint: "fp-\(index)",
                creationDate: Date(),
                mediaType: .photo,
                immichAssetId: "immich-\(index)"
            )
        }

        let snapshotURL = tempDir.appendingPathComponent("snapshot.sqlite")
        try await store.writeSnapshot(to: snapshotURL)

        XCTAssertTrue(FileManager.default.fileExists(atPath: snapshotURL.path))

        // Open the snapshot on its own and read it back: a torn copy fails here.
        let snapshotQueue = try DatabaseQueue(path: snapshotURL.path)
        let rows = try await snapshotQueue.read { db in
            try LedgerRecord.fetchCount(db)
        }
        XCTAssertEqual(rows, 5)

        let uploaded = try await snapshotQueue.read { db in
            try LedgerRecord.filter(Column("status") == AssetStatus.uploaded.rawValue).fetchCount(db)
        }
        XCTAssertEqual(uploaded, 5)
    }

    func testWriteSnapshotReplacesExistingFile() async throws {
        try await store.recordUpload(
            localAssetId: "asset-1",
            fingerprint: "fp-1",
            creationDate: Date(),
            mediaType: .photo,
            immichAssetId: "immich-1"
        )

        let snapshotURL = tempDir.appendingPathComponent("snapshot.sqlite")
        try await store.writeSnapshot(to: snapshotURL)
        // A second call must not fail on the existing file.
        try await store.writeSnapshot(to: snapshotURL)

        let snapshotQueue = try DatabaseQueue(path: snapshotURL.path)
        let rows = try await snapshotQueue.read { db in
            try LedgerRecord.fetchCount(db)
        }
        XCTAssertEqual(rows, 1)
    }
}
