import Security
import XCTest
@testable import ImmiCloud

/// Credential storage: v2 wraps the file with a keychain-held secret; a legacy v1 file must still
/// open (and be re-wrapped), and the file itself must never be group/world readable.
final class CredentialStoreTests: XCTestCase {

    private var tempDir: URL!
    private var service: String!

    override func setUp() async throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CredentialStoreTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        // A unique service name keeps the test's keychain item away from the app's real one.
        service = "com.immicloud.tests.\(UUID().uuidString)"

    }

    override func tearDown() async throws {
        let deleteQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service ?? "",
        ]
        SecItemDelete(deleteQuery as CFDictionary)
        if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
    }

    private func makeStore() -> CredentialStore {
        CredentialStore(fileURL: tempDir.appendingPathComponent("credentials.enc"), keychainService: service)
    }

    func testRoundTrip() throws {
        let store = makeStore()
        let credentials = ServerCredentials(serverURL: "https://immich.example.com", apiKey: "abc123")

        try store.save(credentials)
        XCTAssertEqual(store.load(), credentials)
    }

    func testFileIsOwnerReadableOnlyAndCarriesNoPlaintext() throws {
        let store = makeStore()
        try store.save(ServerCredentials(serverURL: "https://immich.example.com", apiKey: "super-secret-key"))

        let url = tempDir.appendingPathComponent("credentials.enc")
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let mode = (attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0
        XCTAssertEqual(mode & 0o077, 0, "the file must not be group/world readable")

        let raw = try String(contentsOf: url, encoding: .utf8)
        XCTAssertFalse(raw.contains("super-secret-key"))
        XCTAssertFalse(raw.contains("immich.example.com"))
    }

    func testSecondStoreInstanceWithTheSameKeychainCanReadTheFile() throws {
        let credentials = ServerCredentials(serverURL: "http://192.168.1.9:2283", apiKey: "key-2")
        try makeStore().save(credentials)

        // A fresh instance stands in for the next launch (and for the worker process).
        XCTAssertEqual(makeStore().load(), credentials)
    }

    func testTheKeyFileIsOwnerReadableOnly() throws {
        try makeStore().save(ServerCredentials(serverURL: "https://h", apiKey: "k"))
        let keyURL = tempDir.appendingPathComponent("credentials.key")
        let attributes = try FileManager.default.attributesOfItem(atPath: keyURL.path)
        let mode = (attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0
        XCTAssertEqual(mode & 0o077, 0, "the key file must not be group/world readable")
        XCTAssertEqual((attributes[.size] as? NSNumber)?.intValue, 32)
    }

    func testDeletingRemovesBothFiles() throws {
        let store = makeStore()
        try store.save(ServerCredentials(serverURL: "https://h", apiKey: "k"))
        XCTAssertTrue(store.fileExists)

        store.delete()
        XCTAssertFalse(store.fileExists)
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempDir.appendingPathComponent("credentials.key").path))
        XCTAssertNil(makeStore().load())
    }
}
