import SwiftUI
import UIKit

/// A chapter that has been laid out and given its place in the scrolling content.
///
/// The unit the scrolling reader stacks. `top` is in content coordinates — the whole
/// loaded window, not one chapter — and it is what makes an insert above the reader
/// free: everything below shifts by a known number of points, and the scroll offset
/// shifts with it. The renderer this replaces could only ask a lazy container to aim at
/// a row and then measure how far it missed by (`ScrollCorrection`), because the
/// container would not say how tall anything was.
struct PlacedColumn {
    let chapterIndex: Int
    let chapterId: String
    let siteChapterId: String
    let column: ChapterColumn
    /// Where this chapter starts in content coordinates.
    var top: CGFloat

    var height: CGFloat { column.height }
    var bottom: CGFloat { top + height }
}

/// Where the reader is, in the terms the model stores.
struct ReaderPlace: Equatable {
    let chapterIndex: Int
    let anchor: TextAnchor
    /// Share of the chapter read, measured to the *bottom* of the window and over the
    /// same composed text `PaginatedChapterView.fraction(atPage:)` measures over — see
    /// `ReaderScrollCoordinator.fractionRead(through:)`.
    let fraction: Double
}

/// The passage the reader has picked out and not yet decided about, drawn picked out with
/// a grip at each end.
///
/// Anchors rather than a composed range, because the owner holds it across rebuilds: a
/// new type size re-lays every column, and a pair of anchors lands on the same characters
/// afterwards where offsets into the old layout's text would only happen to. The heading
/// has no anchor, so the part of a passage inside it is kept as a range from the start of
/// the chapter, where nothing but the title comes before it.
struct ReaderMark: Equatable {
    let siteChapterId: String
    /// What a highlight stores. Nil for a passage wholly inside the heading.
    let selection: TextSelection?
    let heading: NSRange?
    /// What copying takes, heading included.
    let text: String

    init?(siteChapterId: String, range: NSRange, in chapter: ChapterText) {
        guard let text = chapter.string(in: range) else { return nil }
        let heading = NSIntersectionRange(range, chapter.headingRange)
        self.heading = heading.length > 0 ? heading : nil
        selection = chapter.storableRange(range).flatMap(chapter.selection(for:))
        guard self.heading != nil || selection != nil else { return nil }
        self.siteChapterId = siteChapterId
        self.text = text
    }

    func range(in chapter: ChapterText) -> NSRange? {
        let heading = heading.map { NSIntersectionRange($0, chapter.headingRange) }
            .flatMap { $0.length > 0 ? $0 : nil }
        guard let start = heading?.location ?? selection.map({ chapter.offset(for: $0.start) }),
              let end = selection.map({ chapter.offset(for: $0.end) }) ?? heading.map(NSMaxRange),
              end > start
        else { return nil }
        return NSRange(location: start, length: end - start)
    }
}

/// What a tap landed on.
///
/// Reported rather than acted on, because the decisions belong to the reader view: a
/// tap answers an open question about a passage before it turns a page, and that
/// question is state only that view holds. What this carries is what only the renderer
/// knows — which zone the finger was in, which paragraph it was over, and whether it
/// landed on the ink of a stored mark.
struct ReaderTap {
    let zone: ReaderTapZone.Zone
    let chapterIndex: Int?
    let paragraph: Int?
    let highlight: TextHighlight?
    /// The characters that mark covers, as the page shows them — what copying it takes.
    /// Found here because only the renderer holds the composed text.
    let highlightText: String?
    /// The address under the finger, for an article with links in its sentences.
    let link: URL?
}

/// The scrolling reader's text surface: one continuous TextKit 2 column per chapter,
/// stacked in a `UIScrollView` and drawn by a canvas the size of the screen.
///
/// Replaces a `ScrollView` + `LazyVStack` + one SwiftUI `Text` per paragraph. That
/// arrangement cost 58ms of main-thread layout per tapped turn — rows being laid out as
/// they entered the viewport, unowned by any mutation, fixed rather than growing (see
/// PITFALLS, 2026-08-27) — and it also forced a long tail of machinery whose only job
/// was coping with a container that would not answer questions: height-preserving
/// collapse, scroll corrections with settle-and-retry, per-row `GeometryReader`
/// preference plumbing, slice-by-slice appends and a reflow deafness window. None of
/// that is here, because a laid-out column knows its own height and a `contentOffset`
/// is an exact number.
///
/// It also makes the two renderers one book. Line spacing, paragraph spacing and the
/// share-read denominator used to be implemented twice — `.lineSpacing()` plus
/// `.padding(.bottom,)` against `NSParagraphStyle`, paragraph character counts against
/// the composed string's length — and identical settings through different machinery do
/// not have to come out the same. Both now draw from `ChapterText`.
struct ReaderScrollingText: UIViewRepresentable {
    /// The loaded window, in reading order.
    let chapters: [ReaderModel.LoadedChapter]
    let metrics: ReadingMetrics
    /// The colours, already resolved. Handed down rather than read off the settings,
    /// because the system's own light-or-dark answer is a trait of the view tree and
    /// this view's owner is the one holding it.
    let palette: ReaderPalette
    /// Whether the scene this page is in can be seen at all — false once the app has gone
    /// to the background.
    ///
    /// What lets a rebuild wait. iOS photographs an app for the switcher in both
    /// appearances on its way out, so a reader on the system theme has the ink flipped and
    /// flipped back with nobody looking, and each flip was a rebuild of every loaded
    /// chapter: about eighteen column layouts per departure, 2.7 seconds of them at worst
    /// on an XR, for a stack that ended exactly as it began. Held until the page can be
    /// seen again, the pair cancels out and nothing is laid out at all; a change that
    /// really happened is rebuilt by the update that brings the page back.
    let isOnScreen: Bool
    /// This book's highlights, by site chapter id — looked up per chapter as it is drawn.
    let highlights: [String: [TextHighlight]]
    /// The passage being asked about right now, drawn in the selection colour.
    let marked: ReaderMark?
    /// Where the reader must be put. Consumed once and cleared by the owner: a jump, a
    /// mode switch, or opening the book.
    let target: ReaderModel.ScrollTarget?
    /// What sits under the last chapter.
    let footer: ReaderTextFooter.State

    let onPlaceChange: (ReaderPlace) -> Void
    let onNeedsNext: () -> Void
    let onNeedsPrevious: () -> Void
    /// The reader has read to the bottom of what is loaded and there is nothing under
    /// them any more.
    ///
    /// Distinct from `onNeedsNext`, which fires two windows early so the next chapter is
    /// there before it is needed: a fetch made that far ahead is not one the reader is
    /// waiting on, and a wall it walks into is not yet worth saying anything about. This
    /// is the moment it becomes worth saying.
    let onRanOut: () -> Void
    /// Whether a finger is on the glass, which is what holds back an insert above the
    /// reader — see `ReaderModel.showPreviousChapter` — and, going down, the one signal
    /// that tells a deliberate press apart from a thumb that rested before it dragged.
    let onTouch: (Bool) -> Void
    /// Whether a tapped page turn is still animating to where it was aimed, which holds
    /// back the same two things a finger does — see `ReaderModel.turning(_:)`. Separate
    /// from `onTouch` because the two overlap freely: a reader can put a finger down
    /// mid-turn, and a single flag toggled by both would be cleared by whichever ended
    /// first while the other was still in the air.
    let onTurning: (Bool) -> Void
    /// - Returns: whether the tap should go on to turn a page.
    let onTap: (ReaderTap) -> Bool
    /// A passage was picked out, or its ends were moved — or nil, a press that turned
    /// out to be the start of a scroll. Said once per gesture, when it lifts: a grip being
    /// dragged is drawn from the coordinator's own copy, so the reader view is not asked
    /// to re-render at the rate a thumb moves.
    let onSelect: (ReaderMark?) -> Void
    /// Fired once the reader has been put where `target` asked, so the owner can stop
    /// asking. Unlike the arrival gate this replaces, there is nothing to detect: the
    /// scroll offset was set to an exact number, so it has arrived by construction.
    let onTargetReached: () -> Void
    /// How fast the page moves with nobody touching it, in points a second. Zero is off.
    ///
    /// A distance rather than the reader's own setting, which is stated in lines a minute
    /// — see `ReadingPace`. The conversion needs the type size, and the owner is where
    /// that is resolved for the book on screen, the same way `metrics` and `palette` are.
    let autoScroll: CGFloat
    /// How long a page is held before it turns itself, when the reader asked for pages
    /// rather than a glide — see `ReaderSettings.autoAdvance`. Nil is off. Never set
    /// together with `autoScroll`: one page, one thing moving it.
    let autoTurn: PageInterval?
    /// The page has had nowhere to go for several seconds, so whatever was moving it has
    /// stopped: the end of the book, or a chapter that will not load. The owner holds the
    /// switch, so the owner is who has to be told it went off.
    let onAutoScrollEnded: () -> Void
    /// The sentence being read out loud, drawn picked out and kept on screen. Nil when
    /// nothing is speaking, or when the voice is somewhere this book is not.
    ///
    /// The whole of what listening asks of the page. Where a voice *is* in a book is one
    /// anchor, and everything the page does about it — the band under the words, the
    /// scroll that keeps up — follows from that one value changing.
    let speaking: SpokenSentence?
    /// Where this renderer says what it did. Off for everyone who did not ask for it.
    ///
    /// Handed in rather than reached for, because everything else this view needs is
    /// handed in: the coordinator is built from the first value of this struct and the
    /// trace lives as long as the app, so one is as good as the other and this one is
    /// testable.
    let trace: TraceLog

    func makeUIView(context: Context) -> ReaderTextScrollView {
        let view = ReaderTextScrollView()
        view.coordinator = context.coordinator
        context.coordinator.view = view
        return view
    }

    func updateUIView(_ view: ReaderTextScrollView, context: Context) {
        context.coordinator.update(with: self)
    }

    func makeCoordinator() -> ReaderScrollCoordinator {
        ReaderScrollCoordinator(trace: trace)
    }
}

/// Owns the laid-out columns and everything that depends on where the scroll is.
///
/// A class rather than state on the `View` because layout happens off the main thread
/// and lands later: the value the SwiftUI graph handed us has long since been replaced
/// by the time a column is ready.
@MainActor
final class ReaderScrollCoordinator {
    weak var view: ReaderTextScrollView?

    private let trace: TraceLog

    private(set) var placed: [PlacedColumn] = []
    private var config: ReaderScrollingText?

    /// The size the body is set at, for the scroll view to settle its measure by.
    ///
    /// Exposed rather than the whole config because this is the one thing the view
    /// itself has to decide with — how wide to set the line — and it cannot ask the
    /// settings: the metrics reaching this coordinator are the ones resolved for the
    /// book on screen, which a per-book font size makes different from the global one.
    /// Zero before the first config arrives, which `textWidth(in:fontSize:)` reads as
    /// "not said yet".
    var textPointSize: CGFloat { CGFloat(config?.metrics.fontSize ?? 0) }
    /// The layout key the current columns were built under. Anything in it changing
    /// means every column describes text nobody is reading — a rotation, a font, a size.
    private var builtFor: LayoutKey?
    /// Chapters whose layout is in flight, so a second `updateUIView` in the same beat
    /// does not lay the same chapter out twice.
    private var laying: Set<String> = []
    /// The place last reported, so a scrolled frame that has not crossed a paragraph
    /// costs nothing.
    private var reported: ReaderPlace?
    private var deliveredTarget: ReaderModel.ScrollTarget?
    /// Where the reader has to be put back once there are columns to put them in.
    ///
    /// Held here rather than carried by the layout jobs a rebuild starts, because a
    /// second key change can arrive while the first rebuild is still in flight and
    /// `currentPlace()` has nothing to answer with once `placed` has been emptied. A type
    /// size dragged through several steps does exactly that. So did iOS snapshotting for
    /// the app switcher in both appearances — two ink changes back to back, on 9 of 25
    /// departures in one device trace — until a rebuild off screen learned to wait; see
    /// `ReaderScrollingText.isOnScreen`. Carried by the jobs, the second one captured nil,
    /// nothing aimed the scroll, and the reader came back at the head of the loaded
    /// window — several chapters behind where they were, and written down as their
    /// position by the report at the end of `place`.
    private var restoring: ReaderModel.ScrollTarget?
    /// The key a rebuild is waiting on while the page is off screen. Kept only so the
    /// trace says so once per key: a voice reading in the background brings an update per
    /// sentence.
    private var held: LayoutKey?
    /// The spoken sentence the page has already been moved for, so the same one is not
    /// chased on every frame the voice spends saying it.
    private var followed: SpokenSentence?
    /// A passage whose grip is being dragged — drawn from here rather than from
    /// `config.marked`, so a moving thumb redraws the page and nothing else.
    private var live: LiveSelection?
    /// Whether the finger that made a long press is still down: the one thing that tells
    /// a press that became a scroll from a scroll that came afterwards.
    private var pressHeld = false
    /// The tap the lift of a long press arrives as. Swallowed, or it would be read as
    /// "never mind" and put away the word it has just picked out.
    private var pressLifting = false

    private struct LiveSelection {
        let siteChapterId: String
        /// The end held still. Nil once the grip has lifted and the owner has been told,
        /// while the passage waits for the update that carries it back — without that
        /// wait, the frame in between would draw the passage from before the drag.
        var fixed: Int?
        var range: NSRange
    }

    /// Everything that changes where lines break.
    private struct LayoutKey: Equatable {
        let width: CGFloat
        let fontName: String?
        let fontSize: Double
        let lineSpacing: Double
        let paragraphSpacing: Double
        /// The text colour, which is baked into every laid-out glyph. Only the ink: the
        /// page behind it is painted by a view under this one, so changing a gradient for
        /// a photograph must not throw away chapters that are already laid out.
        let ink: String
        /// Unlike the page behind it, changing script rewrites the characters themselves,
        /// so every column has to be composed and laid out again.
        let script: ChineseScript

        /// Which field moved, for the trace's `relayout` line.
        ///
        /// The first one only. A rotation moves `width` alone and a theme moves `ink`
        /// alone, so the first difference is the cause in every case anybody has had to
        /// diagnose — and the case this exists for is `why=ink` arriving when the reader
        /// did nothing at all, which is iOS snapshotting for the app switcher in the
        /// appearance the reader is not using.
        func changed(from old: LayoutKey) -> String {
            if width != old.width { return "width" }
            if fontName != old.fontName { return "font" }
            if fontSize != old.fontSize { return "size" }
            if lineSpacing != old.lineSpacing { return "leading" }
            if paragraphSpacing != old.paragraphSpacing { return "paraGap" }
            if ink != old.ink { return "ink" }
            if script != old.script { return "script" }
            return "none"
        }
    }

    /// The gap between one chapter's last line and the next chapter's heading. The
    /// heading carries its own space above it inside the column, so this is only the
    /// seam.
    static let chapterGap: CGFloat = 28

    /// Laid out off the main thread, one chapter at a time, in order. Serial rather than
    /// concurrent on purpose: `NSTextLayoutManager` is not thread-safe, and one queue is
    /// the cheapest way to guarantee a column is only ever touched by one thread at a
    /// time before it is handed over.
    private let layoutQueue = DispatchQueue(
        label: "reader.column.layout", qos: .userInitiated
    )

    /// Moves the page with nobody touching it — see `AutoScrollDriver`.
    ///
    /// Aimed at the scroll view rather than at this stack of columns: a page moving on its
    /// own has to travel exactly the way a finger does, through the offset, so that every
    /// answer that follows from it — where the reader is, when the next chapter is asked
    /// for, which paragraphs are drawn — is reached by the path it has always been.
    private lazy var autoScroll: AutoScrollDriver = {
        let driver = AutoScrollDriver { [weak self] distance in
            guard let view = self?.view else { return 0 }
            let before = view.readingOffset
            view.setReadingOffset(before + distance, animated: false)
            return view.readingOffset - before
        }
        driver.onRanAground = { [weak self] in self?.config?.onAutoScrollEnded() }
        return driver
    }()

    /// Turns the page every so often — see `PageTurnClock`. The same turn a tap makes, so
    /// the trace's `turn` lines cover it too.
    private lazy var pageClock: PageTurnClock = {
        let clock = PageTurnClock { [weak self] in
            guard let self, pageTurnDestination(.next) != nil else { return false }
            turnPage(.next)
            return true
        }
        clock.onRanAground = { [weak self] in self?.config?.onAutoScrollEnded() }
        return clock
    }()

    init(trace: TraceLog) {
        self.trace = trace
        // Installed here rather than by the reader screen, because what is sampled belongs
        // to the driver this owns. Held weakly and answering nil while the page is not
        // moving on its own, so a trace of ordinary reading carries no column of zeroes
        // about a feature nobody switched on.
        trace.watch("auto") { [weak self] in self?.autoScroll.traceFields() }
    }

    func update(with config: ReaderScrollingText) {
        self.config = config
        // The owner has answered a grip that lifted: `marked` now carries the passage.
        if live?.fixed == nil { live = nil }
        view?.showFooter(config.footer)
        let key = LayoutKey(
            width: view?.textWidth ?? 0,
            fontName: config.metrics.fontName,
            fontSize: config.metrics.fontSize,
            lineSpacing: config.metrics.lineSpacing,
            paragraphSpacing: config.metrics.paragraphSpacing,
            ink: config.palette.textKey,
            script: config.metrics.script
        )
        guard key.width > 0 else { return }
        // Off screen, with a stack worth keeping: wait instead of rebuilding. See
        // `isOnScreen` for the pair of changes this is for — the second puts the key back,
        // and then there was never anything to do.
        let holding = builtFor.map { $0 != key && !config.isOnScreen } ?? false
        if holding, held != key, let builtFor {
            trace.note("relayout held why=\(key.changed(from: builtFor))")
        }
        held = holding ? key : nil
        // The page keeps the look it was built in while it waits, background and all. The
        // snapshot iOS is taking is of this page, and old ink on a new page is the one
        // combination that can come out unreadable — near-black on near-black.
        if !holding { view?.apply(palette: config.palette) }
        // Before the rebuild check below, which returns early: a reader who changes the
        // type size while the page is moving on its own must not find it stopped, and the
        // driver reads nothing about the columns — it moves an offset and asks what
        // happened, which a stack still being laid out answers by not moving.
        autoScroll.setSpeed(config.autoScroll)
        pageClock.setInterval(config.autoTurn?.seconds)
        // A jump replaced the window while a rebuild was in flight, so there is no longer
        // a chapter to put the reader back into. Dropped rather than left to miss for
        // ever, because a restore that can never land silences every place report.
        if let restoring, !config.chapters.contains(where: {
            $0.chapter.index == restoring.chapterIndex
        }) {
            self.restoring = nil
        }

        if builtFor != key, !holding {
            // Everything on screen describes a measure nobody is reading at. Keep the
            // reader's place as an anchor — a point in the old layout means nothing in
            // the new one — and rebuild.
            //
            // Only when the reader is not already waiting to be put back. A rebuild in
            // flight is holding the right answer, and whatever a half-built stack reads
            // as — nothing at all, or the head of the loaded window — is not it.
            if restoring == nil, let keep = currentPlace() {
                restoring = ReaderModel.ScrollTarget(
                    chapterIndex: keep.chapterIndex, anchor: keep.anchor
                )
            }
            // Before the two lines below throw the answer away: `placed` is what is being
            // discarded and `builtFor` is what it was built for. A rebuild is the most
            // expensive thing this renderer does and the one that has put a reader back in
            // the wrong chapter, so both halves have to be on the line — why it happened,
            // and whether anybody knew where to put the reader back.
            trace.note(
                "relayout why=\(builtFor.map(key.changed(from:)) ?? "first") "
                    + "placed=\(placed.count) "
                    + "restoring=\(restoring.map { String($0.chapterIndex) } ?? "none")"
            )
            builtFor = key
            placed = []
            laying = []
            deliveredTarget = nil
            layOutMissing(for: config)
            return
        }
        // Not while holding: a column laid out now would carry the new ink into a stack
        // built in the old one, and keep it after the key flips back.
        if !holding { layOutMissing(for: config) }
        dropChaptersNoLongerLoaded(config)
        applyTargetIfNeeded(config)
        followSpeech(config)
        view?.refreshContentSize()
        view?.redraw()
    }

    /// The window changed measure. Everything laid out describes a width nobody is
    /// reading at, so the next `update` has to rebuild — which the key comparison does
    /// on its own, once it is given a chance to run.
    func viewResized() {
        guard let config else { return }
        update(with: config)
    }

    // MARK: - Building columns

    /// Lays out any loaded chapter that has no column yet, in `layoutOrder`.
    private func layOutMissing(for config: ReaderScrollingText) {
        guard let key = builtFor else { return }
        for chapter in layoutOrder(config.chapters)
        where !placed.contains(where: { $0.chapterId == chapter.chapter.id })
            && !laying.contains(chapter.chapter.id) {
            laying.insert(chapter.chapter.id)
            let identity = chapter.chapter.id
            let index = chapter.chapter.index
            let siteId = chapter.chapter.siteChapterId
            let title = chapter.chapter.title
            let subtitle = chapter.subtitle
            let titleLink = chapter.titleLink
            let blocks = chapter.blocks
            let script = key.script
            let typography = ReaderTypography(
                metrics: config.metrics, color: config.palette.foreground.uiColor
            )
            // A screenful, which is as tall as a picture may usefully be here: taller and
            // the reader scrolls past it without ever seeing it whole. Falls back to the
            // measure when the view has not been sized yet, which is a portrait-ish
            // rectangle rather than a number that would let an image grow without limit.
            // Read here, on the main thread, and carried into the queue below: a trait
            // collection asked for from the layout queue is not this screen's.
            let displayScale = view?.traitCollection.displayScale
                ?? UITraitCollection.current.displayScale
            let layout = chapter.imageDirectory.map {
                ArticleLayout(
                    width: key.width,
                    maxImageHeight: max(view?.visibleHeight ?? 0, key.width),
                    directory: $0,
                    displayScale: displayScale
                )
            }
            layoutQueue.async { [weak self] in
                let column = ChapterColumn(
                    text: ChapterText(
                        title: title, subtitle: subtitle, titleLink: titleLink,
                        blocks: blocks, typography: typography, layout: layout,
                        // Ragged, unlike a page: this column has no visible right edge
                        // to justify against.
                        alignment: .natural,
                        script: script
                    ),
                    width: key.width
                )
                // Timed around the layout pass alone, not around the hop back: what the
                // trace is asked to settle is whether the per-page layout tax came back
                // (PITFALLS 2026-08-27), and the queue hop is not part of that.
                let began = CACurrentMediaTime()
                column.layOut()
                let took = Int((CACurrentMediaTime() - began) * 1000)
                Task { @MainActor [weak self] in
                    self?.place(
                        column, id: identity, index: index, siteChapterId: siteId,
                        builtUnder: key, tookMs: took
                    )
                }
            }
        }
    }

    /// The chapter the reader is being put back into first, then reading order.
    ///
    /// Order only matters during a rebuild, and there it decides whether the reader comes
    /// back to their own sentence. Every chapter placed ahead of theirs grows the content
    /// from zero, and a `UIScrollView` whose content is shorter than its offset pulls the
    /// offset back without telling anyone — so with the reader's chapter laid out last,
    /// the scroll has already been dragged to the top of the window by the time it
    /// arrives. Theirs first means the offset it is given is one the content can hold,
    /// and every chapter that lands afterwards moves it by an exact `shift`.
    private func layoutOrder(
        _ chapters: [ReaderModel.LoadedChapter]
    ) -> [ReaderModel.LoadedChapter] {
        guard let restoring, let index = chapters.firstIndex(where: {
            $0.chapter.index == restoring.chapterIndex
        }) else { return chapters }
        var ordered = chapters
        ordered.insert(ordered.remove(at: index), at: 0)
        return ordered
    }

    /// Puts a freshly laid-out chapter into the stack, keeping the reader where they are.
    ///
    /// This is the method the old renderer needed `ScrollCorrection`, `holdPosition`,
    /// `checkHeldPosition` and a three-frame settle for. Here an insert above the reader
    /// is: recompute the tops, see how far the reader's own chapter moved, and move the
    /// scroll offset by the same amount. Exact, no frames to wait for and nothing to
    /// re-aim.
    private func place(
        _ column: ChapterColumn, id: String, index: Int, siteChapterId: String,
        builtUnder key: LayoutKey, tookMs: Int
    ) {
        laying.remove(id)
        // Laid out for a measure that has since changed, or for a chapter the reader has
        // jumped away from.
        guard key == builtFor, let config, config.chapters.contains(where: {
            $0.chapter.id == id
        }), !placed.contains(where: { $0.chapterId == id }) else { return }

        // The chapter the reader is in, and where it sat before the insert. Held by id
        // rather than by position, because the insert renumbers the array.
        let anchor = view.flatMap { chapter(atY: $0.readingOffset) }
        let anchorTop = anchor?.top

        trace.note("col idx=\(index) ms=\(tookMs) \(column.traceFields)")
        // Installed here because this is where a column acquires an owner. It fires at
        // most once, and only for the failure that cannot be seen from anywhere else.
        column.onNothingDrawn = { [trace] report in
            trace.note("draw nothing idx=\(index) \(report)")
        }
        let entry = PlacedColumn(
            chapterIndex: index, chapterId: id, siteChapterId: siteChapterId,
            column: column, top: 0
        )
        placed.insert(entry, at: placed.firstIndex { $0.chapterIndex > index } ?? placed.count)
        restack()
        view?.refreshContentSize()

        if let anchor, let anchorTop,
           let moved = placed.first(where: { $0.chapterId == anchor.chapterId }) {
            // Everything the reader is looking at moved by exactly this much. Zero when
            // the chapter landed below them, which is the common case.
            view?.shift(by: moved.top - anchorTop)
        }
        if let restoring, placed.contains(where: { $0.chapterIndex == restoring.chapterIndex }) {
            scroll(to: restoring.anchor, inChapter: restoring.chapterIndex, animated: false)
            // Spent. What the reader does from here is theirs, and re-asserting it after
            // the next chapter lands would take the book back off them.
            self.restoring = nil
        }
        // A jump states its aim before the chapter it names can possibly be laid out,
        // so this is where most landings actually happen.
        applyTargetIfNeeded(config)
        // And so does the voice crossing into a chapter: it reads the next one as soon as
        // the model has the text, which is a column's layout earlier than the page can
        // show it. Until this landed there was nothing to aim at, and the sentence the
        // reader is hearing would have been followed only when the one after it began.
        followSpeech(config)
        view?.redraw()
        reportPlace()
        askForNextIfNeeded()
    }

    /// Recomputes every chapter's top.
    private func restack() {
        var y: CGFloat = 0
        for index in placed.indices {
            placed[index].top = y
            y += placed[index].height + Self.chapterGap
        }
    }

    private func dropChaptersNoLongerLoaded(_ config: ReaderScrollingText) {
        let live = Set(config.chapters.map(\.chapter.id))
        guard placed.contains(where: { !live.contains($0.chapterId) }) else { return }
        let keep = currentPlace()
        placed.removeAll { !live.contains($0.chapterId) }
        restack()
        view?.refreshContentSize()
        if let keep { scroll(to: keep.anchor, inChapter: keep.chapterIndex, animated: false) }
    }

    var contentHeight: CGFloat { placed.last?.bottom ?? 0 }

    // MARK: - Where the reader is

    /// The chapter a content height falls in.
    func chapter(atY y: CGFloat) -> PlacedColumn? {
        placed.last { $0.top <= y + Self.visibleTurn } ?? placed.first
    }

    /// What the model should store for the current scroll offset.
    func currentPlace() -> ReaderPlace? {
        guard let view, !placed.isEmpty, let chapter = chapter(atY: view.readingOffset)
        else { return nil }
        return ReaderPlace(
            chapterIndex: chapter.chapterIndex,
            anchor: chapter.column.anchor(atY: view.readingOffset - chapter.top),
            fraction: fractionRead(through: view.readingOffset + view.visibleHeight, in: chapter)
        )
    }

    /// How far through the chapter the bottom of the window has reached.
    ///
    /// Over the composed chapter's own length, which is what makes this and
    /// `PaginatedChapterView.fraction(atPage:)` the same number. They used to be two
    /// denominators: a page measured over the composed string — heading, separators and
    /// all — while the scrolling reader measured over the paragraph array alone, so the
    /// two modes disagreed about the same sentence by the length of a title plus one
    /// character per paragraph. That is the reported "switching modes moves the
    /// percentage".
    ///
    /// `offset(atY:)` names the line straddling the foot of the window, so what is
    /// counted is the text the reader could actually finish — which is exactly what a
    /// page's `NSMaxRange` counts, since every line on a page is whole.
    private func fractionRead(through bottom: CGFloat, in chapter: PlacedColumn) -> Double {
        guard bottom < chapter.bottom else { return 1 }
        let total = chapter.column.text.attributed.length
        guard total > 0 else { return 0 }
        let offset = chapter.column.offset(atY: bottom - chapter.top)
        return TextAnchor.claimedShare(Double(offset) / Double(total))
    }

    /// Called by the scroll view whenever the content moves.
    func scrolled() {
        reportPlace()
        askForMoreIfNeeded()
    }

    /// Nothing while the reader is still being put back after a rebuild.
    ///
    /// A rebuild grows the content one chapter at a time from nothing, so until the
    /// reader's own chapter is in the stack the scroll offset describes wherever the
    /// shortened content left it — the head of the loaded window. That is a place, it is
    /// not theirs, and the model writes the first one it is told down.
    private func reportPlace() {
        guard restoring == nil else { return }
        guard let config, let place = currentPlace(), place != reported else { return }
        reported = place
        config.onPlaceChange(place)
    }

    /// How much loaded text has to remain in each direction before more is asked for.
    /// Two windows: one page of lead was the turn that ran off the end of the loaded
    /// text and then finished its journey once the chapter landed — the page that turns
    /// twice.
    private static let leadWindows: CGFloat = 2

    /// How little may remain under the reader before they count as having run out.
    ///
    /// Not zero: the scroll view rubber-bands past the end and the last line rarely
    /// divides into a whole window, so "exactly nothing left" is a position the reader
    /// passes through rather than rests at. A tenth of a screen is close enough to the
    /// bottom that there is nothing left to read and not so close that it needs the
    /// reader to hold still at a pixel.
    private static let ranOutWindows: CGFloat = 0.1

    /// How much content is left under the window.
    ///
    /// The number both gates below decide on, and the one the trace reports beside a page
    /// turn — deliberately the same expression, because a turn that landed short at the
    /// foot of the loaded text and one that fell short for a layout reason look identical
    /// to the reader, and this is what tells them apart. See PITFALLS 2026-08-18.
    private var contentBelowReader: CGFloat {
        guard let view else { return -1 }
        return contentHeight - (view.readingOffset + view.visibleHeight)
    }

    private func askForMoreIfNeeded() {
        // Only off a stack that is all there, for the same reason `reportPlace` says
        // nothing during a rebuild: `contentHeight` is how far the columns have *landed*,
        // not how much text is loaded, and a rebuild grows it from nothing while the
        // reader's offset still describes the old, full-length content. The distance
        // below them then reads as a large negative number, which is not "nearly out of
        // text", it is "no measurement yet" — and both questions here would be answered
        // wrongly from it. The second one especially: `onRanOut` is what tells the model
        // the reader is waiting, and a spurious one turns a look-ahead's quiet wall into
        // a full-screen verification sheet over a page somebody is halfway through.
        //
        // `placed.count == chapters.count` rather than the `restoring` flag the place
        // report uses, because it states the thing itself. It also covers the first
        // build, where there is no place to restore yet and so no flag to raise.
        guard let config, let view, isStackWhole else { return }
        askForNextIfNeeded()
        if contentBelowReader < view.visibleHeight * Self.ranOutWindows {
            config.onRanOut()
        }
        // Only when actually heading up: a landing sits at the head of its chapter,
        // which is inside any useful lead, and pulling the previous chapter in there
        // is the open that visibly runs backwards. Unlike the old renderer this cannot
        // shove the reader — the insert is exact — but it would still spend a request
        // nobody asked for.
        if view.isMovingUp, view.readingOffset < view.visibleHeight * Self.leadWindows {
            config.onNeedsPrevious()
        }
    }

    private var isStackWhole: Bool {
        !placed.isEmpty && placed.count == config?.chapters.count
    }

    /// Also asked as each column lands: a chapter that fits on the screen is never scrolled.
    private func askForNextIfNeeded() {
        guard let config, let view, isStackWhole,
              contentBelowReader < view.visibleHeight * Self.leadWindows
        else { return }
        config.onNeedsNext()
    }

    // MARK: - Moving the reader

    private func applyTargetIfNeeded(_ config: ReaderScrollingText) {
        guard let target = config.target else {
            // The owner has stopped asking, so the next ask is a fresh one even when it
            // names the same place — a reader who jumps to a chapter, reads on and
            // jumps back is asking twice for one destination.
            deliveredTarget = nil
            return
        }
        guard target != deliveredTarget,
              placed.contains(where: { $0.chapterIndex == target.chapterIndex })
        else { return }
        deliveredTarget = target
        // The owner is asking for somewhere, which outranks putting the reader back where
        // a rebuild found them — a jump mid-rebuild is the reader saying where they want
        // to be now.
        restoring = nil
        scroll(to: target.anchor, inChapter: target.chapterIndex, animated: false)
        // Off this pass: clearing the target writes to the model, and this can run
        // inside `updateUIView` — which is SwiftUI in the middle of reading it.
        Task { @MainActor in config.onTargetReached() }
        reportPlace()
    }

    func scroll(to anchor: TextAnchor, inChapter index: Int, animated: Bool) {
        guard let view, let chapter = placed.first(where: { $0.chapterIndex == index })
        else { return }
        view.setReadingOffset(chapter.top + chapter.column.y(for: anchor), animated: animated)
    }

    /// Where a sentence is put when the page moves to keep up with the voice.
    ///
    /// A third of the way down rather than at the top: what is being read out has the
    /// lines that led to it above it and what comes next below it, which is where a
    /// reader's eye already is on a page they are following.
    private static let spokenLine: CGFloat = 1.0 / 3

    /// How far down the window a spoken sentence may sit before the page follows it.
    ///
    /// Not every sentence, and this is the difference between reading along and watching
    /// a page twitch: a scroll per sentence moves the text under the eye every few
    /// seconds, always by a line or two, which is exactly the motion that makes text hard
    /// to read. Letting the voice walk down to two thirds and then moving it back up to a
    /// third means one deliberate movement every several sentences, and nothing in
    /// between.
    private static let spokenReach: CGFloat = 2.0 / 3

    /// Keeps the page under the voice.
    private func followSpeech(_ config: ReaderScrollingText) {
        guard let sentence = config.speaking else {
            followed = nil
            return
        }
        // Nothing to aim at yet — the voice is a chapter ahead of what has been laid out.
        // Left unrecorded on purpose, so the landing of that column tries this again
        // rather than the reader waiting for the sentence after it.
        guard sentence != followed, let view,
              placed.contains(where: { $0.chapterIndex == sentence.chapterIndex })
        else { return }
        followed = sentence
        guard let destination = speechDestination(for: sentence) else { return }
        // Animated, unlike every other move this coordinator makes: the reader is looking
        // at the page while it happens, and text that jumps by half a screen with nothing
        // touching it is text they then have to find their place in.
        view.setReadingOffset(destination, animated: true)
    }

    /// Where the page has to go to keep up with a spoken sentence, or nil where the
    /// sentence is already somewhere a reader following along can see it.
    ///
    /// Separate from the move for `pageTurnDestination`'s reason: the number can be
    /// asserted without a runloop to animate through.
    func speechDestination(for sentence: SpokenSentence) -> CGFloat? {
        guard let view,
              let chapter = placed.first(where: { $0.chapterIndex == sentence.chapterIndex })
        else { return nil }
        let inWindow = chapter.top + chapter.column.y(for: sentence.anchor) - view.readingOffset
        guard inWindow < 0 || inWindow > view.visibleHeight * Self.spokenReach else { return nil }
        return view.clamped(
            view.readingOffset + inWindow - view.visibleHeight * Self.spokenLine
        )
    }

    /// The paragraphs with any part on screen once the page has stopped moving, in the
    /// shape `ReaderTapZone` reads.
    ///
    /// Same value, same rules, computed instead of collected: this used to be a
    /// `GeometryReader` behind every realized row feeding a preference tree on every
    /// frame. `ReaderTapZone` is unchanged — its page-turn arithmetic is a rule about
    /// where a finger landed, and it was never the thing that was slow.
    func visibleParagraphs() -> [ReaderTapZone.VisibleParagraph] {
        guard let view else { return [] }
        let top = view.standing
        let bottom = top + view.visibleHeight
        var result: [ReaderTapZone.VisibleParagraph] = []
        for chapter in placed where chapter.bottom > top && chapter.top < bottom {
            for frame in chapter.column.paragraphs(in: (top - chapter.top)..<(bottom - chapter.top)) {
                result.append(ReaderTapZone.VisibleParagraph(
                    chapterIndex: chapter.chapterIndex,
                    paragraph: frame.paragraph,
                    minY: chapter.top + frame.minY - top,
                    maxY: chapter.top + frame.maxY - top
                ))
            }
        }
        return result
    }

    /// Turns a page in the direction a tap asked for, by the rule `ReaderTapZone` states.
    func turnPage(_ zone: ReaderTapZone.Zone) {
        guard let view, let config else { return }
        // A previous-page tap with nothing above to move into would be a wall: the gate
        // that fetches the chapter above waits for upward movement, and here nothing
        // moves. The tap is itself that intent, so it asks directly; the next tap has
        // somewhere to go.
        if zone == .previous, view.standing <= 0 { config.onNeedsPrevious() }
        let began = CACurrentMediaTime()
        guard let destination = pageTurnDestination(zone) else {
            // A turn that decided there was nowhere to go. Worth a line of its own: the
            // reader's experience of it is a tap that did nothing, which is the same thing
            // they see when a turn lands short — and the two have different causes.
            trace.note(
                "turn dir=\(zone == .next ? "next" : "prev") nowhere "
                    + String(format: "below=%.0f", contentBelowReader)
            )
            if zone == .next { askForMoreIfNeeded() }
            return
        }
        // Animated, unlike a jump between chapters: this is the reader moving through
        // text they are reading, and a page that appears without moving gives them
        // nothing to tell it apart from a page that never turned.
        //
        // Except while the page is already moving on its own, where the animation cannot
        // survive: the driver sets an offset on the very next frame, which cancels it
        // part way and leaves the turn half made. An instant turn the reader can see the
        // end of beats an animated one they see the middle of.
        // `got` is the clamped destination rather than the offset read back, because the
        // turn is usually animated and has not arrived yet. It is also the exact quantity
        // the 2026-08-18 report was about: a `UIScrollView` refuses an offset past the
        // foot of its content without telling anybody, and a turn that lands short there
        // is the loaded text running out, not the layout drifting.
        let landed = view.clamped(destination)
        trace.note(
            "turn dir=\(zone == .next ? "next" : "prev") "
                + String(
                    format: "want=%.0f got=%.0f below=%.0f ms=%.0f",
                    destination, landed, contentBelowReader,
                    (CACurrentMediaTime() - began) * 1000
                )
        )
        // Said before the offset is set, not after: `setContentOffset` reports its first
        // frame synchronously, and a chapter that arrives on the back of that frame would
        // otherwise trim the window before anybody had been told a turn was in the air.
        //
        // Only when the page will actually travel. An animated scroll to where the reader
        // already is — the foot of the book, where `destination` is clamped back onto the
        // current offset — need never report that it finished, and a claim nothing
        // releases would hold the window open for the rest of the session. The failure
        // this fixes must not be swapped for a quieter one.
        let animated = !autoScroll.isRunning
        if animated, abs(landed - view.readingOffset) > Self.visibleTurn {
            config.onTurning(true)
        }
        view.setReadingOffset(destination, animated: animated)
    }

    /// The turn has arrived, or something took the page away from it.
    ///
    /// Both endings are the same answer to the only question anyone asks: there is no
    /// longer an offset in the air that was computed against a stack which may since have
    /// changed. Idempotent, because the two ways a turn can end are not exclusive — a
    /// finger dragging mid-animation cancels it *and* reports itself.
    func turnLanded() {
        config?.onTurning(false)
    }

    /// A move shorter than this is one the reader cannot see, which is the same to them
    /// as no move at all.
    ///
    /// Half a point because that is the coarsest grid a scroll view here can sit on: an
    /// offset lands on a whole device pixel, which is half a point at 2x and a third at
    /// 3x. A destination inside that of where the reader already is cannot be travelled
    /// to — the scroll view rounds it straight back — so this has to be a tolerance and
    /// not an equality. The dead end below is made entirely of that rounding.
    private static let visibleTurn: CGFloat = 0.5

    /// Where a page turn in this direction would land, in content coordinates.
    ///
    /// `ReaderTapZone` names a paragraph and the point of the window to line it up
    /// with, which was a `scrollTo` in the old renderer and is arithmetic here: for a
    /// paragraph of height `h` in a window of height `v`, an anchor of `a` puts its top
    /// `a * (v - h)` below the top of the screen. Separate from the move so the number
    /// can be asserted without a runloop to animate through.
    ///
    /// The window's own height is the answer when the aim does not move.
    ///
    /// Going on aims the last paragraph that *starts* on screen at the top of the
    /// window. For a paragraph taller than the window that is the same paragraph on
    /// every tap — nothing else begins inside the window — so once it has been put at
    /// the top the rule keeps naming the place it is already in. It does not name the
    /// reader's exact offset, which is why this was a trap rather than one wasted tap:
    /// the scroll view can only sit on a whole device pixel, so the paragraph's top
    /// stays a fraction of a point out of reach and the aim is *forward*, for ever.
    /// Measured, in a 700-point window: a 4267-point listing beginning at 117.79, a
    /// reader parked at 117.67, and every tap from the second onwards asking to go to
    /// 117.79 and arriving at 117.67. Reported as tapping to turn the page sometimes
    /// doing nothing, always inside a code block — which is the one paragraph that is
    /// reliably several windows tall, since `<pre>` is extracted whole.
    ///
    /// A window is not a second rule here but the first one where it still has meaning:
    /// the reader is at the top of a paragraph that fills the screen, and the next
    /// screenful of it is what going on has always meant.
    func pageTurnDestination(_ zone: ReaderTapZone.Zone) -> CGFloat? {
        guard let view, var destination = aimedTurn(zone, in: view) else { return nil }
        if abs(destination - view.standing) <= Self.visibleTurn {
            destination = view.standing
                + (zone == .next ? view.visibleHeight : -view.visibleHeight)
        }
        let travel = view.clamped(destination) - view.standing
        return (zone == .next ? travel : -travel) > Self.visibleTurn ? destination : nil
    }

    /// The turn `ReaderTapZone`'s rule asks for: a paragraph on screen, and the point of
    /// the window to line it up with.
    private func aimedTurn(_ zone: ReaderTapZone.Zone, in view: ReaderTextScrollView) -> CGFloat? {
        guard let scroll = ReaderTapZone.pageScroll(
            zone, over: visibleParagraphs(), viewport: view.visibleHeight
        ), let chapter = placed.first(where: { $0.chapterIndex == scroll.chapterIndex }),
           let frame = chapter.column.paragraphFrames.first(where: {
               $0.paragraph == scroll.paragraph
           })
        else { return nil }
        let height = frame.maxY - frame.minY
        return chapter.top + frame.minY - scroll.anchor.y * (view.visibleHeight - height)
    }

    // MARK: - Touching text

    /// What a point on the glass is over.
    func hit(_ point: CGPoint) -> (chapter: PlacedColumn, paragraph: Int)? {
        guard let view else { return nil }
        let inContent = point.y + view.readingOffset
        guard let chapter = chapter(atY: inContent) else { return nil }
        let inColumn = inContent - chapter.top
        guard let frame = chapter.column.paragraphFrames.first(where: {
            $0.minY <= inColumn && inColumn < $0.maxY
        }) else { return nil }
        return (chapter, frame.paragraph)
    }

    func handleTap(at point: CGPoint) {
        guard let config, let view, !pressLifting else { return }
        let hit = hit(point)
        // The chapter under the finger, which is not the same question as the paragraph
        // under it. An article's title has no `ParagraphFrame` — `buildParagraphFrames`
        // maps over the body's paragraph ranges and the title is composed before the
        // first of them — so `hit` is nil for a finger on the title and the link lookup
        // never ran. That is the whole of why tapping a title did nothing here while it
        // worked in the paginated renderer, which looks a link up over the page rather
        // than over a paragraph.
        let column = hit?.chapter ?? chapter(atY: point.y + view.readingOffset)
        let mark = hit.flatMap { hit in
            highlight(at: point, in: hit.chapter).map { (chapter: hit.chapter, mark: $0) }
        }
        let tap = ReaderTap(
            zone: ReaderTapZone.zone(
                at: point, in: CGSize(width: view.bounds.width, height: view.visibleHeight)
            ),
            chapterIndex: hit?.chapter.chapterIndex,
            paragraph: hit?.paragraph,
            highlight: mark?.mark,
            highlightText: mark.flatMap { $0.chapter.column.text.text(of: $0.mark) },
            link: column.flatMap { link(at: point, in: $0, paragraph: hit?.paragraph) }
        )
        guard config.onTap(tap) else { return }
        turnPage(tap.zone)
        // A page the reader turned to is a page they have not read yet.
        if pageClock.isRunning { pageClock.pageArrived() }
    }

    /// A long press picks out the word under the finger — see `ChapterText.word(at:)`.
    ///
    /// Only on a paragraph or the chapter's heading: a press in the air between two
    /// paragraphs is not a press on any word, and picking the nearest one would mark text
    /// the reader never pointed at.
    func handleLongPress(at point: CGPoint) {
        guard let config, let view,
              let chapter = hit(point)?.chapter ?? heading(at: point)
        else { return }
        pressHeld = true
        pressLifting = true
        let text = chapter.column.text
        let offset = chapter.column.offset(at: CGPoint(
            x: point.x - view.textInset, y: point.y + view.readingOffset - chapter.top
        ))
        guard let range = text.wordSelection(from: offset, to: offset),
              let mark = ReaderMark(siteChapterId: chapter.siteChapterId, range: range, in: text)
        else { return }
        config.onSelect(mark)
    }

    private func heading(at point: CGPoint) -> PlacedColumn? {
        guard let view else { return nil }
        let inContent = point.y + view.readingOffset
        guard let chapter = chapter(atY: inContent),
              let first = chapter.column.paragraphFrames.first,
              inContent - chapter.top < first.minY
        else { return nil }
        return chapter
    }

    /// The press's finger lifted, or the press was taken away.
    func pressEnded() {
        pressHeld = false
        // After the tap this same lift may arrive as, which is dispatched in the same
        // pass over the touch — see `pressLifting`.
        DispatchQueue.main.async { [weak self] in self?.pressLifting = false }
    }

    func handleTouch(down: Bool) {
        // The reader's own hand outranks the driver: a page being dragged while something
        // else also moves it is a page nobody is steering. Held rather than switched off,
        // so letting go carries on from where they left it.
        autoScroll.hold(down)
        pageClock.hold(down)
        config?.onTouch(down)
        // A press that turned into a drag was a scroll, not a question. The press fires on
        // time whatever the finger does next, so this is the only thing that can tell the
        // two apart: a drag has begun under the finger that pressed. A drag that begins
        // later leaves the passage alone — scrolling to where it should end, and taking
        // hold of the grip there, is how a passage longer than the screen is picked out.
        if down, pressHeld {
            pressHeld = false
            config?.onSelect(nil)
        }
    }

    // MARK: - Selecting text

    /// The passage picked out in one chapter, if it is this one: the grip being dragged
    /// if there is one, the passage the owner is asking about otherwise.
    private func selectedRange(in chapter: PlacedColumn) -> NSRange? {
        if let live {
            return live.siteChapterId == chapter.siteChapterId ? live.range : nil
        }
        guard let marked = config?.marked, marked.siteChapterId == chapter.siteChapterId
        else { return nil }
        return marked.range(in: chapter.column.text)
    }

    /// The two ends of a passage as carets, in the chapter's column coordinates.
    private func carets(of range: NSRange, in chapter: PlacedColumn) -> SelectionGrips.Carets? {
        let rects = chapter.column.rects(for: range)
        guard let first = rects.first, let last = rects.last else { return nil }
        return SelectionGrips.Carets(
            start: CGRect(x: first.minX, y: first.minY, width: 0, height: first.height),
            end: CGRect(x: last.maxX, y: last.minY, width: 0, height: last.height)
        )
    }

    /// Where the grips are, in the scroll view's own coordinates — which are the
    /// content's, since a scroll view's bounds origin is its offset.
    func gripCarets() -> SelectionGrips.Carets? {
        guard let view else { return nil }
        for chapter in placed {
            guard let range = selectedRange(in: chapter),
                  let carets = carets(of: range, in: chapter)
            else { continue }
            let shift = { (rect: CGRect?) in
                rect?.offsetBy(dx: view.textInset, dy: chapter.top)
            }
            return SelectionGrips.Carets(start: shift(carets.start), end: shift(carets.end))
        }
        return nil
    }

    /// A grip moved, to a point in the scroll view's own coordinates.
    ///
    /// Held to the chapter the passage is in: a highlight is a pair of anchors in one
    /// chapter, so a grip dragged past the chapter's edge stops at its first or last
    /// character — `ChapterColumn.offset(at:)` clamps there on its own.
    func dragGrip(_ end: SelectionGrips.End, to point: CGPoint, phase: SelectionGrips.Phase) {
        guard let config, let view else { return }
        if phase == .began {
            guard let chapter = placed.first(where: { selectedRange(in: $0) != nil }),
                  let range = selectedRange(in: chapter)
            else { return }
            live = LiveSelection(
                siteChapterId: chapter.siteChapterId,
                fixed: end == .start ? NSMaxRange(range) : range.location,
                range: range
            )
        }
        guard var drag = live, let fixed = drag.fixed,
              let chapter = placed.first(where: { $0.siteChapterId == drag.siteChapterId })
        else { return }
        let moving = chapter.column.offset(
            at: CGPoint(x: point.x - view.textInset, y: point.y - chapter.top), caret: true
        )
        // Nil is the grip meeting the other end, and keeps the last real passage.
        if let range = chapter.column.text.caretSelection(fixed: fixed, moving: moving) {
            drag.range = range
        }
        if phase == .ended {
            drag.fixed = nil
            if let mark = ReaderMark(
                siteChapterId: drag.siteChapterId, range: drag.range, in: chapter.column.text
            ) {
                config.onSelect(mark)
            }
        }
        live = drag
        view.redraw()
    }

    /// The stored highlight under a point, hit against the bands it is *drawn* in — the
    /// reader's own question, and the same rule the paginated renderer answers by.
    private func highlight(at point: CGPoint, in chapter: PlacedColumn) -> TextHighlight? {
        guard let config, let view else { return nil }
        let marks = config.highlights[chapter.siteChapterId] ?? []
        guard !marks.isEmpty else { return nil }
        let inColumn = CGPoint(
            x: point.x - view.textInset,
            y: point.y + view.readingOffset - chapter.top
        )
        let slack = (config.metrics.lineSpacing + config.metrics.paragraphSpacing) / 2
        return marks.first { mark in
            chapter.column.text.ranges(of: mark).contains { range in
                chapter.column.rects(for: range).contains {
                    $0.insetBy(dx: 0, dy: -slack).contains(inColumn)
                }
            }
        }
    }

    /// The link under a point, hit against the ink the same way a stored mark is.
    ///
    /// Narrowed to the tapped paragraph first: an article's links are a list over the
    /// whole chapter, and asking where each of them was drawn would be a layout question
    /// per link per tap. The paragraph under the finger is already known, and a link
    /// cannot cross one.
    ///
    /// Nil `paragraph` is a tap that landed on no paragraph at all, which is what the
    /// title is: composed ahead of the first paragraph range, so it has no frame to be
    /// found by. The span is then everything before the body — the title and its
    /// subtitle, carrying one link between them — so the narrowing this method exists
    /// for costs nothing on that path either.
    private func link(at point: CGPoint, in chapter: PlacedColumn, paragraph: Int?) -> URL? {
        guard let view, !chapter.column.text.links.isEmpty else { return nil }
        let ranges = chapter.column.text.paragraphRanges
        let span: NSRange
        if let paragraph {
            guard ranges.indices.contains(paragraph) else { return nil }
            span = ranges[paragraph]
        } else {
            // `first.location > 0` is the head being non-empty. A chapter whose text
            // starts at its first paragraph has no title to have been tapped.
            guard let first = ranges.first, first.location > 0 else { return nil }
            span = NSRange(location: 0, length: first.location)
        }
        let inColumn = CGPoint(
            x: point.x - view.textInset,
            y: point.y + view.readingOffset - chapter.top
        )
        for link in chapter.column.text.links
        where NSIntersectionRange(link.range, span).length > 0 {
            // A couple of words in the middle of a sentence is a smaller target than
            // anything else here that can be tapped, so the ink is given a little room —
            // but only a little, or the whole line becomes a link.
            let hit = chapter.column.rects(for: link.range).contains {
                $0.insetBy(dx: -4, dy: -4).contains(inColumn)
            }
            if hit { return link.url }
        }
        return nil
    }

    // MARK: - Drawing

    /// Draws the visible slice of every chapter it touches, plus their marks.
    func draw(_ visible: CGRect, in context: CGContext) {
        for chapter in placed where chapter.bottom > visible.minY && chapter.top < visible.maxY {
            let inColumn = CGRect(
                x: 0, y: visible.minY - chapter.top,
                width: visible.width, height: visible.height
            )
            context.saveGState()
            context.translateBy(x: 0, y: chapter.top - visible.minY)
            // Behind the glyphs, in that order: a band over the text would wash out the
            // words it is there to point at.
            for (rect, colour) in bands(of: chapter, in: inColumn) {
                colour.setFill()
                UIBezierPath(roundedRect: rect.insetBy(dx: 0, dy: 0.5), cornerRadius: 3).fill()
            }
            chapter.column.draw(inColumn, in: context)
            // Over the glyphs: a grip is something to take hold of, not a mark on the text.
            // Kept inside the column's width only — a knob above the top of the window is
            // one the reader has scrolled past, and pulling it down into view would put it
            // somewhere its passage is not.
            if let config, let range = selectedRange(in: chapter),
               let carets = carets(of: range, in: chapter) {
                SelectionGrips.draw(
                    carets, color: config.palette.foreground.uiColor,
                    keptInside: CGRect(
                        x: 0, y: -.greatestFiniteMagnitude / 4,
                        width: chapter.column.width, height: .greatestFiniteMagnitude / 2
                    ),
                    in: context
                )
            }
            context.restoreGState()
        }
    }

    /// The marked bands of one chapter that reach into the window.
    ///
    /// Filtered by paragraph extent before any layout is asked for: turning a mark into
    /// rects costs an `ensureLayout` and a segment enumeration, and this runs on every
    /// drawn frame. Almost every chapter has no marks at all, so the loop below usually
    /// does nothing.
    private func bands(of chapter: PlacedColumn, in visible: CGRect) -> [(CGRect, UIColor)] {
        guard let config else { return [] }
        var result: [(CGRect, UIColor)] = []
        let frames = chapter.column.paragraphFrames
        // Clamped rather than trusted, for the same reason `ChapterText.offset(for:)`
        // clamps: a mark can outlive the text it named when a chapter comes back from
        // the site shorter than it was.
        func reaches(_ from: Int, through to: Int) -> Bool {
            guard !frames.isEmpty else { return false }
            let first = frames[min(max(from, 0), frames.count - 1)]
            let last = frames[min(max(to, 0), frames.count - 1)]
            return last.maxY > visible.minY && first.minY < visible.maxY
        }
        for mark in config.highlights[chapter.siteChapterId] ?? []
        where reaches(mark.startParagraph, through: mark.endParagraph) {
            for range in chapter.column.text.ranges(of: mark) {
                for rect in chapter.column.rects(for: range) where rect.intersects(visible) {
                    result.append((rect, UIColor(config.palette.highlight)))
                }
            }
        }
        if let range = selectedRange(in: chapter) {
            for rect in chapter.column.rects(for: range) where rect.intersects(visible) {
                result.append((rect, UIColor(config.palette.selection)))
            }
        }
        // The sentence in the voice's mouth, in the same ink as the passage a question
        // is being asked about — both mean "this is the one the app is pointing at", and
        // a second colour for the second of them would be a palette entry every theme has
        // to answer for.
        if let sentence = config.speaking, let range = composedRange(of: sentence, in: chapter),
           reaches(sentence.paragraph, through: sentence.paragraph) {
            for rect in chapter.column.rects(for: range) where rect.intersects(visible) {
                result.append((rect, UIColor(config.palette.selection)))
            }
        }
        return result
    }

    /// Where a spoken sentence sits in one chapter's composed text.
    ///
    /// Nil unless it is this chapter's sentence and there is ink to put a band under: a
    /// heading is announced without being one of the chapter's paragraphs, so it names no
    /// range at all.
    ///
    /// Clamped to the paragraph, for the reason `ChapterText.offset(for:)` clamps. The
    /// voice reads the model's paragraphs and the column was composed from the same text,
    /// but those are two copies — and a chapter re-fetched between them can be shorter
    /// than the words being said.
    private func composedRange(of sentence: SpokenSentence, in chapter: PlacedColumn) -> NSRange? {
        guard !sentence.isTitle, chapter.siteChapterId == sentence.siteChapterId,
              chapter.column.text.paragraphRanges.indices.contains(sentence.paragraph)
        else { return nil }
        let paragraph = chapter.column.text.paragraphRanges[sentence.paragraph]
        let start = chapter.column.text.offset(for: sentence.anchor)
        let length = min(sentence.range.length, NSMaxRange(paragraph) - start)
        guard length > 0 else { return nil }
        return NSRange(location: start, length: length)
    }

    // MARK: - Accessibility

    /// One element per chapter heading and paragraph on screen, in reading order.
    ///
    /// Hand-built because a drawn column has no view tree for VoiceOver to walk — the
    /// scrolling reader is the default mode, and it had one `Text` per paragraph and one
    /// per heading before this. The identifier on a paragraph is the handle the walks
    /// hold (`reader.paragraph`), and the label is the paragraph itself, which is what
    /// `topParagraphLabel()` reads.
    ///
    /// The heading has no identifier, which is deliberate: `reader.chapterTitle` belongs
    /// to the floating capsule, and two elements answering to it would make either one
    /// unfindable. It is here at all because it belongs to no paragraph and so falls
    /// through everything else — and it is the only thing on screen that says which
    /// chapter a reader who scrolled into it has arrived in.
    func accessibilityElements(for container: UIView) -> [UIAccessibilityElement] {
        guard let view, let config else { return [] }
        let top = view.readingOffset
        let bottom = top + view.visibleHeight
        var result: [UIAccessibilityElement] = []
        for chapter in placed where chapter.bottom > top && chapter.top < bottom {
            guard let loaded = config.chapters.first(where: {
                $0.chapter.index == chapter.chapterIndex
            }) else { continue }
            // Everything above the first paragraph is the heading and the air under it.
            let headingHeight = chapter.column.paragraphFrames.first?.minY ?? chapter.height
            if chapter.top + headingHeight > top {
                result.append(element(
                    in: container, label: loaded.chapter.title, identifier: nil,
                    minY: chapter.top - top, height: headingHeight
                ))
            }
            let window = (top - chapter.top)..<(bottom - chapter.top)
            for frame in chapter.column.paragraphs(in: window)
            where loaded.paragraphs.indices.contains(frame.paragraph) {
                result.append(element(
                    in: container, label: loaded.paragraphs[frame.paragraph],
                    identifier: "reader.paragraph",
                    minY: chapter.top + frame.minY - top, height: frame.maxY - frame.minY
                ))
            }
        }
        return result
    }

    private func element(
        in container: UIView, label: String, identifier: String?,
        minY: CGFloat, height: CGFloat
    ) -> UIAccessibilityElement {
        let element = UIAccessibilityElement(accessibilityContainer: container)
        element.accessibilityLabel = label
        element.accessibilityIdentifier = identifier
        element.accessibilityTraits = .staticText
        element.accessibilityFrameInContainerSpace = CGRect(
            x: 0, y: minY, width: container.bounds.width, height: height
        )
        return element
    }
}
