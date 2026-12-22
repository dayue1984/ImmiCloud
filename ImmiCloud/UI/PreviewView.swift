import SwiftUI
import Photos
import AVKit
import AVFoundation

struct PreviewView: View {
    @Environment(AppState.self) private var appState

    @State private var searchText = ""
    @State private var filterType: MediaTypeFilter = .all
    @State private var selectedAssetId: String?

    /// Rebuilt only when the query, the media filter or the library actually changes.
    /// As a computed property this filtered (and lowercased) all 28k filenames on every body
    /// evaluation — including every scroll tick, because the list reads `filteredAssets.count`
    /// in its header too.
    @State private var filteredAssets: [AssetSummary] = []
    /// Selected row looked up by id instead of scanning 28.8k summaries on every body pass.
    @State private var assetIndex: [String: AssetSummary] = [:]
    @State private var filterTask: Task<Void, Never>?

    private func rebuildFiltered(debounce: Bool) {
        filterTask?.cancel()
        filterTask = Task { @MainActor in
            if debounce {
                try? await Task.sleep(nanoseconds: 150_000_000)
            }
            guard !Task.isCancelled else { return }
            let type = filterType
            let query = searchText.trimmingCharacters(in: .whitespaces).lowercased()
            let source = appState.scannedAssets
            if type == .all && query.isEmpty {
                filteredAssets = source
                assetIndex = Dictionary(source.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                return
            }
            let filtered = source.filter { asset in
                if type == .photos && asset.mediaType != .photo { return false }
                if type == .videos && asset.mediaType != .video { return false }
                guard !query.isEmpty else { return true }
                return asset.filename.lowercased().contains(query) ||
                       asset.localAssetId.lowercased().contains(query)
            }
            filteredAssets = filtered
            assetIndex = Dictionary(filtered.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()

            if appState.photosAuthorization == .denied || appState.photosAuthorization == .restricted {
                permissionDeniedView
            } else if appState.scannedAssets.isEmpty && !appState.isScanning {
                emptyView
            } else {
                assetListView
            }
        }
        .task { rebuildFiltered(debounce: false) }
        .onChange(of: searchText) { _, _ in rebuildFiltered(debounce: true) }
        .onChange(of: filterType) { _, _ in rebuildFiltered(debounce: false) }
        .onChange(of: appState.scannedAssets.count) { _, _ in rebuildFiltered(debounce: false) }
        // A row's status can change without the count moving (Never Upload, force re-upload).
        .onChange(of: appState.scanRevision) { _, _ in rebuildFiltered(debounce: false) }
        .onDisappear {
            // ~10 MB of AssetSummary plus the second copy `filteredAssets` pins, for a list that
            // only this tab reads. Scanning again takes milliseconds.
            appState.scannedAssets = []
            filteredAssets = []
            assetIndex = [:]
        }
    }

    // MARK: - Toolbar

    private var toolbar: some View {
        HStack {
            Text(T("Asset Preview"))
                .font(.largeTitle.bold())
            Spacer()

            if !appState.scannedAssets.isEmpty {
                Picker(T("Type"), selection: $filterType) {
                    Text(T("All")).tag(MediaTypeFilter.all)
                    Text(T("Photos")).tag(MediaTypeFilter.photos)
                    Text(T("Videos")).tag(MediaTypeFilter.videos)
                }
                .frame(width: 100)
                .help(T("Filter the asset list by media type"))

                TextField(T("Search..."), text: $searchText)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 180)
                    .help(T("Search by filename or local asset ID"))
            }

            Button {
                Task { await appState.scanPhotosLibrary() }
            } label: {
                if appState.isScanning {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Label(T("Scan Library"), systemImage: "arrow.clockwise")
                }
            }
            .buttonStyle(.bordered)
            .disabled(appState.isScanning)
            .help(T("Enumerate assets from your Photos library using current filter settings"))
        }
        .padding(24)
    }

    // MARK: - Permission Denied

    private var permissionDeniedView: some View {
        VStack(spacing: 16) {
            Spacer()
            EmptyStateView(
                icon: "photo.badge.exclamationmark",
                title: "Photos Access Required",
                message: "ImmiCloud needs access to your Photos library. Grant access in System Settings > Privacy & Security > Photos."
            )
            Button(T("Open System Settings")) {
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Photos")!)
            }
            .buttonStyle(.borderedProminent)
            Spacer()
        }
    }

    // MARK: - Empty State

    private var emptyView: some View {
        VStack(spacing: 16) {
            Spacer()
            if appState.photosAuthorization == .notDetermined {
                EmptyStateView(
                    icon: "photo.on.rectangle",
                    title: "Photos Access Needed",
                    message: "Click 'Scan Library' to request Photos access and scan your library."
                )
            } else {
                EmptyStateView(
                    icon: "photo.on.rectangle",
                    title: "No Assets Scanned",
                    message: "Click 'Scan Library' to enumerate assets from your Photos library."
                )
            }
            Spacer()
        }
    }

    // MARK: - Asset List

    private var assetListView: some View {
        VStack(spacing: 0) {
            // Stats bar
            HStack(spacing: 16) {
                Label(String(format: T("%d total in library"), appState.totalInLibrary), systemImage: "photo.stack")
                    .help(T("Total assets in your Photos library before any filters"))
                if appState.filteredOutCount > 0 {
                    Label(String(format: T("%d before Start Date"), appState.filteredOutCount), systemImage: "calendar.badge.minus")
                        .help(T("Assets excluded because they were created before the Start Date filter"))
                }
                Label(String(format: T("%d shown"), filteredAssets.count), systemImage: "eye")
                    .help(T("Assets currently visible after applying search and type filters"))
                Spacer()

                if appState.isScanning {
                    HStack(spacing: 4) {
                        ProgressView()
                            .controlSize(.small)
                        Text(T("Scanning..."))
                    }
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 24)
            .padding(.vertical, 8)

            Divider()

            // Asset list with detail
            HSplitView {
                List(filteredAssets, selection: $selectedAssetId) { asset in
                    AssetRow(asset: asset)
                        .tag(asset.id)
                }
                .listStyle(.plain)
                .frame(minWidth: 350)

                // Detail panel
                if let selectedId = selectedAssetId,
                   let asset = assetIndex[selectedId] {
                    AssetDetailView(asset: asset)
                        .environment(appState)
                } else {
                    VStack {
                        Spacer()
                        Image(systemName: "sidebar.right")
                            .font(.system(size: 32))
                            .foregroundStyle(.quaternary)
                        Text(T("Select an asset to view details"))
                            .font(.subheadline)
                            .foregroundStyle(.tertiary)
                            .padding(.top, 8)
                        Spacer()
                    }
                    .frame(minWidth: 280)
                }
            }
        }
    }
}

// MARK: - Asset Detail View

struct AssetDetailView: View {
    @Environment(AppState.self) private var appState
    let asset: AssetSummary

    @State private var player: AVPlayer?
    @State private var detailThumbnail: NSImage?
    @State private var isLoadingVideo = false
    @State private var showNeverUploadConfirm = false
    @State private var showForceReUploadConfirm = false

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                // Media display (video player or thumbnail)
                mediaView
                    .frame(height: asset.mediaType == .video ? 300 : nil)
                    .frame(maxHeight: asset.mediaType == .video ? 300 : 250)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .task {
                        guard asset.mediaType != .video, detailThumbnail == nil else { return }
                        detailThumbnail = await ThumbnailCache.shared.thumbnail(for: asset.localAssetId)
                    }

                StatusPill(status: asset.status)

                // File Info
                GroupBox(T("File Info")) {
                    VStack(alignment: .leading, spacing: 6) {
                        metadataRow("Filename", value: asset.filename)
                        metadataRow("Type", value: asset.mediaType.rawValue.capitalized)
                        if let size = asset.formattedFileSize {
                            metadataRow("Size", value: size)
                        }
                        if let res = asset.resolution {
                            metadataRow("Resolution", value: res)
                        }
                        if let dur = asset.formattedDuration {
                            metadataRow("Duration", value: dur)
                        }
                    }
                    .padding(.vertical, 4)
                }

                // Dates
                GroupBox(T("Dates")) {
                    VStack(alignment: .leading, spacing: 6) {
                        if let date = asset.creationDate {
                            metadataRow("Created", value: date.formatted(date: .long, time: .shortened))
                        }
                    }
                    .padding(.vertical, 4)
                }

                // Identifiers
                GroupBox(T("Identifiers")) {
                    VStack(alignment: .leading, spacing: 6) {
                        metadataRow("Local ID", value: asset.localAssetId)
                        if let fp = asset.fingerprint {
                            metadataRow("Fingerprint", value: String(fp.prefix(16)) + "...")
                        }
                        metadataRow("Immich ID", value: asset.immichAssetId ?? "—")
                    }
                    .padding(.vertical, 4)
                }

                // Actions
                GroupBox(T("Actions")) {
                    VStack(spacing: 8) {
                        Button(role: .destructive) {
                            showNeverUploadConfirm = true
                        } label: {
                            Label(T("Never Upload"), systemImage: "xmark.circle")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .disabled(asset.status == .ignored)
                        .help(T("Mark this asset to be permanently skipped during sync"))

                        Button {
                            showForceReUploadConfirm = true
                        } label: {
                            Label(T("Force Re-Upload Now"), systemImage: "arrow.up.circle")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .disabled(appState.isSyncing)
                        .help(appState.isSyncing ? "Cannot re-upload while a sync is in progress" : "Reset this asset and upload it to Immich immediately")
                    }
                    .padding(.vertical, 4)
                }
            }
            .padding(16)
        }
        .frame(minWidth: 280)
        .task(id: asset.id) {
            // Load video player when a video asset is selected
            player?.pause()
            player = nil
            guard asset.mediaType == .video else { return }

            isLoadingVideo = true
            let fetchResult = PHAsset.fetchAssets(withLocalIdentifiers: [asset.localAssetId], options: nil)
            if let phAsset = fetchResult.firstObject,
               let avAsset = await PhotoLibraryService.shared.requestAVAsset(for: phAsset) {
                let item = AVPlayerItem(asset: avAsset)
                player = AVPlayer(playerItem: item)
            }
            isLoadingVideo = false
        }
        .onDisappear {
            player?.pause()
        }
        .confirmationDialog(
            String(format: T("Never Upload \"%@\"?"), asset.filename),
            isPresented: $showNeverUploadConfirm,
            titleVisibility: .visible
        ) {
            Button(T("Never Upload"), role: .destructive) {
                Task { await appState.markNeverUpload(localAssetId: asset.localAssetId) }
            }
            Button(T("Cancel"), role: .cancel) {}
        } message: {
            Text(T("This asset will be skipped during all future syncs. You can undo this by resetting the ledger."))
        }
        .confirmationDialog(
            String(format: T("Force Re-Upload \"%@\"?"), asset.filename),
            isPresented: $showForceReUploadConfirm,
            titleVisibility: .visible
        ) {
            Button(T("Re-Upload Now")) {
                Task { await appState.forceReUpload(localAssetId: asset.localAssetId) }
            }
            Button(T("Cancel"), role: .cancel) {}
        } message: {
            Text(T("The upload record will be reset and this asset will be uploaded to Immich immediately."))
        }
    }

    @ViewBuilder
    private var mediaView: some View {
        if asset.mediaType == .video {
            if let player {
                AVPlayerViewRepresentable(player: player)
            } else if isLoadingVideo {
                Rectangle()
                    .fill(.quaternary)
                    .overlay {
                        ProgressView()
                    }
            } else {
                Rectangle()
                    .fill(.quaternary)
                    .overlay {
                        Image(systemName: "video.fill")
                            .font(.largeTitle)
                            .foregroundStyle(.secondary)
                    }
            }
        } else {
            if let thumb = detailThumbnail {
                Image(nsImage: thumb)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
            } else {
                Rectangle()
                    .fill(.quaternary)
                    .overlay {
                        Image(systemName: "photo")
                            .font(.largeTitle)
                            .foregroundStyle(.secondary)
                    }
            }
        }
    }

    private func metadataRow(_ label: String, value: String) -> some View {
        HStack(alignment: .top) {
            Text(T(label))
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 80, alignment: .trailing)
            Text(value)
                .font(.caption.monospaced())
                .textSelection(.enabled)
            Spacer()
        }
    }
}

// MARK: - AVPlayerView wrapper (avoids _AVKit_SwiftUI crash on macOS 26)

private struct AVPlayerViewRepresentable: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.player = player
        view.controlsStyle = .inline
        return view
    }

    func updateNSView(_ nsView: AVPlayerView, context: Context) {
        nsView.player = player
    }
}

// MARK: - Filter

private enum MediaTypeFilter {
    case all, photos, videos
}
