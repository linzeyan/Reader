import UIKit
import XCTest
@testable import NovelReader

/// The whole path a subscription takes, with the network stubbed and nothing else:
/// a real database, real files on disk, and the real web view that turns an article's
/// markup into paragraphs. What is asserted at the end is the thing the reader actually
/// gets — the text of an article, read back off the device.
///
/// The network is the only stub because it is the only part that cannot be made to
/// answer on demand. Everything else is the shipping code, so a change that breaks the
/// join between them fails here rather than on a device.
@MainActor
final class FeedServiceTests: XCTestCase {
    private var tempRoot: URL!
    private var repo: LibraryRepo!
    private var downloads: DownloadStore!
    private var service: FeedService!

    private let address = "https://example.com/feed.xml"

    override func setUpWithError() throws {
        tempRoot = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("FeedServiceTests-\(UUID().uuidString)")
        let database = try AppDatabase.makeInMemory()
        repo = LibraryRepo(database: database)
        let files = ChapterFileStore(root: tempRoot)
        downloads = DownloadStore(database: database, files: files)
        service = FeedService(
            repo: repo, downloads: downloads, fetcher: WebFetcher(), session: StubProtocol.session()
        )
    }

    override func tearDownWithError() throws {
        StubProtocol.reset()
        try? FileManager.default.removeItem(at: tempRoot)
    }

    private func feed(_ items: String) -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0"><channel>
          <title>Example Blog</title>
          <link>https://example.com/</link>
          \(items)
        </channel></rss>
        """
    }

    private func item(_ id: String, body: String, published: String = "Wed, 02 Oct 2002 08:00:00 GMT") -> String {
        """
        <item>
          <title>Article \(id)</title>
          <link>https://example.com/\(id)</link>
          <guid>tag:example.com,2026:\(id)</guid>
          <pubDate>\(published)</pubDate>
          <description><![CDATA[\(body)]]></description>
        </item>
        """
    }

    // MARK: - Subscribing

    /// The end-to-end claim of the whole feature: an address goes in, and the article's
    /// text comes back off the device — with no second request, and with nothing asked of
    /// the reader in between.
    func testSubscribingStoresArticleTextOnTheDevice() async throws {
        StubProtocol.answer = .ok(feed(item("1", body: "<p>First paragraph.</p><p>Second one.</p>")))

        let book = try await service.subscribe(to: address)

        XCTAssertEqual(book.kind, .feed)
        XCTAssertEqual(book.siteId, Book.feedSiteId)
        XCTAssertEqual(book.title, "Example Blog")
        let chapter = try XCTUnwrap(try repo.chapters(bookId: book.id).first)
        XCTAssertTrue(chapter.isDownloaded, "an article arrives already on the device")
        let paragraphs = try ChapterFileStore(root: tempRoot).readParagraphs(
            siteId: book.siteId, siteBookId: book.siteBookId, siteChapterId: chapter.siteChapterId
        )
        XCTAssertEqual(paragraphs, ["First paragraph.", "Second one."])
    }

    /// Subscribing is the one slow thing this feature does — a whole window of articles,
    /// each through the web view and then its pictures off the network — and it is done
    /// while somebody is watching a sheet. Reported per article so that sheet can say how
    /// far it has got rather than spin.
    func testSubscribingReportsWhereItHasGot() async throws {
        StubProtocol.answer = .ok(feed(
            item("1", body: "<p>One.</p>") + item("2", body: "<p>Two.</p>")
                + item("3", body: "<p>Three.</p>")
        ))
        var reported: [FeedService.Progress] = []

        _ = try await service.subscribe(to: address) { reported.append($0) }

        XCTAssertEqual(
            reported,
            [
                FeedService.Progress(stored: 0, total: 3),
                FeedService.Progress(stored: 1, total: 3),
                FeedService.Progress(stored: 2, total: 3),
                FeedService.Progress(stored: 3, total: 3),
            ],
            "the count has to start before the first article and end on the last"
        )
    }

    /// An article the publisher gave no body is one there is nothing to read, and the
    /// count must not stall on it: a subscription that stops at "2 of 5" and then finishes
    /// reads as stuck when it was simply skipping things that take no time.
    func testArticlesWithNoBodyStillAdvanceTheCount() async throws {
        StubProtocol.answer = .ok(feed(
            item("1", body: "") + item("2", body: "<p>Two.</p>")
        ))
        var reported: [FeedService.Progress] = []

        _ = try await service.subscribe(to: address) { reported.append($0) }

        XCTAssertEqual(reported.last, FeedService.Progress(stored: 2, total: 2))
    }

    /// `Book.id` is built out of the address, so the one that is *landed on* has to be
    /// stored: a feed reached over `http` that redirects to `https` would otherwise be two
    /// shelves' worth of the same articles.
    func testTheAddressStoredIsTheOneTheRequestLandedOn() async throws {
        StubProtocol.answer = .ok(feed(item("1", body: "<p>Text.</p>")))
        StubProtocol.landedURL = URL(string: "https://example.com/feed/")!

        let book = try await service.subscribe(to: "example.com/feed")

        XCTAssertEqual(book.siteBookId, "https://example.com/feed/")
    }

    /// A bare host is how an address arrives when it was read off a page rather than
    /// copied out of an address bar.
    func testAnAddressWithNoSchemeIsRead() {
        XCTAssertEqual(
            FeedService.url(from: "example.com/feed.xml")?.absoluteString,
            "https://example.com/feed.xml"
        )
    }

    /// `feed://` is the scheme a browser puts on a subscribe link, and no network stack
    /// has ever spoken it.
    func testTheFeedSchemeIsRewrittenToOneThatExists() {
        XCTAssertEqual(
            FeedService.url(from: "feed://example.com/feed.xml")?.absoluteString,
            "https://example.com/feed.xml"
        )
        XCTAssertEqual(
            FeedService.url(from: "feed:https://example.com/feed.xml")?.absoluteString,
            "https://example.com/feed.xml"
        )
    }

    // MARK: - Refreshing

    /// The politeness budget of the whole feature. Without the validators going back out,
    /// every check downloads the entire document again.
    func testARefreshSendsBackTheValidatorsItWasGiven() async throws {
        StubProtocol.answer = .ok(
            feed(item("1", body: "<p>Text.</p>")),
            headers: ["Etag": "W/\"abc\"", "Last-Modified": "Wed, 02 Oct 2002 08:00:00 GMT"]
        )
        let book = try await service.subscribe(to: address)

        StubProtocol.answer = .notModified
        _ = try await service.refresh(book)

        XCTAssertEqual(StubProtocol.lastRequest?.value(forHTTPHeaderField: "If-None-Match"), "W/\"abc\"")
        XCTAssertEqual(
            StubProtocol.lastRequest?.value(forHTTPHeaderField: "If-Modified-Since"),
            "Wed, 02 Oct 2002 08:00:00 GMT"
        )
    }

    /// A `304` is a successful read that found nothing, so the catalog is as fresh as if
    /// the whole document had come back. Left stale, every visit to the feed would ask
    /// again — which is the one thing conditional requests exist to stop.
    func testNotModifiedLeavesTheArticlesAloneAndMarksTheFeedFresh() async throws {
        StubProtocol.answer = .ok(feed(item("1", body: "<p>Text.</p>")), headers: ["Etag": "\"abc\""])
        let book = try await service.subscribe(to: address)
        XCTAssertTrue(try XCTUnwrap(repo.book(id: book.id)).isCatalogStale == false)

        StubProtocol.answer = .notModified
        let chapters = try await service.refresh(try XCTUnwrap(repo.book(id: book.id)))

        XCTAssertEqual(chapters.count, 1)
        XCTAssertFalse(try XCTUnwrap(repo.book(id: book.id)).isCatalogStale)
        // And the validators survive a 304, which carries none of its own. Dropped, the
        // next request would be unconditional and the feed downloaded in full again.
        XCTAssertEqual(try repo.feedFetchState(bookId: book.id)?.etag, "\"abc\"")
        // So does the line retention will not delete past. Without it nothing is ever
        // deleted, and a quiet feed answers `304` to nearly every read.
        XCTAssertNotNil(try repo.feedFetchState(bookId: book.id)?.windowOldestAt)
    }

    /// The second refresh must put only the *new* article through the extractor. The one
    /// already on the device is not re-read, which is what keeps a shelf of feeds from
    /// queueing hundreds of round trips through the shared web view on every launch.
    func testARefreshOnlyReadsArticlesThatHaveNoTextYet() async throws {
        StubProtocol.answer = .ok(feed(item("1", body: "<p>One.</p>")))
        let book = try await service.subscribe(to: address)
        let firstWrite = try XCTUnwrap(
            try repo.chapters(bookId: book.id).first?.downloadedAt
        )

        StubProtocol.answer = .ok(
            feed(item("1", body: "<p>One, edited.</p>") + item("2", body: "<p>Two.</p>",
                 published: "Thu, 03 Oct 2002 08:00:00 GMT"))
        )
        _ = try await service.refresh(try XCTUnwrap(repo.book(id: book.id)))

        let chapters = try repo.chapters(bookId: book.id)
        XCTAssertEqual(chapters.count, 2)
        // Untouched: an article already on the device keeps the copy it was stored with.
        XCTAssertEqual(chapters.first?.downloadedAt, firstWrite)
        XCTAssertTrue(try XCTUnwrap(chapters.last).isDownloaded)
    }

    /// Deleting an article's text has to stick.
    ///
    /// `downloadedAt` being null means "this device has no text for this article", which
    /// is equally true of one that never had any and of one the reader deleted to get
    /// their storage back. A refresh that decided what to fetch from that column could
    /// not tell them apart, so it fetched the deleted piece straight back — pictures and
    /// all — and went on doing it on every refresh for as long as the publisher listed
    /// the item. Retention is no help here by design: it never deletes anything still in
    /// the publisher's window, precisely so that it cannot resurrect it.
    ///
    /// The deletion is made through `DownloadStore.delete`, the same call every delete
    /// scope in the app ends at, rather than by writing the column directly — the point
    /// is that what the storage screen does survives the next refresh.
    func testTextTheReaderDeletedIsNotFetchedBackByTheNextRefresh() async throws {
        StubProtocol.answer = .ok(feed(item("1", body: "<p>One.</p>")))
        let book = try await service.subscribe(to: address)
        let article = try XCTUnwrap(try repo.chapters(bookId: book.id).first)
        XCTAssertTrue(
            article.isDownloaded,
            "the subscribe has to have stored the text, or the deletion below proves nothing"
        )

        try downloads.delete(.chapter(book: book, siteChapterId: article.siteChapterId))
        XCTAssertFalse(
            try XCTUnwrap(try repo.chapters(bookId: book.id).first).isDownloaded,
            "the delete has to have cleared the flag, or the refusal below is vacuous"
        )

        // The same document again: the item is still listed, still has a body, and is
        // still the only thing standing between the reader and its return.
        StubProtocol.answer = .ok(feed(item("1", body: "<p>One.</p>")))
        _ = try await service.refresh(try XCTUnwrap(repo.book(id: book.id)))

        XCTAssertFalse(
            try XCTUnwrap(try repo.chapters(bookId: book.id).first).isDownloaded,
            "an article the reader deleted must not come back on the next refresh"
        )
    }

    // MARK: - Failures

    func testAHostThatRefusesTheRequestIsReported() async {
        StubProtocol.answer = .status(404)
        do {
            _ = try await service.subscribe(to: address)
            XCTFail("a 404 must not become a subscription")
        } catch {
            XCTAssertTrue(
                error.localizedDescription.contains("404"), error.localizedDescription
            )
        }
    }

    /// What almost every subscription actually looks like: the reader pastes the site,
    /// because that is the address anyone has, and the feed is a line in its head.
    func testPastingASitePageSubscribesToTheFeedItDeclares() async throws {
        StubProtocol.answersByURL = [
            // No trailing slash: what is pasted is what is asked for, and the address a
            // bare host becomes is `https://example.com`.
            "https://example.com": .ok("""
            <!DOCTYPE html><html><head>
            <link rel="alternate" type="application/rss+xml" href="/feed.xml">
            </head><body><h1>A blog</h1></body></html>
            """),
            "https://example.com/feed.xml": .ok(feed(item("1", body: "<p>Text.</p>"))),
        ]

        let book = try await service.subscribe(to: "example.com")

        XCTAssertEqual(
            book.siteBookId, "https://example.com/feed.xml",
            "the subscription is to the feed, not to the page that named it"
        )
        XCTAssertEqual(try repo.chapters(bookId: book.id).count, 1)
    }

    /// The commonest mistake anyone makes with a feed reader: pasting the site instead of
    /// its feed — where the page names no feed either, so there is nothing to follow. It
    /// has to fail as "that is not a feed", not as an empty subscription — and as `noFeed`,
    /// which is what lets an addition carry on and read the page as a novel's.
    func testAWebPageIsNotSubscribedTo() async {
        StubProtocol.answer = .ok("<!DOCTYPE html><html><body><h1>A blog</h1></body></html>")
        do {
            _ = try await service.subscribe(to: address)
            XCTFail("an HTML page must not become a subscription")
        } catch FeedService.FeedError.noFeed(let reason) {
            XCTAssertTrue(reason is FeedParser.ParseError, "\(reason)")
        } catch {
            XCTFail("\(error)")
        }
    }

    /// A host that turns the plain request away settles nothing about the page, so it is
    /// `noFeed` too: the novel sites behind a challenge answer exactly this way, and their
    /// pages are still readable in the web view the addition goes on to.
    func testARefusedRequestIsNoFeed() async {
        StubProtocol.answer = .status(403)
        do {
            _ = try await service.subscribe(to: address)
            XCTFail("a 403 must not become a subscription")
        } catch FeedService.FeedError.noFeed {
        } catch {
            XCTFail("\(error)")
        }
    }

    /// And the line `noFeed` must not cross. A page that names its feed is a blog; a feed
    /// that then will not answer is a subscription that failed, and reporting it as one is
    /// right — trying the blog's page as a novel would spend a web view load on it and
    /// report a source that could not be made, about a page that was never a book.
    func testADeclaredFeedThatWillNotAnswerIsAFeedFailing() async {
        StubProtocol.answersByURL = [
            "https://example.com": .ok("""
            <!DOCTYPE html><html><head>
            <link rel="alternate" type="application/rss+xml" href="/feed.xml">
            </head><body><h1>A blog</h1></body></html>
            """),
            "https://example.com/feed.xml": .status(500),
        ]
        do {
            _ = try await service.subscribe(to: "example.com")
            XCTFail("a feed that answers 500 must not become a subscription")
        } catch FeedService.FeedError.noFeed {
            XCTFail("a declared feed failing is not the absence of one")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("500"), error.localizedDescription)
        }
    }

    /// An article the feed listed with no body still gets its row: the headline and the
    /// link are real, and dropping it would hide an article the publisher did publish.
    func testAnArticleWithNoBodyStillAppearsInTheCatalog() async throws {
        StubProtocol.answer = .ok(feed("""
        <item>
          <title>Headline only</title>
          <link>https://example.com/1</link>
          <guid>tag:1</guid>
        </item>
        """))

        let book = try await service.subscribe(to: address)

        let chapter = try XCTUnwrap(try repo.chapters(bookId: book.id).first)
        XCTAssertEqual(chapter.title, "Headline only")
        XCTAssertFalse(chapter.isDownloaded)
    }

    // MARK: - Fetching one article's own page

    /// The claim that separates this from a refresh: the words are on the device before a
    /// single picture has been asked for.
    ///
    /// A refresh runs with the phone in a pocket and can afford to finish an article
    /// completely. This runs because somebody tapped a button and is watching the screen,
    /// and pictures are where the time goes — measured across thirteen real feeds, ninety
    /// per cent of a cold subscribe, thirty to forty seconds an article on the illustrated
    /// ones against four milliseconds to extract. Storing them together is what made
    /// fetching one article slower than opening it in a browser.
    func testFetchingAnArticlesPageStoresTheWordsBeforeAnyPicture() async throws {
        let (book, chapter) = try await summaryOnlyArticle()
        StubProtocol.answersByURL = [
            "https://example.com/1": .ok(Self.pageWithAPicture),
            Self.pictureURL: .bytes(Self.png(width: 800, height: 600)),
        ]

        let text = try await service.fetchFullText(for: chapter, in: book)

        XCTAssertTrue(
            text.blocks.contains { $0.kind == .image },
            "the page's picture has to reach the reader as a block, or there is nothing to fetch later"
        )
        XCTAssertEqual(
            try ChapterFileStore(root: tempRoot).readParagraphs(
                siteId: book.siteId, siteBookId: book.siteBookId,
                siteChapterId: chapter.siteChapterId
            ),
            // "A picture" is the image block's alt text, which is what stands in its place
            // until the file lands — so this is also the reader's view of the gap.
            [
                "The whole piece, which the feed only summarised.", "A picture",
                "The paragraph after it.",
            ]
        )
        XCTAssertEqual(
            storedPictures(), [],
            "nothing may have been downloaded yet — waiting for it is the whole complaint"
        )
    }

    /// And then the pictures arrive, without the reader having asked a second time.
    func testFetchingAnArticlesPicturesAfterwardsBringsThemToTheDevice() async throws {
        let (book, chapter) = try await summaryOnlyArticle()
        StubProtocol.answersByURL = [
            "https://example.com/1": .ok(Self.pageWithAPicture),
            Self.pictureURL: .bytes(Self.png(width: 800, height: 600)),
        ]
        let text = try await service.fetchFullText(for: chapter, in: book)

        let arrived = try await service.fetchImages(for: text, chapter: chapter, in: book)

        XCTAssertTrue(arrived, "the caller re-reads the article only when told something landed")
        XCTAssertEqual(storedPictures().count, 1)
    }

    /// A picture the publisher's host refuses is not a failure — the block keeps its
    /// address and the reader draws its alt text — but it must not claim to have landed
    /// either, or the reader rebuilds its layout to show exactly what is already on screen.
    func testAnArticleWhosePicturesRefuseToDownloadReportsNothingLanded() async throws {
        let (book, chapter) = try await summaryOnlyArticle()
        StubProtocol.answersByURL = [
            "https://example.com/1": .ok(Self.pageWithAPicture),
            Self.pictureURL: .status(403),
        ]
        let text = try await service.fetchFullText(for: chapter, in: book)

        let arrived = try await service.fetchImages(for: text, chapter: chapter, in: book)

        XCTAssertFalse(arrived)
        XCTAssertEqual(storedPictures(), [])
    }

    /// The other half of the same complaint, and the half nothing used to answer: a feed
    /// that published a paragraph and a "read more" rather than nothing at all.
    ///
    /// That article reads. Nothing fails, no error appears, and the reader is the only one
    /// who can see that the piece is longer where it lives — which is why the reader asking
    /// for it is the whole feature. Asking has to *replace* what the feed said: a fetch
    /// that stored the page beside the summary, or declined to overwrite one, would be a
    /// button that reports success and changes nothing on screen.
    func testFetchingThePageReplacesASummaryTheFeedAlreadyPublished() async throws {
        StubProtocol.answer = .ok(feed(item("1", body: "<p>The opening sentence… read more</p>")))
        let book = try await service.subscribe(to: address)
        let chapter = try XCTUnwrap(try repo.chapters(bookId: book.id).first)
        XCTAssertEqual(
            try storedParagraphs(of: chapter, in: book), ["The opening sentence… read more"],
            "the summary is what subscribing stores, and the state this is asked from"
        )
        StubProtocol.answersByURL = ["https://example.com/1": .ok(Self.wholeArticlePage)]

        _ = try await service.fetchFullText(for: chapter, in: book)

        XCTAssertEqual(
            try storedParagraphs(of: chapter, in: book),
            ["The opening sentence, and everything after it.", "Which the feed did not publish."]
        )
    }

    // MARK: - Helpers for one article's own page

    private static let pictureURL = "https://example.com/pic.png"

    /// The page behind an article the feed only summarised. The `<h1>` echoes the title,
    /// as a real article's does, and the extractor drops it — so what is asserted is the
    /// body alone.
    private static let wholeArticlePage = """
    <!DOCTYPE html><html><head><title>Article 1</title></head><body><article>
      <h1>Article 1</h1>
      <p>The opening sentence, and everything after it.</p>
      <p>Which the feed did not publish.</p>
    </article></body></html>
    """

    private func storedParagraphs(of chapter: Chapter, in book: Book) throws -> [String] {
        try ChapterFileStore(root: tempRoot).readParagraphs(
            siteId: book.siteId, siteBookId: book.siteBookId,
            siteChapterId: chapter.siteChapterId
        )
    }

    private static let pageWithAPicture = """
    <!DOCTYPE html><html><head><title>Headline only</title></head><body><article>
      <h1>Headline only</h1>
      <p>The whole piece, which the feed only summarised.</p>
      <img src="\(pictureURL)" width="800" height="600" alt="A picture">
      <p>The paragraph after it.</p>
    </article></body></html>
    """

    /// A subscription holding one article the publisher listed and gave no body for —
    /// the only state from which the reader offers to fetch the page.
    private func summaryOnlyArticle() async throws -> (Book, Chapter) {
        StubProtocol.answer = .ok(feed("""
        <item>
          <title>Headline only</title>
          <link>https://example.com/1</link>
          <guid>tag:1</guid>
        </item>
        """))
        let book = try await service.subscribe(to: address)
        return (book, try XCTUnwrap(try repo.chapters(bookId: book.id).first))
    }

    /// Picture files anywhere under the store, which is how "the words are stored" is told
    /// apart from "the whole article is stored" without asking the code under test.
    private func storedPictures() -> [String] {
        let walker = FileManager.default.enumerator(at: tempRoot, includingPropertiesForKeys: nil)
        return (walker?.compactMap { $0 as? URL } ?? [])
            .filter { ["png", "jpg", "jpeg"].contains($0.pathExtension.lowercased()) }
            .map(\.lastPathComponent)
            .sorted()
    }

    /// A real PNG, because `ArticleImages` sniffs the bytes and discards anything that is
    /// not a picture — a placeholder string would be indistinguishable from a 200 that
    /// returned a login page.
    private static func png(width: Int, height: Int) -> Data {
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        let size = CGSize(width: width, height: height)
        return UIGraphicsImageRenderer(size: size, format: format).pngData { context in
            UIColor.gray.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
    }
}
