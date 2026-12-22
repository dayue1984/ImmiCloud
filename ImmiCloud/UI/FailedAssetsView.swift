import SwiftUI

/// The list behind the dashboard's "Failed" tile: what failed, why, and the two things that can be
/// done about it.
///
/// Without this, the tile was a dead end — a number the user could see but not act on, and rows
/// that stayed failed for ever once their asset had left the library.
struct FailedAssetsView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss

    @State private var isWorking = false

    private var records: [LedgerRecord] { appState.failedRecords }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()

            if records.isEmpty {
                emptyState
            } else {
                list
            }

            Divider()
            footer
        }
        .frame(minWidth: 640, minHeight: 400)
        .task { await appState.loadFailedRecords() }
    }

    // MARK: - Sections

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(T("Failed Uploads"))
                .font(.title2.bold())
            Text(T("These assets could not be uploaded. Retrying is worth a try when the server or the network was down; if the item no longer exists in the photo library it cannot be retried at all."))
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(20)
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "checkmark.circle")
                .font(.system(size: 34))
                .foregroundStyle(.green)
            Text(T("Nothing has failed"))
                .font(.headline)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(40)
    }

    private var list: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(records, id: \.localAssetId) { record in
                    row(record)
                    Divider()
                }
            }
        }
        .frame(maxHeight: .infinity)
    }

    private func row(_ record: LedgerRecord) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: record.mediaType == MediaType.video.rawValue ? "video" : "photo")
                .foregroundStyle(.secondary)
                .frame(width: 18)

            VStack(alignment: .leading, spacing: 3) {
                if let date = record.creationDate {
                    Text(date, format: .dateTime.year().month().day().hour().minute())
                        .font(.body.monospacedDigit())
                } else {
                    Text(record.localAssetId)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }

                Text(record.errorMessage ?? T("No details recorded"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 12)

            if record.uploadAttemptCount > 0 {
                Text(String(format: T("%d attempts"), record.uploadAttemptCount))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Text(String(format: T("%d failed"), records.count))
                .font(.callout)
                .foregroundStyle(.secondary)

            Spacer()

            Button(T("Ignore All")) {
                Task {
                    isWorking = true
                    await appState.ignoreFailedAssets()
                    isWorking = false
                    dismiss()
                }
            }
            .disabled(records.isEmpty || isWorking)

            Button(T("Retry All")) {
                Task {
                    isWorking = true
                    await appState.retryFailedAssets()
                    isWorking = false
                    dismiss()
                }
            }
            .keyboardShortcut(.defaultAction)
            .disabled(records.isEmpty || isWorking || appState.isSyncing)
            .help(T("Put every failed asset back in the queue and start a sync"))

            Button(T("Close")) { dismiss() }
        }
        .padding(16)
    }
}
