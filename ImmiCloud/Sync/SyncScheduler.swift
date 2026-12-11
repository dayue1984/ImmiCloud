import Foundation
import AppKit

@Observable
@MainActor
final class SyncScheduler {
    private weak var appState: AppState?
    private var timer: Timer?
    private var wakeObserver: NSObjectProtocol?

    /// The root view's `.task` runs again every time the window reappears, and each run used
    /// to start a second scheduler: another wake observer, another repeating timer, and — via
    /// the 5 s launch sync below — another full library scan. Both are now one-shot per process.
    private static var didRunLaunchSync = false

    /// `AppState.init` starts the scheduler and the root view's `.task` calls `start()` again
    /// as soon as a window appears; without this the log shows two "Scheduler started" lines.
    private var isStarted = false

    private(set) var nextSyncDate: Date?
    private(set) var isPaused: Bool = false

    var timeUntilNextSync: TimeInterval? {
        guard let next = nextSyncDate else { return nil }
        let interval = next.timeIntervalSinceNow
        return interval > 0 ? interval : nil
    }

    init(appState: AppState) {
        self.appState = appState
    }

    nonisolated deinit {
        // Note: timer and wakeObserver cleanup happens in stop()
        // deinit shouldn't access MainActor-isolated state
    }

    // MARK: - Lifecycle

    func start() {
        guard let appState, appState.config.autoSyncEnabled else { return }
        guard !isStarted else { return }
        isStarted = true

        // Observe system wake. Only once: a second registration would outlive the scheduler
        // that created it and keep firing after that instance is gone.
        if wakeObserver == nil {
            wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    AppLogger.shared.info("System woke — scheduling sync in 5s", category: "Scheduler")
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                    await self.triggerSync()
                }
            }
        }

        // Schedule recurring timer
        scheduleNextTimer()

        // Auto-sync on launch (with 5s delay for startup). Once per process: re-running the
        // root view must not queue another full scan.
        if !Self.didRunLaunchSync {
            Self.didRunLaunchSync = true
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                await self?.triggerSync()
            }
        }

        AppLogger.shared.info("Scheduler started (interval: \(appState.config.syncIntervalMinutes)min)", category: "Scheduler")
    }

    func stop() {
        isStarted = false
        timer?.invalidate()
        timer = nil
        nextSyncDate = nil
        if let observer = wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            wakeObserver = nil
        }
        AppLogger.shared.info("Scheduler stopped", category: "Scheduler")
    }

    func restart() {
        stop()
        start()
    }

    func pause() {
        isPaused = true
        timer?.invalidate()
        timer = nil
        nextSyncDate = nil
        AppLogger.shared.info("Scheduler paused", category: "Scheduler")
    }

    func resume() {
        isPaused = false
        scheduleNextTimer()
        AppLogger.shared.info("Scheduler resumed", category: "Scheduler")
    }

    // MARK: - Private

    private func scheduleNextTimer() {
        guard let appState, !isPaused else { return }

        timer?.invalidate()
        let interval = TimeInterval(appState.config.syncIntervalMinutes * 60)
        nextSyncDate = Date().addingTimeInterval(interval)

        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.triggerSync()
            }
        }
    }

    private func triggerSync() async {
        guard let appState else { return }
        guard !isPaused else { return }
        guard appState.config.autoSyncEnabled else { return }
        guard !appState.isSyncing else {
            AppLogger.shared.info("Skipping scheduled sync — already syncing", category: "Scheduler")
            return
        }
        guard appState.hasValidCredentials else {
            AppLogger.shared.warning("Skipping scheduled sync — no valid credentials", category: "Scheduler")
            return
        }

        AppLogger.shared.info("Triggering scheduled sync", category: "Scheduler")
        await appState.runSync()

        // Reschedule after sync completes
        scheduleNextTimer()
    }
}
