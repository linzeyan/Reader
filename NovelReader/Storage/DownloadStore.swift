import Foundation
import GRDB

/// Keeps the download index and the files on disk in agreement.
///
/// Every mutation touches both a database flag and a file, so the ordering
/// matters: the flag is cleared *before* the file is removed. If the process
/// dies between the two, the result is an orphaned file — wasted space that a
/// later re-download simply overwrites. The reverse order would leave a row
/// claiming a chapter is available when its text is already gone, which the
/// reader would surface as a broken chapter.
struct DownloadStore {
    let database: AppDatabase
    let files: ChapterFileStore

    private var writer: any DatabaseWriter { database.writer }

    // MARK: - Saving

    /// Writes chapter text and flags the index entry as downloaded.
    /// The file is written first here — the mirror image of deletion — so a flag
    /// is never set for text that failed to land.
    func save(
        paragraphs: [String],
        book: Book,
        siteChapterId: String,
        now: Date = Date()
    ) throws {
        try files.write(
            paragraphs: paragraphs,
            siteId: book.siteId,
            siteBookId: book.siteBookId,
            siteChapterId: siteChapterId
        )
        try writer.write { db in
            let id = Chapter.makeId(bookId: book.id, siteChapterId: siteChapterId)
            guard var chapter = try Chapter.fetchOne(db, key: id) else { return }
            chapter.downloadedAt = now
            try chapter.update(db)
            try FullTextIndex.write(paragraphs: paragraphs, chapterId: id, in: db)
        }
    }

    /// The same contract for an article: its structure and the plain text it flattens to
    /// both land before the flag says it is readable. See `ChapterFileStore.write(blocks:)`
    /// for why both files are written.
    func save(blocks: [ArticleBlock], book: Book, siteChapterId: String, now: Date = Date()) throws {
        try files.write(
            blocks: blocks, siteId: book.siteId, siteBookId: book.siteBookId,
            siteChapterId: siteChapterId
        )
        try writer.write { db in
            let id = Chapter.makeId(bookId: book.id, siteChapterId: siteChapterId)
            guard var chapter = try Chapter.fetchOne(db, key: id) else { return }
            chapter.downloadedAt = now
            try chapter.update(db)
            // The same flattening the file gets, so an article is searchable on the words
            // it reads as — see `ChapterFileStore.write(blocks:)`, which writes exactly
            // this alongside the structure.
            try FullTextIndex.write(
                paragraphs: blocks.map(\.plainText).filter { !$0.isEmpty },
                chapterId: id, in: db
            )
        }
    }

    /// One of an article's pictures, before the blocks that name it are written.
    ///
    /// No flag of its own and deliberately no ordering promise beyond that: a picture that
    /// lands and is then never referred to — because the article's blocks failed to
    /// write — is bytes in a directory the chapter's own delete scope already covers.
    func write(image data: Data, named name: String, book: Book, siteChapterId: String) throws {
        try files.write(
            image: data, named: name, siteId: book.siteId, siteBookId: book.siteBookId,
            siteChapterId: siteChapterId
        )
    }

    /// The same contract for a comic chapter: the pages land first, and only a chapter
    /// that is on disk gets the flag that says so. A `nil` page is one the site would
    /// not give up; `ChapterFileStore.writePages` keeps its place in the numbering.
    func save(pages: [Data?], book: Book, siteChapterId: String, now: Date = Date()) throws {
        try savePages(book: book, siteChapterId: siteChapterId, now: now) { add in
            for page in pages { try add(page) }
        }
    }

    /// The same, for pages read one at a time — see `ChapterFileStore.writePages`. A
    /// chapter that turned out to have none is not flagged.
    @discardableResult
    func savePages(
        book: Book, siteChapterId: String, now: Date = Date(),
        _ body: (_ add: (Data?) throws -> Void) throws -> Void
    ) throws -> Int {
        let count = try files.writePages(
            siteId: book.siteId, siteBookId: book.siteBookId, siteChapterId: siteChapterId, body
        )
        guard count > 0 else { return 0 }
        try writer.write { db in
            let id = Chapter.makeId(bookId: book.id, siteChapterId: siteChapterId)
            guard var chapter = try Chapter.fetchOne(db, key: id) else { return }
            chapter.downloadedAt = now
            try chapter.update(db)
        }
        return count
    }

    /// Fills in one page of a chapter that is already on the device, and touches nothing
    /// in the database: the chapter was downloaded before this and is downloaded after
    /// it. See `ChapterFileStore.fillPage`.
    func fillPage(_ bytes: Data, index: Int, book: Book, siteChapterId: String) throws {
        try files.fillPage(
            bytes, index: index, siteId: book.siteId, siteBookId: book.siteBookId,
            siteChapterId: siteChapterId
        )
    }

    func readParagraphs(book: Book, siteChapterId: String) throws -> [String] {
        try files.readParagraphs(
            siteId: book.siteId, siteBookId: book.siteBookId, siteChapterId: siteChapterId
        )
    }

    /// An article's blocks, or nil for anything stored as prose — which is every novel
    /// chapter, and every article taken in before this app knew about structure.
    func readBlocks(book: Book, siteChapterId: String) -> [ArticleBlock]? {
        files.readBlocks(
            siteId: book.siteId, siteBookId: book.siteBookId, siteChapterId: siteChapterId
        )
    }

    /// Where an article's pictures are, which is what the layout resolves their file names
    /// against.
    func imageDirectory(book: Book, siteChapterId: String) -> URL {
        files.imageDirectory(
            siteId: book.siteId, siteBookId: book.siteBookId, siteChapterId: siteChapterId
        )
    }

    // MARK: - Deleting (requirement 4.3)

    /// The four delete levels the product requires. Carries book/site ids so the
    /// file layer can find the subtree without another database round-trip.
    enum Scope: Equatable {
        case chapter(book: Book, siteChapterId: String)
        case book(Book)
        case site(siteId: String)
        case everything
    }

    /// Quick enough for the main actor at any scope: the flags in one statement, the files
    /// by renaming them away. What is left behind — the bytes, and the searchable copy no
    /// query can reach once the flag is gone — is `reclaimDeleted`'s.
    func delete(_ scope: Scope) throws {
        try clearFlags(for: scope)
        try files.discard(fileScope(for: scope))
    }

    /// Several chapters of one book, in one transaction.
    func delete(_ siteChapterIds: [String], of book: Book) throws {
        try writer.write { db in
            for siteChapterId in siteChapterIds {
                try db.execute(
                    sql: "UPDATE chapter SET downloadedAt = NULL WHERE id = ?",
                    arguments: [Chapter.makeId(bookId: book.id, siteChapterId: siteChapterId)]
                )
            }
        }
        for siteChapterId in siteChapterIds {
            try files.discard(fileScope(for: .chapter(book: book, siteChapterId: siteChapterId)))
        }
    }

    /// How many chapters' searchable text one transaction of `reclaimDeleted` drops.
    static let reclaimBatch = 5

    /// Gives back the space `delete` only took out of sight. Never on the main actor:
    /// a millisecond a chapter on an M5 Max. In small transactions, because the database is
    /// one queue and everything on screen waits for the one in progress.
    ///
    /// Safe to interrupt and to run twice; the launch runs it for a delete the app did not
    /// live to finish.
    func reclaimDeleted() throws {
        files.emptyTrash()
        let orphans = try writer.read { db in try FullTextIndex.orphans(in: db) }
        for start in stride(from: 0, to: orphans.count, by: Self.reclaimBatch) {
            let batch = orphans[start..<min(start + Self.reclaimBatch, orphans.count)]
            try writer.write { db in try FullTextIndex.forget(batch, in: db) }
        }
    }

    private func fileScope(for scope: Scope) -> ChapterFileStore.Scope {
        switch scope {
        case let .chapter(book, siteChapterId):
            return .chapter(siteId: book.siteId, siteBookId: book.siteBookId, siteChapterId: siteChapterId)
        case let .book(book):
            return .book(siteId: book.siteId, siteBookId: book.siteBookId)
        case let .site(siteId):
            return .site(siteId: siteId)
        case .everything:
            return .everything
        }
    }

    /// Clears the download flags a scope covers. That alone takes the chapters out of
    /// search: `FullTextIndex.candidates` joins on the flag.
    private func clearFlags(for scope: Scope) throws {
        try writer.write { db in
            switch scope {
            case let .chapter(book, siteChapterId):
                let id = Chapter.makeId(bookId: book.id, siteChapterId: siteChapterId)
                try db.execute(
                    sql: "UPDATE chapter SET downloadedAt = NULL WHERE id = ?",
                    arguments: [id]
                )
            case let .book(book):
                try db.execute(
                    sql: "UPDATE chapter SET downloadedAt = NULL WHERE bookId = ?",
                    arguments: [book.id]
                )
            case let .site(siteId):
                // chapter has no siteId of its own; scope through its book.
                try db.execute(
                    sql: """
                    UPDATE chapter SET downloadedAt = NULL
                    WHERE bookId IN (SELECT id FROM book WHERE siteId = ?)
                    """,
                    arguments: [siteId]
                )
            case .everything:
                try db.execute(sql: "UPDATE chapter SET downloadedAt = NULL")
            }
        }
    }

    // MARK: - Backfilling the searchable text

    /// How many chapters one pass of the backfill reads.
    ///
    /// Bounded because this runs against a library that may hold thousands of downloaded
    /// chapters, and a launch that read every one of them before the app settled would be
    /// a launch the reader waits through. A few hundred small files is well under a
    /// second, and the next pass follows immediately.
    static let indexBatch = 200

    /// Reads downloaded chapters into the searchable copy, one batch at a time, and
    /// answers how many it took.
    ///
    /// The backfill exists because the text lives in files and the schema migration that
    /// created the index could not reach them — so every reader who already had a library
    /// arrives with an empty index over a full shelf. Until this has run, their search is
    /// honest but empty, which is the right way round: it never claims a chapter it has
    /// not read.
    ///
    /// The files are read *outside* the write transaction. Hundreds of file reads inside
    /// one would hold the database against the reader's own progress writes for as long
    /// as the disk took.
    ///
    /// A chapter whose file cannot be read is indexed as nothing rather than skipped. It
    /// has to be: the pending query finds chapters by the absence of a row, so skipping
    /// one would offer it again on every pass, for ever. An empty row says what is true —
    /// there is no text here to find — matches nothing, and is overwritten with the real
    /// thing if the chapter is ever downloaded again.
    @discardableResult
    func indexPendingText(limit: Int = indexBatch) throws -> Int {
        let pending = try writer.read { db in try FullTextIndex.pending(limit: limit, in: db) }
        guard !pending.isEmpty else { return 0 }
        let texts = pending.map { entry in
            (
                entry.chapterId,
                (try? files.readParagraphs(
                    siteId: entry.siteId, siteBookId: entry.siteBookId,
                    siteChapterId: entry.siteChapterId
                )) ?? []
            )
        }
        try writer.write { db in
            for (chapterId, paragraphs) in texts {
                try FullTextIndex.write(paragraphs: paragraphs, chapterId: chapterId, in: db)
            }
        }
        return pending.count
    }

    // MARK: - Accounting

    func downloadedCount(bookId: String) throws -> Int {
        try writer.read { db in
            try Chapter
                .filter(Column("bookId") == bookId && Column("downloadedAt") != nil)
                .fetchCount(db)
        }
    }

    func size(of scope: Scope) -> Int64 {
        files.size(of: fileScope(for: scope))
    }
}
