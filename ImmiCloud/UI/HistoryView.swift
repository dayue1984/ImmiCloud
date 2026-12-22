import SwiftUI

struct LedgerRecordsView: View {
    @Environment(AppState.self) private var appState

    /// One page of rows. The list used to load all 34k records into `@State` and filter
    /// them in Swift on every body evaluation; filtering now happens in SQL and the array
    /// grows a page at a time as the user scrolls.
    @State private var records: [LedgerRecord] = []
    @State private var filterStatus: AssetStatus? = nil
    @State private var isLoading = false
    @State private var isLoadingMore = false
    @State private var hasMore = true
    @State private var totalCount = 0
    /// Where the next page starts. Kept separate from `records.count` because the window below
    /// drops rows from the front once the user scrolls deep.
    @State private var nextOffset = 0

    private let pageSize = 200
    /// Rows kept in memory. Scrolling to the end of a 34k-row ledger used to hold every row
    /// (~13 MB); past this window the oldest loaded rows are dropped and can be re-fetched.
    private let windowSize = 2_000

    private var filteredRecords: [LedgerRecord] { records }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(T("Ledger Records"))
                    .font(.headline)
                Spacer()

                Picker(T("Status"), selection: $filterStatus) {
                    Text(T("All")).tag(AssetStatus?.none)
                    Text(T("Uploaded")).tag(AssetStatus?.some(.uploaded))
                    Text(T("Failed")).tag(AssetStatus?.some(.failed))
                    Text(T("Blocked")).tag(AssetStatus?.some(.blocked))
                }
                .frame(width: 120)
                .help(T("Filter records by upload status"))

                Button {
                    Task { await loadRecords() }
                } label: {
                    Label(T("Refresh"), systemImage: "arrow.clockwise")
                }
                .buttonStyle(.bordered)
                .help(T("Reload all records from the ledger database"))
            }
            .padding(24)

            Divider()

            if isLoading {
                Spacer()
                ProgressView("Loading records...")
                Spacer()
            } else if filteredRecords.isEmpty {
                Spacer()
                if records.isEmpty {
                    EmptyStateView(
                        icon: "clock",
                        title: "No Upload History",
                        message: "Completed uploads will appear here with their status and metadata."
                    )
                } else {
                    EmptyStateView(
                        icon: "line.3.horizontal.decrease.circle",
                        title: "No Matching Records",
                        message: "No records match the selected filter."
                    )
                }
                Spacer()
            } else {
                List(records, id: \.localAssetId) { record in
                    HStack(spacing: 12) {
                        statusIcon(for: record.status)

                        VStack(alignment: .leading, spacing: 3) {
                            Text(record.localAssetId)
                                .font(.caption.monospaced())
                                .lineLimit(1)
                            HStack(spacing: 8) {
                                if let date = record.firstUploadedAt {
                                    Label(
                                        date.formatted(date: .abbreviated, time: .shortened),
                                        systemImage: "calendar"
                                    )
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                }
                                Label(
                                    record.mediaType.capitalized,
                                    systemImage: record.mediaType == "video" ? "video" : "photo"
                                )
                                .font(.caption2)
                                .foregroundStyle(.tertiary)

                                if record.uploadAttemptCount > 1 {
                                    Text(String(format: T("%d attempts"), record.uploadAttemptCount))
                                        .font(.caption2)
                                        .foregroundStyle(.orange)
                                }
                            }
                        }

                        Spacer()

                        if let immichId = record.immichAssetId {
                            Text(String(immichId.prefix(8)))
                                .font(.caption2.monospaced())
                                .foregroundStyle(.tertiary)
                        }

                        if let error = record.errorMessage {
                            Text(error)
                                .font(.caption2)
                                .foregroundStyle(.red)
                                .lineLimit(1)
                                .frame(maxWidth: 200, alignment: .trailing)
                                .help(error)
                        }

                        StatusPill(status: AssetStatus(rawValue: record.status) ?? .new)
                    }
                    .padding(.vertical, 2)
                    .onAppear {
                        Task { await loadMoreIfNeeded(current: record) }
                    }
                }
                .listStyle(.plain)

                HStack {
                    Text(String(format: T("%d of %d records"), records.count, totalCount))
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                    Spacer()
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 6)
            }
        }
        .task {
            await loadRecords()
        }
        .onChange(of: filterStatus) { _, _ in
            Task { await loadRecords() }
        }
    }

    private func loadRecords() async {
        if records.isEmpty { isLoading = true }
        defer { isLoading = false }
        await reloadFirstPage()
    }

    private func reloadFirstPage() async {
        do {
            let page = try await fetchPage(offset: 0)
            records = page
            nextOffset = page.count
            hasMore = page.count == pageSize
            totalCount = try await LedgerStore.shared.countRecords(status: filterStatus)
        } catch {
            AppLogger.shared.error("Failed to load history: \(ErrorText.describe(error))", category: "History")
            records = []
            hasMore = false
            totalCount = 0
        }
    }

    private func loadMoreIfNeeded(current record: LedgerRecord) async {
        guard hasMore, !isLoadingMore, record.localAssetId == records.last?.localAssetId else { return }
        isLoadingMore = true
        defer { isLoadingMore = false }
        do {
            let next = try await fetchPage(offset: nextOffset)
            records.append(contentsOf: next)
            nextOffset += next.count
            if records.count > windowSize {
                records.removeFirst(records.count - windowSize)
            }
            hasMore = next.count == pageSize
        } catch {
            AppLogger.shared.error("Failed to load more history: \(ErrorText.describe(error))", category: "History")
            hasMore = false
        }
    }

    private func fetchPage(offset: Int) async throws -> [LedgerRecord] {
        if let status = filterStatus {
            return try await LedgerStore.shared.records(withStatus: status, limit: pageSize, offset: offset)
        }
        return try await LedgerStore.shared.allRecords(limit: pageSize, offset: offset)
    }

    private func statusIcon(for status: String) -> some View {
        Image(systemName: iconName(for: status))
            .font(.caption)
            .foregroundStyle(colorForStatus(status))
            .frame(width: 16)
    }

    private func iconName(for status: String) -> String {
        switch AssetStatus(rawValue: status) {
        case .uploaded: return "checkmark.circle.fill"
        case .failed: return "xmark.circle.fill"
        case .blocked: return "hand.raised.fill"
        case .ignored: return "eye.slash.fill"
        case .new, .none: return "circle"
        }
    }

    private func colorForStatus(_ status: String) -> Color {
        switch AssetStatus(rawValue: status) {
        case .uploaded: return .green
        case .failed: return .red
        case .blocked: return .orange
        case .ignored: return .gray
        case .new, .none: return .blue
        }
    }
}
