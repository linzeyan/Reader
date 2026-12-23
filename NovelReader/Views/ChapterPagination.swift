import ImageIO
import SwiftUI
import UIKit

/// What a line of this reader's text looks like, as the numbers rather than as the object
/// that holds them.
///
/// The two renderers take this instead of `ReaderSettings`, which they used to hold. Size
/// can differ from book to book now — see `ReaderSettings.Overrides` — and a renderer
/// reading it off a shared settings object would lay out whatever the last book set.
/// Resolving happens once, in `ReaderView`, which is the only place that knows which book
/// is on screen. The other four travel with it because they are the rest of one question.
struct ReadingMetrics: Equatable {
    var fontName: String?
    var fontSize: Double
    var lineSpacing: Double
    var paragraphSpacing: Double
    var script: ChineseScript
}

/// The appearance settings as text attributes.
///
/// A value of its own rather than a read of `ReaderSettings` because pagination has
/// to be measurable without `UserDefaults` or a running app, and because breaking a
/// chapter into pages needs `UIFont` metrics that SwiftUI's `Font` does not expose.
struct ReaderTypography: Equatable {
    let body: UIFont
    let title: UIFont
    let lineSpacing: CGFloat
    let paragraphSpacing: CGFloat
    let color: UIColor

    init(body: UIFont, title: UIFont, lineSpacing: CGFloat, paragraphSpacing: CGFloat, color: UIColor) {
        self.body = body
        self.title = title
        self.lineSpacing = lineSpacing
        self.paragraphSpacing = paragraphSpacing
        self.color = color
    }

    /// The same faces, sizes and spacings the scrolling reader draws, so the two
    /// renderers are the same book in two shapes rather than two typefaces.
    ///
    /// The colour arrives separately because it is the one part of the reader's
    /// appearance that `ReaderSettings` cannot answer alone: with the theme following the
    /// system, only the view tree knows whether the page is light or dark right now.
    init(metrics: ReadingMetrics, color: UIColor) {
        let size = metrics.fontSize
        body = metrics.fontName.flatMap { UIFont(name: $0, size: size) } ?? .systemFont(ofSize: size)
        // Headings stay on the system face even when the body has a chosen font,
        // matching the scrolling reader's chapter titles.
        title = .systemFont(ofSize: size + 4, weight: .semibold)
        lineSpacing = metrics.lineSpacing
        paragraphSpacing = metrics.paragraphSpacing
        self.color = color
    }

    // MARK: - Faces an article needs

    /// Smaller than the body, for the things that are *about* the text rather than part
    /// of it: an article's date, a picture's caption where the picture is missing.
    var caption: UIFont { .systemFont(ofSize: max(11, body.pointSize - 3)) }

    /// A heading, sized off the reader's own body size so that it scales with the slider
    /// they actually use. Levels below three all read the same, because an article nested
    /// four deep is one whose author has stopped distinguishing them too.
    func heading(level: Int) -> UIFont {
        let bump: CGFloat = switch level {
        case ...1: 6
        case 2: 4
        case 3: 2
        default: 1
        }
        return .systemFont(ofSize: body.pointSize + bump, weight: .semibold)
    }

    /// The monospaced face, for listings and inline code. A point smaller than the body:
    /// monospaced faces run wider, and a listing set at the body size wraps where the same
    /// sentence of prose would not.
    var mono: UIFont { .monospacedSystemFont(ofSize: max(10, body.pointSize - 1), weight: .regular) }

    var italicBody: UIFont { emphasised(body, bold: false, italic: true) }

    /// The reader's own face with weight or slant added, falling back to the face itself
    /// where it has no such variant — which is most CJK families, where a synthesised
    /// italic is a smear rather than a style.
    func emphasised(_ font: UIFont, bold: Bool, italic: Bool) -> UIFont {
        var traits = font.fontDescriptor.symbolicTraits
        if bold { traits.insert(.traitBold) }
        if italic { traits.insert(.traitItalic) }
        guard let descriptor = font.fontDescriptor.withSymbolicTraits(traits) else { return font }
        return UIFont(descriptor: descriptor, size: font.pointSize)
    }

    /// Derived from the reader's own text colour rather than a fixed grey, because that
    /// colour is now anything they like — near-black on cream, near-white on their own
    /// photograph — and a grey that is secondary on one page is invisible on another.
    var secondaryColor: UIColor { color.withAlphaComponent(0.62) }

    /// Links are the one thing here that is not the reader's colour: they have to be
    /// visibly *not* body text, and the tint is what the rest of the app already uses to
    /// mean "this does something".
    var linkColor: UIColor { .tintColor }

    /// A wash rather than a colour, for the same reason `secondaryColor` is derived: it
    /// has to sit a shade off the page whatever the page is.
    var codeBackground: UIColor { color.withAlphaComponent(0.06) }
}

/// One chapter as a single attributed string, plus the map back to paragraph
/// coordinates.
///
/// The map is the whole point: layout works in UTF-16 offsets into one string, and
/// a stored `TextAnchor` names a paragraph and an offset inside it. Keeping the two
/// side by side in one value means no other type has to know how the chapter was
/// stitched together.
struct ChapterText {
    let attributed: NSAttributedString
    /// Range of each paragraph, indexed the way the site rule split them — the same
    /// index a `TextAnchor` stores. Excludes the newline that separates paragraphs,
    /// so an offset inside a range is always an offset inside real text.
    let paragraphRanges: [NSRange]
    /// The composed text as an `NSString`. Held rather than bridged on demand because
    /// every offset in this type is a UTF-16 index, and a press-and-drag asks for
    /// characters dozens of times a second.
    private let characters: NSString
    /// Every link in the chapter, in composed-string coordinates.
    ///
    /// Collected once here rather than looked up at the point of a tap, because a tap has
    /// a *point* and the attribute has a *range*: turning one into the other means asking
    /// where a range was drawn, which is what both renderers already do to hit a
    /// highlight. The list is empty for everything but an article.
    let links: [Link]

    /// One link: the characters it covers, and where it goes.
    struct Link: Equatable {
        let range: NSRange
        let url: URL
    }

    /// Prose, which is what a novel chapter and an imported document are: one paragraph
    /// per string, nothing inside them to mark up.
    ///
    /// - Parameter alignment: how body text sits in its measure. Justified for a page,
    ///   which has a visible right edge; ragged for the scrolling column, which has
    ///   none and where justification would only stretch lines against an edge nobody
    ///   can see. Defaults to the page's answer, so the paginated renderer reads the
    ///   same as it always has.
    init(
        title: String,
        paragraphs: [String],
        typography: ReaderTypography,
        alignment: NSTextAlignment = .justified,
        script: ChineseScript = .off
    ) {
        self.init(
            title: title, blocks: paragraphs.map(ArticleBlock.paragraph),
            typography: typography, alignment: alignment, script: script
        )
    }

    /// An article, which has shape: headings, a photograph, a listing, links inside its
    /// sentences. Composed here rather than in a renderer of its own so that everything
    /// downstream — the anchor arithmetic, both renderers, highlights, the position — goes
    /// on working on one attributed string and one map of paragraph ranges.
    ///
    /// - Parameter subtitle: a line under the title, in the secondary colour. Where an
    ///   article's date goes: the scrolling reader runs one article into the next, and the
    ///   title alone was a thin thing to mark that boundary with.
    /// - Parameter layout: what the images have to fit inside, and where they are stored.
    ///   Nil lays the article out with its pictures left out, which is what a renderer that
    ///   has no measure yet has to do.
    /// - Parameter script: which Chinese script to render in. Applied here, at the last
    ///   moment before the text becomes glyphs, rather than where the chapter was fetched:
    ///   the stored text stays the publisher's, so changing the setting redraws the book
    ///   instead of re-downloading it, and a chapter cached in one script is not stuck in it.
    /// - Parameter titleLink: the page this piece came from, for an article whose publisher
    ///   gave it one. Tapping the title opens it — the affordance every feed reader has,
    ///   and the one that matters most on the feeds that publish a summary and keep the
    ///   piece on their own site.
    init(
        title: String,
        subtitle: String? = nil,
        titleLink: URL? = nil,
        blocks: [ArticleBlock],
        typography: ReaderTypography,
        layout: ArticleLayout? = nil,
        alignment: NSTextAlignment = .justified,
        script: ChineseScript = .off
    ) {
        let title = ChineseText.rendered(title, in: script)
        let subtitle = subtitle.map { ChineseText.rendered($0, in: script) }
        let blocks = blocks.map { $0.rendered(in: script) }
        let composed = NSMutableAttributedString()
        var ranges: [NSRange] = []

        // What `paragraphSpacing` has to be set to for the reader to *get* the spacing
        // they chose. TextKit lays the line spacing under a paragraph's last line as
        // well as between its lines, and then adds the paragraph spacing on top — so
        // asking for 14 with 9 of line spacing put 23 points between paragraphs, while
        // the scrolling reader's `.padding(.bottom, 14)` put 14. That is the reported
        // "same settings, different paragraph spacing between the two modes", measured:
        // 23 against 14. Both renderers compose through here now, so subtracting the
        // leading once is what makes the slider mean what it says in both.
        let betweenParagraphs = max(0, typography.paragraphSpacing - typography.lineSpacing)

        let titleStyle = NSMutableParagraphStyle()
        titleStyle.lineSpacing = typography.lineSpacing
        // A heading needs more air under it than between two paragraphs, or the
        // first line of the chapter reads as part of the title.
        titleStyle.paragraphSpacing = subtitle == nil ? betweenParagraphs + 8 : 2
        var titleAttributes: [NSAttributedString.Key: Any] = [
            .font: typography.title,
            .foregroundColor: typography.color,
            .paragraphStyle: titleStyle,
        ]
        // Linked but not *styled* as a link, which is the one place this composes a link
        // without the tint and the underline. A headline set in link blue reads as a
        // hyperlink someone dropped into the prose; what is wanted is the affordance every
        // feed reader has, where the piece's own title is the way back to the page it came
        // from. Both renderers pick this up for free — `links` below is collected over the
        // whole string, and the tap that opens it is the one inline links already use.
        if let titleLink { titleAttributes[.link] = titleLink }
        composed.append(NSAttributedString(string: title, attributes: titleAttributes))

        let bodyStyle = NSMutableParagraphStyle()
        bodyStyle.lineSpacing = typography.lineSpacing
        bodyStyle.paragraphSpacing = betweenParagraphs
        // Justified for a page: a fixed page has a visible right edge, and a ragged one
        // reads as a rendering fault rather than as a choice. CJK text justifies without
        // gaps because the glyphs are uniform width. The scrolling column asks for
        // ragged — see the parameter.
        bodyStyle.alignment = alignment
        let bodyAttributes: [NSAttributedString.Key: Any] = [
            .font: typography.body,
            .foregroundColor: typography.color,
            .paragraphStyle: bodyStyle,
        ]

        if let subtitle {
            let style = NSMutableParagraphStyle()
            style.lineSpacing = typography.lineSpacing
            style.paragraphSpacing = betweenParagraphs + 8
            composed.append(NSAttributedString(
                string: "\n" + subtitle,
                attributes: [
                    .font: typography.caption,
                    .foregroundColor: typography.secondaryColor,
                    .paragraphStyle: style,
                ]
            ))
        }

        for block in blocks {
            // The separator goes in front of each block rather than behind it: a
            // trailing newline would leave an empty final element, which lays out as a
            // blank line and can push a page break past the end of the text.
            composed.append(NSAttributedString(string: "\n", attributes: bodyAttributes))
            let start = composed.length
            composed.append(Self.compose(
                block, typography: typography, layout: layout,
                bodyAttributes: bodyAttributes, betweenParagraphs: betweenParagraphs,
                alignment: alignment
            ))
            ranges.append(NSRange(location: start, length: composed.length - start))
        }

        attributed = composed
        paragraphRanges = ranges
        characters = composed.string as NSString

        var found: [Link] = []
        composed.enumerateAttribute(
            .link, in: NSRange(location: 0, length: composed.length)
        ) { value, range, _ in
            if let url = value as? URL { found.append(Link(range: range, url: url)) }
        }
        links = found

        var pictures: [ArticlePicture] = []
        composed.enumerateAttribute(
            .attachment, in: NSRange(location: 0, length: composed.length)
        ) { value, _, _ in
            if let picture = value as? ArticlePicture { pictures.append(picture) }
        }
        ArticlePicture.link(pictures)
    }

    /// One block as attributed text.
    ///
    /// Everything here is styling one run of characters, with one exception: a picture is
    /// an attachment, which TextKit lays out as a very large glyph. That is what keeps an
    /// illustrated article inside the same laid-out column as a novel — one string, one
    /// layout manager, one set of paragraph ranges — instead of needing a stack of views
    /// with heights to reconcile.
    private static func compose(
        _ block: ArticleBlock,
        typography: ReaderTypography,
        layout: ArticleLayout?,
        bodyAttributes: [NSAttributedString.Key: Any],
        betweenParagraphs: CGFloat,
        alignment: NSTextAlignment
    ) -> NSAttributedString {
        switch block.kind {
        case .paragraph:
            return runs(block.runs, typography: typography, attributes: bodyAttributes)

        case .heading:
            let style = NSMutableParagraphStyle()
            style.lineSpacing = typography.lineSpacing
            // More air above a heading than below it, which is what makes it read as
            // belonging to what follows rather than to what it interrupts. The space
            // above is the previous block's `paragraphSpacing`, so the heading takes
            // its own from `paragraphSpacingBefore`.
            style.paragraphSpacing = betweenParagraphs
            style.paragraphSpacingBefore = betweenParagraphs
            style.alignment = .natural
            return runs(
                block.runs, typography: typography,
                attributes: [
                    .font: typography.heading(level: block.level ?? 2),
                    .foregroundColor: typography.color,
                    .paragraphStyle: style,
                ]
            )

        case .quote:
            let style = NSMutableParagraphStyle()
            style.lineSpacing = typography.lineSpacing
            style.paragraphSpacing = betweenParagraphs
            // Indented on both sides rather than given a rule down the left: a rule is
            // drawing, and everything in this column is text the layout manager places.
            style.firstLineHeadIndent = typography.body.pointSize
            style.headIndent = typography.body.pointSize
            style.tailIndent = -typography.body.pointSize
            style.alignment = .natural
            return runs(
                block.runs, typography: typography,
                attributes: [
                    .font: typography.italicBody,
                    .foregroundColor: typography.secondaryColor,
                    .paragraphStyle: style,
                ]
            )

        case .code:
            let style = NSMutableParagraphStyle()
            style.lineSpacing = typography.lineSpacing * 0.5
            style.paragraphSpacing = betweenParagraphs
            style.firstLineHeadIndent = 8
            style.headIndent = 8
            style.tailIndent = -8
            // Wrapped by character, and it has to be: a listing has no visible right
            // edge to scroll to in a laid-out column, so a long line either wraps or
            // disappears off the measure. Wrapping by word would break identifiers at
            // dots and read as a different program.
            style.lineBreakMode = .byCharWrapping
            style.alignment = .natural
            return NSAttributedString(
                string: block.runs.map(\.text).joined(),
                attributes: [
                    .font: typography.mono,
                    .foregroundColor: typography.color,
                    .backgroundColor: typography.codeBackground,
                    .paragraphStyle: style,
                ]
            )

        case .listItem:
            let style = NSMutableParagraphStyle()
            style.lineSpacing = typography.lineSpacing
            style.paragraphSpacing = betweenParagraphs / 2
            let indent = typography.body.pointSize * CGFloat(max(1, block.level ?? 1))
            style.firstLineHeadIndent = indent
            // Hanging: the second line of an item lines up under its first word, not
            // under its bullet, which is the whole visual point of a list.
            style.headIndent = indent + typography.body.pointSize
            style.alignment = .natural
            let marked = NSMutableAttributedString(
                string: (block.marker ?? "•") + "\u{2002}",
                attributes: [
                    .font: typography.body,
                    .foregroundColor: typography.secondaryColor,
                    .paragraphStyle: style,
                ]
            )
            marked.append(runs(
                block.runs, typography: typography,
                attributes: [
                    .font: typography.body,
                    .foregroundColor: typography.color,
                    .paragraphStyle: style,
                ]
            ))
            return marked

        case .image:
            return image(block, typography: typography, layout: layout, spacing: betweenParagraphs)

        case .rule:
            let style = NSMutableParagraphStyle()
            style.lineSpacing = typography.lineSpacing
            style.paragraphSpacing = betweenParagraphs
            style.alignment = .center
            return NSAttributedString(
                string: "* * *",
                attributes: [
                    .font: typography.body,
                    .foregroundColor: typography.secondaryColor,
                    .paragraphStyle: style,
                ]
            )
        }
    }

    /// Inline runs as one styled string. Where links become tappable — the attribute is
    /// what the reader's tap looks up, so a run with an address is the whole mechanism.
    private static func runs(
        _ runs: [InlineRun],
        typography: ReaderTypography,
        attributes: [NSAttributedString.Key: Any]
    ) -> NSAttributedString {
        let composed = NSMutableAttributedString()
        let baseFont = attributes[.font] as? UIFont ?? typography.body
        for run in runs {
            var attributes = attributes
            if run.code {
                attributes[.font] = typography.mono
            } else if run.bold || run.italic {
                attributes[.font] = typography.emphasised(baseFont, bold: run.bold, italic: run.italic)
            }
            if let href = run.href, let url = URL(string: href) {
                attributes[.link] = url
                // Coloured and underlined here rather than left to the renderer: these
                // columns are drawn into a context, not put in a `UITextView`, so
                // nothing else in the stack would ever make a link look like one.
                attributes[.foregroundColor] = typography.linkColor
                attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue
            }
            composed.append(NSAttributedString(string: run.text, attributes: attributes))
        }
        return composed
    }

    /// A picture as an attachment sized to the measure it is being read at.
    ///
    /// Scaled down to fit and never up: an author's 40-pixel inline icon blown across the
    /// column is not what they published. The height cap is what keeps an illustration
    /// from being taller than the page in the paginated renderer, where an attachment that
    /// does not fit a page is one TextKit has nowhere to put.
    private static func image(
        _ block: ArticleBlock,
        typography: ReaderTypography,
        layout: ArticleLayout?,
        spacing: CGFloat
    ) -> NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = typography.lineSpacing
        style.paragraphSpacing = spacing
        style.paragraphSpacingBefore = spacing
        style.alignment = .center

        // Nothing to draw. The alt text stands in where there is one — it is the sentence
        // the author wrote for exactly this case — and an empty block keeps the numbering
        // that every anchor resolves through.
        func alt() -> NSAttributedString {
            NSAttributedString(
                string: block.image?.alt ?? "",
                attributes: [
                    .font: typography.caption,
                    .foregroundColor: typography.secondaryColor,
                    .paragraphStyle: style,
                ]
            )
        }

        guard let layout, let reference = block.image, let file = reference.file,
              let width = reference.width, let height = reference.height, width > 0, height > 0
        else { return alt() }

        let scale = min(
            layout.width / CGFloat(width),
            layout.maxImageHeight / CGFloat(height),
            1
        )
        let size = CGSize(
            width: (CGFloat(width) * scale).rounded(),
            height: (CGFloat(height) * scale).rounded()
        )
        guard let attachment = ArticlePicture(
            file: layout.directory.appendingPathComponent(file),
            size: size,
            scale: layout.displayScale
        ) else { return alt() }
        let composed = NSMutableAttributedString(attachment: attachment)
        composed.addAttributes([.paragraphStyle: style], range: NSRange(location: 0, length: composed.length))
        return composed
    }
}

/// One of an article's pictures, decoded at the size it is drawn at when it is drawn.
///
/// Laid out from `bounds` alone, so a loaded article holds no bitmaps: they live in a
/// cache with a ceiling, shared by every article in the window. Drawing one decodes its
/// neighbours in the background, which is what keeps the decode off the scrolling thread.
final class ArticlePicture: NSTextAttachment, @unchecked Sendable {
    static let cache: NSCache<NSObject, UIImage> = {
        let cache = NSCache<NSObject, UIImage>()
        cache.totalCostLimit = 64 << 20
        return cache
    }()
    private static let queue = DispatchQueue(label: "article.pictures", qos: .userInitiated)

    private let key = NSObject()
    private let file: URL
    private let scale: CGFloat
    private let decoding = NSLock()
    private weak var previous: ArticlePicture?
    private weak var next: ArticlePicture?

    init?(file: URL, size: CGSize, scale: CGFloat) {
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil),
              CGImageSourceCopyPropertiesAtIndex(source, 0, nil) != nil
        else { return nil }
        self.file = file
        self.scale = max(scale, 1)
        super.init(data: nil, ofType: nil)
        bounds = CGRect(origin: .zero, size: size)
    }

    deinit { Self.cache.removeObject(forKey: key) }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    static func link(_ pictures: [ArticlePicture]) {
        for (one, other) in zip(pictures, pictures.dropFirst()) {
            one.next = other
            other.previous = one
        }
        pictures.first?.warm()
        if pictures.count > 1 { pictures.last?.warm() }
    }

    override var image: UIImage? {
        get {
            next?.warm()
            previous?.warm()
            return decoded()
        }
        set {}
    }

    private func warm() {
        guard Self.cache.object(forKey: key) == nil else { return }
        Self.queue.async { [weak self] in _ = self?.decoded() }
    }

    private func decoded() -> UIImage? {
        if let image = Self.cache.object(forKey: key) { return image }
        return decoding.withLock {
            if let image = Self.cache.object(forKey: key) { return image }
            guard let image = decode() else { return nil }
            let cost = image.cgImage.map { $0.bytesPerRow * $0.height } ?? 0
            Self.cache.setObject(image, forKey: key, cost: cost)
            return image
        }
    }

    private func decode() -> UIImage? {
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(bounds.width, bounds.height) * scale,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        else { return nil }
        return UIImage(cgImage: image, scale: scale, orientation: .up)
    }
}

/// What an article's pictures have to fit inside, and where they are.
///
/// Passed in rather than read from the renderer, because the two renderers measure
/// differently — a scrolling column has one width and no height worth speaking of, a page
/// has both — and an image that ignored the second would be one the paginated reader
/// cannot place at all.
struct ArticleLayout: Equatable {
    /// The measure text is set at, which is as wide as a picture may be.
    var width: CGFloat
    /// The tallest a picture may be drawn. A page's usable height for the paginated
    /// renderer; a screenful for the scrolling one, where taller than that means the
    /// reader scrolls past a picture without ever seeing it whole.
    var maxImageHeight: CGFloat
    /// The article's own image directory.
    var directory: URL
    /// Pixels the screen draws per point, which is what a picture is decoded to.
    ///
    /// Carried here rather than read where it is used, because where it is used is a
    /// background queue: `ReaderScrollingText` composes the text off the main thread, and
    /// `UITraitCollection.current` there is not the screen's — it would silently decode
    /// every picture at 1x and make them soft on every device sold since 2014.
    var displayScale: CGFloat
}

// MARK: - Text coordinates

/// Converting between stored anchors and offsets into the composed chapter.
///
/// Lives on the text rather than on the paginator because none of it depends on
/// layout: the scrolling reader needs the same answers, and a copy of this arithmetic
/// on the other side of the app is how one highlight ends up covering two different
/// passages.
extension ChapterText {
    /// UTF-16 offset into the composed chapter for an anchor.
    ///
    /// Clamps rather than fails: a stored anchor can outlive the text it named when a
    /// chapter comes back from the site shorter than it was, and the end of the right
    /// chapter is closer to the truth than refusing to open it. Mirrors the scrolling
    /// reader's `landingAnchor`.
    func offset(for anchor: TextAnchor) -> Int {
        guard !paragraphRanges.isEmpty else { return 0 }
        let index = min(max(anchor.paragraph, 0), paragraphRanges.count - 1)
        let range = paragraphRanges[index]
        return range.location + min(max(anchor.characterOffset, 0), range.length)
    }

    /// The anchor for a position in the composed chapter.
    ///
    /// Never rounds *forward* to the next paragraph. Switching renderers loses the
    /// character offset — a scroll view can only put a whole paragraph at the top of
    /// the screen — so an anchor that erred forwards would let a mode switch skip
    /// text. Erring backwards re-shows a line the reader has already read, which they
    /// will forgive.
    func anchor(atOffset offset: Int) -> TextAnchor {
        // Before the first paragraph is the chapter heading, which belongs to the
        // start of the chapter rather than to a paragraph of its own.
        guard let index = paragraphRanges.lastIndex(where: { $0.location <= offset }) else {
            return .start
        }
        let range = paragraphRanges[index]
        return TextAnchor(
            paragraph: index,
            characterOffset: min(offset - range.location, range.length)
        )
    }

    /// The composed ranges one highlight covers, one per paragraph it touches.
    ///
    /// Per paragraph rather than a single run from start to end, so the separators
    /// between paragraphs are left unpainted: a band stretched across the gap between
    /// two paragraphs reads as a mark on the whitespace rather than on the words.
    func ranges(of highlight: TextHighlight) -> [NSRange] {
        guard !paragraphRanges.isEmpty else { return [] }
        let lower = max(highlight.startParagraph, 0)
        let upper = min(highlight.endParagraph, paragraphRanges.count - 1)
        guard lower <= upper else { return [] }
        return (lower...upper).compactMap { index in
            let paragraph = paragraphRanges[index]
            guard let inParagraph = highlight.range(
                inParagraph: index, length: paragraph.length
            ) else { return nil }
            return NSRange(
                location: paragraph.location + inParagraph.location, length: inParagraph.length
            )
        }
    }

    /// The composed range a sentence being read aloud covers.
    ///
    /// The voice and the page are composed from the same text — `ChineseText.rendered`
    /// preserves UTF-16 length, so a sentence picked out of a paragraph names the same
    /// characters here — which is what lets the band under the spoken words be stated as
    /// an anchor and a length rather than searched for on the page.
    ///
    /// Nil for the chapter heading: it is read out, but it sits before the first
    /// paragraph and no `TextAnchor` names it.
    func range(of sentence: SpokenSentence) -> NSRange? {
        guard !sentence.isTitle, sentence.range.length > 0,
              paragraphRanges.indices.contains(sentence.paragraph)
        else { return nil }
        let paragraph = paragraphRanges[sentence.paragraph]
        let start = paragraph.location + min(sentence.range.location, paragraph.length)
        let end = min(start + sentence.range.length, NSMaxRange(paragraph))
        guard end > start else { return nil }
        return NSRange(location: start, length: end - start)
    }

    /// The anchor pair and quoted text a composed range names.
    ///
    /// The quote keeps the separators the painting drops: a passage that runs from the
    /// end of one paragraph into the next reads as two lines in the marks list, which
    /// is what it looked like on the page.
    func selection(for range: NSRange) -> TextSelection? {
        guard range.length > 0, NSMaxRange(range) <= characters.length else { return nil }
        return TextSelection(
            start: anchor(atOffset: range.location),
            end: anchor(atOffset: NSMaxRange(range)),
            text: characters.substring(with: range)
        )
    }
}

// MARK: - Picking out a passage

/// What a press, a slide and a grip make of the text under them.
///
/// Two grains, one after the other. A press picks out the *word* under the finger and a
/// slide grows the selection a word at a time, because a finger covers what it is
/// pointing at: a word is the smallest thing a reader can aim at with the hand in the
/// way. The grips at the two ends then move a *character* at a time, under a loupe that
/// shows the glyphs the thumb is hiding — which is what makes character precision
/// something a reader can actually use, rather than a way to mark whatever the hand
/// happened to cover.
///
/// Both renderers ask the same questions here, so a passage picked out while scrolling
/// is exactly the characters it would have been on a page.
extension ChapterText {
    /// The word containing a position, or the single character there when it belongs to
    /// no word — a full stop, a bracket.
    ///
    /// Words are the system's own boundaries (`byWords`, which segments Chinese with a
    /// dictionary rather than one character at a time), found inside the paragraph only,
    /// so a word can never reach across the separator into the next one.
    ///
    /// A position in the chapter heading picks out the whole heading.
    ///
    /// Nil for blank space — an indent, or a paragraph that is nothing but spacing.
    func word(at offset: Int) -> NSRange? {
        guard let first = paragraphRanges.first else { return nil }
        if offset < first.location {
            let heading = headingRange
            return heading.length > 0 ? heading : nil
        }
        let paragraph = paragraphRanges[anchor(atOffset: offset).paragraph]
        guard paragraph.length > 0 else { return nil }
        // The last position in a paragraph is the caret after its last character, which
        // is that character's word; so is a position in the separator after it.
        let at = min(offset, NSMaxRange(paragraph) - 1)
        var found: NSRange?
        characters.enumerateSubstrings(
            in: paragraph, options: [.byWords, .substringNotRequired]
        ) { _, range, _, stop in
            if NSLocationInRange(at, range) {
                found = range
                stop.pointee = true
            } else if range.location > at {
                stop.pointee = true
            }
        }
        // Checked for blank whichever way it was found: `byWords` counts an ideographic
        // space as a word of its own, and that is the indent Chinese prose opens with.
        let range = found ?? characters.rangeOfComposedCharacterSequence(at: at)
        let blank = characters.substring(with: range)
            .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return blank ? nil : range
    }

    /// A press and a slide: from the word the press began in to the word under the
    /// finger, whichever way the finger went.
    ///
    func wordSelection(from: Int, to: Int) -> NSRange? {
        guard !paragraphRanges.isEmpty else { return nil }
        let lower = max(min(from, to), 0)
        let upper = max(from, to)
        let head = word(at: lower)?.location ?? lower
        let tail = word(at: upper).map(NSMaxRange) ?? upper
        guard tail > head else { return nil }
        return NSRange(location: head, length: tail - head)
    }

    /// A grip being dragged: exactly the characters between the end held still and the
    /// caret the finger has put down, in either order.
    ///
    /// Nil when there is nothing between them worth marking — the two ends meeting, or
    /// a span of nothing but the space between two paragraphs. The caller keeps the
    /// selection it had, so a grip dragged onto the other one leaves the last real
    /// passage on screen rather than a selection of nothing.
    func caretSelection(fixed: Int, moving: Int) -> NSRange? {
        guard let last = paragraphRanges.last else { return nil }
        let clamp = { min(max($0, 0), NSMaxRange(last)) }
        let a = clamp(fixed)
        let b = clamp(moving)
        guard a != b else { return nil }
        let range = NSRange(location: min(a, b), length: abs(a - b))
        let blank = characters.substring(with: range)
            .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return blank ? nil : range
    }

    /// The title, and an article's date line under it: everything before the separator
    /// in front of the first paragraph.
    var headingRange: NSRange {
        let end = paragraphRanges.first.map { $0.location - 1 } ?? characters.length
        return NSRange(location: 0, length: max(0, end))
    }

    /// The part of a selection a `TextAnchor` can name, which is what a highlight stores.
    /// Nil for a selection that lies wholly in the heading.
    func storableRange(_ range: NSRange) -> NSRange? {
        guard let first = paragraphRanges.first else { return nil }
        let start = max(range.location, first.location)
        let end = NSMaxRange(range)
        guard end > start else { return nil }
        let clipped = NSRange(location: start, length: end - start)
        let blank = characters.substring(with: clipped)
            .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return blank ? nil : clipped
    }

    /// Exactly the characters in a composed range — what copying a selection takes.
    func string(in range: NSRange) -> String? {
        guard range.length > 0, NSMaxRange(range) <= characters.length else { return nil }
        return characters.substring(with: range)
    }

    /// Exactly the characters a stored mark covers, separators included — what copying
    /// it puts on the pasteboard.
    ///
    /// From the text on screen rather than the excerpt the mark was stored with: the
    /// excerpt is capped for the list, and the characters are the ones the reader sees
    /// now, in the script they are reading in.
    func text(of highlight: TextHighlight) -> String? {
        let start = offset(for: highlight.start)
        let end = offset(for: highlight.end)
        guard end > start else { return nil }
        return characters.substring(with: NSRange(location: start, length: end - start))
    }
}

/// Breaks one chapter into pages with TextKit 2, and converts between pages and
/// stored `TextAnchor`s.
///
/// Layout runs in a single column of unbounded height and pages are windows onto
/// it. The alternative — a chain of fixed-height containers — would need the whole
/// chapter laid out before the first page could be drawn, and a 190-paragraph
/// chapter is common enough in the wild that this shows up as a stall on opening.
/// Windows onto one column can be found one at a time, which is what makes
/// `paginate(through:)` cheap.
///
/// Main-thread only. Deliberately not `@MainActor`: `NSTextLayoutManager` is not
/// thread-safe, but the annotation would buy nothing here and the unit suite drives
/// this type directly.
final class ChapterPaginator {
    /// A vertical window onto the laid-out column.
    struct Page: Equatable {
        /// UTF-16 range of the text on this page, in the composed chapter string.
        var range: NSRange
        /// Where the window starts in the column, used to position drawing.
        var top: CGFloat
        var height: CGFloat
    }

    let text: ChapterText
    let pageSize: CGSize
    private(set) var pages: [Page] = []
    /// False while the tail of the chapter has not been measured yet. What it answers for
    /// the reader is whether turning past the last known page is the end of the chapter
    /// or merely the end of what has been laid out so far.
    private(set) var isComplete = false

    private let contentStorage = NSTextContentStorage()
    private let layoutManager = NSTextLayoutManager()

    /// One line of laid-out text: where it starts in the string, and where it sits
    /// in the column. Pages are a greedy grouping of these.
    private struct Line {
        let start: Int
        let top: CGFloat
        let bottom: CGFloat
    }

    private var lines: [Line] = []
    private var resume: NSTextLocation?
    private var scannedAll = false
    /// How far ahead one scan measures, in pages. Small enough that opening a
    /// chapter costs a handful of lines of layout, large enough that a page turn
    /// almost never has to measure anything.
    private let chunkPages = 4

    init(text: ChapterText, pageSize: CGSize) {
        self.text = text
        self.pageSize = pageSize
        contentStorage.addTextLayoutManager(layoutManager)
        let container = NSTextContainer(
            size: CGSize(width: pageSize.width, height: .greatestFiniteMagnitude)
        )
        // The reader owns its own margins; the container's default padding would
        // narrow the text by 5pt on each side for no reason anyone chose.
        container.lineFragmentPadding = 0
        layoutManager.textContainer = container
        contentStorage.attributedString = text.attributed
        resume = contentStorage.documentRange.location
        if pageSize.width <= 0 || pageSize.height <= 0 {
            // Nothing can be measured in a zero-sized area, and pretending
            // otherwise would cache page breaks the first real layout must undo.
            scannedAll = true
            isComplete = true
        }
    }

    // MARK: - Measuring

    /// Measures far enough to know page `index`, or to reach the end of the chapter.
    func paginate(through index: Int) {
        while !isComplete && pages.count <= index { paginateNextChunk() }
    }

    /// Measures the whole chapter. The one caller that cannot avoid paying for it is a
    /// backwards chapter turn, which has to land on the last page.
    func paginateAll() {
        while !isComplete { paginateNextChunk() }
    }

    /// Measures the next few pages' worth of lines and re-derives the page breaks.
    ///
    /// A chunk at a time rather than the chapter at once: the page in front of the
    /// reader has to be on screen in the first frame, and laying out the remaining
    /// eighty pages of a long chapter is not worth a dropped one when nothing on screen
    /// is waiting for them.
    func paginateNextChunk() {
        guard !scannedAll, let from = resume else {
            scannedAll = true
            rebuildPages()
            return
        }
        let target = (lines.last?.bottom ?? 0) + CGFloat(chunkPages) * pageSize.height
        let documentEnd = offset(of: contentStorage.documentRange.endLocation)
        let lineCountBefore = lines.count
        var reachedEnd = true
        _ = layoutManager.enumerateTextLayoutFragments(
            from: from, options: [.ensuresLayout]
        ) { fragment in
            append(fragment)
            resume = fragment.rangeInElement.endLocation
            guard (lines.last?.bottom ?? 0) >= target else { return true }
            reachedEnd = offset(of: fragment.rangeInElement.endLocation) >= documentEnd
            return false
        }
        // No new lines means the enumeration has nothing left to give; without this
        // the loops above would spin forever on text the layout manager declines to
        // measure.
        if reachedEnd || lines.count == lineCountBefore { scannedAll = true }
        rebuildPages()
    }

    /// Records one laid-out paragraph as its individual lines.
    ///
    /// Line granularity, not fragment granularity: a text layout fragment is a whole
    /// paragraph, and breaking pages only between paragraphs would leave a page with
    /// one line of text whenever the next paragraph is long.
    private func append(_ fragment: NSTextLayoutFragment) {
        let fragmentStart = offset(of: fragment.rangeInElement.location)
        let fragmentEnd = offset(of: fragment.rangeInElement.endLocation)
        let frame = fragment.layoutFragmentFrame
        for line in fragment.textLineFragments {
            // Clamped and required to advance: the offsets below are the only link
            // between layout and stored positions, and a line that claimed to start
            // outside its own paragraph would corrupt every anchor after it.
            let start = min(max(fragmentStart + line.characterRange.location, fragmentStart), fragmentEnd)
            guard let last = lines.last else {
                lines.append(Line(
                    start: start,
                    top: frame.minY + line.typographicBounds.minY,
                    bottom: frame.minY + line.typographicBounds.maxY
                ))
                continue
            }
            guard start > last.start else { continue }
            lines.append(Line(
                start: start,
                top: frame.minY + line.typographicBounds.minY,
                bottom: frame.minY + line.typographicBounds.maxY
            ))
        }
    }

    /// Greedily groups the measured lines into pages.
    ///
    /// Derived from scratch each time rather than appended to, so that a chunk
    /// measured later cannot produce different breaks from the ones a single pass
    /// over the whole chapter would have found. Progressive layout that paginates
    /// differently from complete layout would move the reader's place on its own.
    private func rebuildPages() {
        var built: [Page] = []
        var pageTop = lines.first?.top ?? 0
        var pageStart = 0
        for line in lines where line.bottom - pageTop > pageSize.height && line.start > pageStart {
            built.append(Page(
                range: NSRange(location: pageStart, length: line.start - pageStart),
                top: pageTop,
                height: pageSize.height
            ))
            pageTop = line.top
            pageStart = line.start
        }
        if scannedAll {
            // The tail is only a page once nothing more can arrive to fill it.
            let end = text.attributed.length
            if end > pageStart || built.isEmpty {
                built.append(Page(
                    range: NSRange(location: pageStart, length: max(0, end - pageStart)),
                    top: pageTop,
                    height: pageSize.height
                ))
            }
            isComplete = true
        }
        pages = built
    }

    // MARK: - Pages and anchors

    /// The page showing the text an anchor names, measuring as far as it takes.
    func pageIndex(for anchor: TextAnchor) -> Int {
        let target = text.offset(for: anchor)
        var index = 0
        while true {
            paginate(through: index)
            guard index < pages.count else { return max(0, pages.count - 1) }
            if NSMaxRange(pages[index].range) > target { return index }
            if isComplete && index == pages.count - 1 { return index }
            index += 1
        }
    }

    /// The anchor for a page: its first character.
    ///
    /// This is where paginated reading can be honest about `characterOffset` in a way
    /// the scrolling reader cannot. A scroll view only knows which paragraph came into
    /// view, so it stores offset 0; a page knows exactly which character it opens on.
    func anchor(at pageIndex: Int) -> TextAnchor {
        paginate(through: pageIndex)
        guard pages.indices.contains(pageIndex) else { return .start }
        return text.anchor(atOffset: pages[pageIndex].range.location)
    }

    // MARK: - Touching text

    /// The character under a point on a page, in the page's own coordinates — or, with
    /// `caret`, the character boundary nearest it; see `NSTextLineFragment.index(for:caret:)`.
    /// The counterpart of `ChapterColumn.offset(at:caret:)`, which answers the same
    /// question for the scrolling reader.
    ///
    /// Clamped into the page rather than allowed to run off it, so a finger dragged
    /// past the bottom edge selects to the end of what the reader can see instead of
    /// silently marking text on a page they have not turned to. A selection that carries
    /// on to the next page gets there by that page being turned to first — see
    /// `SelectionEdgeRule` — and then asking *it* for the offset, so the clamp never has
    /// to be relaxed for a passage to span a page break.
    func offset(at point: CGPoint, onPage index: Int, caret: Bool = false) -> Int? {
        guard pages.indices.contains(index) else { return nil }
        let page = pages[index]
        let inColumn = CGPoint(x: point.x, y: point.y + page.top)
        guard let fragment = layoutManager.textLayoutFragment(for: inColumn) else { return nil }
        let frame = fragment.layoutFragmentFrame
        let local = CGPoint(x: inColumn.x - frame.minX, y: inColumn.y - frame.minY)
        guard let line = fragment.textLineFragments.last(where: {
            $0.typographicBounds.minY <= local.y
        }) ?? fragment.textLineFragments.first else { return nil }
        let bounds = line.typographicBounds
        let inLine = CGPoint(x: local.x - bounds.minX, y: local.y - bounds.minY)
        // Both of these answer `NSNotFound` for a point or a location they cannot place,
        // and `NSNotFound` is `Int.max`: adding anything to it overflows and traps the
        // process. A finger dragged past the bottom of a page is such a point, which is
        // how the cross-page selection walk brought the app down. Neither sentinel is a
        // failure worth reporting to the reader — the answer they want is the nearest real
        // character — so an unplaceable point falls back to the start of the line it landed
        // in, and the clamp below turns that into a position on this page.
        let fragmentStart = offset(of: fragment.rangeInElement.location)
        guard fragmentStart != NSNotFound else { return page.range.location }
        let inLineIndex = line.index(for: inLine, caret: caret)
        // Everything below is an index into the *fragment* — the whole paragraph — not
        // into the line. `NSTextLineFragment` is created with the paragraph's string and
        // `characterRange` is this line's span inside it, so `characterIndex(for:)`
        // already counts the lines above. Adding `characterRange.location` on top of it
        // was this method's off-by-a-line: a press anywhere but on a paragraph's *first*
        // line resolved that many characters too far down, so the sentence a reader
        // pressed on was rarely the sentence they got. Invisible to the one-sample test
        // that used to guard this, because that sample landed on a first line.
        //
        // An unplaceable point takes the end of the line it is past and the start of the
        // one it is short of, rather than one fixed end: the finger is somewhere with no
        // character of its own, and the nearest real position is the one that keeps a drag
        // moving in the direction the hand is moving.
        let inParagraph: Int
        if inLineIndex != NSNotFound {
            inParagraph = inLineIndex
        } else if inLine.y < 0 || inLine.x < 0 {
            inParagraph = line.characterRange.location
        } else {
            inParagraph = NSMaxRange(line.characterRange)
        }
        let offset = fragmentStart + inParagraph
        return min(max(offset, page.range.location), NSMaxRange(page.range))
    }

    /// The link under a point on a page, or nil.
    ///
    /// Hit against the rects the link is *drawn* in, the same rule `highlight(at:)`
    /// answers by — and deliberately not through `offset(at:onPage:)`, which clamps an
    /// unplaceable point to the nearest real character. That clamp is right for a
    /// selection being dragged and wrong here: it would turn a tap in the margin beside a
    /// line into a tap on whatever that line ends with.
    ///
    /// - Parameter slack: how far outside the ink still counts, in points. A link is
    ///   often a couple of words in the middle of a sentence, which is a smaller target
    ///   than anything else in this app that can be tapped.
    func link(at point: CGPoint, onPage index: Int, slack: CGFloat = 4) -> URL? {
        guard pages.indices.contains(index), !text.links.isEmpty else { return nil }
        let page = pages[index]
        for link in text.links where NSIntersectionRange(link.range, page.range).length > 0 {
            let hit = rects(for: link.range, onPage: index).contains {
                $0.insetBy(dx: -slack, dy: -slack).contains(point)
            }
            if hit { return link.url }
        }
        return nil
    }

    /// Rects covering a character range on one page, in the page's own coordinates.
    ///
    /// One rect per line, so a passage that wraps is marked as the lines a reader sees
    /// rather than as one block over the whole column. Empty when the range is on
    /// another page: a highlight that straddles a page break is drawn as its visible
    /// part on each side, from the same stored anchors.
    func rects(for range: NSRange, onPage index: Int) -> [CGRect] {
        guard pages.indices.contains(index), range.length > 0 else { return [] }
        let page = pages[index]
        let visible = NSIntersectionRange(range, page.range)
        guard visible.length > 0,
              let start = location(at: visible.location),
              let end = location(at: NSMaxRange(visible)),
              let textRange = NSTextRange(location: start, end: end)
        else { return [] }
        layoutManager.ensureLayout(for: textRange)
        var rects: [CGRect] = []
        layoutManager.enumerateTextSegments(in: textRange, type: .highlight) { _, rect, _, _ in
            if !rect.isEmpty { rects.append(rect.offsetBy(dx: 0, dy: -page.top)) }
            return true
        }
        return rects
    }

    // MARK: - Drawing

    /// Draws one page into a context whose origin is the top-left of the text area.
    ///
    /// The renderer draws from the layout manager that measured the pages. A second
    /// layout would be a second set of page breaks, and the two would disagree about
    /// which line the page starts on.
    func draw(page index: Int, in context: CGContext, clippedTo rect: CGRect) {
        guard pages.indices.contains(index) else { return }
        let page = pages[index]
        guard let start = location(at: page.range.location) else { return }
        context.saveGState()
        // A paragraph that straddles a page break is drawn whole and cut by the clip:
        // TextKit lays a paragraph out as one fragment, and asking for half of one
        // would mean laying it out twice with different results.
        context.clip(to: rect)
        context.translateBy(x: 0, y: -page.top)
        let bottom = page.top + page.height
        _ = layoutManager.enumerateTextLayoutFragments(
            from: start, options: [.ensuresLayout]
        ) { fragment in
            fragment.draw(at: fragment.layoutFragmentFrame.origin, in: context)
            return fragment.layoutFragmentFrame.maxY < bottom
        }
        context.restoreGState()
    }

    // MARK: - Offsets

    private func location(at offset: Int) -> NSTextLocation? {
        contentStorage.location(contentStorage.documentRange.location, offsetBy: offset)
    }

    private func offset(of location: NSTextLocation) -> Int {
        contentStorage.offset(from: contentStorage.documentRange.location, to: location)
    }
}

extension NSTextLineFragment {
    /// The index a point on this line names, into the paragraph the line was built from:
    /// the character the point is over, or with `caret` the boundary nearest it.
    ///
    /// Two questions, because a press and a grip ask different things. A press is over a
    /// character and wants the word that character is in. A grip *is* a caret, and its aim
    /// starts on the boundary it was drawn at: read as "the character there", merely
    /// taking hold of an end grip would grow the passage by the character to its right.
    /// `characterIndex(for:)` answers only the first — measured, the right half of a glyph
    /// is still that glyph — so the second rounds to whichever of its edges is nearer.
    ///
    /// `NSNotFound` wherever `characterIndex(for:)` answers it.
    func index(for point: CGPoint, caret: Bool) -> Int {
        let index = characterIndex(for: point)
        let end = NSMaxRange(characterRange)
        guard caret, index != NSNotFound, index < end else { return index }
        let left = locationForCharacter(at: index).x
        // The line's own right edge past its last character, which is the same edge
        // `ChapterColumn.rects(for:)` draws a band to.
        let right = index + 1 < end
            ? locationForCharacter(at: index + 1).x
            : typographicBounds.width
        return point.x > (left + right) / 2 ? index + 1 : index
    }
}
