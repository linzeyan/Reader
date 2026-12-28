import XCTest
@testable import NovelReader

/// End-to-end checks against the real sites.
///
/// Opt-in (`make test-live`) and excluded from the normal suite on purpose: it
/// needs a network, it is slow, and it fails for reasons outside the code —
/// a site redesign, a Cloudflare challenge, an outage. Mixing that into
/// `make test` would make a green build meaningless.
///
/// What it is for: the rule files carry `notes` full of "UNVERIFIED", and the
/// only way to turn those into "CONFIRMED" is to drive the real pipeline. The
/// test discovers a book from each site's own homepage rather than hardcoding
/// ids, so it also proves `idPatterns` can recover ids from real links.
///
/// Novel sources only. A comic chapter has no text to extract and derivation is
/// novel-only by design, so a comic rule reaching either would fail for saying so
/// — see `LiveComicSiteTests`, which drives the other half of the same pipeline.
@MainActor
final class LiveSiteTests: XCTestCase {
    /// One site's journey through the whole pipeline.
    private struct Report {
        let site: String
        var bookId: String?
        var title: String?
        var chapterCount: Int?
        var paragraphCount: Int?
        /// Set instead of `paragraphCount` when derivation decided the site is a
        /// comic. Two fields rather than one relabelled, so a report that says
        /// "pages" is a report about a comic and cannot be read as anything else.
        var pageCount: Int?
        var searchHits: Int?
        var failures: [String] = []
        /// Stages that stopped at a wall only a person can get past — an
        /// interactive challenge, or a site wanting the reader signed in. Reported
        /// loudly but kept out of `failures`: handing those to the user *is* the
        /// designed behaviour, so failing the run for one would leave the suite
        /// permanently red for something that works.
        var challenges: [String] = []
        /// Failures this file names as a known limit, with the reason — see
        /// `derivationLimits`. A warning for the same reason a challenge is one: a
        /// limit nobody is going to lift would otherwise keep the run red, and a run
        /// that is always red is one where the day a *new* failure joins it goes
        /// unnoticed.
        var knownLimits: [String] = []

        var line: String {
            let stages = [
                "book=\(bookId ?? "—")",
                "title=\(title ?? "—")",
                "chapters=\(chapterCount.map(String.init) ?? "—")",
                pageCount.map { "pages=\($0)" }
                    ?? "paragraphs=\(paragraphCount.map(String.init) ?? "—")",
                "search=\(searchHits.map(String.init) ?? "n/a")",
            ]
            let verdict = !failures.isEmpty
                ? "FAIL" : (challenges.isEmpty && knownLimits.isEmpty ? "OK  " : "WARN")
            let notes = failures + challenges.map { "\($0) (only a person can clear this — expected)" }
                + knownLimits
            let detail = notes.isEmpty ? "" : "\n        " + notes.joined(separator: "\n        ")
            return "  \(verdict) \(site.padded(to: 10)) \(stages.joined(separator: "  "))\(detail)"
        }

        /// Moves the failures starting with `failure` over to `knownLimits`, and
        /// only those: a site excused for one thing still fails for anything else.
        /// Says so when the site came through clean, so a limit it has since
        /// outgrown is noticed and its entry deleted rather than kept forever.
        mutating func excuse(_ failure: String, because reason: String) {
            let known = failures.filter { $0.hasPrefix(failure) }
            failures.removeAll { $0.hasPrefix(failure) }
            knownLimits += known.map { "\($0) (known limit: \(reason))" }
            if known.isEmpty, failures.isEmpty, challenges.isEmpty {
                knownLimits.append("listed as a known limit, and passed — the entry can go")
            }
        }

        /// A wall only a person can get past is a warning; anything else is a real
        /// failure.
        mutating func record(_ stage: String, _ error: any Error) {
            if WebFetcher.needsTheUser(error) {
                challenges.append("\(stage): \(error.localizedDescription)")
            } else {
                failures.append("\(stage): \(error.localizedDescription)")
            }
        }
    }

    func testLiveSites() async throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["NOVELREADER_LIVE"] == "1",
            "Live site tests are opt-in: run `make test-live`."
        )
        let rules = try loadSeededRules()
        XCTAssertFalse(rules.isEmpty, "No development rules in the app bundle — is this a Debug build?")

        var reports: [Report] = []
        for rule in rules {
            reports.append(await exercise(rule))
        }

        print("\n=== live site report ===\n" + reports.map(\.line).joined(separator: "\n") + "\n")

        let broken = reports.filter { !$0.failures.isEmpty }
        if !broken.isEmpty {
            XCTFail("\(broken.count)/\(reports.count) sites failed:\n" + broken.map(\.line).joined(separator: "\n"))
        }
    }

    /// Cancelling a download while a chapter fetch is in flight.
    ///
    /// This is the shape that crashed the shipping app: tap "download all", tap
    /// cancel, and the run loop came back from a fetch to find the queue it was
    /// working through emptied underneath it. A unit test pins the bookkeeping,
    /// but only a real fetch is slow enough to actually be interrupted — which
    /// is the whole reason the bug survived to a device in the first place.
    func testCancellingADownloadMidFlightDoesNotCrash() async throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["NOVELREADER_LIVE"] == "1",
            "Live site tests are opt-in: run `make test-live`."
        )
        let rules = try loadSeededRules()
        // hjwzw is used only because it is the fastest of the confirmed sites
        // and has no challenge in front of it; nothing here is specific to it.
        guard let rule = rules.first(where: { $0.id.contains("hjwzw") }) else {
            throw XCTSkip("No hjwzw rule seeded")
        }

        let fetcher = WebFetcher()
        let database = try AppDatabase.makeInMemory()
        let repo = LibraryRepo(database: database)
        let files = ChapterFileStore(root: URL.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let service = BookService(fetcher: fetcher, repo: repo)
        let manager = DownloadManager(
            service: service,
            downloads: DownloadStore(database: database, files: files),
            images: ImageFetcher(),
            pacer: RequestPacer(gap: 0.2...0.4),
            queueStore: DownloadQueueStore(
                url: URL.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).json")
            )
        )

        let discovered = try await discoverBookId(rule: rule, fetcher: fetcher)
        let bookId = try XCTUnwrap(discovered)
        let info = try await service.info(rule: rule, siteBookId: bookId)
        let book = try repo.bookmark(siteId: rule.id, siteBookId: bookId, title: info.title)
        let chapters = try await service.refreshCatalog(rule: rule, book: book)
        XCTAssertFalse(chapters.isEmpty)

        manager.start(book: book, rule: rule, chapters: Array(chapters.prefix(5)))
        // Long enough to be inside a fetch, short enough to be before it returns.
        try await Task.sleep(for: .milliseconds(400))
        manager.cancel()
        // The crash landed when the in-flight fetch came back, not at the tap.
        try await Task.sleep(for: .seconds(6))

        XCTAssertEqual(manager.status, .idle, "A cancelled run must settle as idle")
        XCTAssertTrue(manager.jobs.isEmpty)
        print("\n=== cancel-mid-download: survived, status=\(manager.status) ===\n")
    }

    /// A book pasted on the shelf from a site with no source: the source is worked
    /// out, installed, and the book is on the shelf under it — one paste, no trip to
    /// settings. Through the whole environment, because what is being claimed is the
    /// wiring: derivation reading the book is `testDerivesWorkingRulesFromScratch`'s
    /// job, and this is about the paste ending in a source *and* a bookmark.
    ///
    /// hjwzw for the reason the cancel test gives. Its hand rule is only used to find
    /// a book to paste; the environment under test has no rules at all.
    func testPastingABookFromASiteWithNoSourceInstallsOne() async throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["NOVELREADER_LIVE"] == "1",
            "Live site tests are opt-in: run `make test-live`."
        )
        guard let known = try loadSeededRules().first(where: { $0.id.contains("hjwzw") }) else {
            throw XCTSkip("No hjwzw rule seeded")
        }
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let env = AppEnvironment(
            database: try AppDatabase.makeInMemory(),
            files: ChapterFileStore(root: root.appendingPathComponent("files")),
            cache: ChapterCache(files: ChapterFileStore(root: root.appendingPathComponent("cache"))),
            coverFiles: CoverStore(root: root.appendingPathComponent("covers")),
            sites: SiteStore(directory: root.appendingPathComponent("sites")),
            queueStore: DownloadQueueStore(url: root.appendingPathComponent("queue.json"))
        )
        let host = HeadlessHost(webView: env.fetcher.webView)
        defer { host.tearDown() }
        let discovered = try await discoverBookId(rule: known, fetcher: env.fetcher)
        let id = try XCTUnwrap(discovered)
        let address = try XCTUnwrap(known.bookURL(bookId: id))

        env.additions.start(AddBookLine.pasted(address.absoluteString), as: .book)
        await env.additions.settle()

        let line = try XCTUnwrap(env.additions.lines.first)
        print("\n=== paste with no source: \(address) → \(line.status.note ?? "—") ===\n")
        XCTAssertTrue(line.status.isAdded, line.status.note ?? "no note")
        // Found by id rather than as the store's only rule: a Debug build's
        // `SiteStore.load` re-seeds the development rules on every import, so the store
        // holds those too once anything is installed. A derived rule's id is its host.
        let siteHost = try XCTUnwrap(address.host())
        let source = try XCTUnwrap(env.sites.rule(id: siteHost), "the derived source is installed")
        XCTAssertEqual(
            env.books.map(\.siteId), [source.id],
            "the book is on the shelf under the source that was just made"
        )
        XCTAssertEqual(env.books.first?.siteBookId, source.bookId(from: address))
    }

    /// Derives a rule for each known site *from nothing but a book URL*, and
    /// checks the result actually reads that book.
    ///
    /// The six hand-written rules are the control group: they were verified
    /// against the live sites, so if derivation reproduces working catalogs and
    /// readable chapter text on the same six, it has a real chance on the
    /// seventh site nobody has looked at. The hand rules are used only to find a
    /// book to point at — the derivation itself sees a URL and a web view. A site
    /// whose URLs derivation cannot express is named in `derivationLimits`, for
    /// that one failure only.
    func testDerivesWorkingRulesFromScratch() async throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["NOVELREADER_LIVE"] == "1",
            "Live site tests are opt-in: run `make test-live`."
        )
        let rules = try loadSeededRules()
        XCTAssertFalse(rules.isEmpty, "No development rules in the app bundle — is this a Debug build?")

        var reports: [Report] = []
        for rule in rules {
            var report = await deriveAndExercise(rule)
            if let limit = Self.derivationLimits[rule.id] {
                report.excuse(limit.failure, because: limit.reason)
            }
            reports.append(report)
        }

        print("\n=== rule derivation report ===\n" + reports.map(\.line).joined(separator: "\n") + "\n")

        let broken = reports.filter { !$0.failures.isEmpty }
        if !broken.isEmpty {
            XCTFail("derivation failed for \(broken.count)/\(reports.count) sites:\n"
                    + broken.map(\.line).joined(separator: "\n"))
        }
    }

    /// The same, for the comic sites derivation can reach.
    ///
    /// Two halves of that reach are read off the hand-written rule, because both
    /// are real limits of derivation rather than ways of avoiding red:
    ///
    /// - `images` has to come from the DOM. Derivation looks for a run of `<img>`
    ///   it can name with a selector, so a site that builds its page list inside a
    ///   packed script or hangs it off a global is out of reach by construction.
    /// - `catalog.linkAttribute` has to be absent. A rule needs that field when the
    ///   site's chapter links carry no address — 8comic writes
    ///   `<a href="#" onclick="cview('103-1.html', 3)">` — and a catalog nobody can
    ///   read out of `href` stops derivation before the question of images comes up.
    ///   Guarding catalog inference is `testDerivesWorkingRulesFromScratch`'s job.
    ///
    /// The third is named, because nothing in the rule spells it. Derivation
    /// anchors on a token the book URL and its chapter links share, and on
    /// mycomic there is none: a book is `/comics/19799` and its chapters are a
    /// flat `/chapters/9771` apiece, saying nothing about which book they belong
    /// to. peppercarrot has no `{bookId}` in its chapter template either and is
    /// still reachable, because its book id happens to be spelled in its host —
    /// a coincidence of that site, not a property a filter could read. So the
    /// honest version of this exclusion is the site's name and the reason.
    func testDerivesWorkingComicRulesFromScratch() async throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["NOVELREADER_LIVE"] == "1",
            "Live site tests are opt-in: run `make test-live`."
        )
        let rules = try LiveSiteRules.seeded().filter { rule in
            rule.kind == .comic
                && rule.catalog.linkAttribute == nil
                && rule.images?.strategies.contains { $0.type == .dom } == true
                && rule.id != "mycomic"
        }
        try XCTSkipIf(rules.isEmpty, "No comic rule is within derivation's reach")

        var reports: [Report] = []
        for rule in rules {
            reports.append(await deriveAndExercise(rule))
        }

        print("\n=== comic rule derivation report ===\n"
              + reports.map(\.line).joined(separator: "\n") + "\n")

        let broken = reports.filter { !$0.failures.isEmpty }
        if !broken.isEmpty {
            XCTFail("comic derivation failed for \(broken.count)/\(reports.count) sites:\n"
                    + broken.map(\.line).joined(separator: "\n"))
        }
    }

    /// Derives each site's *search* from its own search box, and checks the
    /// derived block really returns books.
    ///
    /// Reported per site rather than asserted globally: some of these sites
    /// genuinely cannot be searched by this route — quanben5 has no search form
    /// at all, and `searchDerivationLimits` names the rest with the reason — and a
    /// suite that failed for that would be red forever. What must not happen is a
    /// site whose hand-written rule searches fine yielding nothing here.
    func testDerivesSearchFromTheSitesOwnForm() async throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["NOVELREADER_LIVE"] == "1",
            "Live site tests are opt-in: run `make test-live`."
        )
        let rules = try loadSeededRules()
        var lines: [String] = []
        var regressions: [String] = []

        for rule in rules {
            let fetcher = WebFetcher()
            let host = HeadlessHost(webView: fetcher.webView)
            defer { host.tearDown() }
            let limit = Self.searchDerivationLimits[rule.id]
            do {
                let derived = try await SearchDeriver(fetcher: fetcher)
                    .derive(for: rule, probe: Self.searchProbe(for: rule))
                lines.append("  OK   \(rule.id.padded(to: 10)) \(derived.search.method.rawValue) "
                             + "\(derived.search.url)  hits=\(derived.sampleTitles.count)"
                             + (limit == nil ? "" : "  (listed as a known limit — the entry can go)"))
            } catch {
                // A site the hand-written rule can search must be derivable too —
                // but only failures of *this* logic count. A site with no search
                // at all, and anything the network layer reported (a challenge to
                // hand to the user, a refused connection from a host that
                // throttles automation), say nothing about the derivation.
                if let limit, (error as? SearchDeriver.DeriveError) == limit.error {
                    lines.append("  WARN \(rule.id.padded(to: 10)) known limit: \(limit.reason)")
                    continue
                }
                let excused = rule.search == nil || error is WebFetcher.FetchError
                let line = "  \(excused ? "—   " : "FAIL") \(rule.id.padded(to: 10)) "
                    + "\(excused ? "note" : "REGRESSION"): \(error.localizedDescription)"
                lines.append(line)
                if !excused { regressions.append(line) }
            }
        }

        print("\n=== search derivation report ===\n" + lines.joined(separator: "\n") + "\n")
        if !regressions.isEmpty {
            XCTFail("search derivation lost sites that the hand-written rules can search:\n"
                    + regressions.joined(separator: "\n"))
        }
    }

    private func deriveAndExercise(_ known: SiteRule) async -> Report {
        var report = Report(site: known.id)
        let fetcher = WebFetcher()
        let host = HeadlessHost(webView: fetcher.webView)
        defer { host.tearDown() }

        // The known rule is used for one thing only: finding a real book URL to
        // hand over. Everything after this point is derivation.
        let bookURL: URL
        do {
            guard let id = try await discoverBookId(rule: known, fetcher: fetcher),
                  let url = known.bookURL(bookId: id)
            else {
                report.failures.append("homepage: no book link found")
                return report
            }
            report.bookId = id
            bookURL = url
        } catch {
            report.record("homepage", error)
            return report
        }

        do {
            // Nothing installed: this run is measuring what derivation alone can
            // work out. Handing it the known rule would only make it refuse.
            let draft = try await RuleDeriver(fetcher: fetcher, installed: [])
                .derive(from: bookURL)
            report.title = draft.preview.bookTitle
            report.chapterCount = draft.preview.chapterCount

            // The derived rule has to be able to find the book again from the
            // same URL, or the user could add the source but not the book.
            if draft.rule.bookId(from: bookURL) != report.bookId {
                report.failures.append(
                    "derived bookId pattern does not recover \(report.bookId ?? "—") from the book URL"
                )
            }
            // What kind derivation decided this site is, asserted against what the
            // hand-written rule says it is rather than assumed. The two are told
            // apart by one thing — whether a single selector names a run of images
            // — and a novel whose chapters carry a few illustrations is exactly the
            // page that could tip the wrong way, silently, into a source that shows
            // the reader nothing.
            switch (known.kind, draft.preview.evidence) {
            case (.novel, .text(let excerpt)):
                report.paragraphCount = excerpt.count
                if excerpt.count < 60 {
                    report.failures.append("derived rule extracted only \(excerpt.count) characters")
                }
            case (.comic, .pages(let count, let first)):
                report.pageCount = count
                if !first.hasPrefix("http") {
                    report.failures.append("first page address is not absolute: \(first)")
                }
            case (.novel, .pages(let count, let first)):
                report.failures.append("derived as a comic: \(count) pages, first \(first)")
            case (.comic, .text(let excerpt)):
                report.failures.append("derived as a novel: \(excerpt.prefix(60))")
            // Unreachable twice over: `SiteStore.importRule` refuses a rule that claims
            // to read feeds, so no installed rule can be one, and derivation has no path
            // to producing one either. Recorded as a failure rather than ignored, since
            // arriving here would mean one of those two things has stopped being true.
            case (.feed, _):
                report.failures.append("a feed source reached rule derivation")
            }
            // A template missing its placeholder builds the same URL for every
            // chapter — which still previews fine, because the preview reads a
            // real catalog link rather than a built URL.
            if !draft.rule.urls.chapter.contains("{chapterId}") {
                report.failures.append("chapter template has no {chapterId}: \(draft.rule.urls.chapter)")
            }
            if !draft.rule.urls.catalog.contains("{bookId}") {
                report.failures.append("catalog template has no {bookId}: \(draft.rule.urls.catalog)")
            }
            // An http template on a site served over https downgrades every
            // later request to plaintext. It is not blocked — the app allows
            // arbitrary loads inside web content, which these sites need — so
            // nothing would ever surface it except this check.
            if bookURL.scheme == "https", !draft.rule.urls.chapter.hasPrefix("https://") {
                report.failures.append("chapter template is not https: \(draft.rule.urls.chapter)")
            }
        } catch {
            report.record("derive", error)
        }
        return report
    }

    // MARK: - One site

    private func exercise(_ rule: SiteRule) async -> Report {
        var report = Report(site: rule.id)
        let fetcher = WebFetcher()
        let host = HeadlessHost(webView: fetcher.webView)
        defer { host.tearDown() }

        guard let database = try? AppDatabase.makeInMemory() else {
            report.failures.append("could not open an in-memory database")
            return report
        }
        let repo = LibraryRepo(database: database)
        let service = BookService(fetcher: fetcher, repo: repo)

        // 1. Find a book the site itself links to.
        do {
            report.bookId = try await discoverBookId(rule: rule, fetcher: fetcher)
        } catch {
            report.record("homepage", error)
            return report
        }
        guard let siteBookId = report.bookId else {
            report.failures.append("homepage: no link matched idPatterns.bookId")
            return report
        }

        // 2. Book page.
        var book: Book
        do {
            let info = try await service.info(rule: rule, siteBookId: siteBookId)
            report.title = info.title
            book = try repo.bookmark(
                siteId: rule.id, siteBookId: siteBookId,
                title: info.title, author: info.author, coverURL: info.cover
            )
        } catch {
            report.record("book", error)
            return report
        }

        // 3. Catalog.
        var chapters: [Chapter] = []
        do {
            chapters = try await service.refreshCatalog(rule: rule, book: book)
            report.chapterCount = chapters.count
        } catch {
            report.record("catalog", error)
        }

        // 4. Chapter text — the stage the rule notes are least sure about.
        if let first = chapters.first {
            do {
                let paragraphs = try await service.chapterParagraphs(rule: rule, chapter: first)
                report.paragraphCount = paragraphs.count
                let text = paragraphs.joined()
                if text.count < 100 {
                    report.failures.append("chapter: only \(text.count) characters extracted")
                }
            } catch {
                report.record("chapter", error)
            }
        }

        // 5. Search, where the rule claims to support it.
        if rule.search != nil {
            do {
                let hits = try await SearchService(fetcher: fetcher).search(Self.searchProbe(for: rule), in: rule)
                report.searchHits = hits.count
                if hits.isEmpty { report.failures.append("search: returned no rows") }
            } catch {
                report.record("search", error)
            }
        }

        return report
    }

    /// What a site is searched for: 劍來, unless it is one of `searchProbes`.
    ///
    /// Two characters, not one: twking rejects anything under 4 bytes
    /// ("搜索關鍵字請不要少于 4 個字節"), and a probe that a healthy site refuses
    /// would report the rule as broken when it is fine.
    private static func searchProbe(for rule: SiteRule) -> String {
        searchProbes[rule.id] ?? "劍來"
    }

    /// A title the site carries, spelled the way the site spells it, for the sites
    /// where 劍來 is not one. Both searches read it: a query a healthy site is right
    /// to answer with nothing reports that site broken, every run, and a suite that
    /// is always red for a known reason is one nobody reads.
    ///
    /// - cxyqw is a romance-only site. It has never carried 劍來, answers it with an
    ///   honest empty page, and was reported FAIL for that. 王妃 returned 60 rows on
    ///   2026-09-26 and derived a working search on 2026-09-28.
    /// - 52shuku is simplified-only and its search does not convert. `SearchService`
    ///   gets there anyway by retrying the other script form, but `SearchDeriver`
    ///   submits the box as typed — which is how the app uses it too: its probe
    ///   starts as the title of a book shelved from that site, already in the site's
    ///   own script. On 2026-09-28 劍來 derived nothing there, 4 times of 4; 剑来
    ///   derived the site's own endpoint.
    ///
    /// qimao is simplified-only as well and is left on 劍來 on purpose: with 52shuku
    /// taken off it, qimao is what still proves, live, that a traditional query
    /// reaches a simplified site through that retry.
    private static let searchProbes: [String: String] = [
        "cxyqw": "王妃",
        "52shuku": "剑来",
    ]

    /// Sites whose rule derivation fails for a limit of derivation rather than a
    /// fault in it: the failure that is excused, and why.
    ///
    /// Matched on the failure's own text, not the site: 52shuku is excused for its
    /// book id and nothing else, so a derivation that also lost its chapter text
    /// there would still fail the run.
    private static let derivationLimits: [String: (failure: String, reason: String)] = [
        "52shuku": (
            "derived bookId pattern does not recover",
            "a book id there is the whole path, category and sub-folder included "
                + "(xiandaidushi/25_b/bkfnt), the site 404s any shorter form, and derivation "
                + "reads one path segment as the id — see the rule's notes, 2026-09-24"
        ),
    ]

    /// Sites whose search `SearchDeriver` cannot reach by construction, the error it
    /// stops with there, and why. Measured on 2026-09-28 — the error through the app's
    /// own fetcher, the reason by sampling the page — and every one of them has a
    /// hand-written search block that works.
    ///
    /// Keyed on the error as well as the site: qimao is excused for having no box it
    /// can type into, so the day it gets one and that stops working, that is a
    /// regression again.
    private static let searchDerivationLimits: [String: (error: SearchDeriver.DeriveError, reason: String)] = [
        "qimao": (
            .noSearchForm,
            "no <form>, and the search box has no id or name — only a placeholder — so the "
                + "typed-box path has no selector to type into"
        ),
        "99csw": (
            .noResults,
            "the results are filled in after load: the landing page has 0 book links at "
                + "load and 16 once they arrive, which the hand rule waits for with search.waitFor"
        ),
    ]

    /// Reads every link on the site's front page and returns the first that the
    /// rule can read a book id from — while rejecting chapter links, which on
    /// several of these sites also match the book pattern.
    private func discoverBookId(rule: SiteRule, fetcher: WebFetcher) async throws -> String? {
        try await LiveSiteRules.discoverBookId(rule: rule, fetcher: fetcher)
    }

    // MARK: - Fixtures

    /// The seeded rules this suite can drive.
    private func loadSeededRules() throws -> [SiteRule] {
        try LiveSiteRules.seeded().filter { $0.kind == .novel }
    }
}

/// Puts the fetcher's web view in a real window.
///
/// Not optional: WKWebView never completes layout-dependent work — including the
/// JS that clears a non-interactive Cloudflare challenge — while it has no
/// window, so a windowless fetch against these hosts times out every time.
@MainActor
final class HeadlessHost {
    private let window: UIWindow

    init(webView: UIView) {
        window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.isHidden = false
        window.addSubview(webView)
    }

    func tearDown() {
        window.subviews.forEach { $0.removeFromSuperview() }
        window.isHidden = true
    }
}

extension String {
    func padded(to width: Int) -> String {
        count >= width ? self : self + String(repeating: " ", count: width - count)
    }
}

/// The rules the Debug build phase copied into the app bundle.
///
/// The test bundle is hosted by the app, so `Bundle.main` is the app. Shared with
/// the comic live checks: both suites read the same seeded folder and each takes
/// the kinds it can drive.
enum LiveSiteRules {
    /// Reads every link on a site's front page and returns the ones the rule can
    /// read a book id from — while rejecting chapter links, which on several of
    /// these sites also match the book pattern.
    ///
    /// Discovering the book rather than hardcoding one is what makes these suites
    /// also a test of `idPatterns`: the ids come out of links the site published
    /// today, not out of a fixture written when the rule was.
    ///
    /// Several rather than one, because "any book on this site" and "every book on
    /// this site" are not the same claim. 8comic gates roughly one book in ten
    /// behind a member login and lists anime-only titles that have no chapters at
    /// all; both are the site working as designed, and both are the *first* link on
    /// its front page often enough that a one-shot pick reports a healthy rule as
    /// broken. The caller decides how many to try.
    @MainActor
    static func discoverBookIds(
        rule: SiteRule, fetcher: WebFetcher, limit: Int = 1
    ) async throws -> [String] {
        struct Links: Decodable { let hrefs: [String] }
        guard limit > 0, let home = URL(string: "https://\(rule.host)/") else { return [] }
        let script = """
        (function () {
          return {
            hrefs: Array.prototype.slice.call(document.querySelectorAll('a[href]'))
              .map(function (a) { return a.href; })
          };
        })()
        """
        let links = try await fetcher.fetch(home, extracting: script, as: Links.self)
        var ids: [String] = []
        for href in links.hrefs {
            guard let url = URL(string: href), rule.matches(url) else { continue }
            guard rule.chapterId(from: url) == nil, let id = rule.bookId(from: url) else { continue }
            guard !ids.contains(id) else { continue }
            ids.append(id)
            if ids.count == limit { break }
        }
        return ids
    }

    @MainActor
    static func discoverBookId(rule: SiteRule, fetcher: WebFetcher) async throws -> String? {
        try await discoverBookIds(rule: rule, fetcher: fetcher).first
    }

    static func seeded() throws -> [SiteRule] {
        guard let folder = Bundle.main.url(forResource: "DevSiteRules", withExtension: nil) else {
            return []
        }
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        let decoder = JSONDecoder()
        // TEST_RUNNER_NOVELREADER_SITE=<rule id>: a new rule is checked without asking every other site.
        let only = ProcessInfo.processInfo.environment["NOVELREADER_SITE"]
        return try files
            .filter { $0.pathExtension == "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .map { try decoder.decode(SiteRule.self, from: try Data(contentsOf: $0)) }
            .filter { only == nil || $0.id == only }
    }
}
