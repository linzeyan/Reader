import XCTest

/// The catalog row's gestures and the heading they lead to: a swipe right copies the
/// chapter's address, a long press previews its text without moving the reading position,
/// and the chapter heading in the reader can be picked out and copied but not marked.
///
/// Offline: 星河渡口 in the demo library has its first twelve chapters on the device and
/// is being read further on than chapter 2.
final class ChapterCatalogActionsTests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        app = XCUIApplication()
        // English for the edit menu's Paste.
        app.launchArguments = [
            "-NovelReaderDemoSeed", "-library.home", "library", "-reader.mode", "scroll",
            "-AppleLanguages", "(en)",
        ]
        app.launch()
    }

    private func openBook() {
        let row = app.demoNovelRow()
        XCTAssertTrue(row.waitForExistence(timeout: 20), "the demo library should be seeded")
        row.tap()
        XCTAssertTrue(
            app.descendants(matching: .any).matching(identifier: "book.lastRead").firstMatch
                .waitForExistence(timeout: 20)
        )
    }

    /// Chapter 2 sits near the top of an ascending catalog; the search box, where asked,
    /// is what the copy is pasted back into.
    private func chapterRow(searching: Bool = false) -> XCUIElement {
        if searching {
            let search = app.searchFields.firstMatch
            XCTAssertTrue(search.waitForExistence(timeout: 5))
            search.tap()
            search.typeText("舊碼頭")
        }
        let row = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label BEGINSWITH %@", "第2章　舊碼頭")).firstMatch
        XCTAssertTrue(
            row.waitForExistence(timeout: 5),
            "chapter 2 should be on screen: \(app.debugDescription)"
        )
        return row
    }

    private func dismissPreview(showing text: XCUIElement) {
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2)).tap()
        XCTAssertTrue(text.waitForNonExistence(timeout: 5), "the preview should close")
    }

    private var lastRead: XCUIElement {
        app.descendants(matching: .any).matching(identifier: "book.lastRead").firstMatch
    }

    func testASwipeRightOnAChapterCopiesItsAddress() {
        openBook()
        let chapter = chapterRow(searching: true)
        chapter.swipeRight()
        let copy = app.buttons["chapter.copyLink"]
        if copy.waitForExistence(timeout: 3) { copy.tap() }

        // Pasted back into the catalog's own search box, the nearest field to hand.
        let field = app.searchFields.firstMatch
        field.buttons["Clear text"].tap()
        field.tap()
        let paste = app.menuItems["Paste"]
        XCTAssertTrue(paste.waitForExistence(timeout: 5), "a focused field's first tap should offer Paste")
        paste.tap()
        let pasted = field.value as? String ?? ""
        XCTAssertTrue(
            pasted.hasSuffix("demo.example.com/book/1042/2"),
            "the pasteboard should hold chapter 2's own address, not \(pasted)"
        )
    }

    func testALongPressPreviewsTheChapterWithoutMovingThePosition() {
        openBook()
        let before = lastRead.label
        XCTAssertFalse(before.contains("第2章"), "the walk previews a chapter other than the one being read: \(before)")

        let chapter = chapterRow()
        chapter.press(forDuration: 1.0)

        let text = app.staticTexts.containing(
            NSPredicate(format: "label CONTAINS %@", "渡口的燈亮到很晚")
        ).firstMatch
        XCTAssertTrue(text.waitForExistence(timeout: 5), "the preview should show the chapter's text")

        dismissPreview(showing: text)
        XCTAssertTrue(lastRead.waitForExistence(timeout: 5))
        XCTAssertEqual(lastRead.label, before, "previewing must not move the reading position")
    }

    /// fb20261223b: 「預覽內容要可以滑動看下面的內容直到整章都可以看完 預覽內容時不要顯示
    /// 閱讀以及複製連結的按鈕」. The preview was a fixed card over a menu: it showed the first
    /// screenful and could not be scrolled, so deciding whether a chapter was the right one
    /// meant opening it and losing the place being read.
    func test_regression_fb20261223b_thePreviewScrollsToTheEndOfTheChapterWithNoButtons() {
        app.terminate()
        app.launchArguments += ["-NovelReaderDemoStress", "-reader.stressRepeats", "3"]
        app.launch()
        let book = app.descendants(matching: .any).matching(identifier: "library.book")
            .containing(.staticText, identifier: "長夜行").firstMatch
        XCTAssertTrue(book.waitForExistence(timeout: 30), "the stress book should be on the shelf")
        book.tap()
        let first = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label BEGINSWITH %@", "第3章")).firstMatch
        XCTAssertTrue(
            app.descendants(matching: .any).matching(identifier: "book.lastRead").firstMatch
                .waitForExistence(timeout: 20)
        )
        app.reveal(first)
        first.press(forDuration: 1.0)

        let preview = app.scrollViews["chapter.preview"]
        XCTAssertTrue(preview.waitForExistence(timeout: 5), "a long press should bring up the preview")
        XCTAssertTrue(preview.staticTexts.element(boundBy: 1).waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Read"].exists, "the preview should not offer to open the chapter")
        XCTAssertFalse(app.buttons["Copy Link"].exists, "the preview should not offer to copy the link")

        func lowest() -> (label: String, y: CGFloat) {
            let texts = preview.staticTexts.allElementsBoundByIndex.map { ($0.label, $0.frame.maxY) }
            return texts.max { $0.1 < $1.1 } ?? ("", 0)
        }
        var end = lowest()
        for _ in 0..<40 {
            preview.swipeUp(velocity: .fast)
            let now = lowest()
            if now == end { break }
            end = now
        }
        XCTAssertTrue(
            end.label.hasPrefix("兩個人的影子被燈拉得很長"),
            "scrolled as far as it goes, the last thing shown should be the chapter's last paragraph: \(end.label)"
        )
        XCTAssertLessThanOrEqual(end.y, app.windows.firstMatch.frame.maxY, "and all of it on screen")
    }

    func testALongPressInTheReadersCatalogLeavesThePositionAlone() {
        openBook()
        let before = lastRead.label
        let chapterRead = before.components(separatedBy: ", ").dropFirst().first ?? ""
        XCTAssertFalse(chapterRead.isEmpty, "the pinned row should name a chapter: \(before)")
        lastRead.tap()

        XCTAssertTrue(app.otherElements["reader.text"].waitForExistence(timeout: 20))
        Thread.sleep(forTimeInterval: 2)
        app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let catalog = app.descendants(matching: .any).matching(identifier: "reader.catalog").firstMatch
        XCTAssertTrue(catalog.waitForExistence(timeout: 5), "the control bar should be up")
        catalog.tap()

        let other = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label BEGINSWITH %@", "第6章　落雪之前")).firstMatch
        XCTAssertTrue(other.waitForExistence(timeout: 5), "the catalog opens around the chapter being read")
        other.press(forDuration: 1.0)
        let text = app.staticTexts.containing(
            NSPredicate(format: "label CONTAINS %@", "渡口的燈亮到很晚")
        ).firstMatch
        XCTAssertTrue(text.waitForExistence(timeout: 5), "the preview should show the chapter's text")
        dismissPreview(showing: text)
        XCTAssertTrue(other.waitForExistence(timeout: 5), "previewing must not jump or close the catalog")

        app.buttons["Done"].firstMatch.tap()
        XCTAssertTrue(other.waitForNonExistence(timeout: 5), "Done should close the catalog")
        let back = app.descendants(matching: .any).matching(identifier: "reader.back").firstMatch
        if !back.isHittable {
            app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        }
        XCTAssertTrue(back.waitForExistence(timeout: 5))
        back.tap()
        XCTAssertTrue(lastRead.waitForExistence(timeout: 10))
        XCTAssertTrue(
            lastRead.label.contains(chapterRead),
            "still in \(chapterRead) after previewing another chapter: \(lastRead.label)"
        )
    }

    func testATapInTheReadersCatalogGoesToThatChapter() {
        openBook()
        lastRead.tap()
        XCTAssertTrue(app.otherElements["reader.text"].waitForExistence(timeout: 20))
        Thread.sleep(forTimeInterval: 2)
        app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let catalog = app.descendants(matching: .any).matching(identifier: "reader.catalog").firstMatch
        XCTAssertTrue(catalog.waitForExistence(timeout: 5), "the control bar should be up")
        catalog.tap()

        let other = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label BEGINSWITH %@", "第6章　落雪之前")).firstMatch
        XCTAssertTrue(other.waitForExistence(timeout: 5))
        other.tap()
        XCTAssertTrue(app.buttons["Done"].firstMatch.waitForNonExistence(timeout: 5), "a tap closes the catalog")
        let back = app.descendants(matching: .any).matching(identifier: "reader.back").firstMatch
        if !back.isHittable {
            app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        }
        XCTAssertTrue(back.waitForExistence(timeout: 5))
        back.tap()
        XCTAssertTrue(lastRead.waitForExistence(timeout: 10))
        XCTAssertTrue(lastRead.label.contains("第6章"), "and the reader goes to that chapter: \(lastRead.label)")
    }

    func testTheChapterHeadingCanBeCopiedButNotMarked() {
        openBook()
        chapterRow().tap()

        let reader = app.otherElements["reader.text"]
        XCTAssertTrue(reader.waitForExistence(timeout: 20))
        let heading = reader.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@", "第2章　舊碼頭")).firstMatch
        XCTAssertTrue(heading.waitForExistence(timeout: 10), "the reader should open at chapter 2's heading")
        heading.press(forDuration: 0.8)

        let copy = app.buttons["reader.highlight.copy"]
        XCTAssertTrue(copy.waitForExistence(timeout: 5), "a press on the heading should offer to copy it")
        XCTAssertFalse(
            app.buttons["reader.highlight.action"].exists,
            "the heading has no anchor, so it is not offered as a mark"
        )
        copy.tap()
        XCTAssertFalse(copy.waitForExistence(timeout: 1), "copying should put the bar away")
    }
}
