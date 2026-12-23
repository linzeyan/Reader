import SwiftUI
import UIKit

extension View {
    /// A long press on a catalog row previews the chapter. A comic has no text to preview.
    @ViewBuilder
    func previewsChapter(_ chapter: Chapter, of book: Book, in previewing: Binding<Chapter?>) -> some View {
        if book.kind == .comic {
            self
        } else {
            self
                .onLongPressGesture {
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    previewing.wrappedValue = chapter
                }
                .accessibilityAction(named: Text("chapter.preview")) { previewing.wrappedValue = chapter }
        }
    }
}

/// Copies the page a chapter came from. Only for a chapter that has one — see
/// `Chapter.webURL`.
struct CopyChapterLinkButton: View {
    let link: URL

    var body: some View {
        Button {
            UIPasteboard.general.url = link
        } label: {
            Label("chapter.copyLink", systemImage: "link")
        }
        .tint(.indigo)
        .accessibilityIdentifier("chapter.copyLink")
    }
}

/// The whole chapter in a sheet, read without moving the reading position.
struct ChapterPreview: View {
    let book: Book
    let chapter: Chapter

    @Environment(AppEnvironment.self) private var env
    @State private var title: String?
    @State private var phase = Phase.loading

    private enum Phase {
        case loading
        case text([String])
        case failed(String)
    }

    var body: some View {
        let script = ReaderSettings.shared.chineseScript
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                Text(ChineseText.rendered(title ?? chapter.title, in: script))
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                    .padding(.bottom, 4)
                if case .text(let paragraphs) = phase {
                    ForEach(paragraphs.indices, id: \.self) { index in
                        Text(ChineseText.rendered(paragraphs[index], in: script))
                            .font(.callout)
                            .lineSpacing(6)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 24)
            .padding(.top, 32)
            .padding(.bottom, 24)
        }
        .accessibilityIdentifier("chapter.preview")
        .overlay {
            switch phase {
            case .loading:
                ProgressView()
            case .text:
                EmptyView()
            case .failed(let message):
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(24)
            }
        }
        .task { await load() }
        .presentationDetents([.fraction(0.7), .large])
        .presentationContentInteraction(.scrolls)
        .presentationDragIndicator(.visible)
        .presentationBackground(Color(.systemBackground))
    }

    private func load() async {
        do {
            let paragraphs = try await paragraphs()
            title = try? env.repo.chapterTitle(chapterId: chapter.id)
            let blank = paragraphs.allSatisfy {
                $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            phase = blank ? .failed(String(localized: "chapter.preview.empty")) : .text(paragraphs)
        } catch is CancellationError {
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    private func paragraphs() async throws -> [String] {
        if chapter.isDownloaded {
            let files = env.files
            let siteId = book.siteId
            let siteBookId = book.siteBookId
            let siteChapterId = chapter.siteChapterId
            let stored = await Task.detached(priority: .userInitiated) {
                (try? files.readParagraphs(
                    siteId: siteId, siteBookId: siteBookId, siteChapterId: siteChapterId
                )) ?? files.readBlocks(
                    siteId: siteId, siteBookId: siteBookId, siteChapterId: siteChapterId
                )?.map(\.plainText)
            }.value
            if let stored, !stored.isEmpty { return stored }
        }
        if let cached = await env.cache.paragraphs(of: book, siteChapterId: chapter.siteChapterId) {
            return cached
        }
        if book.isLocal { throw LocalBookError.contentDeleted }
        if book.kind == .feed { throw FeedService.FeedError.emptyArticle }
        guard let rule = env.sites.rule(id: book.siteId) else {
            throw BookService.ServiceError.badURL
        }
        let fetched = try await env.bookService.chapterParagraphs(rule: rule, chapter: chapter)
        env.cache.store(paragraphs: fetched, of: book, siteChapterId: chapter.siteChapterId)
        return fetched
    }
}
