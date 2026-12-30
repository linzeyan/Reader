import Darwin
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

    func test9DownloadSelection() {
        launch(["-reader.mode", "scroll"])
        openBookScreen(recent: "五千章")
        let downloads = app.descendants(matching: .any)["book.downloads"].firstMatch
        XCTAssertTrue(downloads.waitForExistence(timeout: 10))
        app.reveal(downloads, swipingUp: false)
        phase("downloads-open") { downloads.tap(); sleep(2) }
        let bar = app.navigationBars.firstMatch.frame.maxY
        phase("downloads-scroll") {
            for _ in 0..<15 { app.swipeUp(velocity: .fast) }
        }
        phase("drag-tick-down") { drag(from: 0.5, to: 0.93) }
        phase("drag-tick-fast") { drag(from: 0.5, to: 0.99) }
        let all = app.buttons["downloads.selectAll"]
        phase("select-all") { for _ in 0..<5 { all.tap(); sleep(1) } }
        if app.staticTexts["downloads.selectedCount"].firstMatch.label.filter(\.isNumber).count < 4 { all.tap() }
        phase("drag-untick-up") { drag(from: 0.5, to: (bar + 12) / app.frame.height) }
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.01)).tap()
        sleep(2)
        app.swipeDown(velocity: .fast)
        let field = app.searchFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        phase("downloads-search") { field.typeText("夜雨") }
    }

    func testAPreviews() {
        launch(["-reader.mode", "scroll"])
        for (title, chapter) in [("五千章", "第2399章"), ("圖文訂閱", "圖文 15"), ("長篇漫畫", "第3話")] {
            openBookScreen(recent: title)
            let row = app.descendants(matching: .any)
                .matching(NSPredicate(format: "label BEGINSWITH %@", chapter)).firstMatch
            if !row.exists {
                let field = app.searchFields.firstMatch
                for _ in 0..<6 where !(field.exists && field.isHittable) { app.swipeDown() }
                if field.exists { field.tap(); field.typeText(chapter + "\n") }
            }
            XCTAssertTrue(row.waitForExistence(timeout: 10), "\(chapter) should be listed")
            let preview = app.descendants(matching: .any)["chapter.preview"].firstMatch
            for round in 1...3 {
                phase("preview-\(title)-open-\(round)") {
                    row.press(forDuration: 0.8)
                    XCTAssertTrue(preview.waitForExistence(timeout: 10))
                }
                phase("preview-\(title)-scroll-\(round)") {
                    for _ in 0..<8 { app.swipeUp(velocity: .fast) }
                }
                app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2)).tap()
                XCTAssertTrue(preview.waitForNonExistence(timeout: 10))
            }
            phase("preview-\(title)-closed", settle: 6) {}
            app.terminate()
            launch(["-reader.mode", "scroll"])
        }
    }

    func testBReaderCatalog() {
        launch(["-reader.mode", "scroll"])
        for (title, button) in [("五千章", "reader.catalog"), ("長篇漫畫", "comic.catalog")] {
            open(recent: title)
            sleep(3)
            let catalog = app.descendants(matching: .any)[button].firstMatch
            phase("reader-catalog-\(title)") {
                for _ in 0..<5 {
                    if !catalog.exists { app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap() }
                    XCTAssertTrue(catalog.waitForExistence(timeout: 5))
                    catalog.tap()
                    sleep(2)
                    for _ in 0..<3 { app.swipeUp(velocity: .fast) }
                    app.navigationBars.buttons.element(boundBy: 0).tap()
                    sleep(1)
                }
            }
            if title == "五千章" {
                if !catalog.exists { app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap() }
                catalog.tap()
                sleep(2)
                phase("delete-one-download") {
                    for chapter in 2_501...2_504 {
                        let row = app.descendants(matching: .any)
                            .matching(NSPredicate(format: "label BEGINSWITH %@", "第\(chapter)章")).firstMatch
                        guard row.waitForExistence(timeout: 3) else { continue }
                        row.swipeLeft()
                        let delete = app.buttons["chapter.deleteDownload"].firstMatch
                        if delete.waitForExistence(timeout: 2) { delete.tap() }
                        sleep(1)
                    }
                }
            }
            app.terminate()
            launch(["-reader.mode", "scroll"])
        }
    }

    // MARK: - Moving on its own

    private static let turning = [
        "-reader.autoAdvance", "pages", "-reader.comicTurnInterval", "2", "-reader.controlsPause", "NO",
    ]

    func testCComicTurnsItself() {
        launch(Self.turning, moving: true)
        open(recent: "自動翻頁漫畫")
        sleep(3)
        toggleMoving("comic.autoScroll")
        for minute in 1...5 { phase("comic-autoturn-\(minute)", settle: 60) {} }
        shoot("comic-autoturn")
        toggleMoving("comic.autoScroll")
        phase("comic-autoturn-paused", settle: 15) {}
        reportFetches("comic turns itself")
    }

    /// Without the monitor, whose own samples are most of an idle app's CPU.
    func testDComicTurnInBackground() {
        launch(Self.turning, monitored: false, moving: true)
        open(recent: "自動翻頁漫畫")
        sleep(3)
        toggleMoving("comic.autoScroll")
        usage("comic turns itself, foreground", seconds: 20)
        toggleMoving("comic.autoScroll")
        sleep(3)
        usage("comic turn paused, foreground", seconds: 20)
        toggleMoving("comic.autoScroll")
        XCUIDevice.shared.press(.home)
        usage("comic turn, first 10 s in background", seconds: 10)
        usage("comic turn, background", seconds: 30)
        app.activate()
        sleep(3)
        usage("comic turns itself, back from background", seconds: 20)
        reportFetches("comic turn in background")
    }

    func testENovelScrollsItself() {
        launch([
            "-reader.mode", "scroll", "-reader.autoAdvance", "scroll", "-reader.autoScrollPace", "60",
            "-reader.controlsPause", "NO",
        ], moving: true)
        open(recent: "中篇")
        sleep(3)
        toggleMoving("reader.autoScroll")
        for minute in 1...5 { phase("novel-autoscroll-\(minute)", settle: 60) {} }
        shoot("novel-autoscroll")
        toggleMoving("reader.autoScroll")
        phase("novel-autoscroll-paused", settle: 15) {}
        reportFetches("novel scrolls itself")
    }

    func testFShortChapters() {
        for (title, item) in [("短條漫畫", "comic"), ("短札", "novel"), ("一句", "one-line")] {
            launch(["-reader.mode", "scroll", "-reader.pageTurn", "tap"], moving: true)
            phase("short-\(item)-open", settle: 10) { open(recent: title) }
            reportFetches("short \(item), opened and left alone")
            for quarter in 1...4 { phase("short-\(item)-turns-\(quarter)") { turnPages(50) } }
            shoot("short-\(item)")
            phase("short-\(item)-idle", settle: 10) {}
            reportFetches("short \(item), opened and 200 turns")
            app.terminate()
        }
    }

    /// Starts or stops the pages, and leaves the controls hidden.
    private func toggleMoving(_ identifier: String) {
        let middle = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let control = app.descendants(matching: .any).matching(identifier: identifier).firstMatch
        if !control.exists { middle.tap() }
        XCTAssertTrue(control.waitForExistence(timeout: 10), "\(identifier) should be on the control bar")
        control.tap()
        middle.tap()
        XCTAssertTrue(control.waitForNonExistence(timeout: 10))
    }

    private func shoot(_ name: String) {
        let file = URL(fileURLWithPath: environment["STRESS_OUT"] ?? "").appendingPathComponent(name + ".png")
        try? app.screenshot().pngRepresentation.write(to: file)
    }

    /// The chapters the reader loaded since the launch, off the trace the app keeps when asked.
    /// Every number is one the reader's own `fetch idx=` lines carry.
    private func reportFetches(_ name: String) {
        sleep(1)
        let lines = trace().components(separatedBy: "\n")
        let start = lines.lastIndex { $0.contains(" boot ") } ?? 0
        let fetched = lines[start...].compactMap { line in
            line.range(of: "fetch idx=").flatMap { Int(line[$0.upperBound...].prefix(while: \.isNumber)) }
        }
        XCTAssertFalse(fetched.isEmpty, "the trace should say what was loaded")
        record(["name": name + ", loads", "loads": fetched.count, "loads_repeated": fetched.count - Set(fetched).count,
                "furthest": fetched.max() ?? 0])
        try? lines[start...].joined(separator: "\n").write(
            toFile: (environment["STRESS_OUT"] ?? "") + "/trace \(name).log", atomically: true, encoding: .utf8
        )
    }

    private func trace() -> String {
        let containers = (environment["SIMULATOR_SHARED_RESOURCES_DIRECTORY"] ?? "") + "/Containers/Data/Application"
        let logs = ((try? FileManager.default.contentsOfDirectory(atPath: containers)) ?? [])
            .map { containers + "/\($0)/Library/Application Support/Trace/trace.log" }
        return logs.compactMap { try? String(contentsOfFile: $0, encoding: .utf8) }.joined()
    }

    private func usage(_ name: String, seconds: UInt32) {
        guard let before = AppUsage.now() else { return XCTFail("the app's process should be running") }
        sleep(seconds)
        guard let after = AppUsage.now() else { return XCTFail("the app's process should still be running") }
        record(["name": name, "secs": seconds, "cpu_ms": ((after.cpu - before.cpu) * 1_000).rounded(),
                "mb_begin": before.megabytes.rounded(), "mb_end": after.megabytes.rounded()])
    }

    private func record(_ fields: [String: Any]) {
        guard var line = try? JSONSerialization.data(withJSONObject: fields, options: .sortedKeys) else { return }
        line.append(0x0A)
        let path = (environment["STRESS_OUT"] ?? "") + "/moving.jsonl"
        if !FileManager.default.fileExists(atPath: path) { FileManager.default.createFile(atPath: path, contents: nil) }
        let file = FileHandle(forWritingAtPath: path)
        _ = try? file?.seekToEnd()
        file?.write(line)
    }

    // MARK: - Driving

    private func launch(_ arguments: [String], monitored: Bool = true, moving: Bool = false) {
        app = XCUIApplication()
        app.launchArguments = arguments + ["-library.recentReadingCount", "10"]
        // Typed: a bare "10" reaches the settings as a string, which they read as no answer.
        if moving {
            app.launchArguments = arguments + [
                "-library.recentReadingCount", "<integer>20</integer>", "-trace.isOn", "YES",
            ]
        }
        if monitored { app.launchEnvironment = [
            "DYLD_INSERT_LIBRARIES": environment["STRESS_DYLIB"] ?? "",
            "STALLMON_OUT": (environment["STRESS_OUT"] ?? "") + "/stallmon.tsv",
            "STALLMON_APP": "NovelReader",
        ] }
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
        if !row.waitForExistence(timeout: 5) { for _ in 0..<4 where !(row.exists && row.isHittable) { app.swipeUp() } }
        XCTAssertTrue(row.waitForExistence(timeout: 20), "\(title) should be in the reading history")
        if tap { row.tap() }
        return row
    }

    private func openBookScreen(recent title: String) {
        open(recent: title)
        sleep(3)
        let back = app.buttons.matching(NSPredicate(format: "identifier IN %@", ["reader.back", "comic.back"])).firstMatch
        if !back.exists { app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap() }
        XCTAssertTrue(back.waitForExistence(timeout: 5))
        back.tap()
        XCTAssertTrue(app.descendants(matching: .any)["book.read"].firstMatch.waitForExistence(timeout: 10))
    }

    /// Along the ticks, then held at the end so that the list goes on scrolling underneath.
    private func drag(from start: CGFloat, to end: CGFloat) {
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: start)).press(
            forDuration: 0.05,
            thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: end)),
            withVelocity: 300, thenHoldForDuration: 12
        )
        print("STRESS ticked \(app.staticTexts["downloads.selectedCount"].firstMatch.label)")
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

/// The app's CPU seconds and footprint from outside it. A simulator's processes are the Mac's,
/// so the runner may ask the kernel about the app; `libproc.h` is not in the iOS SDK.
private struct AppUsage {
    let cpu: Double
    let megabytes: Double

    private static func symbol<T>(_ name: String, as type: T.Type) -> T? {
        dlsym(UnsafeMutableRawPointer(bitPattern: -2), name).map { unsafeBitCast($0, to: type) }
    }

    private static let app: () -> pid_t? = {
        guard let list = symbol("proc_listallpids", as: (@convention(c) (UnsafeMutableRawPointer?, Int32) -> Int32).self),
              let path = symbol("proc_pidpath", as: (@convention(c) (pid_t, UnsafeMutableRawPointer, UInt32) -> Int32).self),
              let device = ProcessInfo.processInfo.environment["SIMULATOR_UDID"]
        else { return nil }
        var pids = [pid_t](repeating: 0, count: 20_000)
        let count = Int(list(&pids, Int32(pids.count * MemoryLayout<pid_t>.size)))
        return pids.prefix(max(0, count)).first { pid in
            var buffer = [CChar](repeating: 0, count: 4_096)
            guard path(pid, &buffer, UInt32(buffer.count)) > 0 else { return false }
            let file = String(cString: buffer)
            return file.contains(device) && file.hasSuffix("/NovelReader.app/NovelReader")
        }
    }

    static func now() -> AppUsage? {
        guard let pid = app(),
              let usage = symbol("proc_pid_rusage", as: (@convention(c) (pid_t, Int32, UnsafeMutableRawPointer) -> Int32).self)
        else { return nil }
        // rusage_info_v4: a 16-byte uuid, then 64-bit fields; user and system time are Mach ticks.
        var fields = [UInt64](repeating: 0, count: 64)
        guard usage(pid, 4, &fields) == 0 else { return nil }
        var base = mach_timebase_info_data_t()
        mach_timebase_info(&base)
        let seconds = Double(fields[2] + fields[3]) * Double(base.numer) / Double(base.denom) / 1_000_000_000
        return AppUsage(cpu: seconds, megabytes: Double(fields[9]) / 1_048_576)
    }
}
