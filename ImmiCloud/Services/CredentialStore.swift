import CryptoKit
import Foundation
import IOKit

/// The Immich server address and API key, as entered by the user.
struct ServerCredentials: Codable, Equatable {
    var serverURL: String
    var apiKey: String

    var isEmpty: Bool {
        serverURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

/// Encrypted on-disk credential store — no macOS Keychain, no authorization prompts.
///
/// Layout: `credentials.enc` (0600) holds JSON `{ v, salt, payload }` where
/// `payload` is the AES-256-GCM sealed box of `ServerCredentials`.
///
/// The wrapping key is derived with HKDF-SHA256 from this Mac's hardware UUID,
/// the login user name, the bundle identifier and a random per-file salt. So the
/// file is useless if copied to another machine or another user account, and the
/// API key never appears in plain text on disk.
final class CredentialStore {
    static let shared = CredentialStore()

    private let lock = NSLock()
    private let fileURL: URL
    private let version = 1

    private init() {
        // Same directory the ledger uses, so backups and the data folder stay together.
        fileURL = AppPaths.file("credentials.enc")
    }

    // MARK: - Public API

    var fileExists: Bool {
        FileManager.default.fileExists(atPath: fileURL.path)
    }

    func load() -> ServerCredentials? {
        lock.lock()
        defer { lock.unlock() }
        return loadLocked()
    }

    func save(_ credentials: ServerCredentials) throws {
        lock.lock()
        defer { lock.unlock() }

        let salt = Self.randomSalt()
        let key = deriveKey(salt: salt)
        let payload = try JSONEncoder().encode(credentials)
        guard let sealed = try AES.GCM.seal(payload, using: key).combined else {
            throw AppError.keychainError("Failed to encrypt credentials")
        }

        let envelope: [String: Any] = [
            "v": version,
            "salt": salt.base64EncodedString(),
            "payload": sealed.base64EncodedString()
        ]
        let data = try JSONSerialization.data(withJSONObject: envelope, options: [])

        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: fileURL, options: [.atomic])
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: fileURL.path
        )
    }

    func delete() {
        lock.lock()
        defer { lock.unlock() }
        try? FileManager.default.removeItem(at: fileURL)
    }

    // MARK: - Internals

    private func loadLocked() -> ServerCredentials? {
        guard let data = try? Data(contentsOf: fileURL),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let saltText = object["salt"] as? String,
              let payloadText = object["payload"] as? String,
              let salt = Data(base64Encoded: saltText),
              let sealedBox = Data(base64Encoded: payloadText)
        else { return nil }

        do {
            let box = try AES.GCM.SealedBox(combined: sealedBox)
            let clear = try AES.GCM.open(box, using: deriveKey(salt: salt))
            return try JSONDecoder().decode(ServerCredentials.self, from: clear)
        } catch {
            Task { @MainActor in
                AppLogger.shared.error(
                    "Stored credentials could not be decrypted on this Mac — re-enter them in Settings.",
                    category: "Credentials"
                )
            }
            return nil
        }
    }

    private func deriveKey(salt: Data) -> SymmetricKey {
        let secret = Data(Self.machineSecret().utf8)
        let material = SHA256.hash(data: secret)
        return HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: Data(material)),
            salt: salt,
            info: Data("ImmiCloud.credentials.v1".utf8),
            outputByteCount: 32
        )
    }

    /// Machine- and user-bound material: hardware UUID + login name + bundle id.
    private static func machineSecret() -> String {
        let uuid = hardwareUUID()
        let user = NSUserName()
        let bundle = Bundle.main.bundleIdentifier ?? "com.immicloud.app"
        return "\(uuid)|\(user)|\(bundle)|ImmiCloud"
    }

    private static func hardwareUUID() -> String {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        guard service != 0 else { return "no-platform-uuid" }
        defer { IOObjectRelease(service) }
        let value = IORegistryEntryCreateCFProperty(
            service, "IOPlatformUUID" as CFString, kCFAllocatorDefault, 0
        )?.takeRetainedValue() as? String
        return value ?? "no-platform-uuid"
    }

    private static func randomSalt() -> Data {
        var bytes = [UInt8](repeating: 0, count: 16)
        if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) != errSecSuccess {
            bytes = (0..<16).map { _ in UInt8.random(in: 0...255) }
        }
        return Data(bytes)
    }
}
