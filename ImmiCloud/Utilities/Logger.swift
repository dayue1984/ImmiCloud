import Foundation
import AppKit

@MainActor
final class AppLogger {
    static let shared = AppLogger()

    private static let maxEvents = 10_000
    /// Trim in blocks, not one element at a time: `removeFirst(1)` on a 10k array memmoves
    /// the whole buffer on every single log line, which made log-heavy syncs quadratic.
    private static let trimBatch = 500

    private(set) var events: [LogEvent] = []
    var onNewEvent: ((LogEvent) -> Void)?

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

    // MARK: - Persistent log file

    /// The event buffer dies with the process, which made "Sync failed — check the
    /// logs" unactionable after a relaunch. Every event is also appended to
    /// `<data>/logs/immicloud.log` (2 MB, one rotated generation).
    private static let logDirectory: URL = AppPaths.dataDirectory.appendingPathComponent("logs", isDirectory: true)
    private static let logFileURL = logDirectory.appendingPathComponent("immicloud.log")
    private static let maxLogBytes = 2 * 1024 * 1024
    private var logHandle: FileHandle?
    private var eventsSinceSizeCheck = 0

    /// Opens (creating if needed) the log file, rotating the previous generation when it
    /// is already too big. Called on first write and again after a rotation — the old
    /// version only checked the size while the handle was nil, so a long-running app
    /// appended to one file until it was deleted by hand.
    private func openLogHandle() {
        let fm = FileManager.default
        try? fm.createDirectory(at: Self.logDirectory, withIntermediateDirectories: true)
        let size = (try? fm.attributesOfItem(atPath: Self.logFileURL.path)[.size] as? Int) ?? 0
        if size > Self.maxLogBytes {
            let rotated = Self.logFileURL.appendingPathExtension("1")
            try? fm.removeItem(at: rotated)
            try? fm.moveItem(at: Self.logFileURL, to: rotated)
        }
        if !fm.fileExists(atPath: Self.logFileURL.path) {
            fm.createFile(atPath: Self.logFileURL.path, contents: nil,
                          attributes: [.posixPermissions: 0o600])
        }
        logHandle = try? FileHandle(forWritingTo: Self.logFileURL)
        logHandle?.seekToEndOfFile()
    }

    private func appendToFile(_ event: LogEvent) {
        guard event.level != .debug else { return }
        if logHandle == nil {
            openLogHandle()
        }
        eventsSinceSizeCheck += 1
        if eventsSinceSizeCheck >= 200 {
            eventsSinceSizeCheck = 0
            let size = (try? FileManager.default.attributesOfItem(atPath: Self.logFileURL.path)[.size] as? Int) ?? 0
            if size > Self.maxLogBytes {
                logHandle?.closeFile()
                logHandle = nil
                openLogHandle()
            }
        }
        let line = "[\(Self.timestampFormatter.string(from: event.timestamp))] [\(event.level.rawValue)] [\(event.category)] \(event.message)\n"
        if let data = line.data(using: .utf8) {
            try? logHandle?.write(contentsOf: data)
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
