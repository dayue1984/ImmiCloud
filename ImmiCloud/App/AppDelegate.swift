import AppKit
import UserNotifications

final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Single instance: focus the copy that is already running, then bow out.
        // Skipped under XCTest, where the host app shares the bundle id with the
        // copy in /Applications.
        if !Self.isRunningTests, let other = Self.runningInstanceExcludingSelf() {
            AppLogger.shared.info("ImmiCloud is already running (pid \(other.processIdentifier)) — activating it", category: "App")
            other.activate(options: [.activateAllWindows])
            // The ledger belongs to the copy that is already running. Returning .terminateNow
            // keeps this second process from opening the same SQLite file and running a WAL
            // checkpoint against a database it does not own — which is exactly what happens
            // when the app is launched again while it is still syncing.
            terminateAfterCheckpoint = true
            NSApp.terminate(nil)
            return
        }

        // Breadcrumb + crash capture: a process that dies without reaching
        // applicationWillTerminate leaves its last activity in the data folder, so the
        // next launch can say what it was doing instead of guessing. Skipped under XCTest,
        // where the host app is launched and killed once per test class.
        if !Self.isRunningTests {
            RuntimeStateMarker.begin()
            RuntimeStateMarker.installSignalHandlers()
            NSSetUncaughtExceptionHandler { exception in
                RuntimeStateMarker.recordException(
                    name: exception.name.rawValue,
                    reason: exception.reason,
                    symbols: exception.callStackSymbols
                )
            }
        }

        // Re-apply the saved theme once NSApplication is fully up.
        MainActor.assumeIsolated { AppearanceManager.shared.apply() }


        // Setup notification center
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.requestAuthorization(options: [.alert, .sound, .badge]) { granted, error in
            if let error {
                AppLogger.shared.error("Notification permission error: \(error.localizedDescription)", category: "App")
            } else if granted {
                AppLogger.shared.info("Notification permission granted", category: "App")
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        // A worker must never outlive the app: it would keep uploading with no window.
        SyncWorkerClient.terminateAll()
        // Log writes are queued off the main thread; drain them before the process dies so
        // the lines describing the shutdown are actually on disk.
        AppLogger.shared.flush()
        AppConfig.flushPendingSave()
        // Removing the breadcrumb is what tells the next launch this exit was deliberate.
        RuntimeStateMarker.markCleanExit()
    }

    private static var isRunningTests: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || NSClassFromString("XCTestCase") != nil
    }

    private static func runningInstanceExcludingSelf() -> NSRunningApplication? {
        guard let bundleID = Bundle.main.bundleIdentifier else { return nil }
        return NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .first { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
    }

    /// Opening the app again (Finder/Dock) reuses the running window instead of starting a second copy.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { sender.windows.first?.makeKeyAndOrderFront(nil) }
        return true
    }

    private var terminateAfterCheckpoint = false

    /// WAL checkpoint has to finish BEFORE the process dies. The old version kicked off
    /// a `Task` from `applicationWillTerminate`, but the run loop is already tearing down
    /// at that point, so the task usually never ran and the last uploads were left in a
    /// -wal file that cloud-sync tools do not necessarily carry over.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if terminateAfterCheckpoint || Self.isRunningTests {
            return .terminateNow
        }
        terminateAfterCheckpoint = true

        Task { @MainActor in
            let checkpoint = Task {
                try? await LedgerStore.shared.checkpointAndClose()
            }
            let timeout = Task {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
            }
            _ = await withTaskGroup(of: Void.self) { group in
                group.addTask { await checkpoint.value }
                group.addTask { await timeout.value }
                await group.next()
                group.cancelAll()
            }
            AppLogger.shared.flush()
            sender.reply(toApplicationShouldTerminate: true)
        }

        return .terminateLater
    }

    // Show notifications even when app is in foreground
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }

    // MARK: - Notification Helpers

    @MainActor
    static func postSyncCompleteNotification(uploaded: Int, failed: Int, isDryRun: Bool) {
        let content = UNMutableNotificationContent()
        content.title = T(isDryRun ? "Dry Run Complete" : "Sync Complete")
        content.body = String(format: T("%d uploaded, %d failed"), uploaded, failed)
        content.sound = .default

        let request = UNNotificationRequest(
            identifier: "sync-complete-\(UUID().uuidString)",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request)
    }

    @MainActor
    static func postSyncFailedNotification(error: String) {
        let content = UNMutableNotificationContent()
        content.title = T("Sync Failed")
        content.body = error
        content.sound = .defaultCritical

        let request = UNNotificationRequest(
            identifier: "sync-failed-\(UUID().uuidString)",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request)
    }
}
