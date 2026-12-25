#if os(macOS)
import XCTest
import AppKit
@testable import MatronDesignSystem

/// Unit tests for the Mac-only markdown → `NSAttributedString` converter. Assert
/// on attributes at specific character indexes (located via `range(of:)`) so a
/// regression in the intent → attribute mapping is caught without a pixel diff.
final class MarkdownAttributedTests: XCTestCase {

    // MARK: - Helpers

    private func convert(_ source: String) -> NSAttributedString {
        MarkdownAttributed.attributedString(for: source)
    }

    /// Attributes at the first character of `substring` in `attributed`.
    private func attributes(
        of attributed: NSAttributedString,
        atFirst substring: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> [NSAttributedString.Key: Any] {
        let range = (attributed.string as NSString).range(of: substring)
        guard range.location != NSNotFound else {
            XCTFail("substring \(substring.debugDescription) not found in \(attributed.string.debugDescription)", file: file, line: line)
            return [:]
        }
        return attributed.attributes(at: range.location, effectiveRange: nil)
    }

    private func font(
        _ attrs: [NSAttributedString.Key: Any],
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> NSFont {
        guard let font = attrs[.font] as? NSFont else {
            XCTFail("no font attribute", file: file, line: line)
            return .systemFont(ofSize: 12)
        }
        return font
    }

    // MARK: - Paragraphs

    /// The bridge mirrors a voice note as "[Voice note transcription]: …",
    /// which CommonMark reads as a link reference definition and drops.
    func test_referenceDefinitionShapedBody_rendersAsText() {
        let rendered = MarkdownAttributed.attributedString(for: "[Voice note transcription]: Hello.").string
        XCTAssertTrue(rendered.contains("Hello."), "body was swallowed: \(rendered.debugDescription)")
        XCTAssertTrue(rendered.contains("[Voice note transcription]:"))
    }

    func test_twoParagraphs_singleStringWithParagraphSpacing() {
        let attributed = convert("First paragraph.\n\nSecond paragraph.")

        // Both paragraphs land in one attributed string.
        XCTAssertTrue(attributed.string.contains("First paragraph."))
        XCTAssertTrue(attributed.string.contains("Second paragraph."))

        // The first paragraph carries the block paragraph spacing.
        let attrs = attributes(of: attributed, atFirst: "First")
        let style = attrs[.paragraphStyle] as? NSParagraphStyle
        XCTAssertEqual(style?.paragraphSpacing, 8)
    }

    // MARK: - Inline intents

    func test_bold_setsBoldTrait() {
        let attributed = convert("This is **bold** text.")
        let font = font(attributes(of: attributed, atFirst: "bold"))
        XCTAssertTrue(font.fontDescriptor.symbolicTraits.contains(.bold))
    }

    func test_italic_setsItalicTrait() {
        let attributed = convert("This is *slanted* text.")
        let font = font(attributes(of: attributed, atFirst: "slanted"))
        XCTAssertTrue(font.fontDescriptor.symbolicTraits.contains(.italic))
    }

    func test_inlineCode_monospacedWithBackground() {
        let attributed = convert("Run `swift test` now.")
        let attrs = attributes(of: attributed, atFirst: "swift test")
        XCTAssertTrue(font(attrs).fontDescriptor.symbolicTraits.contains(.monoSpace))
        XCTAssertEqual(attrs[.backgroundColor] as? NSColor, NSColor.controlBackgroundColor)
    }

    func test_strikethrough_setsStrikeStyle() {
        let attributed = convert("This is ~~gone~~ now.")
        let attrs = attributes(of: attributed, atFirst: "gone")
        XCTAssertEqual(attrs[.strikethroughStyle] as? Int, NSUnderlineStyle.single.rawValue)
    }

    // MARK: - Lists

    func test_unorderedList_getsBulletPrefix() {
        let attributed = convert("- One\n- Two")
        XCTAssertTrue(attributed.string.contains("\u{2022} One"))
        XCTAssertTrue(attributed.string.contains("\u{2022} Two"))
    }

    /// A list inside a quote keeps its numbers and bullets, and takes the
    /// quote's indent and colour. The quote's own paragraphs stay quotes.
    func test_listInsideQuote_keepsItsMarkers() {
        let attributed = convert("> Here it is:\n>\n> 1. Tag on Thursday\n> 2. Run the release\n>\n> - a bullet\n>\n> Thanks")
        XCTAssertTrue(attributed.string.contains("1. Tag on Thursday"), attributed.string)
        XCTAssertTrue(attributed.string.contains("2. Run the release"), attributed.string)
        XCTAssertTrue(attributed.string.contains("\u{2022} a bullet"), attributed.string)
        let quoteStyle = attributes(of: attributed, atFirst: "Here it is")[.paragraphStyle] as? NSParagraphStyle
        let itemStyle = attributes(of: attributed, atFirst: "Tag on")[.paragraphStyle] as? NSParagraphStyle
        let plainItem = attributes(of: convert("1. Tag on Thursday"), atFirst: "Tag on")[.paragraphStyle] as? NSParagraphStyle
        XCTAssertEqual(quoteStyle?.headIndent, 12)
        XCTAssertEqual(itemStyle?.headIndent, (plainItem?.headIndent ?? 0) + 12)
        XCTAssertEqual(attributes(of: attributed, atFirst: "Tag on")[.foregroundColor] as? NSColor,
                       attributes(of: attributed, atFirst: "Here it is")[.foregroundColor] as? NSColor)
        XCTAssertEqual(attributes(of: attributed, atFirst: "1. Tag")[.foregroundColor] as? NSColor,
                       attributes(of: attributed, atFirst: "Here it is")[.foregroundColor] as? NSColor)
    }

    /// On the user's own bubble, a quote (and a list inside it) takes the
    /// own-bubble ink; everything else keeps its colour, and the two
    /// renders are memoised apart.
    func test_quoteOnOwnBubble_takesTheOwnBubbleInk() {
        let source = "> quoted\n>\n> - listed\n\nafter"
        let own = MarkdownAttributed.rendered(for: source, style: .chat.onOwnBubble(true), cache: true).attributed
        let other = MarkdownAttributed.rendered(for: source, style: .chat, cache: true).attributed
        XCTAssertEqual(attributes(of: own, atFirst: "quoted")[.foregroundColor] as? NSColor,
                       .matronTextSecondaryOnOwnBubble)
        XCTAssertEqual(attributes(of: own, atFirst: "listed")[.foregroundColor] as? NSColor,
                       .matronTextSecondaryOnOwnBubble)
        XCTAssertEqual(attributes(of: own, atFirst: "after")[.foregroundColor] as? NSColor, .labelColor)
        XCTAssertEqual(attributes(of: other, atFirst: "quoted")[.foregroundColor] as? NSColor, .matronTextSecondary)
        XCTAssertEqual(attributes(of: other, atFirst: "listed")[.foregroundColor] as? NSColor, .matronTextSecondary)
        XCTAssertEqual(own.string, other.string)
        XCTAssertEqual(MarkdownAttributed.Style.chat.onOwnBubble(false), .chat)
    }

    /// A quote inside a list item is still a quote.
    func test_quoteInsideListItem_staysAQuote() {
        let attributed = convert("1. First\n\n   > quoted")
        let style = attributes(of: attributed, atFirst: "quoted")[.paragraphStyle] as? NSParagraphStyle
        XCTAssertEqual(style?.headIndent, 12)
    }

    func test_orderedList_getsNumberPrefix() {
        let attributed = convert("1. First\n2. Second")
        XCTAssertTrue(attributed.string.contains("1. First"))
        XCTAssertTrue(attributed.string.contains("2. Second"))
    }

    // MARK: - Nested lists

    /// The message that rendered as "1. 1. 1. 1. 2. 2. 2.": bullets nested in numbered items took the parent's
    /// number, and the paragraph after the sub-list repeated it too.
    static let nestedListSource = """
    1. **Matron Missions view and Projects:** new mission #51 … Today it only plans:
       - an audit of the current Missions screens;
       - a Project object that groups missions;
       - conversations linked to several missions, with the history kept rather than only the current one.
    
       It will send design questions as tracker items with mockups, and won't write code until you approve the plan.
    2. **Bob design-review feedback:** … I've asked that session to carry on:
       - re-read the notes and the Draft 1 PDF;
       - tell you what's left;
    """

    func test_nestedBulletsInOrderedList_getBulletsIndentedUnderTheItem() {
        let attributed = convert(Self.nestedListSource)
        let lines = attributed.string.components(separatedBy: "\n")
        XCTAssertEqual(lines.map { String($0.prefix(2)) }, ["1.", "\u{2022} ", "\u{2022} ", "\u{2022} ", "It", "2.", "\u{2022} ", "\u{2022} "])

        let item = attributes(of: attributed, atFirst: "1. ")[.paragraphStyle] as? NSParagraphStyle
        XCTAssertEqual(item?.firstLineHeadIndent, 0)
        XCTAssertEqual(item?.headIndent, 18)
        let bullet = attributes(of: attributed, atFirst: "\u{2022} an audit")[.paragraphStyle] as? NSParagraphStyle
        XCTAssertEqual(bullet?.firstLineHeadIndent, 18, "bullet starts at the parent item's text column")
        XCTAssertEqual(bullet?.headIndent, 36)
        let continuation = attributes(of: attributed, atFirst: "It will send")[.paragraphStyle] as? NSParagraphStyle
        XCTAssertEqual(continuation?.firstLineHeadIndent, 18, "continuation aligns with the item's text, no marker")
        XCTAssertEqual(continuation?.headIndent, 18)
    }

    func test_orderedListNestedInBullets_numbersFromItsOwnList() {
        let attributed = convert("- outer\n  1. inner one\n  2. inner two")
        XCTAssertEqual(attributed.string, "\u{2022} outer\n1. inner one\n2. inner two")
    }

    // MARK: - Links

    func test_httpsLink_getsLinkAttribute() {
        let attributed = convert("See the [docs](https://example.com/help) here.")
        let attrs = attributes(of: attributed, atFirst: "docs")
        XCTAssertEqual(attrs[.link] as? URL, URL(string: "https://example.com/help"))
        XCTAssertEqual(attrs[.foregroundColor] as? NSColor, NSColor.controlAccentColor)
    }

    func test_matrixLink_suppressedButAccentColoured() {
        let attributed = convert("Jump to [room](matrix:r/foo:example.com) now.")
        let attrs = attributes(of: attributed, atFirst: "room")
        XCTAssertNil(attrs[.link], "matrix: links must not become clickable")
        XCTAssertEqual(attrs[.foregroundColor] as? NSColor, NSColor.controlAccentColor)
    }

    // MARK: - Headers

    func test_headerSizesStepUp() {
        let base = MarkdownAttributed.baseFontSize

        let h1 = font(attributes(of: convert("# Big"), atFirst: "Big"))
        XCTAssertEqual(h1.pointSize, base * 1.3, accuracy: 0.01)
        XCTAssertTrue(h1.fontDescriptor.symbolicTraits.contains(.bold))

        let h2 = font(attributes(of: convert("## Medium"), atFirst: "Medium"))
        XCTAssertEqual(h2.pointSize, base * 1.15, accuracy: 0.01)

        let h3 = font(attributes(of: convert("### Small"), atFirst: "Small"))
        XCTAssertEqual(h3.pointSize, base * 1.05, accuracy: 0.01)
    }

    /// A heading after a paragraph gets extra space above (on top of the
    /// previous paragraph's spacing) and a tighter gap below, so it visually
    /// closes the previous section and opens its own.
    func test_headerAfterParagraph_getsSpacingBefore() {
        let attributed = convert("Intro paragraph.\n\n## Section\n\nBody text.")
        let style = attributes(of: attributed, atFirst: "Section")[.paragraphStyle] as? NSParagraphStyle
        XCTAssertEqual(style?.paragraphSpacingBefore, 10)
        XCTAssertEqual(style?.paragraphSpacing, 6)
    }

    /// A message that STARTS with a heading must not carry the extra
    /// space-above — it would render as a dead band at the bubble top.
    func test_leadingHeader_suppressesSpacingBefore() {
        let attributed = convert("# Title\n\nBody text.")
        let style = attributes(of: attributed, atFirst: "Title")[.paragraphStyle] as? NSParagraphStyle
        XCTAssertEqual(style?.paragraphSpacingBefore, 0)
    }

    // MARK: - Code blocks

    /// The block's background is one box drawn by the text view
    /// (`MarkdownCodeBlockBoxTests`), not a per-glyph attribute.
    func test_codeBlock_monospacedWithoutGlyphBackground() {
        let attributed = convert("""
        Here:
        ```swift
        let x = 1
        ```
        """)
        let attrs = attributes(of: attributed, atFirst: "let x = 1")
        let font = font(attrs)
        XCTAssertTrue(font.fontDescriptor.symbolicTraits.contains(.monoSpace))
        XCTAssertEqual(font.pointSize, 12)
        XCTAssertNil(attrs[.backgroundColor])
    }

    // MARK: - Trailing newlines

    /// A fenced code block's run text keeps its trailing "\n" from the
    /// parser. Left in place at the END of a message it renders an empty
    /// monospaced line + paragraph spacing — ~25pt of dead space at the
    /// bottom of the bubble, and plan-style messages very often end with a
    /// code block. The converted string must never end with a newline,
    /// whatever the final block kind is.
    func test_output_neverEndsWithNewline() {
        let endings = [
            "para\n\n```swift\nlet x = 1\nlet y = 2\n```",
            "para\n\n```swift\nlet x = 1\n```\n",
            "para\n\n- alpha\n- beta",
            "para\n\n## Trailing heading",
            "Closing paragraph.",
            "Closing paragraph.\n\n\n",
        ]
        for source in endings {
            let attributed = convert(source)
            XCTAssertFalse(
                attributed.string.hasSuffix("\n"),
                "converted string must not end with a newline for source ending \(source.suffix(20).debugDescription)"
            )
        }
    }

    /// Mid-message, the same trailing "\n" doubled up with the block-boundary
    /// newline the builder appends — an empty code-styled line between a code
    /// block and the following paragraph. The boundary newline must be
    /// skipped when the previous block already ends with one.
    func test_codeBlockBeforeParagraph_singleNewlineBetween() {
        let attributed = convert("""
        Intro line.

        ```swift
        let x = 1
        ```

        Closing paragraph.
        """)
        XCTAssertTrue(
            attributed.string.contains("let x = 1\nClosing paragraph."),
            "exactly one newline between a code block and the next paragraph, got: \(attributed.string.debugDescription)"
        )
    }

    /// An intentional blank line INSIDE a fenced block is content, not block
    /// plumbing — only the block's final trailing newline is at issue.
    func test_codeBlock_keepsInteriorBlankLines() {
        let attributed = convert("""
        ```swift
        let a = 1

        let b = 2
        ```
        """)
        XCTAssertTrue(
            attributed.string.contains("let a = 1\n\nlet b = 2"),
            "interior blank line inside a code block must survive, got: \(attributed.string.debugDescription)"
        )
    }

    // MARK: - Cache

    func test_sameSource_returnsCachedInstance() {
        let source = "A cached body with `code` and **bold**."
        let first = convert(source)
        let second = convert(source)
        XCTAssertTrue(first === second, "same source should hit the NSCache")
    }

    // MARK: - Styles (tracker item thread)

    /// The chat timeline's metrics are the default — nothing about the
    /// existing renders moves when a style is introduced.
    func test_chatStyle_isTheDefault_andKeepsTheTimelineMetrics() {
        let attributed = convert("First.\n\nSecond.")
        let attrs = attributes(of: attributed, atFirst: "First")
        XCTAssertEqual(font(attrs).pointSize, MarkdownAttributed.Style.chat.baseFontSize, accuracy: 0.01)
        XCTAssertEqual(MarkdownAttributed.Style.chat.baseFontSize, 13 * 1.10, accuracy: 0.01)
        let style = attrs[.paragraphStyle] as? NSParagraphStyle
        XCTAssertEqual(style?.paragraphSpacing, 8)
        XCTAssertEqual(style?.lineSpacing, 0)
    }

    /// The item thread renders through the same converter at
    /// `ItemTypography`'s own numbers: ≈16.25pt body, 4pt leading, 14pt
    /// paragraph gap — the same face `Theme.matronItem` gave MarkdownUI.
    func test_itemStyle_rendersBodyAtTheItemScaleWithItemLeading() {
        let attributed = MarkdownAttributed.attributedString(for: "First.\n\nSecond.", style: .item)
        let attrs = attributes(of: attributed, atFirst: "First")
        XCTAssertEqual(font(attrs).pointSize, 13 * 1.25, accuracy: 0.01)
        let style = attrs[.paragraphStyle] as? NSParagraphStyle
        XCTAssertEqual(style?.paragraphSpacing, 14)
        XCTAssertEqual(style?.lineSpacing, 4)
    }

    /// Headings step up from the STYLE's base, not the chat constant — an
    /// item h1 is 1.3× the item body, not 1.3× the smaller chat body.
    func test_itemStyle_headingsScaleOffTheItemBase() {
        let attributed = MarkdownAttributed.attributedString(for: "# Title\n\nBody.", style: .item)
        let h1 = font(attributes(of: attributed, atFirst: "Title"))
        XCTAssertEqual(h1.pointSize, 13 * 1.25 * 1.3, accuracy: 0.01)
    }

    /// Inline code keeps its 0.92em step relative to the style's body, so
    /// code inside an item reads at item scale too.
    func test_itemStyle_inlineCodeScalesWithTheBody() {
        let attributed = MarkdownAttributed.attributedString(for: "run `npm ci` now", style: .item)
        let code = font(attributes(of: attributed, atFirst: "npm ci"))
        XCTAssertEqual(code.pointSize, 13 * 1.25 * 0.92, accuracy: 0.01)
    }

    /// Table cells build their own paragraph style (it carries the text
    /// block), so the item leading has to reach them separately — a table
    /// inside an item must not read at chat leading (Bugbot, PR #232).
    func test_itemStyle_tableCellsCarryTheItemLeading() {
        let source = "| Repo | PR |\n| :--- | ---: |\n| bridge | 215 |"
        let attributed = MarkdownAttributed.attributedString(for: source, style: .item)
        let cell = attributes(of: attributed, atFirst: "bridge")[.paragraphStyle] as? NSParagraphStyle
        XCTAssertEqual(cell?.textBlocks.count, 1, "not a table cell")
        XCTAssertEqual(cell?.lineSpacing, 4)
        let chatCell = attributes(of: MarkdownAttributed.attributedString(for: source), atFirst: "bridge")[.paragraphStyle] as? NSParagraphStyle
        XCTAssertEqual(chatCell?.lineSpacing, 0)
    }

    /// The memo is keyed on (source, style): the same body rendered for
    /// the chat and for an item must be two entries, and each style must
    /// still hit its own.
    func test_styles_doNotShareCacheEntries() {
        let source = "One body, two surfaces."
        let chat = MarkdownAttributed.rendered(for: source, style: .chat)
        let item = MarkdownAttributed.rendered(for: source, style: .item)
        XCTAssertFalse(chat === item, "chat and item renders of one source must not share a cache entry")
        XCTAssertTrue(MarkdownAttributed.rendered(for: source, style: .chat) === chat)
        XCTAssertTrue(MarkdownAttributed.rendered(for: source, style: .item) === item)
        XCTAssertNotEqual(chat.size(width: 600).height, 0)
        XCTAssertGreaterThan(item.size(width: 600).width, chat.size(width: 600).width,
                             "the larger face must lay out wider at the same width proposal")
    }

    // MARK: - Size measurement

    /// `Rendered.size(width:)` through the same conversion path the view uses.
    private func measure(_ source: String, width: CGFloat) -> CGSize {
        MarkdownAttributed.rendered(for: source).size(width: width)
    }

    func test_size_shortMessage_hugsContentWidth() {
        let size = measure("hi", width: 600)
        XCTAssertLessThan(size.width, 60, "a two-character message must not claim the pane width")
        XCTAssertGreaterThan(size.width, 0)
        XCTAssertGreaterThan(size.height, 0)
    }

    func test_size_longMessage_wrapsAtProposalWidth() {
        let paragraph = Array(repeating: "wrap me across many lines", count: 20).joined(separator: " ")
        let size = measure(paragraph, width: 300)
        XCTAssertLessThanOrEqual(size.width, 300)
        XCTAssertGreaterThan(size.width, 250, "a wrapping paragraph should use (nearly) the full proposal")
        let narrower = measure(paragraph, width: 200)
        XCTAssertGreaterThan(narrower.height, size.height, "less width must mean more height")
    }

    func test_size_isDeterministic_acrossRepeatedCalls() {
        // The memo must not change the answer: heights that move for a fixed
        // input are the timeline's historical failure mode (blank-chat saga).
        let source = "Some **body** with `code`\n\nand a second paragraph."
        XCTAssertEqual(measure(source, width: 420), measure(source, width: 420))
    }

    func test_size_cacheKeyedOnSource_notRenderedText() {
        // `**hi**` and `hi` render the same plain characters with different
        // fonts — a rendered-text cache key would let one reuse the other's
        // size (bugbot, PR #37). Bold must measure wider than regular.
        let bold = measure("**hi**", width: 600)
        let plain = measure("hi", width: 600)
        XCTAssertGreaterThan(bold.width, plain.width)
    }

    // MARK: - Tables

    private let tableSource = """
    | Repo | PR |
    | :--- | ---: |
    | bridge | **215** |
    | apple | 133 |
    """

    func test_tableCell_classifiedWithRowColumnHeader() {
        let attributed = convert(tableSource)
        let headAttrs = attributes(of: attributed, atFirst: "Repo")
        let headSemantics = headAttrs[MarkdownAttributed.semanticsKey] as? MarkdownRunSemantics
        guard case .tableCell(let row, let column, let isHeader, let columnCount, let alignments) = headSemantics?.block else {
            return XCTFail("header cell not classified as tableCell: \(String(describing: headSemantics?.block))")
        }
        XCTAssertEqual(row, 0)
        XCTAssertEqual(column, 0)
        XCTAssertTrue(isHeader)
        XCTAssertEqual(columnCount, 2)
        XCTAssertEqual(alignments, [.left, .right])

        let bodyAttrs = attributes(of: attributed, atFirst: "133")
        let bodySemantics = bodyAttrs[MarkdownAttributed.semanticsKey] as? MarkdownRunSemantics
        guard case .tableCell(let bRow, let bColumn, let bHeader, _, _) = bodySemantics?.block else {
            return XCTFail("body cell not classified as tableCell")
        }
        XCTAssertEqual(bRow, 2)
        XCTAssertEqual(bColumn, 1)
        XCTAssertFalse(bHeader)
    }

    private func tableBlock(
        _ attrs: [NSAttributedString.Key: Any],
        file: StaticString = #filePath, line: UInt = #line
    ) -> NSTextTableBlock? {
        let style = attrs[.paragraphStyle] as? NSParagraphStyle
        let block = style?.textBlocks.first as? NSTextTableBlock
        if block == nil { XCTFail("no NSTextTableBlock on run", file: file, line: line) }
        return block
    }

    func test_table_cellsCarryTableBlocks() {
        let attributed = convert(tableSource)

        guard let head = tableBlock(attributes(of: attributed, atFirst: "Repo")),
              let body = tableBlock(attributes(of: attributed, atFirst: "133")) else { return }

        XCTAssertEqual(head.table.numberOfColumns, 2)
        XCTAssertEqual(head.startingRow, 0)
        XCTAssertEqual(head.startingColumn, 0)
        XCTAssertEqual(body.startingRow, 2)
        XCTAssertEqual(body.startingColumn, 1)
        // Same NSTextTable instance spans the whole table.
        XCTAssertTrue(head.table === body.table)

        // Header row: bold + cell background. Body row: neither.
        let headFont = font(attributes(of: attributed, atFirst: "Repo"))
        XCTAssertTrue(headFont.fontDescriptor.symbolicTraits.contains(.bold))
        XCTAssertNotNil(head.backgroundColor)
        let bodyFont = font(attributes(of: attributed, atFirst: "apple"))
        XCTAssertFalse(bodyFont.fontDescriptor.symbolicTraits.contains(.bold))
        XCTAssertNil(body.backgroundColor)
    }

    func test_table_columnAlignmentMapsToParagraphAlignment() {
        let attributed = convert(tableSource) // columns are :--- and ---:
        let left = attributes(of: attributed, atFirst: "bridge")[.paragraphStyle] as? NSParagraphStyle
        let right = attributes(of: attributed, atFirst: "133")[.paragraphStyle] as? NSParagraphStyle
        XCTAssertEqual(left?.alignment, .left)
        XCTAssertEqual(right?.alignment, .right)
    }

    func test_table_lastRowCellsGetBottomMargin() {
        let attributed = convert(tableSource + "\n\nAfter.")
        guard let lastRow = tableBlock(attributes(of: attributed, atFirst: "apple")),
              let firstRow = tableBlock(attributes(of: attributed, atFirst: "bridge")) else { return }
        XCTAssertEqual(lastRow.width(for: .margin, edge: .maxY), 8)
        XCTAssertEqual(firstRow.width(for: .margin, edge: .maxY), 0)
    }

    func test_messageEndingInTable_keepsSingleTerminatorNewline() {
        let attributed = convert("Intro.\n\n" + tableSource)
        XCTAssertTrue(attributed.string.hasSuffix("133\n"),
                      "table cell terminator must survive the trailing trim: \(attributed.string.debugDescription)")
        XCTAssertFalse(attributed.string.hasSuffix("\n\n"))
        // The terminator itself is bound to the cell's table block.
        let terminatorAttrs = attributed.attributes(at: attributed.length - 1, effectiveRange: nil)
        XCTAssertNotNil((terminatorAttrs[.paragraphStyle] as? NSParagraphStyle)?.textBlocks.first)
    }

    func test_twoAdjacentTables_getSeparateTextTables() {
        let two = tableSource + "\n\n" + "| X |\n| --- |\n| y |"
        let attributed = convert(two)
        guard let first = tableBlock(attributes(of: attributed, atFirst: "bridge")),
              let second = tableBlock(attributes(of: attributed, atFirst: "y")) else { return }
        XCTAssertFalse(first.table === second.table)
        XCTAssertEqual(second.table.numberOfColumns, 1)
    }

    /// Every `NSTextTableBlock` in `attributed`, as (row, column), in
    /// document order — the order TextKit fills the table's cells in.
    private func cellCoordinates(_ attributed: NSAttributedString) -> [[Int]] {
        var coordinates: [[Int]] = []
        var last: NSTextTableBlock?
        attributed.enumerateAttribute(.paragraphStyle, in: NSRange(location: 0, length: attributed.length)) { value, _, _ in
            guard let block = (value as? NSParagraphStyle)?.textBlocks.first as? NSTextTableBlock,
                  block !== last else { return }
            last = block
            coordinates.append([block.startingRow, block.startingColumn])
        }
        return coordinates
    }

    /// The parser emits no run for an empty cell, so `| | 50pp |` used to
    /// start its header at "50pp" and TextKit drew every header label one
    /// column to the left of its values.
    func test_table_emptyLeadingHeaderCell_keepsItsCell() {
        let attributed = convert("""
        | | 50pp | 26pp |
        |---|---|---|
        | Now | £9.50 | £5 |
        """)
        XCTAssertEqual(cellCoordinates(attributed), [[0, 0], [0, 1], [0, 2], [1, 0], [1, 1], [1, 2]])
        guard let head = tableBlock(attributes(of: attributed, atFirst: "50pp")) else { return }
        XCTAssertEqual(head.startingColumn, 1)
        XCTAssertTrue(attributed.string.hasPrefix("\n50pp\n"), attributed.string.debugDescription)
    }

    func test_table_emptyMiddleCellsAndShortRowsArePadded() {
        let attributed = convert("""
        | A | B | C |
        |---|---|---|
        | 1 | | 3 |
        | x |

        After.
        """)
        XCTAssertEqual(cellCoordinates(attributed),
                       [[0, 0], [0, 1], [0, 2], [1, 0], [1, 1], [1, 2], [2, 0], [2, 1], [2, 2]])
        // The padded last row still carries the table's bottom margin.
        let lastCell = attributed.attributes(at: (attributed.string as NSString).range(of: "After.").location - 1,
                                             effectiveRange: nil)
        let block = (lastCell[.paragraphStyle] as? NSParagraphStyle)?.textBlocks.first as? NSTextTableBlock
        XCTAssertEqual(block?.startingRow, 2)
        XCTAssertEqual(block?.startingColumn, 2)
        XCTAssertEqual(block?.width(for: .margin, edge: .maxY), 8)
    }

    func test_table_emptyHeaderCell_headerRowStillTinted() {
        let attributed = convert("| | B |\n|---|---|\n| a | b |")
        let first = attributed.attributes(at: 0, effectiveRange: nil)
        guard let block = tableBlock(first) else { return }
        XCTAssertEqual(block.startingRow, 0)
        XCTAssertEqual(block.startingColumn, 0)
        XCTAssertNotNil(block.backgroundColor)
    }

    func test_messageEndingInShortRow_keepsPaddedTerminators() {
        let attributed = convert("| A | B |\n|---|---|\n| x |")
        XCTAssertEqual(cellCoordinates(attributed), [[0, 0], [0, 1], [1, 0], [1, 1]])
        XCTAssertTrue(attributed.string.hasSuffix("x\n\n"), attributed.string.debugDescription)
    }

    func test_inlineStylesInsideCells_keepAttributes() {
        let attributed = convert(tableSource)
        let bold = font(attributes(of: attributed, atFirst: "215"))
        XCTAssertTrue(bold.fontDescriptor.symbolicTraits.contains(.bold))
        // And still inside the table:
        XCTAssertNotNil(tableBlock(attributes(of: attributed, atFirst: "215")))
    }

    func test_size_tableSource_deterministicAndFillsWidth() {
        let a = MarkdownAttributed.rendered(for: tableSource).size(width: 400)
        let b = MarkdownAttributed.rendered(for: tableSource).size(width: 400)
        XCTAssertEqual(a, b)
        XCTAssertGreaterThan(a.height, 0)
        XCTAssertEqual(a.width, 400, accuracy: 1,
                       "a table sets a 100% content width, so it must fill the proposal " +
                       "instead of collapsing to the hugged width (CodeRabbit, PR #167)")
    }

    // MARK: - Rendered memo

    func test_rendered_memoisesPerSource_andMeasuresPerWidth() {
        let a = MarkdownAttributed.rendered(for: "**bold** body")
        let b = MarkdownAttributed.rendered(for: "**bold** body")
        XCTAssertTrue(a === b, "same source must return the same Rendered instance")
        XCTAssertFalse(a.containsTable)

        let t = MarkdownAttributed.rendered(for: "| a | b |\n|---|---|\n| 1 | 2 |")
        XCTAssertTrue(t.containsTable, "table detection memoised at build time")

        let s300 = a.size(width: 300)
        XCTAssertEqual(a.size(width: 300), s300, "per-width size memo is stable")
        XCTAssertGreaterThan(s300.height, 0)
    }
}
#endif
