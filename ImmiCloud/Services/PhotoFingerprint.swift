import Foundation
import CryptoKit

struct PhotoFingerprint {
    /// Ledger identity: lowercase hex SHA-256 of the asset bytes.
    static func generate(from data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Streaming variant. Videos can be several gigabytes, and `Data(contentsOf:)`
    /// would have to hold the whole file in memory just to hash it.
    static func generate(fromFileAt url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 4 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Immich's asset checksum: base64 of the SHA-1 of the original file bytes.
    /// Stored next to each uploaded asset so the server diff can compare real values
    /// instead of assuming everything matches.
    static func immichChecksum(from data: Data) -> String {
        let digest = Insecure.SHA1.hash(data: data)
        return Data(digest).base64EncodedString()
    }

    static func immichChecksum(fromFileAt url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = Insecure.SHA1()
        while let chunk = try handle.read(upToCount: 4 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return Data(hasher.finalize()).base64EncodedString()
    }
}
