import CryptoKit
import Foundation
import IOKit
import Security

/// The Immich server address and API key, as entered by the user.
struct ServerCredentials: Codable, Equatable {
    var serverURL: String
    var apiKey: String

    var isEmpty: Bool {
        serverURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

/// Encrypted on-disk credential store.
///
/// Layout: `credentials.enc` (0600) holds JSON `{ v, salt, payload }`, where `payload` is the
/// AES-256-GCM sealed box of `ServerCredentials` authenticated against a fixed string.
///
/// Version 3 (current) derives the wrapping key from a random 32-byte secret in `credentials.key`
/// (0600, next to this file) combined with the machine-bound material. So one file on its own is
/// useless: `credentials.enc` alone cannot be opened even by another process, and the pair cannot be
/// opened on another Mac.
///
/// It deliberately does NOT use the login Keychain. A self-signed app's Keychain item is bound to its
/// code signature, and every rebuild gets a new one — macOS then stops the app at launch behind a
/// "wants to access your keychain" prompt. A mechanism that blocks startup after each update is not
/// protection, it is an outage. A future Developer ID build with a keychain access group could move
/// the secret into the Keychain without that cost.
///
/// v1 (machine-derived) and v2 (keychain-held secret) files are still readable and are re-wrapped as
/// v3 on the first successful load.
final class CredentialStore {
    static let shared = CredentialStore()

    struct Envelope {
        var version: Int
        var salt: Data
        var payload: Data
    }

    private let lock = NSLock()
    private let fileURL: URL
    private let keychainService: String
    private let keychainAccount = "wrapping-key"
    private let currentVersion = 3

    /// Random 32-byte secret; 0600, next to the encrypted file.
    private var secretFileURL: URL {
        fileURL.deletingLastPathComponent().appendingPathComponent("credentials.key")
    }

    private init() {
        // Same directory the ledger uses, so backups and the data folder stay together.
        fileURL = AppPaths.file("credentials.enc")
        keychainService = (Bundle.main.bundleIdentifier ?? "com.immicloud.app") + ".credentials"
    }

    /// Test seam: a file and keychain service that do not collide with the real ones.
    init(fileURL: URL, keychainService: String) {
        self.fileURL = fileURL
        self.keychainService = keychainService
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
        try saveLocked(credentials)
    }

    func delete() {
        lock.lock()
        defer { lock.unlock() }
        try? FileManager.default.removeItem(at: fileURL)
        try? FileManager.default.removeItem(at: secretFileURL)
        deleteKeychainSecret()
    }

    // MARK: - Reading

    private func loadLocked() -> ServerCredentials? {
        guard let envelope = readEnvelope() else { return nil }

        switch envelope.version {
        case currentVersion:
            guard let secret = try? fileSecret() else {
                log("The credential key file is missing — re-enter the API key.")
                return nil
            }
            do {
                let clear = try open(envelope, using: key(from: secret, salt: envelope.salt))
                return try JSONDecoder().decode(ServerCredentials.self, from: clear)
            } catch {
                log("Stored credentials could not be decrypted: \(error.localizedDescription)")
                return nil
            }

        case 2:
            // Keychain-held secret (one release only). Read it once, re-wrap as v3, drop the item.
            guard let secret = readKeychainSecret() else {
                log("Credentials were wrapped with a keychain item that is gone — re-enter the API key.")
                return nil
            }
            do {
                let clear = try open(envelope, using: keyV2(from: secret, salt: envelope.salt))
                let credentials = try JSONDecoder().decode(ServerCredentials.self, from: clear)
                if (try? saveLocked(credentials)) != nil {
                    log("Migrated stored credentials off the keychain.")
                    deleteKeychainSecret()
                }
                return credentials
            } catch {
                log("Stored credentials could not be decrypted: \(error.localizedDescription)")
                return nil
            }

        case 1:
            // Legacy machine-derived file: readable here, then re-wrapped with a keychain secret.
            do {
                let clear = try open(envelope, using: legacyKey(salt: envelope.salt))
                let credentials = try JSONDecoder().decode(ServerCredentials.self, from: clear)
                if (try? saveLocked(credentials)) != nil {
                    log("Migrated stored credentials to the keychain-backed format.")
                }
                return credentials
            } catch {
                log("Stored credentials could not be decrypted on this Mac — re-enter them in Settings.")
                return nil
            }

        default:
            log("Stored credentials use an unknown format (v\(envelope.version)).")
            return nil
        }
    }

    private func readEnvelope() -> Envelope? {
        guard let data = try? Data(contentsOf: fileURL),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let payloadText = object["payload"] as? String,
              let payload = Data(base64Encoded: payloadText) else { return nil }

        let version = (object["v"] as? Int) ?? 1
        let salt = (object["salt"] as? String).flatMap { Data(base64Encoded: $0) } ?? Data()
        return Envelope(version: version, salt: salt, payload: payload)
    }

    // MARK: - Writing

    private func saveLocked(_ credentials: ServerCredentials) throws {
        let salt = Self.randomSalt()
        let plaintext = try JSONEncoder().encode(credentials)

        guard let secret = try? fileSecret() else {
            // The key file lives next to the credentials file; if it cannot be written, the file
            // system is broken in a way the user should hear about.
            throw AppError.keychainError("Could not create the credential key file")
        }
        let sealed = try seal(plaintext, using: key(from: secret, salt: salt))
        try write(Envelope(version: currentVersion, salt: salt, payload: sealed))
    }

    private func write(_ envelope: Envelope) throws {
        let object: [String: Any] = [
            "v": envelope.version,
            "salt": envelope.salt.base64EncodedString(),
            "payload": envelope.payload.base64EncodedString()
        ]
        let data = try JSONSerialization.data(withJSONObject: object, options: [])

        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        // Created 0600 from the start: `Data.write` follows the process umask, so the old code had
        // a window where the payload sat in a world-readable file until chmod ran.
        let temporaryURL = directory.appendingPathComponent(".credentials.enc.\(UUID().uuidString)")
        guard FileManager.default.createFile(
            atPath: temporaryURL.path,
            contents: data,
            attributes: [.posixPermissions: 0o600]
        ) else {
            throw AppError.keychainError("Could not write the credentials file")
        }
        do {
            _ = try FileManager.default.replaceItemAt(fileURL, withItemAt: temporaryURL)
        } catch {
            try? FileManager.default.removeItem(at: temporaryURL)
            throw error
        }
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }

    // MARK: - Crypto

    private static let aad = Data("ImmiCloud.credentials.v3".utf8)
    private static let aadV2 = Data("ImmiCloud.credentials.v2".utf8)

    private func seal(_ plaintext: Data, using key: SymmetricKey) throws -> Data {
        guard let combined = try AES.GCM.seal(
            plaintext,
            using: key,
            authenticating: Self.aad
        ).combined else {
            throw AppError.keychainError("Failed to encrypt credentials")
        }
        return combined
    }

    private func open(_ envelope: Envelope, using key: SymmetricKey) throws -> Data {
        let box = try AES.GCM.SealedBox(combined: envelope.payload)
        switch envelope.version {
        case 1:
            // v1 was sealed without AAD.
            return try AES.GCM.open(box, using: key)
        case 2:
            return try AES.GCM.open(box, using: key, authenticating: Self.aadV2)
        default:
            return try AES.GCM.open(box, using: key, authenticating: Self.aad)
        }
    }

    /// v3: the secret file *and* this machine both go into the key material.
    private func key(from secret: Data, salt: Data) -> SymmetricKey {
        let material = SHA256.hash(data: secret + Data(Self.machineSecret().utf8))
        return HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: Data(material)),
            salt: salt,
            info: Data("ImmiCloud.credentials.v3".utf8),
            outputByteCount: 32
        )
    }

    /// v2: the secret alone (it used to be in the keychain).
    private func keyV2(from secret: Data, salt: Data) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: SHA256.hash(data: secret)),
            salt: salt,
            info: Data("ImmiCloud.credentials.v2".utf8),
            outputByteCount: 32
        )
    }

    /// Version 1 derivation: machine-bound material, no secret.
    private func legacyKey(salt: Data) -> SymmetricKey {
        let material = SHA256.hash(data: Data(Self.machineSecret().utf8))
        return HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: Data(material)),
            salt: salt,
            info: Data("ImmiCloud.credentials.v1".utf8),
            outputByteCount: 32
        )
    }

    // MARK: - Keychain

    /// The 32-byte secret, created on first use and kept 0600 beside the encrypted file.
    private func fileSecret() throws -> Data {
        if let existing = try? Data(contentsOf: secretFileURL), existing.count >= 32 {
            return existing
        }
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw AppError.keychainError("Could not generate a credential key")
        }
        let secret = Data(bytes)
        let directory = secretFileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        guard FileManager.default.createFile(
            atPath: secretFileURL.path,
            contents: secret,
            attributes: [.posixPermissions: 0o600]
        ) else {
            throw AppError.keychainError("Could not write the credential key file")
        }
        return secret
    }

    private func readKeychainSecret() -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data, !data.isEmpty else { return nil }
        return data
    }

    private func deleteKeychainSecret() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount
        ]
        SecItemDelete(query as CFDictionary)
    }

    // MARK: - Helpers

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

    private func log(_ message: String) {
        Task { @MainActor in
            AppLogger.shared.error(message, category: "Credentials")
        }
    }
}
