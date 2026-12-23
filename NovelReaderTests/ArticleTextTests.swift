import UIKit
import XCTest
@testable import NovelReader

/// What composing an article must not break.
///
/// Structure was added to the reader by making one attributed string out of blocks instead
/// of out of strings — deliberately, so that the anchors, the highlights, the stored
/// position, both renderers and the whole of `TextAnchor` went on working untouched. That
/// only holds while block *n* is anchor paragraph *n*, which is what most of this suite is
/// about: an article that quietly renumbered itself would move every bookmark and
/// highlight in it, silently, and there is no way back from that.
@MainActor
final class ArticleTextTests: XCTestCase {
    private func typography() -> ReaderTypography {
        ReaderTypography(
            body: .systemFont(ofSize: 18),
            title: .systemFont(ofSize: 22, weight: .semibold),
            lineSpacing: 8,
            paragraphSpacing: 14,
            color: .black
        )
    }

    private func text(
        _ blocks: [ArticleBlock], subtitle: String? = nil, layout: ArticleLayout? = nil
    ) -> ChapterText {
        ChapterText(
            title: "An article", subtitle: subtitle, blocks: blocks,
            typography: typography(), layout: layout, alignment: .natural
        )
    }

    // MARK: - Anchors

    func testEveryBlockIsOneAnchorParagraph() {
        let blocks: [ArticleBlock] = [
            ArticleBlock(kind: .heading, runs: [InlineRun(text: "A heading")], level: 2),
            .paragraph("Some prose."),
            ArticleBlock(kind: .code, runs: [InlineRun(text: "let x = 1")]),
            ArticleBlock(kind: .rule, runs: []),
            ArticleBlock(
                kind: .image, runs: [],
                image: ImageRef(source: "https://example.com/a.jpg", alt: "A picture")
            ),
            ArticleBlock(
                kind: .listItem, runs: [InlineRun(text: "An item")], level: 1, marker: "•"
            ),
        ]

        let composed = text(blocks)

        XCTAssertEqual(
            composed.paragraphRanges.count, blocks.count,
            "a block that produced no range would shift every anchor after it"
        )
        // And the ranges have to be in order and disjoint, or an offset resolves to two
        // different paragraphs depending on which end it is asked from.
        for (earlier, later) in zip(composed.paragraphRanges, composed.paragraphRanges.dropFirst()) {
            XCTAssertLessThanOrEqual(NSMaxRange(earlier), later.location)
        }
    }

    /// The subtitle is part of the heading, not a paragraph. If it took an index of its
    /// own, every stored position in every subscribed article would be off by one the day
    /// dates started being shown.
    func testASubtitleDoesNotTakeAParagraphIndex() {
        let blocks: [ArticleBlock] = [.paragraph("One."), .paragraph("Two.")]

        let withDate = text(blocks, subtitle: "4 September 2026")
        let without = text(blocks)

        XCTAssertEqual(withDate.paragraphRanges.count, 2)
        XCTAssertEqual(withDate.paragraphRanges.count, without.paragraphRanges.count)
        XCTAssertTrue(withDate.attributed.string.contains("4 September 2026"))
    }

    func testAnchorsResolveThroughTheBlockTheyName() {
        let composed = text([.paragraph("First."), .paragraph("Second."), .paragraph("Third.")])

        let anchor = TextAnchor(paragraph: 2, characterOffset: 0)
        let offset = composed.offset(for: anchor)

        XCTAssertEqual(composed.anchor(atOffset: offset), anchor)
        XCTAssertEqual(
            composed.attributed.attributedSubstring(
                from: composed.paragraphRanges[2]
            ).string,
            "Third."
        )
    }

    // MARK: - Links

    /// The list the tap hits are looked up in. A link whose range is wrong opens the wrong
    /// address from a place the reader did not press.
    func testLinksAreCollectedWithTheRangeTheyCover() throws {
        let composed = text([
            ArticleBlock(kind: .paragraph, runs: [
                InlineRun(text: "See "),
                InlineRun(text: "the other post", href: "https://example.com/other/"),
                InlineRun(text: " for more."),
            ]),
        ])

        XCTAssertEqual(composed.links.count, 1)
        let link = try XCTUnwrap(composed.links.first)
        XCTAssertEqual(link.url, URL(string: "https://example.com/other/"))
        XCTAssertEqual(
            composed.attributed.attributedSubstring(from: link.range).string, "the other post",
            "the range has to cover the link's own words and nothing around them"
        )
    }

    func testProseHasNoLinksToLookUp() {
        // Every novel chapter in the app goes through this path, and hit-testing a list
        // that is always empty is the cheap case it must stay.
        XCTAssertTrue(text([.paragraph("Nothing to see.")]).links.isEmpty)
    }

    func testAnAddressThatIsNotOneIsNotDrawnAsALink() {
        let composed = text([
            ArticleBlock(kind: .paragraph, runs: [InlineRun(text: "Broken", href: "")]),
        ])

        XCTAssertTrue(composed.links.isEmpty, "an empty address must not become a tappable link")
    }

    // MARK: - Pictures

    /// A picture that never arrived leaves the sentence around it readable. The block still
    /// has to exist, because every anchor after it is counted through it.
    func testAMissingPictureBecomesItsAltTextAndKeepsItsIndex() {
        let composed = text([
            .paragraph("Before."),
            ArticleBlock(
                kind: .image, runs: [],
                image: ImageRef(source: "https://example.com/a.jpg", alt: "A hillside")
            ),
            .paragraph("After."),
        ])

        XCTAssertEqual(composed.paragraphRanges.count, 3)
        XCTAssertEqual(
            composed.attributed.attributedSubstring(from: composed.paragraphRanges[1]).string,
            "A hillside"
        )
    }

    func testAStoredPictureIsLaidOutInsideTheMeasure() throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("ArticleTextTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let picture = UIGraphicsImageRenderer(size: CGSize(width: 800, height: 600)).image { _ in
            UIColor.gray.setFill()
            UIRectFill(CGRect(x: 0, y: 0, width: 800, height: 600))
        }
        try XCTUnwrap(picture.pngData()).write(to: directory.appendingPathComponent("0.png"))

        let composed = text(
            [ArticleBlock(
                kind: .image, runs: [],
                image: ImageRef(
                    source: "https://example.com/a.png", file: "0.png",
                    width: 800, height: 600, alt: "A picture"
                )
            )],
            layout: ArticleLayout(width: 300, maxImageHeight: 500, directory: directory, displayScale: 2)
        )

        let attachment = try XCTUnwrap(
            composed.attributed.attribute(
                .attachment, at: composed.paragraphRanges[0].location, effectiveRange: nil
            ) as? NSTextAttachment,
            "a picture on the device has to be drawn, not described"
        )
        XCTAssertEqual(attachment.bounds.width, 300, accuracy: 1, "scaled down to the measure")
        XCTAssertEqual(attachment.bounds.height, 225, accuracy: 1, "and kept in proportion")

        // And decoded to that size, not to the file's. The scrolling canvas redraws every
        // visible line on every scroll frame, so an attachment holding the stored picture
        // at its own size makes each frame a resample of the whole thing — which is the
        // entire reason an article used to scroll worse than a novel. A stored picture is
        // capped at 2048 pixels on its long edge; this one would arrive at 800 or 1600
        // depending on the renderer's scale, and either is several times too much.
        let decoded = try XCTUnwrap(attachment.image?.cgImage)
        XCTAssertEqual(
            CGFloat(decoded.width), 300 * 2, accuracy: 2,
            "the measure at the screen's scale, and no more detail than that"
        )
    }

    /// Fifteen articles stay loaded around the reader, so a layout that kept its bitmaps
    /// would cost hundreds of megabytes that nobody is looking at.
    func testALaidOutArticleDrawsItsPictureWithoutKeepingIt() throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("ArticleTextTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let red = UIGraphicsImageRenderer(size: CGSize(width: 300, height: 300)).image { _ in
            UIColor.red.setFill()
            UIRectFill(CGRect(x: 0, y: 0, width: 300, height: 300))
        }
        try XCTUnwrap(red.pngData()).write(to: directory.appendingPathComponent("0.png"))
        let composed = text(
            [ArticleBlock(
                kind: .image, runs: [],
                image: ImageRef(source: "https://example.com/a.png", file: "0.png", width: 300, height: 300)
            )],
            layout: ArticleLayout(width: 300, maxImageHeight: 500, directory: directory, displayScale: 1)
        )
        let column = ChapterColumn(text: composed, width: 300)
        column.layOut()

        let size = CGSize(width: 300, height: column.height)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        autoreleasepool {
            let drawn = UIGraphicsImageRenderer(size: size, format: format).image {
                column.draw(CGRect(origin: .zero, size: size), in: $0.cgContext)
            }
            XCTAssertGreaterThan(redPixels(in: drawn), 80_000, "the picture has to reach the page")
        }

        let picture = try XCTUnwrap(composed.attributed.attribute(
            .attachment, at: composed.paragraphRanges[0].location, effectiveRange: nil
        ) as? NSTextAttachment)
        weak var bitmap: UIImage?
        autoreleasepool { bitmap = picture.image }
        XCTAssertNotNil(bitmap)
        ArticlePicture.cache.removeAllObjects()
        XCTAssertNil(bitmap, "only the cache may hold a decoded picture, not the layout")
    }

    private func redPixels(in image: UIImage) -> Int {
        guard let source = image.cgImage else { return 0 }
        var bytes = [UInt8](repeating: 0, count: source.width * source.height * 4)
        CGContext(
            data: &bytes, width: source.width, height: source.height, bitsPerComponent: 8,
            bytesPerRow: source.width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )?.draw(source, in: CGRect(x: 0, y: 0, width: source.width, height: source.height))
        return stride(from: 0, to: bytes.count, by: 4).filter {
            bytes[$0] > 200 && bytes[$0 + 1] < 60 && bytes[$0 + 2] < 60
        }.count
    }

    func testASmallPictureIsNotBlownUpToFillTheMeasure() throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("ArticleTextTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let icon = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 40)).image { _ in
            UIColor.gray.setFill()
            UIRectFill(CGRect(x: 0, y: 0, width: 40, height: 40))
        }
        try XCTUnwrap(icon.pngData()).write(to: directory.appendingPathComponent("0.png"))

        let composed = text(
            [ArticleBlock(
                kind: .image, runs: [],
                image: ImageRef(
                    source: "https://example.com/icon.png", file: "0.png",
                    width: 40, height: 40
                )
            )],
            layout: ArticleLayout(width: 300, maxImageHeight: 500, directory: directory, displayScale: 2)
        )

        let attachment = try XCTUnwrap(
            composed.attributed.attribute(
                .attachment, at: composed.paragraphRanges[0].location, effectiveRange: nil
            ) as? NSTextAttachment
        )
        XCTAssertEqual(
            attachment.bounds.width, 40, accuracy: 1,
            "an author's inline icon blown across the column is not what they published"
        )
    }

    // MARK: - Outline

    /// The reader's own table of contents for one piece. Every entry has to name the block
    /// it came from, because that number is the anchor the jump lands on — an outline that
    /// counted only its own entries would send the reader to the wrong place, and would do
    /// it silently.
    func testTheOutlineNamesTheBlockEachHeadingIs() {
        let chapter = Chapter(
            id: Chapter.makeId(bookId: "b", siteChapterId: "a1"),
            bookId: "b", siteChapterId: "a1", index: 0, title: "An article", url: ""
        )
        let loaded = ReaderModel.LoadedChapter(chapter: chapter, blocks: [
            .paragraph("An opening line."),
            ArticleBlock(kind: .heading, runs: [InlineRun(text: "Why it matters")], level: 2),
            .paragraph("Some prose."),
            ArticleBlock(kind: .heading, runs: [InlineRun(text: "The trade-off")], level: 3),
            ArticleBlock(kind: .heading, runs: [InlineRun(text: "   ")], level: 3),
        ])

        XCTAssertEqual(loaded.outline.map(\.paragraph), [1, 3])
        XCTAssertEqual(loaded.outline.map(\.title), ["Why it matters", "The trade-off"])
        XCTAssertEqual(loaded.outline.map(\.level), [2, 3])
    }

    /// A novel chapter is a flat run of prose. Its outline is empty, and that emptiness is
    /// what keeps the second tab off the catalog sheet everywhere but an article.
    func testProseHasNoOutline() {
        let chapter = Chapter(
            id: Chapter.makeId(bookId: "b", siteChapterId: "c1"),
            bookId: "b", siteChapterId: "c1", index: 0, title: "Chapter One", url: ""
        )
        let loaded = ReaderModel.LoadedChapter(
            chapter: chapter, paragraphs: ["One.", "Two.", "Three."]
        )

        XCTAssertTrue(loaded.outline.isEmpty)
    }

    // MARK: - Decoding

    /// The extractor omits every flag that is false, which is most of them. A decoder that
    /// demanded them would fail a whole article over a word that simply is not bold.
    func testAbsentRunFlagsDecodeAsFalse() throws {
        let json = Data("""
        [{"kind": "paragraph", "runs": [{"text": "Plain."}]}]
        """.utf8)

        let blocks = try JSONDecoder().decode([ArticleBlock].self, from: json)

        XCTAssertEqual(blocks.count, 1)
        XCTAssertEqual(blocks[0].runs[0].text, "Plain.")
        XCTAssertFalse(blocks[0].runs[0].bold)
        XCTAssertNil(blocks[0].runs[0].href)
    }

    /// Losing the styling of one block is the small failure; refusing to open the article
    /// is the large one.
    func testAnUnknownKindReadsAsAParagraphRatherThanFailingTheArticle() throws {
        let json = Data("""
        [{"kind": "diagram", "runs": [{"text": "Something newer."}]},
         {"kind": "paragraph", "runs": [{"text": "And the rest of it."}]}]
        """.utf8)

        let blocks = try JSONDecoder().decode([ArticleBlock].self, from: json)

        XCTAssertEqual(blocks.map(\.kind), [.paragraph, .paragraph])
        XCTAssertEqual(blocks[0].plainText, "Something newer.")
    }

    /// What every part of the app that predates articles asks a block for: the highlight
    /// gesture, the bookmark excerpt, the accessibility label.
    func testPlainTextIsWhatTheRestOfTheAppReads() {
        let image = ArticleBlock(
            kind: .image, runs: [],
            image: ImageRef(source: "https://example.com/a.jpg", alt: "A hillside")
        )
        let item = ArticleBlock(
            kind: .listItem, runs: [InlineRun(text: "An item")], level: 1, marker: "1."
        )

        XCTAssertEqual(image.plainText, "A hillside")
        XCTAssertEqual(item.plainText, "1. An item")
        XCTAssertEqual(ArticleBlock(kind: .rule, runs: []).plainText, "")
    }
}
