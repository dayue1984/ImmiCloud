import Foundation

/// Messages exchanged between the sync worker child process and the app.
///
/// One JSON object per line. The worker writes to stdout (the app holds the reading end of
/// the pipe), so anything else printed in the worker would corrupt the stream — the worker
/// therefore never uses `print` and routes its whole logger through `log` messages instead.
struct WorkerMessage: Codable {
    enum Kind: String, Codable {
        case ready
        case progress
        case log
        case finished
        case failed
    }

    var kind: Kind

    // progress / finished
    var phase: String?
    var totalAssets: Int?
    var processedAssets: Int?
    var uploadedAssets: Int?
    var skippedAssets: Int?
    var failedAssets: Int?
    var currentAssetName: String?
    var photosAccessBlocked: Bool?
    var photosAuthorization: Int?

    // log
    var level: String?
    var category: String?
    var message: String?
    var timestamp: Date?

    /// Worker-side `SyncProgress` → wire format.
    static func progress(_ progress: SyncProgress, kind: Kind = .progress) -> WorkerMessage {
        WorkerMessage(
            kind: kind,
            phase: progress.phase.rawValue,
            totalAssets: progress.totalAssets,
            processedAssets: progress.processedAssets,
            uploadedAssets: progress.uploadedAssets,
            skippedAssets: progress.skippedAssets,
            failedAssets: progress.failedAssets,
            currentAssetName: progress.currentAssetName
        )
    }

    /// Wire format → worker-side `SyncProgress` (fields absent on progress messages keep
    /// the app's defaults).
    var syncProgress: SyncProgress {
        var progress = SyncProgress()
        if let phase, let parsed = SyncPhase(rawValue: phase) {
            progress.phase = parsed
        }
        progress.totalAssets = totalAssets ?? 0
        progress.processedAssets = processedAssets ?? 0
        progress.uploadedAssets = uploadedAssets ?? 0
        progress.skippedAssets = skippedAssets ?? 0
        progress.failedAssets = failedAssets ?? 0
        progress.currentAssetName = currentAssetName
        return progress
    }
}

enum WorkerProtocol {
    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}

/// Thread-safe line writer used by the worker. Progress messages are coalesced: the engine
/// touches `syncProgress` once per asset, and 28,000 separate writes (each waking the app's
/// main actor) cost more than the scan itself.
final class WorkerEmitter: @unchecked Sendable {
    private let handle = FileHandle.standardOutput
    private let lock = NSLock()
    private var lastProgressAt = Date.distantPast
    private var lastSent: WorkerMessage?
    private var lastSignature = ""
    private var closed = false

    private func write(_ message: WorkerMessage) {
        guard let data = try? WorkerProtocol.encoder.encode(message) else { return }
        var line = data
        line.append(0x0A)
        try? handle.write(contentsOf: line)
    }

    func send(_ message: WorkerMessage) {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }
        write(message)
    }

    /// At most ~4 progress messages per second, and a phase change always goes out.
    func progress(_ progress: SyncProgress, force: Bool = false) {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }

        let now = Date()
        let phaseChanged = lastSent?.phase != progress.phase.rawValue
        // The engine touches progress several times per phase (and finishSync rewrites it);
        // identical payloads are not worth waking the app's main actor for.
        let signature = "\(progress.phase.rawValue)|\(progress.totalAssets)|\(progress.processedAssets)|" +
            "\(progress.uploadedAssets)|\(progress.skippedAssets)|\(progress.failedAssets)|" +
            "\(progress.currentAssetName ?? "")"
        let unchanged = signature == lastSignature
        guard force || phaseChanged || !unchanged || now.timeIntervalSince(lastProgressAt) >= 1.0 else { return }

        lastProgressAt = now
        lastSignature = signature
        let message = WorkerMessage.progress(progress)
        lastSent = message
        write(message)
    }

    func log(_ event: LogEvent) {
        guard event.level != .debug else { return }
        send(WorkerMessage(
            kind: .log,
            level: event.level.rawValue,
            category: event.category,
            message: event.message,
            timestamp: event.timestamp
        ))
    }

    func finished(_ progress: SyncProgress, photosAccessBlocked: Bool) {
        var message = WorkerMessage.progress(progress, kind: .finished)
        message.photosAccessBlocked = photosAccessBlocked
        send(message)
    }

    func failed(_ reason: String) {
        send(WorkerMessage(kind: .failed, message: reason))
    }

    func close() {
        lock.lock()
        closed = true
        lock.unlock()
        try? handle.synchronize()
    }
}
