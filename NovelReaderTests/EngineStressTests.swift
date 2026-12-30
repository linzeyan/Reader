import GRDB
import Network
import XCTest
@testable import NovelReader

/// Every storage, import, export, search and layout operation at the largest size a
/// reader could plausibly bring to it, one `PERF {json}` line per measurement.
///
/// Opt-in like the live suites: run it through `docs/scripts/stress.sh`, which builds
/// Release and keeps a simulator of its own, because this fills the app's real container
/// with a library of a thousand books. Methods run in name order and later ones read what
/// earlier ones stored.
@MainActor
final class EngineStressTests: XCTestCase {
    private var database: AppDatabase!
    private var repo: LibraryRepo!
    private var files: ChapterFileStore!
    private var downloads: DownloadStore!
    private var covers: CoverStore!
    private let scratch = URL.temporaryDirectory.appendingPathComponent("EngineStress")

    override func setUpWithError() throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["NOVELREADER_STRESS"] == "1",
            "Opt-in: run docs/scripts/stress.sh."
        )
        continueAfterFailure = true
        database = try AppDatabase.makeShared()
        repo = LibraryRepo(database: database)
        files = try ChapterFileStore.makeShared()
        downloads = DownloadStore(database: database, files: files)
        covers = try CoverStore.makeShared()
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    // MARK: - Import and export

    func test01ImportText30MB() async throws {
        for book in try repo.allBooks() { try repo.removeBookmark(bookId: book.id) }
        try downloads.delete(.everything)
        let file = scratch.appendingPathComponent("長篇.txt")
        try novel(chapters: 5_000, paragraphs: 40).write(to: file, atomically: true, encoding: .utf8)
        let importer = LocalBookImporter(repo: repo, downloads: downloads, fetcher: WebFetcher())
        let book = try await measure("import txt 5000 ch", bytes: size(of: file)) {
            try await importer.importBook(from: file) { _ in }
        }
        XCTAssertEqual(try repo.chapters(bookId: book.id).count, 5_000)
    }

    func test02ExportTextAndEpub() async throws {
        let book = try longBook()
        let chapters = try repo.chapters(bookId: book.id)
        let exporter = BookExporter(downloads: downloads, covers: covers)
        let text = try await measure("export txt 5000 ch") {
            try await exporter.export(book: book, chapters: chapters, format: .text) { _ in }
        }
        XCTAssertEqual(text.chapterCount, 5_000)
        let epub = try await measure("export epub 5000 ch") {
            try await exporter.export(book: book, chapters: Array(chapters.prefix(5_000)), format: .epub) { _ in }
        }
        let kept = scratch.appendingPathComponent("long.epub")
        try? FileManager.default.removeItem(at: kept)
        try FileManager.default.moveItem(at: epub.url, to: kept)
    }

    func test03ImportEpub() async throws {
        let file = scratch.appendingPathComponent("long.epub")
        let importer = LocalBookImporter(repo: repo, downloads: downloads, fetcher: WebFetcher())
        let book = try await measure("import epub 5000 ch", bytes: size(of: file)) {
            try await importer.importBook(from: file) { _ in }
        }
        XCTAssertEqual(try repo.chapters(bookId: book.id).count, 5_000)
        try downloads.delete(.book(book))
        try repo.removeBookmark(bookId: book.id)
    }

    func test04ComicArchive() async throws {
        let book = try repo.bookmark(siteId: "comics.example", siteBookId: "stress", kind: .comic, title: "長篇漫畫")
        try repo.replaceCatalog(bookId: book.id, entries: (0..<40).map {
            (siteChapterId: "c\($0)", title: "第\($0 + 1)話", url: "https://comics.example/\($0)")
        })
        let pages = (0..<20).map { page(number: $0) }
        try measure("save one comic chapter, 20 pages") {
            try downloads.save(pages: pages, book: book, siteChapterId: "c0")
        }
        for chapter in 1..<40 { try downloads.save(pages: pages, book: book, siteChapterId: "c\(chapter)") }
        let chapters = try repo.chapters(bookId: book.id)
        let export = try await measure("export comic 800 pages", bytes: pages.reduce(0) { $0 + $1.count } * 40) {
            try await ComicExporter(files: files, covers: covers).export(book: book, chapters: chapters) { _ in }
        }
        let importer = ComicArchiveImporter(repo: repo, downloads: downloads, covers: covers)
        let back = try await measure("import comic 800 pages", bytes: size(of: export.urls[0])) {
            try await importer.importComic(from: export.urls[0]) { _ in }
        }
        XCTAssertEqual(try repo.chapters(bookId: back.id).count, 40)
        try downloads.delete(.book(book))
        try repo.removeBookmark(bookId: book.id)

        // One folder and no chapters, which is how most single volumes are packed.
        let flat = scratch.appendingPathComponent("flat.cbz")
        try? FileManager.default.removeItem(at: flat)
        let builder = try ZipBuilder(creating: flat)
        for index in 0..<800 {
            try builder.append(ZipBuilder.Entry(
                name: String(format: "%04d.jpg", index), data: pages[index % pages.count], compressed: false
            ))
        }
        try builder.finish()
        let volume = try await measure("import flat cbz 800 pages", bytes: size(of: flat)) {
            try await importer.importComic(from: flat) { _ in }
        }
        try downloads.delete(.book(volume))
        try repo.removeBookmark(bookId: volume.id)
    }

    // MARK: - Library

    func test05FullTextSearch() throws {
        var indexed = 0
        try measure("index 5000 ch") {
            while case let count = try downloads.indexPendingText(), count > 0 { indexed += count }
        }
        let search = LibrarySearch(database: database, files: files, repo: repo)
        for (label, query) in [("common", "城門"), ("common long", "慢慢地走"), ("absent", "量子糾纏態"), ("absent short", "鑫龘")] {
            let hits = try measure("search \(label), \(query.count) chars") { try search.hits(for: query) }
            print("  hits \(hits.count)")
        }
    }

    func test06Shelf() throws {
        for index in 0..<1_000 {
            let book = try repo.bookmark(
                siteId: "site\(index % 20).example", siteBookId: "\(index)", title: "第\(index)號藏書",
                author: "作者\(index % 200)"
            )
            try repo.replaceCatalog(bookId: book.id, entries: (0..<50).map {
                (siteChapterId: "\($0)", title: "第\($0)章", url: "https://site.example/\(index)/\($0)")
            })
            try repo.updateProgress(bookId: book.id, position: .chapterStart("\(index % 50)"))
        }
        let books = try measure("allBooks 1000") { try repo.allBooks() }
        let counts = try measure("newChapterCounts 1000") { try repo.newChapterCounts() }
        _ = try measure("lastReadChapterIndexes 1000") { try repo.lastReadChapterIndexes() }
        _ = try measure("recentlyRead 50") { try repo.recentlyRead(limit: 50) }
        let sources = Dictionary(grouping: books, by: \.siteId).map {
            LibrarySource(siteId: $0.key, name: $0.key, books: $0.value)
        }
        for grouping in LibraryGrouping.allCases {
            _ = measure("shelf sections by \(grouping.rawValue)") {
                LibraryShelf.sections(
                    from: sources, sort: .allCases[0], grouping: grouping,
                    onlyWithNewChapters: false, newChapterCounts: counts
                )
            }
        }
    }

    func test07Catalog() throws {
        let book = try repo.bookmark(siteId: "site0.example", siteBookId: "catalog", title: "五千章")
        let entries = (0..<5_000).map {
            (siteChapterId: "\($0)", title: "第\($0)章 夜雨", url: "https://site0.example/c/\($0)")
        }
        try measure("replaceCatalog 5000 first") { try repo.replaceCatalog(bookId: book.id, entries: entries) }
        try measure("replaceCatalog 5000 unchanged") { try repo.replaceCatalog(bookId: book.id, entries: entries) }
        try measure("replaceCatalog 5000 one inserted first") {
            try repo.replaceCatalog(
                bookId: book.id,
                entries: [(siteChapterId: "x", title: "序", url: "https://site0.example/c/x")] + entries
            )
        }
        _ = try measure("chapters 5001") { try repo.chapters(bookId: book.id) }

        let feed = try repo.bookmark(siteId: "feed.example", siteBookId: "f", kind: .feed, title: "訂閱")
        let articles = (0..<1_000).map {
            (siteChapterId: "a\($0)", title: "文章\($0)", url: "https://feed.example/\($0)",
             publishedAt: Date(timeIntervalSince1970: Double($0) * 3_600) as Date?)
        }
        try measure("mergeCatalog 1000 first") { _ = try repo.mergeCatalog(bookId: feed.id, entries: articles) }
        try measure("mergeCatalog 1000 again") { _ = try repo.mergeCatalog(bookId: feed.id, entries: articles) }
        let window = articles.suffix(49) + [
            (siteChapterId: "new", title: "新", url: "https://feed.example/new", publishedAt: Date() as Date?),
        ]
        try measure("mergeCatalog 50 of 1000, one new") {
            _ = try repo.mergeCatalog(bookId: feed.id, entries: Array(window))
        }
    }

    func test08Backup() throws {
        let book = try longBook()
        for index in 0..<5_000 {
            try repo.addHighlight(
                bookId: book.id, siteChapterId: String(format: "%05d", index + 1),
                selection: TextSelection(
                    start: TextAnchor(paragraph: 1, characterOffset: 0),
                    end: TextAnchor(paragraph: 1, characterOffset: 20), text: String(sentence(index).prefix(20))
                )
            )
        }
        _ = try measure("highlights 5000") { try repo.highlights(bookId: book.id) }
        let suite = "EngineStress.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let targets = LibraryBackup.Settings.Targets(
            reader: ReaderSettings(defaults: defaults), library: LibrarySettings(defaults: defaults),
            downloads: DownloadSettings(defaults: defaults), feeds: FeedRetentionSettings(defaults: defaults)
        )
        let sites = SiteStore(directory: scratch.appendingPathComponent("sites"))
        let backup = try measure("backup capture 1000 books") {
            try LibraryBackup.capture(repo: repo, sites: sites, settings: targets)
        }
        let data = try measure("backup encode") { try LibraryBackup.encoder().encode(backup) }
        let read = try measure("backup read", bytes: data.count) { try LibraryBackup.read(data) }
        let empty = LibraryRepo(database: try AppDatabase.makeInMemory())
        _ = try measure("backup restore into empty") {
            try read.restore(into: empty, sites: sites, settings: targets)
        }
    }

    func test09StorageSizes() async throws {
        _ = measure("size of everything") { downloads.size(of: .everything) }
        let books = try repo.allBooks()
        let cache = try ChapterCache.makeShared()
        _ = await measure("cache sizes 1000 books") { await cache.sizes(of: books) }
    }

    func test13DeleteChapters() throws {
        let book = try longBook()
        let chapters = try repo.chapters(bookId: book.id).prefix(500)
        try measure("delete 500 ch") {
            try downloads.delete(chapters.map(\.siteChapterId), of: book)
        }
        try measure("reclaim 500 ch") { try downloads.reclaimDeleted() }
        try measure("delete rest of book") { try downloads.delete(.book(book)) }
        let reclaiming = Task.detached { [downloads] in try downloads!.reclaimDeleted() }
        var longest = 0.0
        while try repo.database.writer.read({ try FullTextIndex.orphans(in: $0).count }) > 0 {
            let started = CACurrentMediaTime()
            _ = try repo.book(id: book.id)
            longest = max(longest, (CACurrentMediaTime() - started) * 1_000)
        }
        Meter.print(["name": "longest read during reclaim", "ms": longest, "main_gap_ms": longest])
        _ = reclaiming
    }

    /// The books `StressUITests` testC–testF leave moving on their own or tap through: large
    /// pages in short chapters, and chapters of both kinds that never fill the screen.
    /// Named to run before `test14ReadingHistory`, so the older books stay on top of the list.
    func test13SeedMovingBooks() throws {
        let large = (0..<5).map { page(number: $0, size: CGSize(width: 2_400, height: 3_600)) }
        try seedComic("自動翻頁漫畫", chapters: 60, pages: large)
        try seedComic("短條漫畫", chapters: 900, pages: [page(number: 0, size: CGSize(width: 1_600, height: 800))])
        try seedNovel("中篇", chapters: 120, paragraphs: 10)
        try seedNovel("短札", chapters: 900, paragraphs: 3)
        try seedNovel("一句", chapters: 3_000, paragraphs: 1, characters: 12)
        for round in 1...3 {
            _ = measure("decode comic page 2400x3600, \(round)", bytes: large[round].count) {
                ComicPageStore.decode(large[round], fitting: 402, scale: 3)
            }
        }
    }

    private func seedComic(_ title: String, chapters: Int, pages: [Data]) throws {
        let book = try seedBook(title, kind: .comic, chapters: chapters)
        for chapter in 0..<chapters { try downloads.save(pages: pages, book: book, siteChapterId: "\(chapter)") }
    }

    private func seedNovel(_ title: String, chapters: Int, paragraphs: Int, characters: Int = .max) throws {
        let book = try seedBook(title, kind: .novel, chapters: chapters)
        for chapter in 0..<chapters {
            try downloads.save(
                paragraphs: (0..<paragraphs).map { String(sentence(chapter * paragraphs + $0).prefix(characters)) },
                book: book, siteChapterId: "\(chapter)"
            )
        }
    }

    private func seedBook(_ title: String, kind: SiteRule.Kind, chapters: Int) throws -> Book {
        let book = try repo.bookmark(siteId: "moving.invalid", siteBookId: title, kind: kind, title: title)
        try repo.replaceCatalog(bookId: book.id, entries: (0..<chapters).map {
            (siteChapterId: "\($0)", title: "第\($0 + 1)回", url: "https://moving.invalid/\($0)")
        })
        try repo.updateProgress(bookId: book.id, position: .chapterStart("0"))
        return book
    }

    /// Puts the long novel and the long comic at the top of the reading history, which is
    /// where `StressUITests` opens them from.
    func test14ReadingHistory() throws {
        let books = try repo.books(siteId: Book.localSiteId)
        let comic = try XCTUnwrap(books.first { $0.kind == .comic })
        let long = try longBook()
        for book in [comic, long] {
            let first = try XCTUnwrap(repo.chapters(bookId: book.id).first)
            try repo.updateProgress(bookId: book.id, position: .chapterStart(first.siteChapterId))
        }
    }

    /// Sixty imported comics, whose covers are their first pages at full size.
    func test15ComicShelf() throws {
        let cover = page(number: 0)
        for index in 0..<60 {
            let book = try repo.bookmark(
                siteId: Book.localSiteId, siteBookId: "cover\(index)", kind: .comic, title: "漫畫\(index)"
            )
            try covers.save(cover, for: book)
        }
    }

    /// Thirty articles of twenty photographs each, stored at the size `ArticleImages` keeps.
    func test16IllustratedFeed() throws {
        let book = try repo.bookmark(
            siteId: Book.feedSiteId, siteBookId: "https://feed.invalid/rss", kind: .feed, title: "圖文訂閱"
        )
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let photo = UIGraphicsImageRenderer(size: CGSize(width: 2_048, height: 1_536), format: format)
            .jpegData(withCompressionQuality: 0.8) { context in
                for index in 0..<3_000 {
                    UIColor(hue: CGFloat(index * 37 % 100) / 100, saturation: 0.5, brightness: 0.9, alpha: 1).setFill()
                    context.fill(CGRect(x: index * 97 % 2_048, y: index * 61 % 1_536, width: 60, height: 60))
                }
            }
        try repo.mergeCatalog(bookId: book.id, entries: (0..<30).map {
            ("a\($0)", "圖文 \($0)", "https://feed.invalid/\($0)", Date(timeIntervalSinceNow: Double($0 - 31) * 3_600))
        })
        for article in 0..<30 {
            var blocks: [ArticleBlock] = []
            for picture in 0..<20 {
                let name = String(format: "%03d.jpg", blocks.count + 1)
                blocks.append(.paragraph(sentence(article * 20 + picture) + sentence(picture)))
                try downloads.write(image: photo, named: name, book: book, siteChapterId: "a\(article)")
                blocks.append(ArticleBlock(kind: .image, runs: [], image: ImageRef(
                    source: "https://feed.invalid/\(name)", file: name, width: 2_048, height: 1_536
                )))
            }
            try downloads.save(blocks: blocks, book: book, siteChapterId: "a\(article)")
        }
        try repo.updateProgress(bookId: book.id, position: .chapterStart("a0"))
    }

    /// The five-thousand-chapter catalog as a book being read halfway in, with two hundred of
    /// its chapters on the device and the first of them three hundred thousand characters long.
    func test18NetworkNovel() throws {
        let book = try XCTUnwrap(repo.allBooks().first { $0.title == "五千章" })
        let chapters = try repo.chapters(bookId: book.id)
        for chapter in chapters[2_400..<2_600] {
            let count = chapter.index == 2_400 ? 6_000 : 40
            try downloads.save(
                paragraphs: (0..<count).map(sentence), book: book, siteChapterId: chapter.siteChapterId
            )
        }
        try repo.updateProgress(bookId: book.id, position: .chapterStart(chapters[2_500].siteChapterId))
        _ = try SiteStore.makeShared().importRule(data: Data("""
        {
          "id": "site0.example", "name": "site0", "host": "site0.example", "kind": "novel",
          "urls": {
            "book": "https://site0.example/b/{bookId}", "catalog": "https://site0.example/b/{bookId}/",
            "chapter": "https://site0.example/c/{chapterId}"
          },
          "idPatterns": { "bookId": "/b/([a-z0-9]+)", "chapterId": "/c/([0-9x]+)" },
          "book": { "title": { "selector": "h1" } },
          "catalog": { "container": "#catalog", "linkSelector": "a", "order": "ascending" },
          "chapter": { "titleSelectors": ["h1"], "contentSelectors": ["#content"], "stripSelectors": [] }
        }
        """.utf8))
    }

    // MARK: - Network, answered by this process

    /// A chapter split over twenty pages of ten images, read whole, then with a page that
    /// fails, one that repeats another, and links that never leave the chapter.
    func test20SplitComicChapter() async throws {
        @Sendable func images(_ part: Int) -> Range<Int> { (part - 1) * 10..<part * 10 }
        @Sendable func next(_ part: Int) -> String { part < 20 ? "/c/5?p=\(part + 1)" : "/c/6" }

        try await readSplit("split comic 20 parts, first") { ($0, images($0), next($0)) }
        try await readSplit("split comic 20 parts") { ($0, images($0), next($0)) }
        try await readSplit("split comic, part 20 empty") { ($0, $0 == 20 ? 0..<0 : images($0), next($0)) }
        try await readSplit("split comic, part 11 repeats 10") { ($0, images($0 == 11 ? 10 : $0), next($0)) }
        try await readSplit("split comic, part 20 links to 1") { ($0, images($0), $0 == 20 ? "/c/5?p=1" : next($0)) }
        // Stopped by the server at a hundred, or a reader without a limit would never end.
        try await readSplit("split comic, last part links to itself anew") { part in
            (part, images(min(part, 20)), part < 100 ? "/c/5?p=\(part + 1)" : "/c/6")
        }
    }

    private func readSplit(
        _ name: String, _ part: @escaping @Sendable (Int) -> (Int, Range<Int>, String)
    ) async throws {
        let server = try PageServer { path in
            let number = path.split(separator: "=").last.flatMap { Int($0) } ?? 1
            let (_, images, next) = part(number)
            return """
            <html><head><title>第5話</title></head><body><h1>第5話</h1><div id="pics">
            \(images.map { "<img data-src=\"https://m\(number % 3).comic.invalid/5/\($0).jpg\">" }.joined())
            </div><a id="next" href="\(next)">下一頁</a></body></html>
            """
        }
        defer { server.stop() }
        let rule = try JSONDecoder().decode(SiteRule.self, from: Data("""
        {
          "id": "parts.invalid", "name": "parts", "host": "127.0.0.1", "kind": "comic",
          "urls": { "book": "\(server.address)/b/{bookId}", "catalog": "\(server.address)/b/{bookId}",
                    "chapter": "\(server.address)/c/{chapterId}" },
          "idPatterns": { "bookId": "/b/([0-9]+)", "chapterId": "/c/([0-9]+)" },
          "book": { "title": { "meta": "og:title" } },
          "catalog": { "container": "#chapters", "linkSelector": "a", "order": "ascending" },
          "images": { "strategies": [{ "type": "dom", "selector": "#pics img", "attributes": ["data-src"] }],
                      "waitFor": "#pics", "nextPageSelector": "a#next" }
        }
        """.utf8))
        let fetcher = WebFetcher()
        let host = HeadlessHost(webView: fetcher.webView)
        defer { host.tearDown() }
        let service = BookService(fetcher: fetcher, repo: LibraryRepo(database: try AppDatabase.makeInMemory()))
        let chapter = Chapter(
            id: "p|1|5", bookId: "p|1", siteChapterId: "5", index: 0, title: "第5話", url: server.address + "/c/5"
        )
        let read = await measure(name) { try? await service.chapterImageURLs(rule: rule, chapter: chapter) }
        let asked = server.asked.filter { $0.hasPrefix("/c/5") }
        Meter.print([
            "name": name + ", counts", "ms": 0, "main_gap_ms": 0, "images": read?.count ?? 0,
            "requests": asked.count, "requests_repeated": asked.count - Set(asked).count,
        ])
    }

    // MARK: - Parsing

    func test10Feeds() throws {
        let items = (0..<2_000).map { index in
            """
            <item><title>文章 \(index)</title><link>https://feed.example/\(index)</link><guid>g\(index)</guid>
            <pubDate>Tue, 22 Dec 2026 08:00:00 +0800</pubDate>
            <description><![CDATA[<p>\(sentence(index))</p><p>\(sentence(index + 1))</p><img src="https://feed.example/\(index).jpg">]]></description></item>
            """
        }.joined()
        let rss = Data("<?xml version=\"1.0\"?><rss version=\"2.0\"><channel><title>t</title>\(items)</channel></rss>".utf8)
        let url = try XCTUnwrap(URL(string: "https://feed.example/rss"))
        _ = try measure("parse feed 2000 items", bytes: rss.count) { try FeedParser.parse(rss, url: url) }
        let list = (0..<1_000).map { OPML.Subscription(title: "站\($0)", address: "https://f\($0).example/rss") }
        let opml = Data(OPML.document(title: "t", subscriptions: list).utf8)
        XCTAssertEqual(measure("parse opml 1000", bytes: opml.count) { OPML.subscriptions(in: opml) }.count, 1_000)
    }

    // MARK: - Reading

    func test11ChineseScript() throws {
        for (size, count) in [("30k", 150), ("300k", 1_500)] {
            let text = (0..<count).map { sentence($0) + sentence($0 + 7) + sentence($0 + 13) }
            for target in ChineseScript.Target.allCases {
                for depth in [ChineseScript.Depth.characters, .phrases] {
                    let script = ChineseScript(depth: depth, target: target)
                    ChineseText.prewarm(script)
                    _ = measure("script \(target.rawValue)/\(depth.rawValue) \(size)") {
                        text.map { ChineseText.rendered($0, in: script) }
                    }
                }
            }
        }
    }

    func test12Layout() throws {
        for (size, count) in [("30k", 150), ("300k", 1_500)] {
            let paragraphs = (0..<count).map { sentence($0) + sentence($0 + 7) + sentence($0 + 13) }
            let text = measure("compose \(size)") {
                ChapterText(title: "第一章", paragraphs: paragraphs, typography: Self.typography)
            }
            measure("paginate first page \(size)") {
                ChapterPaginator(text: text, pageSize: CGSize(width: 350, height: 700)).paginate(through: 0)
            }
            measure("paginate all \(size)") {
                ChapterPaginator(text: text, pageSize: CGSize(width: 350, height: 700)).paginateAll()
            }
            let column = measure("column layout \(size)") {
                let column = ChapterColumn(text: text, width: 350)
                column.layOut()
                return column
            }
            measure("column draw one screen \(size)") {
                _ = UIGraphicsImageRenderer(size: CGSize(width: 350, height: 800)).image { context in
                    column.draw(CGRect(x: 0, y: 4_000, width: 350, height: 800), in: context.cgContext)
                }
            }
            _ = measure("speech sentences \(size)") {
                SpeechScript.sentences(
                    chapterIndex: 0, siteChapterId: "1", title: "第一章", paragraphs: paragraphs, script: .off
                )
            }
        }
    }

    /// What turning to an illustrated article costs, and the first time one of its
    /// pictures is drawn.
    func test17IllustratedArticle() throws {
        let book = try XCTUnwrap(repo.books(siteId: Book.feedSiteId).first { $0.title == "圖文訂閱" })
        let blocks = try XCTUnwrap(files.readBlocks(
            siteId: book.siteId, siteBookId: book.siteBookId, siteChapterId: "a0"
        ))
        let layout = ArticleLayout(
            width: 361, maxImageHeight: 640,
            directory: downloads.imageDirectory(book: book, siteChapterId: "a0"), displayScale: 3
        )
        let text = measure("compose article 20 photos") {
            ChapterText(title: "圖文 0", blocks: blocks, typography: Self.typography, layout: layout)
        }
        let paginator = measure("paginate article") {
            let paginator = ChapterPaginator(text: text, pageSize: CGSize(width: 361, height: 700))
            paginator.paginateAll()
            return paginator
        }
        for page in 0..<3 {
            measure("draw article page \(page)") {
                _ = UIGraphicsImageRenderer(size: CGSize(width: 361, height: 700)).image {
                    paginator.draw(page: page, in: $0.cgContext, clippedTo: CGRect(x: 0, y: 0, width: 361, height: 700))
                }
            }
        }
    }

    // MARK: - Fixtures

    private static let typography = ReaderTypography(
        body: .systemFont(ofSize: 18), title: .systemFont(ofSize: 22, weight: .semibold),
        lineSpacing: 9, paragraphSpacing: 14, color: .black
    )

    private func longBook() throws -> Book {
        try XCTUnwrap(repo.books(siteId: Book.localSiteId).first { $0.title == "長篇" })
    }

    /// Fifty characters, different for every number so that no index or dictionary gets to
    /// see the same trigram stream twice, with simplified words the script tiers work on.
    private func sentence(_ seed: Int) -> String {
        var state = UInt64(truncatingIfNeeded: seed &* 2_654_435_761 &+ 1)
        var out = ""
        for _ in 0..<44 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            out.append(Self.pool[Int(state >> 33) % Self.pool.count])
        }
        return out + (seed % 9 == 0 ? "城門慢慢地走。" : "头发干净了。")
    }

    private static let pool = Array(
        "的一是不了在人有我他這中大來上個國到說們為子和你地出道也時年得就那要下以生會自著去之過家學對可她里后小么心多天而能好都然沒日于起還發成事只作當想看文無開手十用主行方又如前所本見經頭面公同三已老從動兩長知民樣現分將外但身些與高意進把法此實回二理美點月明其種聲全工己話兒者向情部正名定女問力機給等幾很業最間新什打便位因重被走電四第門相次東政海口使教西再平真聽世氣信北少關並內加化由卻代軍產入先山五太水萬市眼體別處總才場師書比住員九笑性通目華報立馬命張活難神數件安表原車白應路期叫死常提感金何更反合放做系計或司利受光王果親界及今京務制解各任至清物台象記邊共風戰干接它許八特覺望直服毛林題建南度統色字請交愛讓認算論百吃義科怎元社術結六功指思非流每青管夫連遠資隊跟帶花快條院變聯言權往展該領傳近留紅治決周保達辦運武半候七必城父強步完革深區即求品士轉量空甚眾技輕程告江語英基派滿式李息寫呢識極令黃德收臉錢黨倒未持取設始版雙歷越史商千片容研像找友孩站廣改議形委早房音火際則首單據導影失拿網香似斯專石若兵弟誰校讀志飛觀爭究包組造落視濟喜離雖壞興斷"
    )

    private func novel(chapters: Int, paragraphs: Int) -> String {
        var out = ""
        for chapter in 0..<chapters {
            out += "第\(chapter + 1)章 夜雨\(chapter)\n"
            for paragraph in 0..<paragraphs { out += "　　" + sentence(chapter * paragraphs + paragraph) + "\n" }
        }
        return out
    }

    /// A page as a scanlation serves it: 1600×2400, noisy enough that the JPEG stays big.
    private func page(number: Int, size: CGSize = CGSize(width: 1_600, height: 2_400)) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format)
            .jpegData(withCompressionQuality: 0.8) { context in
                for index in 0..<6_000 {
                    let hue = CGFloat((index * 37 + number * 11) % 100) / 100
                    UIColor(hue: hue, saturation: 0.5, brightness: 0.9, alpha: 1).setFill()
                    context.fill(CGRect(
                        x: index * 97 % Int(size.width), y: index * 61 % Int(size.height), width: 40, height: 40
                    ))
                }
            }
    }

    private func size(of url: URL) -> Int {
        (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
    }

    // MARK: - Measuring

    @discardableResult
    private func measure<T>(_ name: String, bytes: Int = 0, _ work: () throws -> T) rethrows -> T {
        let meter = Meter()
        defer { meter.report(name, bytes: bytes) }
        return try work()
    }

    @discardableResult
    private func measure<T>(_ name: String, bytes: Int = 0, _ work: () async throws -> T) async rethrows -> T {
        let meter = Meter()
        defer { meter.report(name, bytes: bytes) }
        return try await work()
    }
}

/// Wall time, process CPU time, the footprint before and at its highest, and the longest
/// the main thread went without answering, from a thread of its own.
private final class Meter: @unchecked Sendable {
    private let started = Date()
    private let cpu = Meter.cpuSeconds()
    private let before = TraceLog.footprintMB()
    private let lock = NSLock()
    private var peak = 0
    private var longestGap = 0.0
    private var lastAnswer = Date()
    private var isDone = false

    init() {
        peak = before
        Thread.detachNewThread { [self] in
            var waiting = false
            while true {
                lock.lock()
                let done = isDone
                peak = max(peak, TraceLog.footprintMB())
                longestGap = max(longestGap, Date().timeIntervalSince(lastAnswer))
                if !waiting { lastAnswer = Date() }
                lock.unlock()
                if done { return }
                if !waiting {
                    waiting = true
                    DispatchQueue.main.async { [self] in
                        lock.lock()
                        longestGap = max(longestGap, Date().timeIntervalSince(lastAnswer))
                        lastAnswer = Date()
                        lock.unlock()
                        waiting = false
                    }
                }
                usleep(2_000)
            }
        }
    }

    func report(_ name: String, bytes: Int) {
        let seconds = Date().timeIntervalSince(started)
        lock.lock()
        isDone = true
        let highest = max(peak, TraceLog.footprintMB())
        let gap = max(longestGap, Date().timeIntervalSince(lastAnswer))
        lock.unlock()
        let fields: [String: Any] = [
            "name": name, "ms": (seconds * 10_000).rounded() / 10,
            "cpu_ms": ((Meter.cpuSeconds() - cpu) * 1_000).rounded(),
            "main_gap_ms": (gap * 1_000).rounded(), "mb_before": before, "mb_peak": highest,
            "mb_after": TraceLog.footprintMB(), "input_mb": Double(bytes / 10_000) / 100,
        ]
        Meter.print(fields)
    }

    static func print(_ fields: [String: Any]) {
        let blank: [String: Any] = [
            "cpu_ms": 0, "mb_before": 0, "mb_peak": 0, "mb_after": 0, "input_mb": 0,
        ]
        let all = blank.merging(fields) { $1 }
        let json = (try? JSONSerialization.data(withJSONObject: all, options: .sortedKeys)) ?? Data()
        Swift.print("PERF " + String(decoding: json, as: UTF8.self))
    }

    private static func cpuSeconds() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
            + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000
    }
}

/// Answers every GET on loopback with the page `page` makes of its path, and remembers what
/// it was asked for.
private final class PageServer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "PageServer")
    private let listener: NWListener
    private let page: @Sendable (String) -> String
    private var paths: [String] = []

    var address: String { "http://127.0.0.1:\(listener.port?.rawValue ?? 0)" }
    var asked: [String] { queue.sync { paths } }

    init(page: @escaping @Sendable (String) -> String) throws {
        self.page = page
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.newConnectionHandler = { [weak self] in self?.answer($0) }
        listener.start(queue: queue)
        _ = ready.wait(timeout: .now() + 5)
    }

    func stop() { listener.cancel() }

    private func answer(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [self] data, _, _, _ in
            let words = String(decoding: data ?? Data(), as: UTF8.self).split(separator: " ", maxSplits: 2)
            guard words.count > 1 else { return connection.cancel() }
            paths.append(String(words[1]))
            let body = Data(page(String(words[1])).utf8)
            let head = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\n"
                + "Content-Length: \(body.count)\r\nConnection: close\r\n\r\n"
            connection.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in connection.cancel() })
        }
    }
}
