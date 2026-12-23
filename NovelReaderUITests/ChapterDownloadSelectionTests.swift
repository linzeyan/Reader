import XCTest

/// The download-management screen's range selection: tick one chapter, long-press
/// another, and everything between them is ticked too.
///
/// Driven through the demo seed, whose chapter titles are deterministic — 第1章 is
/// always 夜渡 — so the walk can name the rows it touches instead of counting
/// cells past the header sections.
///
/// The single-tap assertion is not a warm-up: the long-press gesture is attached
/// to the same rows the list's edit-mode selection owns, and the known failure
/// mode of that combination is the added recognizer delaying or stealing the tap.
/// If ticking one row ever stops working, this is the test that must say so.
final class ChapterDownloadSelectionTests: XCTestCase {
    @MainActor
    func testLongPressSelectsTheRangeFromTheLastTick() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-NovelReaderDemoSeed"]
        app.launch()

        app.openLibraryTab()
        let book = app.staticTexts["山海拾遺"].firstMatch
        XCTAssertTrue(book.waitForExistence(timeout: 10), "the demo library should list the seeded book")
        book.tap()

        let downloads = app.descendants(matching: .any)["book.downloads"].firstMatch
        XCTAssertTrue(downloads.waitForExistence(timeout: 10), "the book screen should offer download management")
        app.reveal(downloads)
        downloads.tap()

        let first = app.staticTexts["第1章　夜渡"].firstMatch
        XCTAssertTrue(first.waitForExistence(timeout: 5), "the chapter list should show the demo catalog")
        first.tap()

        let count = app.staticTexts["downloads.selectedCount"].firstMatch
        XCTAssertTrue(
            count.waitForExistence(timeout: 3),
            "a tap must tick the row and bring up the selection bar"
        )
        XCTAssertTrue(count.label.contains("1"), "one tap, one ticked chapter; got: \(count.label)")

        app.staticTexts["第5章　無名的燈"].firstMatch.press(forDuration: 0.9)
        XCTAssertTrue(
            waitForLabel(of: count, containing: "5"),
            "long-pressing chapter five must tick chapters one through five; got: \(count.label)"
        )
    }

    /// The same gesture clears an arc: untick one chapter, long-press another, and
    /// everything between them is unticked.
    @MainActor
    func testLongPressAfterAnUntickUnticksTheRange() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-NovelReaderDemoSeed"]
        app.launch()

        app.openLibraryTab()
        let book = app.staticTexts["山海拾遺"].firstMatch
        XCTAssertTrue(book.waitForExistence(timeout: 10), "the demo library should list the seeded book")
        book.tap()
        let downloads = app.descendants(matching: .any)["book.downloads"].firstMatch
        XCTAssertTrue(downloads.waitForExistence(timeout: 10))
        app.reveal(downloads)
        downloads.tap()

        XCTAssertTrue(app.staticTexts["第1章　夜渡"].firstMatch.waitForExistence(timeout: 5))
        app.buttons["downloads.selectAll"].tap()
        let count = app.staticTexts["downloads.selectedCount"].firstMatch
        XCTAssertTrue(count.waitForExistence(timeout: 3))
        let total = try XCTUnwrap(Int(count.label.filter(\.isNumber)), "got: \(count.label)")

        app.staticTexts["第5章　無名的燈"].firstMatch.tap()
        XCTAssertTrue(waitForLabel(of: count, containing: "\(total - 1)"), "a tap unticks one; got: \(count.label)")

        app.staticTexts["第1章　夜渡"].firstMatch.press(forDuration: 0.9)
        XCTAssertTrue(
            waitForLabel(of: count, containing: "\(total - 5)"),
            "long-pressing chapter one after unticking five must untick one through five; got: \(count.label)"
        )
    }

    /// fb20261223a: 「向上滑動取消選取 過了十章左右就失效無法繼續取消」. Dragging up the ticks
    /// stopped unticking once the list scrolled under the finger, while the list went on
    /// scrolling: the reader lets go believing the whole arc is clear, and the next delete or
    /// download takes chapters they thought they had left out.
    @MainActor
    func test_regression_fb20261223a_draggingUpTheTicksReachesEveryRowItScrollsPast() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-NovelReaderDemoSeed"]
        app.launch()

        app.openLibraryTab()
        let book = app.staticTexts["山海拾遺"].firstMatch
        XCTAssertTrue(book.waitForExistence(timeout: 10), "the demo library should list the seeded book")
        book.tap()
        let downloads = app.descendants(matching: .any)["book.downloads"].firstMatch
        XCTAssertTrue(downloads.waitForExistence(timeout: 10))
        app.reveal(downloads)
        downloads.tap()

        XCTAssertTrue(app.staticTexts["第1章　夜渡"].firstMatch.waitForExistence(timeout: 5))
        app.buttons["downloads.selectAll"].tap()
        let count = app.staticTexts["downloads.selectedCount"].firstMatch
        XCTAssertTrue(count.waitForExistence(timeout: 3))
        let total = try XCTUnwrap(Int(count.label.filter(\.isNumber)), "got: \(count.label)")

        for _ in 0..<3 { app.swipeUp() }
        Thread.sleep(forTimeInterval: 1.5)
        let window = app.windows.firstMatch
        let middle = window.frame.midY
        let titles = app.staticTexts.matching(NSPredicate(format: "label MATCHES %@", "第[0-9]+章.*"))
            .allElementsBoundByIndex
            .map { (label: $0.label, frame: $0.frame) }
        let start = try XCTUnwrap(
            titles.min { abs($0.frame.midY - middle) < abs($1.frame.midY - middle) },
            "chapters should be on screen after scrolling"
        )
        let chapter = try XCTUnwrap(Int(start.label.prefix { $0 != "章" }.filter(\.isNumber)))
        XCTAssertGreaterThan(chapter, 25, "far enough down that the drag has to scroll: \(start.label)")

        let origin = window.coordinate(withNormalizedOffset: .zero)
        let ticks: CGFloat = 40
        let top = app.navigationBars.firstMatch.frame.maxY + 12
        origin.withOffset(CGVector(dx: ticks, dy: start.frame.midY)).press(
            forDuration: 0.05,
            thenDragTo: origin.withOffset(CGVector(dx: ticks, dy: top)),
            withVelocity: 300,
            thenHoldForDuration: 8
        )

        XCTAssertTrue(
            waitForLabel(of: count, containing: "\(total - chapter)"),
            "dragging from chapter \(chapter) up to the first one must untick all \(chapter) of them, "
                + "leaving \(total - chapter) of \(total); got: \(count.label)"
        )
    }

    /// The drag along the ticks takes touches that used to be the list's alone, so a tap on a
    /// tick has to go on meaning that one row, and a drag no more than the rows it crossed.
    @MainActor
    func testTheTicksStillTakeATapAndAShortDrag() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-NovelReaderDemoSeed"]
        app.launch()

        app.openLibraryTab()
        let book = app.staticTexts["山海拾遺"].firstMatch
        XCTAssertTrue(book.waitForExistence(timeout: 10), "the demo library should list the seeded book")
        book.tap()
        let downloads = app.descendants(matching: .any)["book.downloads"].firstMatch
        XCTAssertTrue(downloads.waitForExistence(timeout: 10))
        app.reveal(downloads)
        downloads.tap()

        let first = app.staticTexts["第1章　夜渡"].firstMatch
        XCTAssertTrue(first.waitForExistence(timeout: 5))
        let origin = app.windows.firstMatch.coordinate(withNormalizedOffset: .zero)
        func tick(_ row: XCUIElement) -> XCUICoordinate {
            origin.withOffset(CGVector(dx: first.frame.minX - 24, dy: row.frame.midY))
        }
        tick(first).tap()
        let count = app.staticTexts["downloads.selectedCount"].firstMatch
        XCTAssertTrue(count.waitForExistence(timeout: 3), "a tap on a tick must tick its row")
        XCTAssertTrue(waitForLabel(of: count, containing: "1"), "got: \(count.label)")
        tick(first).tap()
        XCTAssertTrue(count.waitForNonExistence(timeout: 3), "and a second tap must untick it")

        tick(first).press(
            forDuration: 0.05, thenDragTo: tick(app.staticTexts["第4章　第三封信"].firstMatch),
            withVelocity: 200, thenHoldForDuration: 0.5
        )
        XCTAssertTrue(
            waitForLabel(of: count, containing: "4"),
            "dragging down from chapter one to chapter four must tick those four; got: \(count.label)"
        )
    }

    /// Polls for a label change. The selection count updates in place — there is no
    /// appearance or disappearance for `waitForExistence` to watch.
    private func waitForLabel(
        of element: XCUIElement, containing text: String, timeout: TimeInterval = 3
    ) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if element.label.contains(text) { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        return element.label.contains(text)
    }
}
