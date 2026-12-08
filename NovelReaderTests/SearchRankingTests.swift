import XCTest
@testable import NovelReader

@MainActor
final class SearchRankingTests: XCTestCase {
    private func hit(_ title: String) -> SearchResult {
        SearchResult(
            id: "s|\(title)", siteId: "s", siteName: "S", siteBookId: title,
            title: title, author: nil, coverURL: nil
        )
    }

    /// The book the reader typed goes first, whichever script the site wrote it in.
    func testExactTitleLeadsInEitherScript() {
        let ranked = SearchRanking.rank(
            [hit("斗罗大陆外传"), hit("鬥羅大陸"), hit("斗罗大陆")], for: "斗羅大陸"
        )
        XCTAssertEqual(ranked.exact.map(\.title), ["鬥羅大陸", "斗罗大陆"])
        XCTAssertEqual(ranked.partial.map(\.title), ["斗罗大陆外传"])
    }

    /// A site that answers every query with the same list must not pass that list off
    /// as near misses: a title sharing fewer than two characters with the query goes.
    func testDropsTitlesSharingFewerThanTwoCharacters() {
        let ranked = SearchRanking.rank(
            [hit("詭秘之主"), hit("大奉打更人"), hit("劍道第一仙"), hit("雪中悍刀行")], for: "劍來"
        )
        XCTAssertTrue(ranked.exact.isEmpty)
        XCTAssertTrue(ranked.partial.isEmpty, "\(ranked.partial.map(\.title))")
    }

    /// Near misses are capped, and the ones holding the whole query come before the
    /// ones that merely share characters with it.
    func testKeepsAtMostFiveNearMissesWholeQueryFirst() {
        let titles = ["來劍", "劍來之後", "劍與來客", "劍來前傳", "有劍有來", "劍來後傳", "來了一劍"]
        let ranked = SearchRanking.rank(titles.map(hit), for: "劍來")
        XCTAssertEqual(ranked.partial.count, SearchRanking.partialLimit)
        XCTAssertEqual(Array(ranked.partial.prefix(3)).map(\.title), ["劍來之後", "劍來前傳", "劍來後傳"])
    }

    func testSitesOrderExactThenNearThenWallThenNothing() {
        let exact = SiteSearchOutcome(siteId: "a", siteName: "A", results: [hit("劍來")], failure: nil, exactCount: 1)
        let near = SiteSearchOutcome(siteId: "b", siteName: "B", results: [hit("劍來前傳")], failure: nil)
        let wall = SiteSearchOutcome(
            siteId: "c", siteName: "C", results: [],
            failure: WebFetcher.FetchError.challengePresented(URL(string: "https://c.example")!)
        )
        let empty = SiteSearchOutcome(siteId: "d", siteName: "D", results: [], failure: nil)
        let broken = SiteSearchOutcome(siteId: "e", siteName: "E", results: [], failure: WebFetcher.FetchError.timedOut)
        XCTAssertEqual(
            [empty, wall, broken, near, exact].map(SearchRanking.tier(of:)),
            [3, 2, 3, 1, 0]
        )
    }
}
