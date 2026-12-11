import Foundation
import GRDB

struct LedgerRecord: Codable, FetchableRecord, MutablePersistableRecord, Identifiable {
    var id: Int64?
    var localAssetId: String
    var fingerprint: String?
    var creationDate: Date?
    var mediaType: String
    var immichAssetId: String?
    var status: String
    var firstUploadedAt: Date?
    var lastSeenInICloudAt: Date?
    var errorMessage: String?
    var uploadAttemptCount: Int
    /// Checksum Immich reports for the uploaded asset (base64 SHA-1). Stored so the
    /// server-diff view can actually compare instead of assuming every checksum matches.
    var serverChecksum: String? = nil

    static let databaseTableName = "ledger"

    mutating func didInsert(_ inserted: InsertionSuccess) {
        id = inserted.rowID
    }
}
