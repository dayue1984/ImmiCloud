import Foundation

struct AppConfig: Codable {
    var serverURL: String = ""
    var startDate: Date? = nil
    var isDryRun: Bool = true
    var syncIntervalMinutes: Int = 60

    // Phase 1: Retry & Concurrent Uploads
    var retryEnabled: Bool = true
    var maxRetries: Int = 3
    var concurrentUploadCount: Int = 3

    // Phase 2: Automatic Scheduled Sync
    var autoSyncEnabled: Bool = false

    // Phase 4: Filtering & Onboarding
    var filterConfig: FilterConfig = FilterConfig()
    var onboardingComplete: Bool = false

    // v2.1.0: Custom Database Location & Snapshots
    var customDatabasePath: String? = nil  // nil = use default ~/Library/Application Support/
    var snapshotsEnabled: Bool = true

    // Menu bar icon visibility
    var hideMenuBarIcon: Bool = false

    // v2.6.0: Wake Photos before sync
    var wakePhotosBeforeSync: Bool = false
    var photosWakeDelay: Int = 60  // seconds

    // v1.0.6: Run syncs in a separate process (see SyncWorkerMain); the UI process stays small.
    var syncInWorker: Bool = true

    init() {}

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        serverURL = try container.decodeIfPresent(String.self, forKey: .serverURL) ?? ""
        startDate = try container.decodeIfPresent(Date.self, forKey: .startDate)
        isDryRun = try container.decodeIfPresent(Bool.self, forKey: .isDryRun) ?? true
        syncIntervalMinutes = try container.decodeIfPresent(Int.self, forKey: .syncIntervalMinutes) ?? 60
        retryEnabled = try container.decodeIfPresent(Bool.self, forKey: .retryEnabled) ?? true
        maxRetries = try container.decodeIfPresent(Int.self, forKey: .maxRetries) ?? 3
        concurrentUploadCount = try container.decodeIfPresent(Int.self, forKey: .concurrentUploadCount) ?? 3
        autoSyncEnabled = try container.decodeIfPresent(Bool.self, forKey: .autoSyncEnabled) ?? false
        filterConfig = try container.decodeIfPresent(FilterConfig.self, forKey: .filterConfig) ?? FilterConfig()
        onboardingComplete = try container.decodeIfPresent(Bool.self, forKey: .onboardingComplete) ?? false
        hideMenuBarIcon = try container.decodeIfPresent(Bool.self, forKey: .hideMenuBarIcon) ?? false
        customDatabasePath = try container.decodeIfPresent(String.self, forKey: .customDatabasePath)
        snapshotsEnabled = try container.decodeIfPresent(Bool.self, forKey: .snapshotsEnabled) ?? true
        wakePhotosBeforeSync = try container.decodeIfPresent(Bool.self, forKey: .wakePhotosBeforeSync) ?? false
        photosWakeDelay = try container.decodeIfPresent(Int.self, forKey: .photosWakeDelay) ?? 60
        syncInWorker = try container.decodeIfPresent(Bool.self, forKey: .syncInWorker) ?? true
    }

    // MARK: - Persistence

    static var configURL: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = AppPaths.dataDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("config.json")
    }

    static func load() -> AppConfig {
        guard let data = try? Data(contentsOf: configURL) else {
            return AppConfig()
        }
        do {
            return try JSONDecoder().decode(AppConfig.self, from: data)
        } catch {
            // Falling back to a blank config silently pointed the app at the default
            // ledger path, which looked exactly like "all my sync history vanished".
            // Keep a copy of the unreadable file and salvage what still parses.
            let stamp = Int(Date().timeIntervalSince1970)
            let backup = configURL.appendingPathExtension("corrupt-\(stamp)")
            try? FileManager.default.copyItem(at: configURL, to: backup)
            // Not AppLogger here: load() also runs off the main actor (LedgerStore, tests).
            NSLog("[ImmiCloud] config.json could not be decoded (%@). Salvaged what was readable; original kept as %@.",
                  error.localizedDescription, backup.lastPathComponent)
            return lenientDecode(from: data)
        }
    }

    /// Field-by-field salvage for a partially corrupt config. The important thing to
    /// preserve is `customDatabasePath`: losing it silently switches to another database.
    private static func lenientDecode(from data: Data) -> AppConfig {
        var config = AppConfig()
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return config
        }
        if let value = object["serverURL"] as? String { config.serverURL = value }
        if let value = object["isDryRun"] as? Bool { config.isDryRun = value }
        if let value = object["autoSyncEnabled"] as? Bool { config.autoSyncEnabled = value }
        if let value = object["syncIntervalMinutes"] as? Int { config.syncIntervalMinutes = value }
        if let value = object["concurrentUploadCount"] as? Int { config.concurrentUploadCount = value }
        if let value = object["onboardingComplete"] as? Bool { config.onboardingComplete = value }
        if let value = object["hideMenuBarIcon"] as? Bool { config.hideMenuBarIcon = value }
        if let value = object["wakePhotosBeforeSync"] as? Bool { config.wakePhotosBeforeSync = value }
        if let value = object["photosWakeDelay"] as? Int { config.photosWakeDelay = value }
        if let value = object["customDatabasePath"] as? String { config.customDatabasePath = value }
        if let value = object["filterConfig"] as? [String: Any],
           let raw = try? JSONSerialization.data(withJSONObject: value),
           let filter = try? JSONDecoder().decode(FilterConfig.self, from: raw) {
            config.filterConfig = filter
        }
        return config
    }

    /// Coalesced write. `save()` is called from `AppState.config`'s `didSet`, which fires on
    /// every keystroke and every slider tick — dragging the interval slider used to rewrite
    /// and fsync the JSON file dozens of times. Writes are now merged over 400 ms;
    /// `flushPendingSave()` covers termination.
    func save() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .prettyPrinted
        guard let data = try? encoder.encode(self) else { return }
        AppConfig.scheduleWrite(data)
    }

    /// Immediate write, bypassing the coalescing window.
    func saveNow() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .prettyPrinted
        guard let data = try? encoder.encode(self) else { return }
        AppConfig.writeNow(data)
    }

    private static let writeQueue = DispatchQueue(label: "com.immicloud.config-write", qos: .utility)
    nonisolated(unsafe) private static var pendingWrite: DispatchWorkItem?
    nonisolated(unsafe) private static var pendingData: Data?
    private static let lock = NSLock()

    private static func scheduleWrite(_ data: Data) {
        let item = DispatchWorkItem { writeNow(data) }
        lock.lock()
        pendingWrite?.cancel()
        pendingWrite = item
        pendingData = data
        lock.unlock()
        writeQueue.asyncAfter(deadline: .now() + 0.4, execute: item)
    }

    private static func writeNow(_ data: Data) {
        try? data.write(to: configURL, options: .atomic)
        cacheLock.lock()
        cachedStamp = nil
        cacheLock.unlock()
    }

    /// Runs any queued write synchronously. Called from `applicationWillTerminate` so a
    /// setting changed in the last instant before quit is not lost.
    static func flushPendingSave() {
        lock.lock()
        let data = pendingData
        pendingData = nil
        pendingWrite?.cancel()
        pendingWrite = nil
        lock.unlock()
        if let data {
            writeNow(data)
        }
    }

    /// `AppConfig.load()` decodes the whole JSON file. `LedgerStore.databaseURL` is read on
    /// every database access, so the decode is memoised against the file's mtime + size.
    nonisolated(unsafe) private static var cachedConfig: AppConfig?
    nonisolated(unsafe) private static var cachedStamp: String?
    private static let cacheLock = NSLock()

    static func loadCached() -> AppConfig {
        let attributes = try? FileManager.default.attributesOfItem(atPath: configURL.path)
        let stamp = "\((attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)-\((attributes?[.size] as? Int) ?? 0)"
        cacheLock.lock()
        if let cachedConfig, cachedStamp == stamp {
            cacheLock.unlock()
            return cachedConfig
        }
        cacheLock.unlock()

        let config = load()
        cacheLock.lock()
        cachedConfig = config
        cachedStamp = stamp
        cacheLock.unlock()
        return config
    }
}
