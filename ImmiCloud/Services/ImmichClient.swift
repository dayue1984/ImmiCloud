import Foundation

// MARK: - Upload Progress Delegate

/// Tracks per-byte upload progress, detects stalls, and bridges URLSession callbacks to async/await.
///
/// Threading model (historically the source of EXC_BAD_ACCESS here):
///  - URLSession delegate callbacks are serialized on a **serial** `delegateQueue`
///    (`maxConcurrentOperationCount = 1`). A plain `OperationQueue()` is concurrent, and
///    URLSession then delivers callbacks for one task on multiple threads at once — which
///    corrupted `loggedMilestones` (Swift Set, COW). See upstream issue #2 / PR #4.
///  - The stall watchdog runs on a Swift concurrency Task (different thread), so every piece
///    of mutable state shared with it is additionally guarded by `stateLock`.

/// Sits between the async wrapper and URLSession so Task cancellation can reach the upload.
private final class UploadTaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionUploadTask?
    private var cancelled = false

    func set(_ task: URLSessionUploadTask) {
        lock.lock()
        self.task = task
        let alreadyCancelled = cancelled
        lock.unlock()
        // The awaiting task can be cancelled before we get here; without this the upload starts
        // anyway and the awaiter blocks until the 3600 s resource timeout.
        if alreadyCancelled { task.cancel() }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let task = self.task
        lock.unlock()
        task?.cancel()
    }
}

private final class UploadProgressDelegate: NSObject, URLSessionDataDelegate, URLSessionTaskDelegate, @unchecked Sendable {

    private let continuation: CheckedContinuation<(Data, URLResponse), Error>
    private let stallThreshold: TimeInterval

    /// Guards every mutable field below: delegate callbacks run on the serial delegate
    /// queue while the stall watchdog task reads them from another thread.
    private let stateLock = NSLock()

    private var receivedData = Data()
    private var lastBytesSent: Int64 = 0
    private var lastProgressTime = Date()
    private var completed = false
    private var cancelledForStall = false
    private var loggedMilestones = Set<Int>()
    private var fileName = ""

    private weak var uploadTask: URLSessionUploadTask?
    private var uploadSession: URLSession?
    private var stallWatchdog: Task<Void, Never>?

    init(continuation: CheckedContinuation<(Data, URLResponse), Error>, stallThreshold: TimeInterval) {
        self.continuation = continuation
        self.stallThreshold = stallThreshold
    }

    func start(task: URLSessionUploadTask, session: URLSession, fileName: String) {
        self.uploadTask = task
        self.uploadSession = session
        stateLock.lock()
        self.fileName = fileName
        stateLock.unlock()
        startStallWatchdog()
    }

    // MARK: - Locked state helpers

    /// Snapshot for the watchdog: completion flag, seconds since last byte progress, display name.
    private func watchdogSnapshot() -> (completed: Bool, idle: TimeInterval, fileName: String) {
        stateLock.lock()
        defer { stateLock.unlock() }
        return (completed, Date().timeIntervalSince(lastProgressTime), fileName)
    }

    private func markCancelledForStall() {
        stateLock.lock()
        cancelledForStall = true
        stateLock.unlock()
    }

    private func startStallWatchdog() {
        stallWatchdog = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 10_000_000_000) // check every 10s
                guard let self else { return }

                let snapshot = self.watchdogSnapshot()
                guard !snapshot.completed else { return }

                if snapshot.idle > self.stallThreshold {
                    let elapsed = Int(snapshot.idle)
                    let name = snapshot.fileName
                    await MainActor.run {
                        AppLogger.shared.warning(
                            "Upload stalled — no progress for \(elapsed)s [\(name)], cancelling",
                            category: "Upload"
                        )
                    }
                    self.markCancelledForStall()
                    self.uploadTask?.cancel()
                    return
                }
            }
        }
    }

    // MARK: - URLSessionTaskDelegate

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64, totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        // Hot path: this fires many times per upload. Mutating `loggedMilestones` here from
        // concurrent callbacks used to corrupt the Set's COW storage → EXC_BAD_ACCESS.
        var crossedMilestones: [Int] = []
        var fileNameSnapshot = ""

        stateLock.lock()
        if totalBytesSent > lastBytesSent {
            lastBytesSent = totalBytesSent
            lastProgressTime = Date()
        }

        if totalBytesExpectedToSend > 0 {
            let pct = Int(100 * totalBytesSent / totalBytesExpectedToSend)
            for milestone in [25, 50, 75] where pct >= milestone && !loggedMilestones.contains(milestone) {
                loggedMilestones.insert(milestone)
                crossedMilestones.append(milestone)
            }
        }
        if !crossedMilestones.isEmpty {
            fileNameSnapshot = fileName
        }
        stateLock.unlock()

        guard !crossedMilestones.isEmpty else { return }
        let sentStr = ByteCountFormatter.string(fromByteCount: totalBytesSent, countStyle: .file)
        let totalStr = ByteCountFormatter.string(fromByteCount: totalBytesExpectedToSend, countStyle: .file)
        for milestone in crossedMilestones {
            let msg = "Upload [\(fileNameSnapshot)]: \(milestone)% (\(sentStr) / \(totalStr))"
            Task { @MainActor in AppLogger.shared.debug(msg, category: "Upload") }
        }
    }

    // MARK: - URLSessionDataDelegate

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        stateLock.lock()
        // Any byte from the server counts as progress. Only body uploads used to refresh this,
        // so a server that spends a minute hashing a big video was declared stalled, cancelled,
        // and the whole file was uploaded again.
        lastProgressTime = Date()
        receivedData.append(data)
        if receivedData.count > 1_048_576 {
            // A reverse proxy answering with a stack trace is not worth unbounded memory.
            receivedData.removeFirst(receivedData.count - 1_048_576)
        }
        stateLock.unlock()
    }

    // MARK: - Task Completion

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        stallWatchdog?.cancel()

        stateLock.lock()
        completed = true
        let stalledCancel = cancelledForStall
        let data = receivedData
        stateLock.unlock()

        uploadSession?.finishTasksAndInvalidate()

        if let error {
            if let urlError = error as? URLError, urlError.code == .cancelled, stalledCancel {
                continuation.resume(throwing: AppError.uploadStalled(
                    "No upload progress for \(Int(stallThreshold))s"
                ))
            } else {
                continuation.resume(throwing: error)
            }
        } else if let response = task.response {
            continuation.resume(returning: (data, response))
        } else {
            continuation.resume(throwing: AppError.immichConnectionFailed("No response received"))
        }
    }
}

actor ImmichClient {
    private var baseURL: String
    private var apiKey: String
    private let session: URLSession
    private let decoder: JSONDecoder

    private static let iso8601Formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    init(baseURL: String, apiKey: String) {
        self.baseURL = baseURL
        self.apiKey = apiKey

        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 300
        self.session = URLSession(configuration: config)

        self.decoder = JSONDecoder()
    }

    deinit {
        // The session keeps its delegate/connection pool alive; a client that is dropped
        // (settings changed, server switched) used to leak both for the life of the process.
        session.invalidateAndCancel()
    }

    func updateCredentials(baseURL: String, apiKey: String) {
        self.baseURL = baseURL
        self.apiKey = apiKey
    }

    // MARK: - Connection Test

    func testConnection() async throws -> ImmichServerInfo {
        // Ping (public endpoint — verifies server is reachable)
        let pingURL = try buildURL(path: "/api/server/ping")
        let pingData = try await performGET(url: pingURL)
        let ping = try decoder.decode(ImmichPingResponse.self, from: pingData)
        guard ping.res == "pong" else {
            throw AppError.immichConnectionFailed("Unexpected ping response: \(ping.res)")
        }

        // Version (public endpoint)
        let versionURL = try buildURL(path: "/api/server/version")
        let versionData = try await performGET(url: versionURL)
        let version = try decoder.decode(ImmichServerVersion.self, from: versionData)

        // Validate API key (authenticated endpoint)
        let myUserURL = try buildURL(path: "/api/users/me")
        _ = try await performGET(url: myUserURL)

        return ImmichServerInfo(
            version: version.displayString,
            isAvailable: true
        )
    }

    // MARK: - Asset Upload

    func uploadAsset(
        data: Data,
        fileName: String,
        creationDate: Date?,
        mediaType: MediaType,
        deviceAssetId: String? = nil
    ) async throws -> ImmichUploadResponse {
        let url = try buildURL(path: "/api/assets")
        let boundary = "ImmiCloud-\(UUID().uuidString)"

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        applyAuth(to: &request)

        var body = Data()

        // Device asset ID field
        // See the file-backed variant: the file name is not a unique identity.
        appendFormField(to: &body, boundary: boundary, name: "deviceAssetId", value: deviceAssetId ?? fileName)

        // Device ID
        // Server-side identity of this device. Deliberately kept as the upstream value:
        // changing it would orphan every asset uploaded under the old deviceId.
        appendFormField(to: &body, boundary: boundary, name: "deviceId", value: "Immich-iCloud-macOS")

        // File creation date
        if let date = creationDate {
            let dateStr = Self.iso8601Formatter.string(from: date)
            appendFormField(to: &body, boundary: boundary, name: "fileCreatedAt", value: dateStr)
            appendFormField(to: &body, boundary: boundary, name: "fileModifiedAt", value: dateStr)
        } else {
            let now = Self.iso8601Formatter.string(from: Date())
            appendFormField(to: &body, boundary: boundary, name: "fileCreatedAt", value: now)
            appendFormField(to: &body, boundary: boundary, name: "fileModifiedAt", value: now)
        }

        // MIME type
        let mimeType = mimeTypeForFile(fileName: fileName, mediaType: mediaType)

        // File data
        appendFileField(to: &body, boundary: boundary, name: "assetData", fileName: fileName, mimeType: mimeType, data: data)

        // Close boundary
        body.append("--\(boundary)--\r\n".data(using: .utf8)!)

        let (responseData, response) = try await performTrackedUpload(
            request: request,
            body: body,
            fileName: fileName
        )
        try validateHTTPResponse(response, data: responseData)

        return try decoder.decode(ImmichUploadResponse.self, from: responseData)
    }

    /// Remove temp files an interrupted run leaves behind — multipart bodies and materialised
    /// assets both live in the temporary directory and nothing deletes them if the process is
    /// killed mid-upload. A 4 GB video meant an 8 GB body copy sitting there until the system
    /// cleaned the directory.
    static func sweepStaleUploadTemps(olderThan age: TimeInterval = 3600) {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory
        guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return }
        let cutoff = Date().addingTimeInterval(-age)
        var removed = 0
        for name in names where name.hasPrefix("immich-body-") || name.hasPrefix("immich-asset-") {
            let url = dir.appendingPathComponent(name)
            guard let attributes = try? fm.attributesOfItem(atPath: url.path),
                  let modified = attributes[.modificationDate] as? Date,
                  modified < cutoff else { continue }
            if (try? fm.removeItem(at: url)) != nil { removed += 1 }
        }
        if removed > 0 {
            let count = removed
            Task { @MainActor in
                AppLogger.shared.info("Removed \(count) stale upload temp file(s)", category: "Sync")
            }
        }
    }

    // MARK: - Tracked Upload (progress monitoring + stall detection)

    /// Upload straight from a file: the multipart envelope is assembled in a temp file on
    /// disk instead of a `Data`, so a 4 GB video never has to sit in RAM (it used to be
    /// held three times: file → Data → multipart Data → URLSession copy).
    func uploadAsset(
        fileURL: URL,
        fileName: String,
        creationDate: Date?,
        mediaType: MediaType,
        deviceAssetId: String? = nil
    ) async throws -> ImmichUploadResponse {
        let url = try buildURL(path: "/api/assets")
        let boundary = "ImmiCloud-\(UUID().uuidString)"

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        applyAuth(to: &request)

        let dateStr = Self.iso8601Formatter.string(from: creationDate ?? Date())
        let mimeType = mimeTypeForFile(fileName: fileName, mediaType: mediaType)
        let bodyURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("immich-body-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: bodyURL) }

        try MultipartBodyBuilder.build(
            boundary: boundary,
            fields: [
                // Immich identifies an asset by (deviceId, deviceAssetId). A filename is not
                // unique — two years of IMG_0001.JPG collide, the server answers "duplicate" and
                // the second photo is never uploaded. The Photos identifier is unique per asset.
                (name: "deviceAssetId", value: deviceAssetId ?? fileName),
                (name: "deviceId", value: "Immich-iCloud-macOS"),
                (name: "fileCreatedAt", value: dateStr),
                (name: "fileModifiedAt", value: dateStr),
            ],
            file: .init(fieldName: "assetData", fileName: fileName, mimeType: mimeType),
            sourceURL: fileURL,
            destinationURL: bodyURL
        )

        // The body is complete, so the source is dead weight: a 4 GB clip otherwise sat next to
        // its own 4 GB body for the whole upload. The caller's `cleanup()` then does nothing.
        try? FileManager.default.removeItem(at: fileURL)

        let (responseData, response) = try await performTrackedUpload(
            request: request,
            bodyFileURL: bodyURL,
            fileName: fileName
        )
        try validateHTTPResponse(response, data: responseData)

        return try decoder.decode(ImmichUploadResponse.self, from: responseData)
    }

    private func performTrackedUpload(
        request: URLRequest,
        body: Data,
        fileName: String
    ) async throws -> (Data, URLResponse) {
        let stallThreshold: TimeInterval = 60
        let box = UploadTaskBox()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let delegate = UploadProgressDelegate(continuation: continuation, stallThreshold: stallThreshold)

                let config = URLSessionConfiguration.default
                config.timeoutIntervalForRequest = 60   // time between receiving any bytes
                config.timeoutIntervalForResource = 3600 // hard cap for enormous files

                // MUST be serial. A default OperationQueue is concurrent, and URLSession then
                // dispatches this task's delegate callbacks (didSendBodyData / didReceive /
                // didComplete) on several threads at once, racing on the delegate's state and
                // crashing intermittently on long syncs (EXC_BAD_ACCESS / SIGABRT).
                // Fix per upstream issue #2 / PR #4.
                let delegateQueue = OperationQueue()
                delegateQueue.maxConcurrentOperationCount = 1
                delegateQueue.name = "com.immich-icloud.upload-delegate"
                delegateQueue.qualityOfService = .utility

                let uploadSession = URLSession(
                    configuration: config,
                    delegate: delegate,
                    delegateQueue: delegateQueue
                )

                let task = uploadSession.uploadTask(with: request, from: body)
                delegate.start(task: task, session: uploadSession, fileName: fileName)
                box.set(task)
                task.resume()
            }
        } onCancel: {
            // Same contract as the file-backed variant: Stop / a superseded run has to reach
            // the URLSession task. Without this the photo kept uploading to completion while
            // the awaiting task hung until the 3600 s resource timeout.
            box.cancel()
        }
    }

    private func performTrackedUpload(
        request: URLRequest,
        bodyFileURL: URL,
        fileName: String
    ) async throws -> (Data, URLResponse) {
        let stallThreshold: TimeInterval = 60
        let box = UploadTaskBox()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let delegate = UploadProgressDelegate(continuation: continuation, stallThreshold: stallThreshold)

                let config = URLSessionConfiguration.default
                config.timeoutIntervalForRequest = 60
                // A flat hour capped every upload of a big video on a slow link: the transfer was
                // killed just before finishing, then retried from byte zero. Size the cap to the
                // body at a pessimistic 300 KB/s, with headroom.
                let bodyBytes = (try? FileManager.default
                    .attributesOfItem(atPath: bodyFileURL.path)[.size] as? NSNumber)?.int64Value ?? 0
                config.timeoutIntervalForResource = max(3600, Double(bodyBytes) / 300_000.0 * 3)

                let delegateQueue = OperationQueue()
                delegateQueue.maxConcurrentOperationCount = 1
                delegateQueue.name = "com.immich-icloud.upload-delegate"
                delegateQueue.qualityOfService = .utility

                let uploadSession = URLSession(
                    configuration: config,
                    delegate: delegate,
                    delegateQueue: delegateQueue
                )

                let task = uploadSession.uploadTask(with: request, fromFile: bodyFileURL)
                delegate.start(task: task, session: uploadSession, fileName: fileName)
                box.set(task)
                task.resume()
            }
        } onCancel: {
            // Cancelling the Swift task (Stop button, superseded run) has to reach the
            // URLSession task, otherwise multi-GB uploads keep running to completion.
            box.cancel()
        }
    }

    // MARK: - Asset Info (for diffing)

    func getAssetInfo(id: String) async throws -> ImmichAssetInfo {
        let url = try buildURL(path: "/api/assets/\(id)")
        let data = try await performGET(url: url)
        return try decoder.decode(ImmichAssetInfo.self, from: data)
    }

    // MARK: - Albums (F9: Album Creation on Immich)

    func createAlbum(name: String, description: String? = nil) async throws -> ImmichAlbumResponse {
        let url = try buildURL(path: "/api/albums")

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyAuth(to: &request)

        struct CreateAlbumRequest: Codable {
            let albumName: String
            let description: String?
        }

        let reqBody = CreateAlbumRequest(albumName: name, description: description)
        request.httpBody = try JSONEncoder().encode(reqBody)

        let (data, response) = try await session.data(for: request)
        try validateHTTPResponse(response, data: data)

        return try decoder.decode(ImmichAlbumResponse.self, from: data)
    }

    func addAssetsToAlbum(albumId: String, assetIds: [String]) async throws {
        guard !assetIds.isEmpty else { return }

        let url = try buildURL(path: "/api/albums/\(albumId)/assets")

        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyAuth(to: &request)

        struct AddAssetsRequest: Codable {
            let ids: [String]
        }

        let reqBody = AddAssetsRequest(ids: assetIds)
        request.httpBody = try JSONEncoder().encode(reqBody)

        let (data, response) = try await session.data(for: request)
        try validateHTTPResponse(response, data: data)
    }

    func listAlbums() async throws -> [ImmichAlbumInfo] {
        let url = try buildURL(path: "/api/albums")
        let data = try await performGET(url: url)
        return try decoder.decode([ImmichAlbumInfo].self, from: data)
    }

    func getAlbum(id: String) async throws -> ImmichAlbumInfo {
        let url = try buildURL(path: "/api/albums/\(id)")
        let data = try await performGET(url: url)
        return try decoder.decode(ImmichAlbumInfo.self, from: data)
    }

    // MARK: - Asset Search (F7: Two-Way Sync)

    func searchAssets(page: Int = 1, pageSize: Int = 1000) async throws -> ImmichAssetSearchResult {
        let url = try buildURL(path: "/api/search/metadata")

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyAuth(to: &request)

        struct SearchRequest: Codable {
            let page: Int
            let size: Int
            let deviceId: String?
        }

        // Filter by our device ID to only get assets we uploaded
        let reqBody = SearchRequest(page: page, size: pageSize, deviceId: "Immich-iCloud-macOS")
        request.httpBody = try JSONEncoder().encode(reqBody)

        let (data, response) = try await session.data(for: request)
        try validateHTTPResponse(response, data: data)

        let searchResponse = try decoder.decode(ImmichSearchResponse.self, from: data)
        return searchResponse.assets
    }

    func getAllOurAssets() async throws -> [ImmichAssetSummary] {
        var allAssets: [ImmichAssetSummary] = []
        var page = 1
        let pageSize = 1000

        while true {
            let result = try await searchAssets(page: page, pageSize: pageSize)
            allAssets.append(contentsOf: result.items)

            if result.items.count < pageSize || result.nextPage == nil {
                break
            }
            page += 1
        }

        return allAssets
    }

    func deleteAssets(ids: [String], force: Bool = false) async throws {
        guard !ids.isEmpty else { return }

        let url = try buildURL(path: "/api/assets")

        var request = URLRequest(url: url)
        request.httpMethod = "DELETE"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyAuth(to: &request)

        struct DeleteRequest: Codable {
            let ids: [String]
            let force: Bool
        }

        let reqBody = DeleteRequest(ids: ids, force: force)
        request.httpBody = try JSONEncoder().encode(reqBody)

        let (data, response) = try await session.data(for: request)
        try validateHTTPResponse(response, data: data)
    }

    // MARK: - Check for Existing Asset by Checksum

    func checkExistingAssets(checksums: [String]) async throws -> [String: String] {
        let url = try buildURL(path: "/api/assets/bulk-upload-check")

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyAuth(to: &request)

        struct BulkCheckRequest: Codable {
            let assets: [AssetCheck]
            struct AssetCheck: Codable {
                let id: String
                let checksum: String
            }
        }
        struct BulkCheckResponse: Codable {
            let results: [CheckResult]
            struct CheckResult: Codable {
                let id: String
                let assetId: String?
                let action: String  // "accept" or "reject"
            }
        }

        let reqBody = BulkCheckRequest(
            assets: checksums.enumerated().map { idx, checksum in
                BulkCheckRequest.AssetCheck(id: "\(idx)", checksum: checksum)
            }
        )
        request.httpBody = try JSONEncoder().encode(reqBody)

        let (data, response) = try await session.data(for: request)
        try validateHTTPResponse(response, data: data)

        let result = try decoder.decode(BulkCheckResponse.self, from: data)

        var mapping: [String: String] = [:]
        for item in result.results {
            if let assetId = item.assetId {
                let idx = Int(item.id) ?? 0
                if idx < checksums.count {
                    mapping[checksums[idx]] = assetId
                }
            }
        }
        return mapping
    }

    // MARK: - Private Helpers

    private func buildURL(path: String) throws -> URL {
        var trimmed = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { throw AppError.immichConnectionFailed("Invalid server URL: \(baseURL)") }
        // "192.168.1.5:2283" is what people type; without a scheme URL(string:) reads the host as
        // the scheme and the request never leaves the machine.
        if !trimmed.contains("://") { trimmed = "https://" + trimmed }
        // A query or fragment in the base URL would swallow the path.
        for marker in ["?", "#"] where trimmed.contains(marker) {
            trimmed = String(trimmed[..<trimmed.range(of: marker)!.lowerBound])
        }
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        guard var components = URLComponents(string: trimmed), components.host != nil else {
            throw AppError.immichConnectionFailed("Invalid server URL: \(baseURL)")
        }
        components.path += path
        guard let url = components.url else {
            throw AppError.immichConnectionFailed("Invalid server URL: \(baseURL)")
        }
        return url
    }

    private func applyAuth(to request: inout URLRequest) {
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue("ImmiCloud/1.0", forHTTPHeaderField: "User-Agent")
    }

    private func performGET(url: URL) async throws -> Data {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        applyAuth(to: &request)

        let (data, response) = try await session.data(for: request)
        try validateHTTPResponse(response, data: data)
        return data
    }

    private func validateHTTPResponse(_ response: URLResponse, data: Data) throws {
        guard let http = response as? HTTPURLResponse else {
            throw AppError.immichConnectionFailed("Invalid response type")
        }

        guard (200...299).contains(http.statusCode) else {
            // Try to parse structured error from Immich
            if let errorResponse = try? decoder.decode(ImmichErrorResponse.self, from: data) {
                throw AppError.immichConnectionFailed("HTTP \(http.statusCode): \(errorResponse.displayMessage)")
            }
            // Fallback: show raw body for debugging
            let body = String(data: data.prefix(500), encoding: .utf8) ?? "Non-UTF8 response"
            throw AppError.immichConnectionFailed("HTTP \(http.statusCode): \(body)")
        }
    }

    // MARK: - Multipart Helpers

    private func appendFormField(to body: inout Data, boundary: String, name: String, value: String) {
        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".data(using: .utf8)!)
        body.append("\(value)\r\n".data(using: .utf8)!)
    }

    private func appendFileHeader(to body: inout Data, boundary: String, name: String, fileName: String, mimeType: String) {
        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append("Content-Disposition: form-data; name=\"\(name)\"; filename=\"\(fileName)\"\r\n".data(using: .utf8)!)
        body.append("Content-Type: \(mimeType)\r\n\r\n".data(using: .utf8)!)
    }

    private func appendFileField(to body: inout Data, boundary: String, name: String, fileName: String, mimeType: String, data: Data) {
        appendFileHeader(to: &body, boundary: boundary, name: name, fileName: fileName, mimeType: mimeType)
        body.append(data)
        body.append("\r\n".data(using: .utf8)!)
    }

    private func mimeTypeForFile(fileName: String, mediaType: MediaType) -> String {
        let ext = (fileName as NSString).pathExtension.lowercased()
        switch ext {
        case "jpg", "jpeg": return "image/jpeg"
        case "png": return "image/png"
        case "heic", "heif": return "image/heic"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "tiff", "tif": return "image/tiff"
        case "raw", "dng", "cr2", "nef", "arw": return "image/raw"
        case "mov": return "video/quicktime"
        case "mp4", "m4v": return "video/mp4"
        case "avi": return "video/avi"
        default:
            return mediaType == .video ? "video/mp4" : "image/jpeg"
        }
    }
}
