import Foundation
import AppKit

/// Appends log lines to `<data>/logs/immicloud.log` (2 MB, one rotated generation).
///
/// Everything here runs on one serial queue. `AppLogger` is `@MainActor` and is written to
/// from several tasks; a synchronous `FileHandle.write` per line meant the main thread did
/// disk I/O for every upload message. `flush()` drains the queue on quit so the last lines
/// — the interesting ones — are not lost.
private final class LogFileWriter: @unchecked Sendable {
    private let directory: URL
    private let fileURL: URL
    private let maxBytes: Int
    private var handle: FileHandle?
    private var eventsSinceSizeCheck = 0

    init(directory: URL, fileName: String, maxBytes: Int) {
        self.directory = directory
        self.fileURL = directory.appendingPathComponent(fileName)
        self.maxBytes = maxBytes
    }

    /// Opens (creating if needed) the log file, rotating the previous generation when it is
    /// already too big.
    private func openHandle() {
        let fm = FileManager.default
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let size = (try? fm.attributesOfItem(atPath: fileURL.path)[.size] as? Int) ?? 0
        if size > maxBytes {
            let rotated = fileURL.appendingPathExtension("1")
            try? fm.removeItem(at: rotated)
            try? fm.moveItem(at: fileURL, to: rotated)
        }
        if !fm.fileExists(atPath: fileURL.path) {
            fm.createFile(atPath: fileURL.path, contents: nil,
                          attributes: [.posixPermissions: 0o600])
        }
        handle = try? FileHandle(forWritingTo: fileURL)
        handle?.seekToEndOfFile()
    }

    func append(_ line: String) {
        if handle == nil {
            openHandle()
        }
        eventsSinceSizeCheck += 1
        if eventsSinceSizeCheck >= 200 {
            eventsSinceSizeCheck = 0
            let size = (try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? Int) ?? 0
            if size > maxBytes {
                handle?.closeFile()
                handle = nil
                openHandle()
            }
        }
        if let data = line.data(using: .utf8) {
            try? handle?.write(contentsOf: data)
        }
    }

    func flush() {
        try? handle?.synchronize()
        try? handle?.closeFile()
        handle = nil
    }
}

@MainActor
final class AppLogger {
    static let shared = AppLogger()

    private static let maxEvents = 10_000
    /// Trim in blocks, not one element at a time: `removeFirst(1)` on a 10k array memmoves
    /// the whole buffer on every single log line, which made log-heavy syncs quadratic.
    private static let trimBatch = 500

    private(set) var events: [LogEvent] = []
    var onNewEvent: ((LogEvent) -> Void)?
    /// The sync worker turns this off: it forwards its events to the app over the pipe, and
    /// the app writes them — two processes appending to (and rotating) one file loses lines.
    var fileWritingEnabled = true

    /// The event buffer dies with the process, which made "Sync failed — check the
    /// logs" unactionable after a relaunch. Every event is also appended to
    /// `<data>/logs/immicloud.log` (2 MB, one rotated generation).
    private static let logDirectory: URL = AppPaths.dataDirectory.appendingPathComponent("logs", isDirectory: true)
    private static let maxLogBytes = 2 * 1024 * 1024

    private let writeQueue = DispatchQueue(label: "com.immicloud.logfile", qos: .utility)
    private let fileWriter = LogFileWriter(
        directory: AppLogger.logDirectory,
        fileName: "immicloud.log",
        maxBytes: AppLogger.maxLogBytes
    )

    private init() {}

    // MARK: - Logging

    func log(_ message: String, level: LogEvent.LogLevel = .info, category: String = "General") {
        let event = LogEvent(
            timestamp: Date(),
            level: level,
            message: message,
            category: category
        )
        events.append(event)

        // Rotate if over max
        if events.count > Self.maxEvents {
            events.removeFirst(Self.trimBatch)
        }

        onNewEvent?(event)
        appendToFile(event)
    }

    private func appendToFile(_ event: LogEvent) {
        guard fileWritingEnabled, event.level != .debug else { return }
        let line = "[\(Self.timestampFormatter.string(from: event.timestamp))] [\(event.level.rawValue)] [\(event.category)] \(event.message)\n"
        writeQueue.async { [fileWriter] in
            fileWriter.append(line)
        }
    }

    /// Drains queued writes and closes the file. Called from `applicationWillTerminate`.
    func flush() {
        writeQueue.sync { [fileWriter] in
            fileWriter.flush()
        }
    }

    func debug(_ message: String, category: String = "General") {
        log(message, level: .debug, category: category)
    }

    func info(_ message: String, category: String = "General") {
        log(message, level: .info, category: category)
    }

    func warning(_ message: String, category: String = "General") {
        log(message, level: .warning, category: category)
    }

    func error(_ message: String, category: String = "General") {
        log(message, level: .error, category: category)
    }

    func clear() {
        events.removeAll()
    }

    // MARK: - Export

    private static let timestampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    func exportText() -> String {
        events.map { event in
            let ts = Self.timestampFormatter.string(from: event.timestamp)
            return "[\(ts)] [\(event.level.rawValue)] [\(event.category)] \(event.message)"
        }.joined(separator: "\n")
    }

    func exportToFile() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText]
        panel.nameFieldStringValue = "ImmiCloud-logs-\(Self.fileTimestamp()).txt"
        panel.title = "Export Logs"

        guard panel.runModal() == .OK, let url = panel.url else { return }

        let text = exportText()
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
            info("Logs exported to \(url.lastPathComponent)", category: "Logger")
        } catch {
            self.error("Failed to export logs: \(error.localizedDescription)", category: "Logger")
        }
    }

    private static func fileTimestamp() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd_HHmmss"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f.string(from: Date())
    }
}
