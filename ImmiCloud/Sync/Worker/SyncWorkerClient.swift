import Foundation

/// Parent side of the sync worker: spawns `ImmiCloud --sync-worker`, streams its messages
/// and reports the outcome back to the app.
@MainActor
enum SyncWorkerClient {
    struct Result {
        var progress: SyncProgress
        var photosAccessBlocked: Bool
    }

    enum Outcome {
        case finished(Result)
        case failed(String)
    }

    private static var running: [Process] = []

    /// Terminates any worker still running. Called when a sync is cancelled and on quit —
    /// a worker that survived the app would keep uploading.
    static func terminateAll() {
        let processes = running
        running.removeAll()
        for process in processes where process.isRunning {
            process.terminate()
        }
        // SIGTERM is enough for this worker, but do not leave a live registry entry behind:
        // wait briefly, then insist.
        for process in processes where process.isRunning {
            let deadline = Date().addingTimeInterval(3)
            while process.isRunning, Date() < deadline {
                usleep(50_000)
            }
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
        }
    }

    static var isRunning: Bool {
        running.contains { $0.isRunning }
    }

    static func run(
        resuming: Bool,
        onProgress: @escaping @MainActor (SyncProgress) -> Void,
        onLog: @escaping @MainActor (LogEvent) -> Void
    ) async -> Outcome {
        guard let executable = Bundle.main.executableURL else {
            return .failed("App bundle has no executable to relaunch")
        }

        let process = Process()
        process.executableURL = executable
        process.arguments = ["--sync-worker", "--parent-pid", String(ProcessInfo.processInfo.processIdentifier)]
            + (resuming ? ["--resume"] : [])

        let output = Pipe()
        let errors = Pipe()
        process.standardOutput = output
        process.standardError = errors

        do {
            try process.run()
        } catch {
            return .failed("Could not launch sync worker: \(ErrorText.describe(error))")
        }

        running.append(process)

        // Drain stderr for the whole run. Nothing used to read it until the child had exited, so a
        // chatty child (Foundation/PhotoKit NSLog output, a runtime warning cascade) could fill the
        // 64 KB pipe and block in write(2) — the app then waited for ever on a sync that could
        // never finish.
        let errorCollector = StderrCollector(handle: errors.fileHandleForReading)
        errorCollector.start()

        var result: Result?
        var failure: String?

        for await message in messages(from: output.fileHandleForReading) {
            switch message.kind {
            case .ready:
                break
            case .progress:
                onProgress(message.syncProgress)
            case .log:
                if let text = message.message {
                    let level = message.level.flatMap(LogEvent.LogLevel.init(rawValue:)) ?? .info
                    onLog(LogEvent(
                        timestamp: message.timestamp ?? Date(),
                        level: level,
                        message: text,
                        category: message.category ?? "Worker"
                    ))
                }
            case .finished:
                result = Result(
                    progress: message.syncProgress,
                    photosAccessBlocked: message.photosAccessBlocked ?? false
                )
            case .failed:
                failure = message.message ?? "Sync worker failed"
            }
        }

        await waitForExit(process)
        running.removeAll { $0 === process }

        let stderrText = errorCollector.stop()
        if let failure {
            return .failed(failure)
        }
        if let result {
            return .finished(result)
        }

        let code = process.terminationStatus
        let detail = stderrText.isEmpty ? "" : ": \(stderrText.suffix(400))"
        return .failed("Sync worker exited without a result (status \(code))\(detail)")
    }

    // MARK: - Pipe reading

    /// Reads newline-delimited JSON off the child's stdout. `FileHandle.read` blocks, so the
    /// loop runs off the main actor and yields into an `AsyncStream`.
    private static func messages(from handle: FileHandle) -> AsyncStream<WorkerMessage> {
        let decoder = WorkerProtocol.decoder
        return AsyncStream { continuation in
            DispatchQueue.global(qos: .utility).async {
                var buffer = Data()
                while true {
                    let chunk: Data?
                    do {
                        chunk = try handle.read(upToCount: 8192)
                    } catch {
                        break
                    }
                    guard let chunk, !chunk.isEmpty else { break }
                    buffer.append(chunk)

                    while let newline = buffer.firstIndex(of: 0x0A) {
                        let line = buffer[buffer.startIndex..<newline]
                        buffer.removeSubrange(buffer.startIndex...newline)
                        guard !line.isEmpty else { continue }
                        if let message = try? decoder.decode(WorkerMessage.self, from: Data(line)) {
                            continuation.yield(message)
                        }
                    }
                }
                continuation.finish()
            }
        }
    }

    private static func waitForExit(_ process: Process) async {
        if !process.isRunning { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            // Set the handler before the final isRunning check: a child that exits between the
            // two used to leave the continuation suspended for ever.
            process.terminationHandler = { _ in
                continuation.resume()
            }
            if !process.isRunning {
                process.terminationHandler = nil
                continuation.resume()
            }
        }
    }

}

/// Drains a child's stderr on a background queue, keeping a short tail for error reporting.
///
/// A pipe nobody reads fills at ~64 KB and then blocks the writer; for a long-lived sync worker
/// that is a deadlock, not a log problem.
private final class StderrCollector: @unchecked Sendable {
    private let handle: FileHandle
    private let tail = NSMutableData()
    private let lock = NSLock()
    private var stopped = false
    private let limit = 8_192

    init(handle: FileHandle) {
        self.handle = handle
    }

    func start() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            while true {
                let chunk = (try? self.handle.read(upToCount: 4_096)) ?? nil
                guard let chunk, !chunk.isEmpty else { break }
                self.append(chunk)
            }
        }
    }

    private func append(_ chunk: Data) {
        lock.lock()
        tail.append(chunk)
        if tail.length > limit {
            tail.replaceBytes(in: NSRange(location: 0, length: tail.length - limit), withBytes: nil, length: 0)
        }
        lock.unlock()
    }

    /// Stops accepting new bytes and returns the tail as text.
    func stop() -> String {
        lock.lock()
        stopped = true
        let data = Data(referencing: tail)
        lock.unlock()
        return String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }
}
