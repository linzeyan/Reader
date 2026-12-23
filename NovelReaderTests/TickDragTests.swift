import XCTest
@testable import NovelReader

/// A drag along the ticks has to leave exactly the rows between where it started and where
/// the finger is changed: anything more is a chapter the reader never touched.
final class TickDragTests: XCTestCase {
    private let rows = (1...20).map { "c\($0)" }

    func testADragFromATickedRowUnticksUpToTheFinger() {
        let run = TickRun(rows: rows, start: 10, selection: Set(rows))
        XCTAssertFalse(run.ticks)
        XCTAssertEqual(run.selection(through: 0), Set(rows[11...]))
    }

    func testADragFromAnUntickedRowTicksUpToTheFinger() {
        let run = TickRun(rows: rows, start: 3, selection: ["c20"])
        XCTAssertTrue(run.ticks)
        XCTAssertEqual(run.selection(through: 5), ["c4", "c5", "c6", "c20"])
    }

    /// The finger went past and came back: the rows it left return to what they were, which
    /// is not the same as the opposite of what the drag was doing.
    func testRowsTheFingerBacksOffGoBackToWhatTheyWere() {
        let run = TickRun(rows: rows, start: 10, selection: ["c11", "c8", "c5"])
        XCTAssertEqual(run.selection(through: 2), [])
        XCTAssertEqual(run.selection(through: 9), ["c8", "c5"])
    }

    func testTheListScrollsFasterTheFurtherTheFingerGoesPastTheEdge() {
        XCTAssertEqual(TickDrag.speed(depth: -1), 0)
        XCTAssertGreaterThan(TickDrag.speed(depth: 1), TickDrag.speed(depth: 0.5))
        XCTAssertGreaterThan(TickDrag.speed(depth: 2), TickDrag.speed(depth: 1))
        XCTAssertEqual(TickDrag.speed(depth: 9), TickDrag.speed(depth: 2))
    }
}
