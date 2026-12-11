import XCTest
@testable import ImmiCloud

/// The suite changes settings and `AppConfig` persists on every change, so a test run used to
/// overwrite the installed app's config.json. This keeps that from coming back quietly.
final class AppPathsIsolationTests: XCTestCase {

    func testTestsDoNotWriteToTheRealDataDirectory() {
        let real = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ImmiCloud", isDirectory: true)
            .standardizedFileURL

        let used = AppPaths.dataDirectory.standardizedFileURL
        XCTAssertNotEqual(used, real, "tests must not touch ~/Library/Application Support/ImmiCloud")
        XCTAssertTrue(used.path.contains("ImmiCloudTests-"), "unexpected data directory: \(used.path)")
    }

    func testConfigWritesUnderTestsLandInTheTemporaryDirectory() {
        let original = AppConfig.load()
        var config = original
        config.syncIntervalMinutes = 137
        config.saveNow()

        let written = AppConfig.configURL.standardizedFileURL
        XCTAssertTrue(written.path.contains("ImmiCloudTests-"), "config.json written to \(written.path)")

        // Leave the fixture as it was found.
        config.syncIntervalMinutes = original.syncIntervalMinutes
        config.saveNow()
    }
}
