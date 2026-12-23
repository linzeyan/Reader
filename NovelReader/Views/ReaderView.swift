import SwiftUI

/// The reader. Two renderers over one position model.
///
/// Scrolling is one continuous column across chapter boundaries; paginated reading
/// (`PaginatedChapterView`) lays a chapter out with TextKit 2 and turns pages. The
/// choice is `ReaderSettings.mode`, and both write the same `ReadingPosition`, so a
/// reader can switch mid-chapter — or bookmark in one mode and jump to it in the
/// other — and land in the same place.
///
/// All controls sit at the bottom of the screen: the app is meant to be usable
/// with one hand, and the top third of a modern iPhone is out of thumb reach.
struct ReaderView: View {
    let book: Book
    /// Where to open. A position rather than a chapter number, so continuing a book
    /// and jumping to a saved position are the same operation.
    let position: ReadingPosition

    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @State private var model: ReaderModel?
    @State private var showControls = false
    @State private var showCatalog = false
    @State private var previewing: Chapter?
    @State private var showSettings = false
    @State private var settings = ReaderSettings.shared
    /// Only read so that the theme that follows the system can answer which way it is
    /// following. `ReaderSettings` lives outside the view tree and has no traits of its
    /// own; this is where they are.
    @Environment(\.colorScheme) private var systemColorScheme
    /// The chapter a backwards page turn walked into, which has to open on its last
    /// page. Held as a chapter id rather than a flag so that a later jump to the same
    /// chapter from the catalog still opens at its start.
    @State private var openAtLastPage: String?
    /// Set when a forward page turn had nowhere left to go. The scrolling reader says
    /// the same thing at the foot of the last chapter; a page that simply refuses to
    /// turn, with nothing on screen, reads as a gesture the app missed.
    @State private var reachedEndOfBook = false
    /// What the scrolling reader's bar is asking about, if anything. The paginated
    /// renderer holds the same two questions itself, because the selection they are
    /// about is a range in text only it has laid out.
    @State private var markChoice: ScrollMarkChoice?
    /// Which half of the catalog sheet is showing. Decided when the sheet opens rather
    /// than remembered, because the right answer depends on the piece being read: an
    /// article with headings opens on its own outline, everything else on the list.
    @State private var catalogTab = CatalogTab.chapters
    /// A place inside the article on screen that the outline has asked for, held until
    /// whichever renderer is up has taken it. One state for both, because "put the reader
    /// here" is one intent — the two renderers differ only in how they honour it.
    @State private var outlineJump: TextAnchor?
    /// Whether the page is moving on its own right now.
    ///
    /// State for this session rather than a setting, unlike the speed it moves at: this is
    /// switched on for a stretch of reading and off again, and a book that reopened already
    /// scrolling would be one that started moving before the reader had looked at it.
    @State private var autoScrolling = false
    /// When the speed strip was last wanted: something started moving the page, the reader
    /// brought the chrome up over it, or they touched the slider. Nil is "not on screen".
    ///
    /// A moment rather than a flag, because what it answers is "how long ago" — and because
    /// `task(id:)` keyed on it restarts the wait every time it is restated, which is what
    /// makes a second touch of the slider buy another few seconds.
    @State private var paceAskedAt: Date?
    /// The voice was paused by the controls coming up, not by the reader — see
    /// `ReaderSettings.controlsPause`. Only a pause the controls made is one putting them
    /// away may undo, for `SpeechReader`'s phone-call reason: a reader who paused the voice
    /// themselves while the controls were up must not have it start again under them.
    @State private var speechHeld = false

    /// How long the speed strip stays after the last thing that asked for it.
    ///
    /// Long enough to reach for the slider, watch a line or two go past at the new speed
    /// and decide, and short enough that a reader who did not want it has it out of the
    /// way before it becomes part of the furniture.
    private static let paceLingers: TimeInterval = 10

    enum CatalogTab: Hashable {
        case outline
        case chapters
    }

    /// The colours in force, resolved here and handed to both renderers. Resolved once,
    /// in the one view that has both the setting and the system's own appearance, so the
    /// page, the text and the highlights cannot disagree about which theme is on.
    private var palette: ReaderPalette {
        settings.palette(theme: theme, systemIsDark: systemColorScheme == .dark)
    }

    /// The settings this book may answer for itself, resolved in the one view that knows
    /// which book is on screen. Everything below is handed the answers rather than the
    /// settings object — see `ReadingMetrics`.
    private var theme: ReaderSettings.Theme {
        settings.resolvedTheme(forBook: book.id, kind: book.kind)
    }

    private var metrics: ReadingMetrics {
        settings.metrics(forBook: book.id, kind: book.kind)
    }

    private var pageTurn: ReaderSettings.PageTurn {
        settings.resolvedPageTurn(forBook: book.id, kind: book.kind)
    }

    /// Whether moving on its own here means a page at a time rather than a glide.
    private var turnsPages: Bool {
        mode == .paginated || settings.autoAdvance == .pages
    }

    /// Whether the page is actually moving on its own: switched on, and not held by the
    /// controls. `autoScrolling` stays the reader's answer throughout, so the control and
    /// the speed strip go on saying it is on while the controls hold it.
    private var advancing: Bool {
        autoScrolling && !(settings.controlsPause && showControls)
    }

    var body: some View {
        #if DEBUG
        // Counted, not printed: this runs at frame rate whenever something in here
        // reads per-frame state, and telling "body is re-running" from "the container
        // is busy" is the first fork in every reader stall. See `ReaderProbe`.
        let _ = ReaderProbe.body()
        #endif
        // The same count, for the trace that ships — this is the fork on a device nobody
        // here can attach a probe to.
        let _ = env.trace.noteBody()
        ZStack {
            ReaderBackgroundView(background: palette.background).ignoresSafeArea()
            if let model {
                content(model)
            } else {
                ProgressView()
            }
        }
        // Nothing about the chevron, which the hidden bar takes off the screen anyway. What
        // this modifier decides is the edge swipe: UIKit will not pop a screen
        // interactively that has declared it has no way back, so claiming that is what
        // used to switch the gesture off — see `ReaderSettings.swipeToGoBack`.
        .navigationBarBackButtonHidden(!settings.swipeToGoBack)
        // Never, in either mode. A navigation bar that comes and goes changes the safe
        // area, and a changed safe area moves every line of text down while the reader is
        // looking at it; in paginated mode it also re-measures the page breaks. What the
        // bar used to carry now floats over the text instead — see `titleCapsule`.
        .toolbar(.hidden, for: .navigationBar)
        // Which is what takes the edge swipe away with it, so it is asked for back — see
        // `EdgeSwipeToGoBack`.
        .edgeSwipeGoesBack(settings.swipeToGoBack)
        .toolbar(.hidden, for: .tabBar)
        // With the controls, and only where that moves nothing — see `readerStatusBar`.
        .readerStatusBar(showingControls: showControls)
        .preferredColorScheme(settings.forcedColorScheme(for: theme))
        .overlay(alignment: .top) {
            if showControls, let model {
                ReaderTitleCapsule(model: model, fallbackTitle: book.shownName, script: metrics.script)
            }
        }
        .overlay(alignment: .bottom) {
            if showControls, let model {
                ReaderControlBar(
                    model: model,
                    // Nil where the edge swipe does this instead: two ways out is a
                    // sixth of the bar spent saying the same thing twice.
                    onBack: settings.swipeToGoBack ? nil : { dismiss() },
                    // In both renderers: a glide at a reading speed, or a page held for the
                    // interval the reader set — see `turnsPages`.
                    autoScrolling: $autoScrolling,
                    turnsPages: turnsPages,
                    // A voice the controls are holding is still on as far as the reader is
                    // concerned, the way a held page still is — and tapping it is them
                    // turning it off, which leaves it paused when the controls go.
                    speech: SpeechSwitch(
                        isSpeaking: env.speech.isSpeaking || speechHeld,
                        toggle: {
                            if speechHeld { speechHeld = false } else { toggleSpeech(model) }
                        }
                    ),
                    showCatalog: $showCatalog, showSettings: $showSettings,
                    arrangement: settings.resolvedToolbar(forBook: book.id, kind: book.kind)
                )
            }
        }
        // The speed, for as long as somebody is setting it and no longer.
        //
        // Three conditions, and each of them is a way the strip used to overstay. Only
        // alongside the controls: a reader who has put the chrome away is watching the
        // text. Only while something is actually moving the page — a voice the reader
        // paused is not reading to them, whatever the sentence still in its mouth says.
        // And only for a while after it was last asked for, because a speed is set once
        // and then read at: a slider that stays is a slider covering the book.
        //
        // One strip for the two of them because they are never both on — see
        // `startListening` — and because two stacked sliders over the foot of the page
        // would be the chrome finally covering the book.
        .overlay(alignment: .bottom) {
            if showControls, paceAskedAt != nil {
                if voiceIsReadingThisBook || speechHeld, let model {
                    SpeechBar(
                        settings: settings,
                        sleepsAt: Binding(
                            get: { env.speech.sleepsAt },
                            set: { env.speech.sleepsAt = $0 }
                        ),
                        stopsAtWhatIsDownloaded: listeningRunsOutOfDownloads(model),
                        onPace: { env.speech.setPace($0) },
                        onTouched: { paceAskedAt = .now }
                    )
                } else if autoScrolling {
                    AutoScrollBar(
                        settings: settings, turnsPages: turnsPages,
                        onTouched: { paceAskedAt = .now }
                    )
                }
            }
        }
        // Takes the strip away once the reader has stopped adjusting. Keyed on the moment
        // itself, so every touch of the slider starts the wait over.
        .task(id: paceAskedAt) { await letThePaceStripGo() }
        .animation(.snappy(duration: 0.2), value: showControls)
        .animation(.snappy(duration: 0.2), value: autoScrolling)
        .animation(.snappy(duration: 0.2), value: paceAskedAt)
        .sheet(isPresented: $showCatalog) {
            catalogSheet
                // Which tab is right depends on what is being read, and that can change
                // between two openings of the same sheet — so it is decided here, on
                // presentation, rather than remembered from last time.
                .task { catalogTab = outlineEntries.isEmpty ? .chapters : .outline }
        }
        .sheet(isPresented: $showSettings) {
            ReaderSettingsSheet(settings: settings, book: book)
                // Half height, and not resizable to full: every control in here
                // changes how the page behind it looks, and a sheet that covers
                // the page hides the only thing worth looking at while adjusting.
                .presentationDetents([.medium])
        }
        .task {
            #if DEBUG
            ReaderProbe.start()
            #endif
            guard model == nil else { return }
            let created = ReaderModel(book: book, env: env)
            model = created
            // What a sample says while there is a reader to say it about. Installed
            // against the model rather than the view's `@State`, which a closure made
            // here would have captured while it was still nil; weak, so that recording
            // being left on cannot be what keeps a closed book in memory.
            env.trace.watch("reader") { [weak created] in
                guard let created else { return nil }
                return "loaded=\(created.loaded.count)"
            }
            await created.start(at: position)
            #if DEBUG
            // Test-only: grow the loaded window to what hours of continuous reading
            // accumulate, without spending test time scrolling there. Read from the
            // defaults argument domain like the other test switches, and zero for
            // everyone else. The chapters arrive through the same `loadNext` path a
            // real session grows by, so the state is the real state, not a mock of
            // it. See `ReaderLongSessionTapTests`.
            let stressChapters = UserDefaults.standard.integer(forKey: "reader.stressPreload")
            // The window the walk is asking for, which is the whole point of the switch:
            // left at its own reach the routine trim would hand every chapter back as
            // fast as this loop loaded it, and the inflated session would never inflate.
            if stressChapters > 0 { created.loadedReach = stressChapters }
            while created.loaded.count < stressChapters, created.hasMore {
                let before = created.loaded.count
                await created.loadNext()
                // A chapter that will not load would hold this loop forever; the
                // walk is better served by whatever did load than by no reader.
                guard created.loaded.count > before else { break }
            }
            #endif
        }
        // Switching to the scrolling renderer builds a fresh scroll view, which starts
        // at the top of whatever is loaded. The target it is re-aimed with is applied
        // as soon as the chapter it names has a laid-out column, so it can be stated
        // here rather than a runloop turn later.
        // Watched through `mode` rather than `settings.mode`: a book reading in one of its
        // own is not affected by the default changing, and re-aiming it would move a reader
        // who is not looking at anything that moved.
        .onChange(of: mode) { _, mode in retargetOnModeChange(mode) }
        // The only thing this screen holds that is worth giving back, and the only
        // place that knows which chapters the reader still needs. Scoped to the reader
        // being on screen, which is exactly when there are chapters to give back.
        .onReceive(
            NotificationCenter.default.publisher(
                for: UIApplication.didReceiveMemoryWarningNotification
            )
        ) { _ in
            // Down to the reader's own chapter and its neighbours, which is a long way
            // past what `trimLoadedWindow` keeps: under real pressure the trade is
            // everything for staying alive.
            model?.dropDistantChapters(keeping: 1)
        }
        // Applied on the way in *and* on the toggle: set only in `onAppear`, turning
        // the setting off mid-session changed nothing until the reader was left and
        // re-entered — invisible exactly when someone worried about battery flips it.
        .onChange(of: settings.keepScreenOn) { _, keepOn in
            ScreenWake.hold(keepOn: keepOn, autoScrolling: autoScrolling, trace: env.trace)
        }
        // A page moving on its own is the only reading this app does with no touches in
        // it, so it is the only one the system would lock the screen in the middle of —
        // whatever the reader answered about keeping it awake in general.
        //
        // Not listening, which is the opposite case: a locked screen is where that is
        // meant to end up, and holding the screen awake for it would burn a battery on a
        // phone in a pocket.
        .onChange(of: autoScrolling) { _, moving in
            ScreenWake.hold(
                keepOn: settings.keepScreenOn, autoScrolling: moving, trace: env.trace
            )
            // Two things moving one page is a page nobody is steering. The reader asked
            // for this one, so the voice is the one that gives way — for good, not until
            // the controls go.
            if moving {
                speechHeld = false
                env.speech.pause()
            }
            // A speed is worth offering the moment there is something moving at it, and
            // worth taking away the moment there is not.
            paceAskedAt = moving ? .now : nil
        }
        // The same two moments for the voice, and it is watched rather than set where the
        // control is tapped because listening starts and stops in more places than that
        // one: a remote button, a phone call, the sleep timer, the end of the book.
        //
        // A voice the controls paused keeps its strip: the controls are up, and the speed
        // is one of the things a reader brings them up to change. A voice that starts
        // reading again by any other road — the lock screen, a tap — is no longer held.
        .onChange(of: voiceIsReadingThisBook) { _, reading in
            if reading { speechHeld = false }
            paceAskedAt = reading || speechHeld ? .now : nil
        }
        // Bringing the chrome up over a page that is already moving is how a reader asks
        // for the slider back, and the only way back to it that does not go through
        // stopping the thing they want to adjust.
        .onChange(of: showControls) { _, shown in
            holdSpeechForControls(shown)
            guard shown, autoScrolling || voiceIsReadingThisBook || speechHeld else { return }
            paceAskedAt = .now
        }
        .onAppear {
            ScreenWake.hold(
                keepOn: settings.keepScreenOn, autoScrolling: autoScrolling, trace: env.trace
            )
        }
        .onDisappear {
            env.trace.stopWatching("reader")
            ScreenWake.release(trace: env.trace)
            model?.stopReading()
            // Listening ends with the book it is in. The voice is owned outside this
            // screen so that a locked phone goes on reading — not so that a reader who
            // walked back to the shelf is read to by a book they have closed.
            env.speech.stop()
            #if DEBUG
            ReaderProbe.stop()
            #endif
        }
        // The position has to be on disk before the process can be taken away, and a
        // suspended app is killed without being told. `.inactive` rather than
        // `.background` alone: it is the phase that arrives while the app is still
        // running, and writing a row is cheap enough to do for a pulled-down
        // notification centre that turns out to be nothing.
        .onChange(of: scenePhase) { _, phase in
            guard phase != .active else {
                // Coming back to a book that has been read to while nobody was looking:
                // the page is where the eye left it and the voice is chapters on. The
                // anchor the voice has been writing all along is where the reader
                // actually is, so this is the same restatement a mode switch makes.
                if isListening { model?.retarget() }
                return
            }
            model?.persistProgress()
            // A drag the app was taken away from mid-gesture never ends, and a finger
            // the reader believes is still down would hold back every later chapter it
            // is asked for. Leaving is as good as lifting.
            model?.touch(down: false)
        }
    }

    /// Switching to the scrolling renderer aims it at where the paginated one left the
    /// reader. Both write the same `ReadingPosition`, so this is a restatement rather
    /// than a conversion.
    private func retargetOnModeChange(_ mode: ReaderSettings.Mode) {
        // A question about a passage belongs to the renderer that asked it: the
        // paginated one is about to ask its own, over text it has laid out itself.
        markChoice = nil
        // The voice and the self-moving page are carried across rather than switched off.
        // Both renderers answer them now and both write the same position — so a book
        // being read aloud goes on being read aloud from the same sentence, and a page
        // moving on its own goes on moving in whichever way the new renderer moves.
        guard mode == .scroll else { return }
        model?.retarget()
    }

    /// Whether the voice is reading *this* book right now — which is not the same question
    /// as `isListening`, and the difference is the whole of what the speed strip is for: a
    /// reader who pressed pause has stopped listening, and a slider left over the page
    /// afterwards is a control for something that is not happening.
    private var voiceIsReadingThisBook: Bool { isListening && env.speech.isSpeaking }

    /// Waits out the strip's welcome and takes it away.
    private func letThePaceStripGo() async {
        guard paceAskedAt != nil else { return }
        do { try await Task.sleep(for: .seconds(Self.paceLingers)) } catch { return }
        guard !Task.isCancelled else { return }
        paceAskedAt = nil
    }

    /// Whether the voice is in this book, reading or stopped mid-sentence.
    ///
    /// Not `isSpeaking`: the pace slider belongs to a reader who has paused as much as to
    /// one who is listening, and a strip that vanished on pause would be one they have to
    /// start the voice again to reach.
    private var isListening: Bool {
        env.speech.book?.id == book.id && env.speech.state != .idle
    }

    /// Whether listening is about to reach text that is not on this device.
    ///
    /// The chapter after this one, and not the whole of what is left: a book being read
    /// online is almost never downloaded to its end, so warning about that would be a
    /// notice under every listening session anybody ever starts. What is worth saying is
    /// that the voice is about to stop — and while the phone is locked, an undownloaded
    /// chapter is where it stops.
    private func listeningRunsOutOfDownloads(_ model: ReaderModel) -> Bool {
        let next = model.currentChapterIndex + 1
        guard model.chapters.indices.contains(next) else { return false }
        return model.chapters[next].downloadedAt == nil
    }

    /// The listening control's one action.
    ///
    /// Three states behind two glyphs: not reading this book, reading it, and paused.
    /// Resuming is not starting — it carries on from the sentence the reader stopped in,
    /// which is why pausing does not simply throw the voice away and start again from
    /// wherever the page happens to be.
    private func toggleSpeech(_ model: ReaderModel) {
        switch env.speech.state {
        case .speaking: env.speech.pause()
        case .paused where isListening: env.speech.resume()
        case .paused, .idle: startListening(model)
        }
    }

    /// Pauses the voice while the controls are up and resumes it when they go — see
    /// `ReaderSettings.controlsPause`. The page moving on its own needs nothing like this:
    /// `advancing` is read straight off the two values.
    private func holdSpeechForControls(_ shown: Bool) {
        if shown {
            guard settings.controlsPause, voiceIsReadingThisBook else { return }
            // Before the pause, so the strip's handler sees a held voice and keeps it.
            speechHeld = true
            env.speech.pause()
        } else if speechHeld {
            speechHeld = false
            if isListening, env.speech.state == .paused { env.speech.resume() }
        }
    }

    private func startListening(_ model: ReaderModel) {
        // See `onChange(of: autoScrolling)` — one page, one thing moving it.
        autoScrolling = false
        let script = metrics.script
        env.speech.start(SpeechSession(
            book: SpeechBook(
                id: book.id,
                title: book.shownName,
                cover: env.coverFiles.has(book) ? env.coverFiles.fileURL(for: book) : nil
            ),
            chapterIndex: model.currentChapterIndex,
            anchor: model.currentAnchor,
            script: script,
            pace: settings.speechPace,
            voices: settings.speechVoices,
            supply: { [weak model] index in
                guard let model else { return nil }
                if let loaded = model.loaded.first(where: { $0.chapter.index == index }) {
                    return spokenSentences(of: loaded, script: script)
                }
                // The voice has read to the foot of what is loaded. This is the same ask
                // the page makes as it nears it — and it is the reason listening can
                // outrun the eye at all: nothing else would pull the next chapter in for
                // a reader who has put the phone down.
                guard model.canLoadNext, model.loaded.last?.chapter.index == index - 1 else {
                    return nil
                }
                await model.loadNext()
                return model.loaded.first(where: { $0.chapter.index == index })
                    .map { spokenSentences(of: $0, script: script) }
            },
            note: { [weak model] sentence in
                model?.noteSpoken(chapterIndex: sentence.chapterIndex, anchor: sentence.anchor)
            }
        ))
    }

    // MARK: - Text

    /// How this book is turned: its own answer where the reader gave it one, theirs
    /// otherwise. See `ReaderSettings.resolvedMode(forBook:)`.
    private var mode: ReaderSettings.Mode {
        settings.resolvedMode(forBook: book.id, kind: book.kind)
    }

    @ViewBuilder
    private func content(_ model: ReaderModel) -> some View {
        switch mode {
        case .scroll: scrollingText(model)
        case .paginated: pagedText(model)
        }
    }

    @ViewBuilder
    private func scrollingText(_ model: ReaderModel) -> some View {
        if model.loaded.isEmpty {
            // Nothing to draw, and the one moment a failure has to own the whole
            // screen: this reader hides the navigation bar, so the only way off it is
            // the control bar — which is summoned by a tap *on the text*, and there is
            // none. A site demanding verification lands the reader here every time.
            if model.isLoading {
                ProgressView()
            } else if let error = model.error {
                failure(error, model: model)
            } else {
                Text("reader.end").font(.footnote).foregroundStyle(.secondary)
            }
        } else {
            ReaderScrollingText(
                chapters: model.loaded,
                metrics: metrics,
                palette: palette,
                // `.inactive` is still on screen: a pulled-down notification centre leaves
                // the page in view, and a change made then has to be seen.
                isOnScreen: scenePhase != .background,
                highlights: model.highlightsByChapter,
                marked: markChoice.flatMap(\.beingMarked),
                // The outline's jump goes first: it names a place inside the chapter on
                // screen, so it is always the more recent of the two asks — a model
                // target that is still set is the landing this reader already made.
                target: outlineTarget(model) ?? model.scrollTarget,
                footer: model.isLoading ? .loading : (model.hasMore ? .none : .endOfBook),
                onPlaceChange: { model.notePlace($0) },
                // Guarded here rather than inside the model: these are asked on every
                // scrolled frame the reader spends inside the prefetch lead, and
                // parked at the end of the book that would be a task per frame to find
                // out there is nothing to do.
                onNeedsNext: {
                    guard model.canLoadNext, let last = model.loaded.last else { return }
                    Task { await model.loadNextIfLast(after: last.chapter.index) }
                },
                onNeedsPrevious: {
                    guard model.canLoadPrevious, let first = model.loaded.first else { return }
                    Task { await model.loadPrevious(before: first.chapter.index) }
                },
                // Unguarded, unlike the two above: this one is cheap when there is
                // nothing to do — it sets a flag and returns unless a wall is waiting —
                // and the flag is the thing that has to be true by the time the retry it
                // may start comes back.
                onRanOut: { Task { await model.ranOutOfText() } },
                onTouch: { down in
                    model.touch(down: down)
                    // Scrolling away from a mark the reader tapped is leaving it alone. A
                    // passage being picked out is not put away by a scroll — the reader
                    // may be scrolling to where it should end; the renderer withdraws
                    // the one press that turned into a scroll itself (`onSelect(nil)`).
                    if down, case .remove = markChoice { markChoice = nil }
                },
                onTurning: { model.turning($0) },
                onTap: { handleTap($0, model: model) },
                onSelect: { markChoice = $0.map(ScrollMarkChoice.mark) },
                onTargetReached: {
                    outlineJump = nil
                    model.clearScrollTarget()
                },
                autoScroll: advancing && !turnsPages
                    ? settings.autoScrollPace.pointsPerSecond(lineHeight: metrics.lineHeight)
                    : 0,
                autoTurn: advancing && turnsPages ? settings.autoTurnInterval : nil,
                onAutoScrollEnded: { autoScrolling = false },
                // Only what is being said *in this book*. The voice outlives this screen
                // — see `SpeechReader` — so a reader who left one book listening and
                // opened another would otherwise find a sentence of the first picked out
                // somewhere in the second. And only while it is being said: the band is
                // drawn in the selection's ink, so on a paused book it reads as text the
                // reader selected and did not.
                speaking: isListening && env.speech.isSpeaking ? env.speech.current : nil,
                trace: env.trace
            )
            .overlay(alignment: .bottom) { markBar(model) }
            .overlay(alignment: .bottom) { loadFailure(model) }
            .animation(.snappy(duration: 0.18), value: markChoice)
        }
    }

    /// The outline's jump, in the shape the scrolling renderer already takes one.
    ///
    /// Always inside the chapter on screen: the outline lists the headings of the piece
    /// being read and nothing else, so there is no chapter to load first.
    private func outlineTarget(_ model: ReaderModel) -> ReaderModel.ScrollTarget? {
        outlineJump.map {
            ReaderModel.ScrollTarget(chapterIndex: model.currentChapterIndex, anchor: $0)
        }
    }

    /// A chapter that would not load, floated over the text the reader still has.
    ///
    /// Over rather than under, unlike the notice this replaces. It carries the only way
    /// off this screen — see `failure(_:model:)` — and a way out the reader has to
    /// scroll to the foot of the loaded text to find is one they will not find.
    @ViewBuilder
    private func loadFailure(_ model: ReaderModel) -> some View {
        if let error = model.error {
            failure(error, model: model)
                .padding(.vertical, 12)
                .background(.bar, in: .rect(cornerRadius: 18))
                .padding(.horizontal, 12)
                // Clear of the control bar's own resting place, so the two never stack
                // on top of each other.
                .padding(.bottom, 72)
                .transition(.opacity)
        }
    }

    /// Every tap in the scrolling reader ends up here.
    ///
    /// The order is the point. The paragraph under the finger speaks first: a marked
    /// paragraph answers the tap that lands on it, the same way a marked passage answers
    /// one on the page — the reader put the mark there, and a mark that ignores being
    /// touched can only be undone from another screen. Then any question waiting on
    /// screen — a tap is how the reader says no to it, and it must not also turn a page.
    /// Then, only for readers who asked for it, the zones; for everyone else a tap means
    /// what it has always meant here.
    ///
    /// - Returns: whether the tap should go on to turn a page.
    private func handleTap(_ tap: ReaderTap, model: ReaderModel) -> Bool {
        // The mark under the finger, hit against the bands it is drawn in — see
        // `ReaderScrollCoordinator.highlight(at:in:)`, which is also the rule the
        // paginated renderer answers by. (The lift of a long press never gets here: the
        // renderer swallows it, so a word just picked out is not put away by its own
        // finger leaving the glass.)
        if markChoice == nil, let stored = tap.highlight {
            markChoice = .remove(stored, text: tap.highlightText)
            return false
        }
        if markChoice != nil {
            markChoice = nil
            return false
        }
        // After the open question and before the zones. A tap is how the reader says no
        // to a bar that is asking them something, and that must keep working over a
        // sentence that happens to have a link in it — but everywhere else, a link under
        // the finger is what the finger came for.
        if let link = tap.link {
            openURL(link)
            return false
        }
        // The middle band is the controls however pages are turned, and so is every other
        // band for a reader who turns them by swiping: a tap has to reach the control bar
        // from somewhere, and this renderer's somewhere used to be anywhere.
        guard pageTurn.turnsOnTap, tap.zone != .controls else {
            showControls.toggle()
            return false
        }
        return true
    }

    /// The paginated renderer, and the plumbing that keeps it inside the existing
    /// chapter machinery: turning off either end is a `ReaderModel.jump`, which is the
    /// same call the catalog and the chapter buttons make, so read-ahead and progress
    /// need no second implementation.
    @ViewBuilder
    private func pagedText(_ model: ReaderModel) -> some View {
        if let current = model.currentLoadedChapter {
            PaginatedChapterView(
                title: current.chapter.title,
                subtitle: current.subtitle,
                titleLink: current.titleLink,
                blocks: current.blocks,
                imageDirectory: current.imageDirectory,
                chapterKey: current.chapter.id,
                metrics: metrics,
                landing: openAtLastPage == current.chapter.id
                    ? .lastPage : .anchor(model.currentAnchor),
                jumpTo: outlineJump,
                onJumped: { outlineJump = nil },
                palette: palette,
                highlights: model.highlights(inChapter: current.chapter.siteChapterId),
                edgeGoesBack: settings.swipeToGoBack,
                pageTurn: pageTurn,
                autoTurn: advancing ? settings.autoTurnInterval : nil,
                // Only what is being said *in this chapter*: the page draws one chapter at
                // a time, and a voice that has read on into the next one moves this
                // renderer by changing which chapter that is — see `ReaderModel.noteSpoken`.
                // Not while paused, for the scrolling renderer's reason above.
                speaking: isListening && env.speech.isSpeaking
                    ? env.speech.current.flatMap {
                        $0.chapterIndex == current.chapter.index ? $0 : nil
                    }
                    : nil,
                onAnchorChange: { anchor, fraction in
                    openAtLastPage = nil
                    // Any page that does turn answers the question the notice asked.
                    reachedEndOfBook = false
                    model.notePage(
                        chapterIndex: current.chapter.index, anchor: anchor, fraction: fraction
                    )
                },
                onTapCenter: { showControls.toggle() },
                onTurnPast: { edge in turnChapter(past: edge, model: model) },
                onHighlight: { selection in
                    model.addHighlight(
                        siteChapterId: current.chapter.siteChapterId, selection: selection
                    )
                },
                onRemoveHighlight: { model.removeHighlight($0) }
            )
            .overlay(alignment: .bottom) {
                if reachedEndOfBook {
                    Text("reader.end")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.bar, in: .capsule)
                        // Clear of the control bar's own resting place, so the two
                        // never stack on top of each other.
                        .padding(.bottom, 72)
                        .transition(.opacity)
                }
            }
            // The same floating panel the scrolling reader shows, for the same reason it
            // shows it: until the control bar could ask for a re-read, every failure this
            // renderer could produce arrived with an empty page and owned the screen
            // below. A reload asked for over a page that is drawn and readable is the
            // first one that must not take it away — and the first that would otherwise
            // have failed in silence.
            .overlay(alignment: .bottom) { loadFailure(model) }
            .animation(.default, value: reachedEndOfBook)
        } else if model.isLoading {
            ProgressView()
        } else if let error = model.error {
            failure(error, model: model)
        } else {
            Text("reader.end").font(.footnote).foregroundStyle(.secondary)
        }
    }

    /// A page turn that ran off the end of a chapter continues into the next one, and
    /// off the start into the end of the previous one — the paginated equivalent of the
    /// scrolling reader's text simply carrying on.
    private func turnChapter(past edge: PageEdge, model: ReaderModel) {
        let target = model.currentChapterIndex + (edge == .end ? 1 : -1)
        guard model.chapters.indices.contains(target) else {
            // Only the end of the book is worth saying. Turning back from page one of
            // chapter one is a page that was never there, not a place to arrive at.
            reachedEndOfBook = edge == .end
            // A page that turns itself has run out of book, which is the paginated
            // renderer's version of the scrolling one running aground: a switch left on
            // over a page that cannot turn is a control lying about what it is doing.
            if edge == .end { autoScrolling = false }
            return
        }
        reachedEndOfBook = false
        openAtLastPage = edge == .start ? model.chapters[target].id : nil
        Task { await model.jump(toChapterAt: target) }
    }

    // MARK: - Marks while scrolling

    /// What the scrolling reader's bar is asking about.
    ///
    /// One value with two cases rather than two optionals: the bar can only ever ask one
    /// question, and a pair of states that must never both be set is a state machine
    /// spelled wrong.
    private enum ScrollMarkChoice: Equatable {
        /// A passage the reader picked out, waiting to become a mark or be copied.
        case mark(ReaderMark)
        /// A tap landed on a stored mark, which is waiting to be removed or copied. The
        /// text rides along because only the renderer holds the composed chapter.
        case remove(TextHighlight, text: String?)

        var siteChapterId: String {
            switch self {
            case .mark(let mark): return mark.siteChapterId
            case .remove(let highlight, _): return highlight.siteChapterId
            }
        }

        /// The passage to draw picked out, when the open question is about marking one.
        var beingMarked: ReaderMark? {
            guard case .mark(let mark) = self else { return nil }
            return mark
        }
    }

    /// The bar that asks about the passage, drawn only while the chapter it belongs to
    /// is still on screen: a jump from the catalog replaces what is loaded, and a bar
    /// left over from the chapter before would offer to mark text nobody can see.
    @ViewBuilder
    private func markBar(_ model: ReaderModel) -> some View {
        if let choice = markChoice,
           model.loaded.contains(where: { $0.chapter.siteChapterId == choice.siteChapterId }) {
            switch choice {
            case .mark(let mark):
                MarkActionBar(
                    title: "reader.highlight.add", icon: "highlighter", text: mark.text,
                    confirm: mark.selection.map { selection in
                        {
                            model.addHighlight(siteChapterId: mark.siteChapterId, selection: selection)
                            markChoice = nil
                        }
                    }
                ) {
                    markChoice = nil
                }
            case .remove(let highlight, let text):
                MarkActionBar(title: "reader.highlight.remove", icon: "trash", text: text) {
                    model.removeHighlight(highlight)
                    markChoice = nil
                } cancel: {
                    markChoice = nil
                }
            }
        }
    }

    /// What either renderer shows when a chapter will not load: what went wrong, another
    /// go at it, and a way out.
    ///
    /// The way out is the part that was missing. This screen hides the navigation bar and
    /// the back button with it, so the only way off it is the floating control bar — and
    /// the control bar is summoned by a tap *on the text*, which a chapter that failed to
    /// load does not have. A site demanding verification lands the reader here every time,
    /// including straight after they have passed it, and until this button existed the
    /// only way off the screen was to kill the app.
    private func failure(_ message: String, model: ReaderModel) -> some View {
        VStack(spacing: 12) {
            Text(message)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            HStack(spacing: 12) {
                Button("common.back") { dismiss() }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("reader.failure.back")
                if let original = model.currentArticleURL {
                    Button("reader.openOriginal") { openURL(original) }
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("reader.failure.openOriginal")
                }
                // Fetching the page *is* the retry for an article the publisher
                // summarised to nothing: there is nothing in the feed to ask for again,
                // so the ordinary retry button stood there promising an action it could
                // not perform. The piece is at the address the entry links to, and the
                // same extractor reads it — so this ends with the article in the reader,
                // downloaded, rather than handing the reader to a browser.
                if model.summaryOnlyArticle != nil {
                    Button("reader.fetchFullText") { Task { await model.fetchFullText() } }
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("reader.fetchFullText")
                } else {
                    Button("reader.retry") { Task { await model.retry() } }
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("reader.retry")
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 20)
    }

    // MARK: - Controls

    /// The same order the book's own catalog screen is in — one book, one direction.
    /// A reader who put a serial newest-first is not asking for that only when they
    /// arrive from the shelf.
    private var catalogChapters: [Chapter] {
        let all = model?.chapters ?? []
        return env.librarySettings.isCatalogDescending(bookId: book.id, kind: book.kind)
            ? Array(all.reversed())
            : all
    }

    /// The headings of the piece on screen, which is what the sheet's first tab lists.
    private var outlineEntries: [ReaderModel.LoadedChapter.OutlineEntry] {
        model?.currentLoadedChapter?.outline ?? []
    }

    /// The sheet the control bar's list button opens.
    ///
    /// Two things under one button, and the reason is that "where am I" has two answers
    /// for an article and one for a chapter. A novel chapter is a flat run of prose whose
    /// only structure is the book's catalog; a linked post is a piece with headings of its
    /// own, and jumping inside it is what a reader of one actually wants — while the list
    /// of the feed's other articles is still one tap away rather than behind a dismissal.
    private var catalogSheet: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if !outlineEntries.isEmpty {
                    Picker("", selection: $catalogTab) {
                        Text("reader.outline").tag(CatalogTab.outline)
                        Text(book.kind == .feed ? "reader.articles" : "reader.catalog")
                            .tag(CatalogTab.chapters)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .padding(.horizontal)
                    .padding(.vertical, 8)
                    .accessibilityIdentifier("reader.catalog.tabs")
                }
                if catalogTab == .outline, !outlineEntries.isEmpty {
                    outlineList
                } else {
                    chapterList
                }
            }
            .navigationTitle(book.kind == .feed ? "reader.articles" : "reader.catalog")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("common.done") { showCatalog = false }
                }
            }
        }
    }

    /// The piece's headings, indented by the level the publisher gave them.
    ///
    /// Relative to the shallowest heading present, not to `h1`: a great many posts start
    /// their sections at `h2` or `h3`, and indenting against an absolute level would push
    /// the whole outline of those articles across the sheet for no reason a reader can see.
    private var outlineList: some View {
        let shallowest = outlineEntries.map(\.level).min() ?? 1
        return List(outlineEntries) { entry in
            Button {
                showCatalog = false
                outlineJump = TextAnchor(paragraph: entry.paragraph, characterOffset: 0)
            } label: {
                Text(entry.title)
                    .font(entry.level <= shallowest ? .body : .callout)
                    .foregroundStyle(entry.level <= shallowest ? .primary : .secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, CGFloat(entry.level - shallowest) * 16)
            }
            .tint(.primary)
            .accessibilityIdentifier("reader.outline.entry")
        }
    }

    private var chapterList: some View {
        ScrollViewReader { proxy in
            // Hoisted out of the row builder, like the other two screens that draw
            // `ChapterRow` — touching it per row makes drawing a thirteen-hundred-
            // chapter list quadratic (see `BookDetailView`).
            let lastReadIndex = book.lastReadIndex(in: model?.chapters ?? [])
            List(catalogChapters) { chapter in
                HStack {
                    // Against the position the book was opened with, deliberately —
                    // see `Chapter.isNew`, which explains why chapters read in this
                    // session keep their marker until the reader leaves.
                    ChapterRow(
                        chapter: chapter,
                        isMarked: chapter.isMarked(
                            for: book.kind, lastReadIndex: lastReadIndex
                        ),
                        kind: book.kind
                    )
                    if chapter.index == model?.currentChapterIndex {
                        Image(systemName: "chevron.right").font(.caption)
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture {
                    showCatalog = false
                    Task { await model?.jump(toChapterAt: chapter.index) }
                }
                .accessibilityElement(children: .combine)
                .previewsChapter(chapter, of: book, in: $previewing)
                .accessibilityAddTraits(.isButton)
                .swipeActions(edge: .leading) {
                    if let link = chapter.webURL { CopyChapterLinkButton(link: link) }
                }
            }
            .sheet(item: $previewing) { ChapterPreview(book: book, chapter: $0) }
            // Opens where the reader is, not at chapter one. A catalog of thirteen
            // hundred chapters that always starts at the top is a scroll the reader
            // has to make every single time to find out where they already are.
            // Centred rather than at the top, so the chapters either side of it —
            // the ones worth going back to — come with it.
            //
            // In `task` because it runs after the first render: `scrollTo` needs rows
            // to aim at, and there are none while the list is still being built.
            .task {
                guard let model, model.chapters.indices.contains(model.currentChapterIndex)
                else { return }
                proxy.scrollTo(model.chapters[model.currentChapterIndex].id, anchor: .center)
            }
        }
    }
}

// MARK: - Control chrome

/// The floating counterpart to the control bar: which chapter this is, and how far
/// through it the reader has got.
///
/// It is an overlay, not the navigation bar it replaces, because a bar that appears
/// pushes the text down; floating over the page costs the reader a strip of text
/// only while the controls are up.
///
/// Its own view, not a helper on `ReaderView`, and that is load-bearing: it reads
/// `currentFraction` and `currentLoadedChapter`, which the viewport rewrites on
/// every scrolled frame. Read from `ReaderView.body`, those writes re-evaluated the
/// whole reader — the full ForEach over every loaded chapter — once per frame for
/// as long as the chrome was up, which on device is exactly "with the toolbar open,
/// every tapped turn stutters". Here the same writes re-evaluate a capsule.
///
/// The share is the one the model would store, so what the reader sees here and what
/// the shelf says later cannot disagree.
private struct ReaderTitleCapsule: View {
    let model: ReaderModel
    let fallbackTitle: String
    let script: ChineseScript

    var body: some View {
        HStack(spacing: 10) {
            // No line limit. A capsule this wide holds about twenty CJK characters at
            // footnote size, and these titles run past that routinely — a capsule
            // reading "第363章 爆發之二，逆天刷子，啓動！魔帝之…" names no chapter the
            // reader can place, which is the one thing it is for. Wrapping costs a
            // strip of text only while the controls are up, and only for the titles
            // that need it.
            ReaderTitleText(title: model.currentLoadedChapter?.chapter.title ?? fallbackTitle, script: script)
            if let fraction = model.currentFraction {
                Text(verbatim: TextAnchor.shareText(fraction))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }
        .font(.footnote)
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .background(.bar, in: .capsule)
        .padding(.horizontal, 24)
        .padding(.top, 6)
        .accessibilityIdentifier("reader.chapterTitle")
        .transition(.move(edge: .top).combined(with: .opacity))
    }
}

private struct ReaderTitleText: View {
    let title: String
    let script: ChineseScript

    var body: some View {
        Text(ChineseText.rendered(title, in: script))
    }
}

/// The reader's bottom controls. Its own view for the same reason as
/// `ReaderTitleCapsule`: the bookmark fill and the chapter buttons read state the
/// viewport rewrites every frame, and those reads must not belong to the whole
/// reader's body.
private struct ReaderControlBar: View {
    let model: ReaderModel
    /// Nil when the reader is left by the edge swipe instead — see
    /// `ReaderSettings.swipeToGoBack`. Absence rather than a flag, because a button with
    /// nothing to call is not a button.
    let onBack: (() -> Void)?
    /// Whether the page is moving on its own. Both renderers answer it — see the bar's
    /// caller — so it is not optional the way it was before they both did.
    let autoScrolling: Binding<Bool>
    /// Whether that movement is a page at a time, which is what the control says it does.
    let turnsPages: Bool
    /// Reading the book out loud, which both renderers also answer.
    let speech: SpeechSwitch
    @Binding var showCatalog: Bool
    @Binding var showSettings: Bool
    /// What this book's reader arranged: what sits on the bar, and what is folded behind
    /// the last button — see `ReaderToolbarLayout`.
    let arrangement: (bar: [ReaderButton], folded: [ReaderButton])
    @Environment(\.openURL) private var openURL

    var body: some View {
        HStack(spacing: 0) {
            ForEach(arrangement.bar.filter(isOnScreen)) { button in
                bar(button)
            }
            // Only where something is actually folded away. A control that opens an empty
            // menu is the bar spending a place on nothing — and the reader who folded
            // nothing away is the reader who wanted every place for a control.
            let folded = arrangement.folded.filter(isOnScreen)
            if !folded.isEmpty {
                Menu {
                    ForEach(folded) { button in menu(button) }
                } label: {
                    controlIcon("ellipsis.circle")
                }
                .accessibilityLabel(Text("reader.toolbar.more"))
                .accessibilityIdentifier("reader.more")
            }
        }
        .padding(.vertical, 10)
        .background(.bar)
        .clipShape(.rect(cornerRadius: 18))
        .padding(.horizontal, 12)
        .padding(.bottom, 6)
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    /// Whether a control is on screen at all right now.
    ///
    /// Not the same question as whether this shelf has it — see `ReaderButton.appears(in:)`
    /// — because these two change while the reader is standing here: the way out of a book
    /// depends on a setting, and an article has an original only where it came from one.
    private func isOnScreen(_ button: ReaderButton) -> Bool {
        switch button {
        case .back: return onBack != nil
        case .original: return model.currentArticleURL != nil
        default: return true
        }
    }

    // MARK: - One control, in the two places it can be

    /// A control as the bar draws it.
    @ViewBuilder
    private func bar(_ button: ReaderButton) -> some View {
        if case .original = button, let original = model.currentArticleURL {
            // The tap re-reads the piece into this reader; the browser is the long press.
            // Both gestures go to the same page, and which of them deserves the tap is
            // settled by what happens afterwards: one leaves the reader where they were
            // with the rest of the article under them, the other hands them to another app
            // that does not know they were reading. The one that keeps the reader is the
            // one that should not need to be discovered.
            Menu {
                Button("reader.fetchFullText", systemImage: "arrow.clockwise") {
                    Task { await model.reloadFromPage() }
                }
                Button("reader.openOriginal", systemImage: "safari") { openURL(original) }
            } label: {
                controlIcon("arrow.clockwise")
            } primaryAction: {
                Task { await model.reloadFromPage() }
            }
            .accessibilityLabel(Text("reader.fetchFullText"))
            .accessibilityIdentifier("reader.reloadFromPage")
        } else if let control = control(button) {
            Button(action: control.act) { controlIcon(control.icon) }
                .disabled(!control.isEnabled)
                .accessibilityLabel(Text(control.label))
                .accessibilityIdentifier(control.identifier)
        }
    }

    /// The same control as a row in the menu behind the last button.
    @ViewBuilder
    private func menu(_ button: ReaderButton) -> some View {
        if case .original = button, let original = model.currentArticleURL {
            // Flattened into its two actions. A menu inside a menu is a submenu nobody
            // opens, and the long press that separates them on the bar has nothing to be
            // a long press on in here.
            Button("reader.fetchFullText", systemImage: "arrow.clockwise") {
                Task { await model.reloadFromPage() }
            }
            Button("reader.openOriginal", systemImage: "safari") { openURL(original) }
        } else if let control = control(button) {
            Button(action: control.act) {
                Label { Text(control.label) } icon: { Image(systemName: control.icon) }
            }
            .disabled(!control.isEnabled)
            .accessibilityIdentifier(control.identifier)
        }
    }

    /// What one control looks like, is called and does, right now.
    ///
    /// Stated once because two places draw it: a control folded away has to do exactly
    /// what it did on the bar, and a glyph that says which state it is in has to say the
    /// same thing in both. Nil for the article control, which is two actions rather than
    /// one and is built where it is drawn.
    private func control(_ button: ReaderButton) -> Control? {
        switch button {
        case .back:
            return Control(icon: "chevron.left", label: "common.back", identifier: "reader.back") {
                onBack?()
            }
        case .catalog:
            return Control(
                icon: "list.bullet",
                label: model.isSubscription ? "reader.articles" : "reader.catalog",
                identifier: "reader.catalog"
            ) { showCatalog = true }
        case .bookmark:
            // Filled when the page on screen is already saved: a bookmark the reader
            // cannot see is one they will add twice.
            let saved = model.isCurrentPositionBookmarked
            return Control(
                icon: saved ? "bookmark.fill" : "bookmark",
                label: saved ? "reader.bookmark.remove" : "reader.bookmark.add",
                identifier: "reader.bookmark"
            ) { model.toggleBookmark() }
        case .previousChapter:
            return Control(
                icon: "arrow.up.to.line",
                label: model.isSubscription ? "reader.previousArticle" : "reader.previousChapter",
                identifier: "reader.previousChapter",
                isEnabled: model.currentChapterIndex > 0
            ) { Task { await model.jump(toChapterAt: model.currentChapterIndex - 1) } }
        case .nextChapter:
            // Named for the walks that have to make a chapter jump. The label is
            // localized, so it is not a handle a test can hold.
            return Control(
                icon: "arrow.down.to.line",
                label: model.isSubscription ? "reader.nextArticle" : "reader.nextChapter",
                identifier: "reader.nextChapter",
                isEnabled: model.currentChapterIndex < model.chapters.count - 1
            ) { Task { await model.jump(toChapterAt: model.currentChapterIndex + 1) } }
        case .original:
            return nil
        case .autoScroll:
            // A state rather than an action, so it says which one it is in: a play glyph
            // on a page already moving would be a button promising what it has just done.
            let moving = autoScrolling.wrappedValue
            let label: LocalizedStringKey = switch (moving, turnsPages) {
            case (true, true): "reader.autoTurn.stop"
            case (false, true): "reader.autoTurn.start"
            case (true, false): "reader.autoScroll.stop"
            case (false, false): "reader.autoScroll.start"
            }
            return Control(
                icon: moving ? "pause.circle" : "play.circle",
                label: label,
                identifier: "reader.autoScroll"
            ) { autoScrolling.wrappedValue.toggle() }
        case .speech:
            // Filled while the voice is reading, the way the bookmark is filled while the
            // page is saved: what the glyph says is the state it is in, and the tap is
            // what changes it.
            return Control(
                icon: speech.isSpeaking ? "headphones.circle.fill" : "headphones.circle",
                label: speech.isSpeaking ? "reader.speech.pause" : "reader.speech.start",
                identifier: "reader.speech",
                act: speech.toggle
            )
        case .settings:
            return Control(
                icon: "textformat.size", label: "reader.settings", identifier: "reader.settings"
            ) { showSettings = true }
        }
    }

    /// One control's glyph at the bar's own metrics, shared with the article control and
    /// the folded-away menu — both of which are a `Menu` rather than a `Button`. The bar's
    /// controls are evenly spaced by the width each of them claims, so a second copy of
    /// these numbers is a bar that stops being evenly spaced the day one of them is edited.
    private func controlIcon(_ systemImage: String) -> some View {
        Image(systemName: systemImage)
            .font(.system(size: 18))
            .frame(maxWidth: .infinity, minHeight: 34)
    }

    /// One control as both places that draw it need it.
    struct Control {
        let icon: String
        let label: LocalizedStringKey
        let identifier: String
        var isEnabled = true
        let act: () -> Void
    }
}

/// One loaded chapter as sentences for the voice.
///
/// A free function rather than a method on the reader, because the closure that calls it
/// is handed to something that outlives this screen: a method would carry a copy of the
/// view's state into it, and every answer in that copy is one from the moment listening
/// started.
private func spokenSentences(
    of chapter: ReaderModel.LoadedChapter, script: ChineseScript
) -> [SpokenSentence] {
    SpeechScript.sentences(
        chapterIndex: chapter.chapter.index,
        siteChapterId: chapter.chapter.siteChapterId,
        title: chapter.chapter.title,
        paragraphs: chapter.paragraphs,
        script: script
    )
}

/// The listening control's two states and the one action between them.
///
/// Nil in a renderer that cannot follow a voice, the way `autoScrolling` is nil in one
/// that cannot move a page: a button with nothing to do is not a button.
private struct SpeechSwitch {
    let isSpeaking: Bool
    let toggle: () -> Void
}

/// How fast the voice reads.
///
/// The auto-scroll strip's twin, and deliberately the same strip in the same place: both
/// answer "this is going too fast for me", and a reader who has found one has found the
/// other. The pace is handed over when the slider is let go rather than as it moves —
/// see `SpeechReader.setPace`, where the sentence has to be said again to be said faster.
private struct SpeechBar: View {
    @Bindable var settings: ReaderSettings
    /// When the voice stops on its own — see `SpeechReader.sleepsAt`. A moment rather
    /// than a countdown, so that touching anything else in this strip does not quietly
    /// give the reader another half hour.
    @Binding var sleepsAt: Date?
    /// Whether the chapter after this one is still only on the site.
    let stopsAtWhatIsDownloaded: Bool
    let onPace: (SpeechPace) -> Void
    /// The reader is still using this strip, so it is not yet in their way — see
    /// `ReaderView.paceAskedAt`. Every control in here reports it, including the timer,
    /// whose menu would otherwise be dismissed by the strip going out from under it.
    let onTouched: () -> Void

    /// The three answers worth offering. A reader setting this is going to sleep, not
    /// timing something, so a picker of every value would be a decision where a choice
    /// of three will do.
    private static let minutes = [15, 30, 60]

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 14) {
                Image(systemName: "tortoise")
                Slider(value: $settings.speechPace.rate, in: SpeechPace.range) { editing in
                    onTouched()
                    guard !editing else { return }
                    onPace(settings.speechPace)
                }
                .accessibilityLabel(Text("reader.speech.rate"))
                .accessibilityIdentifier("reader.speech.rate")
                Image(systemName: "hare")
                sleepTimer
            }
            // Said where the reader is when it matters — the moment they start listening
            // — rather than in a banner they will have dismissed by bedtime. A locked
            // phone can only be read the text already on disk; see `SpeechReader`.
            if stopsAtWhatIsDownloaded {
                Text("reader.speech.downloadedOnly")
                    .font(.caption2)
                    .multilineTextAlignment(.center)
            }
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 18)
        .padding(.vertical, 8)
        .background(.bar, in: .rect(cornerRadius: 18))
        .padding(.horizontal, 12)
        // Clear of the control bar's own resting place — see `AutoScrollBar`.
        .padding(.bottom, 72)
        .transition(.opacity.combined(with: .move(edge: .bottom)))
    }

    private var sleepTimer: some View {
        Menu {
            ForEach(Self.minutes, id: \.self) { minutes in
                Button {
                    onTouched()
                    sleepsAt = Date().addingTimeInterval(TimeInterval(minutes) * 60)
                } label: {
                    Text("reader.speech.sleep.minutes \(minutes)")
                }
            }
            // Only once there is a timer to turn off. A menu whose first item undoes
            // something nobody has done is a menu that reads as broken.
            if sleepsAt != nil {
                Button("reader.speech.sleep.off") {
                    onTouched()
                    sleepsAt = nil
                }
            }
        } label: {
            // Filled while a timer is set, the way the bookmark is filled while the page
            // is saved: a timer the reader cannot see is one they will set twice.
            Image(systemName: sleepsAt == nil ? "moon" : "moon.fill")
        }
        .accessibilityLabel(Text("reader.speech.sleep"))
        .accessibilityIdentifier("reader.speech.sleep")
    }
}

/// How fast a page that is moving on its own moves.
///
/// A strip of its own above the control bar rather than a row in the settings sheet. The
/// only way to tell whether a scrolling speed is right is to watch the text go past while
/// you change it — which is the same reason that sheet is half-height and not resizable —
/// and a speed set over a page that has stopped to show you a sheet is set blind.
private struct AutoScrollBar: View {
    @Bindable var settings: ReaderSettings
    /// Whether the page is turned rather than glided, which is a different quantity to set
    /// — see `PageInterval`.
    let turnsPages: Bool
    /// The reader is still setting this, so the strip has not outstayed its welcome — see
    /// `ReaderView.paceAskedAt`.
    let onTouched: () -> Void

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: "tortoise")
            if turnsPages {
                Slider(value: fasterIsRight, in: PageInterval.range) { _ in onTouched() }
                    .accessibilityLabel(Text("reader.autoTurn.interval"))
                    .accessibilityValue(Text(secondsLabel))
                    .accessibilityIdentifier("reader.autoTurn.interval")
            } else {
                Slider(
                    value: $settings.autoScrollPace.linesPerMinute,
                    in: ReadingPace.range
                ) { _ in
                    onTouched()
                }
                .accessibilityLabel(Text("reader.autoScroll.speed"))
                .accessibilityIdentifier("reader.autoScroll.speed")
            }
            Image(systemName: "hare")
            // A number only here: "a page every 45 seconds" is something a reader can
            // check against their own reading, which a glide's position is not.
            if turnsPages {
                Text(secondsLabel).monospacedDigit()
            }
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 18)
        .padding(.vertical, 8)
        .background(.bar, in: .capsule)
        .padding(.horizontal, 12)
        // Clear of the control bar's own resting place, so the two never stack on top of
        // each other — the same clearance the mark bar and the end-of-book notice keep.
        .padding(.bottom, 72)
        .transition(.opacity.combined(with: .move(edge: .bottom)))
    }

    private var secondsLabel: LocalizedStringKey {
        "reader.autoTurn.seconds \(Int(settings.autoTurnInterval.seconds))"
    }

    /// The interval mirrored, so the strip reads like its twin: tortoise on the left, hare
    /// on the right. Fewer seconds a page is faster, and a slider that got faster towards
    /// the tortoise would be the one control on this screen that runs backwards.
    private var fasterIsRight: Binding<Double> {
        let range = PageInterval.range
        return Binding(
            get: { range.upperBound + range.lowerBound - settings.autoTurnInterval.seconds },
            set: {
                settings.autoTurnInterval.seconds = (range.upperBound + range.lowerBound - $0)
                    .rounded()
            }
        )
    }
}

// MARK: - Mark action bar

/// The bar that asks about one passage: what to do with it, and a way out.
///
/// The only control the highlight feature has, in either renderer, and it exists only
/// once there is something to act on: marking a passage has to say *which* passage, so
/// the gesture comes first and a permanent button in the control bar could report
/// nothing but "pick something first".
struct MarkActionBar: View {
    let title: LocalizedStringKey
    let icon: String
    /// The passage in words, for copying. Nil hides the button rather than offering to
    /// copy nothing — a stored mark whose text came back shorter than it was.
    let text: String?
    /// Nil hides the button: a passage wholly in the chapter heading can be copied but
    /// has no anchor to store a mark at.
    let confirm: (() -> Void)?
    let cancel: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            if let confirm {
                Button(action: confirm) {
                    Label(title, systemImage: icon).font(.footnote.weight(.medium))
                }
                .accessibilityIdentifier("reader.highlight.action")
                Divider().frame(height: 18)
            }
            if let text {
                // Copying is the end of the question, the same as marking: the passage has
                // gone where the reader wanted it, and a bar left up would be asking again.
                Button {
                    UIPasteboard.general.string = text
                    cancel()
                } label: {
                    Label("reader.highlight.copy", systemImage: "doc.on.doc")
                        .font(.footnote.weight(.medium))
                }
                .accessibilityIdentifier("reader.highlight.copy")
                Divider().frame(height: 18)
            }
            Button("common.cancel", action: cancel)
                .font(.footnote)
                .tint(.secondary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar, in: .capsule)
        // Clear of the reader's own control bar, which may well be up when a passage is
        // marked: two bars stacked on each other at the bottom of the screen is the one
        // way to make a confirm button unhittable. Lands where the end-of-book notice
        // lands, and for the same reason.
        .padding(.bottom, 60)
        .transition(.opacity.combined(with: .move(edge: .bottom)))
    }
}

// MARK: - Model

/// Holds the chapters currently rendered and pulls in the next one on demand.
@MainActor
@Observable
final class ReaderModel {
    struct LoadedChapter: Identifiable {
        let chapter: Chapter
        /// What is drawn. One block per anchor paragraph — see `ArticleBlock` — so a
        /// chapter of prose is one paragraph block per line of the file and nothing about
        /// the anchor arithmetic changes for having gained the possibility of structure.
        let blocks: [ArticleBlock]
        /// The same content flattened, kept beside the blocks rather than derived at every
        /// use: this is asked for on every scrolled frame (the accessibility labels) and
        /// on every progress write, and `map(\.plainText)` down a
        /// chapter of two hundred blocks is not free at that rate.
        let paragraphs: [String]
        /// Where this chapter's pictures are, for an article that has any. Resolved when
        /// the chapter is loaded because the renderers have no business knowing the shape
        /// of the download tree — they are handed a measure and a directory.
        let imageDirectory: URL?
        /// A line under the chapter's title. An article's date, which is what the
        /// scrolling reader marks the boundary between two articles with: one piece runs
        /// into the next, and a title alone was a thin thing to make that seam out of.
        let subtitle: String?
        /// The page this piece came from, for an article whose publisher gave it one.
        /// Tapping its title opens it — see `ChapterText.init(titleLink:)`. Nil for a
        /// novel, whose chapters *are* the text: there is no original that is a different
        /// thing from what is already on screen.
        let titleLink: URL?
        var id: String { chapter.id }

        init(
            chapter: Chapter, blocks: [ArticleBlock], imageDirectory: URL? = nil,
            subtitle: String? = nil, titleLink: URL? = nil
        ) {
            self.chapter = chapter
            self.blocks = blocks
            self.paragraphs = blocks.map(\.plainText)
            self.imageDirectory = imageDirectory
            self.subtitle = subtitle
            self.titleLink = titleLink
        }

        init(chapter: Chapter, paragraphs: [String], titleLink: URL? = nil) {
            self.init(
                chapter: chapter, blocks: paragraphs.map(ArticleBlock.paragraph),
                titleLink: titleLink
            )
        }

        /// One heading in the piece, as somewhere to jump to.
        struct OutlineEntry: Identifiable {
            /// The block it names, which is also the anchor paragraph to land on — see
            /// `ArticleBlock` for why those are the same number.
            let paragraph: Int
            /// 1…6 as the publisher wrote it, drawn as indentation.
            let level: Int
            let title: String
            var id: Int { paragraph }
        }

        /// The piece's own headings.
        ///
        /// Empty for a novel chapter, which has one title and no structure inside it —
        /// and that emptiness is what the reader's catalog sheet keys off, so nothing but
        /// an article ever grows a second tab.
        var outline: [OutlineEntry] {
            blocks.enumerated().compactMap { index, block in
                guard block.kind == .heading else { return nil }
                let title = block.plainText.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !title.isEmpty else { return nil }
                return OutlineEntry(paragraph: index, level: block.level ?? 2, title: title)
            }
        }
    }

    private(set) var chapters: [Chapter] = []
    private(set) var loaded: [LoadedChapter] = []
    /// How many chapters either side of the one being read the window keeps — see
    /// `dropDistantChapters(keeping:)`, where the megabyte a chapter is measured.
    ///
    /// Seven, so fifteen chapters of a real serial is about twenty-five megabytes: wide
    /// enough that a reader turning back to check something never waits for a fetch,
    /// narrow enough that an evening of it cannot grow without bound.
    ///
    /// A variable only because the stress preload raises it — see `ReaderView`, where
    /// that switch is read. Nothing in the app writes it.
    var loadedReach = 7
    private(set) var isLoading = false
    private(set) var error: String?
    /// A failure the look-ahead walked into, held back rather than shown.
    ///
    /// The next chapter is asked for two windows before the reader reaches it, so a
    /// failure there is about text they will not want for another minute — and the
    /// reader is in the middle of a page, which is the worst moment this app has to
    /// interrupt. Kept here until they run out of text, at which point it stops being
    /// speculative and `ranOutOfText` tries again in earnest.
    ///
    /// Not `error`: that one is on screen, and it is also what stops the renderer
    /// asking for the same chapter on every scrolled frame — see `canLoadNext`, which
    /// this has to bar the door for in its place.
    private var pendingWall: (any Error)?
    /// Whether the reader has read to the bottom of the loaded text. See `ranOutOfText`.
    private var ranOut = false
    /// The article the failure on screen is about, when fetching its own page could fix it.
    ///
    /// Non-nil exactly when the piece has no body *and* the publisher gave it an address.
    /// That is the one failure here with an action behind it that can work: every other
    /// one is answered by asking again, and this one provably is not — there is nothing in
    /// the feed document to ask for. See `FeedService.fetchFullText`.
    private(set) var summaryOnlyArticle: Chapter?
    /// Which chapter the reader is in, in reading order.
    ///
    /// The `didSet` is how a subscription's articles get marked read, and it is here
    /// rather than at the three places that assign — a jump, a scrolled frame, a settled
    /// page — because "the reader is now in this one" is exactly what all three mean, and
    /// a fourth way of arriving is the kind of thing that quietly stops marking anything.
    private(set) var currentChapterIndex = 0 {
        didSet { markCurrentArticleRead() }
    }
    private(set) var currentAnchor = TextAnchor.start
    /// Ids of this book's saved positions, so the bookmark button can show whether
    /// the page on screen is one of them. Held as a set rather than re-queried on
    /// every scroll: `note` fires per paragraph.
    private(set) var bookmarkedIDs: Set<String> = []
    /// This book's highlights, grouped the way both renderers ask for them: one
    /// chapter at a time, keyed by the chapter's own id. Grouped once on open rather
    /// than queried per chapter because the scrolling reader can have several chapters
    /// on screen and re-draws every paragraph of them as it scrolls.
    private(set) var highlightsByChapter: [String: [TextHighlight]] = [:]

    /// Where the scrolling renderer has to put the reader. Consumed once and cleared by
    /// the renderer: a jump, a mode switch, or opening the book.
    ///
    /// A chapter and an anchor rather than a view id. The id it replaces existed for
    /// `ScrollViewProxy`, which can only be pointed at a view and cannot say where the
    /// view landed — which is why a jump used to need an arrival gate that kept
    /// re-aiming while a lazy container settled, and why every insert above the reader
    /// had to be paid for with a correction that measured its own miss. A laid-out
    /// column turns this pair into an exact height.
    struct ScrollTarget: Equatable {
        let chapterIndex: Int
        let anchor: TextAnchor
    }
    private(set) var scrollTarget: ScrollTarget?

    /// Consumed by the renderer once the reader has been put there.
    ///
    /// Also where the way back behind a landing is spent. A jump leaves one chapter
    /// loaded, so the first backward drag after one has nothing above it to move into;
    /// spending that gesture here costs the reader nothing, and `showPreviousChapter`
    /// still holds the insert until their hand is off the glass.
    ///
    /// Here rather than on the first place reported after the target cleared, which is
    /// what it used to wait for: that was standing in for "the scroll has stopped
    /// moving", back when a landing converged over several frames of a lazy container
    /// re-aiming. The renderer sets an exact offset and says so — this call *is* the
    /// landing — and the old proxy no longer fires at all, because the landing's place
    /// is reported synchronously by the offset change, while the target is still set.
    func clearScrollTarget() {
        scrollTarget = nil
        guard wantsPreviousBehindLanding else { return }
        wantsPreviousBehindLanding = false
        Task { await loadStoredPrevious() }
    }

    var hasMore: Bool {
        guard let last = loaded.last else { return false }
        return last.chapter.index < chapters.count - 1
    }

    /// The chapter the reader is in, which the paginated renderer draws one page of.
    /// Looked up by index rather than taken as `loaded.first`, because switching over
    /// from the scrolling reader can leave several chapters loaded.
    var currentLoadedChapter: LoadedChapter? {
        loaded.first { $0.chapter.index == currentChapterIndex }
    }

    /// What would be stored for where the reader is now.
    ///
    /// This is the boundary the two ways of naming a chapter meet at: inside a session
    /// the reader moves by reading order, because that is what "next chapter" means and
    /// the catalog cannot change under an open reader; anything that is *written down*
    /// names the chapter by its site id, which outlives the catalog being renumbered.
    ///
    /// Nil until a chapter is on screen — a position names a chapter, and before the
    /// catalog is loaded there is none to name.
    var currentPosition: ReadingPosition? {
        guard chapters.indices.contains(currentChapterIndex) else { return nil }
        return ReadingPosition(
            siteChapterId: chapters[currentChapterIndex].siteChapterId, anchor: currentAnchor
        )
    }

    /// The page the article on screen came from, for a subscription.
    ///
    /// A feed carries whatever text the publisher chose to put in the document, and a
    /// great many publish a first paragraph and a link — so for this one medium the
    /// original is not a curiosity, it is the rest of what the reader came for. It is
    /// also the only answer available for an article with no text at all, which is why
    /// the failure screen offers it too.
    ///
    /// Only for a subscription. A novel's chapter page is the very thing this reader has
    /// already drawn, in a browser that does not remember where they were.
    ///
    /// Nil when the feed published no link of its own, which `FeedService` stores as an
    /// empty address rather than inventing one.
    var currentArticleURL: URL? {
        guard chapters.indices.contains(currentChapterIndex) else { return nil }
        return articleLink(of: chapters[currentChapterIndex])
    }

    /// Whether what is being read is a subscription.
    ///
    /// Here rather than read off `book` by every view that needs it, because `book` is
    /// this model's own and the callers are asking one question: what to call a piece.
    var isSubscription: Bool { book.kind == .feed }

    var isCurrentPositionBookmarked: Bool {
        guard let currentPosition else { return false }
        return bookmarkedIDs.contains(
            ReadingBookmark.makeId(bookId: book.id, position: currentPosition)
        )
    }

    private let book: Book
    private let env: AppEnvironment
    /// The share the renderer on screen last reported: a page's, or a scrolled window's.
    /// Nil only before either has said anything, which is the one moment `currentFraction`
    /// has to fall back to measuring the anchor.
    private var reportedFraction: Double?
    private var writeRule = ProgressWriteRule()
    /// The one chapter read ahead, held in memory only. Never more than one:
    /// this is here to hide a page load, not to become a second download queue.
    private var readAhead: (chapterId: String, paragraphs: [String])?
    private var readAheadTask: Task<Void, Never>?
    /// What the in-flight read-ahead is doing, so a reader who catches up with it can
    /// act on the difference: a fetch already on the wire is worth waiting for, while
    /// a politeness pause that has not asked for anything yet is worth abandoning.
    /// Without this, catching up meant issuing the same request *again*, queued behind
    /// the read-ahead's copy in the fetcher — a slow chapter made twice as slow.
    ///
    /// Left stale when the task ends on its own: by then awaiting the task is free and
    /// the result — or its absence — answers correctly. Only the paths that abandon
    /// the task clear it.
    private var readAheadPhase: ReadAheadPhase?

    private enum ReadAheadPhase {
        case pacing(chapterId: String)
        case fetching(chapterId: String)
    }

    /// Bumped by every jump. A chapter fetched for a window the reader has left belongs
    /// nowhere, and `loaded` on its own cannot say so: a jump empties it, which looks
    /// exactly like the empty window that jump's own load is about to fill.
    @ObservationIgnored private var generation = 0
    /// The chapter before the first one loaded, fetched and waiting for a moment when
    /// putting it on screen will not fight the reader's finger — see `showPreviousChapter`.
    private var pendingPrevious: LoadedChapter?
    /// The last fetch upwards failed. Asked again at the next touch rather than on the next
    /// scrolled frame, which offline is a failed request and a redraw per frame.
    @ObservationIgnored private var previousFailed = false
    /// Set by `jump`, spent when the renderer says that jump has landed — see
    /// `clearScrollTarget` and `loadStoredPrevious`. A flag rather than a call at the end
    /// of `jump`, because the moment worth acting on is not when the chapter loads, it is
    /// when the reader is standing where they asked to be.
    private var wantsPreviousBehindLanding = false
    /// Whether a finger is on the glass right now. Set by the reader's drag recogniser.
    private var isTouching = false
    /// Whether a page turn the reader tapped for is still animating to where it is going.
    ///
    /// The second way an absolute destination can be in flight, and until 2026-09-20 the
    /// unwatched one: a tap turn animates, and no finger is on the glass while it does.
    private var isTurning = false
    /// When the trace last recorded a position — see `tracePlace`.
    private var lastTracedPlaceAt: Double = 0

    init(book: Book, env: AppEnvironment) {
        self.book = book
        self.env = env
    }

    /// Announces a structural change to the loaded window — to the stall probe, so a
    /// heartbeat gap has an event to be attributed to, and to the trace, where the window
    /// is the thing a long session is read for.
    ///
    /// The message is an autoclosure so a run with neither armed does not even build the
    /// string, and it is called twice rather than bound to a `let` for the same reason:
    /// the common case is a release build with the trace off, where this whole function
    /// is one boolean read.
    ///
    /// `loaded`, `touch` and `turn` are added here rather than at the four call sites
    /// because every one of them wants all three: how big the window got, and whether
    /// anything was carrying an absolute destination while it changed. A `touch=1` beside
    /// an `insertAbove` is PITFALLS 2026-08-22 come back — the correction cannot win
    /// against a running gesture. A `turn=1` beside a `drop` is PITFALLS 2026-09-20, the
    /// same failure with no finger involved; both are now held off rather than reported,
    /// so either one appearing again means the gate that holds them off has a hole.
    private func probe(_ what: @autoclosure () -> String) {
        #if DEBUG
        if ReaderProbe.isArmed { ReaderProbe.mutated(what(), loaded: loaded.count) }
        #endif
        env.trace.note(
            "win \(what()) loaded=\(loaded.count) "
                + "touch=\(isTouching ? 1 : 0) turn=\(isTurning ? 1 : 0)"
        )
    }

    /// Where the reader is, at most once every ten seconds.
    ///
    /// The one trace event that has to be throttled at its source: a scrolled frame
    /// reports a place, so this is called at frame rate. Ten seconds because of what it
    /// answers — "did the position go backwards on its own" is a question about minutes,
    /// and PITFALLS 2026-09-06 is visible at any sampling rate at all.
    ///
    /// - Parameter source: which of the three ways a position arrives this was. There are
    ///   only three and there must never be a fourth; `voice` during `phase=bg` is the
    ///   only evidence that a locked phone is writing progress down.
    private func tracePlace(_ source: String) {
        guard env.trace.isOn else { return }
        let now = CACurrentMediaTime()
        guard now - lastTracedPlaceAt >= Self.placeTraceInterval else { return }
        lastTracedPlaceAt = now
        // `frac=-1` when there is no share to state — the chapter under the reader is not
        // loaded, which is itself worth seeing next to a position report.
        let share = currentFraction ?? -1
        env.trace.note(
            "place idx=\(currentChapterIndex) para=\(currentAnchor.paragraph) "
                + "off=\(currentAnchor.characterOffset) "
                + String(format: "frac=%.2f ", share) + "src=\(source)"
        )
    }

    private static let placeTraceInterval: Double = 10

    // MARK: Loading

    func start(at position: ReadingPosition) async {
        chapters = (try? env.repo.chapters(bookId: book.id)) ?? []
        bookmarkedIDs = Set((try? env.repo.readingBookmarks(bookId: book.id))?.map(\.id) ?? [])
        highlightsByChapter = Dictionary(
            grouping: (try? env.repo.highlights(bookId: book.id)) ?? [], by: \.siteChapterId
        )
        guard !chapters.isEmpty else { return }
        // The one place a stored chapter id is resolved against reading order, so that
        // everything after it can work in the order the reader's controls mean.
        //
        // A position naming a chapter the site has dropped opens the book at its start:
        // the reader asked for this book, and its first chapter is the only place left
        // that still exists. A *mark* is not treated this way — the marks list refuses
        // to offer one as a destination at all, because landing near a passage is not
        // the same kind of answer as landing near a reading position.
        let index = chapters.firstIndex { $0.siteChapterId == position.siteChapterId } ?? 0
        await jump(toChapterAt: index, anchor: position.anchor)
    }

    /// Replaces what is on screen with a single chapter, landing on `anchor`.
    /// Everything before it is dropped rather than kept: an unbounded scroll history
    /// is the fastest way to make a long novel run the app out of memory.
    ///
    /// Addressed by reading order rather than by chapter id: every caller is *moving*
    /// through the book — the next chapter, the previous one, a row of the catalog — and
    /// the loaded array is the order they mean.
    func jump(toChapterAt index: Int, anchor: TextAnchor = .start) async {
        guard chapters.indices.contains(index) else { return }
        persistProgress()
        // Every deliberate move through this book comes through here — the catalog, the
        // chapter buttons, a saved position — and every one of them is the reader saying
        // they want to be somewhere else. A voice that went on reading where they left
        // would drag the page back to itself a sentence later, and the reader would be
        // fighting their own book. Not on the paths that merely load more text: reading
        // on is not moving.
        env.speech.stop()
        // Whatever was read ahead belonged to the old position.
        readAheadTask?.cancel()
        readAheadPhase = nil
        readAhead = nil
        // Fetched for a place the reader is leaving. Dropped here rather than left for
        // `showPreviousChapter` to reject, so a jump can never be followed by a chapter
        // arriving above the one it landed in.
        pendingPrevious = nil
        previousFailed = false
        generation += 1
        let mine = generation
        loaded = []
        probe("jump to=\(index) from=\(currentChapterIndex)")
        // Aimed before the load rather than after it. The renderer holds a target until
        // the chapter it names has a laid-out column and then applies it exactly, so
        // stating it early costs nothing — and the reports that arrive in the meantime
        // are the *old* content's, which is what made the aim unsafe to state early
        // when a lazy container had to be re-aimed until it settled.
        currentChapterIndex = index
        currentAnchor = anchor
        scrollTarget = ScrollTarget(chapterIndex: index, anchor: anchor)
        await append(chapters[index])
        guard mine == generation else { return }
        // A stored anchor can name a paragraph the re-fetched chapter no longer has.
        let landing = landingAnchor(for: anchor)
        guard landing != anchor else {
            wantsPreviousBehindLanding = index > 0
            return
        }
        currentAnchor = landing
        scrollTarget = ScrollTarget(chapterIndex: index, anchor: landing)
        // The way back, once this landing has settled. Nothing to give back at the front
        // of the book.
        wantsPreviousBehindLanding = index > 0
    }

    /// A stored anchor can outlive the text it named: a chapter re-fetched from the
    /// site can come back with fewer paragraphs than when the position was recorded.
    /// Clamping keeps the jump inside the chapter — the end of the right chapter is
    /// closer to the truth than not moving at all, and an anchor no paragraph can
    /// satisfy would aim the scroll at a row that never exists.
    private func landingAnchor(for anchor: TextAnchor) -> TextAnchor {
        let count = loaded.first?.paragraphs.count ?? 0
        guard count > 0 else { return .start }
        guard anchor.paragraph >= count else { return anchor }
        return TextAnchor(paragraph: count - 1, characterOffset: 0)
    }

    /// Another go at whatever failed.
    ///
    /// Which call that is depends on how far the reader got. With text on screen the
    /// failure was the chapter *after* it, and `loadNext` is the retry. With nothing
    /// loaded the chapter the reader opened is the one that failed — and `loadNext`
    /// cannot ask for it, because it works from the last loaded chapter and there is
    /// none. That is what made the retry button do nothing on the one screen where it
    /// was the only control: a site demanding verification fails the *first* chapter,
    /// so the reader was left tapping a button that could not act.
    func retry() async {
        guard loaded.isEmpty else { return await loadNext() }
        await jump(toChapterAt: currentChapterIndex, anchor: currentAnchor)
    }

    /// Whether asking for the chapter after the loaded window is worth a task right now.
    ///
    /// Asked before one is spawned rather than checked inside it: the renderer asks on
    /// every scrolled frame the reader spends inside the prefetch lead, and parked at
    /// the end of the book that would be a task per frame to find out there is nothing
    /// to do. Never while a failure is showing either — `append` clears the error on
    /// entry, so re-spawning per frame kept a failing chapter in an eternal spinner:
    /// the retry button was never on screen long enough to exist, and the reader was
    /// walled in with every tap doing nothing.
    ///
    /// `pendingWall` bars the same door for the failure that is deliberately *not*
    /// showing. A look-ahead that walked into a wall says nothing, so `error` is nil —
    /// and without this the renderer would spend a task per frame rediscovering the
    /// same wall for the rest of the chapter.
    var canLoadNext: Bool {
        guard error == nil, pendingWall == nil, !isLoading, let last = loaded.last else {
            return false
        }
        return chapters.indices.contains(last.chapter.index + 1)
    }

    var canLoadPrevious: Bool {
        guard !isLoading, !previousFailed, pendingPrevious == nil, let first = loaded.first
        else { return false }
        return first.chapter.index > 0
    }

    func loadNext() async {
        guard !isLoading, let last = loaded.last else { return }
        let nextIndex = last.chapter.index + 1
        guard chapters.indices.contains(nextIndex) else { return }
        // No longer deferred to a still screen, and nothing waits for one. The append
        // this used to be froze the main thread for 300–800ms — one SwiftUI transaction
        // growing a lazy stack by a whole chapter — which is why it was sliced up and
        // landed on a quiet viewport. Here it appends one element to an array; the
        // chapter's layout happens on `ReaderScrollCoordinator`'s own queue, off the
        // main thread, and arrives as a `contentSize` change nobody is watching.
        await append(chapters[nextIndex])
    }

    /// Pulls the next chapter in while the reader is still a few paragraphs short of it.
    ///
    /// The marker at the very foot of the text is too late to be smooth: reaching it is
    /// the moment the scroll runs out of content, and the file read and layout pass that
    /// follow happen while the reader is looking at the seam. Asked for a page or two
    /// early, the same work lands before they get there.
    ///
    /// - Parameter index: the chapter the caller saw as the last one loaded. Re-checked
    ///   here because these calls queue up — the viewport reports every frame — and a
    ///   queued call running after another one's append would load past the frontier
    ///   the reader is actually near.
    func loadNextIfLast(after index: Int) async {
        guard loaded.last?.chapter.index == index else { return }
        await loadNext()
    }

    /// The chapter before the first one loaded, put in front of it.
    ///
    /// `jump` drops everything it replaces, which keeps a long novel from filling memory
    /// with chapters nobody is reading — but it also turned the top of the screen into a
    /// wall: someone who opened chapter 40 from the catalog could scroll forward for ever
    /// and not back one line. This gives back the way they came.
    ///
    /// Failures are silent, unlike a forward load. This is speculative work the reader
    /// never asked for — the same bargain read-ahead makes in the other direction — and
    /// replacing the page they are reading with an error would be answering a question
    /// nobody asked.
    ///
    /// Fetching it is all this does. Putting it on screen waits for `showPreviousChapter`,
    /// because an insert while a finger is on the glass cannot be corrected — see there.
    ///
    /// - Parameter index: the chapter the caller believed was first. Re-checked here
    ///   because these calls queue up — the viewport reports every frame — and a call
    ///   that ran after another one's insert would put a *second* chapter above the
    ///   reader, and a third after that, walking backwards through the book one queued
    ///   task at a time.
    func loadPrevious(before index: Int) async {
        guard !isLoading, pendingPrevious == nil,
              let first = loaded.first, first.chapter.index == index
        else {
            return
        }
        let target = index - 1
        guard chapters.indices.contains(target) else { return }
        isLoading = true
        defer { isLoading = false }
        guard let content = try? await content(of: chapters[target]) else {
            previousFailed = true
            return
        }
        pendingPrevious = content
        showPreviousChapter()
    }

    /// The chapter behind a landing, put in place while the reader is still looking at
    /// where they arrived.
    ///
    /// A jump leaves one chapter loaded, so the first backward drag after one has nothing
    /// above it to move into: it rubber-bands, the chapter it asks for arrives only once
    /// the finger lifts (`showPreviousChapter`), and the reader's way back is a whole
    /// gesture late. Every time. Spending that gesture here instead costs them nothing —
    /// at a landing there is no scroll in flight to fight and, almost always, no finger on
    /// the glass; and if there is one, the same gate holds this back until it lifts.
    ///
    /// Off disk only, and silently nothing otherwise. An insert above the reader is paid
    /// for with a correction that can land no finer than a paragraph boundary, and paying
    /// that — plus a request to the site — on *every* jump, for a reader who may well
    /// never look back, is a worse bargain than the wall. A downloaded book pays for a
    /// file read. That is also why this does not go through `loadPrevious`: falling back
    /// to the network is exactly what it must not do.
    ///
    /// Asked of the loaded window rather than of a chapter number: what belongs above the
    /// reader is whatever comes before the first chapter *loaded*, and that is the one
    /// fact here that cannot be stale.
    private func loadStoredPrevious() async {
        guard pendingPrevious == nil, let first = loaded.first else { return }
        let target = first.chapter.index - 1
        guard chapters.indices.contains(target),
              let content = await storedContent(of: chapters[target])
        else { return }
        pendingPrevious = content
        showPreviousChapter()
    }

    /// Puts a fetched previous chapter above the reader, once nothing is touching the
    /// screen.
    ///
    /// The insert moves everything the reader is looking at down by a whole chapter, and
    /// a correction used to be what put it back. That correction was a `scrollTo`, and a
    /// `scrollTo` cannot hold against a pan that is still running: the scroll view
    /// recomputes its offset from where the finger started, so the correction survives a
    /// single frame and is then undone — with the arrival gate already closed behind it,
    /// so nothing re-aims. The reader is left at the *opening of the previous chapter*,
    /// and, since a drag pinned to the top keeps reporting upward movement, the next
    /// cooldown fetches the chapter before that one. That is the report this exists for:
    /// an upward drag after a chapter jump walking backwards through the book.
    ///
    /// So the fetch happens the moment the reader shows they are heading up — that part
    /// costs a request and is worth starting early — and only the visible half waits,
    /// for the finger to lift. The insert itself is exact now: the renderer moves the
    /// content and the scroll offset together, so nothing has to be corrected
    /// afterwards. What a running gesture would still undo is the *offset* — a pan and
    /// a deceleration both carry an absolute destination computed before the insert, and
    /// so does a tapped turn, with no finger on the glass at all — which is why this
    /// waits for whatever is moving the page to finish playing out rather than for a
    /// quiet screen.
    func showPreviousChapter() {
        guard !isTouching, !isTurning, let pending = pendingPrevious else { return }
        // The world can have moved on while the fetch waited — a jump empties `loaded`,
        // and a chapter fetched for a place the reader has left belongs nowhere.
        guard let first = loaded.first, first.chapter.index == pending.chapter.index + 1
        else {
            pendingPrevious = nil
            return
        }
        pendingPrevious = nil
        loaded.insert(pending, at: 0)
        probe("insertAbove idx=\(pending.chapter.index) rows=\(pending.paragraphs.count)")
        // Reading backwards grows the far end the same way reading forwards grows this
        // one, and it is the same window either way.
        trimLoadedWindow()
    }

    /// Whether the reader's own gesture is still playing out — a finger on the glass, or
    /// the coast after it lifts.
    ///
    /// The one thing a content insert has to wait for. Both a pan and a deceleration
    /// carry an absolute destination that was computed before the insert, so a scroll
    /// offset moved under either of them is moved straight back.
    func touch(down: Bool) {
        guard isTouching != down else { return }
        isTouching = down
        if down { previousFailed = false }
        if !down { showPreviousChapter() }
    }

    /// Whether a tapped page turn is still travelling to where it was aimed.
    ///
    /// The same question `touch(down:)` answers, asked about the other way a destination
    /// gets into the air. A turn hands `setContentOffset` an absolute number computed
    /// against the stack as it stands, and then takes a quarter of a second to get there;
    /// anything that restacks the content in between moves the ground under a number that
    /// can no longer be re-aimed. Kept apart from `isTouching` rather than folded into it
    /// so the trace can still say which of the two a window change happened under.
    func turning(_ flag: Bool) {
        guard isTurning != flag else { return }
        isTurning = flag
        if !flag {
            showPreviousChapter()
            trimLoadedWindow()
        }
    }

    private func append(_ chapter: Chapter) async {
        let mine = generation
        isLoading = true
        error = nil
        // A fresh attempt supersedes the one that was remembered — including the one a
        // jump is walking away from, which would otherwise bar `canLoadNext` for the rest
        // of the book.
        pendingWall = nil
        summaryOnlyArticle = nil
        defer { isLoading = false }
        do {
            let content = try await content(of: chapter)
            // The world can move across the fetch's own suspension: a catalog jump
            // replaces `loaded`, and a chapter fetched for the old window belongs
            // nowhere. Valid only while it still extends the frontier it was asked
            // for — or while the window is the empty one this load was sent to fill,
            // which is what the generation check tells apart from a window some later
            // jump emptied.
            guard mine == generation,
                  loaded.isEmpty || loaded.last?.chapter.index == chapter.index - 1
            else { return }
            loaded.append(content)
            // There is text under the reader again, so the next failure is once more a
            // failure of something they are not yet waiting on.
            ranOut = false
            probe("append idx=\(chapter.index) rows=\(content.paragraphs.count)")
            trimLoadedWindow()
            startReadingAhead()
        } catch {
            guard mine == generation else { return }
            // Only said out loud when the reader has nothing left to read: either this
            // was the chapter that was going to fill an empty screen, or they have
            // scrolled all the way down to where it should have been. A chapter asked
            // for two windows early is one they will not reach for another minute, and
            // interrupting the page they are on to report it — a card over the text and
            // a full-screen wall over that — is answering a question nobody asked yet.
            // It is remembered instead, and `ranOutOfText` picks it up on arrival.
            if loaded.isEmpty || ranOut {
                surface(error, of: chapter)
            } else {
                pendingWall = error
            }
        }
    }

    /// Reports a failed chapter to the reader, and to the shell where it needs a human.
    private func surface(_ error: any Error, of chapter: Chapter) {
        // A challenge or a sign-in gate has to reach the shell so the sheet can
        // be presented; everything else stays inline so the user keeps their
        // scroll position.
        if WebFetcher.needsTheUser(error) {
            // Named, because this is the one the reader is least likely to guess:
            // the scrolling reader has no chapter boundary to see, so crossing a
            // seam looks like carrying on reading the same page.
            env.report(error, doing: .chapter(book.shownName))
        }
        self.error = error.localizedDescription
        // Only where there is a page to go and read instead. A feed that published no
        // link either has left nothing to offer, and a button that could not act is
        // what this whole screen exists to stop happening.
        if case FeedService.FeedError.emptyArticle = error, articleLink(of: chapter) != nil {
            summaryOnlyArticle = chapter
        }
    }

    /// The reader has read to the bottom of what is loaded.
    ///
    /// Where a wall the look-ahead met quietly becomes the reader's problem — and the
    /// first thing done about it is to try again rather than to report it. The earlier
    /// attempt was made a minute of reading ago, against a check that may since have
    /// cleared itself or a clearance that has since been renewed; this is the request
    /// the reader is actually waiting on, and the one worth spending. If it fails too,
    /// `append` says so, because by then `ranOut` is set.
    func ranOutOfText() async {
        ranOut = true
        guard pendingWall != nil, !isLoading else { return }
        pendingWall = nil
        await loadNext()
    }

    /// Fetches the piece from its own page and shows it, for an article that arrived
    /// without one.
    func fetchFullText() async {
        guard let article = summaryOnlyArticle else { return }
        await readFromPage(article)
    }

    /// Re-reads the article on screen from its own page, whatever is already stored for it.
    ///
    /// The control bar's tap, and the far commoner half of the same complaint.
    /// `fetchFullText` answers a feed that published a headline and a link; this answers
    /// one that published a paragraph and a "read more" — nothing fails, nothing is empty,
    /// and the only person who can see that the piece is longer where it lives is the
    /// reader. Same fetch, same extractor, same writer: the difference is who asked.
    ///
    /// Silent for a novel, whose chapters have no other page to be read off — the control
    /// that calls this is not drawn there at all (see `currentArticleURL`).
    func reloadFromPage() async {
        guard chapters.indices.contains(currentChapterIndex) else { return }
        let article = chapters[currentChapterIndex]
        guard articleLink(of: article) != nil else { return }
        await readFromPage(article)
    }

    /// One article, read off its own page, stored, and put back on screen.
    ///
    /// The chapter's row is corrected in memory as well as on disk, because the redraw
    /// this ends with reads `isDownloaded` off the copy held here: left stale, it would
    /// walk straight past the text just written and throw the same empty-article error
    /// again.
    private func readFromPage(_ article: Chapter) async {
        // A second tap on a fetch already running would take the screen back to loading
        // and fetch the same page twice. The reader has no way to see that the first one
        // is still going — this is a button, not a progress bar.
        guard !isLoading else { return }
        isLoading = true
        error = nil
        do {
            let text = try await env.feeds.fetchFullText(for: article, in: book)
            if let at = chapters.firstIndex(where: { $0.id == article.id }) {
                chapters[at].downloadedAt = Date()
            }
            summaryOnlyArticle = nil
            isLoading = false
            await redraw(article)
            await fetchArticleImages(text, for: article)
        } catch {
            isLoading = false
            self.error = error.localizedDescription
            // Still the same article with the same page behind it, so the offer stands: a
            // publisher that answered 503 once is worth asking twice.
            summaryOnlyArticle = article
        }
    }

    /// Puts a re-read article back on screen.
    ///
    /// Which redraw is right is a fact about the article, not about who asked for it. One
    /// the reader is standing in has to keep its anchor, or a reload would answer "give me
    /// the rest of this" by throwing away the part they had already read. One they are not
    /// standing in is the load that failed — the empty window, or the next article along —
    /// and `retry` is the thing that knows which.
    private func redraw(_ article: Chapter) async {
        guard chapters.indices.contains(currentChapterIndex),
              chapters[currentChapterIndex].id == article.id
        else { return await retry() }
        await jump(toChapterAt: currentChapterIndex, anchor: currentAnchor)
    }

    /// The article's pictures, fetched with its words already on screen.
    ///
    /// Never an error the reader is told about. There is no failure here that leaves them
    /// worse off than the moment before — the article reads either way — and putting a
    /// message over a piece somebody has already started reading would be the first time
    /// this app interrupted a read to report something it had recovered from.
    ///
    /// Re-laid out only if they are still on the piece this was fetched for. A reader who
    /// has moved on has the pictures on disk for when they come back, and rebuilding the
    /// window under them to show pictures in an article behind them would be a jump with
    /// nothing to show for it.
    private func fetchArticleImages(_ text: FeedService.FullText, for article: Chapter) async {
        guard (try? await env.feeds.fetchImages(for: text, chapter: article, in: book)) == true,
              chapters.indices.contains(currentChapterIndex),
              chapters[currentChapterIndex].id == article.id
        else { return }
        await jump(toChapterAt: currentChapterIndex, anchor: currentAnchor)
    }

    /// One chapter, ready to be drawn.
    ///
    /// The one place that decides what a chapter *is*: an article's stored blocks where
    /// there are any, prose everywhere else. Every path that puts a chapter on screen goes
    /// through here, so structure is either available to both renderers or to neither.
    /// One chapter's text, and the trace's record that it was asked for.
    ///
    /// Wrapped around the whole of getting a chapter rather than around the network call,
    /// because what a log has to settle is whether every `fetch` got an answer. A
    /// look-ahead that failed is remembered and said nothing (see `append`), so an
    /// unanswered `fetch` is the shape of the failure that used to leave a reader
    /// watching a spinner that was never coming back.
    private func content(of chapter: Chapter) async throws -> LoadedChapter {
        let began = CACurrentMediaTime()
        env.trace.note("fetch idx=\(chapter.index)")
        do {
            let (content, source) = try await gotContent(of: chapter)
            env.trace.note(
                String(
                    format: "fetchOK idx=%d src=%@ paras=%d after=%.1f",
                    chapter.index, source.rawValue,
                    content.paragraphs.count, CACurrentMediaTime() - began
                )
            )
            return content
        } catch {
            env.trace.note(
                String(
                    format: "fetchFail idx=%d err=%@ after=%.1f",
                    chapter.index, WebFetcher.traceName(of: error),
                    CACurrentMediaTime() - began
                )
            )
            throw error
        }
    }

    /// Where a chapter's text actually came from.
    ///
    /// A different question from `Chapter.isDownloaded`, which is what `fetchOK` used to
    /// report and which says only where the catalog thinks the text ought to live. Read
    /// a book that was never downloaded and every line says `src=net`, however local the
    /// answer really was: the 2026-09-20 device trace said it sixteen times out of
    /// sixteen, each with `after=0.0` beside it, which is not a duration any wire
    /// produces. By TRACE.md's own rule that reads as offline reading having stopped
    /// working — a false alarm pointing at the wrong file, in a log whose whole purpose
    /// is to point at the right one.
    private enum TextSource: String {
        /// Downloaded, and read back from the book's own files.
        case disk
        /// Held by `ChapterCache` from an earlier visit in this install.
        case cache
        /// The one chapter read ahead, already in memory when the reader arrived.
        case ahead
        /// The wire. The only one of the four that costs the reader a wait.
        case net
    }

    private func gotContent(of chapter: Chapter) async throws -> (LoadedChapter, TextSource) {
        if let stored = await storedContent(of: chapter) { return (stored, .disk) }
        let (paragraphs, source) = try await paragraphs(for: chapter)
        return (
            LoadedChapter(
                chapter: renamedAfterFetch(chapter),
                blocks: paragraphs.map(ArticleBlock.paragraph),
                titleLink: articleLink(of: chapter)
            ),
            source
        )
    }

    private func renamedAfterFetch(_ chapter: Chapter) -> Chapter {
        guard let title = try? env.repo.chapterTitle(chapterId: chapter.id),
              title != chapter.title
        else { return chapter }
        var renamed = chapter
        renamed.title = title
        if chapters.indices.contains(chapter.index), chapters[chapter.index].id == chapter.id {
            chapters[chapter.index].title = title
        }
        return renamed
    }

    /// The page an article came from, where there is one worth opening.
    ///
    /// The `Book.kind` gate is the whole of what this adds to `Chapter.webURL`: a novel
    /// chapter carries the address it was fetched from too, and offering to open it would
    /// send the reader to the same text in a browser, wrapped in the site's advertising.
    private func articleLink(of chapter: Chapter) -> URL? {
        book.kind == .feed ? chapter.webURL : nil
    }

    /// What is on the device, or nil.
    ///
    /// Local text wins: a downloaded chapter must be readable with no network at all, which
    /// is the entire point of downloading it.
    private func storedContent(of chapter: Chapter) async -> LoadedChapter? {
        guard chapter.isDownloaded else { return nil }
        // Only a subscription has blocks, and only ones taken in since this app learned
        // about structure. Everything else reads its text and is prose — including an
        // article stored before then, which is why this falls through rather than failing.
        if book.kind == .feed, let blocks = await storedBlocks(for: chapter), !blocks.isEmpty {
            return LoadedChapter(
                chapter: chapter, blocks: blocks,
                imageDirectory: env.files.imageDirectory(
                    siteId: book.siteId, siteBookId: book.siteBookId,
                    siteChapterId: chapter.siteChapterId
                ),
                subtitle: Self.subtitle(of: chapter),
                titleLink: articleLink(of: chapter)
            )
        }
        guard let text = await storedParagraphs(for: chapter), !text.isEmpty,
              !BookService.isRefusalPage(text)
        else { return nil }
        return LoadedChapter(
            chapter: chapter, paragraphs: text, titleLink: articleLink(of: chapter)
        )
    }

    /// The date an article was published, as the line under its title.
    ///
    /// Only for an article that has one — a feed that publishes no dates is a feed where
    /// the reader gets the title alone, which is still the boundary they had before.
    private static func subtitle(of chapter: Chapter) -> String? {
        chapter.publishedAt?.formatted(date: .abbreviated, time: .shortened)
    }

    /// Then whatever reading online left behind. That is a weaker claim than a
    /// download — `ChapterCache` may have thrown the chapter away to stay under its
    /// ceiling, and it is asked for the chapter rather than told about it — but when
    /// it does have one, scrolling back up a chapter costs a disk read instead of a
    /// trip to the site. Which is also the polite thing: the page has not changed
    /// since the reader passed it two minutes ago.
    private func paragraphs(for chapter: Chapter) async throws -> ([String], TextSource) {
        if let cached = await env.cache.paragraphs(of: book, siteChapterId: chapter.siteChapterId) {
            return (cached, .cache)
        }
        switch readAheadPhase {
        case .fetching(let id) where id == chapter.id:
            // The read-ahead is already asking for exactly this page. Waiting joins
            // that request; fetching here instead would queue a second copy behind it
            // in the fetcher and pay for the page twice — on the slow sites, the
            // difference between a pause at the seam and a page that will not turn.
            await readAheadTask?.value
        case .pacing(let id) where id == chapter.id:
            // Still waiting its polite turn. The reader arriving is what makes the
            // request no longer speculative, and politeness delays are only for
            // speculation — abandon the pause and ask directly.
            readAheadTask?.cancel()
            readAheadPhase = nil
        default:
            break
        }
        if let readAhead, readAhead.chapterId == chapter.id {
            self.readAhead = nil
            return (readAhead.paragraphs, .ahead)
        }
        // An article's text arrives with the refresh that found it, so reaching here
        // means there never was any: a feed that published a headline and a link and no
        // body, or one whose markup would not read. Saying so is the honest answer, and
        // it is a different one from the reader having deleted something.
        if book.kind == .feed { throw FeedService.FeedError.emptyArticle }
        guard let rule = env.sites.rule(id: book.siteId) else {
            // An imported book has no site to fall back to. Reaching here means
            // its text is gone from disk — deleted from the storage screen — and
            // re-importing the file is the only way back, so say that instead of
            // reporting a bad URL for a book that never had one.
            if book.isLocal { throw LocalBookError.contentDeleted }
            throw BookService.ServiceError.badURL
        }
        let fetched = try await env.bookService.chapterParagraphs(rule: rule, chapter: chapter)
        env.cache.store(paragraphs: fetched, of: book, siteChapterId: chapter.siteChapterId)
        return (fetched, .net)
    }

    /// Reads a downloaded chapter off the main actor.
    ///
    /// The read itself is small, but it lands in the middle of the scroll that asked for
    /// it — the reader is at the seam between two chapters when this runs — and a
    /// filesystem hit on the main thread there is a stutter they can see. Only the file
    /// store crosses over, which is a path and a `FileManager`; the database is not
    /// touched, because "is it downloaded" was answered by the row already in hand.
    private func storedParagraphs(for chapter: Chapter) async -> [String]? {
        let files = env.files
        let siteId = book.siteId
        let siteBookId = book.siteBookId
        let siteChapterId = chapter.siteChapterId
        return await Task.detached(priority: .userInitiated) {
            try? files.readParagraphs(
                siteId: siteId, siteBookId: siteBookId, siteChapterId: siteChapterId
            )
        }.value
    }

    /// An article's blocks, off the main actor for the reason above — and rather more so:
    /// this is a JSON decode of a whole article, not a split on newlines.
    private func storedBlocks(for chapter: Chapter) async -> [ArticleBlock]? {
        let files = env.files
        let siteId = book.siteId
        let siteBookId = book.siteBookId
        let siteChapterId = chapter.siteChapterId
        return await Task.detached(priority: .userInitiated) {
            files.readBlocks(siteId: siteId, siteBookId: siteBookId, siteChapterId: siteChapterId)
        }.value
    }

    /// Fetches the chapter after the last one on screen, at a random remove,
    /// so that scrolling into it shows text instead of a spinner.
    ///
    /// Only for chapters that are *not* downloaded — a downloaded one is already
    /// instant. It goes through the shared pacer for the same reason downloads
    /// do: read-ahead is the app fetching a page nobody asked for yet, and it
    /// should not add up with a download run into a burst.
    ///
    /// Failures are swallowed on purpose. This is speculative work; if it does
    /// not land, scrolling down simply fetches the chapter the normal way and
    /// reports any error there, where the user can see it in context.
    private func startReadingAhead() {
        guard let last = loaded.last else { return }
        let nextIndex = last.chapter.index + 1
        guard chapters.indices.contains(nextIndex) else { return }
        let next = chapters[nextIndex]
        guard !next.isDownloaded, readAhead?.chapterId != next.id,
              let rule = env.sites.rule(id: book.siteId)
        else { return }

        readAheadTask?.cancel()
        // The phase is written here and inside the task, never by the task being
        // replaced: a superseded task finds itself cancelled when it wakes and
        // returns without touching anything, so it cannot smear its state over the
        // read-ahead that replaced it.
        readAheadPhase = .pacing(chapterId: next.id)
        readAheadTask = Task { [weak self] in
            guard let self else { return }
            // A chapter already in the cache is read back instead of asked for. Not for
            // the speed — `paragraphs(for:)` would find it there in any case — but
            // because the alternative is a request nobody needs for text this device
            // already has, which is exactly the traffic the pacer exists to avoid.
            if let cached = await self.env.cache.paragraphs(
                of: self.book, siteChapterId: next.siteChapterId
            ) {
                guard !Task.isCancelled else { return }
                self.readAheadPhase = nil
                self.readAhead = (chapterId: next.id, paragraphs: cached)
                return
            }
            await self.env.pacer.pace(host: rule.host)
            guard !Task.isCancelled else { return }
            self.readAheadPhase = .fetching(chapterId: next.id)
            guard let paragraphs = try? await self.env.bookService.chapterParagraphs(
                rule: rule, chapter: next
            ) else { return }
            guard !Task.isCancelled else { return }
            self.env.cache.store(
                paragraphs: paragraphs, of: self.book, siteChapterId: next.siteChapterId
            )
            self.readAhead = (chapterId: next.id, paragraphs: paragraphs)
        }
    }

    /// Leaving the reader: stop reading ahead. Continuing to fetch pages for a
    /// screen nobody is looking at is the definition of impolite traffic.
    func stopReading() {
        readAheadTask?.cancel()
        readAheadTask = nil
        readAheadPhase = nil
        persistProgress()
    }

    // MARK: Progress

    /// Records where the scrolling renderer says the reader is.
    ///
    /// The counterpart of `notePage`, and as authoritative. The renderer states a place
    /// off a scroll offset it set itself, against columns it laid out itself, so there
    /// is no viewport to second-guess: the arrival gate, the reflow-deafness window and
    /// the consistency check that used to guard this all existed because a lazy
    /// container reported rows at estimated offsets while it settled, and a single
    /// lying frame could move both the reader and the stored position a chapter.
    ///
    /// The `characterOffset` is real here, unlike in the renderer this replaces. A
    /// laid-out column knows which character the top line of the window starts on, and
    /// that is what makes a mode switch land on the same *line* rather than at the top
    /// of the paragraph the line happens to be in — which, in books whose paragraphs
    /// run taller than a screen, is pages away.
    func notePlace(_ place: ReaderPlace) {
        // Compared before writing because this arrives on scrolled frames, and an
        // `@Observable` write is a notification whether or not the value changed.
        if currentChapterIndex != place.chapterIndex { currentChapterIndex = place.chapterIndex }
        if currentAnchor != place.anchor { currentAnchor = place.anchor }
        if reportedFraction != place.fraction { reportedFraction = place.fraction }
        persistProgress(.reading)
        tracePlace("scroll")
    }

    /// Records the page the paginated reader settled on.
    ///
    /// Separate from `viewportChanged` because a page is authoritative: the renderer
    /// says where it landed, once, with no viewport to second-guess it. This is also
    /// the one path that can record a real `characterOffset` — a page knows which
    /// character it opens on.
    /// - Parameter fraction: the share the page itself displays, taken rather than
    ///   recomputed from the anchor. A page measures to its own *end* — that is what
    ///   makes the last page read 100% — while the anchor names where the page begins.
    ///   Recomputing here would store a number a couple of percent behind the one the
    ///   reader was just looking at, and the shelf would show the difference.
    func notePage(chapterIndex: Int, anchor: TextAnchor, fraction: Double) {
        currentChapterIndex = chapterIndex
        currentAnchor = anchor
        reportedFraction = fraction
        persistProgress(.reading)
        tracePlace("page")
    }

    /// Records where the voice has reached, for a reader who is listening rather than
    /// looking.
    ///
    /// The third way a position arrives, and the only one with nothing on screen behind
    /// it: a locked phone draws no frames, so neither renderer reports anything for as
    /// long as the listening lasts. Without this an hour of a book read aloud in somebody's
    /// pocket would be written down as the paragraph their eye last saw — and if the
    /// process were killed in the meantime, that is where they would come back to.
    ///
    /// The share is dropped rather than restated, which makes `currentFraction` measure
    /// the anchor itself. Both renderers report a share measured to the *bottom* of what
    /// is shown, and there is nothing shown: the sentence being spoken is the whole of
    /// what the reader has reached.
    func noteSpoken(chapterIndex: Int, anchor: TextAnchor) {
        if currentChapterIndex != chapterIndex { currentChapterIndex = chapterIndex }
        if currentAnchor != anchor { currentAnchor = anchor }
        if reportedFraction != nil { reportedFraction = nil }
        persistProgress(.reading)
        tracePlace("voice")
    }

    /// Gives back every chapter more than `reach` either side of the one being read.
    ///
    /// The scroll gains chapters in both directions, and until this was called routinely
    /// nothing took them out again: `jump` empties the array, but a reader who simply
    /// keeps going never calls it, so one session held every chapter it had crossed.
    ///
    /// The comment this replaces said a chapter was about seventy kilobytes, and
    /// therefore too cheap to be worth trimming as a matter of course. That was the size
    /// of the *text*. Measured on the stress book (STATUS, 2026-09-20): the window grew
    /// to thirty-five chapters over thirty-three minutes of continuous reading and
    /// resident memory tracked it exactly, at **1.65 MB a chapter** — because what a
    /// loaded chapter really costs is its laid-out column, and the text is four per cent
    /// of it. An evening of listening is a couple of hundred megabytes that nothing ever
    /// gives back, in the one case where nobody is looking at the screen to notice.
    ///
    /// - Parameter reach: how many chapters either side survive. One under real memory
    ///   pressure, where the trade is everything for staying alive; `loadedReach` as a
    ///   matter of course, which is wide enough that turning back to re-read never costs
    ///   a fetch.
    func dropDistantChapters(keeping reach: Int) {
        guard let current = loaded.firstIndex(where: {
            $0.chapter.index == currentChapterIndex
        }) else { return }
        let keep = max(0, current - reach)...min(loaded.count - 1, current + reach)
        guard keep.count < loaded.count else { return }
        // Read before the array is replaced, and reported because they are the check: a
        // `cur` outside `lo..hi` would mean the trim threw away the chapter being read.
        let lowest = loaded[keep.lowerBound].chapter.index
        let highest = loaded[keep.upperBound].chapter.index
        loaded = Array(loaded[keep])
        probe(
            "drop keeping=\(keep.count) cur=\(currentChapterIndex) "
                + "lo=\(lowest) hi=\(highest)"
        )
        // The renderer takes care of where the reader ends up: it records their anchor,
        // restacks what is left and puts them back on it — see
        // `ReaderScrollCoordinator.dropChaptersNoLongerLoaded`.
    }

    /// Trims the window as it grows, rather than waiting for the system to ask.
    ///
    /// Not while a finger is on the glass. A pan and its deceleration both carry a
    /// destination computed before the content above the reader got shorter, which is the
    /// same reason `showPreviousChapter` waits for the same moment — and a trim is never
    /// urgent enough to argue with a gesture.
    ///
    /// Nor while a tapped turn is still travelling, which the 2026-09-20 device trace
    /// showed was *every* trim rather than an unlucky few: the turn is what asks for the
    /// next chapter, the chapter arriving is what trims, so the trim lands inside the
    /// turn's own animation by construction — seven times out of seven, 0.1 to 0.3s after
    /// a `turn` line, all of them `touch=0`. Taking a chapter out from above the reader
    /// moves ten thousand points of content under an absolute offset that is already in
    /// the air and cannot be re-aimed.
    private func trimLoadedWindow() {
        guard !isTouching, !isTurning else { return }
        dropDistantChapters(keeping: loadedReach)
    }

    /// Re-aims the scrolling reader at the current position without re-fetching.
    ///
    /// Used when the renderer changes under a chapter that is already in memory: a
    /// chapter read online is held nowhere else, so going through `jump` would spend a
    /// network round trip to show text the app is already holding.
    func retarget() {
        guard currentLoadedChapter != nil else { return }
        scrollTarget = ScrollTarget(chapterIndex: currentChapterIndex, anchor: currentAnchor)
    }

    /// How far through the chapter the reader is, as the renderer on screen measures it.
    ///
    /// Nil only when no chapter is loaded, which is the same moment `currentPosition` has
    /// no chapter to name.
    ///
    /// Both renderers report their own share — a page measures to its end, a scrolled
    /// window to the bottom of the screen — and this prefers what they said. The fallback
    /// measures the anchor, which is the top of the screen and therefore an
    /// under-statement; it is reached only in the moment between a chapter loading and
    /// the first frame being reported.
    var currentFraction: Double? {
        if let reportedFraction { return reportedFraction }
        guard let current = currentLoadedChapter else { return nil }
        return TextAnchor.claimedShare(currentAnchor.fraction(in: current.paragraphs))
    }

    /// Writes the position down, as often as `ProgressWriteRule` allows.
    ///
    /// Every way of *leaving* a position goes through here with `.leaving`: changing
    /// chapter, closing the book, and the app going to the background. That last one is
    /// why reading itself also offers positions: a process suspended in the background
    /// can be killed without ever coming back, and until this existed everything since
    /// the chapter was opened went with it.
    func persistProgress(_ occasion: ProgressWriteRule.Occasion = .leaving) {
        guard !loaded.isEmpty, let position = currentPosition else { return }
        guard writeRule.shouldWrite(position, occasion: occasion) else {
            // Refused means the row already holds this position — a throttled
            // `.reading` write got there first, and those deliberately tell nobody.
            // Leaving still has to publish, or the shelf keeps showing wherever the
            // previous session ended until something unrelated reloads it — which is
            // what "reading during a download loses my progress" turned out to be.
            if occasion == .leaving { env.publishProgress(bookId: book.id) }
            return
        }
        env.recordProgress(
            book: book,
            position: position,
            fraction: currentFraction,
            publish: occasion == .leaving
        )
    }

    /// Marks the article the reader has arrived at as read.
    ///
    /// On arrival rather than on leaving, which is what every feed reader does and what a
    /// reader expects: the badge has to fall as they work down the list, not once they
    /// close the book. Scrolling through a subscription therefore marks each article as it
    /// comes into view, which is the same gesture stated continuously.
    ///
    /// Subscriptions only. A novel chapter has no such flag — see `Chapter.readAt` — and
    /// its "new" marker is about what the site published, which reading cannot change.
    ///
    /// The in-memory catalog is updated alongside the database so that the reader's own
    /// chapter list, which is drawn from this array, drops the unread mark without
    /// re-querying. The guard on it is not just an optimisation: this fires on every
    /// chapter boundary a scroll crosses, including back over ground already covered.
    private func markCurrentArticleRead() {
        guard book.kind == .feed, chapters.indices.contains(currentChapterIndex) else { return }
        let article = chapters[currentChapterIndex]
        guard article.isUnread else { return }
        guard env.setArticlesRead(true, book: book, siteChapterIds: [article.siteChapterId])
        else { return }
        chapters[currentChapterIndex].readAt = Date()
    }

    // MARK: Saved positions

    /// One button both saves and unsaves, because the filled icon is the only thing
    /// on screen that says this page is already saved — so the tap that produced it
    /// has to be the tap that undoes it.
    ///
    /// No confirmation, matching the library's rule: the app asks before a delete
    /// that destroys text it cannot fetch again (`LibraryView`), and the sentence a
    /// bookmark points at stays exactly where it was.
    func toggleBookmark() {
        guard let position = currentPosition else { return }
        let id = ReadingBookmark.makeId(bookId: book.id, position: position)
        if bookmarkedIDs.contains(id) {
            try? env.repo.removeReadingBookmark(id: id)
            bookmarkedIDs.remove(id)
        } else {
            _ = try? env.repo.addReadingBookmark(
                bookId: book.id, position: position, excerpt: currentExcerpt()
            )
            bookmarkedIDs.insert(id)
        }
    }

    /// Captured at save time rather than looked up when the list is drawn: the text
    /// of a chapter read online is held in memory only, so by the time the list
    /// appears there may be nothing left to quote.
    private func currentExcerpt() -> String? {
        guard let chapter = currentLoadedChapter else { return nil }
        return currentAnchor.excerpt(in: chapter.paragraphs)
    }

    // MARK: Highlights

    func highlights(inChapter siteChapterId: String) -> [TextHighlight] {
        highlightsByChapter[siteChapterId] ?? []
    }

    /// No confirmation and no undo prompt, matching the bookmark button: the mark is
    /// visible the instant it is made, and the way to undo it is to tap it.
    func addHighlight(siteChapterId: String, selection: TextSelection) {
        guard let stored = try? env.repo.addHighlight(
            bookId: book.id, siteChapterId: siteChapterId, selection: selection
        ) else { return }
        var marks = highlightsByChapter[siteChapterId] ?? []
        // The repository is idempotent on the span, so re-marking a passage returns the
        // row that is already on screen; appending it again would paint it twice.
        guard !marks.contains(where: { $0.id == stored.id }) else { return }
        marks.append(stored)
        highlightsByChapter[siteChapterId] = marks
    }

    func removeHighlight(_ highlight: TextHighlight) {
        try? env.repo.removeHighlight(id: highlight.id)
        highlightsByChapter[highlight.siteChapterId]?.removeAll { $0.id == highlight.id }
    }
}

// MARK: - Appearance sheet

struct ReaderSettingsSheet: View {
    @Bindable var settings: ReaderSettings
    /// Which book the sheet was opened from, so the page-turning control can be about
    /// this one. Everything else in here is about the reader's eyes and is the same
    /// wherever it is set — see `ReadingAppearanceSections.book`.
    let book: Book
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                ReadingAppearanceSections(settings: settings, book: book)
            }
            // One title, even opened on a comic, where the only control in here is the page
            // turning. Naming the sheet after it put 翻頁方式 directly above the section
            // header that already says 翻頁方式, and a heading repeated twice in four lines
            // reads as a mistake rather than as emphasis.
            .navigationTitle("reader.settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("common.done") { dismiss() }
                }
            }
        }
    }
}
