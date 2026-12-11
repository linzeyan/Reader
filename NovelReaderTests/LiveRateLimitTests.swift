import XCTest
@testable import NovelReader

/// Reads one site's chapters back to back until the site turns the reader away, and checks
/// that what comes back then is a refusal rather than a chapter (fb20261211b).
///
/// Destructive to the tester's standing with the site — it ends in a temporary ban of this
/// machine's address — so it is opt-in twice over and not part of `make test-live`:
///
///     TEST_RUNNER_NOVELREADER_LIVE=1 TEST_RUNNER_NOVELREADER_RATE_SITE=czbooks xcodebuild test … \
///       -only-testing:NovelReaderTests/LiveRateLimitTests
///
/// `NOVELREADER_RATE_LIMIT` caps the chapters tried (default 300).
@MainActor
final class LiveRateLimitTests: XCTestCase {
    func testARefusalIsNeverReadAsAChapter() async throws {
        let env = ProcessInfo.processInfo.environment
        try XCTSkipUnless(env["NOVELREADER_LIVE"] == "1", "Live and opt-in: see the type's comment.")
        let siteId = try XCTUnwrap(env["NOVELREADER_RATE_SITE"], "Name the site to exhaust.")
        let cap = Int(env["NOVELREADER_RATE_LIMIT"] ?? "") ?? 300
        let rule = try XCTUnwrap(try LiveSiteRules.seeded().first { $0.id == siteId })

        let fetcher = WebFetcher()
        let host = HeadlessHost(webView: fetcher.webView)
        defer { host.tearDown() }
        let repo = LibraryRepo(database: try AppDatabase.makeInMemory())
        let service = BookService(fetcher: fetcher, repo: repo)

        var chapters: [Chapter] = []
        for siteBookId in try await LiveSiteRules.discoverBookIds(rule: rule, fetcher: fetcher, limit: 40) {
            guard let info = try? await service.info(rule: rule, siteBookId: siteBookId),
                  let book = try? repo.bookmark(
                      siteId: rule.id, siteBookId: siteBookId, kind: rule.kind,
                      title: info.title, author: info.author, coverURL: info.cover
                  ),
                  let catalog = try? await service.refreshCatalog(rule: rule, book: book)
            else { continue }
            chapters += catalog
            if chapters.count >= cap { break }
        }
        XCTAssertFalse(chapters.isEmpty, "no catalog opened")

        let start = ContinuousClock.now
        for (n, chapter) in chapters.prefix(cap).enumerated() {
            let elapsed = (ContinuousClock.now - start).components.seconds
            do {
                let paragraphs = try await service.chapterParagraphs(rule: rule, chapter: chapter)
                XCTAssertFalse(
                    paragraphs.contains { $0.contains("Cloudflare") || $0.contains("rate limited") },
                    "a refusal came back as chapter \(n): \(paragraphs.prefix(6))"
                )
                print("rate-probe \(n) ok t=\(elapsed)s paras=\(paragraphs.count) first=\(paragraphs.first?.prefix(20) ?? "")")
            } catch BookService.ServiceError.refused {
                print("rate-probe \(n) REFUSED t=\(elapsed)s — detected, not stored")
                return
            } catch {
                print("rate-probe \(n) error t=\(elapsed)s \(WebFetcher.traceName(of: error)) \(error.localizedDescription)")
            }
        }
        print("rate-probe: \(min(cap, chapters.count)) chapters read without a refusal")
    }
}
