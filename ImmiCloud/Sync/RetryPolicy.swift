import Foundation

struct RetryPolicy {
    let maxRetries: Int
    let baseDelay: TimeInterval
    let maxDelay: TimeInterval

    init(maxRetries: Int = 3, baseDelay: TimeInterval = 1.0, maxDelay: TimeInterval = 30.0) {
        self.maxRetries = maxRetries
        self.baseDelay = baseDelay
        self.maxDelay = maxDelay
    }

    /// Calculate delay for a given attempt (0-indexed).
    /// Uses exponential backoff: baseDelay * 2^attempt, capped at maxDelay.
    func delay(forAttempt attempt: Int) -> TimeInterval {
        let delay = baseDelay * pow(2.0, Double(attempt))
        return min(delay, maxDelay)
    }

    /// Whether the given error is retryable (network/HTTP transient errors).
    static func isRetryable(_ error: Error) -> Bool {
        // URLSession errors that are transient
        if let urlError = error as? URLError {
            switch urlError.code {
            case .timedOut, .cannotFindHost, .cannotConnectToHost,
                 .networkConnectionLost, .dnsLookupFailed,
                 .notConnectedToInternet, .secureConnectionFailed,
                 .dataNotAllowed:
                return true
            default:
                return false
            }
        }

        // Immich HTTP errors that are transient (5xx, 429)
        if let appError = error as? AppError {
            switch appError {
            case .immichConnectionFailed(let detail):
                // Retry on server errors (5xx) and rate limiting (429)
                return detail.contains("HTTP 5") || detail.contains("HTTP 429")
            case .immichUploadFailed(let detail):
                return detail.contains("HTTP 5") || detail.contains("HTTP 429")
            case .uploadStalled:
                // Stalled uploads are transient — the server is still alive
                return true
            case .materializationTimeout:
                // iCloud download timeouts may succeed on retry
                return true
            case .assetDataUnavailable:
                // Photos answered and had nothing: retrying the same asset changes nothing.
                return false
            case .uploadTimedOut:
                // A file too large to finish in one attempt would just cost another hour.
                return false
            default:
                return false
            }
        }

        return false
    }
}

// MARK: - Sync Checkpoint

struct SyncCheckpoint: Codable {
    let processedAssetIds: Set<String>
    let timestamp: Date
    let totalAssets: Int
    let isDryRun: Bool

    static var checkpointURL: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = AppPaths.dataDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("sync-checkpoint.json")
    }

    /// Header line of the on-disk format: one JSON object, then one asset id per line.
    private struct Header: Codable {
        let timestamp: Date
        let totalAssets: Int
        let isDryRun: Bool
    }

    private static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    /// Full rewrite. Kept for the first write of a run and for tests; the sync loop uses
    /// `append(assetIds:...)`, which is O(new ids) instead of O(all ids).
    func save() {
        var text = ""
        let header = Header(timestamp: timestamp, totalAssets: totalAssets, isDryRun: isDryRun)
        if let data = try? Self.encoder().encode(header), let line = String(data: data, encoding: .utf8) {
            text += line + "\n"
        }
        for id in processedAssetIds {
            text += id + "\n"
        }
        Self.ensureDirectory()
        try? text.data(using: .utf8)?.write(to: Self.checkpointURL, options: .atomic)
    }

    /// Appends newly processed ids to the checkpoint file, writing the header first if the
    /// file does not exist yet. The old format was a pretty-printed JSON document that had to
    /// be re-encoded in full every 200 assets — a 30k-asset sync wrote hundreds of megabytes
    /// (and re-encoded ~1.5 MB each time) to leave behind a file that only needs the ids.
    private static func ensureDirectory() {
        let fm = FileManager.default
        let directory = checkpointURL.deletingLastPathComponent()
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        if !fm.fileExists(atPath: checkpointURL.path) {
            fm.createFile(atPath: checkpointURL.path, contents: nil)
        }
    }

    static func append(assetIds: [String], timestamp: Date, totalAssets: Int, isDryRun: Bool) {
        guard !assetIds.isEmpty else { return }
        let url = checkpointURL
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Size has to be read before the file is created — creating it first made `exists`
        // true and the header was never written.
        let existingSize = (try? fm.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        var text = ""
        if existingSize == 0 {
            let header = Header(timestamp: timestamp, totalAssets: totalAssets, isDryRun: isDryRun)
            if let data = try? encoder().encode(header), let line = String(data: data, encoding: .utf8) {
                text += line + "\n"
            }
            if !fm.fileExists(atPath: url.path) {
                fm.createFile(atPath: url.path, contents: nil)
            }
        } else if let handle = try? FileHandle(forReadingFrom: url) {
            // A crash between writes can leave a half-written last line; trim it before
            // appending so the file stays parseable.
            let size = (try? handle.seekToEnd()) ?? 0
            let tailLength = UInt64(min(512, size))
            try? handle.seek(toOffset: size - tailLength)
            let tail = (try? handle.readToEnd()) ?? Data()
            try? handle.close()
            if let last = tail.last, last != UInt8(ascii: "\n") {
                // Last chunk was not terminated — rewrite the file without that fragment.
                truncateToLastNewline(url)
            }
        }
        for id in assetIds {
            text += id + "\n"
        }
        guard !text.isEmpty else { return }
        if let handle = try? FileHandle(forWritingTo: url) {
            try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(text.utf8))
            try? handle.close()
        }
    }

    private static func truncateToLastNewline(_ url: URL) {
        guard let data = try? Data(contentsOf: url),
              let lastNewline = data.lastIndex(of: UInt8(ascii: "\n")) else { return }
        try? data.prefix(through: lastNewline).write(to: url, options: .atomic)
    }

    static func load() -> SyncCheckpoint? {
        guard let data = try? Data(contentsOf: checkpointURL) else { return nil }

        // Legacy: a single pretty-printed JSON document from older builds.
        if let legacy = try? decoder().decode(SyncCheckpoint.self, from: data) {
            return legacy
        }

        guard let text = String(data: data, encoding: .utf8) else { return nil }
        var lines = text.split(separator: "\n", omittingEmptySubsequences: true)
        guard let headerLine = lines.first,
              let header = try? decoder().decode(Header.self, from: Data(headerLine.utf8)) else {
            return nil
        }
        lines.removeFirst()
        return SyncCheckpoint(
            processedAssetIds: Set(lines.map(String.init)),
            timestamp: header.timestamp,
            totalAssets: header.totalAssets,
            isDryRun: header.isDryRun
        )
    }

    static func clear() {
        try? FileManager.default.removeItem(at: checkpointURL)
    }
}
