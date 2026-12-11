import XCTest
@testable import ImmiCloud

/// `localizedDescription` follows the system locale, so an English interface used to show Chinese
/// text for network failures. These tests pin the mapping to the in-app language.
@MainActor
final class ErrorTextTests: XCTestCase {

    private var original: AppLanguage!

    override func setUp() {
        super.setUp()
        original = LanguageManager.shared.language
    }

    override func tearDown() {
        LanguageManager.shared.setLanguage(original)
        super.tearDown()
    }

    func testTimeoutIsTranslatedNotSystemLocalised() {
        LanguageManager.shared.setLanguage(.english)
        XCTAssertEqual(ErrorText.describe(URLError(.timedOut)), "The request timed out")

        LanguageManager.shared.setLanguage(.chinese)
        XCTAssertEqual(ErrorText.describe(URLError(.timedOut)), "请求超时")
    }

    func testCommonNetworkCodesHaveText() {
        LanguageManager.shared.setLanguage(.english)
        for code: URLError.Code in [.notConnectedToInternet, .cannotFindHost, .cannotConnectToHost,
                                    .networkConnectionLost, .badServerResponse, .cancelled] {
            let text = ErrorText.describe(URLError(code))
            XCTAssertFalse(text.isEmpty, "empty text for \(code)")
            XCTAssertFalse(text.contains("请求"), "untranslated text for \(code): \(text)")
        }
    }

    func testDiskAndPermissionErrors() {
        LanguageManager.shared.setLanguage(.english)
        let noSpace = NSError(domain: NSCocoaErrorDomain, code: NSFileWriteOutOfSpaceError)
        XCTAssertEqual(ErrorText.describe(noSpace), "There is not enough disk space")

        let posix = NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))
        XCTAssertEqual(ErrorText.describe(posix), "Permission denied")
    }

    func testUpdateErrorsAreTranslated() {
        LanguageManager.shared.setLanguage(.chinese)
        XCTAssertEqual(ErrorText.describe(UpdateService.UpdateError.untrustedSigner),
                       "下载的版本不是由 ImmiCloud 的证书签发的。")
        XCTAssertEqual(UpdateService.describe(UpdateService.UpdateError.http(500)),
                       "更新服务器返回 HTTP 500。")

        LanguageManager.shared.setLanguage(.english)
        XCTAssertEqual(UpdateService.describe(UpdateService.UpdateError.http(500)),
                       "The release server returned HTTP 500.")
    }
}

/// `/releases/latest` is CDN-cached and can point at a deleted release; the Atom feed is the source
/// of truth for "newest published tag".
final class ReleaseFeedTests: XCTestCase {

    func testPicksTheFirstEntry() {
        let feed = """
        <?xml version="1.0" encoding="UTF-8"?>
        <feed xmlns="http://www.w3.org/2005/Atom">
          <id>tag:github.com,2008:https://github.com/dayue1984/ImmiCloud/releases</id>
          <entry>
            <id>tag:github.com,2008:Repository/1/v1.0.12</id>
            <link rel="alternate" type="text/html" href="https://github.com/dayue1984/ImmiCloud/releases/tag/v1.0.12"/>
            <title>1.0.12</title>
          </entry>
          <entry>
            <link rel="alternate" type="text/html" href="https://github.com/dayue1984/ImmiCloud/releases/tag/v1.0.11"/>
            <title>1.0.11</title>
          </entry>
        </feed>
        """
        XCTAssertEqual(UpdateService.tagsFromFeed(feed), ["v1.0.12", "v1.0.11"])
    }

    func testEmptyOrTruncatedFeedHasNoTag() {
        XCTAssertEqual(UpdateService.tagsFromFeed(""), [])
        XCTAssertEqual(UpdateService.tagsFromFeed("<feed><entry><link href=\"/releases/tag/\"/></entry></feed>"), [])
    }
}
