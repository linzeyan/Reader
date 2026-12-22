import SwiftUI
import UIKit

extension View {
    /// The long press on a catalog row: the chapter's opening under a preview, and the
    /// row's actions. Nothing here touches the reading position.
    func chapterMenu(book: Book, chapter: Chapter, open: @escaping () -> Void) -> some View {
        modifier(ChapterMenu(book: book, chapter: chapter, open: open))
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

private struct ChapterMenu: ViewModifier {
    let book: Book
    let chapter: Chapter
    let open: () -> Void

    @Environment(AppEnvironment.self) private var env

    @ViewBuilder
    func body(content: Content) -> some View {
        if book.kind == .comic {
            content.contextMenu { items }
        } else {
            content.contextMenu {
                items
            } preview: {
                ChapterPreview(book: book, chapter: chapter).environment(env)
            }
        }
    }

    @ViewBuilder
    private var items: some View {
        Button(action: open) {
            Label("chapter.open", systemImage: "book")
        }
        if let link = chapter.webURL { CopyChapterLinkButton(link: link) }
    }
}

struct ChapterPreview: View {
    let book: Book
    let chapter: Chapter

    @Environment(AppEnvironment.self) private var env
    @State private var title: String?
    @State private var phase = Phase.loading

    private enum Phase {
        case loading
        case text(String)
        case failed(String)
    }

    var body: some View {
        let script = ReaderSettings.shared.chineseScript
        VStack(alignment: .leading, spacing: 14) {
            Text(ChineseText.rendered(title ?? chapter.title, in: script))
                .font(.headline)
                .fixedSize(horizontal: false, vertical: true)
            switch phase {
            case .loading:
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .text(let text):
                Text(ChineseText.rendered(text, in: script))
                    .font(.callout)
                    .lineSpacing(6)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            case .failed(let message):
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(20)
        .frame(width: 340, height: 480, alignment: .topLeading)
        .background(Color(.systemBackground))
        .task { await load() }
    }

    private func load() async {
        do {
            let paragraphs = try await paragraphs()
            title = try? env.repo.chapterTitle(chapterId: chapter.id)
            let shown = paragraphs.prefix(60).joined(separator: "\n")
            phase = shown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? .failed(String(localized: "chapter.preview.empty"))
                : .text(shown)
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
