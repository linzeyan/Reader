import XCTest
@testable import NovelReader

/// A site may split one chapter over several pages, link from each to the next, and use
/// the same link at the end for the next chapter. A reader who gets only the first page
/// sees a chapter that simply stops, with nothing to say the rest exists, so what these
/// pin is that a chapter comes back whole or not at all.
@MainActor
final class ComicChapterPartsTests: XCTestCase {
    private static let rule = try! JSONDecoder().decode(SiteRule.self, from: Data("""
    {
      "id": "demo-parts", "name": "Demo Parts", "host": "comic.test", "kind": "comic",
      "urls": {
        "book": "https://comic.test/b/{bookId}",
        "catalog": "https://comic.test/b/{bookId}",
        "chapter": "https://comic.test/c/{chapterId}"
      },
      "idPatterns": { "bookId": "/b/(\\\\d+)", "chapterId": "/c/(\\\\d+)" },
      "book": { "title": { "meta": "og:title" } },
      "catalog": { "container": "#chapters", "linkSelector": "a", "order": "ascending" },
      "images": {
        "strategies": [{ "type": "dom", "selector": "#pics img", "attributes": ["data-src"] }],
        "waitFor": "#pics.final",
        "nextPageSelector": "a#next"
      }
    }
    """.utf8))

    private var server: PageServer!

    override func setUpWithError() throws {
        try super.setUpWithError()
        server = try PageServer()
    }

    override func tearDown() {
        server.stop()
        super.tearDown()
    }

    func testAChapterSplitOverPagesIsReadToItsEndAndNoFurther() async throws {
        let nextChapter = page(images: ["https://m1.comic.test/6/1.jpg"], as: "/c/6")
        // Another mirror than the first page's, and it opens by repeating that page's end.
        let second = page(
            images: ["https://m2.comic.test/5/2.jpg", "https://m2.comic.test/5/3.jpg", "https://m2.comic.test/5/4.jpg"],
            as: "/c/5-2", next: nextChapter
        )
        let first = page(
            images: ["https://m1.comic.test/5/1.jpg", "https://m1.comic.test/5/2.jpg", "https://m1.comic.test/5/3.jpg"],
            as: "/c/5", next: second
        )

        let urls = try await read(first)

        XCTAssertEqual(urls.map(\.absoluteString), [
            "https://m1.comic.test/5/1.jpg", "https://m1.comic.test/5/2.jpg",
            "https://m1.comic.test/5/3.jpg", "https://m2.comic.test/5/4.jpg",
        ])
    }

    /// A last part whose link carries something new every time (a counter, a stamp) is a
    /// different address for ever. Unbounded, one chapter kept asking its site for pages until
    /// the reader left. A single part served twice is not that, and the rest is still read.
    func test_regression_fb20261230c_linksThatGoInCirclesEndTheChapter() async throws {
        let beyond = page(images: ["https://m1.comic.test/5/9.jpg"], as: "/c/5-5")
        let again = page(images: ["https://m1.comic.test/5/2.jpg"], as: "/c/5-4", next: beyond)
        let twice = page(images: ["https://m1.comic.test/5/1.jpg"], as: "/c/5-3", next: again)
        let last = page(images: ["https://m1.comic.test/5/2.jpg"], as: "/c/5-2", next: twice)
        let first = page(images: ["https://m1.comic.test/5/1.jpg"], as: "/c/5", next: last)
        let circling = try await read(first)
        XCTAssertEqual(
            circling.map(\.absoluteString), ["https://m1.comic.test/5/1.jpg", "https://m1.comic.test/5/2.jpg"],
            "two parts in a row with nothing new are the end of the chapter"
        )

        let rest = page(images: ["https://m1.comic.test/5/2.jpg"], as: "/c/5-3")
        let copy = page(images: ["https://m1.comic.test/5/1.jpg"], as: "/c/5-2", next: rest)
        let whole = try await read(page(images: ["https://m1.comic.test/5/1.jpg"], as: "/c/5", next: copy))
        XCTAssertEqual(whole, circling, "one part served twice must not cost the reader what follows it")
    }

    /// The download marks a chapter complete on whatever this returns.
    func testAPartThatCannotBeReadFailsTheWholeChapter() async throws {
        let blank = page(images: [], as: "/c/5-2")
        let first = page(images: ["https://m1.comic.test/5/1.jpg"], as: "/c/5", next: blank)

        do {
            let urls = try await read(first)
            XCTFail("half a chapter passed for a whole one: \(urls)")
        } catch BookService.ServiceError.emptyChapter {}
    }

    /// The addresses in the markup are placeholders until the site's script has run.
    func testTheAddressesAreReadAfterTheElementTheRuleWaitsFor() async throws {
        let late = page(
            images: ["https://dead.comic.test/5/1.jpg"], as: "/c/5",
            script: """
            setTimeout(function () {
              document.querySelector('#pics img').setAttribute('data-src', 'https://m1.comic.test/5/1.jpg');
              document.getElementById('pics').className = 'final';
            }, 1000);
            """
        )
        let urls = try await read(late)
        XCTAssertEqual(urls.map(\.absoluteString), ["https://m1.comic.test/5/1.jpg"])
    }

    func testJoiningDropsOnlyWhatTheNextPartRepeats() {
        func urls(_ host: String, _ pages: ClosedRange<Int>) -> [URL] {
            pages.map { URL(string: "https://\(host).test/5/\($0).jpg?host=\(host)")! }
        }
        XCTAssertEqual(BookService.joining([], urls("a", 1...3)), urls("a", 1...3))
        XCTAssertEqual(BookService.joining(urls("a", 1...3), urls("b", 4...6)), urls("a", 1...3) + urls("b", 4...6))
        XCTAssertEqual(BookService.joining(urls("a", 1...50), urls("b", 47...96)), urls("a", 1...50) + urls("b", 51...96))
        XCTAssertEqual(BookService.joining(urls("a", 1...5), urls("b", 4...5)), urls("a", 1...5))
    }

    private func read(_ page: URL) async throws -> [URL] {
        let fetcher = WebFetcher()
        let host = HeadlessHost(webView: fetcher.webView)
        defer { host.tearDown() }
        let service = BookService(fetcher: fetcher, repo: LibraryRepo(database: try AppDatabase.makeInMemory()))
        return try await service.chapterImageURLs(
            rule: Self.rule,
            chapter: Chapter(id: "demo|1|5", bookId: "demo|1", siteChapterId: "5", index: 0, title: "第5話", url: page.absoluteString)
        )
    }

    /// `path` is what `idPatterns.chapterId` reads off the link.
    private func page(images: [String], as path: String, next: URL? = nil, script: String? = nil) -> URL {
        let html = """
        <html><body><div id="pics" class="\(script == nil ? "final" : "")">
        \(images.map { "<img data-src=\"\($0)\">" }.joined())</div>
        <a id="next" href="\(next?.absoluteString ?? "javascript:;")">下一頁</a>
        <script>\(script ?? "")</script></body></html>
        """
        return server.serve(html, at: path)
    }
}
