import XCTest
@testable import ImmiCloud

/// Covers the append-only checkpoint format: the old writer rewrote the whole id set as
/// pretty-printed JSON every 200 assets; the new one appends one line per id.
final class SyncCheckpointAppendTests: XCTestCase {

    override func tearDown() async throws {
        SyncCheckpoint.clear()
    }

    func testAppendCreatesHeaderAndLoadsIds() {
        SyncCheckpoint.append(
            assetIds: ["a1", "a2"],
            timestamp: Date(),
            totalAssets: 42,
            isDryRun: false
        )
        SyncCheckpoint.append(
            assetIds: ["a3"],
            timestamp: Date(),
            totalAssets: 42,
            isDryRun: false
        )

        let loaded = SyncCheckpoint.load()
        XCTAssertNotNil(loaded)
        XCTAssertEqual(loaded?.processedAssetIds, ["a1", "a2", "a3"])
        XCTAssertEqual(loaded?.totalAssets, 42)
        XCTAssertEqual(loaded?.isDryRun, false)
    }

    func testAppendIsUnionWithExistingFullSave() {
        SyncCheckpoint(
            processedAssetIds: ["first"],
            timestamp: Date(),
            totalAssets: 5,
            isDryRun: true
        ).save()

        SyncCheckpoint.append(
            assetIds: ["second"],
            timestamp: Date(),
            totalAssets: 5,
            isDryRun: true
        )

        XCTAssertEqual(SyncCheckpoint.load()?.processedAssetIds, ["first", "second"])
    }

    func testAppendIgnoresEmptyBatch() {
        SyncCheckpoint.append(assetIds: [], timestamp: Date(), totalAssets: 1, isDryRun: false)
        XCTAssertNil(SyncCheckpoint.load())
    }

    func testLoadStillReadsLegacyPrettyPrintedJSON() throws {
        // Format written by previous builds: one JSON document, pretty printed.
        let payload = """
        {
          "processedAssetIds" : [
            "legacy-1",
            "legacy-2"
          ],
          "timestamp" : "2026-01-01T00:00:00Z",
          "totalAssets" : 7,
          "isDryRun" : false
        }
        """
        try Data(payload.utf8).write(to: SyncCheckpoint.checkpointURL)

        let loaded = SyncCheckpoint.load()
        XCTAssertEqual(loaded?.processedAssetIds, ["legacy-1", "legacy-2"])
        XCTAssertEqual(loaded?.totalAssets, 7)
    }

    func testAppendAfterPartialTrailingLineStaysParseable() throws {
        SyncCheckpoint.append(assetIds: ["a1"], timestamp: Date(), totalAssets: 3, isDryRun: false)

        // Simulate a crash mid-write: no trailing newline, half an id.
        let handle = try FileHandle(forWritingTo: SyncCheckpoint.checkpointURL)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("partial".utf8))
        try handle.close()

        SyncCheckpoint.append(assetIds: ["a2"], timestamp: Date(), totalAssets: 3, isDryRun: false)

        XCTAssertEqual(SyncCheckpoint.load()?.processedAssetIds, ["a1", "a2"])
    }
}
