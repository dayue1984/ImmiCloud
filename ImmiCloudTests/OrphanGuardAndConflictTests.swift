import XCTest
@testable import ImmiCloud

/// Bulk server deletes are irreversible and "orphaned" can mean the whole library; the guard has to
/// hold at the edges.
final class OrphanDeletionPolicyTests: XCTestCase {

    func testSmallLibrariesGetAFloorAllowance() {
        XCTAssertEqual(OrphanDeletionPolicy.allowance(serverAssetCount: 100), 25)
        XCTAssertEqual(OrphanDeletionPolicy.allowance(serverAssetCount: 0), 25)
        XCTAssertNil(OrphanDeletionPolicy.refusal(count: 25, serverAssetCount: 100))
        XCTAssertNotNil(OrphanDeletionPolicy.refusal(count: 26, serverAssetCount: 100))
    }

    func testLargeLibrariesScaleWithTheLibrary() {
        // 28,800 assets → 5% = 1,440.
        XCTAssertEqual(OrphanDeletionPolicy.allowance(serverAssetCount: 28_800), 1_440)
        XCTAssertNil(OrphanDeletionPolicy.refusal(count: 1_400, serverAssetCount: 28_800))
        XCTAssertNotNil(OrphanDeletionPolicy.refusal(count: 1_500, serverAssetCount: 28_800))
    }

    func testWholeLibraryDeleteIsAlwaysRefused() {
        for total in [100, 1_000, 28_800, 200_000] {
            XCTAssertNotNil(
                OrphanDeletionPolicy.refusal(count: total, serverAssetCount: total),
                "deleting every asset (\(total)) must be refused"
            )
        }
    }

    func testNothingSelectedIsNotAnError() {
        XCTAssertNil(OrphanDeletionPolicy.refusal(count: 0, serverAssetCount: 1_000))
    }
}

/// A repeated reconciliation must not pile up duplicate conflict rows.
final class ConflictRecordingTests: XCTestCase {

    private var store: LedgerStore!
    private var tempDir: URL!

    override func setUp() async throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ConflictRecordingTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        store = LedgerStore(testDatabasePath: tempDir.appendingPathComponent("test.sqlite").path)
    }

    override func tearDown() async throws {
        store = nil
        if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
    }

    func testSameMismatchIsRecordedOnce() async throws {
        let first = try await store.recordConflictIfNew(
            localAssetId: "asset-1", immichAssetId: "immich-1",
            conflictType: .checksumMismatch, localFingerprint: "fp", serverChecksum: "sum"
        )
        let second = try await store.recordConflictIfNew(
            localAssetId: "asset-1", immichAssetId: "immich-1",
            conflictType: .checksumMismatch, localFingerprint: "fp", serverChecksum: "sum"
        )

        XCTAssertTrue(first)
        XCTAssertFalse(second, "the second reconciliation of the same mismatch is a no-op")

        let unresolved = try await store.getUnresolvedConflicts()
        XCTAssertEqual(unresolved.count, 1)
        XCTAssertEqual(unresolved.first?.conflictType, ConflictType.checksumMismatch.rawValue)
        XCTAssertEqual(unresolved.first?.serverChecksum, "sum")
    }

    func testAResolvedConflictCanBeRecordedAgain() async throws {
        try await store.recordConflictIfNew(
            localAssetId: "asset-2", immichAssetId: "immich-2", conflictType: .checksumMismatch
        )
        let existing = try await store.getUnresolvedConflicts()
        guard let id = existing.first?.id else { return XCTFail("no conflict") }
        try await store.resolveConflict(id: id, resolution: .skip)

        let again = try await store.recordConflictIfNew(
            localAssetId: "asset-2", immichAssetId: "immich-2", conflictType: .checksumMismatch
        )
        XCTAssertTrue(again, "a new mismatch after the last one was resolved is news")
    }

    func testDifferentTypesAreSeparate() async throws {
        try await store.recordConflictIfNew(
            localAssetId: "asset-3", immichAssetId: "immich-3", conflictType: .checksumMismatch
        )
        let missing = try await store.recordConflictIfNew(
            localAssetId: "asset-3", immichAssetId: nil, conflictType: .missingOnServer
        )
        XCTAssertTrue(missing)
        let conflicts = try await store.getUnresolvedConflicts()
        XCTAssertEqual(conflicts.count, 2)
    }
}
