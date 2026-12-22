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
        // English for the edit menu's Paste and the context menu's labels.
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
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.03, dy: 0.5)).tap()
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
        XCTAssertTrue(app.buttons["Read"].exists, "the preview's menu should offer to open the chapter")
        XCTAssertTrue(app.buttons["Copy Link"].exists)

        // Dismissed by a tap outside it, the way a context menu is put away.
        dismissPreview(showing: text)
        XCTAssertTrue(lastRead.waitForExistence(timeout: 5))
        XCTAssertEqual(lastRead.label, before, "previewing must not move the reading position")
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

    func testTheChapterHeadingCanBeCopiedButNotMarked() {
        openBook()
        let chapter = chapterRow()
        chapter.press(forDuration: 1.0)
        let read = app.buttons["Read"]
        XCTAssertTrue(read.waitForExistence(timeout: 5))
        read.tap()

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
