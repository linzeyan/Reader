import SwiftUI

/// Requirement 4: search one source, or every source at once — and, on the other half of
/// the switch, the text of the books already on this device.
///
/// The all-sites mode fills in site by site as results land, because the fetcher
/// can only drive one page at a time and the slowest source must not hold up the
/// first four. Sites that fail — a challenge, no search support — are shown as
/// such rather than silently omitted, so the result list is never quietly wrong.
///
/// The second mode is `LibraryTextSearchView`, and it is here rather than on the shelf
/// because this is the tab a reader comes to in order to look for something. The two
/// modes share the search field: the word being looked for is often the same one, and
/// making someone retype it to change which question they are asking would be a tax on
/// the most common way this screen is used.
struct SearchView: View {
    @Environment(AppEnvironment.self) private var env

    @State private var query = ""
    @State private var scope: Scope = .all
    @State private var outcomes: [SiteSearchOutcome] = []
    @State private var pending: Set<String> = []
    @State private var task: Task<Void, Never>?
    @State private var hasSearched = false
    @State private var searched = ""
    @State private var wallSite: String?
    @FocusState private var fieldFocused: Bool

    @State private var mode: Mode = .sites

    private enum Scope: Hashable {
        case all
        case site(String)
    }

    /// Which question the search field is asking.
    ///
    /// The two are not variations of one search: one goes to the network for books the
    /// reader does not have, the other reads the device for a passage inside books they
    /// do. They share this tab because a reader looking for anything comes here, and they
    /// share the field because the word being looked for is often the same one.
    private enum Mode: String, CaseIterable, Identifiable {
        case sites, library

        var id: String { rawValue }

        var nameKey: LocalizedStringKey {
            switch self {
            case .sites: return "search.mode.sites"
            case .library: return "search.mode.library"
            }
        }
    }

    /// This mode's searchable sources. Searching novel sites for a comic title
    /// answers with a list of novels that happen to share a name, which is worse than
    /// answering with nothing — so the shelf's mode decides here too.
    private var searchable: [SiteRule] {
        env.sites.searchableRules.filter { $0.kind == env.mediaMode }
    }

    var body: some View {
        NavigationStack {
            // Above the list rather than inside it, the way `ReadingMarksView` places its
            // switch and for the same reason: the empty states below cover the whole list,
            // and a control buried under one would strand a reader with no sources on a
            // screen that cannot reach the books they already have.
            VStack(spacing: 0) {
                Picker("search.mode", selection: $mode) {
                    ForEach(Mode.allCases) { mode in
                        Text(mode.nameKey).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("search.mode")
                .padding(.horizontal, 16)
                .padding(.vertical, 8)

                content
            }
            .navigationTitle("tab.search")
            // The same switch the shelf has, setting the same app-wide value: someone
            // who came here to look for a comic should not have to go back to the
            // shelf to say so.
            .toolbar { ToolbarItem(placement: .topBarLeading) { MediaModePicker() } }
            .navigationDestination(for: Book.self) { BookDetailView(book: $0) }
            // Pinned open: on this tab the field is the screen. Left to `.automatic`,
            // iOS 27 tucks it away until the list is pulled down whenever the list is
            // what fills the stack — which is how this screen shipped until the mode
            // switch happened to sit above it, and it opened with nothing to type into.
            .searchable(
                text: $query, placement: .navigationBarDrawer(displayMode: .always),
                prompt: Text(prompt)
            )
            // Focused on arrival so the first tap offers Paste — see `AddBookSheet`. Only
            // into an empty field: coming back to results, a keyboard would cover them.
            // Nothing on iOS 17, which has no way to focus a search field from code.
            .searchFocusedIfAvailable($fieldFocused)
            .onAppear { if query.isEmpty { fieldFocused = true } }
            .onSubmit(of: .search) { start() }
            // Results name the sites they came from, and those sites are all of the
            // other medium now. Cleared rather than re-run: the query was typed for
            // the shelf the reader has just left, and re-running it would spend every
            // comic source on a novel title nobody asked them about.
            .onChange(of: env.mediaMode) { _, _ in clear() }
            .onDisappear { task?.cancel() }
            .onChange(of: env.challenge == nil) { _, cleared in
                guard cleared, let site = wallSite else { return }
                wallSite = nil
                retry(site)
            }
        }
    }

    /// What the search field is asking for, which differs by mode — site search takes a
    /// book's name, library search takes words out of a sentence.
    private var prompt: LocalizedStringKey {
        mode == .library ? "library.text.search.prompt" : "search.prompt"
    }

    @ViewBuilder
    private var content: some View {
        switch mode {
        case .library:
            LibraryTextSearchView(query: query)
        case .sites:
            Group {
                if env.sites.rules(of: env.mediaMode).isEmpty {
                    ContentUnavailableView(
                        env.mediaMode.noSourcesTitleKey,
                        systemImage: "magnifyingglass",
                        description: Text(env.mediaMode.noSourcesHintKey)
                    )
                } else if searchable.isEmpty {
                    ContentUnavailableView(
                        "search.noSearchableSites",
                        systemImage: "magnifyingglass",
                        description: Text("search.noSearchableSites.hint")
                    )
                } else {
                    resultList
                }
            }
        }
    }

    private var resultList: some View {
        List {
            Section {
                Picker("search.scope", selection: $scope) {
                    Text("search.scope.all").tag(Scope.all)
                    ForEach(searchable) { rule in
                        Text(rule.name).tag(Scope.site(rule.id))
                    }
                }
            }

            if !hasSearched {
                Section {
                    Text("search.hint").font(.footnote).foregroundStyle(.secondary)
                }
            }

            ForEach(ranked) { outcome in
                Section {
                    if let failure = outcome.failure, WebFetcher.needsTheUser(failure) {
                        Button { clearWall(failure, on: outcome.siteId) } label: {
                            Label(message(for: failure), systemImage: "exclamationmark.triangle")
                                .font(.footnote)
                                .foregroundStyle(.orange)
                        }
                    } else if let failure = outcome.failure {
                        Label(message(for: failure), systemImage: "exclamationmark.triangle")
                            .font(.footnote)
                            .foregroundStyle(.orange)
                    } else if outcome.results.isEmpty {
                        Text("search.noResults").font(.footnote).foregroundStyle(.secondary)
                    } else {
                        ForEach(outcome.results) { result in
                            Button { add(result) } label: { ResultRow(result: result) }
                                .tint(.primary)
                        }
                    }
                } header: {
                    HStack {
                        Text(outcome.siteName)
                        if pending.contains(outcome.siteId) { ProgressView().controlSize(.mini) }
                    }
                }
            }

            ForEach(Array(pending).filter { id in !outcomes.contains { $0.siteId == id } }, id: \.self) { id in
                Section(env.sites.name(ofSite: id)) {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text("search.searching").font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private var ranked: [SiteSearchOutcome] {
        outcomes.enumerated()
            .sorted { a, b in
                let (ta, tb) = (SearchRanking.tier(of: a.element), SearchRanking.tier(of: b.element))
                return ta != tb ? ta < tb : a.offset < b.offset
            }
            .map(\.element)
    }

    // MARK: - Actions

    /// Drops the results and stops whatever is still arriving, back to the state the
    /// screen has before the first search.
    private func clear() {
        task?.cancel()
        outcomes = []
        pending = []
        hasSearched = false
        scope = .all
    }

    private func start() {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        task?.cancel()
        outcomes = []
        hasSearched = true
        searched = trimmed

        let rules: [SiteRule]
        switch scope {
        case .all: rules = searchable
        case .site(let id): rules = env.sites.rule(id: id).map { [$0] } ?? []
        }
        pending = Set(rules.map(\.id))

        task = Task {
            for await outcome in env.search.searchAll(trimmed, in: rules) {
                outcomes.append(outcome)
                pending.remove(outcome.siteId)
            }
            pending = []
        }
    }

    /// The site's page goes into the shared web view, which the sheet shows: the
    /// search ran in a web view of its own that is gone by now.
    private func clearWall(_ failure: any Error, on site: String) {
        let url: URL
        switch failure {
        case WebFetcher.FetchError.challengePresented(let wall), WebFetcher.FetchError.signInRequired(let wall):
            url = wall
        default:
            return
        }
        env.fetcher.webView.load(URLRequest(url: url))
        wallSite = site
        env.report(failure, doing: .search)
    }

    private func retry(_ site: String) {
        guard let rule = env.sites.rule(id: site), !searched.isEmpty else { return }
        outcomes.removeAll { $0.siteId == site }
        pending.insert(site)
        let query = searched
        Task {
            for await outcome in env.search.searchAll(query, in: [rule]) {
                guard query == searched else { return }
                outcomes.removeAll { $0.siteId == site }
                outcomes.append(outcome)
                pending.remove(site)
            }
        }
    }

    /// A hit is bookmarked straight from its search row: the row already carries
    /// title, author and cover, so opening the book page first would be a second
    /// round-trip for data we have.
    private func add(_ result: SearchResult) {
        guard let rule = env.sites.rule(id: result.siteId) else { return }
        Task {
            do {
                // Awaits the catalog too, so the book is readable the moment it
                // appears in the library rather than on its second open.
                try await env.addBook(
                    rule: rule,
                    siteBookId: result.siteBookId,
                    info: BookService.Info(
                        title: result.title, author: result.author, cover: result.coverURL,
                        category: nil, status: nil, intro: nil, latestChapter: nil
                    )
                )
                env.banner = String(localized: "search.added")
            } catch {
                env.report(error, doing: .adding)
            }
        }
    }

    private func message(for error: any Error) -> String {
        if case ExtractorScript.BuildError.searchUnsupported = error {
            return String(localized: "search.unsupported")
        }
        return error.localizedDescription
    }
}

private struct ResultRow: View {
    let result: SearchResult

    var body: some View {
        HStack(spacing: 12) {
            CoverImage(url: result.coverURL.flatMap(URL.init(string:)))
                .frame(width: 40, height: 54)
            VStack(alignment: .leading, spacing: 3) {
                Text(result.title).lineLimit(2)
                if let author = result.author, !author.isEmpty {
                    Text(author).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer()
            Image(systemName: "plus.circle").foregroundStyle(.tint)
        }
    }
}

private extension View {
    @ViewBuilder
    func searchFocusedIfAvailable(_ focused: FocusState<Bool>.Binding) -> some View {
        if #available(iOS 18, *) {
            searchFocused(focused)
        } else {
            self
        }
    }
}
