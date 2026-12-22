import Foundation
import Photos
import AppKit
import AVFoundation

/// Thread-safe registry of in-flight Photos requests. Cancelling a Swift task
/// does not cancel the underlying `PHImageManager` / `PHAssetResourceManager`
/// request, so a timed-out materialization used to leave the iCloud download
/// running in the background. Keeping the request ids lets us cancel it.
private final class PhotoRequestTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var imageRequests: [String: PHImageRequestID] = [:]
    private var resourceRequests: [String: PHAssetResourceDataRequestID] = [:]

    func trackImage(_ id: PHImageRequestID, for key: String) {
        lock.lock(); imageRequests[key] = id; lock.unlock()
    }

    func forgetImage(_ key: String) {
        lock.lock(); imageRequests.removeValue(forKey: key); lock.unlock()
    }

    func takeImage(_ key: String) -> PHImageRequestID? {
        lock.lock(); defer { lock.unlock() }
        return imageRequests.removeValue(forKey: key)
    }

    func trackResource(_ id: PHAssetResourceDataRequestID, for key: String) {
        lock.lock(); resourceRequests[key] = id; lock.unlock()
    }

    func forgetResource(_ key: String) {
        lock.lock(); resourceRequests.removeValue(forKey: key); lock.unlock()
    }

    func takeResource(_ key: String) -> PHAssetResourceDataRequestID? {
        lock.lock(); defer { lock.unlock() }
        return resourceRequests.removeValue(forKey: key)
    }

    func clear() {
        lock.lock(); imageRequests.removeAll(); resourceRequests.removeAll(); lock.unlock()
    }
}

/// Guarantees a continuation is resumed at most once. Photos can deliver both a
/// cancellation callback and a result callback; resuming twice traps.
private final class ContinuationGuard: @unchecked Sendable {
    private let lock = NSLock()
    private var finished = false

    func claim() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !finished else { return false }
        finished = true
        return true
    }
}

/// Serialized file writer for `PHAssetResourceManager.requestData`, whose
/// data handler can be invoked from arbitrary threads.
private final class FileSink: @unchecked Sendable {
    private let handle: FileHandle
    private let lock = NSLock()
    private var writeError: Error?

    init(url: URL) throws {
        FileManager.default.createFile(atPath: url.path, contents: nil)
        handle = try FileHandle(forWritingTo: url)
    }

    func append(_ data: Data) {
        lock.lock(); defer { lock.unlock() }
        guard writeError == nil else { return }
        do {
            try handle.write(contentsOf: data)
        } catch {
            // Swallowing this used to produce a truncated video that then failed to
            // upload with a confusing server-side error. Remember it and fail loudly.
            writeError = error
        }
    }

    func close() throws {
        lock.lock(); defer { lock.unlock() }
        try? handle.close()
        if let writeError { throw writeError }
    }
}

actor PhotoLibraryService {
    static let shared = PhotoLibraryService()

    private let imageManager = PHCachingImageManager()
    private let requests = PhotoRequestTracker()

    private init() {}

    // MARK: - Authorization

    func requestAccess() async -> PHAuthorizationStatus {
        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        return status
    }

    nonisolated func currentAuthorizationStatus() -> PHAuthorizationStatus {
        PHPhotoLibrary.authorizationStatus(for: .readWrite)
    }

    // MARK: - Asset Enumeration

    struct FetchResult {
        let assets: [PHAsset]
        let totalInLibrary: Int
        let filteredOut: Int
    }

    func fetchAssets(after startDate: Date?, filterConfig: FilterConfig = FilterConfig()) async -> FetchResult {
        let fetchOptions = PHFetchOptions()
        fetchOptions.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        fetchOptions.includeHiddenAssets = false

        // Build compound predicate from filters
        var predicates: [NSPredicate] = []

        // Start Date filter
        if let startDate {
            predicates.append(NSPredicate(format: "creationDate >= %@", startDate as NSDate))
        }

        // Media type filter
        switch filterConfig.mediaTypeFilter {
        case .photosOnly:
            predicates.append(NSPredicate(format: "mediaType == %d", PHAssetMediaType.image.rawValue))
        case .videosOnly:
            predicates.append(NSPredicate(format: "mediaType == %d", PHAssetMediaType.video.rawValue))
        case .all:
            break
        }

        // Favorites filter
        if filterConfig.favoritesOnly {
            predicates.append(NSPredicate(format: "isFavorite == YES"))
        }

        // Screenshots filter — PHAssetMediaSubtype.photoScreenshot = 1 << 3 = 8
        if filterConfig.excludeScreenshots {
            predicates.append(NSPredicate(format: "(mediaSubtype & %d) == 0", PHAssetMediaSubtype.photoScreenshot.rawValue))
        }

        if !predicates.isEmpty {
            fetchOptions.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: predicates)
        }

        var assets: [PHAsset] = []

        // Album-based fetching
        switch filterConfig.albumFilterMode {
        case .all:
            let allResult = PHAsset.fetchAssets(with: fetchOptions)
            assets.reserveCapacity(allResult.count)
            allResult.enumerateObjects { asset, _, _ in
                assets.append(asset)
            }

        case .selectedOnly:
            // Only include assets from selected albums
            var seenIds = Set<String>()
            for albumId in filterConfig.selectedAlbumIds {
                let collections = PHAssetCollection.fetchAssetCollections(
                    withLocalIdentifiers: [albumId], options: nil
                )
                guard let collection = collections.firstObject else { continue }
                let albumAssets = PHAsset.fetchAssets(in: collection, options: fetchOptions)
                albumAssets.enumerateObjects { asset, _, _ in
                    if seenIds.insert(asset.localIdentifier).inserted {
                        assets.append(asset)
                    }
                }
            }

        case .excludeSelected:
            // Fetch all, then exclude assets in excluded albums
            let allResult = PHAsset.fetchAssets(with: fetchOptions)
            var excludedIds = Set<String>()
            for albumId in filterConfig.excludedAlbumIds {
                let collections = PHAssetCollection.fetchAssetCollections(
                    withLocalIdentifiers: [albumId], options: nil
                )
                guard let collection = collections.firstObject else { continue }
                let albumAssets = PHAsset.fetchAssets(in: collection, options: nil)
                albumAssets.enumerateObjects { asset, _, _ in
                    excludedIds.insert(asset.localIdentifier)
                }
            }
            assets.reserveCapacity(allResult.count)
            allResult.enumerateObjects { asset, _, _ in
                if !excludedIds.contains(asset.localIdentifier) {
                    assets.append(asset)
                }
            }
        }

        // Count total for stats
        let totalOptions = PHFetchOptions()
        totalOptions.includeHiddenAssets = false
        let totalCount = PHAsset.fetchAssets(with: totalOptions).count
        let filteredOut = totalCount - assets.count

        return FetchResult(
            assets: assets,
            totalInLibrary: totalCount,
            filteredOut: filteredOut
        )
    }

    /// The named assets, in library order. Used by selective sync so a run over 12 chosen photos
    /// does not first enumerate and hold all 28,800.
    func fetchAssets(withLocalIdentifiers ids: [String]) async -> [PHAsset] {
        guard !ids.isEmpty else { return [] }
        var assets: [PHAsset] = []
        assets.reserveCapacity(ids.count)
        let result = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
        result.enumerateObjects { asset, _, _ in assets.append(asset) }
        return assets
    }

    /// Which of these identifiers the library still holds.
    ///
    /// Items in "Recently Deleted" are not returned, which is the point: a failed upload whose
    /// asset has been trashed can never succeed, and the ledger would otherwise count it as failed
    /// for ever. Batched because `fetchAssets(withLocalIdentifiers:)` takes an array but no
    /// predicate.
    func existingIdentifiers(among ids: [String]) async -> Set<String> {
        guard !ids.isEmpty else { return [] }
        var found: Set<String> = []
        found.reserveCapacity(ids.count)
        let batchSize = 500
        var index = 0
        while index < ids.count {
            let batch = Array(ids[index..<min(index + batchSize, ids.count)])
            let result = PHAsset.fetchAssets(withLocalIdentifiers: batch, options: nil)
            result.enumerateObjects { asset, _, _ in
                found.insert(asset.localIdentifier)
            }
            index += batchSize
        }
        return found
    }

    // MARK: - Album Enumeration

    struct AlbumFetchResult {
        let userAlbums: [AlbumInfo]
        let smartAlbums: [AlbumInfo]
        let sharedAlbums: [AlbumInfo]
    }

    func fetchAlbums() -> AlbumFetchResult {
        var userAlbums: [AlbumInfo] = []
        var smartAlbums: [AlbumInfo] = []
        var sharedAlbums: [AlbumInfo] = []

        // User albums
        let userCollections = PHAssetCollection.fetchAssetCollections(
            with: .album, subtype: .any, options: nil
        )
        userCollections.enumerateObjects { collection, _, _ in
            let count = PHAsset.fetchAssets(in: collection, options: nil).count
            userAlbums.append(AlbumInfo(
                id: collection.localIdentifier,
                title: collection.localizedTitle ?? "Untitled",
                assetCount: count,
                isSmartAlbum: false,
                isSharedAlbum: false
            ))
        }

        // Smart albums (Favorites, Screenshots, etc.)
        let smartCollections = PHAssetCollection.fetchAssetCollections(
            with: .smartAlbum, subtype: .any, options: nil
        )
        smartCollections.enumerateObjects { collection, _, _ in
            let count = PHAsset.fetchAssets(in: collection, options: nil).count
            guard count > 0 else { return }
            smartAlbums.append(AlbumInfo(
                id: collection.localIdentifier,
                title: collection.localizedTitle ?? "Untitled",
                assetCount: count,
                isSmartAlbum: true,
                isSharedAlbum: false
            ))
        }

        // Shared albums (iCloud shared albums)
        let sharedCollections = PHAssetCollection.fetchAssetCollections(
            with: .album, subtype: .albumCloudShared, options: nil
        )
        sharedCollections.enumerateObjects { collection, _, _ in
            let count = PHAsset.fetchAssets(in: collection, options: nil).count
            guard count > 0 else { return }
            sharedAlbums.append(AlbumInfo(
                id: collection.localIdentifier,
                title: collection.localizedTitle ?? "Untitled",
                assetCount: count,
                isSmartAlbum: false,
                isSharedAlbum: true
            ))
        }

        return AlbumFetchResult(
            userAlbums: userAlbums.sorted { $0.title < $1.title },
            smartAlbums: smartAlbums.sorted { $0.title < $1.title },
            sharedAlbums: sharedAlbums.sorted { $0.title < $1.title }
        )
    }

    // MARK: - Asset Resource Info

    struct AssetResourceInfo {
        let filename: String
        let fileSize: Int64
        let uniformTypeIdentifier: String?
    }

    func resourceInfo(for asset: PHAsset) -> AssetResourceInfo? {
        let resources = PHAssetResource.assetResources(for: asset)
        // Prefer the primary resource (original photo/video)
        let primary = resources.first { resource in
            resource.type == .photo || resource.type == .video
        } ?? resources.first

        guard let resource = primary else { return nil }

        // `fileSize` is a private Photos key with no public API. Reading it through
        // KVC raises NSUnknownKeyException (uncatchable in Swift) if Apple ever
        // drops it, so probe first and fall back to 0.
        let fileSizeSelector = NSSelectorFromString("fileSize")
        let size: Int64 = resource.responds(to: fileSizeSelector)
            ? (resource.value(forKey: "fileSize") as? Int64 ?? 0)
            : 0
        return AssetResourceInfo(
            filename: resource.originalFilename,
            fileSize: size,
            uniformTypeIdentifier: resource.uniformTypeIdentifier
        )
    }

    // MARK: - Limited Library

    /// macOS has no in-app picker for expanding a "Limited Access" selection,
    /// so send the user to the Photos privacy pane where they can switch to
    /// full access. Without this, sync silently covers only the picked subset.
    @MainActor
    func openPhotosPrivacySettings() -> Bool {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Photos") else {
            return false
        }
        return NSWorkspace.shared.open(url)
    }

    // MARK: - Thumbnail Generation

    func requestThumbnail(for asset: PHAsset, size: CGSize) async -> NSImage? {
        let key = asset.localIdentifier
        let tracker = requests
        let box = ThumbnailContinuation()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                box.attach(continuation)

                let options = PHImageRequestOptions()
                options.deliveryMode = .opportunistic
                options.resizeMode = .fast
                options.isNetworkAccessAllowed = true
                options.isSynchronous = false

                let requestID = imageManager.requestImage(
                    for: asset,
                    targetSize: size,
                    contentMode: .aspectFill,
                    options: options
                ) { image, info in
                    tracker.forgetImage(key)
                    let isDegraded = (info?[PHImageResultIsDegradedKey] as? Bool) ?? false
                    if isDegraded { return }   // wait for the final frame
                    box.finish(image)
                }

                // A row that scrolled away cancels its task; the request must go with it instead
                // of finishing an iCloud download nobody is waiting for.
                if box.isFinished {
                    imageManager.cancelImageRequest(requestID)
                } else {
                    tracker.trackImage(requestID, for: key)
                }
            }
        } onCancel: {
            if let id = tracker.takeImage(key) { imageManager.cancelImageRequest(id) }
            // PhotoKit may answer a cancelled request, or never answer at all.
            box.finish(nil)
        }
    }

    // MARK: - Full Asset Data (for upload/fingerprinting)

    struct MaterializedAsset {
        /// Bytes, for assets small enough to hold in memory (photos).
        let data: Data?
        /// On-disk copy, for assets that can be gigabytes (videos). The caller owns the
        /// file and must call `cleanup()` when done.
        let fileURL: URL?
        let filename: String
        let uniformTypeIdentifier: String?

        var size: Int64 {
            if let data { return Int64(data.count) }
            if let fileURL,
               let attributes = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
               let number = attributes[.size] as? NSNumber {
                return number.int64Value
            }
            return 0
        }

        func cleanup() {
            if let fileURL { try? FileManager.default.removeItem(at: fileURL) }
        }
    }

    func requestImageData(for asset: PHAsset) async throws -> MaterializedAsset? {
        let key = asset.localIdentifier
        let guardOnce = ContinuationGuard()
        let tracker = requests
        return try await withCheckedThrowingContinuation { continuation in
            let options = PHImageRequestOptions()
            options.isNetworkAccessAllowed = true
            options.deliveryMode = .highQualityFormat
            options.isSynchronous = false

            let requestID = imageManager.requestImageDataAndOrientation(
                for: asset,
                options: options
            ) { data, uti, _, info in
                tracker.forgetImage(key)
                guard guardOnce.claim() else { return }
                if (info?[PHImageCancelledKey] as? Bool) == true {
                    continuation.resume(returning: nil)
                    return
                }
                if let error = info?[PHImageErrorKey] as? Error {
                    continuation.resume(throwing: error)
                    return
                }
                guard let data else {
                    continuation.resume(returning: nil)
                    return
                }
                let resources = PHAssetResource.assetResources(for: asset)
                let filename = resources.first?.originalFilename ?? "unknown"

                // Hand the bytes over as a file, not a Data. The upload builds its multipart body
                // on disk, so a Data here meant three live copies of the same image (data → body →
                // URLSession) — about 45 MB with the default three uploads in flight.
                let tempURL = FileManager.default.temporaryDirectory
                    .appendingPathComponent("immich-asset-\(UUID().uuidString)")
                do {
                    try data.write(to: tempURL, options: .atomic)
                    continuation.resume(returning: MaterializedAsset(
                        data: nil,
                        fileURL: tempURL,
                        filename: filename,
                        uniformTypeIdentifier: uti
                    ))
                } catch {
                    // Falling back to memory is still correct, just heavier.
                    continuation.resume(returning: MaterializedAsset(
                        data: data,
                        fileURL: nil,
                        filename: filename,
                        uniformTypeIdentifier: uti
                    ))
                }
            }
            requests.trackImage(requestID, for: key)
        }
    }

    /// Cancels any in-flight Photos request for this asset. Called when the
    /// materialization deadline expires so an iCloud download does not keep
    /// running (and consuming bandwidth/memory) after we gave up on it.
    func cancelRequests(for assetId: String) {
        if let imageID = requests.takeImage(assetId) {
            imageManager.cancelImageRequest(imageID)
        }
        if let resourceID = requests.takeResource(assetId) {
            PHAssetResourceManager.default().cancelDataRequest(resourceID)
        }
    }

    func requestVideoData(for asset: PHAsset) async throws -> MaterializedAsset? {
        // Videos stream to a temporary file and stay there: a 4 GB clip read back into a
        // single `Data` used to be held in memory twice (here and in the multipart body).
        let resources = PHAssetResource.assetResources(for: asset)
        guard let videoResource = resources.first(where: { $0.type == .video }) ?? resources.first else {
            return nil
        }

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension(videoResource.originalFilename.components(separatedBy: ".").last ?? "mov")

        let key = asset.localIdentifier
        let guardOnce = ContinuationGuard()
        let tracker = requests
        let sink = try FileSink(url: tempURL)

        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let options = PHAssetResourceRequestOptions()
                options.isNetworkAccessAllowed = true

                // `requestData` (unlike `writeData`) returns a request id, so a
                // timed-out materialization can cancel the download it abandoned.
                let requestID = PHAssetResourceManager.default().requestData(
                    for: videoResource,
                    options: options,
                    dataReceivedHandler: { chunk in
                        sink.append(chunk)
                    },
                    completionHandler: { error in
                        tracker.forgetResource(key)
                        guard guardOnce.claim() else { return }
                        // A failed write is as fatal as a failed download — surface it
                        // instead of uploading a truncated file.
                        let closeFailure: Error?
                        do {
                            try sink.close()
                            closeFailure = nil
                        } catch {
                            closeFailure = error
                        }
                        if let error {
                            continuation.resume(throwing: error)
                        } else if let closeFailure {
                            continuation.resume(throwing: closeFailure)
                        } else {
                            continuation.resume()
                        }
                    }
                )
                tracker.trackResource(requestID, for: key)
            }
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            throw error
        }

        return MaterializedAsset(
            data: nil,
            fileURL: tempURL,
            filename: videoResource.originalFilename,
            uniformTypeIdentifier: videoResource.uniformTypeIdentifier
        )
    }

    // MARK: - AVAsset for Video Playback

    func requestAVAsset(for asset: PHAsset) async -> AVAsset? {
        await withCheckedContinuation { continuation in
            let options = PHVideoRequestOptions()
            options.deliveryMode = .automatic
            options.isNetworkAccessAllowed = true

            imageManager.requestAVAsset(forVideo: asset, options: options) { avAsset, _, _ in
                continuation.resume(returning: avAsset)
            }
        }
    }

    // MARK: - Cache Management

    func startCaching(assets: [PHAsset], size: CGSize) {
        imageManager.startCachingImages(for: assets, targetSize: size, contentMode: .aspectFill, options: nil)
    }

    func stopCaching(assets: [PHAsset], size: CGSize) {
        imageManager.stopCachingImages(for: assets, targetSize: size, contentMode: .aspectFill, options: nil)
    }

    func stopAllCaching() {
        imageManager.stopCachingImagesForAllAssets()
    }
}

/// Single-shot continuation for one thumbnail request.
///
/// The request can finish in the PhotoKit handler, be cancelled from another thread, or never call
/// back at all; all three paths have to resume exactly once.
private final class ThumbnailContinuation: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<NSImage?, Never>?
    private var finished = false

    func attach(_ continuation: CheckedContinuation<NSImage?, Never>) {
        lock.lock()
        if finished {
            lock.unlock()
            continuation.resume(returning: nil)
            return
        }
        self.continuation = continuation
        lock.unlock()
    }

    var isFinished: Bool {
        lock.lock()
        defer { lock.unlock() }
        return finished
    }

    func finish(_ image: NSImage?) {
        lock.lock()
        guard !finished, let continuation else {
            lock.unlock()
            return
        }
        finished = true
        self.continuation = nil
        lock.unlock()
        continuation.resume(returning: image)
    }
}
