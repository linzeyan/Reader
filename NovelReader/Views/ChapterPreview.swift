import SwiftUI
import UIKit

extension View {
    /// What a row of any catalog answers to, in one place so that no kind of book goes
    /// without: a long press previews the chapter, a swipe right copies its link, after
    /// `leading`, and a swipe left deletes its download. An imported book keeps its text:
    /// there is no site to fetch it from again.
    func catalogActions<Leading: View>(
        _ chapter: Chapter, of book: Book, previewing: Binding<Chapter?>,
        onDelete: @escaping (Chapter) -> Void,
        @ViewBuilder leading: () -> Leading = { EmptyView() }
    ) -> some View {
        self
            .onLongPressGesture {
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                previewing.wrappedValue = chapter
            }
            .accessibilityAction(named: Text("chapter.preview")) { previewing.wrappedValue = chapter }
            .accessibilityAddTraits(.isButton)
            // A full swipe fires an edge's first button.
            .swipeActions(edge: .leading) {
                leading()
                if let link = chapter.webURL { CopyChapterLinkButton(link: link) }
            }
            // Not for a subscription: a feed does not send an article's text twice.
            .swipeActions(edge: .trailing, allowsFullSwipe: book.kind != .feed) {
                if chapter.isDownloaded, !book.isLocal {
                    // Tinted rather than `.destructive`, which takes the row away.
                    Button {
                        onDelete(chapter)
                    } label: {
                        Label("chapter.deleteDownload", systemImage: "trash")
                    }
                    .tint(.red)
                    .accessibilityIdentifier("chapter.deleteDownload")
                }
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

/// The whole chapter in a sheet, whatever it is made of, read without moving the reading
/// position.
struct ChapterPreview: View {
    let book: Book
    let chapter: Chapter

    @Environment(AppEnvironment.self) private var env
    @Environment(\.colorScheme) private var colorScheme
    @State private var title: String?
    @State private var phase = Phase.loading

    private enum Phase {
        case loading
        case prose([Piece])
        case pages(ComicReaderModel.LoadedChapter)
        case failed(String)
    }

    private enum Piece {
        case text(String)
        case picture(URL, CGSize, alt: String)
    }

    var body: some View {
        content
            .overlay {
                switch phase {
                case .loading:
                    ProgressView()
                case .prose, .pages:
                    EmptyView()
                case .failed(let message):
                    Text(message)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(24)
                }
            }
            // On black whatever the system is set to, as the comic reader is. Not
            // `preferredColorScheme`, which the page underneath takes up for a moment too.
            .environment(\.colorScheme, book.kind == .comic ? .dark : colorScheme)
            .task { await load() }
            .presentationDetents([.fraction(0.7), .large])
            .presentationContentInteraction(.scrolls)
            .presentationDragIndicator(.visible)
            .presentationBackground(book.kind == .comic ? .black : Color(.systemBackground))
    }

    @ViewBuilder
    private var content: some View {
        if book.kind == .comic {
            VStack(alignment: .leading, spacing: 0) {
                heading
                    .padding(.horizontal, 24)
                    .padding(.top, 32)
                    .padding(.bottom, 16)
                if case .pages(let opened) = phase {
                    pages(of: opened)
                } else {
                    Spacer()
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("chapter.preview")
        } else {
            prose
        }
    }

    private var heading: some View {
        Text(ChineseText.rendered(title ?? chapter.title, in: ReaderSettings.shared.chineseScript))
            .font(.headline)
            .accessibilityAddTraits(.isHeader)
    }

    private func pages(of opened: ComicReaderModel.LoadedChapter) -> some View {
        ComicScrollingPages(
            chapters: [opened], target: nil, footer: .none, fetcher: env.images,
            autoScroll: nil, autoTurn: nil,
            onPlaceChange: { _ in }, onNeedsNext: {}, onNeedsPrevious: {}, onTouch: { _ in },
            onTap: { _ in false }, onTargetReached: {}, onAutoScrollEnded: {}, trace: nil
        )
        .ignoresSafeArea(edges: .bottom)
    }

    private var prose: some View {
        let script = ReaderSettings.shared.chineseScript
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                heading.padding(.bottom, 4)
                if case .prose(let pieces) = phase {
                    ForEach(pieces.indices, id: \.self) { index in
                        switch pieces[index] {
                        case .text(let text):
                            Text(ChineseText.rendered(text, in: script))
                                .font(.callout)
                                .lineSpacing(6)
                        case .picture(let file, let size, let alt):
                            PreviewPicture(file: file, size: size, alt: alt)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 24)
            .padding(.top, 32)
            .padding(.bottom, 24)
        }
        .accessibilityIdentifier("chapter.preview")
    }

    private func load() async {
        do {
            title = try? env.repo.chapterTitle(chapterId: chapter.id)
            if book.kind == .comic {
                phase = .pages(try await ComicReaderModel.open(chapter, of: book, env: env))
                return
            }
            let pieces = try await pieces()
            phase = pieces.isEmpty
                ? .failed(String(localized: "chapter.preview.empty")) : .prose(pieces)
        } catch is CancellationError {
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    private func pieces() async throws -> [Piece] {
        if book.kind == .feed, let article = await storedArticle() { return article }
        return try await paragraphs().filter { !Self.isBlank($0) }.map { .text($0) }
    }

    private nonisolated static func isBlank(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// An article as it was stored, with its pictures. Nil for one stored as plain text.
    private func storedArticle() async -> [Piece]? {
        guard chapter.isDownloaded else { return nil }
        let downloads = env.downloads
        let book = self.book
        let siteChapterId = chapter.siteChapterId
        return await Task.detached(priority: .userInitiated) {
            guard let blocks = downloads.readBlocks(book: book, siteChapterId: siteChapterId)
            else { return nil }
            let directory = downloads.imageDirectory(book: book, siteChapterId: siteChapterId)
            return blocks.compactMap { block in
                if let image = block.image, let file = image.file,
                   let width = image.width, let height = image.height, width > 0, height > 0 {
                    return .picture(
                        directory.appendingPathComponent(file),
                        CGSize(width: width, height: height), alt: block.plainText
                    )
                }
                return Self.isBlank(block.plainText) ? nil : .text(block.plainText)
            }
        }.value
    }

    private func paragraphs() async throws -> [String] {
        if chapter.isDownloaded {
            let files = env.files
            let siteId = book.siteId
            let siteBookId = book.siteBookId
            let siteChapterId = chapter.siteChapterId
            let stored = await Task.detached(priority: .userInitiated) {
                try? files.readParagraphs(
                    siteId: siteId, siteBookId: siteBookId, siteChapterId: siteChapterId
                )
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

/// One of an article's pictures, never drawn above its own size and decoded only while it is
/// near the screen.
private struct PreviewPicture: View {
    let file: URL
    let size: CGSize
    let alt: String

    @Environment(\.displayScale) private var displayScale
    @State private var image: UIImage?

    var body: some View {
        Color.clear
            .aspectRatio(size.width / size.height, contentMode: .fit)
            .frame(maxWidth: size.width)
            .overlay {
                GeometryReader { proxy in
                    ZStack {
                        Color(.secondarySystemBackground).opacity(image == nil ? 1 : 0)
                        if let image { Image(uiImage: image).resizable() }
                    }
                    .task(id: proxy.size.width) { await decode(fitting: proxy.size.width) }
                }
            }
            .frame(maxWidth: .infinity)
            .onDisappear { image = nil }
            .accessibilityElement()
            .accessibilityLabel(alt)
            .accessibilityAddTraits(.isImage)
            .accessibilityIdentifier("chapter.preview.picture")
    }

    private func decode(fitting width: CGFloat) async {
        guard width > 0 else { return }
        let file = self.file
        let scale = displayScale
        image = await Task.detached(priority: .userInitiated) {
            (try? Data(contentsOf: file)).flatMap {
                ComicPageStore.decode($0, fitting: width, scale: scale)
            }
        }.value
    }
}
