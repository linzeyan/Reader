import SwiftUI

/// Turns a pasted book URL into an installable source.
///
/// The screen is deliberately shaped around confirmation rather than
/// configuration: the derivation is a guess, and the only person who can tell
/// whether it guessed right is someone looking at the same page. So it shows a
/// book title, a chapter count and the opening of chapter one — all produced by
/// running the rule that would actually be saved — and nothing that requires
/// knowing what a CSS selector is.
struct DeriveRuleView: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss

    @State private var urlText = ""
    @State private var isWorking = false
    @State private var draft: RuleDeriver.Draft?
    @State private var error: String?
    @FocusState private var fieldFocused: Bool

    var body: some View {
        Form {
            Section {
                TextField("derive.url.prompt", text: $urlText, axis: .vertical)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .focused($fieldFocused)
                    .accessibilityIdentifier("derive.url")
                Button {
                    Task { await analyse() }
                } label: {
                    if isWorking {
                        HStack {
                            ProgressView()
                            Text("derive.analysing")
                        }
                    } else {
                        Text("derive.analyse")
                    }
                }
                .disabled(urlText.trimmed.isEmpty || isWorking)
                .accessibilityIdentifier("derive.analyse")
            } footer: {
                Text("derive.footer")
            }

            if let error {
                Section {
                    Text(error).font(.footnote).foregroundStyle(.red)
                }
            }

            if let draft {
                preview(draft)
            }
        }
        .navigationTitle("derive.title")
        .navigationBarTitleDisplayMode(.inline)
        // Focused on arrival so the first tap offers Paste — see `AddBookSheet`.
        .onAppear { fieldFocused = true }
    }

    @ViewBuilder
    private func preview(_ draft: RuleDeriver.Draft) -> some View {
        Section("derive.preview") {
            VStack(alignment: .leading, spacing: 4) {
                Text(draft.preview.bookTitle).font(.headline)
                if let author = draft.preview.author {
                    Text(author).font(.subheadline).foregroundStyle(.secondary)
                }
            }
            LabeledContent("derive.chapters", value: "\(draft.preview.chapterCount)")
            if let first = draft.preview.firstChapterTitle {
                LabeledContent("derive.firstChapter", value: first)
            }
            // The load-bearing check, whichever kind was found: a wrong selector
            // shows up here as navigation text, an advert, or the address of the
            // site's logo — things anyone can spot without reading a selector.
            switch draft.preview.evidence {
            case .text(let excerpt):
                Text(excerpt)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("derive.excerpt")
            case .pages(let count, let first):
                LabeledContent("derive.pages", value: "\(count)")
                    .accessibilityIdentifier("derive.pages")
                // The address, not the picture. Drawing it would need the site's
                // own Referer, which is the reader's request to make and not this
                // screen's — and the address is the better evidence anyway: a
                // selector that found the furniture says so in the file name.
                Text(first)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .accessibilityIdentifier("derive.firstPage")
            }
        }

        if !draft.preview.warnings.isEmpty {
            Section {
                ForEach(draft.preview.warnings, id: \.self) { warning in
                    Label(warning, systemImage: "exclamationmark.triangle")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                }
            }
        }

        Section {
            LabeledContent("derive.host", value: draft.rule.host)
            Button("derive.save") { save(draft.rule) }
                .accessibilityIdentifier("derive.save")
        } footer: {
            Text("derive.save.footer")
        }
    }

    private func analyse() async {
        guard let url = URL(string: urlText.trimmed) else {
            error = String(localized: "derive.error.badURL")
            return
        }
        isWorking = true
        error = nil
        draft = nil
        defer { isWorking = false }
        do {
            draft = try await RuleDeriver(fetcher: env.fetcher, installed: env.sites.rules)
                .derive(from: url)
        } catch {
            // Routed through the environment as well as shown inline: a Cloudflare
            // challenge has to reach the challenge sheet, and once the user clears
            // it, tapping Analyse again just works.
            env.report(error, doing: .source)
            self.error = error.localizedDescription
        }
    }

    private func save(_ rule: SiteRule) {
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            try env.sites.importRule(data: encoder.encode(rule))
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

// MARK: - Import from a URL

/// The third import path, alongside a file and pasted JSON: fetch a rule someone
/// has published. Rules are portable by design — one person works a site out and
/// everyone else imports the result.
struct RemoteRuleImportView: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss

    @State private var urlText = ""
    @State private var isWorking = false
    @State private var error: String?
    @FocusState private var fieldFocused: Bool

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("settings.sources.importURL.prompt", text: $urlText, axis: .vertical)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .focused($fieldFocused)
                        .accessibilityIdentifier("sources.importURL.field")
                } footer: {
                    Text("settings.sources.importURL.footer")
                }
                if let error {
                    Section { Text(error).font(.footnote).foregroundStyle(.red) }
                }
            }
            .navigationTitle("settings.sources.importURL")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("common.cancel") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("common.save") { Task { await load() } }
                        .disabled(urlText.trimmed.isEmpty || isWorking)
                        .accessibilityIdentifier("sources.importURL.confirm")
                }
            }
            .overlay { if isWorking { ProgressView() } }
            // Focused on arrival so the first tap offers Paste — see `AddBookSheet`.
            .onAppear { fieldFocused = true }
        }
    }

    private func load() async {
        guard let url = URL(string: urlText.trimmed) else {
            error = String(localized: "rules.import.error.unreadable")
            return
        }
        isWorking = true
        defer { isWorking = false }
        do {
            var report = RuleImportReport()
            report.record(try await env.sites.importRule(fromRemote: url))
            env.banner = report.summary
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

private extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}
