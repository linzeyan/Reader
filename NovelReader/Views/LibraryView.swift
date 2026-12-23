import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Pushes a chapter onto the shelf's stack, for the book screen: its catalog rows are
/// tapped rather than linked — see `BookDetailView.catalogRow` for what a link per
/// chapter cost — and a tap, unlike a link, has to be handed the stack it pushes onto.
///
/// An action in the manner of `OpenURLAction` rather than the path itself: the book screen
/// pushes a chapter and has no business rewriting the route beneath it.
struct OpenReadingAction: Equatable {
    fileprivate let append: (ReadingTarget) -> Void

    func callAsFunction(_ target: ReadingTarget) { append(target) }

    // Every one of these appends to the same stack, so any two are the same action. Left
    // to compare closures, which cannot be compared, each redraw of the shelf would hand
    // the book screen a "different" action and redraw it too.
    static func == (lhs: Self, rhs: Self) -> Bool { true }
}

extension EnvironmentValues {
    @Entry var openReading: OpenReadingAction? = nil
}

/// Requirement 3: bookmarks, grouped per source.
///
/// Grouping is by site *by default* rather than one flat list because the same
/// novel is often bookmarked on two sites (different translations, different
/// update speeds) and a flat list makes those look like duplicates. Someone who
/// reads from a single source has no such problem, so the grouping is a toggle.
///
/// The arrangement itself is not decided here — `LibraryShelf` sorts, groups and
/// filters, this view draws the result. That split is what makes the ordering
/// rules testable without a simulator.
struct LibraryView: View {
    @Environment(AppEnvironment.self) private var env
    @State private var adding = false
    @State private var picking = false
    @State private var exportingSubscriptions = false
    /// 0…1 while an import runs, nil otherwise — so it doubles as "busy".
    @State private var importProgress: Double?
    @State private var renaming: Book?
    @State private var draftName = ""
    /// The imported book a swipe is about to destroy. Only imported books get
    /// asked about, because only they have nowhere to come back from.
    @State private var confirmingLocalDelete: Book?
    /// Whether the "mark every subscription read" question is on screen.
    ///
    /// Asked at all — unlike the per-subscription mark, which is one tap and no question —
    /// because this one reaches every feed on the shelf, and the thing it clears is the
    /// only record of what the reader has not got to yet. There is no undo for it.
    @State private var confirmingMarkAllRead = false
    /// Held so the reading history's handoff can lay down a whole route — shelf,
    /// book screen, reader — replacing whatever was there. See `consumeHandoff`.
    @State private var path = NavigationPath()
    /// Where each shelf was left — see `ShelfPositions`.
    @State private var positions = ShelfPositions()

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                let sections = env.shelf
                if env.shelfBooks.isEmpty {
                    emptyState
                } else if sections.isEmpty {
                    // Reachable only through the filter, and it has to offer the
                    // way out: a shelf that looks empty with books on it is the one
                    // state a persisted filter can leave someone stranded in.
                    filteredEmptyState
                } else {
                    list(sections)
                        // A list per shelf. One list that only swapped its rows kept the
                        // offset the other shelf was left at, so the comics opened at
                        // whatever depth the novels had been scrolled to. Each shelf's own
                        // place is put back by `ShelfPositions` when its list comes up.
                        .id(env.mediaMode)
                }
            }
            // From the screen's edge, so it cannot be mistaken for a row's own swipe — see
            // `ShelfEdgeSwipe`. On the empty states too: a swipe that worked on a full
            // shelf and did nothing on an empty one would read as broken.
            .background { ShelfEdgeSwipe(onSwipe: stepShelf) }
            .navigationTitle("tab.library")
            // At the stack's root rather than on the shelf list, for the same reason
            // the history used to declare them at its root: the handoff lays the
            // reader down straight after the book, before the book screen has had a
            // chance to declare anything of its own. Both types are declared here and
            // nowhere deeper: a stack uses only the declaration closest to its root,
            // so a second one on the book screen would be dead weight — which is
            // exactly what it was, announced at every launch by the runtime.
            .navigationDestination(for: Book.self) { BookDetailView(book: $0) }
            // The one place a book turns into a reader, which is why the history's
            // handoff works across media without knowing anything about either: it lays
            // down a route and this decides what the end of it is.
            .navigationDestination(for: ReadingTarget.self) { target in
                switch target.book.kind {
                // An article is text, and the reader that draws text is this one. That a
                // subscription needed no reader of its own is the whole return on filing
                // a feed as a book and an article as a chapter.
                case .novel, .feed: ReaderView(book: target.book, position: target.position)
                case .comic: ComicReaderView(book: target.book, position: target.position)
                }
            }
            .onAppear {
                consumeHandoff()
                consumeSharedLinks()
            }
            .onChange(of: env.readingHandoff) { _, _ in consumeHandoff() }
            .onChange(of: env.sharedLinksPending) { _, _ in consumeSharedLinks() }
            .toolbar {
                // Leading, away from the two buttons that add books: those are
                // actions and this is a view control, and putting it on the same
                // side would push them around every time an icon changed.
                //
                // Hidden on an empty shelf, where there is nothing to arrange and
                // the two ways to add a book are the only thing worth looking at.
                if !env.shelfBooks.isEmpty {
                    ToolbarItem(placement: .topBarLeading) { arrangeMenu }
                }
                // Never hidden, unlike the menu above it: switching modes is how
                // someone gets *off* an empty comic shelf and back to the novels they
                // have, so it is the one control that has to be there when there is
                // nothing else on the screen.
                //
                // Beside the large title rather than tucked against it. Nothing places
                // a control on the title's own line without giving the large title up,
                // and the shelf keeping the same heading as the other three tabs was
                // worth more than the last few points of proximity.
                ToolbarItem(placement: .topBarLeading) { MediaModePicker() }
                // Two buttons rather than one menu: the ways in are not
                // interchangeable — one fetches from a site, the other reads a file
                // already on the device — and neither is worth burying behind an
                // extra tap.
                //
                // Not gated on having a source. A pasted address with no rule behind
                // it is where a rule gets worked out — see `addPastedBook` — so a
                // fresh install's first book is also how it gets its first source.
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        adding = true
                    } label: {
                        Label("library.add", systemImage: "plus")
                    }
                    .accessibilityIdentifier("library.add")
                    .disabled(importProgress != nil)
                }
                // On every shelf, taking a different kind of file on each. What a
                // file can be imported *as* is decided by its type — text is a
                // novel, an archive of pictures is a comic, a list of addresses is
                // subscriptions — so the shelf the reader is looking at is what says
                // which one to offer. Offering the wrong one would take a file,
                // succeed, and put the result on the shelf they are not looking at,
                // which is indistinguishable from having failed.
                ToolbarItem(placement: .topBarTrailing) {
                    // A menu on the feed shelf, because a subscription list goes both
                    // ways: OPML is how forty feeds arrive from another reader, and a
                    // reader who cannot get them out again is one who has to think twice
                    // about putting them in. One control either way — the toolbar already
                    // carries four.
                    if env.mediaMode == .feed { subscriptionsMenu } else { importButton }
                }
            }
            // One at a time, and the import wins: a file being turned into a book is
            // something the reader picked seconds ago, while a batch of addresses is
            // deliberately unattended and will still be there.
            .overlay(alignment: .top) {
                if importProgress != nil { importBanner } else { additionsBanner }
            }
            .animation(.snappy, value: importProgress == nil)
            .animation(.snappy, value: env.additions.lines.isEmpty)
            .sheet(isPresented: $adding) { AddBookSheet() }
            // Only the types this app can actually read, and only the ones that
            // belong to the shelf in front of the reader. Opening a book from
            // another app is a separate feature: it needs document types declared
            // in Info.plist, which is a shipping-configuration change — and for
            // `.zip` in particular it would put this app in the "open with" menu of
            // every archive on the device, comic or not.
            .fileImporter(isPresented: $picking, allowedContentTypes: importableTypes) { result in
                switch result {
                case .success(let url): Task { await runImport(url) }
                case .failure(let failure): env.report(failure)
                }
            }
            // Built when the sheet opens rather than held: the list is the shelf, and one
            // taken a minute ago could be missing the feed just subscribed to.
            .fileExporter(
                isPresented: $exportingSubscriptions,
                document: SubscriptionsDocument(env.subscriptionsDocument()),
                contentType: .xml,
                defaultFilename: subscriptionsFilename
            ) { result in
                if case .failure(let error) = result { env.report(error) }
            }
            .confirmationDialog(
                "library.markAllRead.confirm",
                isPresented: $confirmingMarkAllRead,
                titleVisibility: .visible
            ) {
                Button("library.markAllRead.confirm.action") { _ = env.markEveryFeedRead() }
                Button("common.cancel", role: .cancel) {}
            }
            .alert("library.rename", isPresented: renamingBinding) {
                TextField("library.rename.placeholder", text: $draftName)
                Button("common.cancel", role: .cancel) { renaming = nil }
                Button("common.save") {
                    if let book = renaming { env.rename(book, to: draftName) }
                    renaming = nil
                }
            } message: {
                Text("library.rename.hint")
            }
        }
        .environment(\.openReading, OpenReadingAction { path.append($0) })
    }

    /// The next shelf in the order the switch in the toolbar draws them, or the one before.
    ///
    /// No wrap at either end: the switch is a row, not a ring, and a swipe past the feeds
    /// landing on the novels would move the highlight the opposite way to the finger.
    private func stepShelf(forward: Bool) {
        let modes = MediaMode.allCases
        guard let at = modes.firstIndex(of: env.mediaMode) else { return }
        let next = at + (forward ? 1 : -1)
        guard modes.indices.contains(next) else { return }
        env.mediaMode = modes[next]
        // The only signal while the finger is still down: the list is replaced, not slid,
        // so a tick is what says the swipe was taken.
        UISelectionFeedbackGenerator().selectionChanged()
    }

    private var importButton: some View {
        Button {
            picking = true
        } label: {
            Label("library.import", systemImage: "square.and.arrow.down")
        }
        .accessibilityIdentifier("library.import")
        .disabled(importProgress != nil)
    }

    /// Everything the feed shelf can do to the subscriptions as a whole: clear them, and
    /// move the list in or out.
    ///
    /// One menu rather than a control each, because the toolbar already carries four
    /// things. Marking everything read goes above the divider as the only one of the three
    /// anybody does weekly — a subscription list is imported once and exported when
    /// somebody is leaving.
    ///
    /// Both of the lower two are disabled rather than hidden on an empty shelf: neither is
    /// a feature that arrives with the first subscription, they are features there is
    /// briefly nothing to do with.
    private var subscriptionsMenu: some View {
        let unread = unreadSubscriptionCount
        return Menu {
            Button("library.markAllRead", systemImage: "envelope.open") {
                confirmingMarkAllRead = true
            }
            .accessibilityIdentifier("library.markAllRead")
            .disabled(unread == 0)
            Divider()
            Button("library.opml.import", systemImage: "square.and.arrow.down") {
                picking = true
            }
            .accessibilityIdentifier("library.opml.import")
            Button("library.opml.export", systemImage: "square.and.arrow.up") {
                exportingSubscriptions = true
            }
            .accessibilityIdentifier("library.opml.export")
            .disabled(env.shelfBooks.isEmpty)
        } label: {
            Label("library.opml", systemImage: "ellipsis.circle")
        }
        .accessibilityIdentifier("library.opml")
        // A second list picked while the first is still being read is refused rather than
        // queued, so the control that would refuse it is not offered.
        .disabled(importProgress != nil || env.additions.isRunning)
    }

    /// How many unread articles the whole shelf is holding.
    ///
    /// Read off the badge counts the shelf already loaded rather than asked of the
    /// database: this is evaluated every time the toolbar is drawn, and the answer is only
    /// used to decide whether one menu item is tappable.
    private var unreadSubscriptionCount: Int {
        env.books.lazy
            .filter { $0.kind == .feed }
            .reduce(0) { $0 + (env.newChapterCounts[$1.id] ?? 0) }
    }

    /// Dated, because what this file is for is keeping. Someone who exports twice ends up
    /// with two of them, and the file system's own answer to a repeated name — a "2" on
    /// the end — says which was saved second but not what either one holds. The date is
    /// written largest part first so that a folder of them sorts into the order they were
    /// made in.
    private var subscriptionsFilename: String {
        let day = Date.now.formatted(.iso8601.year().month().day().dateSeparator(.dash))
        return "subscriptions-\(day).opml"
    }

    private var renamingBinding: Binding<Bool> {
        Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })
    }

    /// Opens the book the reading history handed over: the book's screen beneath the
    /// reader, so the way back is the same as from any other route into a book.
    ///
    /// The path is *replaced*, not appended to — whatever the shelf was showing, the
    /// handoff means "take me to this sentence", and pushing on top of an old stack
    /// would put an unrelated book on the way back.
    ///
    /// The whole route in one unanimated assignment, so the reader is the first thing on
    /// screen. Pushing the book on its own first, then the reader, put the catalog in
    /// front of someone who asked for the text: on an XR with a 4,232-chapter book the
    /// book screen was up for about a second, building its list, before the reader slid
    /// in. That was done for the search drawer, which a book screen first laid out inside
    /// the swipe back used to come out of open — see `BookDetailView`'s `.searchable`.
    private func consumeHandoff() {
        guard let target = env.readingHandoff else { return }
        env.readingHandoff = nil
        var route = NavigationPath([target.book])
        route.append(target)
        var quiet = Transaction()
        quiet.disablesAnimations = true
        withTransaction(quiet) { path = route }
    }

    /// Adds the pages other apps' share sheets left in the `SharedInbox`, and opens the add
    /// sheet on them: a clean sweep closes itself, as a pasted one does, and what failed
    /// stays in front of the reader with its reason and a way to copy it.
    ///
    /// As a `book` whatever shelf is up: a share is a page picked in a browser, with
    /// nothing to say which shelf it was meant for, and `book` is the kind that works out
    /// for itself whether the page is a novel, a comic or a feed.
    ///
    /// Started rather than left in the field for a tap: sharing them to this app was the
    /// asking. Left in the inbox while another batch runs — they are waiting there, not
    /// lost — and the next time the app comes forward asks again.
    private func consumeSharedLinks() {
        guard env.sharedLinksPending else { return }
        env.sharedLinksPending = false
        guard !env.additions.isRunning else { return }
        let addresses = SharedInbox.shared?.take() ?? []
        guard env.additions.start(
            AddBookLine.pasted(addresses.joined(separator: "\n")), as: .book
        ) else { return }
        adding = true
    }

    /// Sort, grouping and filter in one menu.
    ///
    /// A menu rather than controls on the shelf itself: all three are set once and
    /// then left alone for weeks, and a permanent bar above the books would spend
    /// the top of every screen on decisions nobody revisits.
    private var arrangeMenu: some View {
        // `@Environment` hands over the object but no bindings, so the settings are
        // re-wrapped here — the standard way to bind to an `@Observable` that came
        // from the environment.
        @Bindable var settings = env.librarySettings
        return Menu {
            // Two unlabelled runs of checkmarks, divided by a rule. Not for want of
            // trying: a menu draws neither an inline picker's own label nor the title of
            // a `Section` wrapped around one — both were built and photographed, and
            // both came out as bare rows. What keeps the second run readable is that it
            // opens with 「不分組」, which no reader takes for a sort order.
            Picker("library.sort", selection: $settings.sort) {
                ForEach(LibrarySort.allCases) { sort in
                    Text(sort.nameKey).tag(sort)
                }
            }
            .pickerStyle(.inline)
            Picker("library.grouping", selection: $settings.grouping) {
                ForEach(groupings) { grouping in
                    Text(grouping.nameKey).tag(grouping)
                }
            }
            .pickerStyle(.inline)
            Toggle(
                env.mediaMode == .feed ? "library.filter.unread" : "library.filter.newChapters",
                isOn: $settings.onlyWithNewChapters
            )
        } label: {
            // The filled icon is the only thing on screen that says the filter is
            // on, and the filter outlives the launch it was set in.
            Label(
                "library.arrange",
                systemImage: settings.onlyWithNewChapters
                    ? "line.3.horizontal.decrease.circle.fill"
                    : "line.3.horizontal.decrease.circle"
            )
        }
        .accessibilityIdentifier("library.arrange")
    }

    /// The arrangements this shelf can actually be in.
    ///
    /// A subscription has no author — see `AppEnvironment.shelfGrouping` — so the two
    /// that divide by one are left out where they would divide nothing. That resolution
    /// is in the environment as well as here, because the choice is one setting across
    /// all three shelves and can be made on a shelf that has authors.
    private var groupings: [LibraryGrouping] {
        env.mediaMode == .feed
            ? LibraryGrouping.allCases.filter { !$0.reachesAuthors }
            : LibraryGrouping.allCases
    }

    /// Determinate, because an import is long enough that a spinner alone would
    /// look stuck: a full-length novel is hundreds of chapter files being written
    /// one at a time.
    @ViewBuilder
    private var importBanner: some View {
        if let importProgress {
            banner {
                ProgressView(value: importProgress) { Text("library.import.working") }
                // A cancel button rather than a modal or nothing at all: importing
                // a large EPUB is a minute of the app doing one thing, and the user
                // who picked the wrong file should not have to wait it out.
                Button("common.cancel") { env.cancelImport() }
                    .accessibilityIdentifier("library.import.cancel")
            }
        }
    }

    /// What a batch of addresses is doing while nothing is watching it.
    ///
    /// The other half of moving the run out of the sheet: closing that sheet has to leave
    /// something behind, or a reader who pasted forty addresses and went back to the shelf
    /// would have no way to tell whether anything was still happening — nor any way to
    /// stop it. Tapping it opens the sheet again, which is where the per-address detail is.
    ///
    /// It stays up after a run that had failures, because those are the only thing this
    /// says that the shelf itself does not: a feed that would not answer leaves no row.
    @ViewBuilder
    private var additionsBanner: some View {
        let additions = env.additions
        if additions.isRunning {
            banner {
                Button {
                    adding = true
                } label: {
                    ProgressView(
                        value: Double(additions.finished), total: Double(additions.lines.count)
                    ) {
                        Text("library.add.running \(additions.finished) \(additions.lines.count)")
                    }
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("library.add.banner")
                Button("library.add.stop") { additions.stop() }
            }
        } else if additions.failures > 0 {
            banner {
                Button {
                    adding = true
                } label: {
                    Text("library.add.failed \(additions.failures)")
                        .foregroundStyle(.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("library.add.banner")
                Button("common.done") { additions.clear() }
            }
        }
    }

    /// The one shape both banners have: a line of status, a button to end it, floating
    /// over the shelf rather than pushing it down.
    private func banner(@ViewBuilder _ content: () -> some View) -> some View {
        HStack(spacing: 14) { content() }
            .font(.footnote)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(.bar, in: .rect(cornerRadius: 12))
            .padding(.horizontal)
            .transition(.move(edge: .top).combined(with: .opacity))
    }

    /// Explicitly main-actor: the import runs off the main thread on purpose, so
    /// the state this sets around it would otherwise be written from wherever the
    /// task happened to land.
    @MainActor
    private var importableTypes: [UTType] {
        switch env.mediaMode {
        case .novel: return [.plainText, .epub]
        case .comic: return [.zip]
        // A subscription list travels as OPML, which no system declares a type for — the
        // picker would grey out every `.opml` on the device if this asked only for `.xml`,
        // and half the exports in the world are named `.xml` if it asked only for the
        // dynamic type. Both, so that either file can be chosen.
        case .feed: return [UTType(filenameExtension: "opml") ?? .xml, .xml]
        }
    }

    private func runImport(_ url: URL) async {
        // The one import that is not a book: a list of addresses, each of which is then
        // subscribed to for real. It reads the file and hands the addresses to the same
        // queue a pasted batch goes through, so it reports itself through that queue's own
        // banner — and, unlike the two below, the reader is free to walk away from it.
        if env.mediaMode == .feed {
            do {
                try env.importSubscriptions(from: url)
            } catch {
                env.report(error)
            }
            return
        }
        importProgress = 0
        defer { importProgress = nil }
        do {
            switch env.mediaMode {
            case .novel: try await env.importLocalBook(from: url) { importProgress = $0 }
            case .comic: try await env.importComicArchive(from: url) { importProgress = $0 }
            case .feed: break
            }
        } catch is CancellationError {
            // Not reported. The user asked for this and the banner going away is
            // the answer; a red error banner would read as "the import broke".
        } catch {
            env.report(error)
        }
    }

    /// The shelf, with the pull gesture on the one mode that has something to pull.
    ///
    /// Feeds only, and branched rather than made a no-op action: a pull that spins and
    /// changes nothing is worse than no gesture at all. The novel and comic shelves refresh
    /// a catalog at a time, from the book's own screen — forty catalogs behind one gesture
    /// is a minute of the shared web view being unavailable to the reader who made it.
    @ViewBuilder
    private func list(_ sections: [LibrarySection]) -> some View {
        if env.mediaMode == .feed {
            shelf(sections).refreshable { await env.refreshFeeds(force: true) }
        } else {
            shelf(sections)
        }
    }

    private func shelf(_ sections: [LibrarySection]) -> some View {
        List {
            ForEach(sections) { section in
                // Two branches rather than a header that conditionally draws
                // nothing: an empty header still takes vertical space in an
                // inset-grouped list, which would leave the flat shelf with a gap
                // above its first book. It is also what decides whether the section
                // folds: one with no heading has nothing to tap and is the whole
                // shelf besides.
                if let name = section.name {
                    Section {
                        if !env.librarySettings.isFolded(section.id) { contents(section) }
                    } header: {
                        sectionHeader(name, of: section)
                    }
                } else {
                    Section { contents(section) }
                }
            }
        }
        .listStyle(.insetGrouped)
        .confirmationDialog(
            "local.delete.confirm",
            isPresented: Binding(
                get: { confirmingLocalDelete != nil },
                set: { if !$0 { confirmingLocalDelete = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("common.delete", role: .destructive) {
                if let book = confirmingLocalDelete { env.removeBookmark(book) }
                confirmingLocalDelete = nil
            }
            Button("common.cancel", role: .cancel) { confirmingLocalDelete = nil }
        }
    }

    /// A heading that folds the whole section shut.
    ///
    /// Hand-built out of a button, rather than the `Section(_:isExpanded:)` the SDK grew
    /// for exactly this. That initializer was tried first and measured to do nothing under
    /// `.insetGrouped`: no triangle, and the header does not take a tap. Apple documents it
    /// against the sidebar style, and a shelf is not one.
    ///
    /// No font or colour is set, so the heading keeps the styling the list gives a section
    /// header — the point is to add a triangle to the heading the shelf already had, not
    /// to draw a new kind of row.
    private func sectionHeader(_ name: String, of section: LibrarySection) -> some View {
        let folded = env.librarySettings.isFolded(section.id)
        return Button {
            withAnimation(.snappy(duration: 0.2)) {
                env.librarySettings.setFolded(!folded, id: section.id)
            }
        } label: {
            HStack(spacing: 6) {
                Text(name)
                Spacer()
                Text(verbatim: "\(section.bookCount)").monospacedDigit()
                // Trailing, where a `DisclosureGroup` puts its own. The author level
                // inside this section is one, and a shelf whose two foldable levels
                // keep their triangles on opposite edges reads as two mechanisms.
                Image(systemName: "chevron.down")
                    .rotationEffect(.degrees(folded ? -90 : 0))
            }
            // The whole width of the heading, not the few characters in it: this is the
            // widest thing in the section and it is what the reader aims at.
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        // Not "library.source": the same heading is an author when the shelf divides by
        // one, and what the identifier names is the level, not what happens to be on it.
        .accessibilityIdentifier("library.section")
    }

    /// One section's rows: the authors it holds, then the books that are nobody's cohort.
    ///
    /// Authors above rather than interleaved with the loose books. Both orders are
    /// defensible — interleaving would float a book read this morning above a group last
    /// opened weeks ago — but a level that is sometimes a foldable row and sometimes a
    /// book, reshuffling as the reader reads, is a list that never looks the same twice.
    @ViewBuilder
    private func contents(_ section: LibrarySection) -> some View {
        ForEach(section.groups) { group in
            DisclosureGroup(isExpanded: open(group.id)) {
                rows(group.books)
            } label: {
                HStack {
                    Text(group.name)
                    Spacer()
                    // How many are behind the triangle. A folded row that does not say
                    // what it is holding is a row nobody opens twice.
                    Text(verbatim: "\(group.books.count)")
                        .font(.footnote)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("library.author")
            }
        }
        rows(section.books)
    }

    /// Whether a heading is open, which is the opposite of what is stored: the shelf
    /// remembers the folded ones, because everything starts open — see
    /// `LibrarySettings.folded`.
    private func open(_ id: String) -> Binding<Bool> {
        Binding(
            get: { !env.librarySettings.isFolded(id) },
            set: { env.librarySettings.setFolded(!$0, id: id) }
        )
    }

    private func rows(_ books: [Book]) -> some View {
        ForEach(books) { book in row(book) }
    }

    private func row(_ book: Book) -> some View {
        NavigationLink(value: book) {
            BookRow(
                book: book,
                newChapterCount: env.newChapterCounts[book.id] ?? 0,
                lastReadIndex: env.lastReadChapterIndexes[book.id]
            )
        }
        .accessibilityIdentifier("library.book")
        .background { EnclosingScrollView { positions.adopt($0, showing: book.kind) } }
        .swipeActions(edge: .trailing) {
            Button(role: .destructive) {
                // A bookmark can be recreated and its chapters downloaded
                // again; an imported file cannot. The ask is only for the
                // case that is unrecoverable.
                if book.isLocal {
                    confirmingLocalDelete = book
                } else {
                    env.removeBookmark(book)
                }
            } label: {
                Label("common.delete", systemImage: "trash")
            }
            Button {
                draftName = book.displayName ?? ""
                renaming = book
            } label: {
                Label("library.rename", systemImage: "pencil")
            }
            .tint(.indigo)
        }
        // The leading edge, opposite the two that change what is on the shelf: neither of
        // these does. Marking read comes first, so a full swipe on a subscription still
        // clears it as it always has — it is the one kind of row whose badge is a list
        // of things waiting, and the one where clearing it is a normal part of reading
        // rather than an edit. No confirmation, matching the per-article swipe — what it
        // clears is recoverable a row at a time, and the shelf-wide version, which is
        // not, asks.
        .swipeActions(edge: .leading) {
            if book.kind == .feed, (env.newChapterCounts[book.id] ?? 0) > 0 {
                Button {
                    _ = env.markAllRead(book)
                } label: {
                    Label("library.markRead", systemImage: "envelope.open")
                }
                .tint(.blue)
                .accessibilityIdentifier("library.markRead")
            }
            // Only where there is an address: an imported book, or one whose source has
            // been removed, has none to give.
            if let source = env.sites.sourceURL(of: book) { copyLinkButton(source) }
        }
    }

    /// Hands back the address the book came from, for pasting into a browser or
    /// sending to someone. Copied as a plain string, because the places it is going —
    /// an address bar, a message — read text.
    ///
    /// No confirmation is shown. The only banner this app has is the red error
    /// one, and copying is the system-wide gesture whose result the user can see
    /// by pasting.
    private func copyLinkButton(_ url: URL) -> some View {
        Button {
            UIPasteboard.general.string = url.absoluteString
        } label: {
            Label("library.copyLink", systemImage: "link")
        }
        .accessibilityIdentifier("library.copyLink")
    }

    private var emptyState: some View {
        let copy = emptyCopy
        return ContentUnavailableView {
            Label(copy.heading, systemImage: env.mediaMode.icon)
        } description: {
            Text(copy.body)
        } actions: {
            // Offered with no sources installed too: pasting a book's address is how the
            // first source gets made.
            Button("library.add") { adding = true }.buttonStyle(.borderedProminent)
            // Novels only, for the reason the toolbar button gives.
            if env.mediaMode == .novel {
                Button("library.import") { picking = true }.buttonStyle(.bordered)
            }
        }
    }

    /// What an empty shelf says.
    ///
    /// Per mode: comics get their own wording because "書櫃是空的" in front of a library
    /// full of novels reads as though they had all gone missing, when what is empty is
    /// the half being looked at.
    private var emptyCopy: (heading: LocalizedStringKey, body: LocalizedStringKey) {
        switch env.mediaMode {
        case .novel: return ("library.empty.books", "library.empty.hint")
        case .comic: return ("library.empty.comic.books", "library.empty.comic.hint")
        case .feed: return ("library.empty.feed.title", "library.empty.feed.hint")
        }
    }

    /// Books exist, the filter is hiding all of them. The button is the point: it
    /// undoes the one setting that can produce this screen, so nobody has to work
    /// out that their shelf is filtered rather than lost.
    private var filteredEmptyState: some View {
        ContentUnavailableView {
            Label(
                env.mediaMode == .feed ? "library.filter.unread.empty" : "library.filter.empty",
                systemImage: "bell.badge.slash"
            )
        } actions: {
            Button("library.filter.clear") {
                env.librarySettings.onlyWithNewChapters = false
            }
            .buttonStyle(.borderedProminent)
        }
    }
}

/// Where a book stands in the download queue, said on its row, so a download started
/// from one book can be followed from the shelf without opening the queue.
///
/// A view of its own, and the only part of the row that reads the downloader: every
/// landed chapter changes `jobs`, and read from the shelf's own body that would redraw
/// the whole shelf per chapter — the cost 1.7.3 took out of the catalog. Here it costs
/// the rows on screen one small body each.
private struct ShelfDownloadState: View {
    let bookId: String
    @Environment(AppEnvironment.self) private var env

    var body: some View {
        let downloader = env.downloader
        if let job = downloader.job(for: bookId) {
            Group {
                switch job.hold {
                case .wall:
                    Text("challenge.title").foregroundStyle(.orange)
                case .paused:
                    Text("downloads.state.paused").foregroundStyle(.orange)
                // Stopped as a whole — the app left the screen, the network went — rather
                // than this book held.
                case nil where !downloader.isBusy:
                    Text("downloads.state.paused").foregroundStyle(.orange)
                case nil where downloader.isDownloading(job.id):
                    Label(
                        "book.download.progress \(job.completed) \(job.total)",
                        systemImage: "arrow.down.circle"
                    )
                    .foregroundStyle(.tint)
                case nil:
                    Text("downloads.state.queued").foregroundStyle(.secondary)
                }
            }
            .accessibilityIdentifier("library.book.download")
        }
    }
}

/// One bookmark. Shared with the search results screen so an already-bookmarked
/// hit looks identical to its library entry.
struct BookRow: View {
    let book: Book
    /// Chapters the site has added past the reader's position. Handed in rather
    /// than counted here: one grouped query fills the whole list (see
    /// `LibraryRepo.newChapterCounts`), where a per-row count would be one query
    /// per bookmark every time the shelf is drawn.
    let newChapterCount: Int
    /// How far the reader got, in reading order. Handed in for the same reason the count
    /// is: the book stores which chapter it left off in, and turning that into a number
    /// takes its catalog — one query for the whole shelf (see
    /// `LibraryRepo.lastReadChapterIndexes`), not one per row. Nil for a book nobody has
    /// opened, and for one whose chapter the site has dropped: there is no number left
    /// to show, and inventing one is what this whole identity change is against.
    let lastReadIndex: Int?

    var body: some View {
        HStack(spacing: 12) {
            BookCover(book: book)
                .frame(width: 44, height: 60)
            VStack(alignment: .leading, spacing: 3) {
                Text(book.shownName).font(.body).lineLimit(2)
                if let author = book.author, !author.isEmpty {
                    Text(author).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                HStack(spacing: 6) {
                    if let lastReadIndex {
                        progress(lastReadIndex)
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    if newChapterCount > 0 {
                        // "New" wears off after a day for a novel and never does for a
                        // subscription — see `Chapter.isNew` — so the badge that counts
                        // them is not saying the same thing on the two shelves.
                        Text(
                            book.kind == .feed
                                ? "library.unread \(newChapterCount)"
                                : "library.newChapters \(newChapterCount)"
                        )
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.red)
                    }
                    ShelfDownloadState(bookId: book.id)
                        .font(.caption2)
                        .monospacedDigit()
                }
            }
        }
        .padding(.vertical, 2)
    }

    /// Where the reader is, as finely as the book can say.
    ///
    /// A chapter alone is coarse in a novel whose chapters take twenty minutes, so the
    /// share comes with it — but only where there is one. A position recorded before the
    /// column existed, or restored from another device and not read here since, knows
    /// its chapter and nothing finer, and "第 12 章 · 0%" would be a claim about how far
    /// in they are that nothing measured.
    ///
    /// A subscription counts the same way and is worded differently, here and everywhere
    /// else this app names a position: what a feed holds is articles, and "第 12 章" for
    /// the twelfth post on someone's blog is the app describing a novel it is not reading.
    private func progress(_ lastReadIndex: Int) -> Text {
        guard let fraction = book.lastReadFraction else {
            return book.kind == .feed
                ? Text("library.progress.article \(lastReadIndex + 1)")
                : Text("library.progress \(lastReadIndex + 1)")
        }
        let share = TextAnchor.shareText(fraction)
        return book.kind == .feed
            ? Text("library.progress.article.share \(lastReadIndex + 1) \(share)")
            : Text("library.progress.share \(lastReadIndex + 1) \(share)")
    }
}

/// A book's cover, drawn from the copy on this device.
///
/// The file rather than the site's address, because a cover is an image request and
/// these hosts refuse an image request that does not say which page it belongs to —
/// `AsyncImage` cannot send that header, and `CoverService` exists to. The bytes are
/// kept, so this is also what stops the shelf's appearance depending on whether
/// `URLCache` has evicted anything since.
///
/// Decoded per view rather than through one cache of images: SwiftUI only draws the rows
/// that are on screen, so what is held in memory is a screenful of thumbnails rather than
/// the whole library's. Decoded small, because an imported comic's cover is its first page.
struct BookCover: View {
    let book: Book

    @Environment(AppEnvironment.self) private var env
    @Environment(\.displayScale) private var scale
    @State private var image: UIImage?
    /// Which book `image` was resolved for. A row recycled onto a different book must
    /// not draw the previous one's cover while the new one is being looked up.
    @State private var resolvedFor: String?

    var body: some View {
        CoverFrame(image: resolvedFor == book.id ? image.map(Image.init(uiImage:)) : nil)
            .task(id: book.id) {
                let file = await env.covers.cover(for: book)
                let scale = scale
                let decoded = await Task.detached(priority: .userInitiated) {
                    file.flatMap { try? Data(contentsOf: $0) }.flatMap {
                        ComicPageStore.decode($0, fitting: Self.largestWidth, scale: scale)
                    }
                }.value
                guard !Task.isCancelled else { return }
                image = decoded
                resolvedFor = book.id
            }
    }

    /// The width on the book screen, the largest a cover is drawn at.
    nonisolated private static let largestWidth: CGFloat = 72
}

/// The subscription list as a file the save sheet can write.
///
/// Held in memory, unlike a book export, which streams through a temporary file: an OPML
/// of forty feeds is a few kilobytes and a novel is forty megabytes.
struct SubscriptionsDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.xml] }

    private let text: String

    init(_ text: String) { self.text = text }

    init(configuration: ReadConfiguration) throws {
        // Never read back. Importing a list is `OPML.subscriptions(in:)`, which takes the
        // file the picker handed over rather than a document type declared for writing.
        throw CocoaError(.fileReadUnsupportedScheme)
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(text.utf8))
    }
}

/// Covers are hotlinked from the source site and frequently 403 or simply do not
/// exist, so the placeholder is the expected state, not the error state.
struct CoverImage: View {
    let url: URL?

    var body: some View {
        AsyncImage(url: url) { CoverFrame(image: $0.image) }
    }
}

private struct CoverFrame: View {
    let image: Image?

    var body: some View {
        Group {
            if let image {
                image.resizable().aspectRatio(contentMode: .fill)
            } else {
                RoundedRectangle(cornerRadius: 4)
                    .fill(.quaternary)
                    .overlay { Image(systemName: "book.closed").foregroundStyle(.secondary) }
            }
        }
        .clipShape(.rect(cornerRadius: 4))
    }
}

/// Where each shelf was left this run, so a trip to the comics and back lands on the same
/// novels.
///
/// Not persisted: a fresh launch opens every shelf at its top, which is what was asked
/// for.
///
/// Kept as the list's own scroll offset, read off the scroll view under it, rather than
/// as a book to `ScrollViewReader.scrollTo`. That was tried first and measured off by
/// the height of the large title: `scrollTo` lines a row up against the inset the bar has
/// with its title unfolded, whatever the bar is showing, and SwiftUI reports neither. An
/// offset needs no geometry at all, and the bar folds or unfolds to match it.
@MainActor
final class ShelfPositions {
    private var offsets: [MediaMode: CGFloat] = [:]
    private weak var scrollView: UIScrollView?
    private var watch: NSKeyValueObservation?
    /// The offset just put back, held against the bar settling: a new list comes up with
    /// its title unfolded, the offset folds it, and the bar moves the offset as it goes —
    /// measured: 63 put, 69 kept, against an inset of 189 that became 116.
    private var holding: CGFloat?
    private var reputting = false

    /// Called by every row as it comes on screen, so by the first row of a new list.
    func adopt(_ scrollView: UIScrollView, showing mode: MediaMode) {
        guard scrollView !== self.scrollView else { return }
        self.scrollView = scrollView
        holding = nil
        watch = scrollView.observe(\.contentOffset) { [weak self] view, _ in
            // Off screen the offset is the list being taken down, not the reader.
            guard view.window != nil else { return }
            MainActor.assumeIsolated {
                guard let self else { return }
                if let held = self.holding {
                    // A finger on the list ends it: from there the place is the reader's.
                    if view.isTracking {
                        self.holding = nil
                    } else if abs(view.contentOffset.y - held) > 0.5 {
                        // On the next turn rather than here: whatever moved it is midway
                        // through its own pass, and putting it back inside that pass only
                        // has it moved again — measured at 192 rounds within a millisecond.
                        if !self.reputting {
                            self.reputting = true
                            DispatchQueue.main.async { [weak self] in
                                self?.reputting = false
                                if let held = self?.holding { view.contentOffset.y = held }
                            }
                        }
                        return
                    }
                }
                self.offsets[mode] = view.contentOffset.y
            }
        }
        // A shelf not visited this run stays where a new list starts, at its top.
        guard let saved = offsets[mode] else { return }
        // On the next turn, once the list has laid its rows out: an offset set on an empty
        // list is clamped back to its top.
        DispatchQueue.main.async { [weak self] in
            scrollView.layoutIfNeeded()
            self?.holding = saved
            scrollView.contentOffset.y = saved
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                if self?.scrollView === scrollView { self?.holding = nil }
            }
        }
    }
}

/// Switches shelves on a swipe that starts at the left or right edge of the screen.
///
/// The edge is what keeps it apart from the rows: every book on the shelf already answers a
/// sideways swipe — copy the address to the right, rename and delete to the left, and a
/// full swipe left deletes outright. A swipe anywhere on the list switching shelves would
/// have to guess which one was meant, and guessing wrong next to a delete is not a guess to
/// make. From the edge is the system's own place for "go somewhere else" — it is where the
/// back swipe lives — and a row's swipe never needs to start there.
///
/// UIKit's edge recogniser rather than a SwiftUI drag: a drag laid over the list would run
/// alongside the row's swipe, so one gesture would both open a row and switch the shelf.
/// Here the list's own recognisers wait for the edge to give up, which it does at once for
/// any touch that did not start at the edge.
///
/// Taken once the finger has travelled a short way in, not on release, so the shelf changes
/// while the finger is still moving — there is nothing being dragged to follow it.
private struct ShelfEdgeSwipe: UIViewRepresentable {
    let onSwipe: (_ forward: Bool) -> Void

    func makeUIView(context: Context) -> Probe { Probe(onSwipe: onSwipe) }
    func updateUIView(_ probe: Probe, context: Context) { probe.onSwipe = onSwipe }

    final class Probe: UIView, UIGestureRecognizerDelegate {
        var onSwipe: (Bool) -> Void
        private var recognizers: [UIScreenEdgePanGestureRecognizer] = []
        /// The view the recognisers are on: the shelf's whole screen, not this probe, which
        /// sits behind the list and is never what a touch lands on.
        private weak var host: UIView?
        /// Whether the swipe under way has already switched, so one swipe moves one shelf.
        private var taken = false

        /// How far in the finger goes before the swipe counts. Past what a tap drifts, and
        /// well short of the width of a row's buttons.
        private static let distance: CGFloat = 40

        init(onSwipe: @escaping (Bool) -> Void) {
            self.onSwipe = onSwipe
            super.init(frame: .zero)
            isUserInteractionEnabled = false
            recognizers = [UIRectEdge.left, .right].map { edge in
                let recognizer = UIScreenEdgePanGestureRecognizer(
                    target: self, action: #selector(panned(_:))
                )
                recognizer.edges = edge
                recognizer.delegate = self
                return recognizer
            }
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if let host { recognizers.forEach(host.removeGestureRecognizer) }
            host = nil
            guard window != nil, let screen = screenView() else { return }
            recognizers.forEach(screen.addGestureRecognizer)
            host = screen
        }

        /// The root view of the controller this probe is drawn in — the shelf's screen, under
        /// its navigation bar. A pushed book or a sheet is another controller's view, so
        /// neither of them picks up the swipe.
        private func screenView() -> UIView? {
            var view = superview
            while let current = view {
                if current.next is UIViewController { return current }
                view = current.superview
            }
            return nil
        }

        @objc private func panned(_ recognizer: UIScreenEdgePanGestureRecognizer) {
            switch recognizer.state {
            case .began:
                taken = false
            case .changed:
                guard !taken else { return }
                let dx = recognizer.translation(in: recognizer.view).x
                // In from the right edge is the finger moving left, which is the way the
                // switch in the toolbar runs: novels, comics, feeds.
                let forward = recognizer.edges == .right
                guard forward ? dx <= -Self.distance : dx >= Self.distance else { return }
                taken = true
                onSwipe(forward)
            default:
                break
            }
        }

        /// Everything on the shelf's screen — the list's scroll and pull-to-refresh, every
        /// row's swipe and tap — waits for the edge to give up first. Otherwise a swipe in
        /// from the right edge is a race between switching shelves and opening that row's
        /// delete. By containment rather than by type, because which view UIKit hangs a
        /// row's swipe recogniser on is not something it promises.
        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldBeRequiredToFailBy other: UIGestureRecognizer
        ) -> Bool {
            guard let host, let view = other.view, !recognizers.contains(where: { $0 === other })
            else { return false }
            return view.isDescendant(of: host)
        }
    }
}

/// Hands over the scroll view a view is drawn inside — here, the one under a `List`, which
/// SwiftUI does not expose.
private struct EnclosingScrollView: UIViewRepresentable {
    let found: (UIScrollView) -> Void

    func makeUIView(context: Context) -> Probe { Probe(found: found) }
    func updateUIView(_ probe: Probe, context: Context) { probe.found = found }

    final class Probe: UIView {
        var found: (UIScrollView) -> Void

        init(found: @escaping (UIScrollView) -> Void) {
            self.found = found
            super.init(frame: .zero)
            isUserInteractionEnabled = false
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else { return }
            var view = superview
            while let current = view {
                if let scrollView = current as? UIScrollView { return found(scrollView) }
                view = current.superview
            }
        }
    }
}
