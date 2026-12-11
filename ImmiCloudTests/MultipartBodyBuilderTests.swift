import XCTest
@testable import ImmiCloud

/// The video upload path assembles its multipart envelope on disk. If the bytes do not
/// match what Immich's parser expects, every video upload fails at the server — so the
/// exact layout is pinned here.
final class MultipartBodyBuilderTests: XCTestCase {

    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MultipartTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    func testBodyMatchesMultipartLayoutExactly() throws {
        let boundary = "BOUND"
        let payload = Data((0..<100_000).map { UInt8($0 % 251) })
        let source = tempDir.appendingPathComponent("clip.mov")
        try payload.write(to: source)
        let destination = tempDir.appendingPathComponent("body.bin")

        let written = try MultipartBodyBuilder.build(
            boundary: boundary,
            fields: [(name: "deviceAssetId", value: "clip.mov"),
                     (name: "deviceId", value: "Immich-iCloud-macOS")],
            file: .init(fieldName: "assetData", fileName: "clip.mov", mimeType: "video/quicktime"),
            sourceURL: source,
            destinationURL: destination
        )

        var expected = Data()
        for field in [(name: "deviceAssetId", value: "clip.mov"),
                      (name: "deviceId", value: "Immich-iCloud-macOS")] {
            expected.append("--\(boundary)\r\n".data(using: .utf8)!)
            expected.append("Content-Disposition: form-data; name=\"\(field.name)\"\r\n\r\n".data(using: .utf8)!)
            expected.append("\(field.value)\r\n".data(using: .utf8)!)
        }
        expected.append("--\(boundary)\r\n".data(using: .utf8)!)
        expected.append(
            "Content-Disposition: form-data; name=\"assetData\"; filename=\"clip.mov\"\r\n".data(using: .utf8)!
        )
        expected.append("Content-Type: video/quicktime\r\n\r\n".data(using: .utf8)!)
        expected.append(payload)
        expected.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)

        let produced = try Data(contentsOf: destination)
        XCTAssertEqual(produced.count, expected.count, "Body length must match the byte-for-byte layout")
        XCTAssertEqual(written, Int64(expected.count), "Reported byte count must match what was written")
        XCTAssertEqual(produced, expected, "Multipart body must match the expected form-data layout")
    }

    func testRebuildOverwritesExistingFile() throws {
        let source = tempDir.appendingPathComponent("a.bin")
        try Data(repeating: 0x41, count: 10).write(to: source)
        let destination = tempDir.appendingPathComponent("body.bin")
        try Data(repeating: 0x42, count: 9_999).write(to: destination)

        try MultipartBodyBuilder.build(
            boundary: "B",
            fields: [],
            file: .init(fieldName: "assetData", fileName: "a.bin", mimeType: "application/octet-stream"),
            sourceURL: source,
            destinationURL: destination
        )

        let produced = try Data(contentsOf: destination)
        XCTAssertFalse(produced.contains(Data(repeating: 0x42, count: 32)),
                       "Leftover bytes from a previous body must be gone")
        XCTAssertTrue(produced.contains(Data(repeating: 0x41, count: 8)),
                      "The source bytes must be in the body")
        XCTAssertEqual(Data(produced.suffix(7)), "--B--\r\n".data(using: .utf8),
                       "Body must end with the closing boundary")
    }
}
