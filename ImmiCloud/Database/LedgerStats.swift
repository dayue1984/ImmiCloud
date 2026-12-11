import Foundation

struct LedgerStats {
    var totalAssets: Int = 0
    var uploadedCount: Int = 0
    var blockedCount: Int = 0
    var failedCount: Int = 0
    var pendingCount: Int = 0
    var ignoredCount: Int = 0

    /// Assets that are actually expected to reach the server.
    ///
    /// `blocked` rows are library duplicates that were never going to upload (the same
    /// content is already on the server under a different asset id), and `ignored` rows
    /// are excluded by the user. Both sit in the ledger forever, so counting them in the
    /// denominator pinned the dashboard at ~83% even after every uploadable asset had
    /// landed — a finished library never reads 100%.
    var uploadableCount: Int {
        max(totalAssets - blockedCount - ignoredCount, 0)
    }

    var uploadedPercentage: Double {
        guard uploadableCount > 0 else { return 0 }
        let ratio = Double(uploadedCount) / Double(uploadableCount) * 100
        return min(max(ratio, 0), 100)
    }
}
