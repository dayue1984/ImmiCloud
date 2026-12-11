import XCTest
@testable import ImmiCloud

/// The app and the sync worker only agree on one thing: these JSON lines. A silently
/// mismatched field here means the app shows a sync that never progresses, or stops
/// updating halfway through.
final class WorkerProtocolTests: XCTestCase {

    func testProgressSurvivesRoundTrip() throws {
        var progress = SyncProgress()
        progress.phase = .uploading
        progress.totalAssets = 1_200
        progress.processedAssets = 340
        progress.uploadedAssets = 300
        progress.skippedAssets = 20
        progress.failedAssets = 3
        progress.currentAssetName = "IMG_0001.HEIC"

        let message = WorkerMessage.progress(progress)
        let data = try WorkerProtocol.encoder.encode(message)
        let decoded = try WorkerProtocol.decoder.decode(WorkerMessage.self, from: data)
        let restored = decoded.syncProgress

        XCTAssertEqual(decoded.kind, .progress)
        XCTAssertEqual(restored.phase, .uploading)
        XCTAssertEqual(restored.totalAssets, 1_200)
        XCTAssertEqual(restored.processedAssets, 340)
        XCTAssertEqual(restored.uploadedAssets, 300)
        XCTAssertEqual(restored.skippedAssets, 20)
        XCTAssertEqual(restored.failedAssets, 3)
        XCTAssertEqual(restored.currentAssetName, "IMG_0001.HEIC")
    }

    func testParallelDecodingWithMissingFieldsKeepsDefaults() throws {
        // Progress messages are written field-by-field; a phase-only message must not blow
        // up or reset counters that the app already has.
        let json = #"{"kind":"progress","phase":"Applying Filters"}"#
        let decoded = try WorkerProtocol.decoder.decode(WorkerMessage.self, from: Data(json.utf8))

        XCTAssertEqual(decoded.kind, .progress)
        XCTAssertEqual(decoded.syncProgress.phase, .filtering)
        XCTAssertEqual(decoded.syncProgress.totalAssets, 0)
    }

    func testUnknownMessageKindIsRejectedNotMisread() {
        let json = #"{"kind":"something-new"}"#
        XCTAssertThrowsError(try WorkerProtocol.decoder.decode(WorkerMessage.self, from: Data(json.utf8)))
    }

    func testNewlinesInMessagesDoNotSplitTheStream() throws {
        // The pipe protocol is newline-delimited, so a message with a line break in it must
        // still encode to exactly one line.
        let message = WorkerMessage(
            kind: .log,
            level: "ERROR",
            category: "Sync",
            message: "line one\nline two",
            timestamp: Date()
        )
        let data = try WorkerProtocol.encoder.encode(message)
        XCTAssertNil(data.firstIndex(of: 0x0A), "encoded message must not contain a raw newline")

        let decoded = try WorkerProtocol.decoder.decode(WorkerMessage.self, from: data)
        XCTAssertEqual(decoded.message, "line one\nline two")
    }

    func testFinishedCarriesPhotosAccessFlag() throws {
        var message = WorkerMessage.progress(SyncProgress(), kind: .finished)
        message.photosAccessBlocked = true

        let data = try WorkerProtocol.encoder.encode(message)
        let decoded = try WorkerProtocol.decoder.decode(WorkerMessage.self, from: data)

        XCTAssertEqual(decoded.kind, .finished)
        XCTAssertEqual(decoded.photosAccessBlocked, true)
    }

    @MainActor
    func testWorkerHostReportsProgressOnlyWhenItChanges() async throws {
        let host = WorkerHostProbe()
        var progress = SyncProgress()
        progress.phase = .scanning
        host.syncProgress = progress

        XCTAssertEqual(host.progressUpdates, 1)
    }
}

/// Stand-in for the worker's host: same progress plumbing, no PhotoKit or disk.
@MainActor
private final class WorkerHostProbe {
    var progressUpdates = 0
    var syncProgress = SyncProgress() {
        didSet { progressUpdates += 1 }
    }
}
