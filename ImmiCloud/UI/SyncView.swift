import SwiftUI

struct SyncView: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        VStack(spacing: 20) {
            if appState.config.isDryRun {
                dryRunBanner
            }

            Text(T("Sync"))
                .font(.largeTitle.bold())
                .frame(maxWidth: .infinity, alignment: .leading)

            if appState.isSyncing {
                syncProgressSection
            } else if appState.syncProgress.phase == .complete {
                completionSection
            } else if appState.syncProgress.phase == .failed {
                failedSection
            } else {
                readySection
            }

            if !appState.isSyncing, let scheduler = appState.syncScheduler, appState.config.autoSyncEnabled {
                autoSyncStatusSection(scheduler: scheduler)
            }

            Spacer()
        }
        .padding(24)
    }

    // MARK: - Dry Run Banner

    private var dryRunBanner: some View {
        DryRunBanner()
    }

    // MARK: - Active Sync Progress

    private var syncProgressSection: some View {
        VStack(spacing: 16) {
            ProgressView(value: appState.syncProgress.progressFraction) {
                HStack {
                    Text(T(appState.syncProgress.phase.rawValue))
                    Spacer()
                    if appState.syncProgress.activeUploadCount > 1 {
                        Text(String(format: T("%d concurrent"), appState.syncProgress.activeUploadCount))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            } currentValueLabel: {
                if let name = appState.syncProgress.currentAssetName {
                    Text("\(appState.syncProgress.processedAssets) / \(appState.syncProgress.totalAssets) — \(name)")
                        .lineLimit(1)
                        .truncationMode(.middle)
                } else {
                    Text("\(appState.syncProgress.processedAssets) / \(appState.syncProgress.totalAssets)")
                }
            }
            .progressViewStyle(.linear)

            HStack {
                Label(String(format: T("%d uploaded"), appState.syncProgress.uploadedAssets), systemImage: "checkmark.circle")
                    .help(T("Assets successfully sent to Immich and recorded in the ledger"))
                Spacer()
                Label(String(format: T("%d skipped"), appState.syncProgress.skippedAssets), systemImage: "forward")
                    .help(T("Assets already in the ledger — not uploaded again"))
                Spacer()
                Label(String(format: T("%d failed"), appState.syncProgress.failedAssets), systemImage: "exclamationmark.triangle")
                    .help(T("Assets that encountered errors — check Logs for details"))
                if appState.syncProgress.retryCount > 0 {
                    Spacer()
                    Label(String(format: T("%d retries"), appState.syncProgress.retryCount), systemImage: "arrow.clockwise")
                        .help(T("Total retry attempts using exponential backoff"))
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)

            Button(T("Cancel Sync")) {
                appState.isSyncing = false
                appState.syncProgress.phase = .idle
                appState.syncProgress.currentAssetName = nil
                AppLogger.shared.warning("Sync cancelled by user", category: "Sync")
            }
            .buttonStyle(.bordered)
            .help(T("Stop the current sync — a checkpoint is saved so you can resume later"))
        }
        .padding()
        .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 12))
    }

    // MARK: - Completion

    private var completionSection: some View {
        VStack(spacing: 16) {
            let p = appState.syncProgress

            HStack(spacing: 12) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.title)
                    .foregroundStyle(.green)
                Text(T("Sync Complete"))
                    .font(.title2.bold())
            }

            HStack(spacing: 16) {
                StatCard(title: T("Uploaded"), value: "\(p.uploadedAssets)", icon: "checkmark.circle.fill", color: .green)
                StatCard(title: T("Skipped"), value: "\(p.skippedAssets)", icon: "forward.fill", color: .blue)
                StatCard(title: T("Failed"), value: "\(p.failedAssets)", icon: "exclamationmark.triangle.fill", color: p.failedAssets > 0 ? .red : .gray)
            }

            if p.retryCount > 0 {
                Text(String(format: T("%d retries performed"), p.retryCount))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            startSyncButton(label: "Sync Again", icon: "arrow.triangle.2.circlepath")
        }
    }

    // MARK: - Failed

    private var failedSection: some View {
        VStack(spacing: 16) {
            HStack(spacing: 12) {
                Image(systemName: "xmark.circle.fill")
                    .font(.title)
                    .foregroundStyle(.red)
                Text(T("Sync Failed"))
                    .font(.title2.bold())
            }

            if appState.photosAccessBlocked {
                Text(T("ImmiCloud cannot read your Photos library. Allow access in System Settings > Privacy & Security > Photos, then retry."))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)

                Button {
                    appState.managePhotoAccess()
                } label: {
                    Label(T("Open Photos Privacy Settings"), systemImage: "lock.shield")
                }
                .buttonStyle(.borderedProminent)
            } else {
                Text(T("Check the Logs tab for details."))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .help(T("Press Cmd+5 to view detailed error logs"))
            }

            startSyncButton(label: "Retry Sync", icon: "arrow.clockwise")
        }
    }

    // MARK: - Ready

    private var readySection: some View {
        VStack(spacing: 16) {
            EmptyStateView(
                icon: "arrow.triangle.2.circlepath",
                title: "Ready to Sync",
                message: appState.hasValidCredentials
                    ? "Press the button below to scan your Photos library and sync new assets to Immich."
                    : "Configure your Immich server credentials in Settings before syncing."
            )

            HStack(spacing: 12) {
                startSyncButton(label: "Start Sync", icon: "play.fill")

                if SyncEngine.hasCheckpoint {
                    Button {
                        Task {
                            let engine = SyncEngine(appState: appState)
                            await engine.startSync(resuming: true)
                        }
                    } label: {
                        Label(T("Resume Previous"), systemImage: "arrow.uturn.forward")
                            .font(.headline)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 8)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .disabled(!appState.hasValidCredentials || appState.isSyncing)
                    .help(T("Continue from the last saved checkpoint — skips already-processed assets"))
                }
            }
        }
    }

    // MARK: - Auto Sync Status

    private func autoSyncStatusSection(scheduler: SyncScheduler) -> some View {
        GroupBox {
            HStack {
                Image(systemName: "clock.arrow.2.circlepath")
                    .foregroundStyle(.blue)
                VStack(alignment: .leading, spacing: 2) {
                    Text(T("Auto-Sync Enabled"))
                        .font(.subheadline.bold())
                    if scheduler.isPaused {
                        Text(T("Paused"))
                            .font(.caption)
                            .foregroundStyle(.orange)
                    } else if let next = scheduler.nextSyncDate {
                        Text(T("Next sync:") + " \(next.formatted(date: .omitted, time: .shortened))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button(T(scheduler.isPaused ? "Resume" : "Pause")) {
                    if scheduler.isPaused {
                        scheduler.resume()
                    } else {
                        scheduler.pause()
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help(T(scheduler.isPaused ? "Resume the automatic sync schedule" : "Temporarily pause automatic syncing without disabling it"))
            }
            .padding(.vertical, 4)
        }
    }

    // MARK: - Shared Start Button

    private func startSyncButton(label: String, icon: String) -> some View {
        Button {
            Task {
                let engine = SyncEngine(appState: appState)
                await engine.startSync()
            }
        } label: {
            Label(T(label), systemImage: icon)
                .font(.headline)
                .padding(.horizontal, 24)
                .padding(.vertical, 8)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
        .disabled(!appState.hasValidCredentials || appState.isSyncing)
        // No .help() on purpose: clicking this button swaps the whole section out from under
        // the pointer, and an open AppKit tooltip whose anchor view disappears is what left a
        // floating help window behind before. The label already says what the button does.
    }
}
