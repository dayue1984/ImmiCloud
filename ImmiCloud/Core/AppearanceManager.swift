import AppKit
import SwiftUI

/// Light / dark / follow-system, persisted across launches.
enum AppearanceMode: String, CaseIterable, Identifiable {
    case system
    case light
    case dark

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: return T("Follow System")
        case .light: return T("Light")
        case .dark: return T("Dark")
        }
    }

    var symbolName: String {
        switch self {
        case .system: return "circle.lefthalf.filled"
        case .light: return "sun.max"
        case .dark: return "moon"
        }
    }

    /// `nil` means "inherit from the system" — that is what makes Follow System work.
    var appearance: NSAppearance? {
        switch self {
        case .system: return nil
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        }
    }
}

/// Applies the selected appearance to the whole app and remembers the choice.
///
/// The default is Follow System; a missing or unreadable stored value falls back to it.
@MainActor
final class AppearanceManager {
    static let shared = AppearanceManager()

    private static let defaultsKey = "immicloud.appearance"

    private(set) var mode: AppearanceMode

    private init() {
        if let stored = UserDefaults.standard.string(forKey: Self.defaultsKey),
           let parsed = AppearanceMode(rawValue: stored) {
            mode = parsed
        } else {
            mode = .system
            UserDefaults.standard.set(AppearanceMode.system.rawValue, forKey: Self.defaultsKey)
        }
        apply()
    }

    func setMode(_ newValue: AppearanceMode) {
        mode = newValue
        UserDefaults.standard.set(newValue.rawValue, forKey: Self.defaultsKey)
        apply()
        NotificationCenter.default.post(name: .appearanceDidChange, object: nil)
    }

    /// Pushes the current mode onto the running app; safe to call at any time.
    func apply() {
        NSApp?.appearance = mode.appearance
    }
}

extension Notification.Name {
    static let appearanceDidChange = Notification.Name("ImmiCloud.appearanceDidChange")
}
