import AppKit

/// Single-instance enforcement that runs *before* the app touches its database.
///
/// The check in `AppDelegate.applicationDidFinishLaunching` happens after SwiftUI has
/// already built `AppState`, and `AppState.init` writes to the ledger
/// (`closeOrphanedSyncSessions`). A second copy therefore closed the *running* copy's
/// open sync session and marked it failed, and could start a snapshot of a database in
/// active use. Yielding to the running copy here — before any file is opened — keeps a
/// stray launch from touching state that belongs to someone else.
enum InstanceGuard {
    /// True when another copy of ImmiCloud is running and this process should exit.
    /// Under XCTest the host app shares the bundle identifier with the installed copy,
    /// so the check is skipped there.
    static func standsAsideForRunningCopy() -> Bool {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil,
              NSClassFromString("XCTestCase") == nil,
              let bundleID = Bundle.main.bundleIdentifier else { return false }

        let selfPID = ProcessInfo.processInfo.processIdentifier
        guard let other = NSRunningApplication
            .runningApplications(withBundleIdentifier: bundleID)
            .first(where: { $0.processIdentifier != selfPID }) else { return false }

        NSLog("ImmiCloud: already running (pid %d) — this launch steps aside", other.processIdentifier)
        other.activate(options: [.activateAllWindows])
        return true
    }
}
