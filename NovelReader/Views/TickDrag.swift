import SwiftUI
import UIKit

/// The rows one drag along the ticks has run over. They all take the state the drag gave the
/// row it started on, and a row the finger backs off goes back to what it was.
struct TickRun {
    let rows: [String]
    let start: Int
    let ticks: Bool
    private let before: Set<String>

    init(rows: [String], start: Int, selection: Set<String>) {
        self.rows = rows
        self.start = start
        self.ticks = !selection.contains(rows[start])
        self.before = selection
    }

    func selection(through row: Int) -> Set<String> {
        let end = min(max(row, 0), rows.count - 1)
        let run = rows[min(start, end)...max(start, end)]
        return ticks ? before.union(run) : before.subtracting(run)
    }
}

/// Dragging along the ticks of a `List`, over its last section, scrolling the list for as
/// long as the finger is held near its top or bottom edge. Stands in for the system's own
/// drag there, which stops ticking once the list scrolls: see docs/FN.md.
@MainActor
final class TickDrag: NSObject, UIGestureRecognizerDelegate {
    private static let systemDrag = "com.apple.UIKit.multi-select.singleFingerPanGesture"

    private weak var list: UICollectionView?
    private var rows: () -> [String] = { [] }
    private var selection: Binding<Set<String>> = .constant([])
    private var ended: (_ last: String, _ ticks: Bool) -> Void = { _, _ in }
    private var run: TickRun?
    private lazy var pan: UIPanGestureRecognizer = {
        let pan = UIPanGestureRecognizer(target: self, action: #selector(panned(_:)))
        pan.maximumNumberOfTouches = 1
        pan.delegate = self
        return pan
    }()
    private var link: CADisplayLink?
    private var lastTick: CFTimeInterval = 0
    private var lastMove: CFTimeInterval = 0
    private var lastWrite: CFTimeInterval = 0
    private var isWritten = true
    private var row = 0
    private var startY: CGFloat = 0

    /// The closures must not capture the view that keeps this object in its state: that is a
    /// cycle, and every visit to the screen would stay in memory with its whole catalog.
    func attach(
        to list: UICollectionView, rows: @escaping () -> [String], selection: Binding<Set<String>>,
        ended: @escaping (_ last: String, _ ticks: Bool) -> Void
    ) {
        self.rows = rows
        self.selection = selection
        self.ended = ended
        guard list !== self.list else { return }
        self.list?.removeGestureRecognizer(pan)
        self.list = list
        list.addGestureRecognizer(pan)
    }

    /// Points a second for a finger this far into the band at an edge: 1 where the visible
    /// rows end, 2 once the finger is as far again past them, over the bar.
    nonisolated static func speed(depth: CGFloat) -> CGFloat {
        let depth = min(max(depth, 0), 2)
        return depth * depth * 1000
    }

    // MARK: - Gesture

    func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard let list, recognizer.state == .possible else { return false }
        let point = touch.location(in: list)
        guard let path = list.indexPathForItem(at: CGPoint(x: list.bounds.midX, y: point.y)),
              path.section == list.numberOfSections - 1,
              let cell = list.cellForItem(at: path),
              point.x < cell.frame.minX + cell.contentView.frame.minX
        else { return false }
        for other in list.gestureRecognizers ?? [] where other.name == Self.systemDrag {
            other.isEnabled = false
        }
        row = path.item
        startY = point.y - list.contentOffset.y
        return true
    }

    func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
        let velocity = pan.velocity(in: list)
        return abs(velocity.y) > abs(velocity.x)
    }

    func gestureRecognizer(
        _ recognizer: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer
    ) -> Bool {
        other.view === list
    }

    @objc private func panned(_ pan: UIPanGestureRecognizer) {
        switch pan.state {
        case .began:
            let rows = rows()
            guard rows.indices.contains(row) else { return }
            let run = TickRun(rows: rows, start: row, selection: selection.wrappedValue)
            self.run = run
            write()
            follow()
            lastTick = CACurrentMediaTime()
            link = CADisplayLink(target: self, selector: #selector(tick(_:)))
            link?.add(to: .main, forMode: .common)
        case .changed:
            follow()
        case .ended, .cancelled, .failed:
            link?.invalidate()
            link = nil
            if let run, run.rows.indices.contains(row) {
                if !isWritten { write() }
                ended(run.rows[row], run.ticks)
            }
            run = nil
        default:
            break
        }
    }

    // MARK: - Scrolling

    @objc private func tick(_ link: CADisplayLink) {
        let now = CACurrentMediaTime()
        let elapsed = min(now - lastTick, 0.1)
        lastTick = now
        if !isWritten, now - lastMove > 0.1 || now - lastWrite > 1 { write() }
        guard let list else { return }
        let speed = scrollSpeed(in: list)
        guard speed != 0 else { return }
        let inset = list.adjustedContentInset
        let top = -inset.top
        let bottom = max(top, list.contentSize.height + inset.bottom - list.bounds.height)
        list.contentOffset.y = min(max(list.contentOffset.y + speed * elapsed, top), bottom)
        follow()
    }

    /// Only the way the finger has gone: a drag down that starts on the top row begins inside
    /// the top edge's band.
    private func scrollSpeed(in list: UICollectionView) -> CGFloat {
        let band: CGFloat = 60
        let y = pan.location(in: list).y - list.contentOffset.y
        if y < startY {
            return -Self.speed(depth: (list.adjustedContentInset.top + band - y) / band)
        }
        return Self.speed(depth: (y - (list.bounds.height - list.adjustedContentInset.bottom - band)) / band)
    }

    private func follow() {
        guard let list, let run, let under = rowUnderFinger(in: list), under != row else { return }
        let selection = run.selection(through: under)
        let section = list.numberOfSections - 1
        let count = min(run.rows.count, list.numberOfItems(inSection: section))
        for item in min(row, under)...max(row, under) where item < count {
            let path = IndexPath(item: item, section: section)
            if selection.contains(run.rows[item]) {
                list.selectItem(at: path, animated: false, scrollPosition: [])
            } else {
                list.deselectItem(at: path, animated: false)
            }
        }
        row = under
        lastMove = CACurrentMediaTime()
        isWritten = false
    }

    private func write() {
        guard let run else { return }
        selection.wrappedValue = run.selection(through: row)
        lastWrite = CACurrentMediaTime()
        isWritten = true
    }

    private func rowUnderFinger(in list: UICollectionView) -> Int? {
        let section = list.numberOfSections - 1
        let count = list.numberOfItems(inSection: section)
        guard count > 0 else { return nil }
        let inset = list.adjustedContentInset
        let y = min(
            max(pan.location(in: list).y, list.bounds.minY + inset.top),
            list.bounds.maxY - inset.bottom - 1
        )
        if let path = list.indexPathForItem(at: CGPoint(x: list.bounds.midX, y: y)) {
            return path.section == section ? path.item : 0
        }
        if let first = list.layoutAttributesForItem(at: IndexPath(item: 0, section: section)),
           y < first.frame.minY { return 0 }
        if let last = list.layoutAttributesForItem(at: IndexPath(item: count - 1, section: section)),
           y > last.frame.maxY { return count - 1 }
        return nil
    }
}
