import Foundation
import Photos

/// Everything `SyncEngine` needs from its surroundings.
///
/// The engine used to take `AppState` directly, which tied a 700-line sync loop to the
/// UI object — so a sync could only ever run inside the window's process. `AppState`
/// conforms here (nothing to implement: it already has all of these), and the sync
/// worker process supplies its own lightweight implementation, which is what makes it
/// possible to run the whole scan/upload pipeline outside the UI process.
@MainActor
protocol SyncHost: AnyObject {
    var config: AppConfig { get }
    var isSyncing: Bool { get set }
    var syncRunID: UUID { get set }
    var syncProgress: SyncProgress { get set }
    var photosAuthorization: PHAuthorizationStatus { get set }
    var photosAccessBlocked: Bool { get set }
    var serverURL: String { get }
    var apiKey: String { get }
    var hasValidCredentials: Bool { get }
    /// Present only in the UI process; the engine uses it to animate the menu bar icon.
    var menuBarController: MenuBarController? { get }
    func refreshLedgerStats() async
}
