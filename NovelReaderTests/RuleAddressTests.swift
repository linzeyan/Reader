import XCTest
@testable import NovelReader

/// Rule files pass between strangers, and the web view a rule is read in is signed in to every
/// site the reader uses. A rule is data only (docs/COMICS.md § 3.2), and an address that is not
/// a web page's is the way around that: `javascript:` runs in whatever page is up.
@MainActor
final class RuleAddressTests: XCTestCase {
    private static let fields = ["urls.book", "urls.catalog", "urls.chapter", "search.url", "signIn.url"]
    private var server: PageServer!

    override func setUpWithError() throws {
        try super.setUpWithError()
        server = try PageServer { _ in
            "<html><head><title>member</title></head><body><p>members only</p></body></html>"
        }
    }

    override func tearDown() {
        server.stop()
        super.tearDown()
    }

    // MARK: - At the door

    func test_regression_fb20261231a_aRuleWithAnAddressThatIsNotAPageIsRefused() throws {
        let store = makeStore()
        let addresses = [
            "javascript://127.0.0.1/%0Aalert(1)", "JavaScript://127.0.0.1/%0Aalert(1)",
            "file://127.0.0.1/etc/hosts", "data:text/html,x", "127.0.0.1/book/1",
        ]
        for field in Self.fields {
            for address in addresses {
                XCTAssertThrowsError(
                    try store.importRule(data: rule(field, address)), "\(field) = \(address)"
                ) { error in
                    guard case SiteStore.ImportError.malformed(let detail) = error else {
                        return XCTFail("expected a malformed-rule refusal, got \(error)")
                    }
                    XCTAssertTrue(detail.contains(field), "the refusal has to name the field: \(detail)")
                }
            }
        }
        XCTAssertNil(store.rule(id: "gated"))

        for scheme in ["http", "https", "HTTPS"] {
            for field in Self.fields {
                XCTAssertNoThrow(
                    try store.importRule(data: rule(field, "\(scheme)://127.0.0.1/{bookId}")), "\(field), \(scheme)"
                )
            }
        }
    }

    // MARK: - One installed before the door was shut

    /// It stays in the list, where it can be deleted or replaced. What it may not do is reach a
    /// page: a rule with four honest addresses and a sign-in that is a script reads like any
    /// other until its site turns the reader away.
    func test_regression_fb20261231a_anInstalledRuleWithSuchAnAddressIsListedButNotUsed() async throws {
        let fetcher = WebFetcher()
        let host = HeadlessHost(webView: fetcher.webView)
        defer { host.tearDown() }
        let repo = LibraryRepo(database: try AppDatabase.makeInMemory())
        let books = BookService(fetcher: fetcher, repo: repo)

        for field in ["signIn.url", "search.url"] {
            let directory = makeDirectory()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try rule(field, "javascript://127.0.0.1/%0Aalert(1)")
                .write(to: directory.appendingPathComponent("gated.json"))
            let store = SiteStore(directory: directory)
            try store.load()
            let rule = try XCTUnwrap(store.rule(id: "gated"), "it has to stay where it can be deleted")
            let book = try repo.bookmark(siteId: "gated", siteBookId: "1", title: "書")
            let chapter = Chapter(
                id: "gated|1|1", bookId: book.id, siteChapterId: "1", index: 0, title: "第1章",
                url: server.address + "/c/1"
            )

            let uses: [(String, () async throws -> Void)] = [
                ("book page", { _ = try await books.info(rule: rule, siteBookId: "1") }),
                ("catalog", { _ = try await books.refreshCatalog(rule: rule, book: book) }),
                ("chapter", { _ = try await books.chapterParagraphs(rule: rule, chapter: chapter) }),
                ("comic chapter", { _ = try await books.chapterImageURLs(rule: rule, chapter: chapter) }),
                ("search", { _ = try await SearchService(fetcher: fetcher).search("abc", in: rule) }),
                ("deriving a search", { _ = try await SearchDeriver(fetcher: fetcher).derive(for: rule, probe: "abc") }),
            ]
            for (name, use) in uses {
                do {
                    try await use()
                    XCTFail("\(field): \(name) went ahead")
                } catch SiteStore.ImportError.malformed(let detail) {
                    XCTAssertTrue(detail.contains(field), detail)
                } catch {
                    XCTFail("\(field): \(name) failed for another reason: \(error)")
                }
            }
        }
        XCTAssertEqual(server.asked, [], "nothing of such a rule may be fetched")
    }

    // MARK: - The web view itself

    /// The last line, for an address no rule check has seen: a chapter link off a catalog page,
    /// and the screens that load the sign-in page into this view by themselves. WebKit does not
    /// ask the navigation delegate about a `javascript:` the app loads.
    func test_regression_fb20261231a_theWebViewLoadsNothingThatIsNotAPage() async throws {
        let fetcher = WebFetcher()
        let host = HeadlessHost(webView: fetcher.webView)
        defer { host.tearDown() }
        struct Title: Decodable { let title: String }
        let readTitle = "(function () { return { title: document.title }; })()"
        let page = URL(string: server.address + "/c/1")!
        let script = URL(string: "javascript://127.0.0.1/%0Adocument.title='ran';void(0)")!

        // A fetch that fails after its page has loaded leaves that page up.
        _ = try? await fetcher.fetch(page, extracting: "null", as: Title.self)
        XCTAssertEqual(fetcher.webView.url, page, "the fixture must leave a page for the script to run in")

        let start = ContinuousClock.now
        do {
            _ = try await fetcher.fetch(script, extracting: readTitle, as: Title.self, timeout: .seconds(4))
            XCTFail("a script was fetched as a page")
        } catch WebFetcher.FetchError.navigationFailed {
        } catch {
            XCTFail("expected a refused navigation, got \(error)")
        }
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(2), "a refusal is known at once")

        fetcher.webView.load(URLRequest(url: script))
        let left = try await fetcher.webView.evaluateJavaScript("document.title") as? String
        XCTAssertEqual(left, "member", "the script ran in the page that was up")

        _ = try? await fetcher.fetch(
            page, extracting: "null", as: Title.self,
            signIn: SiteRule.SignIn(landsOn: "/c/", url: script.absoluteString), timeout: .seconds(4)
        )
        let turnedAway = try await fetcher.webView.evaluateJavaScript("document.title") as? String
        XCTAssertEqual(turnedAway, "member", "the sign-in address ran in the page that was up")

        let read = try await fetcher.fetch(page, extracting: readTitle, as: Title.self)
        XCTAssertEqual(read.title, "member", "and the next ordinary fetch works")
        XCTAssertEqual(fetcher.webView.url?.absoluteString, "about:blank", "parked as before")
    }

    // MARK: - Fixtures

    private func rule(_ field: String, _ address: String) throws -> Data {
        let base = server.address
        var rule: [String: Any] = [
            "id": "gated", "name": "Gated", "host": "127.0.0.1", "kind": "novel",
            "urls": [
                "book": "\(base)/b/{bookId}", "catalog": "\(base)/b/{bookId}", "chapter": "\(base)/c/{chapterId}",
            ],
            "idPatterns": ["bookId": "/b/(\\d+)", "chapterId": "/c/(\\d+)"],
            "search": [
                "method": "GET", "url": "\(base)/s?q={query}", "queryField": "q", "resultLinkSelector": "a",
            ],
            "book": ["title": ["selector": "title"]],
            "catalog": ["container": "body", "linkSelector": "a", "order": "ascending"],
            "chapter": ["titleSelectors": ["title"], "contentSelectors": ["body"], "stripSelectors": [String]()],
            "images": ["strategies": [["type": "dom", "selector": "img", "attributes": ["src"]]]],
            "signIn": ["landsOn": "/member/", "url": "\(base)/login"],
        ]
        let path = field.split(separator: ".").map(String.init)
        var block = rule[path[0]] as? [String: Any] ?? [:]
        block[path[1]] = address
        rule[path[0]] = block
        return try JSONSerialization.data(withJSONObject: rule)
    }

    private func makeDirectory() -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("NovelReaderTests-\(UUID().uuidString)")
    }

    private func makeStore() -> SiteStore { SiteStore(directory: makeDirectory()) }
}
