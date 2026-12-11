import SwiftUI

@main
struct ImmiCloudApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @State private var appState = AppState()
    @State private var showHelpGuide = false

    init() {
        // Load the translation table before the menu commands are built, otherwise the
        // menu titles would be captured as English. Then restore the saved theme.
        _ = LanguageManager.shared
        AppearanceManager.shared.apply()
    }

    var body: some Scene {
        WindowGroup {
            LocalizedRootView()
                .environment(appState)
                .sheet(isPresented: showOnboarding) {
                    OnboardingView()
                        .environment(appState)
                        .interactiveDismissDisabled()
                }
                .sheet(isPresented: $showHelpGuide) {
                    HelpGuideView()
                }
                .task {
                    // Start scheduler if auto-sync is enabled
                    if appState.config.autoSyncEnabled {
                        let scheduler = SyncScheduler(appState: appState)
                        appState.syncScheduler = scheduler
                        scheduler.start()
                    }

                    // Setup menu bar
                    let menuBar = MenuBarController(appState: appState)
                    appState.menuBarController = menuBar
                    // The saved preference decides whether the icon appears at all.
                    menuBar.applyVisibility()
                }
        }
        .windowStyle(.titleBar)
        .defaultSize(width: 1100, height: 700)
        .commands {
            AppCommands(appState: appState, showHelpGuide: $showHelpGuide)
        }
    }

    private var showOnboarding: Binding<Bool> {
        Binding(
            get: { !appState.config.onboardingComplete },
            set: { newValue in
                if !newValue {
                    appState.config.onboardingComplete = true
                }
            }
        )
    }
}

/// Rebuilds the view tree when the interface language changes so every label
/// picks up the new strings without a restart.
struct LocalizedRootView: View {
    @State private var language: AppLanguage = LanguageManager.shared.language

    var body: some View {
        RootView()
            .id(language)
            .onReceive(NotificationCenter.default.publisher(for: .languageDidChange)) { _ in
                language = LanguageManager.shared.language
            }
    }
}
