import XCTest

/// The catalog row's gestures and the heading they lead to: a swipe right copies the
/// chapter's address, a swipe left deletes its download, a long press previews it without
/// moving the reading position, and the chapter heading in the reader can be picked out and
/// copied but not marked. A novel, a comic and a subscription all have the same gestures.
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

    /// Onto one of the three shelves, with the subscription the plain demo library has not got.
    private func relaunch(onto shelf: String) {
        app.terminate()
        app.launchArguments += ["-NovelReaderDemoFeed", "-library.defaultMediaMode", shelf]
        app.launch()
        app.openLibraryTab()
        let mode = app.buttons["library.mode.\(shelf)"]
        XCTAssertTrue(mode.waitForExistence(timeout: 10), "the shelf should offer a mode switch")
        mode.tap()
    }

    private func row(beginning title: String) -> XCUIElement {
        let row = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5), "\(title) should be listed: \(app.debugDescription)")
        return row
    }

    private func openBook(named name: String = "星河渡口") {
        let row = app.descendants(matching: .any).matching(identifier: "library.book")
            .containing(.staticText, identifier: name).firstMatch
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
            search.typeText("舊碼頭\n")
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

    /// fb20261224a: 「預覽我看漫畫好像沒做」. The row of a comic's chapter was left without a
    /// long press because there was no text to show, so on that shelf the only way to see
    /// which chapter this is was to open it and lose the place being read.
    func test_regression_fb20261224a_aLongPressPreviewsAComicChapter() {
        relaunch(onto: "comic")
        openBook(named: "霜降之城")
        let before = lastRead.label
        let chapter = row(beginning: "第 3 話")
        chapter.press(forDuration: 1.0)

        let preview = app.descendants(matching: .any).matching(identifier: "chapter.preview").firstMatch
        XCTAssertTrue(preview.waitForExistence(timeout: 5), "a long press should bring up the preview")
        let first = preview.descendants(matching: .any).matching(identifier: "comic.page").firstMatch
        XCTAssertTrue(first.waitForExistence(timeout: 5), "the preview should show the chapter's pages")

        let last = preview.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier == 'comic.page' AND label == 'Page 6'")).firstMatch
        for _ in 0..<20 where !last.exists { preview.swipeUp() }
        XCTAssertTrue(last.exists, "and scroll to the chapter's last page")

        dismissPreview(showing: preview)
        XCTAssertEqual(lastRead.label, before, "previewing must not move the reading position")
    }

    /// An article is its pictures as much as its words: 一張舊照片 is a picture and nothing
    /// else, and previewed as text it said there was nothing in it.
    func testALongPressOnAnArticleShowsItsPictures() {
        relaunch(onto: "feed")
        openBook(named: "渡口札記")
        row(beginning: "一張舊照片").press(forDuration: 1.0)

        let picture = app.descendants(matching: .any)
            .matching(identifier: "chapter.preview.picture").firstMatch
        XCTAssertTrue(picture.waitForExistence(timeout: 5), "the preview should show the article's picture")
        XCTAssertGreaterThan(picture.frame.height, 200, "at a size worth looking at")
    }

    private var deleteDownload: XCUIElement { app.buttons["chapter.deleteDownload"] }

    /// Waits for `text` anywhere on screen — the book page's count of what is on the device.
    private func expect(_ text: String, _ message: String) {
        let shown = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
        XCTAssertTrue(shown.waitForExistence(timeout: 5), "\(message): \(app.debugDescription)")
    }

    /// Short of the full swipe, which would delete before the button could be looked at.
    private func openTrailingActions(of row: XCUIElement) {
        let start = row.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.5))
        start.press(
            forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: -110, dy: 0)),
            withVelocity: .slow, thenHoldForDuration: 0.1
        )
    }

    func testASwipeLeftDeletesOneNovelChaptersDownload() {
        openBook()
        expect("12 of 128", "the demo novel has twelve chapters on the device")
        let chapter = chapterRow()
        openTrailingActions(of: chapter)
        XCTAssertTrue(deleteDownload.waitForExistence(timeout: 3), "a downloaded chapter offers its delete")
        deleteDownload.tap()
        expect("11 of 128", "one chapter's download should be gone, and only one")
        XCTAssertTrue(chapter.exists, "the chapter itself stays in the catalog")

        openTrailingActions(of: chapter)
        XCTAssertFalse(deleteDownload.waitForExistence(timeout: 1), "nothing is left to delete")
    }

    func testASwipeLeftDeletesOneComicChaptersDownload() {
        relaunch(onto: "comic")
        openBook(named: "霜降之城")
        let chapter = row(beginning: "第 3 話")
        openTrailingActions(of: chapter)
        XCTAssertTrue(deleteDownload.waitForExistence(timeout: 3), "a downloaded chapter offers its delete")
        deleteDownload.tap()
        XCTAssertTrue(deleteDownload.waitForNonExistence(timeout: 5))
        XCTAssertTrue(chapter.exists, "the chapter itself stays in the catalog")
        openTrailingActions(of: chapter)
        XCTAssertFalse(deleteDownload.waitForExistence(timeout: 1), "nothing is left to delete")
    }

    /// A feed does not send an article's text twice, so a swipe all the way across opens the
    /// button and deletes nothing.
    func testASwipeLeftOnAnArticleTakesATapToDeleteIt() {
        relaunch(onto: "feed")
        openBook(named: "渡口札記")
        expect("3 of 3", "the demo subscription has three articles on the device")
        let article = row(beginning: "修船的人")
        let from = article.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5))
        from.press(
            forDuration: 0.05, thenDragTo: article.coordinate(withNormalizedOffset: CGVector(dx: 0.02, dy: 0.5))
        )
        XCTAssertTrue(deleteDownload.waitForExistence(timeout: 3), "a full swipe should only open the button")
        expect("3 of 3", "and delete nothing")
        deleteDownload.tap()
        expect("2 of 3", "the tap deletes that article")
        XCTAssertTrue(article.exists, "the article itself stays in the list")
    }

    private func openCatalog(from reader: String, button: String) {
        lastRead.tap()
        XCTAssertTrue(
            app.descendants(matching: .any).matching(identifier: reader).firstMatch
                .waitForExistence(timeout: 20)
        )
        Thread.sleep(forTimeInterval: 2)
        app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let catalog = app.descendants(matching: .any).matching(identifier: button).firstMatch
        XCTAssertTrue(catalog.waitForExistence(timeout: 5), "the control bar should be up")
        catalog.tap()
    }

    func testTheComicReadersCatalogPreviewsAndDeletes() {
        relaunch(onto: "comic")
        openBook(named: "霜降之城")
        openCatalog(from: "comic.page", button: "comic.catalog")

        let chapter = row(beginning: "第 3 話")
        chapter.press(forDuration: 1.0)
        let preview = app.descendants(matching: .any).matching(identifier: "chapter.preview").firstMatch
        XCTAssertTrue(preview.waitForExistence(timeout: 5), "a long press should bring up the preview")
        XCTAssertTrue(
            preview.descendants(matching: .any).matching(identifier: "comic.page").firstMatch
                .waitForExistence(timeout: 5)
        )
        dismissPreview(showing: preview)

        openTrailingActions(of: chapter)
        XCTAssertTrue(deleteDownload.waitForExistence(timeout: 3), "a downloaded chapter offers its delete")
        deleteDownload.tap()
        XCTAssertTrue(deleteDownload.waitForNonExistence(timeout: 5))
        openTrailingActions(of: chapter)
        XCTAssertFalse(deleteDownload.waitForExistence(timeout: 1), "nothing is left to delete")
        app.buttons["Done"].firstMatch.tap()
        XCTAssertTrue(chapter.waitForNonExistence(timeout: 5), "Done should close the catalog")
    }

    func testTheTextReadersCatalogDeletes() {
        openBook()
        openCatalog(from: "reader.text", button: "reader.catalog")
        let chapter = row(beginning: "第6章　落雪之前")
        openTrailingActions(of: chapter)
        XCTAssertTrue(deleteDownload.waitForExistence(timeout: 3), "a downloaded chapter offers its delete")
        deleteDownload.tap()
        XCTAssertTrue(deleteDownload.waitForNonExistence(timeout: 5))
        openTrailingActions(of: chapter)
        XCTAssertFalse(deleteDownload.waitForExistence(timeout: 1), "nothing is left to delete")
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
