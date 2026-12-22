import SwiftUI
import Photos

struct SelectiveSyncView: View {
    @Environment(AppState.self) private var appState
    @State private var assets: [PHAsset] = []
    @State private var selectedIds: Set<String> = []
    @State private var isLoading = false
    @State private var showOnlySelected = false
    /// What the grid draws. Computed when the selection or the toggle changes, not on every body
    /// evaluation: with "Show Selected Only" on that was a 28.8k-element filter per click.
    @State private var visibleAssets: [PHAsset] = []

    private let gridColumns = [
        GridItem(.adaptive(minimum: 100, maximum: 120), spacing: 8)
    ]

    private func rebuildVisible() {
        visibleAssets = showOnlySelected
            ? assets.filter { selectedIds.contains($0.localIdentifier) }
            : assets
    }

    var body: some View {
        VStack(spacing: 0) {
            // Toolbar
            toolbar
                .padding()
                .background(.bar)

            Divider()

            // Asset grid
            if isLoading {
                ProgressView("Loading assets...")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if assets.isEmpty {
                emptyState
            } else {
                assetGrid
            }
        }
        .task {
            await loadAssets()
            await loadSelectedIds()
        }
        .onChange(of: showOnlySelected) { _, _ in rebuildVisible() }
        .onChange(of: selectedIds) { _, _ in
            if showOnlySelected { rebuildVisible() }
        }
        .onDisappear {
            // The whole library as PHAsset proxies is ~5 MB plus PhotoKit handles; nothing here
            // needs to outlive the tab.
            assets = []
            visibleAssets = []
        }
    }

    // MARK: - Toolbar

    private var toolbar: some View {
        HStack(spacing: 12) {
            Text(T("Selective Sync"))
                .font(.headline)

            selectionStateLabel

            Spacer()

            Toggle(T("Show Selected Only"), isOn: $showOnlySelected)
                .toggleStyle(.checkbox)
                .help(T("Filter to show only assets you've selected for sync"))

            Divider()
                .frame(height: 20)

            Text(String(format: T("%d selected"), selectedIds.count))
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .help(T("Number of assets currently selected for selective sync"))

            Button(T("Select All Visible")) {
                selectAllVisible()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help(T("Add all currently visible assets to your selection"))

            Button(T("Clear Selection")) {
                clearSelection()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(selectedIds.isEmpty)
            .help(T("Remove all assets from your selection"))

            Button {
                Task { await loadAssets() }
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help(T("Refresh asset list"))
        }
    }

    // MARK: - Empty State

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "photo.on.rectangle.angled")
                .font(.system(size: 48))
                .foregroundStyle(.secondary)
            Text(T("No Assets Found"))
                .font(.headline)
            Text(T("Scan your Photos library to see assets here."))
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Button(T("Scan Library")) {
                Task { await loadAssets() }
            }
            .buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Asset Grid

    private var assetGrid: some View {
        ScrollView {
            LazyVGrid(columns: gridColumns, spacing: 8) {
                ForEach(visibleAssets, id: \.localIdentifier) { asset in
                    AssetThumbnailCell(
                        asset: asset,
                        isSelected: selectedIds.contains(asset.localIdentifier),
                        onToggle: { toggleSelection(asset) },
                        onLoadThumbnail: { await loadThumbnail(for: asset) }
                    )
                }
            }
            .padding()
        }
    }

    // MARK: - Actions

    private func toggleSelection(_ asset: PHAsset) {
        let id = asset.localIdentifier
        Task {
            do {
                if selectedIds.contains(id) {
                    selectedIds.remove(id)
                    try await LedgerStore.shared.removeFromSelection(localAssetId: id)
                } else {
                    selectedIds.insert(id)
                    try await LedgerStore.shared.addToSelection(localAssetId: id)
                }
                await appState.refreshSelectionCount()
            } catch {
                AppLogger.shared.error("Failed to update selection: \(ErrorText.describe(error))", category: "UI")
            }
        }
    }

    private func selectAllVisible() {
        let visibleIds = visibleAssets.map { $0.localIdentifier }
        Task {
            do {
                try await LedgerStore.shared.addToSelection(localAssetIds: visibleIds)
                selectedIds.formUnion(visibleIds)
                await appState.refreshSelectionCount()
            } catch {
                AppLogger.shared.error("Failed to select all: \(ErrorText.describe(error))", category: "UI")
            }
        }
    }

    private func clearSelection() {
        Task {
            do {
                try await LedgerStore.shared.clearSelection()
                selectedIds.removeAll()
                await appState.refreshSelectionCount()
            } catch {
                AppLogger.shared.error("Failed to clear selection: \(ErrorText.describe(error))", category: "UI")
            }
        }
    }

    /// A selection that the sync mode does not read is worse than no selection at all: it looks
    /// like it is doing something.
    private var selectionStateLabel: some View {
        Group {
            switch appState.config.filterConfig.syncMode {
            case .selectiveOnly, .combined:
                Label(T("Selection is in effect"), systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            case .filterBased:
                HStack(spacing: 6) {
                    Label(T("Not used by sync yet"), systemImage: "exclamationmark.circle")
                        .foregroundStyle(.orange)
                    Button(T("Sync only selected")) {
                        appState.config.filterConfig.syncMode = .selectiveOnly
                        AppLogger.shared.info("Sync scope switched to selective", category: "Config")
                    }
                    .buttonStyle(.link)
                }
            }
        }
        .font(.caption)
    }

    // MARK: - Data Loading

    private func loadAssets() async {
        isLoading = true
        defer { isLoading = false }

        let result = await PhotoLibraryService.shared.fetchAssets(
            after: appState.config.startDate,
            filterConfig: appState.config.filterConfig
        )
        assets = result.assets
        rebuildVisible()
    }

    private func loadSelectedIds() async {
        do {
            selectedIds = try await LedgerStore.shared.getSelectedAssetIds()
        } catch {
            AppLogger.shared.error("Failed to load selected IDs: \(ErrorText.describe(error))", category: "UI")
        }
    }

    private func loadThumbnail(for asset: PHAsset) async {
        _ = await ThumbnailCache.shared.thumbnail(for: asset.localIdentifier)
    }
}

// MARK: - Asset Thumbnail Cell

private struct AssetThumbnailCell: View {
    let asset: PHAsset
    let isSelected: Bool

    /// Held only while the cell is alive; the shared cache keeps the last few hundred so
    /// scrolling back does not re-request. The grid used to write into an unbounded
    /// `[String: NSImage]` dictionary that lived as long as the view did.
    @State private var thumbnail: NSImage?
    let onToggle: () -> Void
    let onLoadThumbnail: () async -> Void

    var body: some View {
        Button(action: onToggle) {
            ZStack(alignment: .topTrailing) {
                // Thumbnail
                Group {
                    if let thumbnail {
                        Image(nsImage: thumbnail)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                    } else {
                        Rectangle()
                            .fill(.tertiary)
                            .overlay {
                                Image(systemName: asset.mediaType == .video ? "video" : "photo")
                                    .foregroundStyle(.secondary)
                            }
                    }
                }
                .frame(width: 100, height: 100)
                .clipped()
                .cornerRadius(8)

                // Selection indicator
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.title2)
                    .foregroundStyle(isSelected ? .blue : .white)
                    .shadow(radius: 2)
                    .padding(4)

                // Video duration badge
                if asset.mediaType == .video {
                    HStack(spacing: 2) {
                        Image(systemName: "video.fill")
                            .font(.caption2)
                        Text(formatDuration(asset.duration))
                            .font(.caption2)
                            .monospacedDigit()
                    }
                    .padding(.horizontal, 4)
                    .padding(.vertical, 2)
                    .background(.black.opacity(0.6))
                    .foregroundStyle(.white)
                    .cornerRadius(4)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                    .padding(4)
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(isSelected ? .blue : .clear, lineWidth: 3)
            )
        }
        .buttonStyle(.plain)
        .task {
            guard thumbnail == nil else { return }
            thumbnail = await ThumbnailCache.shared.thumbnail(for: asset.localIdentifier)
        }
    }

    private func formatDuration(_ duration: TimeInterval) -> String {
        let mins = Int(duration / 60)
        let secs = Int(duration.truncatingRemainder(dividingBy: 60))
        return String(format: "%d:%02d", mins, secs)
    }
}
