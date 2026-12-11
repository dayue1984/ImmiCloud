import XCTest
@testable import ImmiCloud

/// Version comparison decides whether the app offers an update at all, so the cases that bite
/// are the ones where string comparison and numeric comparison disagree.
final class UpdateVersionTests: XCTestCase {

    func testNewerPatch() {
        XCTAssertTrue(UpdateService.isNewer("1.0.7", than: "1.0.6"))
        XCTAssertFalse(UpdateService.isNewer("1.0.6", than: "1.0.7"))
        XCTAssertFalse(UpdateService.isNewer("1.0.6", than: "1.0.6"))
    }

    func testTwoDigitComponent() {
        // The classic: "1.0.10" < "1.0.9" as strings.
        XCTAssertTrue(UpdateService.isNewer("1.0.10", than: "1.0.9"))
        XCTAssertFalse(UpdateService.isNewer("1.0.9", than: "1.0.10"))
    }

    func testDifferentLengths() {
        XCTAssertTrue(UpdateService.isNewer("1.1", than: "1.0.9"))
        XCTAssertTrue(UpdateService.isNewer("2", than: "1.9.9"))
        XCTAssertFalse(UpdateService.isNewer("1.0", than: "1.0.0"))
    }

    func testTagPrefixAndSuffixAreIgnored() {
        XCTAssertTrue(UpdateService.isNewer("v1.2.0", than: "1.0.6"))
        XCTAssertTrue(UpdateService.isNewer("1.2.0-beta1", than: "1.0.6"))
    }

    func testGarbageIsNeverNewer() {
        XCTAssertFalse(UpdateService.isNewer("", than: "1.0.6"))
        XCTAssertFalse(UpdateService.isNewer("latest", than: "1.0.6"))
    }

    func testReleaseIdentityIsStablePerTag() {
        let release = UpdateService.Release(
            version: "1.0.7",
            tagName: "v1.0.7",
            notes: "",
            assetURL: URL(string: "https://example.com/ImmiCloud-1.0.7.zip")!,
            assetSize: 1,
            pageURL: URL(string: "https://example.com")!
        )
        XCTAssertEqual(release.id, "v1.0.7")
        XCTAssertEqual(release, release)
    }
}
