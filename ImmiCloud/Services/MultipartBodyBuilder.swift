import Foundation

/// Builds a `multipart/form-data` body on disk instead of in memory.
///
/// The video path needs this: a 4 GB clip used to be copied into a `Data` for the
/// multipart envelope and then again by URLSession, i.e. three times its size in RAM.
/// Here the envelope is a file that URLSession streams with `uploadTask(fromFile:)`.
enum MultipartBodyBuilder {

    struct FilePart {
        let fieldName: String
        let fileName: String
        let mimeType: String
    }

    /// - Parameters:
    ///   - fields: plain text form fields, written in order.
    ///   - file: the binary part (always last, which is what Immich expects).
    ///   - sourceURL: file whose bytes are copied in 4 MB chunks.
    ///   - destinationURL: body file to create/overwrite.
    /// - Returns: number of bytes written.
    @discardableResult
    static func build(
        boundary: String,
        fields: [(name: String, value: String)],
        file: FilePart,
        sourceURL: URL,
        destinationURL: URL
    ) throws -> Int64 {
        try? FileManager.default.removeItem(at: destinationURL)
        guard FileManager.default.createFile(atPath: destinationURL.path, contents: nil) else {
            throw MultipartBodyError.cannotCreateFile
        }

        let output = try FileHandle(forWritingTo: destinationURL)
        defer { try? output.close() }

        var written: Int64 = 0
        func write(_ chunk: Data) throws {
            try output.write(contentsOf: chunk)
            written += Int64(chunk.count)
        }

        for field in fields {
            var header = Data()
            header.append("--\(boundary)\r\n".data(using: .utf8)!)
            header.append("Content-Disposition: form-data; name=\"\(field.name)\"\r\n\r\n".data(using: .utf8)!)
            header.append("\(field.value)\r\n".data(using: .utf8)!)
            try write(header)
        }

        var fileHeader = Data()
        fileHeader.append("--\(boundary)\r\n".data(using: .utf8)!)
        fileHeader.append(
            "Content-Disposition: form-data; name=\"\(file.fieldName)\"; filename=\"\(file.fileName)\"\r\n"
                .data(using: .utf8)!
        )
        fileHeader.append("Content-Type: \(file.mimeType)\r\n\r\n".data(using: .utf8)!)
        try write(fileHeader)

        let input = try FileHandle(forReadingFrom: sourceURL)
        defer { try? input.close() }
        while let chunk = try input.read(upToCount: 4 << 20), !chunk.isEmpty {
            try write(chunk)
        }

        try write(Data("\r\n--\(boundary)--\r\n".utf8))
        return written
    }
}

enum MultipartBodyError: LocalizedError {
    case cannotCreateFile

    var errorDescription: String? {
        switch self {
        case .cannotCreateFile:
            return "Could not create the temporary upload body"
        }
    }
}
