import Foundation

/// Error text in the *app's* language.
///
/// `localizedDescription` is formatted by the system locale, not by the in-app language: on a
/// Chinese macOS, selecting English still produced `Update check failed: 请求超时。` This type maps
/// the errors the app actually surfaces — URL loading, file system, Photos, update checks — onto
/// translatable keys, and only falls back to the system string when nothing matches.
enum ErrorText {

    static func describe(_ error: Error) -> String {
        if let key = key(for: error) { return T(key) }

        // A `LocalizedError` we wrote ourselves already carries a sensible description; run it
        // through `T` so it matches the interface language when we have a translation for it.
        if let localized = (error as? LocalizedError)?.errorDescription, !localized.isEmpty {
            return T(localized)
        }

        return (error as NSError).localizedDescription
    }

    /// The key handed to `T()` for errors we know how to describe.
    private static func key(for error: Error) -> String? {
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet: return "There is no internet connection"
            case .timedOut: return "The request timed out"
            case .cannotFindHost: return "The server could not be found"
            case .cannotConnectToHost: return "Could not connect to the server"
            case .networkConnectionLost: return "The network connection was lost"
            case .secureConnectionFailed: return "The secure connection failed"
            case .serverCertificateUntrusted, .serverCertificateHasBadDate,
                 .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid:
                return "The server's certificate is not trusted"
            case .userAuthenticationRequired: return "The server rejected the credentials"
            case .badServerResponse: return "The server returned an unexpected response"
            case .cancelled: return "Cancelled"
            default: return nil
            }
        }

        let nsError = error as NSError
        switch (nsError.domain, nsError.code) {
        case (NSCocoaErrorDomain, NSFileWriteOutOfSpaceError):
            return "There is not enough disk space"
        case (NSCocoaErrorDomain, NSFileWriteNoPermissionError),
             (NSCocoaErrorDomain, NSFileReadNoPermissionError):
            return "Permission denied"
        case (NSCocoaErrorDomain, NSFileNoSuchFileError),
             (NSCocoaErrorDomain, NSFileReadNoSuchFileError):
            return "The file does not exist"
        case (NSPOSIXErrorDomain, Int(ENOSPC)):
            return "There is not enough disk space"
        case (NSPOSIXErrorDomain, Int(EACCES)), (NSPOSIXErrorDomain, Int(EPERM)):
            return "Permission denied"
        case (NSPOSIXErrorDomain, Int(ENOENT)):
            return "The file does not exist"
        default:
            return nil
        }
    }
}
