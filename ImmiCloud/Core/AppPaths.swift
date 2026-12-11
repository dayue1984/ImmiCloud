import Foundation

/// Single source of truth for where ImmiCloud keeps its files.
///
/// Earlier builds (and the upstream project) used `Application Support/ImmiCloud`.
/// The first launch of 1.0.0 moves that folder to `Application Support/ImmiCloud`, so the
/// ledger, config, snapshots and encrypted credentials carry over without user action.
enum AppPaths {
    /// Folder inside Application Support used by this build.
    static let folderName = "ImmiCloud"
    /// Folder used by upstream builds up to 2.7.2. MUST keep the upstream name —
    /// otherwise an upgrade from Immich-iCloud starts with an empty ledger and
    /// re-uploads the whole library.
    static let legacyFolderName = "Immich-iCloud"

    static var applicationSupport: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    }

    /// `~/Library/Application Support/ImmiCloud` — migrated from the legacy folder on first use.
    ///
    /// Two overrides exist, and both matter:
    /// - `IMMICLOUD_DATA_DIR` lets a build be pointed at a scratch directory.
    /// - Under XCTest the directory is redirected to a temp folder. The suite changes settings
    ///   (sync interval, dry run) and `AppConfig` persists on every change, so running the tests
    ///   used to rewrite the *installed* app's config.json — the sync interval flip-flopped
    ///   between the user's value and the test fixture's 60 minutes depending on who ran last.
    static let dataDirectory: URL = {
        let environment = ProcessInfo.processInfo.environment
        if let override = environment["IMMICLOUD_DATA_DIR"], !override.isEmpty {
            let url = URL(fileURLWithPath: override, isDirectory: true)
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        }
        if environment["XCTestConfigurationFilePath"] != nil {
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("ImmiCloudTests-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        }

        let target = applicationSupport.appendingPathComponent(folderName, isDirectory: true)
        let legacy = applicationSupport.appendingPathComponent(legacyFolderName, isDirectory: true)
        migrateIfNeeded(from: legacy, to: target)
        return target
    }()

    /// Path of a file inside the data directory, creating the directory if required.
    static func file(_ name: String) -> URL {
        let dir = dataDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent(name)
    }

    private static func migrateIfNeeded(from legacy: URL, to target: URL) {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: target.path),
              fm.fileExists(atPath: legacy.path) else { return }

        do {
            try fm.createDirectory(at: applicationSupport, withIntermediateDirectories: true)
            // A same-volume move keeps permissions and is instant; fall back to a copy if the
            // legacy folder lives on another volume or is locked.
            try fm.moveItem(at: legacy, to: target)
        } catch {
            do {
                try fm.copyItem(at: legacy, to: target)
            } catch {
                // Leave the legacy folder untouched and let the app start with a fresh store.
                NSLog("ImmiCloud: could not migrate data folder: \(error.localizedDescription)")
            }
        }
    }
}
