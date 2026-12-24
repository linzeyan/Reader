import SwiftUI

/// The catalog both readers open over the page: one list, so what a row can do does not
/// depend on which kind of book is open.
struct ChapterCatalogList: View {
    let book: Book
    /// In reading order.
    let chapters: [Chapter]
    let currentIndex: Int?
    let onPick: (Chapter) -> Void
    let onDelete: (Chapter) -> Void

    @Environment(AppEnvironment.self) private var env
    @State private var previewing: Chapter?

    var body: some View {
        ScrollViewReader { proxy in
            // Hoisted out of the row builder: per row it makes the list quadratic.
            let lastReadIndex = book.lastReadIndex(in: chapters)
            List(ordered) { chapter in
                HStack {
                    ChapterRow(
                        chapter: chapter,
                        isMarked: chapter.isMarked(for: book.kind, lastReadIndex: lastReadIndex),
                        kind: book.kind
                    )
                    if chapter.index == currentIndex {
                        Image(systemName: "chevron.right").font(.caption)
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture { onPick(chapter) }
                .accessibilityElement(children: .combine)
                .catalogActions(chapter, of: book, previewing: $previewing, onDelete: onDelete)
            }
            .sheet(item: $previewing) { ChapterPreview(book: book, chapter: $0) }
            // In `task`, because `scrollTo` needs rows to aim at.
            .task {
                guard let currentIndex, chapters.indices.contains(currentIndex) else { return }
                proxy.scrollTo(chapters[currentIndex].id, anchor: .center)
            }
        }
    }

    /// The same order the book's own catalog screen is in — one book, one direction.
    private var ordered: [Chapter] {
        env.librarySettings.isCatalogDescending(bookId: book.id, kind: book.kind)
            ? Array(chapters.reversed())
            : chapters
    }
}
