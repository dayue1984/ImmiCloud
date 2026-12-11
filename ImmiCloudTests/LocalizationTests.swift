import XCTest
@testable import ImmiCloud

@MainActor
final class LocalizationTests: XCTestCase {

    private var original: AppLanguage!

    override func setUp() async throws {
        original = LanguageManager.shared.language
    }

    override func tearDown() async throws {
        if let original {
            LanguageManager.shared.setLanguage(original)
        }
    }

    func testChineseTableCoversCoreChrome() {
        XCTAssertEqual(ChineseStrings.table["Settings"], "设置")
        XCTAssertEqual(ChineseStrings.table["Sync Now"], "立即同步")
        XCTAssertEqual(ChineseStrings.table["Start Sync"], "开始同步")
    }

    func testTranslatorFallsBackToEnglish() {
        TranslationStore.shared.update([:])
        XCTAssertEqual(T("Settings"), "Settings")
        XCTAssertEqual(T("No such key"), "No such key")

        TranslationStore.shared.update(ChineseStrings.table)
        XCTAssertEqual(T("Settings"), "设置")
        XCTAssertEqual(T("No such key"), "No such key", "Unknown keys must fall back, never render blank")
    }

    /// Switching to Chinese must make the swizzled Bundle lookup resolve Chinese,
    /// which is how every SwiftUI `Text("…")` in the app is translated.
    func testBundleLookupFollowsSelectedLanguage() {
        LanguageManager.shared.setLanguage(.english)
        XCTAssertEqual(Bundle.main.localizedString(forKey: "Settings", value: nil, table: nil), "Settings")

        LanguageManager.shared.setLanguage(.chinese)
        XCTAssertEqual(Bundle.main.localizedString(forKey: "Settings", value: nil, table: nil), "设置")
        XCTAssertEqual(Bundle.main.localizedString(forKey: "Dashboard", value: nil, table: nil), "概览")
        XCTAssertEqual(
            Bundle.main.localizedString(forKey: "Unknown Key", value: nil, table: nil),
            "Unknown Key"
        )
    }

    func testLanguagePersistsAcrossReads() {
        LanguageManager.shared.setLanguage(.chinese)
        XCTAssertEqual(UserDefaults.standard.string(forKey: "immicloud.language"), "zh-Hans")
        LanguageManager.shared.setLanguage(.english)
        XCTAssertEqual(UserDefaults.standard.string(forKey: "immicloud.language"), "en")
    }
}
