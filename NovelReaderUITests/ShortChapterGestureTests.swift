import XCTest

/// fb20261228a: 「章節過短 不滿一頁 就無法點擊 滑動翻頁 這次是第一章 之前好像有最後一章 也是這樣」.
/// Everything that loaded a neighbouring chapter hung off the column moving, and a chapter
/// that fits on the screen cannot move: its reader could neither tap nor swipe out of it.
///
/// Each book here has six chapters of about half a screen, so every one of them is the
/// reported kind, and a walk that starts at either end crosses several of them.
final class ShortChapterGestureTests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
    }

    private func launch(shelf: String, mode: String) {
        app = XCUIApplication()
        app.launchArguments = [
            "-NovelReaderDemoSeed", "-NovelReaderDemoShort", "-library.home", "library",
            "-library.defaultMediaMode", shelf, "-reader.mode", mode, "-reader.pageTurn", "both",
            "-AppleLanguages", "(en)",
        ]
        app.launch()
    }

    private func open(_ book: String, chapter: String) {
        let shown = app.descendants(matching: .any).matching(identifier: "library.book")
            .containing(.staticText, identifier: book).firstMatch
        XCTAssertTrue(shown.waitForExistence(timeout: 30), "\(book) should be on the shelf")
        shown.tap()
        let row = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label BEGINSWITH %@", chapter)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 20), "\(chapter) should be listed: \(app.debugDescription)")
        row.tap()
    }

    private func tap(atHeight dy: CGFloat) {
        app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: dy)).tap()
    }

    /// What is on the glass, top to bottom. Out of one snapshot, for `topParagraphLabel`'s reason.
    private func onScreen(_ identifier: String) -> [(label: String, y: CGFloat)] {
        guard let window = try? app.windows.firstMatch.snapshot() else { return [] }
        var found: [(label: String, y: CGFloat)] = []
        var pending = [window]
        while let node = pending.popLast() {
            pending.append(contentsOf: node.children)
            if node.identifier == identifier, node.frame.maxY > window.frame.minY, node.frame.minY < window.frame.maxY {
                found.append((node.label, node.frame.minY))
            }
        }
        return found.sorted { $0.y < $1.y }
    }

    /// The chapters whose text is on the glass, in the order it runs down the screen.
    private func chaptersShown() -> [Int] {
        var numbers: [Int] = []
        for text in onScreen("reader.paragraph") {
            guard text.label.hasPrefix("第"), let number = text.label.dropFirst().first?.wholeNumberValue,
                  !numbers.contains(number)
            else { continue }
            numbers.append(number)
        }
        return numbers
    }

    /// A page is drawn, not put in the accessibility tree, so which chapter it belongs to is
    /// read off the control bar.
    private func expectPage(of chapter: String, _ message: String) {
        let page = app.descendants(matching: .any).matching(identifier: "reader.page").firstMatch
        XCTAssertTrue(page.waitForExistence(timeout: 20), "the paginated renderer should be showing")
        Thread.sleep(forTimeInterval: 1)
        tap(atHeight: 0.5)
        let title = app.descendants(matching: .any).matching(identifier: "reader.chapterTitle").firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 5), "the control bar should be up")
        XCTAssertTrue(title.label.hasPrefix(chapter), "\(message); the page is of \(title.label)")
        tap(atHeight: 0.5)
        XCTAssertTrue(title.waitForNonExistence(timeout: 5), "the control bar should be gone")
    }

    private func wait(_ message: String, until done: () -> Bool) {
        let limit = Date(timeIntervalSinceNow: 8)
        while !done() {
            guard Date() < limit else {
                add(XCTAttachment(screenshot: app.screenshot()))
                return XCTFail("\(message); on screen: \(chaptersShown()), \(onScreen("comic.page"))")
            }
            Thread.sleep(forTimeInterval: 0.3)
        }
    }

    private func scrollOutOfTheFirst(shelf: String, book: String, chapter: (Int) -> String) {
        launch(shelf: shelf, mode: "scroll")
        open(book, chapter: chapter(1))
        XCTAssertTrue(app.otherElements["reader.text"].waitForExistence(timeout: 20))
        wait("the chapter after a first one shorter than the screen should follow it") {
            chaptersShown().starts(with: [1, 2])
        }
        tap(atHeight: 0.85)
        wait("a tap should turn past the first chapter") { chaptersShown().first ?? 1 > 1 }
        let reached = chaptersShown().first ?? 0
        app.swipeUp()
        wait("and so should a swipe") { chaptersShown().first ?? 0 > reached }
    }

    private func scrollOutOfTheLast(shelf: String, book: String, chapter: (Int) -> String) {
        launch(shelf: shelf, mode: "scroll")
        open(book, chapter: chapter(6))
        wait("the last chapter should open") { chaptersShown().contains(6) }
        app.swipeDown()
        Thread.sleep(forTimeInterval: 1)
        app.swipeDown()
        wait("swiping back out of a last chapter shorter than the screen should reach the one before") {
            chaptersShown().first ?? 6 < 6
        }

        launch(shelf: shelf, mode: "scroll")
        open(book, chapter: chapter(6))
        wait("the last chapter should open") { chaptersShown().contains(6) }
        tap(atHeight: 0.85)
        Thread.sleep(forTimeInterval: 1)
        XCTAssertTrue(chaptersShown().contains(6), "there is nothing after the last chapter to turn to")
        tap(atHeight: 0.15)
        Thread.sleep(forTimeInterval: 1.5)
        tap(atHeight: 0.15)
        wait("and tapping back should reach the one before") { chaptersShown().first ?? 6 < 6 }
    }

    func test_regression_fb20261228a_aNovelsShortFirstChapterCanBeScrolledOutOf() {
        scrollOutOfTheFirst(shelf: "novel", book: "短札") { "第\($0)則　短札" }
    }

    func test_regression_fb20261228a_aNovelsShortLastChapterCanBeScrolledOutOf() {
        scrollOutOfTheLast(shelf: "novel", book: "短札") { "第\($0)則　短札" }
    }

    func test_regression_fb20261228a_aFeedsShortFirstArticleCanBeScrolledOutOf() {
        scrollOutOfTheFirst(shelf: "feed", book: "短訊") { "第\($0)則　短訊" }
    }

    func test_regression_fb20261228a_aFeedsShortLastArticleCanBeScrolledOutOf() {
        scrollOutOfTheLast(shelf: "feed", book: "短訊") { "第\($0)則　短訊" }
    }

    private func turnOutOfBothEnds(shelf: String, book: String, chapter: (Int) -> String) {
        launch(shelf: shelf, mode: "paginated")
        open(book, chapter: chapter(1))
        expectPage(of: chapter(1), "the first chapter should open")
        app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        expectPage(of: chapter(2), "a tap should turn past a first chapter of one page")
        app.swipeLeft()
        expectPage(of: chapter(3), "and so should a swipe")

        launch(shelf: shelf, mode: "paginated")
        open(book, chapter: chapter(6))
        expectPage(of: chapter(6), "the last chapter should open")
        app.swipeRight()
        expectPage(of: chapter(5), "a swipe should turn back out of a last chapter of one page")
        app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.5)).tap()
        expectPage(of: chapter(4), "and so should a tap")
    }

    func test_regression_fb20261228a_aNovelsOnePageChaptersCanBeTurnedOutOf() {
        turnOutOfBothEnds(shelf: "novel", book: "短札") { "第\($0)則　短札" }
    }

    func test_regression_fb20261228a_aFeedsOnePageArticlesCanBeTurnedOutOf() {
        turnOutOfBothEnds(shelf: "feed", book: "短訊") { "第\($0)則　短訊" }
    }

    /// One page to a chapter, so a second page on the screen is a second chapter.
    private func pages() -> [CGFloat] { onScreen("comic.page").map(\.y) }

    func test_regression_fb20261228a_aComicsOnePageFirstChapterCanBeScrolledOutOf() {
        launch(shelf: "comic", mode: "scroll")
        open("一頁漫畫", chapter: "第 1 話")
        wait("the chapter after a first one shorter than the screen should follow it") { pages().count > 1 }
        let opened = pages()
        tap(atHeight: 0.85)
        wait("a tap should turn past the first chapter") { pages().first ?? 0 != opened.first ?? 0 }

        launch(shelf: "comic", mode: "scroll")
        open("一頁漫畫", chapter: "第 1 話")
        wait("the chapter after a first one shorter than the screen should follow it") { pages().count > 1 }
        app.swipeUp()
        wait("a swipe should go past the first chapter") { pages().first ?? 0 != opened.first ?? 0 }
    }

    func test_regression_fb20261228a_aComicsOnePageLastChapterCanBeScrolledOutOf() {
        launch(shelf: "comic", mode: "scroll")
        open("一頁漫畫", chapter: "第 6 話")
        wait("the last chapter should open") { pages().count == 1 }
        app.swipeDown()
        Thread.sleep(forTimeInterval: 1)
        app.swipeDown()
        wait("swiping back out of a last chapter shorter than the screen should reach the one before") {
            pages().count > 1
        }
    }
}
