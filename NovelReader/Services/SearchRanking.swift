import Foundation

enum SearchRanking {
    static let partialLimit = 5

    struct Ranked {
        let exact: [SearchResult]
        let partial: [SearchResult]
    }

    static func rank(_ results: [SearchResult], for query: String) -> Ranked {
        let wanted = folded(query)
        guard !wanted.isEmpty else { return Ranked(exact: [], partial: []) }
        let wantedCharacters = Set(wanted)
        let required = min(2, wantedCharacters.count)

        var exact: [SearchResult] = []
        var partial: [(result: SearchResult, contains: Bool, shared: Int, order: Int)] = []
        for (order, result) in results.enumerated() {
            let title = folded(result.title)
            if title == wanted {
                exact.append(result)
                continue
            }
            let shared = wantedCharacters.intersection(title).count
            guard shared >= required else { continue }
            partial.append((result, title.contains(wanted), shared, order))
        }
        partial.sort { a, b in
            if a.contains != b.contains { return a.contains }
            if a.shared != b.shared { return a.shared > b.shared }
            return a.order < b.order
        }
        return Ranked(exact: exact, partial: partial.prefix(partialLimit).map(\.result))
    }

    /// Where a site's section goes: books that are exactly the query first, then
    /// near misses, then a site waiting on the reader, then the sites with nothing.
    static func tier(of outcome: SiteSearchOutcome) -> Int {
        if outcome.exactCount > 0 { return 0 }
        if !outcome.results.isEmpty { return 1 }
        if let failure = outcome.failure, WebFetcher.needsTheUser(failure) { return 2 }
        return 3
    }

    static func folded(_ text: String) -> String {
        let simplified = ChineseText.rendered(text, in: ChineseScript(depth: .characters, target: .simplified))
        return String(simplified.lowercased().unicodeScalars.filter {
            CharacterSet.alphanumerics.contains($0)
        }.map(Character.init))
    }
}
