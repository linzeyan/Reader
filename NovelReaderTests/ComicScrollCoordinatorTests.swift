import UIKit
import XCTest
@testable import NovelReader

/// A comic whose pages turn themselves. The clock is the text reader's and its arithmetic is
/// asserted in `AutoScrollTests`; what is asserted here is that it was wired to this scroll
/// view, whose window is a different one and whose foot is found another way.
@MainActor
final class ComicScrollCoordinatorTests: XCTestCase {
    private var host: UIWindow!
    private var view: ComicScrollView!
    private var coordinator: ComicScrollCoordinator!

    /// What a tap on the next-page zone moves by in a window this tall.
    private let turn: CGFloat = 700 - 64

    override func setUp() async throws {
        let frame = CGRect(x: 0, y: 0, width: 390, height: 700)
        host = UIWindow(frame: frame)
        view = ComicScrollView(frame: frame)
        coordinator = ComicScrollCoordinator(trace: nil)
        view.coordinator = coordinator
        coordinator.view = view
        host.addSubview(view)
        host.isHidden = false
    }

    override func tearDown() async throws {
        host.isHidden = true
        host = nil
        view = nil
        coordinator = nil
    }

    /// One chapter per count, the last of them chapter 1.
    private func pages(
        _ counts: Int..., autoTurn: PageInterval? = nil, onNeedsNext: @escaping () -> Void = {},
        onAutoScrollEnded: @escaping () -> Void = {}
    ) -> ComicScrollingPages {
        let counts = counts.isEmpty ? [8] : counts
        let nowhere = URL(fileURLWithPath: "/nonexistent")
        return ComicScrollingPages(
            chapters: counts.enumerated().map { offset, count in
                let index = offset + 2 - counts.count
                return ComicReaderModel.LoadedChapter(
                    chapter: Chapter(
                        id: "book|c\(index)", bookId: "book", siteChapterId: "c\(index)", index: index,
                        title: "第 \(index) 話", url: "https://alpha/\(index)", addedAt: nil, downloadedAt: nil
                    ),
                    imageURLs: (0..<count).map { nowhere.appendingPathComponent("\($0).jpg") },
                    chapterPage: nowhere, keepPage: nil, cachedPage: nil, missingPages: []
                )
            },
            target: nil, footer: .none, fetcher: ImageFetcher(),
            autoScroll: nil, autoTurn: autoTurn,
            onPlaceChange: { _ in }, onNeedsNext: onNeedsNext, onNeedsPrevious: {}, onTouch: { _ in },
            onTap: { _ in true }, onTargetReached: {}, onAutoScrollEnded: onAutoScrollEnded,
            trace: nil
        )
    }

    /// Nothing moves until the page's time is up, then one tap's worth goes at once, and
    /// switched off it stays where it landed.
    func testAComicToldToTurnItselfHoldsThePageThenTurnsItWhole() async throws {
        coordinator.update(with: pages(autoTurn: PageInterval(seconds: 1)))
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(view.readingOffset, 0, "the page still has time left")

        try await Task.sleep(for: .milliseconds(1_000))
        XCTAssertEqual(view.readingOffset, turn, accuracy: 1)

        coordinator.update(with: pages(autoTurn: nil))
        try await Task.sleep(for: .milliseconds(1_200))
        XCTAssertEqual(view.readingOffset, turn, accuracy: 1, "switched off, it has to stay put")
    }

    func testAFingerOnTheGlassHoldsThePage() async throws {
        coordinator.update(with: pages(autoTurn: PageInterval(seconds: 0.5)))
        coordinator.handleTouch(down: true)
        try await Task.sleep(for: .milliseconds(1_200))
        XCTAssertEqual(view.readingOffset, 0, "nothing turns under a finger")

        coordinator.handleTouch(down: false)
        try await Task.sleep(for: .milliseconds(950))
        XCTAssertEqual(view.readingOffset, turn, accuracy: 1, "and letting go carries on")
    }

    /// A page the reader tapped to is one they have not read, so it gets its whole time
    /// rather than what was left of the last one's.
    func testATapStartsThePagesTimeOver() async throws {
        coordinator.update(with: pages(autoTurn: PageInterval(seconds: 1.5)))
        try await Task.sleep(for: .milliseconds(1_000))
        coordinator.handleTap(at: CGPoint(x: 195, y: 690))
        try await Task.sleep(for: .milliseconds(1_000))
        XCTAssertEqual(view.readingOffset, turn, accuracy: 1, "the tap's turn and no other")
    }

    /// The end of the book has to switch the control off, or it goes on saying the pages are
    /// turning over a comic that has finished.
    func testTheFootOfTheBookSwitchesItOff() async throws {
        var ended = 0
        coordinator.update(with: pages(autoTurn: nil))
        view.setReadingOffset(.greatestFiniteMagnitude, animated: false)
        XCTAssertFalse(view.hasMoreBelow)
        coordinator.update(with: pages(autoTurn: PageInterval(seconds: 0.1), onAutoScrollEnded: { ended += 1 }))
        try await Task.sleep(for: .milliseconds(6_800))
        XCTAssertEqual(ended, 1)
    }

    /// 「章節過短 不滿一頁 就無法點擊 滑動翻頁」, in a comic: a chapter of one page, and one of
    /// strips that looked long until they arrived.
    func test_regression_fb20261228a_aChapterShorterThanTheScreenAsksForTheNextUntouched() throws {
        var wantedMore = 0
        coordinator.update(with: pages(1, onNeedsNext: { wantedMore += 1 }))
        XCTAssertLessThan(view.contentSize.height, view.visibleHeight, "nothing to scroll")
        XCTAssertGreaterThan(wantedMore, 0, "nothing else will ever ask for the next chapter")
        XCTAssertTrue(view.alwaysBounceVertical, "and a pull has to move something")
    }

    func test_regression_fb20261228a_pagesThatArriveShorterThanTheScreenAskForTheNext() throws {
        var wantedMore = 0
        coordinator.update(with: pages(4, onNeedsNext: { wantedMore += 1 }))
        XCTAssertEqual(wantedMore, 0, "by the estimate there are three screens to read")

        let store = try XCTUnwrap(coordinator.placed.first).store
        for page in 0..<4 { store.onSize?(page, CGSize(width: 900, height: 200)) }
        XCTAssertLessThan(view.contentSize.height, view.visibleHeight, "nothing to scroll")
        XCTAssertGreaterThan(wantedMore, 0)
    }

    func test_regression_fb20261228a_goingOnFromAShortLastChapterDoesNotGoBack() async throws {
        // Pages that end between two pixels, as most pictures' do.
        view.frame.size.width = 390.1
        coordinator.update(with: pages(1))
        coordinator.update(with: pages(3, 1))
        let before = view.readingOffset
        XCTAssertGreaterThan(before, 0, "the chapter before went in above")
        XCTAssertEqual(coordinator.currentPlace()?.chapterIndex, 1, "and is not the one being read")

        coordinator.turnPage(.next)
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(view.readingOffset, before)
    }

    /// The next chapter arrives while a page is being read or turned, and the oldest one goes
    /// at the same moment. The reader was put at the top of the page they were in: a glide
    /// jumped back, and a turn stopped where it had got to, once in every chapter.
    func test_regression_fb20261230d_lettingAChapterGoLeavesThePageWhereItIs() async throws {
        coordinator.update(with: pages(5, 5, 5, 5))
        let gone = try XCTUnwrap(coordinator.placed.first).height + ComicScrollCoordinator.chapterGap
        let before = coordinator.placed[2].top + 1_000
        view.setReadingOffset(before, animated: false)

        coordinator.update(with: pages(5, 5, 5))
        XCTAssertEqual(coordinator.placed.count, 3)
        XCTAssertEqual(view.readingOffset, before - gone, accuracy: 1, "the page may not move")
        XCTAssertFalse(view.isMovingUp, "and nobody turned back, so nothing is wanted from above")
    }

    func test_regression_fb20261230d_aTurnGoesTheWholeWayWhenAChapterIsLetGoUnderIt() async throws {
        coordinator.update(with: pages(5, 5, 5, 5))
        let gone = try XCTUnwrap(coordinator.placed.first).height + ComicScrollCoordinator.chapterGap
        let before = coordinator.placed[2].top + 1_000
        view.setReadingOffset(before, animated: false)

        coordinator.turnPage(.next)
        try await Task.sleep(for: .milliseconds(100))
        coordinator.update(with: pages(5, 5, 5))
        try await Task.sleep(for: .milliseconds(900))
        XCTAssertEqual(view.readingOffset, before + turn - gone, accuracy: 1)
    }

    /// Tapped again while the page was still sliding, the reader got the rest of that slide
    /// and not the page: the next one was counted from wherever the last had got to.
    func test_regression_fb20261230g_pagesAskedForWhileOneSlidesAreAllTurned() async throws {
        coordinator.update(with: pages(8, 8))
        for _ in 0..<5 {
            coordinator.turnPage(.next)
            try await Task.sleep(for: .milliseconds(100))
        }
        try await Task.sleep(for: .milliseconds(900))
        XCTAssertEqual(view.readingOffset, turn * 5, accuracy: 1, "five taps are five pages")

        coordinator.turnPage(.next)
        try await Task.sleep(for: .milliseconds(100))
        coordinator.turnPage(.previous)
        try await Task.sleep(for: .milliseconds(900))
        XCTAssertEqual(view.readingOffset, turn * 5, accuracy: 1, "on and back is where it was")
    }

    func test_regression_fb20261230g_aChapterLetGoBetweenTapsCostsNoPage() async throws {
        coordinator.update(with: pages(5, 5, 5, 5))
        let gone = try XCTUnwrap(coordinator.placed.first).height + ComicScrollCoordinator.chapterGap
        let before = coordinator.placed[2].top + 100
        view.setReadingOffset(before, animated: false)

        coordinator.turnPage(.next)
        try await Task.sleep(for: .milliseconds(60))
        coordinator.update(with: pages(5, 5, 5))
        try await Task.sleep(for: .milliseconds(60))
        coordinator.turnPage(.next)
        try await Task.sleep(for: .milliseconds(900))
        XCTAssertEqual(view.readingOffset, before - gone + turn * 2, accuracy: 1)
    }

    /// UIKit ends a scroll in the air the moment a finger touches down, before the finger has
    /// said what it wants. Only a drag means that the page should stop.
    func testATouchLetsThePageGoOnAndADragStopsIt() async throws {
        coordinator.update(with: pages(8, 8))
        coordinator.turnPage(.next)
        try await Task.sleep(for: .milliseconds(60))
        touchDown()
        try await Task.sleep(for: .milliseconds(900))
        XCTAssertEqual(view.readingOffset, turn, accuracy: 1)

        coordinator.turnPage(.next)
        try await Task.sleep(for: .milliseconds(60))
        touchDown()
        try await Task.sleep(for: .milliseconds(60))
        view.scrollViewWillBeginDragging(view)
        let stopped = view.readingOffset
        XCTAssertLessThan(stopped, turn * 2)
        try await Task.sleep(for: .milliseconds(900))
        XCTAssertEqual(view.readingOffset, stopped, accuracy: 1)
        view.scrollViewDidEndDragging(view, willDecelerate: false)
        coordinator.turnPage(.next)
        try await Task.sleep(for: .milliseconds(900))
        XCTAssertEqual(view.readingOffset, stopped + turn, accuracy: 1)
    }

    private func touchDown() {
        view.setContentOffset(CGPoint(x: 0, y: view.contentOffset.y + 1), animated: false)
    }

    /// Magnifying takes the page wherever it has got to, and that is where the next turn starts.
    func testAPageMagnifiedOnItsWayIsNoLongerOnItsWay() async throws {
        coordinator.update(with: pages(8))
        coordinator.turnPage(.next)
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertNotEqual(view.standing, view.readingOffset, "the page is on its way")
        view.scrollViewWillBeginZooming(view, with: nil)
        let stopped = view.readingOffset
        try await Task.sleep(for: .milliseconds(900))
        XCTAssertEqual(view.readingOffset, stopped, accuracy: 1)
        XCTAssertEqual(view.standing, view.readingOffset)
    }
}
