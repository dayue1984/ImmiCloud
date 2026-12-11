import AppKit
import Foundation
import Photos

/// Runs one sync in an isolated process and then exits.
///
/// Why a separate process: a full sync enumerates ~29,000 `PHAsset`s, exports image/video
/// data and holds upload buffers. In the app process those allocations raise the malloc
/// high-water mark, and macOS does not hand the pages back, so a machine that syncs hourly
/// sits at 90–130 MB forever. The worker's memory dies with it, and the UI process never
/// touches PhotoKit objects for syncing at all.
///
/// The worker is the same executable (same bundle, same signature) relaunched with
/// `--sync-worker`, so it inherits the app's Photos permission and needs no separate
/// helper bundle, signing identity or XPC plumbing.
enum SyncWorkerMain {
    static func run() -> Never {
        RuntimeStateMarker.isWorkerProcess = true

        let arguments = CommandLine.arguments
        let resuming = arguments.contains("--resume")
        let parentPID = Self.parentPID(from: arguments)
        let emitter = WorkerEmitter()

        Self.installParentWatchdog(parentPID: parentPID)

        Task<Void, Never> { @MainActor in
            // Nothing else may write stdout: it carries the message stream. And the app owns
            // the log file — the worker forwards its events instead of writing them twice.
            AppLogger.shared.fileWritingEnabled = false
            AppLogger.shared.onNewEvent = { event in
                emitter.log(event)
            }

            let host = WorkerHost(emitter: emitter)
            emitter.send(WorkerMessage(kind: .ready))

            guard host.hasValidCredentials else {
                AppLogger.shared.error("Worker: server credentials are not configured", category: "Sync")
                emitter.failed("Server credentials are not configured")
                emitter.close()
                exit(2)
            }

            let engine = SyncEngine(host: host)
            await engine.startSync(resuming: resuming)

            // The session row and the final ledger stats are written by background tasks;
            // the app would otherwise see a sync that never finished.
            await engine.waitForPendingWrites()

            let progress = host.syncProgress
            emitter.finished(progress, photosAccessBlocked: host.photosAccessBlocked)
            AppLogger.shared.flush()
            emitter.close()

            let failed = progress.phase == .failed
            exit(failed ? 1 : 0)
        }

        dispatchMain()
    }

    private static func parentPID(from arguments: [String]) -> pid_t {
        guard let index = arguments.firstIndex(of: "--parent-pid"),
              index + 1 < arguments.count,
              let pid = pid_t(arguments[index + 1]) else {
            return getppid()
        }
        return pid
    }

    /// A worker outliving its app would sit on the ledger and could upload without anyone
    /// watching. Exit as soon as the parent is gone.
    private static func installParentWatchdog(parentPID: pid_t) {
        guard parentPID > 1 else { return }
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + 2, repeating: 2)
        timer.setEventHandler {
            if kill(parentPID, 0) != 0 {
                exit(0)
            }
        }
        timer.resume()
        watchdog = timer
    }

    nonisolated(unsafe) private static var watchdog: DispatchSourceTimer?
}

/// The worker's stand-in for `AppState`: config, credentials, progress, nothing UI.
@MainActor
final class WorkerHost: SyncHost {
    let config: AppConfig
    let serverURL: String
    let apiKey: String

    var isSyncing = false
    var syncRunID = UUID()
    var syncProgress = SyncProgress() {
        didSet {
            if syncProgress.phase == .failed || syncProgress.phase == .complete {
                emitter.progress(syncProgress, force: true)
            } else {
                emitter.progress(syncProgress)
            }
        }
    }
    var photosAuthorization: PHAuthorizationStatus = .notDetermined
    var photosAccessBlocked = false

    var hasValidCredentials: Bool {
        !serverURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// The menu bar belongs to the UI process.
    var menuBarController: MenuBarController? { nil }

    private let emitter: WorkerEmitter

    init(emitter: WorkerEmitter) {
        self.emitter = emitter
        self.config = AppConfig.load()

        let stored = CredentialStore.shared.load()
        let storedURL = stored?.serverURL ?? ""
        self.serverURL = storedURL.isEmpty ? config.serverURL : storedURL
        self.apiKey = stored?.apiKey ?? ""
        self.photosAuthorization = PhotoLibraryService.shared.currentAuthorizationStatus()
    }

    func refreshLedgerStats() async {
        // Nothing reads the stats inside the worker; the app refreshes them itself when the
        // worker reports that it finished.
    }
}
