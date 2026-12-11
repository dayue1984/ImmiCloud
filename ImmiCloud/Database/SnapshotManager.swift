import Foundation

/// Information about a database snapshot.
struct SnapshotInfo: Identifiable {
    let url: URL
    let date: Date
    let size: Int64

    var id: URL { url }

    var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
    }

    var formattedDate: String {
        Self.dateFormatter.string(from: date)
    }

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f
    }()
}

/// Manages automatic database snapshots with retention policy.
/// - Keeps 2 most recent hourly snapshots
/// - Keeps 1 daily snapshot (from a different calendar day)
@MainActor
final class SnapshotManager {
    static let shared = SnapshotManager()

    private var timer: Timer?
    private let snapshotInterval: TimeInterval = 3600 // 1 hour

    var snapshotsDirectory: URL {
        // Keep snapshots next to the database that is actually in use, custom path included.
        LedgerStore.databaseURL.deletingLastPathComponent().appendingPathComponent("snapshots", isDirectory: true)
    }

    private init() {}

    // MARK: - Lifecycle

    func start() {
        createSnapshotsDirectory()

        // Create initial snapshot
        Task { await self.createSnapshot() }

        // Schedule hourly snapshots
        timer = Timer.scheduledTimer(withTimeInterval: snapshotInterval, repeats: true) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in await self.createSnapshot() }
        }

        AppLogger.shared.info("SnapshotManager started (hourly snapshots enabled)", category: "Snapshot")
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        AppLogger.shared.info("SnapshotManager stopped", category: "Snapshot")
    }

    // MARK: - Snapshot Operations

    private func createSnapshotsDirectory() {
        try? FileManager.default.createDirectory(at: snapshotsDirectory, withIntermediateDirectories: true)
    }

    func createSnapshot() async {
        do {
            // 1. Checkpoint WAL to ensure all data is in the main file
            try await LedgerStore.shared.checkpoint(truncate: true)

            // 2. Generate snapshot filename with timestamp
            let timestamp = Self.filenameFormatter.string(from: Date())
            let snapshotName = "ledger-\(timestamp).sqlite"
            let snapshotURL = snapshotsDirectory.appendingPathComponent(snapshotName)

            // 3. Copy the database file
            let sourceURL = LedgerStore.databaseURL
            guard FileManager.default.fileExists(atPath: sourceURL.path) else {
                AppLogger.shared.warning("Cannot create snapshot: database file not found", category: "Snapshot")
                return
            }

            // Copying a 100 MB+ database on the main actor froze the UI every hour.
            try await Task.detached(priority: .utility) {
                // Two launches in the same second can pick the same filename; replace
                // instead of failing with "item already exists".
                try? FileManager.default.removeItem(at: snapshotURL)
                try FileManager.default.copyItem(at: sourceURL, to: snapshotURL)
                // copyItem carries the source file's timestamps over. Without restamping,
                // a fresh snapshot looks like the oldest one and pruneSnapshots() deletes
                // the backup it just made.
                try? FileManager.default.setAttributes(
                    [.creationDate: Date(), .modificationDate: Date()],
                    ofItemAtPath: snapshotURL.path
                )
            }.value

            AppLogger.shared.info("Created snapshot: \(snapshotName)", category: "Snapshot")

            // 4. Prune old snapshots
            pruneSnapshots()
        } catch {
            AppLogger.shared.error("Failed to create snapshot: \(error.localizedDescription)", category: "Snapshot")
        }
    }

    func pruneSnapshots() {
        let snapshots = listSnapshots().sorted { $0.date > $1.date }
        guard snapshots.count > 3 else { return } // Need more than 3 to prune

        // Keep 2 most recent hourly snapshots
        var toKeep: Set<URL> = []
        let hourlyToKeep = Array(snapshots.prefix(2))
        for snapshot in hourlyToKeep {
            toKeep.insert(snapshot.url)
        }

        // Keep 1 daily snapshot from a different calendar day
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())

        for snapshot in snapshots {
            let snapshotDay = calendar.startOfDay(for: snapshot.date)
            if snapshotDay < today && !toKeep.contains(snapshot.url) {
                // This is from a previous day and not already kept
                toKeep.insert(snapshot.url)
                break
            }
        }

        // Delete snapshots not in the keep set
        for snapshot in snapshots where !toKeep.contains(snapshot.url) {
            do {
                try FileManager.default.removeItem(at: snapshot.url)
                AppLogger.shared.info("Pruned old snapshot: \(snapshot.url.lastPathComponent)", category: "Snapshot")
            } catch {
                AppLogger.shared.error("Failed to prune snapshot: \(error.localizedDescription)", category: "Snapshot")
            }
        }
    }

    /// Parses "ledger-2026-12-10_171505" (and the pre-restore variant) back into a date.
    private static func dateFromFileName(_ name: String) -> Date? {
        guard let range = name.range(of: #"\d{4}-\d{2}-\d{2}_\d{6}"#, options: .regularExpression)
        else { return nil }
        return filenameFormatter.date(from: String(name[range]))
    }

    func listSnapshots() -> [SnapshotInfo] {
        createSnapshotsDirectory()

        guard let contents = try? FileManager.default.contentsOfDirectory(
            at: snapshotsDirectory,
            includingPropertiesForKeys: [.fileSizeKey, .creationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        return contents.compactMap { url -> SnapshotInfo? in
            guard url.pathExtension == "sqlite",
                  url.lastPathComponent.hasPrefix("ledger-") else { return nil }

            let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
            let size = (attributes?[.size] as? Int64) ?? 0
            // The filename carries the moment the snapshot was taken; file dates can
            // be inherited from the database being copied.
            let date = Self.dateFromFileName(url.deletingPathExtension().lastPathComponent)
                ?? (attributes?[.creationDate] as? Date)
                ?? Date.distantPast

            return SnapshotInfo(url: url, date: date, size: size)
        }.sorted { $0.date > $1.date }
    }

    func restoreSnapshot(_ snapshot: SnapshotInfo) async throws {
        // 1. Validate snapshot exists
        guard FileManager.default.fileExists(atPath: snapshot.url.path) else {
            throw AppError.snapshotRestoreFailed("Snapshot file not found")
        }

        // 2. Create pre-restore backup of current database
        let backupTimestamp = Self.filenameFormatter.string(from: Date())
        let backupName = "ledger-pre-restore-\(backupTimestamp).sqlite"
        let backupURL = snapshotsDirectory.appendingPathComponent(backupName)

        let currentURL = LedgerStore.databaseURL
        if FileManager.default.fileExists(atPath: currentURL.path) {
            try await LedgerStore.shared.checkpoint(truncate: true)
            let source = currentURL
            let destination = backupURL
            try await Task.detached(priority: .userInitiated) {
                try FileManager.default.copyItem(at: source, to: destination)
            }.value
            AppLogger.shared.info("Created pre-restore backup: \(backupName)", category: "Snapshot")
        }

        // 3. Replace current database with snapshot.
        // Close the queue first: replacing the file under an open connection leaves SQLite
        // writing into an unlinked inode, and everything afterwards silently disappears.
        await LedgerStore.shared.closeDatabase()

        let dbDir = currentURL.deletingLastPathComponent()
        let filesToReplace = ["ledger.sqlite-wal", "ledger.sqlite-shm", "ledger.sqlite"]
        let snapshotURL = snapshot.url
        do {
            try await Task.detached(priority: .userInitiated) {
                for file in filesToReplace {
                    let dest = dbDir.appendingPathComponent(file)
                    try? FileManager.default.removeItem(at: dest)
                }
                try FileManager.default.copyItem(at: snapshotURL, to: currentURL)
            }.value
            try await LedgerStore.shared.reopenDatabase()
        } catch {
            try? await LedgerStore.shared.reopenDatabase()
            throw AppError.snapshotRestoreFailed(error.localizedDescription)
        }

        AppLogger.shared.info("Restored snapshot: \(snapshot.url.lastPathComponent)", category: "Snapshot")
    }

    func deleteSnapshot(_ snapshot: SnapshotInfo) throws {
        try FileManager.default.removeItem(at: snapshot.url)
        AppLogger.shared.info("Deleted snapshot: \(snapshot.url.lastPathComponent)", category: "Snapshot")
    }

    // MARK: - Helpers

    private static let filenameFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd_HHmmss"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()
}
