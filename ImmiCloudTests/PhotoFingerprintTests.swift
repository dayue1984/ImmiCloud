import XCTest
@testable import ImmiCloud

/// The upload path was reworked for 1.0.0 so videos never sit in RAM: they are streamed
/// to a temp file and hashed/uploaded from disk. These tests pin the hashing and
/// materialisation contract that path depends on.
final class PhotoFingerprintTests: XCTestCase {

    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("FingerprintTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    func testStreamingHashMatchesInMemoryHash() throws {
        // Bigger than the 4 MB read chunk so the loop actually iterates.
        var bytes = Data(count: 9 * 1024 * 1024)
        bytes.withUnsafeMutableBytes { buffer in
            for index in stride(from: 0, to: buffer.count, by: 4096) {
                buffer[index] = UInt8(truncatingIfNeeded: index)
            }
        }
        let url = tempDir.appendingPathComponent("chunked.bin")
        try bytes.write(to: url)

        XCTAssertEqual(try PhotoFingerprint.generate(fromFileAt: url),
                       PhotoFingerprint.generate(from: bytes),
                       "Chunked SHA-256 must equal the one-shot hash")
        XCTAssertEqual(try PhotoFingerprint.immichChecksum(fromFileAt: url),
                       PhotoFingerprint.immichChecksum(from: bytes),
                       "Chunked SHA-1 must equal the one-shot checksum")
    }

    func testMaterializedAssetReadsFileSizeAndCleansUp() throws {
        let bytes = Data(repeating: 0x41, count: 12_345)
        let url = tempDir.appendingPathComponent("video.mov")
        try bytes.write(to: url)

        let asset = PhotoLibraryService.MaterializedAsset(
            data: nil,
            fileURL: url,
            filename: "video.mov",
            uniformTypeIdentifier: "com.apple.quicktime-movie"
        )
        XCTAssertEqual(asset.size, 12_345, "Size must come from the file when there are no bytes in memory")
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))

        asset.cleanup()
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path),
                       "cleanup() must remove the temp file, or large videos leak disk space")
    }

    func testMaterializedAssetPrefersInMemorySize() {
        let asset = PhotoLibraryService.MaterializedAsset(
            data: Data(repeating: 0, count: 99),
            fileURL: nil,
            filename: "photo.heic",
            uniformTypeIdentifier: "public.heic"
        )
        XCTAssertEqual(asset.size, 99)
        asset.cleanup() // no-op, must not crash
    }
}
