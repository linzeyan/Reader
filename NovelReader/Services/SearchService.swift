import Foundation
import Observation
import WebKit

/// One hit from a site's search results.
struct SearchResult: Identifiable, Hashable {
    /// `siteId|siteBookId` — the same identity the library uses, so a result can
    /// be checked against existing bookmarks without another lookup shape.
    let id: String
    let siteId: String
    let siteName: String
    let siteBookId: String
    let title: String
    let author: String?
    let coverURL: String?
}

/// What one site produced for a query. Carries the failure rather than throwing
/// it, because a cross-site search must report "3 sites answered, 1 needs
/// verification, 1 has no search support" instead of collapsing on the first
/// site that misbehaves.
struct SiteSearchOutcome: Identifiable {
    var id: String { siteId }
    let siteId: String
    let siteName: String
    let results: [SearchResult]
    let failure: (any Error)?
    var exactCount = 0
}

/// Searches one site, or every site at once.
@MainActor
@Observable
final class SearchService {
    @ObservationIgnored private let fetcher: WebFetcher
    @ObservationIgnored private let makeHelper: (() -> WebFetcher)?
    private(set) var helperViews: [WKWebView] = []

    static let maxConcurrentSites = 3

    init(fetcher: WebFetcher, makeHelper: (() -> WebFetcher)? = nil) {
        self.fetcher = fetcher
        self.makeHelper = makeHelper
    }

    // MARK: - Single site

    /// Searches a site for every script form of `query` and merges the hits.
    ///
    /// The first form is what the user typed, so its results lead. A later form
    /// only contributes books the earlier ones did not already find; a site that
    /// happens to match both scripts must not show every book twice.
    ///
    /// A failure on the *first* form propagates — that is the search the user
    /// asked for, and swallowing its error would show an empty page with no
    /// explanation. A failure on a follow-up form is ignored: it was a bonus.
    func search(_ query: String, in rule: SiteRule) async throws -> [SearchResult] {
        try await search(query, in: rule, using: fetcher)
    }

    private func search(_ query: String, in rule: SiteRule, using fetcher: WebFetcher) async throws -> [SearchResult] {
        var merged: [SearchResult] = []
        var seen: Set<String> = []
        for (index, form) in ChineseVariants.forms(of: query).enumerated() {
            let hits: [SearchResult]
            if index == 0 {
                hits = try await searchOnce(form, in: rule, using: fetcher)
            } else {
                guard let extra = try? await searchOnce(form, in: rule, using: fetcher) else { continue }
                hits = extra
            }
            for hit in hits where seen.insert(hit.id).inserted {
                merged.append(hit)
            }
        }
        return merged
    }

    private func searchOnce(_ query: String, in rule: SiteRule, using fetcher: WebFetcher) async throws -> [SearchResult] {
        try rule.requireWebAddresses()
        guard let search = rule.search else { throw ExtractorScript.BuildError.searchUnsupported }
        let extractor = try ExtractorScript.searchResults(rule)

        let payload: ExtractorScript.SearchPayload
        switch search.method {
        case .get:
            guard let url = Self.getSearchURL(search, query: query) else {
                throw ExtractorScript.BuildError.encodingFailed
            }
            payload = try await fetcher.fetch(
                url, extracting: extractor, as: ExtractorScript.SearchPayload.self,
                signIn: rule.signIn, waitingFor: search.waitFor, comingFrom: Self.origin(of: url)
            )
        case .post:
            // Land on the site first so the submitted form inherits the site's
            // charset and cookies, then post from inside the page.
            guard let origin = URL(string: search.url).flatMap(Self.origin(of:)) else {
                throw ExtractorScript.BuildError.encodingFailed
            }
            let submit = try ExtractorScript.submitSearch(rule, query: query)
            payload = try await fetcher.fetch(
                origin, submitting: submit, extracting: extractor,
                as: ExtractorScript.SearchPayload.self, signIn: rule.signIn,
                waitingFor: search.waitFor
            )
        }

        return payload.rows.compactMap { row in
            guard let url = URL(string: row.url), let bookId = rule.bookId(from: url) else { return nil }
            return SearchResult(
                id: Book.makeId(siteId: rule.id, siteBookId: bookId),
                siteId: rule.id,
                siteName: rule.name,
                siteBookId: bookId,
                title: row.title,
                author: row.author,
                coverURL: row.cover
            )
        }
    }

    nonisolated static func origin(of url: URL) -> URL? {
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        components?.path = "/"
        components?.query = nil
        components?.fragment = nil
        return components?.url
    }

    /// Pure URL templating — no main-actor state involved, so it stays callable
    /// from anywhere (and directly testable).
    nonisolated static func getSearchURL(_ search: SiteRule.Search, query: String) -> URL? {
        let escaped = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? query
        return URL(string: search.url.replacingOccurrences(of: "{query}", with: escaped))
    }

    // MARK: - All sites

    /// Searches every rule and yields each site's outcome as it lands, ranked against
    /// the query.
    ///
    /// Up to `maxConcurrentSites` sites at a time, each in a web view of its own that is
    /// dropped once the search ends, so the download queue keeps the shared one.
    func searchAll(_ query: String, in rules: [SiteRule]) -> AsyncStream<SiteSearchOutcome> {
        AsyncStream { continuation in
            let task = Task { @MainActor in
                let fetchers = self.fetchers(for: rules.count)
                let queue = RuleQueue(rules)
                await withTaskGroup(of: Void.self) { group in
                    for fetcher in fetchers {
                        group.addTask { @MainActor in
                            while !Task.isCancelled, let rule = queue.next() {
                                continuation.yield(await self.outcome(of: query, in: rule, using: fetcher))
                            }
                        }
                    }
                }
                self.release(fetchers)
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func outcome(of query: String, in rule: SiteRule, using fetcher: WebFetcher) async -> SiteSearchOutcome {
        do {
            let ranked = SearchRanking.rank(try await search(query, in: rule, using: fetcher), for: query)
            return SiteSearchOutcome(
                siteId: rule.id, siteName: rule.name, results: ranked.exact + ranked.partial,
                failure: nil, exactCount: ranked.exact.count
            )
        } catch {
            return SiteSearchOutcome(siteId: rule.id, siteName: rule.name, results: [], failure: error)
        }
    }

    private func fetchers(for siteCount: Int) -> [WebFetcher] {
        guard let makeHelper, siteCount > 0 else { return [fetcher] }
        let helpers = (0..<min(Self.maxConcurrentSites, siteCount)).map { _ in makeHelper() }
        helperViews += helpers.map(\.webView)
        return helpers
    }

    private func release(_ fetchers: [WebFetcher]) {
        let views = Set(fetchers.map { ObjectIdentifier($0.webView) })
        helperViews.removeAll { views.contains(ObjectIdentifier($0)) }
    }
}

@MainActor
private final class RuleQueue {
    private var rules: ArraySlice<SiteRule>

    init(_ rules: [SiteRule]) { self.rules = rules[...] }

    func next() -> SiteRule? { rules.popFirst() }
}
