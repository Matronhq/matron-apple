import UIKit
import SwiftUI
import MatronDesignSystem

/// UIKit twin of `CodeBlock`: language label + copy button, then the code
/// unwrapped in a horizontally scrolling rounded box. Selectable (TextKit 2).
final class CodeBlockSegmentView: UIView, UITextViewDelegate {
    private let languageLabel = UILabel()
    /// The copy button is a clear hit area; the icon is its own view. The
    /// header is one caption line tall, which is shorter than the symbol and
    /// far smaller than a finger: a button sized to the header drew the icon
    /// clipped and was nearly impossible to tap.
    private let copyButton = UIButton(type: .custom)
    private let copyIcon = UIImageView()
    private var copyIconConfiguration: UIImage.SymbolConfiguration?
    private var showsCopied = false
    private var copiedResetTask: Task<Void, Never>?
    private let scrollView = UIScrollView()
    private let codeView = TimelineTextViewFactory.make()
    private var code = ""
    /// The (code, style) pair last applied to `codeView.attributedText` —
    /// while a message is streaming, `configure` runs every frame, and
    /// reassigning the SAME text each time clears any in-progress selection
    /// inside the code block. The style is part of the key: a Dynamic Type
    /// change re-measures with the SAME code but a different
    /// `TimelineTextStyle` (see `TextMessageCell.AppliedTable`) and must
    /// still re-render.
    private struct AppliedCode: Equatable {
        let code: String
        let style: TimelineTextStyle
    }
    private var appliedCode: AppliedCode?
    private var codeSize: CGSize = .zero
    private var headerHeight: CGFloat = 0
    /// The owning cell's row body, for the code view's own "Copy Message"
    /// edit-menu item — same treatment as `TextMessageCell`'s prose text
    /// view, reached through this closure rather than a second delegate
    /// protocol (smallest change: `CodeBlockSegmentView` already owns its
    /// `codeView` and is the natural place to answer its edit menu).
    var messageBodyForEditMenu: (() -> String?)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        codeView.delegate = self
        languageLabel.textColor = .secondaryLabel
        languageLabel.adjustsFontForContentSizeCategory = false
        copyIcon.contentMode = .center
        copyButton.accessibilityLabel = "Copy code"
        copyButton.addAction(UIAction { [weak self] _ in self?.copyCode() }, for: .primaryActionTriggered)
        for event in [UIControl.Event.touchDown, .touchDragEnter] {
            copyButton.addAction(UIAction { [weak self] _ in self?.copyIcon.alpha = 0.4 }, for: event)
        }
        for event in [UIControl.Event.touchUpInside, .touchUpOutside, .touchDragExit, .touchCancel] {
            copyButton.addAction(UIAction { [weak self] _ in self?.copyIcon.alpha = 1 }, for: event)
        }
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.alwaysBounceVertical = false
        scrollView.hideScrollEdgeEffects()
        scrollView.backgroundColor = .systemGray6
        scrollView.layer.cornerRadius = 6
        scrollView.clipsToBounds = true
        codeView.textContainer.widthTracksTextView = false
        codeView.textContainer.size = CGSize(width: CodeBlockMetrics.unboundedWidth, height: .greatestFiniteMagnitude)
        scrollView.addSubview(codeView)
        addSubview(languageLabel)
        addSubview(scrollView)
        addSubview(copyIcon)
        addSubview(copyButton)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func configure(language: String?, code: String, style: TimelineTextStyle, onOwnBubble: Bool = false) {
        // The header sits on the bubble, not on the code background.
        languageLabel.textColor = onOwnBubble ? .matronTextSecondaryOnOwnBubble : .secondaryLabel
        self.code = code
        languageLabel.font = style.codeHeaderFont
        languageLabel.text = (language?.isEmpty ?? true) ? "code" : language
        let iconConfiguration = UIImage.SymbolConfiguration(font: style.copyIconFont)
        if copyIconConfiguration != iconConfiguration {
            copyIconConfiguration = iconConfiguration
            updateCopyIcon()
        }
        let applied = AppliedCode(code: code, style: style)
        if appliedCode != applied {
            codeView.attributedText = CodeBlockMetrics.attributed(code, style: style)
            appliedCode = applied
        }
        codeSize = CodeBlockMetrics.codeSize(code, style: style)
        headerHeight = CodeBlockMetrics.headerHeight(style: style)
        setNeedsLayout()
    }

    func copyCode() {
        Pasteboard.copy(code)
        setShowsCopied(true)
        UIAccessibility.post(notification: .announcement, argument: "Copied")
        copiedResetTask?.cancel()
        copiedResetTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.copiedFeedbackNanoseconds)
            guard !Task.isCancelled else { return }
            self?.setShowsCopied(false)
        }
    }

    /// How long the tick stays after a copy.
    static let copiedFeedbackNanoseconds: UInt64 = 1_200_000_000
    /// The smallest side of the copy button's hit area.
    static let copyHitSide: CGFloat = 44

    private func setShowsCopied(_ copied: Bool) {
        guard showsCopied != copied else { return }
        showsCopied = copied
        updateCopyIcon()
    }

    private func updateCopyIcon() {
        copyIcon.image = UIImage(systemName: showsCopied ? "checkmark" : "doc.on.doc",
                                 withConfiguration: copyIconConfiguration)
        copyIcon.tintColor = showsCopied ? .systemGreen : nil
        setNeedsLayout()
    }

    /// `TextMessageCell.prepareForReuse`: dismiss any in-progress selection
    /// inside this code block before the cell is recycled for another row.
    /// For a code block whose text VoiceOver already reads elsewhere (the
    /// timeline's message text): only the copy button stays an element.
    func hidesCodeFromAccessibility() {
        codeView.isAccessibilityElement = false
        codeView.accessibilityElementsHidden = true
    }

    func clearSelectionForReuse() {
        copiedResetTask?.cancel()
        setShowsCopied(false)
        copyIcon.alpha = 1
        codeView.resignFirstResponder()
        codeView.selectedTextRange = nil
    }

    var codeScrollFrame: CGRect { scrollView.frame }
    var codeTextView: UITextView { codeView }
    var copyButtonForTesting: UIButton { copyButton }
    var copyIconForTesting: UIImageView { copyIcon }

    /// Selection's edit menu gains a whole-message copy of the markdown
    /// source, same as the prose text view's own menu.
    func textView(_ textView: UITextView, editMenuForTextIn range: NSRange,
                  suggestedActions: [UIMenuElement]) -> UIMenu? {
        guard let body = messageBodyForEditMenu?() else { return nil }
        let copyMessage = UIAction(title: "Copy Message", image: UIImage(systemName: "doc.on.doc")) { _ in
            Pasteboard.copy(body)
        }
        // Reply quotes the selected code, as the prose text view's menu does.
        var reply: [UIMenuElement] = []
        if let quoteSelection = quoteSelection?(), range.length > 0,
           NSMaxRange(range) <= (textView.text as NSString).length {
            let passage = (textView.text as NSString).substring(with: range)
            reply = [UIAction(title: "Reply", image: UIImage(systemName: "arrowshape.turn.up.left")) { _ in
                quoteSelection(passage)
                textView.selectedRange = NSRange(location: 0, length: 0)
            }]
        }
        return UIMenu(children: reply + suggestedActions + [copyMessage])
    }

    /// Reply with a quote of the selected code: asked when the menu opens,
    /// and `nil` (or answering `nil`) offers no Reply — a message not sent
    /// yet, or a chat with no message bar.
    var quoteSelection: (() -> ((String) -> Void)?)?

    override func layoutSubviews() {
        super.layoutSubviews()
        let pad = CodeBlockMetrics.codePadding
        // The icon at its own size, centred on the header line and flush
        // with the code box's trailing edge. It may stand a little proud of
        // the header band; nothing clips it.
        let iconSize = copyIcon.image?.size ?? .zero
        copyIcon.frame = CGRect(x: bounds.width - iconSize.width, y: (headerHeight - iconSize.height) / 2,
                                width: iconSize.width, height: iconSize.height)
        // A finger-sized hit area in the top trailing corner, kept inside
        // this view's bounds so every touch on it is delivered. It reaches
        // down over the corner of the code box.
        let side = Self.copyHitSide
        copyButton.frame = CGRect(x: bounds.width - min(side, bounds.width), y: 0,
                                  width: min(side, bounds.width), height: min(side, bounds.height))
        languageLabel.frame = CGRect(x: 0, y: 0, width: max(0, bounds.width - iconSize.width - 8), height: headerHeight)
        let top = headerHeight + CodeBlockMetrics.headerSpacing
        scrollView.frame = CGRect(x: 0, y: top, width: bounds.width, height: codeSize.height + 2 * pad)
        codeView.frame = CGRect(x: pad, y: pad, width: codeSize.width, height: codeSize.height)
        scrollView.contentSize = CGSize(width: codeSize.width + 2 * pad, height: scrollView.frame.height)
    }
}

/// A markdown table as a SwiftUI grid (iOS has no `NSTextTable`) — the Mac
/// table chrome: hairline borders, 4pt cell padding, a 5% label tint on the
/// header row, 8pt bottom margin. Cell text keeps its inline fonts, colours
/// and links; links route through `TimelineLinkRouter`.
struct MarkdownTableGrid: View {
    let table: MarkdownTable
    let router: TimelineLinkRouter

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
            ForEach(table.rows.indices, id: \.self) { row in
                GridRow {
                    ForEach(0..<table.columnCount, id: \.self) { column in
                        Text(Self.attributed(cell(row, column)))
                            .padding(4)
                            .frame(maxWidth: .infinity, alignment: alignment(column))
                            .background(row == 0 ? Color.primary.opacity(0.05) : Color.clear)
                            .border(Color(uiColor: .separator), width: 0.5)
                    }
                }
            }
        }
        .padding(.bottom, 8)
        .environment(\.openURL, OpenURLAction { url in
            // SwiftUI calls openURL handlers on the main thread.
            MainActor.assumeIsolated { router.route(url) }
            return .handled
        })
    }

    private func cell(_ row: Int, _ column: Int) -> NSAttributedString {
        column < table.rows[row].count ? table.rows[row][column] : NSAttributedString()
    }

    private func alignment(_ column: Int) -> Alignment {
        guard column < table.alignments.count else { return .leading }
        switch table.alignments[column] {
        case .left: return .leading
        case .center: return .center
        case .right: return .trailing
        }
    }

    /// UIKit-attributed cell text → SwiftUI-attributed text (font, colour,
    /// link + underline, strikethrough).
    static func attributed(_ source: NSAttributedString) -> AttributedString {
        var result = AttributedString()
        let text = source.string as NSString
        source.enumerateAttributes(in: NSRange(location: 0, length: source.length)) { attributes, range, _ in
            var run = AttributedString(text.substring(with: range))
            if let font = attributes[.font] as? UIFont { run.font = Font(font as CTFont) }
            if let color = attributes[.foregroundColor] as? UIColor { run.foregroundColor = Color(uiColor: color) }
            if let link = attributes[.link] as? URL {
                run.link = link
                run.underlineStyle = Text.LineStyle.single
            }
            if attributes[.strikethroughStyle] != nil { run.strikethroughStyle = Text.LineStyle.single }
            result.append(run)
        }
        return result
    }
}

/// UIKit twin of `SenderAvatar`: initials on the sender's box tint.
final class SenderAvatarView: UILabel {
    func configure(name: String) {
        text = SenderAvatar.initials(for: name)
        font = .systemFont(ofSize: 11, weight: .semibold)
        textAlignment = .center
        textColor = UIColor(BoxChip.contrastingForeground(for: name))
        backgroundColor = UIColor(BoxChip.tint(for: name))
        layer.cornerRadius = TextBubbleGeometry.avatarDiameter / 2
        layer.masksToBounds = true
        // The sender is already the text view's accessibility label.
        isAccessibilityElement = false
    }
}

/// UIKit twin of `SendStateIndicator`, right-aligned under an own bubble.
final class SendStateView: UIButton {
    private var onRetry: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentHorizontalAlignment = .trailing
        addAction(UIAction { [weak self] _ in self?.onRetry?() }, for: .primaryActionTriggered)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func configure(state: SendStateGlyph, font: UIFont, onDiscard: (() -> Void)? = nil,
                   onRetry: @escaping () -> Void) {
        self.onRetry = onRetry
        menu = nil
        showsMenuAsPrimaryAction = false
        let symbol: String, title: String, color: UIColor, tappable: Bool, label: String
        switch state {
        case .sent:
            isHidden = true
            return
        case .sending:
            (symbol, title, color, tappable, label) = ("clock", "Sending…", .secondaryLabel, false, "Sending")
        case .queued:
            (symbol, title, color, tappable, label) = ("clock.arrow.circlepath", "Waiting to send — will retry when online",
                                                      .secondaryLabel, true,
                                                      "Queued. Will send when online. Tap to try now.")
        case .failed(let reason):
            if let onDiscard {
                (symbol, title, color, tappable, label) = ("exclamationmark.circle", "Failed — tap for options", .systemRed,
                                                          true, "Send failed: \(reason). Tap for options.")
                // One button, so a tap opens the two choices.
                menu = UIMenu(children: [
                    UIAction(title: "Try Again", image: UIImage(systemName: "arrow.clockwise")) { _ in onRetry() },
                    // Delivery isn't ruled out here, so this only promises to clear this device's copy.
                    UIAction(title: "Remove", subtitle: "From this device only", image: UIImage(systemName: "trash"),
                             attributes: .destructive) { _ in onDiscard() },
                ])
                showsMenuAsPrimaryAction = true
            } else {
                (symbol, title, color, tappable, label) = ("exclamationmark.circle", "Failed — tap to retry", .systemRed,
                                                          true, "Send failed: \(reason). Tap to retry.")
            }
        }
        isHidden = false
        var configuration = UIButton.Configuration.plain()
        configuration.contentInsets = .zero
        configuration.imagePadding = 4
        configuration.image = UIImage(systemName: symbol)
        configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(font: font)
        configuration.title = title
        configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var outgoing = incoming
            outgoing.font = font
            return outgoing
        }
        configuration.baseForegroundColor = color
        self.configuration = configuration
        isUserInteractionEnabled = tappable
        accessibilityLabel = label
    }
}
