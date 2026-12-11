import XCTest
@testable import ImmiCloud

/// The dashboard progress bar is a share of the assets that can still reach the server.
/// Blocked duplicates and ignored assets stay in the ledger forever, so counting them in
/// the denominator left a fully synced library stuck in the low 80s.
final class LedgerStatsTests: XCTestCase {

    func testBlockedDuplicatesDoNotHoldTheBarBelowFull() {
        var stats = LedgerStats()
        stats.totalAssets = 34_534
        stats.uploadedCount = 28_811
        stats.blockedCount = 5_723

        XCTAssertEqual(stats.uploadableCount, 28_811)
        XCTAssertEqual(stats.uploadedPercentage, 100, accuracy: 0.0001)
    }

    func testIgnoredAssetsAreAlsoExcluded() {
        var stats = LedgerStats()
        stats.totalAssets = 100
        stats.uploadedCount = 40
        stats.ignoredCount = 60

        XCTAssertEqual(stats.uploadableCount, 40)
        XCTAssertEqual(stats.uploadedPercentage, 100, accuracy: 0.0001)
    }

    func testPendingAndFailedStillCount() {
        var stats = LedgerStats()
        stats.totalAssets = 100
        stats.uploadedCount = 50
        stats.pendingCount = 20
        stats.failedCount = 30

        XCTAssertEqual(stats.uploadableCount, 100)
        XCTAssertEqual(stats.uploadedPercentage, 50, accuracy: 0.0001)
    }

    func testEmptyLedgerReportsZeroRatherThanDividingByZero() {
        XCTAssertEqual(LedgerStats().uploadedPercentage, 0, accuracy: 0.0001)

        var allExcluded = LedgerStats()
        allExcluded.totalAssets = 10
        allExcluded.blockedCount = 10
        XCTAssertEqual(allExcluded.uploadableCount, 0)
        XCTAssertEqual(allExcluded.uploadedPercentage, 0, accuracy: 0.0001)
    }

    func testPercentageNeverExceedsOneHundred() {
        var stats = LedgerStats()
        stats.totalAssets = 10
        stats.uploadedCount = 12
        stats.blockedCount = 16

        XCTAssertEqual(stats.uploadableCount, 0)
        XCTAssertEqual(stats.uploadedPercentage, 0, accuracy: 0.0001)
    }
}
