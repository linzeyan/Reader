import SwiftUI

/// The app shell: four tabs, the off-screen fetcher, and the things that have to
/// be able to appear over anything — the challenge sheet, the error banner, and
/// the import of a file another app has just handed us.
struct RootView: View {
    @State private var env: AppEnvironment
    /// Which tab is on screen. Its starting value is the launch's answer to "where was
    /// I", taken once in `init` — see `RootTab.home(recent:)`.
    @State private var tab: RootTab
    @State private var hostToken = 0
    /// 0…1 while a file handed over by another app is being imported.
    @State private var importProgress: Double?
    @Environment(\.scenePhase) private var scenePhase

    /// An explicit initialiser so the opening tab can be decided *from* the environment
    /// this launch just built, before anything is on screen.
    ///
    /// Deciding it in the binding instead would re-decide it continuously: a reader who
    /// finishes their last unfinished book while sitting on the history would have the
    /// app change tabs underneath them. This is a fact about the launch, and taking it
    /// into `@State` here is what pins it to one.
    init() {
        let env = AppEnvironment.makeShared()
        _env = State(initialValue: env)
        _tab = State(
            initialValue: RootTab.home(
                recent: env.visibleRecentReads, preference: env.librarySettings.home
            )
        )
    }

    var body: some View {
        TabView(selection: $tab) {
            RecentReadingView()
                .tabItem { Label("tab.recent", systemImage: "clock") }
                .tag(RootTab.recent)
            LibraryView()
                .tabItem { Label("tab.library", systemImage: "books.vertical") }
                .tag(RootTab.library)
            SearchView()
                .tabItem { Label("tab.search", systemImage: "magnifyingglass") }
                .tag(RootTab.search)
            SettingsView()
                .tabItem { Label("tab.settings", systemImage: "gearshape") }
                .tag(RootTab.settings)
        }
        .environment(env)
        // The fetcher's web view must live in the hierarchy even when idle:
        // WKWebView never finishes layout-dependent work while it has no window,
        // and that includes clearing a non-interactive challenge.
        .background {
            WebViewHost(webView: env.fetcher.webView, interactive: false, token: hostToken)
                .frame(width: 1, height: 1)
                .allowsHitTesting(false)
            ForEach(env.search.helperViews, id: \.self) { view in
                WebViewHost(webView: view, interactive: false, token: 0)
                    .frame(width: 1, height: 1)
                    .allowsHitTesting(false)
            }
        }
        .sheet(item: $env.challenge) { challenge in
            ChallengeSheet(
                webView: env.fetcher.webView, url: challenge.url, reason: challenge.reason,
                doing: challenge.doing
            ) {
                // Read before it is cleared: it is what says this challenge was the
                // one that stopped the download queue, rather than one a page load
                // in the reader tripped over.
                let stoppedTheQueue = env.downloader.pendingChallenge != nil
                env.challenge = nil
                // Reclaim the web view from the sheet.
                hostToken += 1
                // Closing the sheet is the user saying the challenge is dealt with,
                // and resuming is why they dealt with it — making them go find the
                // paused row afterwards turned every verification into two chores.
                // Dismissed without solving, the queue meets the wall again and pauses
                // that site's books rather than putting this sheet straight back.
                if stoppedTheQueue { env.downloader.retryAfterWall() }
                // The same for a batch of pasted addresses a wall stopped; a no-op for
                // every sheet that was not that one.
                env.additions.retryAfterWall()
            }
        }
        .onChange(of: env.downloader.pendingChallenge) { _, new in
            guard let new else { return }
            if new.reload { env.fetcher.webView.load(URLRequest(url: new.url)) }
            env.challenge = new
        }
        // The history's half of opening a book: it posts the target, this switches
        // tabs, and the library — the tab that owns books — builds the route. The
        // handoff is consumed by `LibraryView`, which is also what makes it work on
        // a launch where the library has never been on screen.
        .onChange(of: env.readingHandoff) { _, target in
            guard let target else { return }
            tab = .library
            // And onto the shelf this book is actually on, because that is where the
            // reader ends up when they back out of it. Left alone, closing a subscription
            // opened from History drops them on the default shelf, looking at novels they
            // did not ask for and with no sign of what they were just reading.
            env.mediaMode = target.book.kind
        }
        // Owned here, like the challenge sheet: a download can be queued from the
        // book screen and the answer must survive that screen going away.
        .alert(
            "downloads.cellular.title",
            isPresented: Binding(
                get: { env.meteredPrompt != nil },
                set: { if !$0 { env.cancelMeteredDownload() } }
            )
        ) {
            Button("downloads.cellular.confirm") { env.confirmMeteredDownload() }
            Button("common.cancel", role: .cancel) { env.cancelMeteredDownload() }
        } message: {
            Text("downloads.cellular.message")
        }
        .overlay(alignment: .top) {
            VStack(spacing: 8) {
                banner
                importBanner
            }
        }
        // Over the tabs and the banners, so focus download's black is the whole screen.
        // The verification sheet still comes up over it: a sheet is a presentation of
        // its own, above anything drawn here.
        .overlay {
            if env.downloadFocus.phase == .dark {
                Color.black
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture { env.downloadFocus.wake() }
                    .statusBarHidden(true)
                    .persistentSystemOverlays(.hidden)
                    .accessibilityElement()
                    .accessibilityLabel("downloads.focus.wake")
                    .accessibilityAddTraits(.isButton)
                    .accessibilityIdentifier("downloads.focus.dark")
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.4), value: env.downloadFocus.phase == .dark)
        .animation(.snappy, value: env.banner)
        .animation(.snappy, value: importProgress == nil)
        // "Open with 書房" from Files, Mail or a browser (the document types are
        // declared in Info.plist). Handled by the shell rather than by the library
        // screen because it can arrive against any tab, including on a launch where
        // the library has never been on screen.
        .onOpenURL { url in Task { await open(url) } }
        // Deliberately here rather than in `AppEnvironment.init`: this is the first
        // moment the app is on screen, and the iCloud merge it starts used to run
        // between the launch and the first frame.
        .task {
            // First, and before anything that awaits: a reader who pressed "continue
            // reading" on a cold app is asking to be in their book, and the feed refresh
            // below is a network round trip. The history it reads was loaded in
            // `AppEnvironment.init`, so there is nothing to wait for. See
            // `ContinueReadingIntent`, which leaves the ask here when it arrives before
            // any scene has built an object graph to honour it.
            if ContinueReadingRequest.take() { env.continueReading(deferred: true) }
            checkSharedInbox()
            env.cloud.startSyncing()
            // Subscriptions are checked when the app is opened and at no other time:
            // no timer, no background schedule. A feed reader that polls is a feed
            // reader spending someone's battery on articles nobody is looking at, and
            // "what is new since I last looked" is a question only asked by looking.
            // `isCatalogStale` keeps a second launch a minute later from asking again.
            await env.refreshFeeds()
            // After the refresh, because what the publisher still lists is the line
            // retention will not delete past, and the refresh is what re-draws it.
            await env.purgeExpiredArticles()
            // Last, and on its own thread: this is the one piece of launch work nobody is
            // waiting for, and it must not delay the two above it, which decide what the
            // shelf shows.
            env.reclaimDeletedDownloads()
            env.indexDownloadedText()
        }
        // Only the two ends of the transition. `.inactive` also arrives for a
        // pulled-down notification centre, and stopping a download for that
        // would be stopping it while the user is still holding the phone.
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .background: env.enterBackground()
            case .active:
                env.becomeActive()
                checkSharedInbox()
            default: break
            }
        }
    }

    /// Pages shared from another app's share sheet since this one was last in front. The
    /// library adds them, as it opens the history's handoff, so this only takes the reader
    /// there and says there is something to take.
    private func checkSharedInbox() {
        guard SharedInbox.shared?.isEmpty == false else { return }
        tab = .library
        env.sharedLinksPending = true
    }

    /// Determinate for the same reason the library's own import banner is: a
    /// full-length novel is hundreds of chapter files being written one at a time,
    /// and a spinner over that looks stuck.
    @ViewBuilder
    private var importBanner: some View {
        if let importProgress {
            HStack(spacing: 14) {
                ProgressView(value: importProgress) { Text("library.import.working") }
                // The same escape the library's own import banner offers. A file
                // arriving from another app is the case most likely to be the wrong
                // one, so this is where waiting it out would hurt most.
                Button("common.cancel") { env.cancelImport() }
            }
            .font(.footnote)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(.bar, in: .rect(cornerRadius: 12))
            .padding(.horizontal)
            .transition(.move(edge: .top).combined(with: .opacity))
        }
    }

    /// Imports a file another app handed us.
    ///
    /// Through `AppEnvironment.importLocalBook`, which is the same call the
    /// library's file picker makes: the URL arrives from outside the sandbox in
    /// exactly the same way, and the importer already takes the security-scoped
    /// access that needs.
    @MainActor
    private func open(_ url: URL) async {
        // `onOpenURL` sees every URL the app is ever asked to open, and this app
        // registers no scheme of its own — anything that is not a file is not ours.
        guard url.isFileURL else { return }
        importProgress = 0
        defer { importProgress = nil }
        do {
            _ = try await env.importLocalBook(from: url) { importProgress = $0 }
        } catch is CancellationError {
            // Stopping was the user's own decision; reporting it back as a failure
            // would read as the import having gone wrong.
        } catch {
            env.report(error)
        }
        removeInboxCopy(of: url)
    }

    /// Deletes the copy iOS made in `Documents/Inbox` when another app sent us a
    /// file.
    ///
    /// Nothing else ever cleans that directory: the app does not expose its
    /// Documents folder, so a leftover copy is storage the user can neither see
    /// nor reclaim, one whole novel at a time. Done even when the import failed,
    /// because an unreachable file is no use to a retry either — the way to try
    /// again is to send it over from the source app.
    ///
    /// Strictly limited to our own inbox: a file the user opened in place belongs
    /// to them, and deleting it would be destroying the original.
    private func removeInboxCopy(of url: URL) {
        guard let documents = try? FileManager.default.url(
            for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: false
        ) else { return }
        let inbox = documents.appendingPathComponent("Inbox", isDirectory: true)
            .resolvingSymlinksInPath().path
        // Resolved on both sides: the container path is reached through a symlink
        // on some systems, and comparing one resolved path against an unresolved
        // one would answer "no" for a file that really is in the inbox.
        guard url.resolvingSymlinksInPath().path.hasPrefix(inbox + "/") else { return }
        try? FileManager.default.removeItem(at: url)
    }

    @ViewBuilder
    private var banner: some View {
        if let message = env.banner {
            Text(message)
                .font(.footnote)
                .foregroundStyle(.white)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.red.opacity(0.92), in: .rect(cornerRadius: 12))
                .padding(.horizontal)
                .onTapGesture { env.banner = nil }
                .task(id: message) {
                    try? await Task.sleep(for: .seconds(5))
                    if env.banner == message { env.banner = nil }
                }
                .transition(.move(edge: .top).combined(with: .opacity))
        }
    }
}

/// `sheet(item:)` needs an `Identifiable`; a bare URL is not one, and keying the
/// sheet on the URL string would re-present it for the same host twice in a row.
struct ChallengeRequest: Identifiable, Equatable {
    /// What the app got stuck on. Both kinds hand the same web view to the user
    /// and both are cleared by them doing something in it, so only the words
    /// differ — but they differ in the one way that matters, since "prove you are
    /// human" and "type your password" must not be confused for each other.
    enum Reason {
        case verification
        case signIn
    }

    /// What the app was doing when the wall came down.
    ///
    /// Carried because the sheet arrives at a moment that need not have anything to do
    /// with what the reader was doing: a chapter fetched by scrolling across a seam is
    /// invisible in the scrolling reader, a catalog refreshes itself behind the book
    /// screen once a day, and a download queue resumes on its own when the app comes
    /// back to the foreground. All three put up the same sheet, and a reader who cannot
    /// tell which has no way to know whether the app is asking on their behalf or on
    /// its own.
    enum Doing: Equatable {
        /// The book's name, in each case that has one.
        case chapter(String)
        case catalog(String)
        case download(String)
        case adding
        case search
        case source

        /// A whole sentence per case, rather than an activity slotted into a frame
        /// sentence. Composing one would need "%@ 時" to sit where English wants
        /// "While %@,", which is the kind of joint that survives two languages and
        /// breaks on the third.
        ///
        /// Here rather than in the sheet because it is the vocabulary of the thing,
        /// not of the screen — and because a case with no words for it is worth a
        /// failing test rather than a sheet that shows a key.
        var activity: LocalizedStringResource {
            switch self {
            // The interpolation is part of the key — a String Catalog files these under
            // "challenge.doing.chapter %@", the way `library.newChapters %lld` is filed.
            case .chapter(let book): return "challenge.doing.chapter \(book)"
            case .catalog(let book): return "challenge.doing.catalog \(book)"
            case .download(let book): return "challenge.doing.download \(book)"
            case .adding: return "challenge.doing.adding"
            case .search: return "challenge.doing.search"
            case .source: return "challenge.doing.source"
            }
        }
    }

    let id = UUID()
    let url: URL
    var reason: Reason = .verification
    var doing: Doing?
    /// Set when the web view has gone elsewhere since the wall came down — the download
    /// queue moved on to other books before putting the sheet up — so the sheet has to
    /// load the page again rather than show whatever the web view is on now.
    var reload = false
}
