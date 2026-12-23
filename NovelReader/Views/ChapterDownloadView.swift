import SwiftUI

/// Picking exactly which chapters to keep on the device.
///
/// The book screen only offers "all" and "none", which is the wrong granularity
/// for a 1300-chapter novel: people download the arc they are reading, and clear
/// the arcs they have finished. This screen is that middle ground — select a
/// range, download it, and later select the same rows and delete them.
///
/// Selection is by chapter id rather than by index so that a catalog refresh
/// arriving mid-selection cannot silently reassign the ticks to other chapters.
struct ChapterDownloadView: View {
    let book: Book

    @Environment(AppEnvironment.self) private var env
    @State private var chapters: [Chapter] = []
    @State private var size: Int64 = 0
    @State private var selection: Set<String> = []
    @State private var query = ""
    @State private var confirmingDelete = false
    /// Where a long-pressed range extends from: the chapter most recently ticked or
    /// unticked on its own. An anchor rather than filling between any two taps, because
    /// scattered picking — three arcs' worth of single ticks — is this screen's other
    /// job, and taps that quietly select everything in between would take it away. A
    /// long press is the reader saying "through to here"; a tap keeps meaning one row.
    @State private var rangeAnchor: RangeAnchor?
    @State private var tickDrag = TickDrag()

    /// The chapter a range starts from, and whether that tap ticked it or unticked it.
    ///
    /// Both ways because clearing an arc is as much this screen's job as picking one.
    private struct RangeAnchor: Equatable {
        let id: String
        let ticks: Bool
    }

    private var rule: SiteRule? { env.sites.rule(id: book.siteId) }

    private var filtered: [Chapter] { Self.matching(query, in: chapters) }

    private static func matching(_ query: String, in chapters: [Chapter]) -> [Chapter] {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return chapters }
        return chapters.filter { $0.title.localizedStandardContains(trimmed) }
    }

    private var selectedChapters: [Chapter] { chapters.filter { selection.contains($0.id) } }
    /// Lazily, for the reason given on `BookDetailView.downloadedCount`.
    private var downloadedCount: Int { chapters.lazy.filter(\.isDownloaded).count }
    /// Only chapters that are actually missing are worth queueing.
    private var selectedPending: [Chapter] { selectedChapters.filter { !$0.isDownloaded } }
    private var selectedDownloaded: [Chapter] { selectedChapters.filter(\.isDownloaded) }

    var body: some View {
        List(selection: $selection) {
            Section {
                LabeledContent("book.downloaded \(downloadedCount) \(chapters.count)") {
                    Text(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                        .foregroundStyle(.secondary)
                }
                // One element, so the count and the size are read together — and so a
                // walk can ask this row what is on the device instead of counting
                // rows past two section headers.
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("downloads.summary")
                .background {
                    EnclosingScrollView {
                        [tickDrag, chapters = $chapters, query = $query, selection = $selection, anchor = $rangeAnchor]
                        scrollView in
                        guard let list = scrollView as? UICollectionView else { return }
                        tickDrag.attach(
                            to: list,
                            rows: { Self.matching(query.wrappedValue, in: chapters.wrappedValue).map(\.id) },
                            selection: selection,
                            ended: { anchor.wrappedValue = RangeAnchor(id: $0, ticks: $1) }
                        )
                    }
                }
            }

            Section {
                Button {
                    start(chapters)
                } label: {
                    Label("downloads.downloadAll", systemImage: "arrow.down.circle")
                }
                .accessibilityIdentifier("downloads.all")
                .disabled(rule == nil || downloadedCount == chapters.count)

                Button(role: .destructive) {
                    confirmingDelete = true
                } label: {
                    Label("downloads.deleteAll", systemImage: "trash")
                }
                .accessibilityIdentifier("downloads.deleteAll")
                .disabled(downloadedCount == 0)
            }

            Section {
                // Resolved once for the list, not once per row. `lastReadIndex(in:)`
                // scans the catalog, so reading it inside the loop is quadratic — a
                // thirteen-hundred-chapter book spent the best part of a million string
                // comparisons on every pass, and the download screen re-evaluates on
                // every chapter that lands.
                let lastReadIndex = book.lastReadIndex(in: chapters)
                ForEach(filtered) { chapter in
                    let marked = chapter.isMarked(for: book.kind, lastReadIndex: lastReadIndex)
                    ChapterRow(chapter: chapter, isMarked: marked, kind: book.kind)
                        .tag(chapter.id)
                        // Here rather than inside `ChapterRow`, which the book screen
                        // also draws: this names a row on *this* screen, for a walk
                        // that cannot know a live site's chapter titles.
                        .accessibilityIdentifier("downloads.chapter")
                        // Simultaneous, not `onLongPressGesture`: an exclusive
                        // recognizer on the row makes the list's own edit-mode tap
                        // wait on it, and ticking one chapter stops working — the
                        // screen's basic gesture lost to its convenience one.
                        .simultaneousGesture(
                            LongPressGesture().onEnded { _ in extendSelection(to: chapter) }
                        )
                }
            } header: {
                Text("book.catalog \(chapters.count)")
            } footer: {
                // Said on the screen because a gesture with no affordance is a
                // feature that only its author uses.
                Text("downloads.rangeHint")
            }
        }
        .onChange(of: selection) { old, new in
            // A single tick or untick moves the anchor; a range fill or "select all"
            // changes many at once and deliberately does not — the anchor is about
            // the reader's last single choice. An anchor whose row has since been
            // turned the other way is gone: a range would start from a row that no
            // longer says what the range should do.
            let added = new.subtracting(old)
            let removed = old.subtracting(new)
            if added.count == 1, removed.isEmpty, let id = added.first {
                rangeAnchor = RangeAnchor(id: id, ticks: true)
            } else if removed.count == 1, added.isEmpty, let id = removed.first {
                rangeAnchor = RangeAnchor(id: id, ticks: false)
            }
            if let anchor = rangeAnchor, new.contains(anchor.id) != anchor.ticks { rangeAnchor = nil }
        }
        .environment(\.editMode, .constant(.active))
        .searchable(text: $query, placement: .navigationBarDrawer, prompt: Text("book.catalog.search"))
        .navigationTitle("downloads.title")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button(selection.count == chapters.count ? "downloads.selectNone" : "downloads.selectAll") {
                    // Toggles over *all* chapters, not the filtered ones: the
                    // button reads "select all", and quietly meaning "all the
                    // ones matching your search" is how people lose a selection.
                    selection = selection.count == chapters.count ? [] : Set(chapters.map(\.id))
                }
                .accessibilityIdentifier("downloads.selectAll")
            }
        }
        // The queue takes the slot the selection bar vacates, so the tap that started it
        // has somewhere to show. Never both: a selection is the reader picking the *next*
        // thing to queue, and that is the one moment the bar has something more useful to
        // say than how the last queue is getting on.
        .safeAreaInset(edge: .bottom) {
            if !selection.isEmpty {
                selectionBar
            } else {
                DownloadQueueBar(bookId: book.id)
            }
        }
        .confirmationDialog("downloads.deleteAll.confirm", isPresented: $confirmingDelete) {
            Button("downloads.deleteAll", role: .destructive) {
                try? env.downloads.delete(.book(book))
                env.reclaimDeletedDownloads()
                reload()
            }
        }
        .task { reload() }
        .task(id: downloadedCount) {
            let downloads = env.downloads
            let bytes = await Task.detached { downloads.size(of: .book(book)) }.value
            if !Task.isCancelled { size = bytes }
        }
        // Watched from a view of its own, as the queue bar is drawn from one. Read in this
        // body, `progress` tied it to every landing chapter twice — once for the read, once
        // for the reload that followed — and each pass walks every row of the catalog:
        // 160ms a chapter against 100ms for one pass, on an XR with a 4,232-chapter book.
        .background { LandingWatcher(onLanded: reload) }
        .onChange(of: env.downloader.status) { _, _ in reload() }
    }

    private var selectionBar: some View {
        HStack(spacing: 12) {
            // Clearing the ticks needs its own button: the toolbar one flips to
            // "deselect all" only once *everything* is selected, which is no help
            // after ticking three chapters by hand.
            Button {
                selection = []
            } label: {
                Label("downloads.clearSelection", systemImage: "xmark.circle")
            }
            .accessibilityIdentifier("downloads.clearSelection")

            Text("downloads.selected \(selection.count)")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("downloads.selectedCount")
            Spacer()
            Button {
                start(selectedChapters)
                selection = []
            } label: {
                Label("downloads.download", systemImage: "arrow.down.circle")
            }
            .accessibilityIdentifier("downloads.downloadSelected")
            .disabled(rule == nil || selectedPending.isEmpty)

            Button(role: .destructive) {
                try? env.downloads.delete(selectedDownloaded.map(\.siteChapterId), of: book)
                env.reclaimDeletedDownloads()
                selection = []
                reload()
            } label: {
                Label("downloads.delete", systemImage: "trash")
            }
            .accessibilityIdentifier("downloads.deleteSelected")
            .disabled(selectedDownloaded.isEmpty)
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.bordered)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
    }

    /// Ticks everything from the anchor through `chapter`, both ends included — or
    /// unticks it, when the anchor was a row unticked.
    ///
    /// Over the *filtered* rows, not the whole catalog: with a search narrowing the
    /// list, the rows between two results are not on screen, and selecting what
    /// cannot be seen is how people delete chapters they never chose. Without a
    /// live anchor the press falls back to ticking the one row, which also plants
    /// the anchor — so press, then press, works the same as tap, then press.
    private func extendSelection(to chapter: Chapter) {
        let rows = filtered
        guard let anchor = rangeAnchor,
              let from = rows.firstIndex(where: { $0.id == anchor.id }),
              let to = rows.firstIndex(where: { $0.id == chapter.id })
        else {
            selection.insert(chapter.id)
            rangeAnchor = RangeAnchor(id: chapter.id, ticks: true)
            return
        }
        let range = rows[min(from, to)...max(from, to)].map(\.id)
        if anchor.ticks {
            selection.formUnion(range)
        } else {
            selection.subtract(range)
        }
        rangeAnchor = RangeAnchor(id: chapter.id, ticks: anchor.ticks)
    }

    /// Through the environment rather than straight to the queue: on a metered
    /// connection under the Wi-Fi-only policy this asks before spending data.
    private func start(_ wanted: [Chapter]) {
        guard let rule else { return }
        env.requestDownload(book: book, rule: rule, chapters: wanted)
    }

    private func reload() {
        chapters = (try? env.repo.chapters(bookId: book.id)) ?? []
        // A chapter deleted elsewhere must not stay ticked in a stale selection.
        let live = Set(chapters.map(\.id))
        selection = selection.intersection(live)
    }
}

/// What the download button actually did, where the reader was looking when they
/// pressed it.
///
/// The queue has always had a progress row, in the summary section at the top of the
/// list — which is nowhere near anybody picking an arc out of a 1300-chapter book.
/// From down there the whole visible answer to "download" was the ticks vanishing,
/// which is also what an accidental deselect looks like, and the only way to find out
/// a queue existed at all was to leave for the download manager.
///
/// The book's state line rides along because a *paused* queue is the case a bare progress bar
/// reads worst: stalled at a third with no word about why is the reading that sends
/// someone to the download manager all over again.
///
/// A view of its own so that a landing chapter redraws this bar and not the screen's
/// list — see `ChapterDownloadView.body`.
private struct DownloadQueueBar: View {
    let bookId: String

    @Environment(AppEnvironment.self) private var env

    var body: some View {
        if let job = env.downloader.job(for: bookId) {
            VStack(alignment: .leading, spacing: 4) {
                ProgressView(value: job.fraction) {
                    Text("book.download.progress \(job.completed) \(job.total)")
                        .font(.footnote)
                }
                if let state = env.downloader.describe(job) {
                    Text(state)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.bar)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("downloads.queue")
        }
    }
}

/// Calls back each time a chapter of the running queue lands, so that the screen that
/// wants to know does not have to read the queue's progress in its own body.
private struct LandingWatcher: View {
    let onLanded: () -> Void

    @Environment(AppEnvironment.self) private var env

    var body: some View {
        Color.clear.onChange(of: env.downloader.landed) { _, _ in onLanded() }
    }
}
