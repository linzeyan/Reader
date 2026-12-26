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

    private func pages(
        autoTurn: PageInterval?, onAutoScrollEnded: @escaping () -> Void = {}
    ) -> ComicScrollingPages {
        let nowhere = URL(fileURLWithPath: "/nonexistent")
        return ComicScrollingPages(
            chapters: [ComicReaderModel.LoadedChapter(
                chapter: Chapter(
                    id: "book|c1", bookId: "book", siteChapterId: "c1", index: 1,
                    title: "第 1 話", url: "https://alpha/1", addedAt: nil, downloadedAt: nil
                ),
                imageURLs: (0..<8).map { nowhere.appendingPathComponent("\($0).jpg") },
                chapterPage: nowhere, keepPage: nil, cachedPage: nil, missingPages: []
            )],
            target: nil, footer: .none, fetcher: ImageFetcher(),
            autoScroll: nil, autoTurn: autoTurn,
            onPlaceChange: { _ in }, onNeedsNext: {}, onNeedsPrevious: {}, onTouch: { _ in },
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
}
