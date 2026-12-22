import AppKit
import CryptoKit
import Foundation
import Security

/// Checks the project's GitHub Releases page for a newer build and, when asked, replaces this
/// app with it.
///
/// Why not Sparkle: Sparkle swaps the bundle only without a Gatekeeper prompt when the build is
/// notarised with a Developer ID (this project has neither), and it adds an SPM dependency plus
/// an appcast feed to maintain. GitHub Releases is already the only distribution channel here,
/// so the app reads that API directly.
@MainActor
@Observable
final class UpdateService {
    static let shared = UpdateService()

    static let repository = "dayue1984/ImmiCloud"

    /// SHA-256 of the leaf certificate of the "ImmiCloud Local" signing identity. A downloaded
    /// build is installed only when it carries exactly this certificate: HTTPS proves the bytes
    /// came from GitHub, not that they came from us — a compromised release or a swapped asset
    /// would still arrive over a valid TLS connection. Regenerating the signing identity means
    /// this constant has to change with it.
    static let pinnedCertificateSHA256 = "ba1512261803ba2d47834c73f3b20a485773734d0c91597a4f17bd7240a0c53b"

    static let expectedBundleIdentifier = "com.immicloud.app"

    struct Release: Equatable, Identifiable {
        var id: String { tagName }
        let version: String
        let tagName: String
        let notes: String
        let assetURL: URL
        let assetSize: Int
        let pageURL: URL
    }

    enum Phase: Equatable {
        case idle
        case checking
        case upToDate
        case available(Release)
        case downloading(Release, fraction: Double)
        case installing(Release)
        case failed(String)
    }

    enum UpdateError: LocalizedError {
        case badResponse
        case http(Int)
        case rateLimited
        case noAsset
        case unzipFailed
        case noAppInArchive
        case unsigned
        case unexpectedBundle
        case untrustedSigner

        var errorDescription: String? {
            switch self {
            case .badResponse: return "The release server returned an unexpected response."
            case .http(let code) where code == 403: return "GitHub is rate-limiting requests from this network. Try again later."
            case .http(let code): return "The release server returned HTTP \(code)."
            case .rateLimited: return "GitHub is rate-limiting requests from this network. Try again later."
            case .noAsset: return "That release has no downloadable zip."
            case .unzipFailed: return "The downloaded archive could not be extracted."
            case .noAppInArchive: return "The archive did not contain ImmiCloud.app."
            case .unsigned: return "The downloaded build is not signed."
            case .unexpectedBundle: return "The downloaded build is a different application."
            case .untrustedSigner: return "The downloaded build is not signed by ImmiCloud's certificate."
            }
        }
    }

    var phase: Phase = .idle
    /// Set once per session so the app does not hit the API on every Settings visit.
    private var didCheckThisSession = false

    // MARK: - Checking

    /// `userInitiated == false` only runs the check once per launch.
    func checkForUpdates(userInitiated: Bool = true) async {
        if !userInitiated, didCheckThisSession { return }
        guard phase != .checking else { return }

        didCheckThisSession = true
        phase = .checking
        do {
            guard let release = try await fetchLatestRelease() else {
                phase = .upToDate
                return
            }
            if Self.isNewer(release.version, than: AppVersion.marketing) {
                phase = .available(release)
                AppLogger.shared.info("Update available: \(release.version)", category: "Update")
            } else {
                phase = .upToDate
            }
        } catch {
            phase = .failed(Self.describe(error))
            AppLogger.shared.warning("Update check failed: \(ErrorText.describe(error))", category: "Update")
        }
    }


    /// Same as `ErrorText.describe`, plus the one update error that carries a value (an HTTP code)
    /// so the sentence can still be translated as a whole.
    static func describe(_ error: Error) -> String {
        guard let update = error as? UpdateError else { return ErrorText.describe(error) }
        if case .http(let code) = update, code != 403 {
            return String(format: T("The release server returned HTTP %@."), String(code))
        }
        return ErrorText.describe(error)
    }

    private struct GitHubRelease: Decodable {
        struct Asset: Decodable {
            let name: String
            let browserDownloadURL: URL
            let size: Int

            enum CodingKeys: String, CodingKey {
                case name
                case browserDownloadURL = "browser_download_url"
                case size
            }
        }

        let tagName: String
        let body: String?
        let htmlURL: URL
        let assets: [Asset]

        enum CodingKeys: String, CodingKey {
            case tagName = "tag_name"
            case body
            case htmlURL = "html_url"
            case assets
        }
    }

    /// `nil` means the repository has no published release at all.
    ///
    /// Reads the web redirect (`/releases/latest` → `/releases/tag/vX`) rather than the API:
    /// the unauthenticated API allows 60 requests per hour **per IP**, shared by everyone on the
    /// same NAT, and when it runs out the app gets a 403 that looks like a broken network.
    func fetchLatestRelease() async throws -> Release? {
        guard let tag = try await latestTag() else { return nil }
        let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        let pageURL = URL(string: "https://github.com/\(Self.repository)/releases/tag/\(tag)")!

        let size = await assetSize(tag: tag, version: version)
        if size == nil {
            // The asset is not named the way this app expects — ask the API which file to take.
            if let release = try? await fetchViaAPI(pageURL: pageURL) { return release }
            throw UpdateError.noAsset
        }

        return Release(
            version: version,
            tagName: tag,
            notes: "",
            assetURL: Self.assetURL(tag: tag, version: version),
            assetSize: size ?? 0,
            pageURL: pageURL
        )
    }

    /// Newest published tag, e.g. `v1.0.7`.
    ///
    /// The Atom feed comes first because `/releases/latest` is answered from a CDN cache that can
    /// keep redirecting to a release deleted hours earlier — the app then reports "up to date"
    /// against a version that no longer exists. The feed is tiny, uncached in practice, and also
    /// gives us the order releases were published in.
    private func latestTag() async throws -> String? {
        if let tag = try? await latestTagWithAsset() { return tag }
        return try await latestTagViaRedirect()
    }

    /// Newest tag from the feed that still has a downloadable zip.
    ///
    /// The feed is not pruned when a release is deleted, so the newest entry can point at a version
    /// that no longer exists anywhere. Only a tag whose asset actually answers gets used.
    private func latestTagWithAsset() async throws -> String? {
        // Highest version wins, not the most recently published entry: a backport or a repaired
        // older release would otherwise become "latest" and hide the real new one for ever. The
        // feed also carries pre-releases and hand-made tags, which are not updates.
        let tags = try await tagsFromFeed()
            .filter { Self.isReleaseTag($0) }
            .sorted { Self.isNewer($0, than: $1) }
        for tag in tags {
            let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
            if await assetSize(tag: tag, version: version) != nil { return tag }
        }
        return nil
    }

    /// A tag that names a plain version — `v1.0.12`, `1.2.0`. Pre-release suffixes
    /// (`1.2.0-rc1`), date-style tags and anything else the app cannot order are rejected.
    nonisolated static func isReleaseTag(_ tag: String) -> Bool {
        let trimmed = (tag.hasPrefix("v") || tag.hasPrefix("V")) ? String(tag.dropFirst()) : tag
        guard let first = trimmed.first, first.isNumber else { return false }
        return trimmed.allSatisfy { $0.isNumber || $0 == "." }
    }

    private func tagsFromFeed() async throws -> [String] {
        var request = URLRequest(url: URL(string: "https://github.com/\(Self.repository)/releases.atom")!)
        request.setValue("ImmiCloud/\(AppVersion.marketing) (macOS)", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 20

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else { return [] }
        let body = String(decoding: data, as: UTF8.self)
        return Self.tagsFromFeed(body)
    }

    /// Every `releases/tag/<tag>` link in the feed, newest first, without repeats.
    nonisolated static func tagsFromFeed(_ xml: String) -> [String] {
        let marker = "/releases/tag/"
        var tags: [String] = []
        var rest = Substring(xml)
        while let range = rest.range(of: marker) {
            rest = rest[range.upperBound...]
            let tag = rest.prefix { character in
                character != "\"" && character != "<" && character != "/" && !character.isWhitespace
            }
            if !tag.isEmpty, !tags.contains(String(tag)) { tags.append(String(tag)) }
        }
        return tags
    }

    /// The tag in the final URL after `/releases/latest` redirects, e.g. `v1.0.7`.
    private func latestTagViaRedirect() async throws -> String? {
        let url = URL(string: "https://github.com/\(Self.repository)/releases/latest")!
        var request = URLRequest(url: url)
        request.setValue("ImmiCloud/\(AppVersion.marketing) (macOS)", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 20

        let (_, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw UpdateError.badResponse }
        if http.statusCode == 404 { return nil }
        guard http.statusCode == 200 else {
            throw http.statusCode == 403 ? UpdateError.rateLimited : UpdateError.http(http.statusCode)
        }

        // URLSession follows the redirect itself, so the tag is in the resulting URL. A repo
        // with no releases redirects to `/releases` instead, which has no tag segment.
        let components = (http.url ?? url).pathComponents
        guard let index = components.firstIndex(of: "tag"), index + 1 < components.count else {
            return nil
        }
        return components[index + 1]
    }

    nonisolated static func assetURL(tag: String, version: String) -> URL {
        URL(string: "https://github.com/\(repository)/releases/download/\(tag)/ImmiCloud-\(version).zip")!
    }

    /// `nil` when the conventional asset name is not there.
    private func assetSize(tag: String, version: String) async -> Int? {
        var request = URLRequest(url: Self.assetURL(tag: tag, version: version))
        request.httpMethod = "HEAD"
        request.setValue("ImmiCloud/\(AppVersion.marketing) (macOS)", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 20

        guard let (_, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse,
              http.statusCode == 200 else { return nil }
        return http.value(forHTTPHeaderField: "Content-Length").flatMap(Int.init)
    }

    /// Fallback for releases whose asset is not named `ImmiCloud-<version>.zip`.
    private func fetchViaAPI(pageURL: URL) async throws -> Release? {
        var request = URLRequest(url: URL(string: "https://api.github.com/repos/\(Self.repository)/releases/latest")!)
        request.setValue("ImmiCloud/\(AppVersion.marketing) (macOS)", forHTTPHeaderField: "User-Agent")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 20

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw UpdateError.badResponse }
        if http.statusCode == 404 { return nil }
        if http.statusCode == 403 { throw UpdateError.rateLimited }
        guard http.statusCode == 200 else { throw UpdateError.http(http.statusCode) }

        let payload = try JSONDecoder().decode(GitHubRelease.self, from: data)
        guard let asset = payload.assets.first(where: { $0.name.lowercased().hasSuffix(".zip") }) else {
            return nil
        }
        return Release(
            version: payload.tagName.hasPrefix("v") ? String(payload.tagName.dropFirst()) : payload.tagName,
            tagName: payload.tagName,
            notes: payload.body ?? "",
            assetURL: asset.browserDownloadURL,
            assetSize: asset.size,
            pageURL: pageURL
        )
    }

    /// Dotted-numeric comparison. String comparison would rank 1.0.10 below 1.0.9.
    nonisolated static func isNewer(_ candidate: String, than current: String) -> Bool {
        func numbers(_ version: String) -> [Int] {
            version
                .trimmingCharacters(in: CharacterSet(charactersIn: "vV"))
                .split(separator: "-").first
                .map(String.init)?
                .split(separator: ".")
                .map { Int($0.prefix(while: \.isNumber)) ?? 0 } ?? []
        }

        let new = numbers(candidate)
        let old = numbers(current)
        guard !new.isEmpty else { return false }

        for index in 0..<max(new.count, old.count) {
            let lhs = index < new.count ? new[index] : 0
            let rhs = index < old.count ? old[index] : 0
            if lhs != rhs { return lhs > rhs }
        }
        return false
    }

    // MARK: - Installing

    func install(_ release: Release) async {
        guard !SyncWorkerClient.isRunning else {
            phase = .failed("Stop the sync before installing an update.")
            return
        }

        do {
            phase = .downloading(release, fraction: 0)
            let archive = try await download(release.assetURL)

            let directory = Self.updateDirectory
            try? FileManager.default.removeItem(at: directory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Self.unzip(archive, into: directory)
            try? FileManager.default.removeItem(at: archive)

            let staged = directory.appendingPathComponent("ImmiCloud.app")
            guard FileManager.default.fileExists(atPath: staged.path) else { throw UpdateError.noAppInArchive }
            try Self.verifySignature(of: staged)

            phase = .installing(release)
            AppLogger.shared.info("Installing update \(release.version) from \(release.assetURL.lastPathComponent)", category: "Update")
            try await Self.replaceAndRelaunch(stagedApp: staged)
        } catch {
            phase = .failed(Self.describe(error))
            AppLogger.shared.error("Update failed: \(ErrorText.describe(error))", category: "Update")
        }
    }

    static var updateDirectory: URL {
        let url = AppPaths.file("update")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func download(_ url: URL) async throws -> URL {
        let delegate = DownloadDelegate { [weak self] fraction in
            Task { @MainActor [weak self] in
                guard let self, case .downloading(let release, _) = self.phase else { return }
                self.phase = .downloading(release, fraction: fraction)
            }
        }
        let session = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        return try await withCheckedThrowingContinuation { continuation in
            delegate.continuation = continuation
            session.downloadTask(with: url).resume()
        }
    }

    private static func unzip(_ archive: URL, into directory: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = ["-x", "-k", archive.path, directory.path]
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw UpdateError.unzipFailed }
    }

    /// Certificate pinning, not trust evaluation: the signing identity here is self-signed, so
    /// `SecStaticCodeCheckValidity` would say "untrusted root" for our own builds.
    static func verifySignature(of app: URL) throws {
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &staticCode) == errSecSuccess,
              let staticCode else {
            throw UpdateError.unsigned
        }

        var information: CFDictionary?
        let flags = SecCSFlags(rawValue: kSecCSSigningInformation)
        guard SecCodeCopySigningInformation(staticCode, flags, &information) == errSecSuccess,
              let info = information as? [String: Any] else {
            throw UpdateError.unsigned
        }

        if let identifier = info[kSecCodeInfoIdentifier as String] as? String,
           identifier != expectedBundleIdentifier {
            throw UpdateError.unexpectedBundle
        }

        guard let certificates = info[kSecCodeInfoCertificates as String] as? [SecCertificate],
              let leaf = certificates.first else {
            throw UpdateError.untrustedSigner
        }

        let digest = SHA256.hash(data: SecCertificateCopyData(leaf) as Data)
        let fingerprint = digest.map { String(format: "%02x", $0) }.joined()
        guard fingerprint == pinnedCertificateSHA256 else {
            throw UpdateError.untrustedSigner
        }

        // Knowing who signed it is not the same as knowing the bundle is the one they signed: the
        // signing information is read from the signature blob, which survives someone editing the
        // contents. Validate the code directory against a leaf-pinned requirement too.
        let sha1 = Insecure.SHA1.hash(data: SecCertificateCopyData(leaf) as Data)
            .map { String(format: "%02X", $0) }
            .joined()
        let requirementText = "identifier \"\(expectedBundleIdentifier)\" and certificate leaf = H\"\(sha1)\""
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(requirementText as CFString, [], &requirement) == errSecSuccess,
              let requirement else {
            throw UpdateError.untrustedSigner
        }
        let validity = SecStaticCodeCheckValidity(
            staticCode,
            [SecCSFlags(rawValue: kSecCSCheckAllArchitectures)],
            requirement
        )
        guard validity == errSecSuccess else {
            AppLogger.shared.error("Update bundle failed signature validation: \(validity)", category: "Update")
            throw UpdateError.untrustedSigner
        }
    }

    // MARK: - Swapping the bundle

    /// A process cannot replace the bundle it is running from, so a detached shell script does
    /// it: wait for this pid to disappear, move the old bundle aside, copy the new one in,
    /// relaunch, and put the old one back if the copy fails.
    private static func replaceAndRelaunch(stagedApp: URL) async throws {
        let script = updateDirectory.appendingPathComponent("apply-update.sh")
        try helperScript.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [
            script.path,
            Bundle.main.bundleURL.path,
            stagedApp.path,
            String(ProcessInfo.processInfo.processIdentifier)
        ]
        try process.run()

        // The script polls for our pid; give it time to reach the wait loop before we exit.
        try await Task.sleep(for: .milliseconds(600))
        AppLogger.shared.flush()

        if NSApp != nil {
            NSApp.terminate(nil)
        } else {
            exit(0)
        }
    }

    /// Fixed script — every variable comes from `argv`, nothing is interpolated into the body,
    /// so a path with quotes or spaces cannot turn into another command.
    private static let helperScript = """
    #!/bin/bash
    # Written by ImmiCloud — installs a verified update after the app quits.
    TARGET="$1"
    NEW="$2"
    OLD_PID="$3"
    LOG="$HOME/Library/Application Support/ImmiCloud/logs/update.log"
    mkdir -p "$(dirname "$LOG")"

    log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" >>"$LOG"; }

    log "update script started: target=$TARGET new=$NEW pid=$OLD_PID"

    for _ in $(seq 1 120); do
        kill -0 "$OLD_PID" 2>/dev/null || break
        sleep 0.5
    done
    sleep 1

    BACKUP="$TARGET.previous"
    rm -rf "$BACKUP"
    if ! mv "$TARGET" "$BACKUP"; then
        log "cannot move the current app aside — aborting"
        exit 1
    fi

    if /usr/bin/ditto "$NEW" "$TARGET"; then
        rm -rf "$BACKUP" "$NEW"
        /usr/bin/xattr -cr "$TARGET"
        log "updated to $(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$TARGET/Contents/Info.plist" 2>/dev/null)"
        /usr/bin/open -a "$TARGET"
    else
        log "copy failed — rolling back"
        rm -rf "$TARGET"
        mv "$BACKUP" "$TARGET"
        /usr/bin/open -a "$TARGET"
        exit 1
    fi
    """
}

/// Streams download progress back to the update UI.
private final class DownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let onProgress: (Double) -> Void
    private let lock = NSLock()
    private var finished = false
    var continuation: CheckedContinuation<URL, Error>?

    init(onProgress: @escaping (Double) -> Void) {
        self.onProgress = onProgress
    }

    private func finish(_ result: Result<URL, Error>) {
        lock.lock()
        defer { lock.unlock() }
        guard !finished, let continuation else { return }
        finished = true
        self.continuation = nil
        continuation.resume(with: result)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        // `location` is deleted as soon as this returns, so move it first.
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("ImmiCloud-\(UUID().uuidString).zip")
        do {
            try FileManager.default.moveItem(at: location, to: destination)
            finish(.success(destination))
        } catch {
            finish(.failure(error))
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard totalBytesExpectedToWrite > 0 else { return }
        onProgress(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error { finish(.failure(error)) }
    }
}
