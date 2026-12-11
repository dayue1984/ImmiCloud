import Foundation

/// Leaves a breadcrumb of what the process is doing, so an exit that never reached
/// `applicationWillTerminate` can be recognised at the next launch.
///
/// Motivation: a silent death (a Swift trap, a fatal signal, a hang the user force-quits,
/// an OS kill) leaves no `.ips` in some cases — the app simply disappears. The ledger's
/// unsigned sync session says *that* a run was interrupted, but not *what* the process was
/// doing. This file does: `activity=syncing`, `activity=idle`, `activity=uploading 12/340`.
///
/// The file is ~150 bytes, rewritten atomically, and deleted on a clean quit. A file that is
/// still there at launch means the previous process never finished shutting down.
enum RuntimeStateMarker {
    /// Overridable so tests do not touch the real data directory.
    static var fileURL: URL = AppPaths.file("runtime-state.txt")

    /// Set by the sync worker. The marker describes the app's own run; a worker rewriting it
    /// would make the next launch report a crash that never happened.
    nonisolated(unsafe) static var isWorkerProcess = false

    private static let lock = NSLock()
    private static var startedAt = Date()

    /// Written at launch. Reports — and keeps a copy of — the previous run if it never exited.
    @MainActor
    static func begin() {
        guard !isWorkerProcess else { return }
        let previous = read()
        startedAt = Date()
        note("idle")

        if let previous {
            let note = "Previous run ended without a clean exit — last activity: \(previous.activity), started \(previous.startedAt.formatted(date: .abbreviated, time: .standard))"
            AppLogger.shared.warning(note, category: "App")
            // Keep the breadcrumb around for inspection; the next clean quit removes it.
            let archive = AppPaths.file("runtime-state-last-unclean.txt")
            try? previous.raw.write(to: archive, atomically: true, encoding: .utf8)
        }
    }

    /// Rewrites the marker with the current activity. Cheap enough to call per batch.
    static func note(_ activity: String) {
        guard !isWorkerProcess else { return }
        lock.lock()
        let started = startedAt
        lock.unlock()

        let body = """
        pid=\(ProcessInfo.processInfo.processIdentifier)
        version=\(AppVersion.marketing)
        started=\(ISO8601DateFormatter().string(from: started))
        updated=\(ISO8601DateFormatter().string(from: Date()))
        activity=\(activity)
        """
        try? body.write(to: fileURL, atomically: true, encoding: .utf8)
    }

    /// Called from `applicationWillTerminate` — the only path that counts as deliberate.
    static func markCleanExit() {
        try? FileManager.default.removeItem(at: fileURL)
    }

    /// Records an uncaught Objective-C exception, which does not always reach ReportCrash.
    static func recordException(name: String, reason: String?, symbols: [String]) {
        let body = """
        uncaught=\(name)
        reason=\(reason ?? "")
        time=\(ISO8601DateFormatter().string(from: Date()))
        version=\(AppVersion.marketing)

        \(symbols.prefix(40).joined(separator: "\n"))
        """
        let url = AppPaths.file("crash-\(Int(Date().timeIntervalSince1970)).txt")
        try? body.write(to: url, atomically: true, encoding: .utf8)
        note("crashed (\(name))")
    }

    struct PreviousRun {
        let activity: String
        let startedAt: Date
        let raw: String
    }
    // MARK: - Fatal signals

    private static var signalFD: Int32 = -1
    private static var signalNote: UnsafeMutablePointer<CChar>?

    /// A Swift trap (`fatalError`, a continuation resumed twice) or a hard fault kills the
    /// process before any Swift code can run. The handler below is deliberately dumb: it
    /// writes one prepared line to a pre-opened descriptor — no allocation, no locks, no
    /// logging — then restores the default disposition and re-raises, so the system still
    /// records its own report when it can.
    static func installSignalHandlers() {
        let path = AppPaths.file("crash-signals.txt").path
        signalFD = open(path, O_WRONLY | O_CREAT | O_APPEND, 0o644)
        guard signalFD >= 0 else { return }
        signalNote = strdup("fatal signal\n")

        for sig in [SIGABRT, SIGILL, SIGSEGV, SIGFPE, SIGBUS, SIGTRAP] {
            signal(sig) { received in
                if let note = RuntimeStateMarker.signalNote {
                    _ = write(RuntimeStateMarker.signalFD, note, strlen(note))
                }
                signal(received, SIG_DFL)
                raise(received)
            }
        }
    }

    static func read() -> PreviousRun? {
        guard let raw = try? String(contentsOf: fileURL, encoding: .utf8) else { return nil }
        var activity = "unknown"
        var started = Date.distantPast
        let iso = ISO8601DateFormatter()
        for line in raw.split(separator: "\n") {
            if line.hasPrefix("activity=") {
                activity = String(line.dropFirst("activity=".count))
            } else if line.hasPrefix("started="), let date = iso.date(from: String(line.dropFirst("started=".count))) {
                started = date
            }
        }
        return PreviousRun(activity: activity, startedAt: started, raw: raw)
    }
}
