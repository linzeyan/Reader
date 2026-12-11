import XCTest
@testable import NovelReader

/// `dropParagraphPatterns` exists to remove site boilerplate that sits *inside*
/// the chapter body, where no CSS selector can reach it. These tests pin the two
/// things that matter: it removes what a rule asked for, and it never removes
/// anything a rule did not ask for.
final class ParagraphFilterTests: XCTestCase {
    private let chapter = [
        "請記住本站域名: 黃金屋",
        "滾滾長江東逝水，浪花淘盡英雄。",
        "話說天下大勢，分久必合，合久必分。",
        "本章未完，請點擊下一頁繼續閱讀",
    ]

    func testDropsOnlyTheMatchingBoilerplate() {
        let kept = BookService.dropping(
            ["^請記住本站域名", "^本章未完"], from: chapter
        )
        XCTAssertEqual(kept, [
            "滾滾長江東逝水，浪花淘盡英雄。",
            "話說天下大勢，分久必合，合久必分。",
        ])
    }

    /// The overwhelmingly common case: a rule with no patterns must be a no-op,
    /// not an empty chapter.
    func testAbsentPatternsLeaveTheChapterUntouched() {
        XCTAssertEqual(BookService.dropping(nil, from: chapter), chapter)
        XCTAssertEqual(BookService.dropping([], from: chapter), chapter)
    }

    /// Rule files are user-authored and travel between devices. A pattern that
    /// does not compile must cost the user that one filter, not the chapter.
    func testUnparseablePatternIsIgnoredRatherThanFatal() {
        XCTAssertEqual(BookService.dropping(["[unclosed"], from: chapter), chapter)
        // A good pattern alongside a broken one still applies.
        let kept = BookService.dropping(["[unclosed", "^本章未完"], from: chapter)
        XCTAssertEqual(kept.count, 3)
        XCTAssertFalse(kept.contains { $0.hasPrefix("本章未完") })
    }

    /// Patterns match anywhere in the line, not just at the start — several sites
    /// append their domain to the end of a paragraph.
    func testMatchesAnywhereInTheParagraph() {
        let kept = BookService.dropping(
            ["黃金屋"], from: ["內文一", "本站網址 www.example.com 黃金屋"]
        )
        XCTAssertEqual(kept, ["內文一"])
    }

    // fb20261211b: czbooks answered chapters 2 and 3 with Cloudflare's 1015 "You are being
    // rate limited" page in 1.11.2, the app kept it as their text, and with the chapter
    // already on disk it never asked for the real one again.
    func test_regression_fb20261211b_aRateLimitPageIsNotAChapter() {
        let refused = [
            "Error", "1015", "Ray ID: a682f3555877a1a1 •", "2026-12-11 07:59:32 UTC",
            "You are being rate limited", "What happened?",
            "The owner of this website (czbooks.net) has banned you temporarily from accessing this website.",
            "Please see", "this troubleshooting page", "for more details.",
            "Was this page helpful?", "Yes", "No", "Thank you for your feedback!",
            "Cloudflare Ray ID: a682f3555877a1a1", "•", "Your IP:", "Click to reveal",
            "2001:db8::1", "•", "Performance & security by Cloudflare",
        ]
        XCTAssertTrue(BookService.isRefusalPage(refused))
        XCTAssertFalse(BookService.isRefusalPage(chapter))
        XCTAssertFalse(BookService.isRefusalPage(["他說網站用了 Cloudflare，Ray ID 是什麼也不知道。"]))
    }

    // MARK: - replacements

    /// The site these exist for typesets its text for a vertical reader. Laid out
    /// horizontally, ﹁﹂ and ︙ draw rotated a quarter turn — every line of dialogue
    /// in the book reads wrong — so the substitution has to reach every occurrence,
    /// including the doubled ellipsis and dash Chinese writes as pairs.
    func testVerticalPunctuationReadsAsHorizontalText() {
        let vertical = ["﹁小桃無主自開花︙︙﹂", "平江不肖生︵一八八九︱︱一九五七︶"]
        let map = ["﹁": "「", "﹂": "」", "︙": "…", "︵": "（", "︶": "）", "︱": "—"]
        XCTAssertEqual(
            BookService.replacing(map, in: vertical),
            ["「小桃無主自開花……」", "平江不肖生（一八八九——一九五七）"]
        )
    }

    /// Every rule but one has no replacements, and for those this must be a no-op.
    func testAbsentReplacementsLeaveTheChapterUntouched() {
        XCTAssertEqual(BookService.replacing(nil, in: chapter), chapter)
        XCTAssertEqual(BookService.replacing([:], in: chapter), chapter)
        // An empty key would match between every character; it is skipped.
        XCTAssertEqual(BookService.replacing(["": "x"], in: chapter), chapter)
    }
}
