import AppKit
import Photos

/// Bounded, shared cache for list and detail thumbnails.
///
/// Thumbnails used to be written into `AppState.scannedAssets`, which has no eviction path:
/// walking the 28.8k-asset preview accumulated ~57 KB per row for the lifetime of the
/// process (≈1.6 GB for a full library) and every insert forced SwiftUI to diff a
/// 28,812-element array. The model now holds no images at all — rows keep their own copy
/// while they are on screen — and this cache keeps the last few hundred so scrolling back
/// does not hit PhotoKit again.
@MainActor
final class ThumbnailCache {
    static let shared = ThumbnailCache()

    /// One size for every caller (list rows downscale themselves) so an asset has exactly
    /// one cache entry. 120×120 RGBA ≈ 57 KB: 200 entries ≈ 11 MB, which is a couple of screens
    /// of rows. The old 600/48 MB ceiling made this cache the largest block in a 60 MB process,
    /// and at 48 rows a screen it was holding images nobody would scroll back to.
    static let thumbnailSize = CGSize(width: 120, height: 120)
    private static let countLimit = 200
    private static let totalCostLimit = 16 * 1024 * 1024

    private let cache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = ThumbnailCache.countLimit
        cache.totalCostLimit = ThumbnailCache.totalCostLimit
        return cache
    }()

    private init() {}

    func image(for localAssetId: String) -> NSImage? {
        cache.object(forKey: localAssetId as NSString)
    }

    /// Cached thumbnail, or one freshly requested from PhotoKit.
    /// Safe to call from every visible row: the second call for the same id hits the cache.
    func thumbnail(for localAssetId: String) async -> NSImage? {
        if let cached = image(for: localAssetId) { return cached }
        guard let phAsset = PHAsset.fetchAssets(withLocalIdentifiers: [localAssetId], options: nil).firstObject,
              let image = await PhotoLibraryService.shared.requestThumbnail(for: phAsset, size: Self.thumbnailSize)
        else { return nil }
        store(image, for: localAssetId)
        return image
    }

    func store(_ image: NSImage, for localAssetId: String) {
        let bytes = Int(image.size.width * image.size.height * 4)
        cache.setObject(image, forKey: localAssetId as NSString, cost: max(bytes, 1))
    }

    /// Called after a rescan so a re-imported asset cannot serve a stale image.
    func removeAll() {
        cache.removeAllObjects()
    }
}
