import Foundation
import SwiftUI

/// Everything the view tree needs, wired once at launch.
///
/// A single owner rather than per-view construction because two of these are
/// genuinely singular: the fetcher holds the one WKWebView that carries the
/// Cloudflare clearance cookie, and the download queue must be app-wide so
/// leaving a book's screen does not silently abandon its downloads.
@MainActor
@Observable
final class AppEnvironment {
    let database: AppDatabase
    let files: ChapterFileStore
    let repo: LibraryRepo
    let downloads: DownloadStore
    /// What reading online leaves behind, so going back a chapter is a disk read rather
    /// than a second trip to the site. Separate from `downloads` in every way that
    /// matters — a different directory, a ceiling, and nobody asked for it.
    let cache: ChapterCache
    let fetcher: WebFetcher
    /// The comic reader's and the comic downloader's way onto the network. Owned here
    /// rather than made per screen so that both go through one `URLSession` — which is
    /// `.shared`, and therefore one `URLCache`. See `ImageFetcher`.
    let images: ImageFetcher
    /// Where book covers are kept. Exposed alongside `files` because the exporter puts
    /// one in an EPUB and reads it straight off the disk.
    let coverFiles: CoverStore
    let covers: CoverService
    let sites: SiteStore
    let bookService: BookService
    /// Subscriptions. Its own service rather than a branch inside `BookService` because
    /// the two have nothing in common below the surface: one drives a web view through a
    /// rule, the other reads a document off `URLSession` that describes itself.
    let feeds: FeedService
    let search: SearchService
    /// Searching the text of the chapters already on this device — the one search in the
    /// app that asks the device rather than a site, and the only one that can answer
    /// "which chapter was that passage in".
    let librarySearch: LibrarySearch
    let downloader: DownloadManager
    /// Shared by every unattended fetch — downloads and the reader's read-ahead.
    let pacer: RequestPacer
    /// Books and subscriptions being added right now. Owned here, rather than by the
    /// sheet that starts a batch, so that closing the sheet is not abandoning the work.
    let additions: BookAdditions
    let cloud: CloudSync
    let monitor: NetworkMonitor
    let downloadSettings: DownloadSettings
    let librarySettings: LibrarySettings
    let retentionSettings: FeedRetentionSettings
    let localImporter: LocalBookImporter
    let comicImporter: ComicArchiveImporter
    /// The voice, and the sentences waiting for it.
    ///
    /// Here rather than on the reader's model for the reason the download queue is here:
    /// it must not stop because the screen that started it went away. Listening is the
    /// one thing this app does that a reader expects to go on while the phone is in
    /// their pocket — see `SpeechReader`.
    let speech: SpeechReader
    /// The diagnostics trace: off for everyone who was not asked to turn it on, and the
    /// only way a device nobody here can touch gets to answer a question about itself.
    /// See `TraceLog`.
    ///
    /// Built in `init` rather than here because the voice needs it: listening is the one
    /// thing this app does that cannot be watched while it happens, so `SpeechReader`
    /// holds it, and a stored-property initialiser cannot reach another stored property.
    let trace: TraceLog
    /// Here rather than on the queue screen because the black it draws has to cover the
    /// tab bar too, and going to the background has to end it.
    let downloadFocus: DownloadFocus
    /// Owned but not exposed: nothing on screen asks about a queue read back from
    /// disk, it simply appears as the paused download it was when the app died.
    private let queueRestorer: DownloadQueueRestorer

    /// *The* environment, and the reason `makeShared` hands it back rather than
    /// building a second: SwiftUI evaluates a `WindowGroup`'s content closure more
    /// than once per launch, so a `@State` initialiser that constructs the graph
    /// constructs it once per evaluation — two databases, two web views, two
    /// download-queue restorers reading the same file — of which SwiftUI keeps one
    /// and silently drops the rest. Measured at two full builds per cold launch.
    private(set) static var live: AppEnvironment?

    /// The library, kept here so every screen sees the same list without each one
    /// re-querying on appear.
    private(set) var books: [Book] = []
    /// How many chapters each book has gained since the reader left off, so the
    /// library can badge a row without querying per book while it scrolls.
    private(set) var newChapterCounts: [String: Int] = [:]
    /// Which chapter each book's stored position lands on in reading order, so a shelf
    /// row can say how far the reader got. Resolved in SQL and cached here for the same
    /// reason the counts are: the position names a chapter, turning that into a number
    /// needs the book's catalog, and the shelf holds no catalogs.
    private(set) var lastReadChapterIndexes: [String: Int] = [:]
    /// The reading history, always loaded to its greatest permitted length rather than
    /// to the reader's chosen one. How many rows to show is a view preference that
    /// changes from a stepper in settings; loading to the setting would mean a database
    /// round trip per tap, and a list that grows one row at a time as the number climbs.
    /// `visibleRecentReads` is what the screen draws.
    private(set) var recentReads: [RecentRead] = []
    /// Whether the app is currently about novels or comics — what the shelf shows,
    /// what the search asks, how the sources list is split.
    ///
    /// Session state, deliberately not persisted: it starts at the reader's chosen
    /// default every launch, and the switch on the shelf changes it for as long as the
    /// app is open. Remembering it instead would mean the "default shelf" setting only
    /// ever applied on the day it was changed. See `LibrarySettings.defaultMediaMode`.
    var mediaMode: MediaMode
    /// Set when a site demands an interactive challenge; drives the sheet that
    /// hands the web view to the user.
    var challenge: ChallengeRequest?
    /// A book the reading history wants opened, for the library tab to pick up.
    ///
    /// The history used to push the reader onto its own stack, which made *its* tab the
    /// one holding the book — so backing all the way out of a book landed on the
    /// history, while every other route into a book backs out onto the shelf. Handing
    /// the target over instead keeps one rule: books live in the library tab, and the
    /// history is a shortcut into them, not a second home for them.
    var readingHandoff: ReadingTarget?
    /// Set when the app comes forward with pages waiting in the `SharedInbox`, for the
    /// library tab to add — handed over like `readingHandoff`, and for its reason: the add
    /// sheet belongs to the shelf, and the app can come forward on a launch where the
    /// shelf has never been on screen.
    var sharedLinksPending = false
    /// Surfaced as a banner rather than an alert — most failures here are "one
    /// site is unhappy", not "the app is broken".
    var banner: String?
    /// Set when a download would run on a metered connection under the Wi-Fi-only
    /// policy; drives the confirmation alert the root view owns.
    var meteredPrompt: MeteredDownloadRequest?
    /// Consent is per run, not permanent: saying yes once must not silently turn
    /// the setting into "Wi-Fi and cellular".
    private var meteredConsent = false
    /// Set when *the app going away* stopped a download, so returning continues
    /// it. Never set for a pause the user asked for.
    private var resumeWhenActive = false
    /// The background time bought to finish the chapter in flight. At most one.
    /// Readable so a test can see which one is held: a second taken out over the first
    /// loses the first, and nothing else would show it.
    private(set) var backgroundAssertion: UIBackgroundTaskIdentifier = .invalid
    /// The import in flight, held so the progress banner's cancel button has
    /// something to pull. At most one: both toolbar buttons are disabled while an
    /// import runs, and the file picker cannot be reopened.
    private var importTask: Task<Book, any Error>?
    /// Books gone from the screen whose files and rows are still being deleted. See
    /// `removeBookmark`.
    private var removals: [String: Task<Void, Never>] = [:]

    /// - Parameter trace: the shared one in the app. Tests that record hand in their own,
    ///   for the reason every other store here is handed in: the shared one writes into
    ///   the reader's own diagnostics file, and a suite that appended a thousand chapter
    ///   loads to the evening somebody was collecting would have ruined it.
    init(
        database: AppDatabase,
        files: ChapterFileStore,
        cache: ChapterCache,
        coverFiles: CoverStore,
        sites: SiteStore,
        queueStore: DownloadQueueStore,
        trace: TraceLog = .makeShared()
    ) {
        self.trace = trace
        self.downloadFocus = DownloadFocus(trace: trace)
        self.speech = SpeechReader(trace: trace)
        self.database = database
        self.files = files
        self.cache = cache
        self.coverFiles = coverFiles
        self.sites = sites
        let repo = LibraryRepo(database: database)
        self.repo = repo
        self.downloads = DownloadStore(database: database, files: files)
        let fetcher = WebFetcher(trace: trace)
        self.fetcher = fetcher
        // Watched for the whole life of the app, unlike the reader's own sources: the
        // engine is built here, at launch, and outlives every screen — which is the
        // reason it is worth a field at all.
        trace.watch("web") { MainActor.assumeIsolated { fetcher.traceFields() } }
        let images = ImageFetcher()
        self.images = images
        self.covers = CoverService(
            store: coverFiles, images: images, rule: { sites.rule(id: $0) }
        )
        let bookService = BookService(fetcher: fetcher, repo: repo)
        self.bookService = bookService
        self.feeds = FeedService(
            repo: repo, downloads: self.downloads, fetcher: fetcher
        )
        self.search = SearchService(fetcher: fetcher, makeHelper: { WebFetcher(trace: trace) })
        self.librarySearch = LibrarySearch(database: database, files: files, repo: repo)
        let pacer = RequestPacer()
        self.pacer = pacer
        self.additions = BookAdditions(pacer: pacer)
        let downloader = DownloadManager(
            service: bookService, downloads: self.downloads, images: images, pacer: pacer,
            queueStore: queueStore, trace: trace
        )
        self.downloader = downloader
        self.localImporter = LocalBookImporter(
            repo: repo, downloads: self.downloads, fetcher: fetcher
        )
        self.comicImporter = ComicArchiveImporter(
            repo: repo, downloads: self.downloads, covers: coverFiles
        )
        self.cloud = CloudSync(repo: repo, sites: sites, trace: trace)
        let monitor = NetworkMonitor()
        self.monitor = monitor
        let downloadSettings = DownloadSettings()
        self.downloadSettings = downloadSettings
        let librarySettings = LibrarySettings()
        self.librarySettings = librarySettings
        self.retentionSettings = FeedRetentionSettings()
        self.mediaMode = librarySettings.defaultMediaMode
        self.queueRestorer = DownloadQueueRestorer(
            store: queueStore,
            downloader: downloader,
            repo: repo,
            settings: downloadSettings,
            rule: { sites.rule(id: $0) },
            connection: { monitor.connection }
        )
        self.cloud.onRemoteChange = { [weak self] in self?.reloadLibrary() }
        self.cloud.onRemoteRemoval = { [weak self] in self?.removeBookmark($0, publish: false) }
        sites.onImport = { [weak self] in self?.cloud.push($0) }
        sites.onRemove = { [weak self] in self?.cloud.removedRule(id: $0) }
        monitor.onChange = { [weak self] _ in self?.networkChanged() }
        // Last of the wiring, because every closure in it calls back into this object.
        // `unowned` rather than `weak`: the queue is owned here and cannot outlive it.
        self.additions.connect(
            BookAdditions.Work(
                subscribe: { [unowned self] address, progress in
                    try await self.subscribeToFeed(address, progress: progress).shownName
                },
                addBook: { [unowned self] address in try await self.addPastedBook(address) },
                keep: { [unowned self] address, title in self.keepUnreadableFeed(address, title) },
                settled: { [unowned self] in self.reloadLibrary() },
                // The batch outlives the sheet it was started from, so this one can
                // surface minutes later while the reader is somewhere else entirely.
                report: { [unowned self] error in self.report(error, doing: .adding) }
            )
        )
        reloadLibrary()
        // Last, because a queue read back from disk points into the library and may
        // start fetching straight away: everything it touches has to exist first.
        queueRestorer.restore()
    }

    static func makeShared() -> AppEnvironment {
        if let live { return live }
        let env = makeFromDisk()
        // Only the app's own graph is published. Environments built directly — by
        // tests — must not become the one a background task would drive.
        live = env
        #if DEBUG
        // Screenshot mode: a launch argument swaps in a fictional demo library.
        // Debug-only, so a shipping binary does not contain it.
        DemoSeed.applyIfRequested(to: env)
        #endif
        return env
    }

    /// Falls back to an in-memory database if the on-disk one cannot be opened,
    /// so a corrupt store yields a usable (if empty) app instead of a launch
    /// crash the user can do nothing about.
    private static func makeFromDisk() -> AppEnvironment {
        do {
            return AppEnvironment(
                database: try AppDatabase.makeShared(),
                files: try ChapterFileStore.makeShared(),
                cache: try ChapterCache.makeShared(),
                coverFiles: try CoverStore.makeShared(),
                sites: try SiteStore.makeShared(),
                queueStore: try DownloadQueueStore.makeShared()
            )
        } catch {
            // The queue file goes to the temporary directory along with everything
            // else here. A real saved queue points into the real library, and this
            // fallback has an empty in-memory one — restoring into it would drop
            // the queue for "the book no longer exists" and lose it for good.
            let fallback = AppEnvironment(
                database: try! AppDatabase.makeInMemory(),
                files: ChapterFileStore(root: URL.temporaryDirectory.appendingPathComponent("Chapters")),
                cache: ChapterCache(
                    files: ChapterFileStore(
                        root: URL.temporaryDirectory.appendingPathComponent("CachedChapters")
                    )
                ),
                coverFiles: CoverStore(root: URL.temporaryDirectory.appendingPathComponent("Covers")),
                sites: SiteStore(directory: URL.temporaryDirectory.appendingPathComponent("Rules")),
                queueStore: DownloadQueueStore(
                    url: URL.temporaryDirectory.appendingPathComponent("DownloadQueue.json")
                )
            )
            fallback.banner = error.localizedDescription
            return fallback
        }
    }

    // MARK: - Library

    func reloadLibrary() {
        // A book being removed is still in the database until its files are gone, and
        // must not come back on screen meanwhile — iCloud and a finishing download both
        // reload while a removal runs.
        let removing = Set(removals.keys)
        books = ((try? repo.allBooks()) ?? []).filter { !removing.contains($0.id) }
        // Loaded together with the books: the two are read as one list, and a
        // separately refreshed count would show a badge next to a book that has
        // already been removed.
        newChapterCounts = (try? repo.newChapterCounts()) ?? [:]
        lastReadChapterIndexes = (try? repo.lastReadChapterIndexes()) ?? [:]
        recentReads = ((try? repo.recentlyRead(
            limit: LibrarySettings.recentReadingRange.upperBound
        )) ?? []).filter { !removing.contains($0.book.id) }
    }

    /// The reading history as the first screen draws it.
    var visibleRecentReads: [RecentRead] {
        Array(recentReads.prefix(librarySettings.recentReadingCount))
    }

    /// Forgets when each book was last read. The positions themselves stay — see
    /// `LibraryRepo.clearReadingHistory`.
    func clearReadingHistory() {
        try? repo.clearReadingHistory()
        // The whole library, not just the history: the shelf's "recently read" order
        // is built on the same column, and leaving it drawn from rows that no longer
        // exist would have it sorting by a record the reader has just deleted.
        reloadLibrary()
    }

    /// Every book, both media, grouped by source.
    ///
    /// Unfiltered on purpose, unlike the shelf: the one screen that reads this asks
    /// what is on the disk, and a shelf mode is about what the reader wants to look
    /// at — hiding half the downloads behind it would leave space unaccounted for.
    var booksBySite: [LibrarySource] { sources(of: books) }

    /// The books the shelf is currently about.
    ///
    /// Also what "the shelf is empty" means: an empty comic shelf in a library full of
    /// novels has to say so, and offer the way to add the first comic.
    var shelfBooks: [Book] { books.filter { $0.kind == mediaMode } }

    /// Groups books by source, in the rule order the settings screen shows.
    /// Bookmarks for a source whose rule was removed still appear, under their
    /// raw site id, rather than vanishing from the library.
    ///
    /// Imported books land in that same trailing group, because no rule will ever
    /// match `Book.localSiteId` — but they are not orphans, so the name comes from
    /// `SiteStore.name(ofSite:)`, which knows the one source that has no file.
    private func sources(of books: [Book]) -> [LibrarySource] {
        let grouped = Dictionary(grouping: books, by: \.siteId)
        let known = sites.rules.compactMap { rule -> LibrarySource? in
            guard let group = grouped[rule.id], !group.isEmpty else { return nil }
            return LibrarySource(siteId: rule.id, name: rule.name, books: group)
        }
        let orphanIds = grouped.keys.filter { id in !sites.rules.contains { $0.id == id } }.sorted()
        return known + orphanIds.map {
            LibrarySource(siteId: $0, name: sites.name(ofSite: $0), books: grouped[$0] ?? [])
        }
    }

    /// The shelf exactly as the library draws it: this mode's books, grouped by
    /// source, put through the reader's sort, grouping and filter choices.
    ///
    /// Computed rather than stored so it cannot go stale against either input —
    /// the books reload on every mutation and the settings change from a menu, and
    /// a cached arrangement would need to observe both. Grouping a few dozen books
    /// is nothing next to drawing them.
    var shelf: [LibrarySection] {
        LibraryShelf.sections(
            from: sources(of: shelfBooks),
            sort: librarySettings.sort,
            grouping: shelfGrouping,
            onlyWithNewChapters: librarySettings.onlyWithNewChapters,
            newChapterCounts: newChapterCounts
        )
    }

    /// What this shelf is divided by, which is not always what the reader picked.
    ///
    /// A subscription has no author: `FeedService` records none, because a feed is a
    /// site's whole output rather than one person's. So the two arrangements that divide
    /// by author would leave every article in the undivided remainder, which looks
    /// exactly like not having chosen them — and the shelf falls back to the half of the
    /// choice that still means something. `LibraryView` also keeps those two out of the
    /// menu there, so this is the answer for a choice made on another shelf.
    var shelfGrouping: LibraryGrouping {
        let chosen = librarySettings.grouping
        guard mediaMode == .feed, chosen.reachesAuthors else { return chosen }
        return chosen.keepsSources ? .source : .none
    }

    // MARK: - Mutations that must also reach iCloud

    func bookmark(rule: SiteRule, siteBookId: String, info: BookService.Info) throws -> Book {
        let book = try repo.bookmark(
            siteId: rule.id, siteBookId: siteBookId, kind: rule.kind, title: info.title,
            author: info.author, coverURL: info.cover
        )
        cloud.push(book)
        reloadLibrary()
        return book
    }

    /// Bookmarks a book and pulls its chapter index in the same breath.
    ///
    /// Adding a book is already a "wait for the network" moment, so the catalog
    /// is fetched here rather than on first open — otherwise the library shows a
    /// book that turns out to be an empty screen with a spinner, which is the
    /// one moment a new source has to feel like it worked.
    ///
    /// A failed catalog does not undo the bookmark. The book is legitimately
    /// saved; the detail screen will try again. Challenges and sign-in gates are
    /// surfaced, because those need the user and nothing else will ask them.
    @discardableResult
    func addBook(rule: SiteRule, siteBookId: String, info: BookService.Info) async throws -> Book {
        let book = try bookmark(rule: rule, siteBookId: siteBookId, info: info)
        do {
            _ = try await bookService.refreshCatalog(rule: rule, book: book)
        } catch {
            if WebFetcher.needsTheUser(error) { report(error, doing: .adding) }
        }
        reloadLibrary()
        return book
    }

    /// Subscribes to a feed and puts it on the shelf.
    ///
    /// Alongside `addBook` rather than inside it: what the two share is the last two
    /// lines, and everything above them differs — a book is found by matching a pasted
    /// address against installed rules, while a feed *is* the address. The reload and the
    /// push to iCloud are here for the reason they are there, which is that both are
    /// facts about the library rather than about the fetch that produced them.
    @discardableResult
    func subscribeToFeed(
        _ address: String, progress: @escaping FeedService.ProgressHandler = { _ in }
    ) async throws -> Book {
        let book = try await feeds.subscribe(to: address, progress: progress)
        cloud.push(book)
        reloadLibrary()
        return book
    }

    /// One pasted address, turned into whatever book its host's rule says it is — or into
    /// a subscription, when it is a feed.
    ///
    /// Nothing here asks what shelf the reader is looking at: the rule an address matches
    /// is what decides, which is the same answer the book will give for the rest of its
    /// life. A novel address and a comic address can therefore be pasted together and each
    /// lands where it belongs.
    ///
    /// What an address is gets asked cheapest first. An installed rule is a lookup with no
    /// request at all, so it goes first, and what it claims is a book. An address no rule
    /// claims is tried as a feed next: one plain request, no web view. Only what that
    /// settles is not a feed goes on to the derivation, which loads the page and its
    /// chapters in the web view and is the dearest thing an addition ever does.
    ///
    /// An address no installed rule claims gets a rule worked out from its own page, and
    /// that rule is installed without the preview the settings screen asks the reader to
    /// confirm. The book stands in for the preview: the derivation has already read a real
    /// chapter through the rule, and nothing is installed until the same rule has also
    /// found this book's id in the address and its details on the site. What that cannot
    /// catch is a guess that fits this book and no other on the site — which is why the
    /// row names the source it made, so the reader knows there is one to remove.
    ///
    /// A book already on the shelf is not asked for again: a list pasted a second time is
    /// mostly those, and each would be two more trips through a WAF to write back what the
    /// shelf already says. Unless its rule now calls it another kind — re-adding is how a
    /// reader puts a book right after its rule was corrected, see `LibraryRepo.bookmark`.
    ///
    /// - Returns: the title the site published, which is the confirmation that the address
    ///   led where the reader thought it did — or the shelf's name for a book already there.
    private func addPastedBook(_ address: String) async throws -> AddBookLine.Status {
        guard let url = URL(string: address) else {
            throw AddBookError.derivationFailed(RuleDeriver.DeriveError.badURL.localizedDescription)
        }
        let installed = sites.rule(matching: url)
        let rule: SiteRule
        if let installed {
            rule = installed
        } else {
            do {
                let feed = try await subscribeToFeed(address)
                return .added(String(localized: "library.add.subscribed \(feed.shownName)"))
            } catch FeedService.FeedError.noFeed {
                rule = try await derivedRule(for: url)
            }
        }
        guard let siteBookId = rule.bookId(from: url) else { throw AddBookError.noBookId }
        if installed != nil,
           let shelved = try repo.book(id: Book.makeId(siteId: rule.id, siteBookId: siteBookId)),
           shelved.kind == rule.kind {
            return .present(shelved.shownName)
        }
        let info = try await bookService.info(rule: rule, siteBookId: siteBookId)
        guard installed == nil else {
            try await addBook(rule: rule, siteBookId: siteBookId, info: info)
            return .added(info.title)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let source = try sites.importRule(data: encoder.encode(rule)).rule
        try await addBook(rule: source, siteBookId: siteBookId, info: info)
        return .added(String(localized: "library.add.derived \(info.title) \(source.name)"))
    }

    /// A rule for a site with none, or the reason there cannot be one.
    ///
    /// A challenge or a sign-in wall is passed through untouched rather than folded into
    /// the failure: the batch recognises those by type and stops to put them in front of
    /// the reader, and one wrapped as "could not create a source" would instead be
    /// recorded against this line while the rest of the batch ran into the same wall.
    private func derivedRule(for url: URL) async throws -> SiteRule {
        do {
            return try await RuleDeriver(fetcher: fetcher, installed: sites.rules)
                .derive(from: url).rule
        } catch let error where !WebFetcher.needsTheUser(error) {
            throw AddBookError.derivationFailed(error.localizedDescription)
        }
    }

    /// Puts a subscription on the shelf whose own document would not answer.
    ///
    /// Only ever reached from an imported subscription list, and only there because the
    /// file is the evidence: the reader *did* subscribe to this, on some other reader, and
    /// a network that was unhelpful for a minute is a bad reason to drop it silently from
    /// a file they may have deleted by then. The row is stale by construction, so opening
    /// the app is enough to fill it in.
    ///
    /// - Returns: the name it went on under, or nil if the address was never one.
    private func keepUnreadableFeed(_ address: String, _ title: String?) -> String? {
        guard let url = FeedService.url(from: address) else { return nil }
        let name = title?.nonBlank ?? url.host() ?? url.absoluteString
        guard (try? repo.bookmark(
            siteId: Book.feedSiteId, siteBookId: url.absoluteString, kind: .feed, title: name
        )) != nil else { return nil }
        return name
    }

    enum AddBookError: LocalizedError {
        /// No installed rule claims the address's host, and none could be worked out
        /// from the page. Carries the derivation's own reason, which is the part that
        /// says what to try instead.
        case derivationFailed(String)
        /// The rule claims the host but cannot find a book id in the path — a search
        /// page, or a chapter link pasted instead of the book's own.
        case noBookId

        var errorDescription: String? {
            switch self {
            case .derivationFailed(let reason):
                return String(localized: "library.add.error.derivationFailed \(reason)")
            case .noBookId: return String(localized: "library.add.error.noBookId")
            }
        }
    }

    /// Reads a subscription again.
    ///
    /// Failures are the caller's to report, unlike a catalog refresh's: the two callers
    /// are a screen the reader is looking at and a sweep of the whole shelf, and a sweep
    /// that raised a banner per unreachable feed would bury the app in them the first
    /// time a train went into a tunnel.
    ///
    /// The library reload is the caller's too, for the same reason in reverse — the sweep
    /// does it once at the end rather than re-running the shelf's four queries per feed.
    @discardableResult
    func refreshFeed(_ book: Book) async throws -> [Chapter] {
        let chapters = try await feeds.refresh(book)
        // Articles have just landed, which is the one moment a read state published by
        // another device can be applied to something. Cheap enough to do unconditionally:
        // it returns immediately with iCloud off or with no record for this book, and
        // otherwise reads one indexed query over a catalog bounded by retention — next to
        // nothing beside the request that just came back. See `CloudSync.fillInReadState`.
        cloud.fillInReadState(bookId: book.id)
        return chapters
    }

    // MARK: - Read articles

    /// Marks some of a subscription's articles read, or puts them back to unread.
    ///
    /// Not `reloadLibrary()`, for `publishProgress`'s reason: the reader scrolling through
    /// a feed marks an article at every chapter boundary, and the library-wide joins behind
    /// a reload would run at each of them for shelf screens nobody can see. Only what a
    /// read mark can change is refreshed — this book's row and its badge.
    ///
    /// - Returns: whether anything actually changed, so a screen can skip redrawing for a
    ///   swipe that marked an already-read article read.
    @discardableResult
    func setArticlesRead(_ read: Bool, book: Book, siteChapterIds: [String]) -> Bool {
        guard book.kind == .feed else { return false }
        let changed =
            (try? repo.setArticlesRead(read, bookId: book.id, siteChapterIds: siteChapterIds)) ?? 0
        guard changed > 0 else { return false }
        publishReadState(bookId: book.id)
        return true
    }

    /// Marks every article of one subscription read.
    ///
    /// - Returns: how many articles it took, which is what the row that offers it can say
    ///   nothing about beforehand — the list on screen may be filtered by a search.
    @discardableResult
    func markAllRead(_ book: Book) -> Int {
        guard book.kind == .feed else { return 0 }
        let changed = (try? repo.markAllRead(bookId: book.id)) ?? 0
        guard changed > 0 else { return 0 }
        publishReadState(bookId: book.id)
        return changed
    }

    /// Marks every article of every subscription read.
    ///
    /// The one mark that *does* reload the library: it can touch every feed on the shelf,
    /// so the four whole-library queries are cheaper than the same number of single-book
    /// refreshes, and every row on screen has changed anyway.
    ///
    /// - Returns: how many subscriptions had anything to mark, so a shelf can stay silent
    ///   when the answer is none.
    @discardableResult
    func markEveryFeedRead() -> Int {
        let touched = (try? repo.markAllFeedsRead()) ?? []
        guard !touched.isEmpty else { return 0 }
        reloadLibrary()
        for id in touched {
            if let fresh = books.first(where: { $0.id == id }) { cloud.push(fresh) }
        }
        return touched.count
    }

    /// The single-book refresh a read mark needs: the row, its badge, and iCloud.
    ///
    /// `newChapterCount` rather than the whole map, and the book row rather than the whole
    /// shelf — the same slice `publishProgress` takes, for the same reason. The push
    /// carries the read state with it: `CloudSync.write` reads the unread set off the
    /// database, and the row's `updatedAt` was stamped by the same transaction that moved
    /// the flags, which is what lets the other device accept it.
    private func publishReadState(bookId: String) {
        guard let fresh = try? repo.book(id: bookId) else { return }
        if let at = books.firstIndex(where: { $0.id == bookId }) { books[at] = fresh }
        if let count = try? repo.newChapterCount(bookId: bookId) {
            // Absent rather than zero, matching how `reloadLibrary` builds the map.
            newChapterCounts[bookId] = count > 0 ? count : nil
        }
        cloud.push(fresh)
    }

    /// Takes in a subscription list exported from another feed reader.
    ///
    /// Each address is subscribed to for real — fetched, named from its own document, its
    /// first articles stored — because that is what makes the shelf immediately readable
    /// rather than forty rows waiting for something.
    ///
    /// Handed to `additions` rather than run here, which is what a pasted batch does too.
    /// Forty feeds is forty unrelated hosts, so they are read several at a time; and the
    /// reader is not held to the screen while it happens, which for a list this size was
    /// minutes of an app that could do nothing else.
    ///
    /// Returns as soon as the file is read, so the only failure it can report is the
    /// file's own. What became of each address is reported per row, by whichever of the
    /// two screens watching the queue the reader has in front of them.
    ///
    /// - Returns: how many subscriptions the file listed. Feeds already on the shelf are
    ///   re-read rather than duplicated — `Book.id` is the address — so importing the same
    ///   file twice is not a way to make a mess.
    @discardableResult
    func importSubscriptions(from url: URL) throws -> Int {
        // Files handed over by the document picker live outside the sandbox.
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf: url)
        let subscriptions = OPML.subscriptions(in: data)
        guard !subscriptions.isEmpty else { throw OPMLError.noSubscriptions }

        let lines = AddBookLine.numbered(subscriptions.map { ($0.address, $0.title) })
        guard additions.start(lines, as: .subscriptionList) else { throw OPMLError.busy }
        return lines.count
    }

    /// The shelf's subscriptions as an OPML file's worth of text.
    ///
    /// The stored title, not the feed's own: a reader who renamed a subscription meant it,
    /// and the renaming is the only thing in this list that is theirs rather than the
    /// publisher's.
    ///
    /// By name rather than in shelf order, which is by when each was added. This file is
    /// read by people as often as by programs — it is what someone opens to check what
    /// they are about to hand over — and "most recently subscribed first" is an order only
    /// this app knows the meaning of.
    func subscriptionsDocument() -> String {
        OPML.document(
            title: String(localized: "library.opml.title"),
            subscriptions: books
                .filter { $0.kind == .feed }
                .map { OPML.Subscription(title: $0.shownName, address: $0.siteBookId) }
                .sorted {
                    ($0.title ?? $0.address).localizedStandardCompare($1.title ?? $1.address)
                        == .orderedAscending
                }
        )
    }

    // MARK: - Backup

    /// The reader's own library as one file: the shelf, where they got to, what they
    /// marked, the sources they installed and how they set the app up. See `LibraryBackup`
    /// for what is deliberately not in it, and why.
    func backupData() throws -> Data {
        try LibraryBackup.encoder().encode(
            LibraryBackup.capture(repo: repo, sites: sites, settings: backupTargets)
        )
    }

    /// Merges a backup file into this library and says what changed.
    ///
    /// The push afterwards is not a formality: a restore creates rows that every other
    /// device would otherwise learn about only when this one next turns a page in each of
    /// them, and the reader restoring a backup is usually setting a device up.
    @discardableResult
    func restoreBackup(from url: URL) throws -> LibraryBackup.Outcome {
        // Files handed over by the document picker live outside the sandbox.
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let backup = try LibraryBackup.read(try Data(contentsOf: url))
        let outcome = try backup.restore(into: repo, sites: sites, settings: backupTargets)
        reloadLibrary()
        cloud.pushAll()
        return outcome
    }

    /// `ReaderSettings` comes from its own singleton rather than from this object: it is
    /// the one settings class the app reaches for directly, from the two screens that read
    /// while a book is open.
    private var backupTargets: LibraryBackup.Settings.Targets {
        LibraryBackup.Settings.Targets(
            reader: .shared, library: librarySettings,
            downloads: downloadSettings, feeds: retentionSettings
        )
    }

    enum OPMLError: LocalizedError {
        /// A file that parsed but named no feeds — the commonest being an OPML of
        /// folders, and the second commonest being some other XML entirely.
        case noSubscriptions
        /// A batch is already running. Said out loud rather than queued behind it: the
        /// reader picked a file expecting it to start, and a second list silently waiting
        /// its turn behind forty feeds is indistinguishable from a picker that did nothing.
        case busy

        var errorDescription: String? {
            switch self {
            case .noSubscriptions: return String(localized: "library.opml.error.empty")
            case .busy: return String(localized: "library.add.error.busy")
            }
        }
    }

    /// Reads every subscription that has not been read lately.
    ///
    /// Several at a time, and never two from one host. The web view that turns articles
    /// into paragraphs does serialise, which is why this used to be a plain loop — but
    /// measuring a shelf of thirteen showed that step to be a rounding error beside the
    /// pictures each article carries, which come off the publisher's own CDN over
    /// `URLSession` and have no reason to wait for anybody else's. One feed at a time was
    /// twelve idle hosts and one busy one.
    ///
    /// Grouped by host rather than simply capped, so a reader subscribed to four feeds on
    /// one blog still asks that blog for one thing at a time. See
    /// `BookAdditions.maxConcurrentFeeds`, which is the same rule for the same reason.
    ///
    /// Silent throughout, on both paths. Coming to the front, nobody asked; pulled by hand,
    /// a shelf of forty subscriptions on a train would answer one gesture with a stack of
    /// banners naming hosts. Either way the shelf itself reports the outcome — the rows
    /// that gained articles say so.
    ///
    /// - Parameter force: whether to include subscriptions read recently enough that
    ///   `isCatalogStale` says no. False when the app comes to the front, where the whole
    ///   point is not to re-fetch forty feeds because someone switched apps twice; true for
    ///   a pull on the shelf, which is a reader saying "now" — and a pull that answered
    ///   "you already have it" by doing nothing would just be pulled again.
    func refreshFeeds(force: Bool = false) async {
        // The launch and the app becoming active both ask, a moment apart.
        if !force, let feedSweep { return await feedSweep.value }
        let sweep = Task { await sweepFeeds(force: force) }
        feedSweep = sweep
        await withTaskCancellationHandler { await sweep.value } onCancel: { sweep.cancel() }
        if feedSweep == sweep { feedSweep = nil }
    }

    @ObservationIgnored private var feedSweep: Task<Void, Never>?

    private func sweepFeeds(force: Bool) async {
        let due = books.filter { $0.kind == .feed && (force || $0.isCatalogStale) }
        guard !due.isEmpty else { return }
        defer { reloadLibrary() }
        // One queue per host, each read in turn; the queues themselves run side by side,
        // capped so that a shelf of forty does not put forty feeds' worth of articles into
        // the web view's queue ahead of whatever the reader opens next.
        var byHost: [String: [Book]] = [:]
        for book in due {
            let host = FeedService.url(from: book.siteBookId)?.host()?.lowercased()
            byHost[host ?? book.siteBookId, default: []].append(book)
        }
        let queues = Array(byHost.values)
        await withTaskGroup(of: Void.self) { group in
            var next = queues.startIndex
            func start() {
                guard next < queues.endIndex, !Task.isCancelled else { return }
                let queue = queues[next]
                next += 1
                group.addTask { @MainActor [weak self] in
                    for book in queue {
                        if Task.isCancelled { return }
                        _ = try? await self?.refreshFeed(book)
                    }
                }
            }
            for _ in 0..<min(BookAdditions.maxConcurrentFeeds, queues.count) { start() }
            while await group.next() != nil { start() }
        }
    }

    /// Deletes the articles each subscription is no longer keeping.
    ///
    /// After the refresh and never before it: what the publisher still lists is the line
    /// nothing is deleted past, and the refresh is what re-draws that line. Run on the
    /// same trigger — the app being opened — and on no other, for the reason the refresh
    /// is: there is no timer and no background schedule anywhere in this feature.
    ///
    /// Silent, and deliberately not reported. Nothing here is a failure the reader could
    /// act on, and a banner saying "deleted 30 articles" every launch would be the app
    /// congratulating itself for tidying up.
    func purgeExpiredArticles() async {
        let policy = retentionSettings.policy
        guard policy.keepCount > 0 else { return }
        var purged = 0
        for book in books where book.kind == .feed {
            purged += (try? await feeds.purge(book, policy: policy)) ?? 0
        }
        // Only when something went. The shelf's counts are read from the database, and a
        // reload that changes nothing still re-runs four queries over the whole library.
        if purged > 0 { reloadLibrary() }
    }

    /// Deletes one chapter's download. False when it is still there, which has been reported.
    func deleteDownload(of chapter: Chapter, in book: Book) -> Bool {
        do {
            try downloads.delete(.chapter(book: book, siteChapterId: chapter.siteChapterId))
        } catch {
            report(error)
            return false
        }
        reclaimDeletedDownloads()
        return true
    }

    /// Hands back the space of what was just deleted — see `DownloadStore.reclaimDeleted`.
    func reclaimDeletedDownloads() {
        let downloads = self.downloads
        Task.detached(priority: .utility) { try? downloads.reclaimDeleted() }
    }

    /// Reads the chapters already on this device into the search index.
    ///
    /// Only ever does work once per library: every chapter downloaded from here on is
    /// indexed as it is written (`DownloadStore.save`), so this is for the shelf that was
    /// already there when the index arrived. On a library that is caught up the first
    /// batch comes back empty and the loop ends, which is what makes it safe to start on
    /// every launch rather than remembering whether it has run.
    ///
    /// Detached and at utility priority because it is nobody's errand: the reader did not
    /// ask for it, it reads a few hundred files, and the only thing waiting on it is a
    /// search they have not made yet.
    func indexDownloadedText() {
        let downloads = self.downloads
        let trace = self.trace
        Task.detached(priority: .utility) {
            let started = Date()
            var indexed = 0
            while true {
                do {
                    let batch = try downloads.indexPendingText()
                    indexed += batch
                    // A short batch means the library is caught up. Anything else would
                    // need a second way of knowing when to stop, and the count already
                    // says it.
                    guard batch == DownloadStore.indexBatch else { break }
                    await Task.yield()
                } catch {
                    // The one line that tells a backfill which gave up from one that
                    // finished. It still resumes at the next launch — nothing is lost —
                    // but a library that fails here every time is a reader whose search
                    // quietly covers half their shelf, and there is no other way to see
                    // that from a phone.
                    trace.note("index stopped at=\(indexed) err=\((error as NSError).code)")
                    return
                }
            }
            // Silent on a library that was already caught up, which is every launch
            // after the first: a line per launch saying nothing happened would be the
            // bulk of the file by morning.
            guard indexed > 0 else { return }
            trace.note(
                "index n=\(indexed) ms=\(Int(Date().timeIntervalSince(started) * 1000))"
            )
        }
    }

    /// Aims the app at the book the reader was last in, and says whether there was one.
    ///
    /// The answer to "continue reading", asked either by `ContinueReadingIntent` against
    /// a running app or by `RootView` on behalf of one that was still cold when the ask
    /// arrived. The top *openable* entry rather than the top entry: a history whose first
    /// row is a book the site has dropped has to continue with the one under it, not
    /// refuse — see `ReadingTarget.init(continuing:)`.
    ///
    /// False means there is nowhere to go — a fresh install, or a history the reader has
    /// cleared. The caller decides what that looks like; from outside the app it is the
    /// shelf, which is where the app opens anyway.
    ///
    /// - Parameter deferred: whether the ask had to wait for a launch. Recorded because
    ///   this feature's failure is silent by construction — the reader presses a button
    ///   and the app either opens their book or does not, with nothing to look at either
    ///   way. Which of the two paths ran, and whether the history had anything openable
    ///   in it, are the only two questions worth asking afterwards, and neither can be
    ///   asked from a phone without this line.
    @discardableResult
    func continueReading(deferred: Bool) -> Bool {
        let target = ReadingTarget.continuing(recentReads)
        trace.note(
            "cont deferred=\(deferred ? 1 : 0) found=\(target == nil ? 0 : 1) "
                + "history=\(recentReads.count)"
        )
        guard let target else { return false }
        readingHandoff = target
        return true
    }

    /// Imports a `.txt` or `.epub` the user picked as a book.
    ///
    /// Not pushed to iCloud, unlike every other way a book enters the library —
    /// see `CloudSync.write`. Nothing else here needs to know: the book is
    /// already complete on disk when this returns.
    ///
    /// The work is wrapped in a task rather than awaited straight through so that
    /// `cancelImport` has a handle to pull. The caller's own task is not something
    /// the progress banner can reach, and the banner is where the cancel button
    /// has to live — it is the only thing on screen that says an import is running.
    @discardableResult
    func importLocalBook(
        from url: URL, progress: @escaping LocalBookImporter.ProgressHandler
    ) async throws -> Book {
        try await runImport { try await self.localImporter.importBook(from: url, progress: progress) }
    }

    /// Imports a comic archive the user picked as a book.
    ///
    /// Everything that made `importLocalBook` what it is holds here too — the same
    /// cancel handle, the same reload however it ends — because from the shelf's
    /// point of view these are the same gesture with a different file in it.
    @discardableResult
    func importComicArchive(
        from url: URL, progress: @escaping LocalBookImporter.ProgressHandler
    ) async throws -> Book {
        try await runImport { try await self.comicImporter.importComic(from: url, progress: progress) }
    }

    private func runImport(_ work: @escaping () async throws -> Book) async throws -> Book {
        let task = Task { try await work() }
        importTask = task
        defer {
            importTask = nil
            // Reloaded however this ends. A cancelled or failed import rolls its
            // own partial book back (see `LocalBookImporter`), and the shelf has to
            // show the result of that rollback, not the state before it.
            reloadLibrary()
        }
        // Cancelling the caller cancels the import too, which is what an
        // unstructured task otherwise breaks: nothing here should keep writing
        // chapters for a screen that has gone away.
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// Stops the import in flight, if there is one.
    ///
    /// Cooperative: the importer notices at its next checkpoint and undoes what it
    /// has written, so `importLocalBook` throws `CancellationError` rather than
    /// returning half a book. Callers must not report that as a failure.
    func cancelImport() {
        importTask?.cancel()
    }

    func rename(_ book: Book, to name: String?) {
        try? repo.rename(bookId: book.id, to: name)
        reloadLibrary()
        if let updated = books.first(where: { $0.id == book.id }) { cloud.push(updated) }
    }

    /// Requirement 3.1 + 4.3: removing a bookmark also reclaims its downloads.
    /// Files first — a cascade-deleted chapter row can no longer tell us which
    /// files belonged to the book.
    ///
    /// The book leaves the screen at once and the reclaiming happens off the main
    /// thread. Done inline, a book with a thousand chapters on disk held the swipe for
    /// seconds: the search text, the files and the chapter rows all went before the row
    /// was allowed to disappear. The book's own row is deleted *last*, so a removal the
    /// system cuts short leaves the book on the shelf at the next launch — with fewer
    /// chapters on disk, and removable again — rather than gone with its files still
    /// taking up space where no screen can reach them.
    ///
    /// - Parameter publish: whether iCloud hears about it. Off for a removal another
    ///   device made, which is already in the store with the time it happened; writing
    ///   it again would move that time forward, past reads it should have lost to.
    /// - Returns: the reclaiming, for a test to wait on. Nothing on screen needs to.
    @discardableResult
    func removeBookmark(_ book: Book, publish: Bool = true) -> Task<Void, Never> {
        // A second swipe, or iCloud reporting this device's own removal back, while the
        // first is still deleting.
        if let running = removals[book.id] { return running }
        // Before anything is deleted: a lane still on this book would write its next
        // chapter into the directory being taken away.
        downloader.cancel(bookId: book.id)
        let downloads = self.downloads
        let repo = self.repo
        let task = Task { [weak self] in
            await Task.detached(priority: .userInitiated) {
                try? downloads.delete(.book(book))
                // Before the rows go: their cascade would take the whole book's text out
                // of the index in one transaction, with every screen waiting behind it.
                try? downloads.reclaimDeleted()
                try? repo.removeBookmark(bookId: book.id)
            }.value
            self?.forgetRemoved(book, publish: publish)
        }
        removals[book.id] = task
        // `reloadLibrary` rather than dropping the one entry by hand, because it is what
        // already knows every list a book appears in; it leaves out `removals`.
        reloadLibrary()
        return task
    }

    /// What is kept about a book outside its own database rows, dropped once the rows
    /// are gone.
    private func forgetRemoved(_ book: Book, publish: Bool) {
        // And what reading it online left behind. Nothing else would ever come back for
        // it: the cache is found by book, and this is the moment the book stops existing.
        cache.clear(book)
        if publish { cloud.removed(book) }
        // The one place a book stops existing, and the only chance to drop what is
        // kept about it outside the database.
        covers.remove(book)
        librarySettings.forgetCatalogOrder(bookId: book.id)
        // `.shared` rather than an injected one, as `backupTargets` does: the reading
        // page's settings are a singleton the whole app reads, and what a deleted book was
        // read with is the only thing in them that belongs to one book.
        ReaderSettings.shared.forgetOverrides(forBook: book.id)
        removals[book.id] = nil
        reloadLibrary()
    }

    /// - Parameters:
    ///   - fraction: how far into the chapter, measured against the text the reader had
    ///     on screen. See `Book.lastReadFraction`.
    ///   - publish: whether the rest of the app hears about it as well. The row is always
    ///     written; refreshing the shelf and pushing to iCloud are what a reader mid-page
    ///     does not need, and doing both every few seconds would re-query every book and
    ///     its new-chapter counts behind a screen nobody is looking at. The writes that
    ///     end a reading session — a chapter change, leaving, going to the background —
    ///     publish, and that is when the shelf is about to be looked at anyway.
    func recordProgress(
        book: Book, position: ReadingPosition, fraction: Double?, publish: Bool
    ) {
        try? repo.updateProgress(bookId: book.id, position: position, fraction: fraction)
        guard publish else { return }
        publishProgress(bookId: book.id)
    }

    /// Publishes the position already on the row — the shelf reload and the iCloud
    /// push — without writing it again.
    ///
    /// Split from `recordProgress` for the reader leaving a position the throttled
    /// `.reading` writes have already recorded: the row is correct, but those writes
    /// deliberately told nobody, so the screens drawing from the in-memory library
    /// are still showing wherever the previous publish left them. See
    /// `ReaderModel.persistProgress`.
    func publishProgress(bookId: String) {
        // Only what a progress write can change: this book's row, its two derived
        // numbers, and the history's order. This used to be `reloadLibrary()`, whose
        // two library-wide chapter joins ran on the main thread at every chapter
        // turn — for shelf screens nobody could see behind the reader.
        guard let fresh = try? repo.book(id: bookId) else { return }
        if let at = books.firstIndex(where: { $0.id == bookId }) { books[at] = fresh }
        if let index = try? repo.lastReadChapterIndex(bookId: bookId) {
            lastReadChapterIndexes[bookId] = index
        }
        if let count = try? repo.newChapterCount(bookId: bookId) {
            // Absent rather than zero, matching how `reloadLibrary` builds the map.
            newChapterCounts[bookId] = count > 0 ? count : nil
        }
        recentReads = (try? repo.recentlyRead(
            limit: LibrarySettings.recentReadingRange.upperBound
        )) ?? []
        cloud.push(fresh)
    }

    // MARK: - Downloads

    /// The one way a chapter download starts.
    ///
    /// Screens call this instead of `downloader.start` so the network policy is
    /// checked in exactly one place: a download of a whole book is the only thing
    /// this app does that can spend a lot of data with nobody watching, and under
    /// the Wi-Fi-only policy a metered connection asks before it does.
    func requestDownload(book: Book, rule: SiteRule, chapters: [Chapter]) {
        // A new run gets a new decision — consent for the previous one says
        // nothing about this one. A book added to a run already going joins that
        // run, and resetting here would leave it on cellular with consent revoked,
        // for the next path change to pause.
        if !downloader.isBusy { meteredConsent = false }
        request(.start(book: book, rule: rule, chapters: chapters))
    }

    /// Resuming is a start as far as the data plan is concerned: the run may have
    /// been paused precisely because the connection changed.
    ///
    /// - Parameter bookId: one book to let go again; nil for the whole queue.
    func requestResume(bookId: String? = nil) {
        request(.resume(bookId: bookId))
    }

    func confirmMeteredDownload() {
        guard let prompt = meteredPrompt else { return }
        meteredPrompt = nil
        // Covers the rest of this run, so a queue the user just okayed is not
        // stopped again by the very connection they approved. The setting itself
        // is untouched and the next run asks again.
        meteredConsent = true
        perform(prompt.work)
    }

    func cancelMeteredDownload() {
        meteredPrompt = nil
    }

    private func request(_ work: MeteredDownloadRequest.Work) {
        if !meteredConsent, downloadSettings.network.needsConfirmation(on: monitor.connection) {
            meteredPrompt = MeteredDownloadRequest(work: work)
        } else {
            perform(work)
        }
    }

    private func perform(_ work: MeteredDownloadRequest.Work) {
        switch work {
        case .start(let book, let rule, let chapters):
            downloader.start(book: book, rule: rule, chapters: chapters)
        case .resume(let bookId?):
            downloader.resume(bookId: bookId)
        case .resume(nil):
            downloader.resume()
        }
    }

    // MARK: - Leaving and returning

    /// The fetcher's WKWebView stops dead the moment the process is suspended, so
    /// a download running when the app goes away simply stalls — and it stalled
    /// *silently*, which is indistinguishable from a bug. This is that hole.
    ///
    /// iOS grants roughly thirty seconds of background time: enough for the
    /// chapter already on the wire, nowhere near enough for the queue. So the
    /// queue finishes that one chapter, then pauses with a reason, and the
    /// assertion is released the moment it comes to rest rather than being held
    /// for the full grace period. What is left over waits on disk for the app to
    /// come back — see `DownloadQueueStore`.
    func enterBackground() {
        // Before the guard, not after it: the line is the dividing every other trace event
        // is read against, and it must not depend on whether a download happened to be
        // running.
        trace.notePhase(false)
        // Focus exists to keep the app on screen; once it is not, the screen it dimmed
        // has to come back to the reader's own brightness.
        downloadFocus.stop()
        // Before the guard as well: leaving with the queue merely *paused* rather than
        // running drains nothing, and a trace that only recorded the draining case could
        // never show that.
        trace.note("bg enter busy=\(downloader.isBusy ? 1 : 0) left=\(downloader.remainingCount)")
        guard downloader.isBusy else { return }
        // iOS 27 can report the background twice with no return in between. The drain the
        // first report started is still running on the assertion it took; a second would
        // be stored over the first, and the superseded drain's release would then end the
        // new one — leaving the first held forever, which iOS answers by ending the app.
        guard backgroundAssertion == .invalid else { return }
        resumeWhenActive = true
        let reason = String(localized: "downloads.paused.background")
        // Weak on the closure UIKit holds, which it keeps alive for the whole background
        // task — the one stretch the `weak` is there to cover. Nothing leaked when it was
        // strong, because this object outlives the app either way; the line simply did not
        // mean what it said. See the compiler's own `#ImplicitStrongCapture`.
        backgroundAssertion = UIApplication.shared.beginBackgroundTask(withName: "FinishChapter") {
            [weak self] in
            // Out of time. Stop now, saved or not: the alternative is iOS killing
            // the process, which teaches the user nothing.
            //
            // Inside the handler, not on a `Task` hopped to afterwards: UIKit calls this on
            // the main thread, and the assertion has to be ended before it returns —
            // a hop lands once the app may already be suspended.
            MainActor.assumeIsolated {
                self?.downloader.pause(reason: reason)
                self?.endBackgroundAssertion()
            }
        }
        downloader.stopAfterCurrentChapter(reason: reason) { [weak self] in
            self?.endBackgroundAssertion()
        }
    }

    /// Coming back continues what going away stopped.
    ///
    /// Through `requestResume` rather than straight to the queue: the connection
    /// may well have changed while the app was away, which is precisely when the
    /// Wi-Fi-only check earns its keep.
    func becomeActive() {
        trace.notePhase(true)
        // Coming back to the app is opening it, as far as a subscription is concerned —
        // an app left in the background for a day and returned to is the commonest way
        // this one is "opened" at all. Gated on staleness like the launch sweep, so
        // switching away to copy an address and straight back costs nothing.
        Task {
            await refreshFeeds()
            await purgeExpiredArticles()
        }
        guard resumeWhenActive else { return }
        resumeWhenActive = false
        requestResume()
    }

    /// Ending an assertion twice traps, and either the drain callback or the
    /// expiration handler can get here first.
    private func endBackgroundAssertion() {
        guard backgroundAssertion != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundAssertion)
        backgroundAssertion = .invalid
    }

    /// One entry point for a path report, because two separate things wait on it.
    ///
    /// The restored queue goes first: at launch there is no report yet, so the
    /// decision about whether a queue read off disk may run is still outstanding,
    /// and it is the one this call can settle. The policy check that follows only
    /// ever *stops* a queue, so it cannot be starved by going second.
    private func networkChanged() {
        // What every `web load` after it went out over. The first report after launch
        // arrives here too, so a trace always says which network it started on.
        trace.note("net \(monitor.connection.rawValue)")
        queueRestorer.connectionChanged()
        enforceNetworkPolicy()
    }

    /// Walking out of the house mid-download must not keep spending data under a
    /// Wi-Fi-only policy — the setting would be a promise the app breaks the
    /// moment the user stops looking.
    ///
    /// Pausing rather than cancelling: the queue keeps its remaining work, and
    /// the resume button asks about cellular the same way a fresh start does.
    private func enforceNetworkPolicy() {
        guard downloader.isBusy, !meteredConsent,
              downloadSettings.network.needsConfirmation(on: monitor.connection)
        else { return }
        downloader.pause(reason: String(localized: "downloads.cellular.paused"))
    }

    // MARK: - Errors

    /// Routes a fetch failure: a challenge becomes the interactive sheet,
    /// everything else becomes a banner.
    ///
    /// - Parameter doing: what the app was up to, for the sheet to say. Optional only
    ///   because most callers here cannot raise a challenge at all — a file import has
    ///   no site to be stopped by. Anything that fetches should pass one.
    func report(_ error: any Error, doing: ChallengeRequest.Doing? = nil) {
        switch error {
        case WebFetcher.FetchError.challengePresented(let url):
            challenge = ChallengeRequest(url: url, doing: doing)
        case WebFetcher.FetchError.signInRequired(let url):
            // Same sheet, same web view: a sign-in only helps if it happens in the
            // browser whose cookies the next fetch will carry.
            challenge = ChallengeRequest(url: url, reason: .signIn, doing: doing)
        default:
            banner = error.localizedDescription
        }
    }
}

/// A download waiting for the user to okay cellular data, carrying the work it
/// will do once they say yes.
///
/// The work travels with the request rather than being re-derived on confirm: the
/// screen that queued it may be gone by then, and "which chapters did they pick"
/// is not something the alert can reconstruct.
struct MeteredDownloadRequest: Identifiable {
    enum Work {
        case start(book: Book, rule: SiteRule, chapters: [Chapter])
        case resume(bookId: String?)
    }

    let id = UUID()
    let work: Work
}
