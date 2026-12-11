import XCTest
@testable import ImmiCloud

final class RuntimeStateMarkerTests: XCTestCase {
    private var directory: URL!
    private var originalURL: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("RuntimeStateMarkerTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        originalURL = RuntimeStateMarker.fileURL
        RuntimeStateMarker.fileURL = directory.appendingPathComponent("runtime-state.txt")
    }

    override func tearDownWithError() throws {
        RuntimeStateMarker.fileURL = originalURL
        try? FileManager.default.removeItem(at: directory)
    }

    func testNoteWritesActivityAndTimestamp() throws {
        RuntimeStateMarker.note("syncing")

        let previous = try XCTUnwrap(RuntimeStateMarker.read())
        XCTAssertEqual(previous.activity, "syncing")
        XCTAssertNotEqual(previous.startedAt, .distantPast)
        XCTAssertTrue(previous.raw.contains("version="))
    }

    func testNoteReplacesActivity() throws {
        RuntimeStateMarker.note("syncing")
        RuntimeStateMarker.note("idle")

        XCTAssertEqual(RuntimeStateMarker.read()?.activity, "idle")
    }

    func testCleanExitRemovesTheBreadcrumb() throws {
        RuntimeStateMarker.note("syncing")
        RuntimeStateMarker.markCleanExit()

        XCTAssertNil(RuntimeStateMarker.read())
    }

    /// A missing file must read as "clean", not crash or invent a previous run.
    func testMissingFileIsClean() {
        XCTAssertNil(RuntimeStateMarker.read())
    }

    func testNonceKeepsLastLineReadable() throws {
        // The activity can carry a detail string; make sure it survives the round trip.
        RuntimeStateMarker.note("uploading 12/340")
        XCTAssertEqual(RuntimeStateMarker.read()?.activity, "uploading 12/340")
    }
}
