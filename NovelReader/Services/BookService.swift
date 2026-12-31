import Foundation

/// Fetches book metadata, catalogs and chapter text through the rule engine.
///
/// Everything site-specific arrives as a `SiteRule`; this type only knows how to
/// drive the fetcher and how to reconcile what comes back with the database.
@MainActor
final class BookService {
    /// The site-provided description of a book, before it becomes a bookmark.
    struct Info: Equatable {
        var title: String
        var author: String?
        var cover: String?
        var category: String?
        var status: String?
        var intro: String?
        var latestChapter: String?
    }

    enum ServiceError: LocalizedError {
        case badURL
        case noTitle
        case emptyCatalog
        case emptyChapter
        case refused

        var errorDescription: String? {
            switch self {
            case .badURL: return String(localized: "error.badURL")
            case .noTitle: return String(localized: "error.noTitle")
            case .emptyCatalog: return String(localized: "error.emptyCatalog")
            case .emptyChapter: return String(localized: "error.emptyChapter")
            case .refused: return String(localized: "error.refused")
            }
        }
    }

    private let fetcher: WebFetcher
    private let repo: LibraryRepo

    init(fetcher: WebFetcher, repo: LibraryRepo) {
        self.fetcher = fetcher
        self.repo = repo
    }

    // MARK: - Book page

    func info(rule: SiteRule, siteBookId: String) async throws -> Info {
        try rule.requireWebAddresses()
        guard let url = rule.bookURL(bookId: siteBookId) else { throw ServiceError.badURL }
        let script = try ExtractorScript.book(rule)
        let payload = try await fetcher.fetch(
            url, extracting: script, as: ExtractorScript.BookPayload.self, signIn: rule.signIn
        )
        guard let title = payload.title, !title.isEmpty else { throw ServiceError.noTitle }
        return Info(
            title: title, author: payload.author, cover: payload.cover,
            category: payload.category, status: payload.status,
            intro: payload.intro, latestChapter: payload.latestChapter
        )
    }

    // MARK: - Catalog

    /// One row of the chapter index, as the catalog says it.
    typealias CatalogEntry = (siteChapterId: String, title: String, url: String)

    /// Fetches the catalog and writes it over the book's chapter index.
    @discardableResult
    func refreshCatalog(rule: SiteRule, book: Book) async throws -> [Chapter] {
        try rule.requireWebAddresses()
        guard let url = rule.catalogURL(bookId: book.siteBookId) else { throw ServiceError.badURL }
        let script = try ExtractorScript.catalog(rule)
        let payload = try await fetcher.fetch(
            url, extracting: script, as: ExtractorScript.CatalogPayload.self, signIn: rule.signIn,
            waitingFor: rule.catalog.waitFor,
            readyWhen: try rule.catalog.readySelector.map(ExtractorScript.matches)
        )

        // Off the main actor. A long serial's catalog is rewritten row by row — on an XR
        // 1,838 chapters took 530–610ms — and it lands while the book screen is on show
        // and being scrolled, so on the main actor it was a freeze the reader could feel.
        let repo = self.repo
        let bookId = book.id
        let siteBookId = book.siteBookId
        return try await Task.detached(priority: .userInitiated) {
            let entries = Self.entries(from: payload, rule: rule, siteBookId: siteBookId)
            guard !entries.isEmpty else { throw ServiceError.emptyCatalog }
            try repo.replaceCatalog(bookId: bookId, entries: entries)
            return try repo.chapters(bookId: bookId)
        }.value
    }

    /// Turns what the extractor found on a catalog page into chapter index rows.
    ///
    /// Links are filtered through `idPatterns.chapterId` rather than trusted
    /// wholesale: a CSS selector broad enough to catch every chapter (several of
    /// these catalogs have no container of their own) also catches navigation,
    /// "latest chapters" teasers and cross-links to other books. The id pattern is
    /// the only thing that actually says "this is a chapter of this book".
    ///
    /// Pure — `nonisolated` so the whole filter is testable without a network, the
    /// same arrangement `dropping(_:from:)` uses.
    nonisolated static func entries(
        from payload: ExtractorScript.CatalogPayload, rule: SiteRule, siteBookId: String
    ) -> [CatalogEntry] {
        var seen = Set<String>()
        var entries: [CatalogEntry] = []
        // A catalog read from lines or JSON carries its chapter ids already: there is
        // no link text to match a pattern against.
        let carriesIds = rule.catalog.carriesChapterIds
        for entry in payload.entries {
            // `entry.url` is the link's href unless the rule named an attribute, in
            // which case it is that attribute's raw contents — a JavaScript call on
            // the one site that needs it. Matched as text either way, because that
            // raw form is not a URL and `URL(string:)` would either refuse it or
            // invent one.
            guard let chapterId = carriesIds ? entry.url : rule.chapterId(inLinkText: entry.url)
            else { continue }
            // A chapter link that carries a *different* book id belongs to another
            // book; one that carries none is accepted, since not every site puts
            // the book id in its chapter path.
            if let owner = rule.bookId(inLinkText: entry.url), owner != siteBookId { continue }
            // The site's own link wins where there is one — some of these templates
            // do not round-trip through `{bookId}/{chapterId}`. Where the catalog
            // links nowhere, the template is the only address there is.
            let url: String
            if rule.catalog.linkAttribute == nil, !carriesIds {
                guard URL(string: entry.url) != nil else { continue }
                url = entry.url
            } else {
                guard let rebuilt = rule.chapterURL(bookId: siteBookId, chapterId: chapterId)
                else { continue }
                url = rebuilt.absoluteString
            }
            guard seen.insert(chapterId).inserted else { continue }
            // The catalog is typeset the same way as the chapters it names — the
            // vertical-reader site titles a preface 「原序︵趙苕狂︶」.
            let title = replacing(rule.chapter?.replacements, in: [entry.title])[0]
            entries.append((chapterId, title, url))
        }
        return entries
    }

    // MARK: - Chapter text

    /// Reads one chapter's paragraphs. The chapter's stored URL is preferred over
    /// a rebuilt one — the catalog gave us the link the site itself uses, and some
    /// sites' templates do not round-trip through `{bookId}/{chapterId}`.
    ///
    /// Retried once when the page yields nothing. Observed on ad-heavy sites: an
    /// ad script navigates the page out from under the extractor, so the script
    /// runs against a document that has no chapter in it. A second attempt lands
    /// on the real page. Bounded to one retry — a chapter that is genuinely empty
    /// must surface as an error, not as a loop against the site.
    func chapterParagraphs(rule: SiteRule, chapter: Chapter) async throws -> [String] {
        do {
            return try await fetchParagraphs(rule: rule, chapter: chapter)
        } catch ServiceError.emptyChapter {
            return try await fetchParagraphs(rule: rule, chapter: chapter)
        }
    }

    private func fetchParagraphs(rule: SiteRule, chapter: Chapter) async throws -> [String] {
        try rule.requireWebAddresses()
        guard let url = URL(string: chapter.url) else { throw ServiceError.badURL }
        let script = try ExtractorScript.chapter(rule)
        let payload = try await fetcher.fetch(
            url, extracting: script, as: ExtractorScript.ChapterPayload.self, signIn: rule.signIn,
            waitingFor: rule.chapter?.waitFor
        )
        let paragraphs = Self.dropping(
            rule.chapter?.dropParagraphPatterns,
            from: Self.replacing(rule.chapter?.replacements, in: payload.paragraphs)
        )
        guard !paragraphs.isEmpty else { throw ServiceError.emptyChapter }
        guard !Self.isRefusalPage(paragraphs) else { throw ServiceError.refused }
        // The page names the chapter too, and names it in full where the catalog
        // truncated. Written here because this is the only moment both halves are in
        // hand, and swallowed on failure: a chapter the reader is waiting for must not
        // fail to open because its title could not be tidied up.
        if let fuller = Chapter.fullerTitle(payload.title, extending: chapter.title) {
            try? repo.updateChapterTitle(chapterId: chapter.id, to: fuller)
        }
        return paragraphs
    }

    nonisolated static func isRefusalPage(_ paragraphs: [String]) -> Bool {
        paragraphs.contains {
            $0.hasPrefix("Cloudflare Ray ID:") || $0 == "Performance & security by Cloudflare"
        }
    }

    // MARK: - Chapter images

    /// Reads one comic chapter's page images, in reading order.
    ///
    /// Only the addresses. The bytes are `ImageFetcher`'s job, over `URLSession`,
    /// because holding the app's single web view for 15–50 images would stop
    /// everything else the reader could be doing.
    ///
    /// The list is worth exactly this read and must not be stored: on these CDNs the
    /// address carries an expiry and a signature, so a list written down today is a
    /// column of 403s tomorrow. That is also why each page's list has to come back from
    /// one extraction — the fetcher parks the page on `about:blank` the moment that
    /// returns, and the globals it was read from go with it.
    func chapterImageURLs(rule: SiteRule, chapter: Chapter) async throws -> [URL] {
        try rule.requireWebAddresses()
        guard let url = URL(string: chapter.url) else { throw ServiceError.badURL }
        let script = try ExtractorScript.comicImages(rule)
        // Ready the moment the page list can be read: a chapter page is mostly ad images,
        // and on the slowest site its load event never came, so every chapter waited out
        // the whole readable grace for a list it had had since the first second.
        let ready = try ExtractorScript.comicImagesReady(rule)
        var urls: [URL] = []
        var title: String?
        var visited: Set<URL> = []
        var part: URL? = url
        var partsAddingNothing = 0
        while let address = part, visited.insert(address).inserted {
            try Task.checkCancellation()
            let payload = try await fetcher.fetch(
                address, extracting: script, as: ExtractorScript.ComicImagesPayload.self,
                signIn: rule.signIn, waitingFor: rule.images?.waitFor, readyWhen: ready
            )
            let found = payload.imageURLs.compactMap { URL(string: $0) }
            // Any part, not only the first: half a chapter must not pass for a whole one.
            guard !found.isEmpty else { throw ServiceError.emptyChapter }
            title = title ?? payload.title
            part = Self.nextPart(payload.nextPageURL, of: chapter.siteChapterId, rule: rule)
            if Self.addsNothing(found, to: urls) {
                // One may be a page served twice, with the rest behind it. Two in a row are
                // links going in circles under addresses that are new every time.
                partsAddingNothing += 1
                if partsAddingNothing == 2 { break }
            } else {
                partsAddingNothing = 0
                urls = Self.joining(urls, found)
            }
        }
        // Same repair as the text path, and for the same reason: the catalog is
        // where a chapter is named, and some of these catalogs truncate their own
        // link text. Swallowed on failure — a tidier name is never worth failing
        // to open a chapter for.
        if let fuller = Chapter.fullerTitle(title, extending: chapter.title) {
            try? repo.updateChapterTitle(chapterId: chapter.id, to: fuller)
        }
        return urls
    }

    /// The next part's address, or nil when the link leads out of this chapter.
    nonisolated static func nextPart(_ link: String?, of siteChapterId: String, rule: SiteRule) -> URL? {
        guard let link, rule.chapterId(inLinkText: link) == siteChapterId else { return nil }
        return URL(string: link)
    }

    /// Whether every page of a part has been read already. By path, for `joining`'s reason.
    nonisolated static func addsNothing(_ next: [URL], to pages: [URL]) -> Bool {
        let held = Set(pages.map { $0.path() })
        return next.allSatisfy { held.contains($0.path()) }
    }

    /// Puts the next part's pages after the ones already read, dropping the pages it opens
    /// by repeating. Compared by path: each part may name a different mirror host.
    nonisolated static func joining(_ pages: [URL], _ next: [URL]) -> [URL] {
        let repeated = (0...min(pages.count, next.count)).last { count in
            pages.suffix(count).map { $0.path() } == next.prefix(count).map { $0.path() }
        } ?? 0
        return pages + next.dropFirst(repeated)
    }

    /// Applies a rule's `dropParagraphPatterns`.
    ///
    /// Filtered in Swift rather than inside the extractor so the patterns use the
    /// same regex engine as `idPatterns` — one flavour to learn when writing a
    /// rule file, instead of ICU in one field and JavaScript in another.
    /// An unparseable pattern is skipped rather than fatal: a typo in one line of
    /// a user-imported rule must not make the whole chapter unreadable.
    /// Pure — `nonisolated` so it stays callable (and testable) off the main actor.
    nonisolated static func dropping(_ patterns: [String]?, from paragraphs: [String]) -> [String] {
        guard let patterns, !patterns.isEmpty else { return paragraphs }
        let regexes = patterns.compactMap { try? NSRegularExpression(pattern: $0) }
        guard !regexes.isEmpty else { return paragraphs }
        return paragraphs.filter { paragraph in
            let range = NSRange(paragraph.startIndex..., in: paragraph)
            return !regexes.contains { $0.firstMatch(in: paragraph, range: range) != nil }
        }
    }

    /// Applies a rule's `replacements`, in key order so the result never depends on
    /// dictionary order. Pure, for the reason `dropping` is.
    nonisolated static func replacing(
        _ replacements: [String: String]?, in paragraphs: [String]
    ) -> [String] {
        guard let replacements, !replacements.isEmpty else { return paragraphs }
        let pairs = replacements.filter { !$0.key.isEmpty }.sorted { $0.key < $1.key }
        return paragraphs.map { paragraph in
            pairs.reduce(paragraph) { $0.replacingOccurrences(of: $1.key, with: $1.value) }
        }
    }
}
