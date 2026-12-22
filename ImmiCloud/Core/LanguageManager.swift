import Foundation
import ObjectiveC

/// Translates a plain string literal (for places that bypass SwiftUI's
/// `LocalizedStringKey`, e.g. NSMenu items and AppKit alerts).
func T(_ english: String) -> String {
    TranslationStore.shared.lookup(english) ?? english
}

/// Thread-safe holder for the active translation table. Read from the swizzled
/// `Bundle.localizedString` path, so it must not require the main actor.
final class TranslationStore: @unchecked Sendable {
    static let shared = TranslationStore()

    private let lock = NSLock()
    private var table: [String: String] = [:]

    private init() {}

    func update(_ newTable: [String: String]) {
        lock.lock()
        table = newTable
        lock.unlock()
    }

    func lookup(_ key: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return table[key]
    }
}

enum AppLanguage: String, CaseIterable, Identifiable {
    case chinese = "zh-Hans"
    case english = "en"

    var id: String { rawValue }

    /// Name shown inside the picker, always in the language itself.
    var nativeName: String {
        switch self {
        case .chinese: return "中文"
        case .english: return "English"
        }
    }

    var englishName: String {
        switch self {
        case .chinese: return "Chinese (Simplified)"
        case .english: return "English"
        }
    }

    /// Locale for date and number formatting.
    ///
    /// The interface language is chosen in-app, but `Text(date, style: .relative)` formats with
    /// the *system* locale, so an English interface showed "Next sync in 5小时59分钟". Root views
    /// inject this into the environment so all relative dates follow the switch.
    var locale: Locale {
        switch self {
        case .chinese: return Locale(identifier: "zh_Hans_CN")
        case .english: return Locale(identifier: "en_US")
        }
    }
}

extension Notification.Name {
    static let languageDidChange = Notification.Name("ImmiCloud.languageDidChange")
}

/// Runtime language switching.
///
/// The UI is written with English literals, which SwiftUI resolves through
/// `Bundle.main.localizedString(forKey:value:table:)`. We swap that one method
/// so the same call sites can return Chinese without touching every view, and
/// fall back to the original implementation whenever a key has no entry.
@MainActor
@Observable
final class LanguageManager {
    static let shared = LanguageManager()

    private static let defaultsKey = "immicloud.language"
    private static var swizzled = false

    /// Current interface language. Change it through `setLanguage(_:)`.
    private(set) var language: AppLanguage

    private init() {
        // Load the saved choice; anything missing or unreadable falls back to English.
        if let stored = UserDefaults.standard.string(forKey: Self.defaultsKey),
           let lang = AppLanguage(rawValue: stored) {
            language = lang
        } else {
            language = .english
            UserDefaults.standard.set(AppLanguage.english.rawValue, forKey: Self.defaultsKey)
        }
        Self.installSwizzle()
        TranslationStore.shared.update(language == .chinese ? ChineseStrings.table : [:])
    }

    /// Switches the interface language, persists it and refreshes every view.
    func setLanguage(_ newValue: AppLanguage) {
        guard newValue != language else { return }
        language = newValue
        apply()
    }

    func apply() {
        UserDefaults.standard.set(language.rawValue, forKey: Self.defaultsKey)
        TranslationStore.shared.update(language == .chinese ? ChineseStrings.table : [:])
        NotificationCenter.default.post(name: .languageDidChange, object: nil)
    }

    private static func installSwizzle() {
        guard !swizzled else { return }
        swizzled = true
        let original = #selector(Bundle.localizedString(forKey:value:table:))
        let replacement = #selector(Bundle.imm_localizedString(forKey:value:table:))
        guard let a = class_getInstanceMethod(Bundle.self, original),
              let b = class_getInstanceMethod(Bundle.self, replacement) else { return }
        method_exchangeImplementations(a, b)
    }
}

extension Bundle {
    /// Replacement for `localizedString(forKey:value:table:)`.
    /// Looks up the runtime table first, then falls back to the bundle.
    @objc func imm_localizedString(forKey key: String, value: String?, table: String?) -> String {
        if self == Bundle.main, let translated = TranslationStore.shared.lookup(key) {
            return translated
        }
        return imm_localizedString(forKey: key, value: value, table: table)
    }
}
