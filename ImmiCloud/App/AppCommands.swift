import SwiftUI

struct AppCommands: Commands {
    @Bindable var appState: AppState
    @Binding var showHelpGuide: Bool

    var body: some Commands {
        // Reading the language here makes the command graph depend on it: menus used to keep the
        // old language until the app was relaunched, because nothing invalidated them.
        let _ = LanguageManager.shared.language

        // Navigation commands
        CommandMenu(T("Appearance")) {
            ForEach(AppearanceMode.allCases) { mode in
                Button(mode.title) { AppearanceManager.shared.setMode(mode) }
            }
        }

        CommandMenu(T("Language")) {
            Button("中文") { LanguageManager.shared.setLanguage(.chinese) }
                .keyboardShortcut("1", modifiers: [.command, .option])
            Button("English") { LanguageManager.shared.setLanguage(.english) }
                .keyboardShortcut("2", modifiers: [.command, .option])
        }

        CommandMenu(T("Navigate")) {
            Button(T("Dashboard")) { appState.selectedTab = .dashboard }
                .keyboardShortcut("1", modifiers: .command)
            Button(T("Sync")) { appState.selectedTab = .sync }
                .keyboardShortcut("2", modifiers: .command)
            Button(T("History")) { appState.selectedTab = .history }
                .keyboardShortcut("3", modifiers: .command)
            Button(T("Preview")) { appState.selectedTab = .preview }
                .keyboardShortcut("4", modifiers: .command)
            Button(T("Logs")) { appState.selectedTab = .logs }
                .keyboardShortcut("5", modifiers: .command)
            Button(T("Settings")) { appState.selectedTab = .settings }
                .keyboardShortcut("6", modifiers: .command)
        }

        // Sync commands
        CommandMenu(T("Sync")) {
            Button(T("Start Sync")) {
                Task {
                    await appState.runSync()
                }
            }
            .keyboardShortcut("s", modifiers: [.command, .shift])
            .disabled(appState.isSyncing || !appState.hasValidCredentials)

            Button(T("Cancel Sync")) {
                appState.isSyncing = false
                appState.syncProgress.phase = .idle
                appState.syncProgress.currentAssetName = nil
            }
            .keyboardShortcut(".", modifiers: .command)
            .disabled(!appState.isSyncing)

            Divider()

            Button(T("Refresh")) {
                Task { await appState.refreshLedgerStats() }
            }
            .keyboardShortcut("r", modifiers: .command)
        }

        // Help command
        CommandGroup(replacing: .help) {
            Button(T("ImmiCloud Help")) {
                showHelpGuide = true
            }
            .keyboardShortcut("?", modifiers: .command)
        }
    }
}
