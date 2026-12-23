import XCTest

/// Every screen a reader spends time on, over the library `EngineStressTests` leaves
/// behind: a thousand books, a novel and a comic of forty chapters and more on disk.
///
/// Opt-in, driven by `docs/scripts/stress-ui.sh`, which injects a main-thread monitor and
/// cuts its log by the marks written here. Asserts only that each screen was reached.
@MainActor
final class StressUITests: XCTestCase {
    private var app: XCUIApplication!
    private var marks: FileHandle?
    private let environment = ProcessInfo.processInfo.environment

    override func setUp() async throws {
        try XCTSkipUnless(environment["STRESS_OUT"] != nil, "Opt-in: run docs/scripts/stress-ui.sh.")
        continueAfterFailure = false
        let path = (environment["STRESS_OUT"] ?? "") + "/marks.tsv"
        if !FileManager.default.fileExists(atPath: path) {
            FileManager.default.createFile(atPath: path, contents: nil)
        }
        marks = FileHandle(forWritingAtPath: path)
        try marks?.seekToEnd()
    }

    func test1Shelf() {
        launch(["-library.home", "library"])
        app.openLibraryTab()
        phase("idle-shelf", settle: 10) {}
        phase("shelf-scroll") {
            for _ in 0..<12 { app.swipeUp(velocity: .fast) }
            for _ in 0..<4 { app.swipeDown(velocity: .fast) }
        }
        let tabs = [AppTab.recent, .library, .search, .settings].map { app.tabButton($0).frame }
        phase("switch-tabs") {
            for _ in 0..<5 { for tab in tabs { tap(tab); usleep(500_000) } }
        }
    }

    func test7ComicShelf() {
        launch(["-library.home", "library", "-library.defaultMediaMode", "comic"])
        app.openLibraryTab()
        phase("comic-shelf-scroll") {
            for _ in 0..<8 { app.swipeUp(velocity: .fast) }
            for _ in 0..<4 { app.swipeDown(velocity: .fast) }
        }
        phase("idle-comic-shelf", settle: 5) {}
    }

    func test2BookScreens() {
        launch(["-library.home", "library"])
        let row = open(recent: "長篇", tap: false)
        phase("open-long-book") { row.tap(); sleep(3) }
        let back = app.buttons["reader.back"]
        if !back.exists { app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap() }
        XCTAssertTrue(back.waitForExistence(timeout: 5))
        back.tap()
        XCTAssertTrue(app.descendants(matching: .any)["book.read"].firstMatch.waitForExistence(timeout: 10))
        phase("catalog-scroll") {
            for _ in 0..<10 { app.swipeUp(velocity: .fast) }
            for _ in 0..<10 { app.swipeDown(velocity: .fast) }
        }
    }

    func test3ScrollReader() {
        launch(["-reader.mode", "scroll", "-reader.pageTurn", "tap"])
        open(recent: "長篇")
        sleep(3)
        phase("scroll-turns") { turnPages(60) }
        phase("scroll-swipes") { for _ in 0..<30 { app.swipeUp(velocity: .fast) } }
        phase("idle-reader", settle: 15) {}
    }

    func test4PaginatedReader() {
        launch(["-reader.mode", "paginated", "-reader.pageTurn", "tap"])
        open(recent: "長篇")
        sleep(3)
        phase("page-turns") {
            for _ in 0..<60 {
                app.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
                usleep(400_000)
            }
        }
        phase("page-swipes") { for _ in 0..<30 { app.swipeLeft(velocity: .fast) } }
        phase("idle-page", settle: 15) {}
    }

    func test5Comic() {
        launch([])
        open(recent: "長篇漫畫")
        sleep(3)
        phase("comic-swipes") { for _ in 0..<60 { app.swipeUp(velocity: .fast) } }
        phase("comic-back") { for _ in 0..<20 { app.swipeDown(velocity: .fast) } }
        phase("idle-comic", settle: 15) {}
    }

    func test8IllustratedArticles() {
        launch(["-reader.mode", "scroll"])
        open(recent: "圖文訂閱")
        sleep(3)
        for round in 1...4 {
            phase("articles-\(round)") { for _ in 0..<25 { app.swipeUp(velocity: .fast) } }
        }
        phase("idle-article", settle: 10) {}
        app.terminate()
        launch(["-reader.mode", "paginated"])
        open(recent: "圖文訂閱")
        sleep(3)
        phase("article-pages") { for _ in 0..<60 { app.swipeLeft(velocity: .fast) } }
    }

    func test6SearchAndStorage() {
        launch([])
        app.openTab(.search)
        let picker = app.segmentedControls["search.mode"]
        XCTAssertTrue(picker.waitForExistence(timeout: 10))
        picker.buttons.element(boundBy: 1).tap()
        let field = app.searchFields.firstMatch
        field.tap()
        phase("text-search", settle: 6) { field.typeText("城門慢慢地走") }
        app.terminate()
        launch([])
        app.openTab(.settings)
        let storage = app.descendants(matching: .any).matching(identifier: "settings.storage").firstMatch
        for _ in 0..<5 where !(storage.exists && storage.isHittable) { app.swipeUp() }
        phase("storage-open", settle: 8) { storage.tap() }
    }

    // MARK: - Driving

    private func launch(_ arguments: [String]) {
        app = XCUIApplication()
        app.launchArguments = arguments + ["-library.recentReadingCount", "10"]
        app.launchEnvironment = [
            "DYLD_INSERT_LIBRARIES": environment["STRESS_DYLIB"] ?? "",
            "STALLMON_OUT": (environment["STRESS_OUT"] ?? "") + "/stallmon.tsv",
            "STALLMON_APP": "NovelReader",
        ]
        mark("launch-\(name.split(separator: " ").last?.dropLast() ?? "")", "begin")
        app.launch()
        sleep(3)
        mark("launch-\(name.split(separator: " ").last?.dropLast() ?? "")", "end")
    }

    @discardableResult
    private func open(recent title: String, tap: Bool = true) -> XCUIElement {
        app.openTab(.recent)
        let row = app.descendants(matching: .any).matching(identifier: "recent.book")
            .containing(.staticText, identifier: title).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 20), "\(title) should be in the reading history")
        if tap { row.tap() }
        return row
    }

    private func turnPages(_ count: Int) {
        for _ in 0..<count {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.85)).tap()
            usleep(500_000)
        }
    }

    private func tap(_ frame: CGRect) {
        app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: frame.midX, dy: frame.midY)).tap()
    }

    private func phase(_ name: String, settle: UInt32 = 2, _ body: () -> Void) {
        mark(name, "begin")
        body()
        sleep(settle)
        mark(name, "end")
    }

    private func mark(_ name: String, _ edge: String) {
        marks?.write(Data("\(Date().timeIntervalSince1970)\t\(name)\t\(edge)\n".utf8))
    }
}
