import Foundation

enum AppError: LocalizedError {
    case photoLibraryAccessDenied
    case photoLibraryAccessRestricted
    case immichConnectionFailed(String)
    case immichUploadFailed(String)
    case ledgerDatabaseError(String)
    case keychainError(String)
    case migrationExportFailed(String)
    case migrationImportFailed(String)
    case invalidBackupFile
    case fingerprintFailed(String)
    case albumSyncFailed(String)
    case reconciliationFailed(String)
    case conflictResolutionFailed(String)
    case snapshotRestoreFailed(String)
    case uploadStalled(String)
    case materializationTimeout(String)
    case assetDataUnavailable(String)
    case uploadTimedOut(String)

    var errorDescription: String? {
        switch self {
        case .photoLibraryAccessDenied:
            return T("Photos library access denied. Please grant access in System Settings.")
        case .photoLibraryAccessRestricted:
            return T("Photos library access is restricted.")
        case .immichConnectionFailed(let detail):
            return T("Failed to connect to Immich server:") + " \(detail)"
        case .immichUploadFailed(let detail):
            return T("Upload to Immich failed:") + " \(detail)"
        case .ledgerDatabaseError(let detail):
            return T("Ledger database error:") + " \(detail)"
        case .keychainError(let detail):
            return T("Keychain error:") + " \(detail)"
        case .migrationExportFailed(let detail):
            return T("Export failed:") + " \(detail)"
        case .migrationImportFailed(let detail):
            return T("Import failed:") + " \(detail)"
        case .invalidBackupFile:
            return T("The selected backup file is invalid or corrupted.")
        case .fingerprintFailed(let detail):
            return T("Asset fingerprinting failed:") + " \(detail)"
        case .albumSyncFailed(let detail):
            return T("Album sync failed:") + " \(detail)"
        case .reconciliationFailed(let detail):
            return T("Server reconciliation failed:") + " \(detail)"
        case .conflictResolutionFailed(let detail):
            return T("Conflict resolution failed:") + " \(detail)"
        case .snapshotRestoreFailed(let detail):
            return T("Snapshot restore failed:") + " \(detail)"
        case .uploadStalled(let detail):
            return T("Upload stalled:") + " \(detail)"
        case .materializationTimeout(let detail):
            return T("Asset download timed out:") + " \(detail)"
        case .assetDataUnavailable(let detail):
            return T("Photos could not provide this asset:") + " \(detail)"
        case .uploadTimedOut(let detail):
            return T("Upload timed out:") + " \(detail)"
        }
    }
}
