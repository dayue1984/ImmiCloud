import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    @Environment(AppState.self) private var appState

    @State private var editingServerURL: String = ""
    @State private var language: AppLanguage = LanguageManager.shared.language
    @State private var appearance: AppearanceMode = AppearanceManager.shared.mode
    @State private var editingAPIKey: String = ""
    @State private var showingResetAlert = false
    @State private var connectionStatus: ConnectionStatus = .unknown
    @State private var hasUnsavedCredentials = false
    @State private var showStartDate = false
    @State private var statusMessage: String?
    @State private var showSnapshotsSheet = false
    @State private var showRestartRequiredAlert = false
    @State private var pendingDatabasePath: String?
    @State private var updates = UpdateService.shared

    var body: some View {
        @Bindable var appState = appState

        ScrollView {
            VStack(spacing: 20) {
                Text(T("Settings"))
                    .font(.largeTitle.bold())
                    .frame(maxWidth: .infinity, alignment: .leading)

                languageSection
                appearanceSection
                interfaceSection
                serverSection
                syncConfigSection(appState: appState)
                retrySection(appState: appState)
                filteringSection(appState: appState)
                autoSyncSection(appState: appState)
                wakePhotosSection(appState: appState)
                photoAccessSection(appState: appState)
                databaseLocationSection(appState: appState)
                snapshotsSection(appState: appState)
                dataManagementSection
                aboutSection
            }
            .frame(maxWidth: .infinity)
            .padding(24)
        }
        .onAppear {
            editingServerURL = appState.serverURL
            editingAPIKey = appState.apiKey
            showStartDate = appState.config.startDate != nil
        }
    }

    // MARK: - Language

    private var languageSection: some View {
        GroupBox(T("Language")) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 0) {
                    ForEach(AppLanguage.allCases) { lang in
                        Button {
                            language = lang
                            LanguageManager.shared.setLanguage(lang)
                        } label: {
                            Text(lang.nativeName)
                                .font(.system(size: 12, weight: language == lang ? .semibold : .regular))
                                .frame(maxWidth: .infinity, minHeight: 24)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(language == lang ? Color.accentColor : Color.clear)
                        )
                        .foregroundStyle(language == lang ? Color.white : Color.primary)
                    }
                }
                .padding(2)
                .frame(maxWidth: 240)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.primary.opacity(0.08))
                )

                Text(T("Choose the language used across the app. Requires no restart."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 8)
        }
        .onAppear { language = LanguageManager.shared.language }
    }

    // MARK: - Appearance

    private var appearanceSection: some View {
        GroupBox(T("Appearance")) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 0) {
                    ForEach(AppearanceMode.allCases) { mode in
                        Button {
                            appearance = mode
                            AppearanceManager.shared.setMode(mode)
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: mode.symbolName)
                                    .font(.system(size: 11, weight: .medium))
                                Text(mode.title)
                                    .font(.system(size: 12, weight: appearance == mode ? .semibold : .regular))
                            }
                            .frame(maxWidth: .infinity, minHeight: 24)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(appearance == mode ? Color.accentColor : Color.clear)
                        )
                        .foregroundStyle(appearance == mode ? Color.white : Color.primary)
                    }
                }
                .padding(2)
                .frame(maxWidth: 360)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.primary.opacity(0.08))
                )

                Text(T("Choose the appearance of glass surfaces and the rest of the interface. Applies instantly."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 8)
        }
        .onAppear { appearance = AppearanceManager.shared.mode }
    }

    // MARK: - Interface

    private var interfaceSection: some View {
        @Bindable var appState = appState

        return GroupBox(T("Menu Bar")) {
            VStack(alignment: .leading, spacing: 8) {
                // No .help() here on purpose: this toggle removes the status item
                // while the pointer is still over it, and AppKit then leaves the
                // tooltip window floating on screen. The caption carries the text.
                Toggle(T("Hide the menu bar icon"), isOn: $appState.config.hideMenuBarIcon)
                    .onChange(of: appState.config.hideMenuBarIcon) { _, _ in
                        appState.menuBarController?.applyVisibility()
                    }

                Text(T("The icon disappears from the menu bar at once. ImmiCloud keeps running and syncing; open it again from the Dock or Finder. The setting is saved and checked at every launch."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 8)
        }
    }

    // MARK: - Server Configuration

    private var serverSection: some View {
        GroupBox(T("Immich Server")) {
            VStack(alignment: .leading, spacing: 12) {
                LabeledContent(T("Server URL")) {
                    TextField("https://immich.example.com", text: $editingServerURL)
                        .textFieldStyle(.roundedBorder)
                        .frame(maxWidth: 400)
                        .help(T("The full URL of your Immich server, including https:// and port if needed"))
                        .onChange(of: editingServerURL) { _, _ in
                            hasUnsavedCredentials = true
                            connectionStatus = .unknown
                        }
                }

                if appState.usesPlainHTTP {
                    Label(
                        T("This server address is plain HTTP — the API key is sent unencrypted. Use HTTPS if the server is reachable from outside your network."),
                        systemImage: "exclamationmark.triangle.fill"
                    )
                    .font(.caption)
                    .foregroundStyle(.orange)
                }

                LabeledContent(T("API Key")) {
                    SecureField(T("Enter API Key"), text: $editingAPIKey)
                        .textFieldStyle(.roundedBorder)
                        .frame(maxWidth: 400)
                        .help(T("Your Immich API key — generate one in Immich > Account Settings > API Keys"))
                        .onChange(of: editingAPIKey) { _, _ in
                            hasUnsavedCredentials = true
                            connectionStatus = .unknown
                        }
                }

                HStack(spacing: 12) {
                    Button(T("Save Credentials")) {
                        saveCredentials()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!hasUnsavedCredentials)
                    .help(T("Save the server URL and API key — both are stored encrypted on this Mac, no Keychain"))

                    Button(T("Test Connection")) {
                        testConnection()
                    }
                    .buttonStyle(.bordered)
                    .disabled(editingServerURL.isEmpty || editingAPIKey.isEmpty || connectionStatus == .testing)
                    .help(T("Verify the server is reachable and the API key is valid"))

                    connectionStatusLabel
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 8)
        }
    }

    // MARK: - Sync Configuration

    private func syncConfigSection(appState: AppState) -> some View {
        @Bindable var appState = appState

        return GroupBox(T("Sync Configuration")) {
            VStack(alignment: .leading, spacing: 12) {
                // What a sync covers. The Selective Sync screen has always written a selection into
                // the ledger; until this picker existed nothing ever read the mode that uses it.
                Picker(T("What to Sync"), selection: $appState.config.filterConfig.syncMode) {
                    Text(T("Everything that passes the filters"))
                        .tag(FilterConfig.SyncMode.filterBased)
                    Text(T("Only the assets I selected"))
                        .tag(FilterConfig.SyncMode.selectiveOnly)
                    Text(T("My selection, plus everything that passes the filters"))
                        .tag(FilterConfig.SyncMode.combined)
                }
                .pickerStyle(.menu)
                .help(T("\"Only the assets I selected\" ignores the filters below; \"My selection, plus…\" syncs both"))

                // Start Date with enable/disable toggle
                HStack {
                    Toggle(T("Enable Start Date Filter"), isOn: $showStartDate)
                    .help(T("Only sync assets created on or after the specified date"))
                        .onChange(of: showStartDate) { _, enabled in
                            if !enabled {
                                appState.config.startDate = nil
                                AppLogger.shared.info("Start Date filter cleared", category: "Config")
                            } else if appState.config.startDate == nil {
                                appState.config.startDate = Date()
                            }
                        }
                }

                if showStartDate {
                    LabeledContent(T("Start Date")) {
                        DatePicker(
                            "",
                            selection: Binding(
                                get: { appState.config.startDate ?? Date() },
                                set: { newDate in
                                    appState.config.startDate = newDate
                                    AppLogger.shared.info("Start Date set to \(Self.dateFormatter.string(from: newDate))", category: "Config")
                                }
                            ),
                            displayedComponents: .date
                        )
                        .frame(maxWidth: 200)
                    }

                    Text(T("Assets created before this date will be ignored during sync."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Divider()

                Toggle(T("Dry Run (No Uploads)"), isOn: $appState.config.isDryRun)
                    .help(T("Simulate a sync without uploading data or writing to the ledger — safe for previewing"))
                    .onChange(of: appState.config.isDryRun) { _, isDryRun in
                        AppLogger.shared.info("Dry Run \(isDryRun ? "enabled" : "disabled")", category: "Config")
                    }

                if appState.config.isDryRun {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text(T("Dry Run is enabled. No data will be uploaded or written to the ledger."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Divider()

                LabeledContent(T("Sync Interval")) {
                    Picker("", selection: $appState.config.syncIntervalMinutes) {

                        Text(T("15 minutes")).tag(15)
                        Text(T("30 minutes")).tag(30)
                        Text(T("1 hour")).tag(60)
                        Text(T("2 hours")).tag(120)
                        Text(T("6 hours")).tag(360)
                        Text(T("12 hours")).tag(720)
                        Text(T("24 hours")).tag(1440)
                    }
                    .frame(maxWidth: 200)
                    .help(T("How often auto-sync runs — also used for the scheduler countdown"))
                    .onChange(of: appState.config.syncIntervalMinutes) { _, _ in
                        appState.syncScheduler?.restart()
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 8)
        }
    }

    // MARK: - Retry & Concurrency

    private func retrySection(appState: AppState) -> some View {
        @Bindable var appState = appState

        return GroupBox(T("Retry & Performance")) {
            VStack(alignment: .leading, spacing: 12) {
                Toggle(T("Auto-Retry Failed Uploads"), isOn: $appState.config.retryEnabled)
                    .help(T("Automatically retry uploads that fail due to network or server errors"))

                if appState.config.retryEnabled {
                    LabeledContent(T("Max Retries")) {
                        Stepper(
                            "\(appState.config.maxRetries)",
                            value: $appState.config.maxRetries,
                            in: 1...10
                        )
                        .frame(maxWidth: 150)
                        .help(T("Maximum number of retry attempts per asset (1-10)"))
                    }

                    Text(T("Failed uploads will retry with exponential backoff (1s, 2s, 4s... up to 30s)."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Divider()

                LabeledContent(T("Concurrent Uploads")) {
                    Stepper(
                        "\(appState.config.concurrentUploadCount)",
                        value: $appState.config.concurrentUploadCount,
                        in: 1...5
                    )
                    .frame(maxWidth: 150)
                    .help(T("Number of simultaneous uploads (1-5) — higher is faster but uses more bandwidth"))
                }

                Text(T("Number of simultaneous uploads. Higher values upload faster but use more bandwidth."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 8)
        }
    }

    // MARK: - Filtering

    private func filteringSection(appState: AppState) -> some View {
        @Bindable var appState = appState

        return GroupBox(T("Content Filtering")) {
            VStack(alignment: .leading, spacing: 12) {
                LabeledContent(T("Media Type")) {
                    Picker("", selection: $appState.config.filterConfig.mediaTypeFilter) {
                        ForEach(FilterConfig.MediaTypeFilter.allCases, id: \.self) { filter in
                            Text(T(filter.rawValue)).tag(filter)
                        }
                    }
                    .frame(maxWidth: 200)
                }

                Toggle(T("Favorites Only"), isOn: $appState.config.filterConfig.favoritesOnly)
                    .help(T("Only sync assets marked as Favorites in your Photos library"))

                Toggle(T("Exclude Screenshots"), isOn: $appState.config.filterConfig.excludeScreenshots)
                    .help(T("Skip screenshots when syncing to Immich"))

                Divider()

                LabeledContent(T("Album Filter")) {
                    Picker("", selection: $appState.config.filterConfig.albumFilterMode) {
                        ForEach(FilterConfig.AlbumFilterMode.allCases, id: \.self) { mode in
                            Text(T(mode.rawValue)).tag(mode)
                        }
                    }
                    .frame(maxWidth: 200)
                }

                if appState.config.filterConfig.albumFilterMode != .all {
                    AlbumPickerView(mode: appState.config.filterConfig.albumFilterMode)
                }

                if appState.config.filterConfig.hasActiveFilters {
                    HStack(spacing: 6) {
                        Image(systemName: "line.3.horizontal.decrease.circle.fill")
                            .foregroundStyle(.blue)
                        Text(T("Active filters will limit which assets are synced."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 8)
        }
    }

    // MARK: - Auto Sync

    private func autoSyncSection(appState: AppState) -> some View {
        @Bindable var appState = appState

        return GroupBox(T("Automatic Sync")) {
            VStack(alignment: .leading, spacing: 12) {
                Toggle(T("Enable Auto-Sync"), isOn: $appState.config.autoSyncEnabled)
                    .help(T("Automatically sync on a timer, on app launch, and after system wake"))
                    .onChange(of: appState.config.autoSyncEnabled) { _, enabled in
                        if enabled {
                            if appState.syncScheduler == nil {
                                appState.syncScheduler = SyncScheduler(appState: appState)
                            }
                            appState.syncScheduler?.start()
                        } else {
                            appState.syncScheduler?.stop()
                            appState.syncScheduler = nil
                        }
                    }

                if appState.config.autoSyncEnabled {
                    Text(T("Syncs automatically on the configured interval, on app launch, and after system wake."))
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    if let scheduler = appState.syncScheduler, let next = scheduler.nextSyncDate {
                        HStack(spacing: 6) {
                            Image(systemName: "clock")
                                .foregroundStyle(.blue)
                            Text(T("Next sync:") + " " + next.formatted(date: .omitted, time: .shortened))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 8)
        }
    }

    // MARK: - Wake Photos Before Sync

    private func wakePhotosSection(appState: AppState) -> some View {
        @Bindable var appState = appState

        return GroupBox(T("iCloud Photos Wake")) {
            VStack(alignment: .leading, spacing: 12) {
                Toggle(T("Wake Photos Before Each Sync"), isOn: $appState.config.wakePhotosBeforeSync)
                    .help(T("Opens Photos.app silently before syncing so iCloud downloads finish before the scan starts"))

                if appState.config.wakePhotosBeforeSync {
                    LabeledContent(T("Wake Duration")) {
                        Picker("", selection: $appState.config.photosWakeDelay) {
                            Text(T("30 seconds")).tag(30)
                            Text(T("60 seconds")).tag(60)
                            Text(T("90 seconds")).tag(90)
                            Text(T("2 minutes")).tag(120)
                        }
                        .frame(maxWidth: 200)
                        .help(T("How long to keep Photos open before closing it and starting the sync"))
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text(T("Photos.app will be opened hidden and kept running for the chosen duration so iCloud can download new assets. It is then closed automatically — but only if it wasn't already running."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(T("Recommended for always-on Macs (Mac mini, Mac Pro) where Photos is rarely opened manually."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Text(T("Enable this if you run ImmiCloud on a Mac where Photos.app is rarely opened. New iCloud photos won't download unless Photos is running."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 8)
        }
    }

    // MARK: - Photos Access

    private func photoAccessSection(appState: AppState) -> some View {
        GroupBox(T("Photos Access")) {
            VStack(alignment: .leading, spacing: 10) {
                switch appState.photosAuthorization {
                case .authorized:
                    Label(T("Full library access granted."), systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.secondary)
                case .limited:
                    Label(T("Limited access — only the photos you picked are visible."), systemImage: "exclamationmark.triangle.fill")
                    Button(T("Select More Photos…")) {
                        appState.managePhotoAccess()
                    }
                    .help(T("Open the system picker to grant access to more photos"))
                    Text(T("Sync skips everything outside your selection. Add photos here to include them."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                case .denied, .restricted:
                    Label(T("Access denied — sync cannot read your library."), systemImage: "xmark.circle.fill")
                    Button(T("Open System Settings…")) {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Photos") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                default:
                    Label(T("Not requested yet."), systemImage: "questionmark.circle")
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 8)
        }
    }

    // MARK: - Database Location

    private func databaseLocationSection(appState: AppState) -> some View {
        @Bindable var appState = appState

        return GroupBox(T("Database Location")) {
            VStack(alignment: .leading, spacing: 12) {
                LabeledContent(T("Current Location")) {
                    Text(currentDatabasePath)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: 300, alignment: .trailing)
                }

                HStack(spacing: 12) {
                    Button(T("Set Custom Location...")) {
                        selectCustomDatabaseLocation()
                    }
                    .buttonStyle(.bordered)
                    .help(T("Store the database in a cloud-synced folder (Dropbox, iCloud Drive, etc.) for multi-Mac sync"))

                    if appState.config.customDatabasePath != nil {
                        Button(T("Use Default")) {
                            pendingDatabasePath = nil
                            appState.config.customDatabasePath = nil
                            showRestartRequiredAlert = true
                        }
                        .buttonStyle(.bordered)
                        .help(T("Return to the default location in Application Support"))
                    }
                }

                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(T("Changing the database location requires an app restart."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if appState.config.customDatabasePath != nil {
                    HStack(spacing: 6) {
                        Image(systemName: "cloud")
                            .foregroundStyle(.blue)
                        Text(T("Using custom location. Do not use on multiple Macs simultaneously."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 8)
        }
        .alert(T("Restart Required"), isPresented: $showRestartRequiredAlert) {
            Button(T("Quit Now")) {
                NSApplication.shared.terminate(nil)
            }
            Button(T("Later"), role: .cancel) {}
        } message: {
            Text(T("The database location has been changed. Please restart the app for the change to take effect."))
        }
    }

    private var currentDatabasePath: String {
        if let customPath = appState.config.customDatabasePath, !customPath.isEmpty {
            return customPath
        }
        return LedgerStore.databaseDirectoryURL.path
    }

    private func selectCustomDatabaseLocation() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.title = "Select Database Location"
        panel.message = "Choose a folder to store the database. For multi-Mac sync, select a cloud-synced folder like Dropbox or iCloud Drive."
        panel.prompt = "Select"

        guard panel.runModal() == .OK, let url = panel.url else { return }

        // Validate the location is writable
        guard LedgerStore.validateDatabaseLocation(at: url) else {
            statusMessage = "Cannot write to selected folder. Please choose a different location."
            return
        }

        // Check if there's an existing database at the current location to migrate
        let currentDBPath = LedgerStore.databaseURL
        let newDBPath = url.appendingPathComponent("ledger.sqlite")

        if FileManager.default.fileExists(atPath: currentDBPath.path) && !FileManager.default.fileExists(atPath: newDBPath.path) {
            // Offer to copy the database to the new location
            let alert = NSAlert()
            alert.messageText = T("Migrate Database?")
            alert.informativeText = T("Would you like to copy your existing database to the new location? If you choose not to copy, a new empty database will be created.")
            alert.addButton(withTitle: "Copy Database")
            alert.addButton(withTitle: "Start Fresh")
            alert.addButton(withTitle: "Cancel")

            let response = alert.runModal()
            if response == .alertThirdButtonReturn {
                return // Cancel
            }

            if response == .alertFirstButtonReturn {
                // Copy database to new location. `writeSnapshot` is the only safe copy here:
                // VACUUM INTO inside the queue captures the WAL, whereas a plain file copy raced
                // the (fire-and-forget) checkpoint and silently lost the newest uploads.
                Task {
                    do {
                        try await LedgerStore.shared.writeSnapshot(to: newDBPath)
                        AppLogger.shared.info("Database copied to \(url.path)", category: "Config")
                        appState.config.customDatabasePath = url.path
                        showRestartRequiredAlert = true
                    } catch {
                        statusMessage = T("Failed to copy database:") + " \(ErrorText.describe(error))"
                    }
                }
                return
            }
        }

        appState.config.customDatabasePath = url.path
        showRestartRequiredAlert = true
        AppLogger.shared.info("Database location changed to \(url.path)", category: "Config")
    }

    // MARK: - Database Snapshots

    private func snapshotsSection(appState: AppState) -> some View {
        @Bindable var appState = appState

        return GroupBox(T("Database Snapshots")) {
            VStack(alignment: .leading, spacing: 12) {
                Toggle(T("Enable Automatic Snapshots"), isOn: Binding(
                    get: { appState.config.snapshotsEnabled },
                    set: { appState.setSnapshotsEnabled($0) }
                ))
                .help(T("Automatically create database backups every hour"))

                if appState.config.snapshotsEnabled {
                    Text(T("Snapshots are created every hour. Keeps 2 hourly + 1 daily backup."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Button(T("View Snapshots...")) {
                    showSnapshotsSheet = true
                }
                .buttonStyle(.bordered)
                .help(T("View and restore database snapshots"))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 8)
        }
        .sheet(isPresented: $showSnapshotsSheet) {
            SnapshotsView()
        }
    }

    // MARK: - Data Management

    private var dataManagementSection: some View {
        GroupBox(T("Data Management")) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    Button {
                        exportBackup()
                    } label: {
                        Label(T("Export Ledger + Settings..."), systemImage: "square.and.arrow.up")
                    }
                    .buttonStyle(.bordered)
                    .help(T("Save your ledger database and config to a backup file for migration or safekeeping"))

                    Button {
                        importBackup()
                    } label: {
                        Label(T("Import Ledger + Settings..."), systemImage: "square.and.arrow.down")
                    }
                    .buttonStyle(.bordered)
                    .help(T("Restore a previously exported backup — replaces your current ledger and settings"))
                }

                HStack(spacing: 12) {
                    Button {
                        appState.showDataFolderInFinder()
                    } label: {
                        Label(T("Show Data Folder"), systemImage: "folder")
                    }
                    .buttonStyle(.bordered)
                    .help(T("Open the App Support directory containing ledger.sqlite and config.json"))

                    Button(role: .destructive) {
                        showingResetAlert = true
                    } label: {
                        Label(T("Reset Ledger"), systemImage: "trash")
                    }
                    .buttonStyle(.bordered)
                    // The sync worker holds its own connection to this database; deleting the rows
                    // under it leaves uploads unrecorded and re-uploaded next time.
                    .disabled(appState.isSyncing)
                    .help(T("Permanently delete all upload history — assets will be re-uploaded on next sync"))
                }

                if let msg = statusMessage {
                    Text(msg)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .transition(.opacity)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 8)
        }
        .alert(T("Reset Ledger?"), isPresented: $showingResetAlert) {
            Button(T("Cancel"), role: .cancel) {}
            Button(T("Reset"), role: .destructive) {
                Task {
                    let ok = await appState.resetLedger()
                    statusMessage = ok ? T("Ledger has been reset.") : T("Could not reset the ledger — see the log.")
                }
            }
        } message: {
            Text(T("This will permanently delete all upload history. This action cannot be undone."))
        }
    }

    // MARK: - About

    private var aboutSection: some View {
        GroupBox(T("About")) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(T("ImmiCloud"))
                        .font(.headline)
                    Spacer()
                    Text("v\(AppVersion.marketing)")
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                HStack(spacing: 16) {
                    Label("macOS \(AppVersion.minimumOS)+", systemImage: "desktopcomputer")
                    Label(T("Ledger-backed sync"), systemImage: "cylinder.split.1x2")
                    Spacer()
                }
                .font(.caption)
                .foregroundStyle(.tertiary)

                Divider()

                updatesRow

                Divider()

                HStack(spacing: 8) {
                    Image(systemName: "link")
                        .foregroundStyle(.blue)
                    Text(T("Upstream project:"))
                        .foregroundStyle(.secondary)
                    Button(T("github.com/bytePatrol/Immich-iCloud")) {
                        NSWorkspace.shared.open(URL(string: "https://github.com/bytePatrol/Immich-iCloud")!)
                    }
                    .buttonStyle(.link)
                    .help(T("Open the ImmiCloud GitHub repository in your browser"))
                }
                .font(.caption)

                Text(T("© 2026 ImmiCloud. Built on ImmiCloud (MIT License); this is an unofficial derivative for personal use and is not affiliated with the original author."))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 4)
        }
    }

    // MARK: - Updates

    @ViewBuilder
    private var updatesRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Button(T("Check for Updates")) {
                    Task { await updates.checkForUpdates() }
                }
                .disabled(updates.phase == .checking || isDownloadingUpdate)

                if case .available(let release) = updates.phase {
                    Button(T("Download and Install")) {
                        Task { await updates.install(release) }
                    }
                }

                if case .available(let release) = updates.phase {
                    Button(T("Release Notes")) {
                        NSWorkspace.shared.open(release.pageURL)
                    }
                    .buttonStyle(.link)
                }

                Spacer()
            }

            updateStatusText
                .font(.caption)
                .foregroundStyle(statusColor)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var isDownloadingUpdate: Bool {
        switch updates.phase {
        case .downloading, .installing: return true
        default: return false
        }
    }

    @ViewBuilder
    private var updateStatusText: some View {
        switch updates.phase {
        case .idle:
            Text(T("Updates are checked against the GitHub releases page."))
        case .checking:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text(T("Checking for updates…"))
            }
        case .upToDate:
            Text(T("You're up to date"))
        case .available(let release):
            Text(String(format: T("Version %@ is available"), release.version))
        case .downloading(_, let fraction):
            Text(String(format: T("Downloading… %d%%"), Int(fraction * 100)))
        case .installing:
            Text(T("Installing… ImmiCloud will restart"))
        case .failed(let message):
            Text(String(format: T("Update failed: %@"), message))
        }
    }

    private var statusColor: Color {
        if case .failed = updates.phase { return .red }
        return .secondary
    }

    // MARK: - Connection Status

    @ViewBuilder
    private var connectionStatusLabel: some View {
        switch connectionStatus {
        case .unknown:
            EmptyView()
        case .testing:
            HStack(spacing: 4) {
                ProgressView()
                    .controlSize(.small)
                Text(T("Testing..."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        case .success(let version):
            Label(T("Connected") + " (\(version))", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
                .font(.caption)
        case .failed(let message):
            Label(message, systemImage: "xmark.circle.fill")
                .foregroundStyle(.red)
                .font(.caption)
        }
    }

    // MARK: - Actions

    private func testConnection() {
        connectionStatus = .testing
        let url = editingServerURL
        let key = editingAPIKey

        Task {
            let client = ImmichClient(baseURL: url, apiKey: key)
            do {
                let info = try await client.testConnection()
                connectionStatus = .success(info.version)
                AppLogger.shared.info("Connection test passed: Immich \(info.version)", category: "Immich")
            } catch {
                connectionStatus = .failed(ErrorText.describe(error))
                AppLogger.shared.error("Connection test failed: \(ErrorText.describe(error))", category: "Immich")
            }
        }
    }

    private func saveCredentials() {
        appState.serverURL = editingServerURL
        Task {
            // Report the write's own result: this used to log "saved" before the write ran, so a
            // failed write looked exactly like a successful one.
            let saved = await appState.saveAPIKey(editingAPIKey)
            statusMessage = saved ? T("Credentials saved.") : T("Could not save the API key — see the log.")
            if saved { hasUnsavedCredentials = false }
        }
    }

    private func exportBackup() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "immich-icloud-backup") ?? .zip]
        panel.nameFieldStringValue = "ImmiCloud-backup-\(Self.fileTimestamp()).immicloud-backup"
        panel.title = "Export Ledger + Settings"

        guard panel.runModal() == .OK, let url = panel.url else { return }

        Task {
            let success = await appState.exportLedger(to: url)
            statusMessage = success ? "Export complete." : "Export failed. Check logs for details."
        }
    }

    private func importBackup() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "immich-icloud-backup") ?? .zip]
        panel.title = "Import Ledger + Settings"
        panel.allowsMultipleSelection = false

        guard panel.runModal() == .OK, let url = panel.url else { return }

        Task {
            let success = await appState.importLedger(from: url)
            statusMessage = success ? "Import complete. Settings reloaded." : "Import failed. Check logs for details."
        }
    }

    // MARK: - Helpers

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .none
        return f
    }()

    private static func fileTimestamp() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd_HHmmss"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f.string(from: Date())
    }
}

// MARK: - Connection Status

private enum ConnectionStatus: Equatable {
    case unknown
    case testing
    case success(String)
    case failed(String)
}
