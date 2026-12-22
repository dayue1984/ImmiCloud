import Foundation

/// Whether a bulk delete on the Immich server is small enough to be a plausible cleanup rather than
/// an accident.
///
/// "Orphaned" means "on the server, not in this ledger". After a ledger reset — or an import of a
/// ledger from another Mac, which the README suggests for shared libraries — that is *every* asset
/// on the server, and a server-side delete cannot be undone.
enum OrphanDeletionPolicy {
    /// Up to this share of the server-side library may be deleted in one go…
    static let maximumFraction = 0.05
    /// …but always allow at least this many, or a small library could never be cleaned up.
    static let minimumAllowance = 25

    static func allowance(serverAssetCount: Int) -> Int {
        max(minimumAllowance, Int(Double(max(0, serverAssetCount)) * maximumFraction))
    }

    /// `nil` when the delete may go ahead.
    static func refusal(count: Int, serverAssetCount: Int) -> String? {
        guard count > 0 else { return nil }
        let limit = allowance(serverAssetCount: serverAssetCount)
        guard count > limit else { return nil }
        return String(
            format: T("Refusing to delete %d of %d server assets at once (limit %d). Narrow the selection or delete them in Immich itself."),
            count, serverAssetCount, limit
        )
    }
}
