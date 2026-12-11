import SwiftUI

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
                    // Reuse the instances: this closure runs again whenever the window
                    // reappears, and building new ones dropped the old scheduler without
                    // stopping it (timer + wake observer stayed alive, plus an extra scan).
                    if appState.syncScheduler == nil {
                        appState.syncScheduler = SyncScheduler(appState: appState)
                    }
                    appState.syncScheduler?.start()

                    if appState.menuBarController == nil {
                        appState.menuBarController = MenuBarController(appState: appState)
                    }
                    // The saved preference decides whether the icon appears at all.
                    appState.menuBarController?.applyVisibility()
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
            .environment(\.locale, language.locale)
            .onReceive(NotificationCenter.default.publisher(for: .languageDidChange)) { _ in
                language = LanguageManager.shared.language
            }
    }
}
