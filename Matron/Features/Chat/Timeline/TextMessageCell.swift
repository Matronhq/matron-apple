import UIKit
import SwiftUI
import MatronDesignSystem

/// A text message row: bubble chrome, the message text in ONE TextKit 2
/// text view (`TextRowBody`) with a view under it for each code block and
/// hosted table, the time in UIKit, the sender avatar, the pill row
/// (hosted) and the own-message send state — all placed at the frames
/// `TextRowRenderer` measured, never self-sized.
final class TextMessageCell: UICollectionViewCell, UITextViewDelegate {
    private enum SegmentKind: Equatable { case text, code, table }

    private let bubble = UIView()
    private let timestampLabel = UILabel()
    private let avatarView = SenderAvatarView()
    private let sendStateView = SendStateView()
    /// The whole message's text, over the block views: one view, so a
    /// selection runs through every paragraph.
    private let bodyView = TimelineBodyTextView()
    /// One view per segment: `bodyView` for prose, the block's own view
    /// for code and tables.
    private var segmentViews: [UIView] = []
    private var segmentKinds: [SegmentKind] = []
    /// Segment views the current row doesn't use, by kind — hidden in the
    /// bubble, ready for the next shape (see `rebuildSegmentViews`).
    private var spareSegmentViews: [SegmentKind: [UIView]] = [:]
    /// The exact string instance `bodyView` shows — a reconfigure with the
    /// same (memoised) string skips the TextKit relayout.
    private var appliedBody: NSAttributedString?
    private struct AppliedTable: Equatable {
        let table: MarkdownTable
        let sizeCategory: UIContentSizeCategory
    }
    /// The table (and Dynamic Type size) each `.table` segment last
    /// configured — skips re-diffing `Grid` on every frame while a row
    /// above an unrelated streaming placeholder keeps reconfiguring.
    /// `MarkdownTable` is a plain `Equatable` value, not identity-based
    /// like `appliedTexts`. The size category is part of the key: a
    /// Dynamic Type change re-measures every row (`reconfigureItems`,
    /// never `prepareForReuse`) with the SAME table but a different
    /// `TimelineTextStyle` — keying on the table alone left the hosted
    /// `Grid` at the old size while the rest of the row moved to the new
    /// one.
    private var appliedTables: [AppliedTable?] = []
    /// Hosted through `UIHostingConfiguration`, not a bare
    /// `UIHostingController`: a placeholder content view created with
    /// `UIHostingConfiguration { EmptyView() }` and later reconfigured with
    /// a DIFFERENT root `Content` type (e.g. `AnyView`) traps — the
    /// placeholder below matches the type used at real-content time. A
    /// pills row spans the full row width along the row's bottom edge, so
    /// it is kept from the safe area like every hosted piece
    /// (`TimelineHosting`).
    private var pillsView: (UIView & UIContentView)?
    /// Whether `pillsView` currently holds real (non-empty) content — so a
    /// streaming row with no pills doesn't push a fresh `EmptyView`
    /// `.configuration` (a SwiftUI update) on every single frame.
    private var pillsHaveContent = false
    private(set) var render: TextRowRender?
    private var router = TimelineLinkRouter()

    override init(frame: CGRect) {
        super.init(frame: frame)
        bubble.layer.cornerRadius = TextBubbleGeometry.cornerRadius
        bubble.layer.shadowColor = UIColor.matronBubbleShadow.cgColor
        bubble.layer.shadowOpacity = 1
        bubble.layer.shadowRadius = 1
        bubble.layer.shadowOffset = CGSize(width: 0, height: 1)
        timestampLabel.textColor = .matronTextSecondary
        timestampLabel.lineBreakMode = .byClipping
        timestampLabel.isAccessibilityElement = false
        bubble.addSubview(timestampLabel)
        TimelineTextViewFactory.configure(bodyView)
        bodyView.delegate = self
        bubble.addSubview(bodyView)
        contentView.addSubview(avatarView)
        contentView.addSubview(bubble)
        contentView.addSubview(sendStateView)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Secondary runs (block quotes) take the own-bubble ink: the plain
    /// secondary label is under 4.5:1 on the own bubble in dark.
    static func inkedForOwnBubble(_ text: NSAttributedString) -> NSAttributedString {
        let secondary = UIColor.secondaryLabel
        var ranges: [NSRange] = []
        text.enumerateAttribute(.foregroundColor, in: NSRange(location: 0, length: text.length)) { value, range, _ in
            if (value as? UIColor) == secondary { ranges.append(range) }
        }
        guard !ranges.isEmpty else { return text }
        let inked = NSMutableAttributedString(attributedString: text)
        for range in ranges {
            inked.addAttribute(.foregroundColor, value: UIColor.matronTextSecondaryOnOwnBubble, range: range)
        }
        return inked
    }

    func configure(render: TextRowRender, factory: HostedRowFactory, onDiscard: ((String) -> Void)? = nil,
                   onRetry: @escaping (String) -> Void) {
        self.render = render
        router = factory.router
        quoteAction = factory.actions.quote
        let content = render.content
        bubble.backgroundColor = content.isOwn ? .matronBubbleMe : .matronBubbleBot
        timestampLabel.textColor = content.isOwn ? .matronTextSecondaryOnOwnBubble : .matronTextSecondary

        let kinds = render.segments.map(Self.kind)
        if kinds != segmentKinds { rebuildSegmentViews(kinds) }
        if appliedBody !== render.body.text {
            bodyView.attributedText = content.isOwn ? Self.inkedForOwnBubble(render.body.text) : render.body.text
            appliedBody = render.body.text
        }
        bodyView.body = render.body
        bodyView.accessibilityLabel = content.senderLabel
        for (index, segment) in render.segments.enumerated() {
            switch segment {
            case .text:
                continue
            case .code(let language, let code):
                (segmentViews[index] as? CodeBlockSegmentView)?.configure(language: language, code: code,
                                                                           style: render.style,
                                                                           onOwnBubble: content.isOwn)
            case .table(let table):
                let applied = AppliedTable(table: table, sizeCategory: render.style.sizeCategory)
                guard appliedTables[index] != applied else { continue }
                (segmentViews[index] as? (UIView & UIContentView))?.configuration =
                    TimelineHosting.configuration(
                        factory.piece(.table(table), sizeCategory: render.style.sizeCategory))
                appliedTables[index] = applied
            }
        }

        timestampLabel.font = render.style.timestampFont
        timestampLabel.text = render.timestampText
        // `.opacity(0.7)` on the whole rendered body while sending.
        let alpha: CGFloat = content.sendState == .sending ? 0.7 : 1
        bubble.alpha = alpha
        if let sender = content.avatarSender, !content.isOwn { avatarView.configure(name: sender) }
        sendStateView.configure(state: SendStateGlyph.from(content.sendState), font: render.style.timestampFont,
                                onDiscard: onDiscard.map { discard in { discard(content.itemID) } }) {
            onRetry(content.itemID)
        }

        if content.pills.isEmpty {
            if pillsHaveContent {
                pillsView?.configuration = TimelineHosting.placeholder
                pillsHaveContent = false
            }
            pillsView?.isHidden = true
        } else {
            let configuration = TimelineHosting.configuration(
                factory.piece(.pills(content), sizeCategory: render.style.sizeCategory))
            if let pillsView {
                pillsView.configuration = configuration
            } else {
                let view = TimelineHosting.makeContentView(configuration)
                contentView.addSubview(view)
                pillsView = view
            }
            pillsHaveContent = true
            pillsView?.isHidden = false
            pillsView?.alpha = alpha
        }
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let layout = render?.layout else { return }
        bubble.frame = layout.bubbleFrame
        bubble.layer.shadowPath = UIBezierPath(roundedRect: bubble.bounds,
                                               cornerRadius: TextBubbleGeometry.cornerRadius).cgPath
        for (view, frame) in zip(segmentViews, layout.segmentFrames) where view !== bodyView { view.frame = frame }
        let body = layout.segmentFrames.reduce(CGRect.null) { $0.union($1) }
        bodyView.frame = body.isNull ? .zero : body
        bodyView.blockFrames = zip(segmentViews, layout.segmentFrames).compactMap { view, frame in
            view === bodyView ? nil : frame.offsetBy(dx: -bodyView.frame.minX, dy: -bodyView.frame.minY)
        }
        timestampLabel.frame = layout.timestampFrame
        avatarView.isHidden = layout.avatarFrame == nil
        if let frame = layout.avatarFrame { avatarView.frame = frame }
        if let frame = layout.pillsFrame { pillsView?.frame = frame }
        if let frame = layout.sendStateFrame { sendStateView.frame = frame }
    }

    private static func kind(_ segment: MarkdownSegment) -> SegmentKind {
        switch segment {
        case .text: return .text
        case .code: return .code
        case .table: return .table
        }
    }

    /// Rebuilds the segment list for a new segment shape WITHOUT creating
    /// views it already has: a reused cell keeps its attached views of a
    /// matching kind, takes the rest from `spareSegmentViews`, and only then
    /// makes new ones. Views the new shape doesn't use stay in the bubble,
    /// hidden, as spares. Creating a TextKit 2 `UITextView` (plus its
    /// add/remove churn) was the top cost of a fast scroll in the Task 29
    /// perf-gate profile, because consecutive rows rarely share a shape.
    /// Prose has no view of its own: every text segment is `bodyView`.
    private func rebuildSegmentViews(_ kinds: [SegmentKind]) {
        var attached: [SegmentKind: [UIView]] = [:]
        for (view, kind) in zip(segmentViews, segmentKinds) where view !== bodyView {
            attached[kind, default: []].append(view)
        }
        segmentViews = kinds.map { kind -> UIView in
            if kind == .text { return bodyView }
            if var views = attached[kind], !views.isEmpty {
                let view = views.removeFirst()
                attached[kind] = views
                return view
            }
            if var spares = spareSegmentViews[kind], let view = spares.popLast() {
                spareSegmentViews[kind] = spares
                view.isHidden = false
                return view
            }
            let view = makeSegmentView(kind)
            // Under the text view: its selection highlight runs over the block.
            bubble.insertSubview(view, belowSubview: bodyView)
            return view
        }
        for (kind, views) in attached {
            for view in views {
                Self.resetForSpare(view)
                view.isHidden = true
                spareSegmentViews[kind, default: []].append(view)
            }
        }
        segmentKinds = kinds
        appliedTables = Array(repeating: nil, count: kinds.count)
    }

    private func makeSegmentView(_ kind: SegmentKind) -> UIView {
        switch kind {
        case .text:
            return bodyView
        case .code:
            let view = CodeBlockSegmentView()
            view.messageBodyForEditMenu = { [weak self] in self?.render?.content.body }
            view.quoteSelection = { [weak self] in
                guard let self, let quoteAction = self.quoteAction, let content = self.render?.content,
                      Int64(content.itemID) != nil else { return nil }
                return { passage in quoteAction(content, passage) }
            }
            // The body text view reads the code where it sits.
            view.hidesCodeFromAccessibility()
            return view
        case .table:
            let view = TimelineHosting.makeContentView(TimelineHosting.placeholder)
            // The body text view reads the table's rows where it sits.
            view.accessibilityElementsHidden = true
            return view
        }
    }

    /// A spare holds no selection and no hosted content (which would keep
    /// the previous row's factory, and through it the view model, alive).
    private static func resetForSpare(_ view: UIView) {
        if let codeView = view as? CodeBlockSegmentView {
            codeView.clearSelectionForReuse()
        } else if let hosted = view as? (UIView & UIContentView) {
            hosted.configuration = TimelineHosting.placeholder
        }
    }

    /// A recycled cell must not leak the previous row's identity: dismiss
    /// any in-progress text selection, drop the closures a stale `onRetry`
    /// / `router` would otherwise still capture, and empty every hosted
    /// piece's content (which itself holds the previous `HostedRowFactory`,
    /// and through it the `ChatViewModel`) rather than leaving it configured
    /// but hidden until the next `configure(render:factory:onRetry:)`.
    override func prepareForReuse() {
        super.prepareForReuse()
        removeJumpFlash()
        bodyView.resignFirstResponder()
        bodyView.selectedTextRange = nil
        for view in segmentViews {
            if let codeView = view as? CodeBlockSegmentView {
                // A code segment memoizes its `attributedText` by (code,
                // style) (see `CodeBlockSegmentView.configure`), so a reused
                // cell whose next row happens to show byte-identical code
                // would otherwise inherit this selection — reassigning the
                // same text used to clear it as a side effect, before that
                // memoization made the reassignment conditional.
                codeView.clearSelectionForReuse()
            }
        }
        render = nil
        router = TimelineLinkRouter()
        sendStateView.configure(state: .sent, font: .preferredFont(forTextStyle: .caption2), onRetry: {})
        let emptyConfiguration = TimelineHosting.placeholder
        for (view, kind) in zip(segmentViews, segmentKinds) where kind == .table {
            (view as? (UIView & UIContentView))?.configuration = emptyConfiguration
        }
        pillsView?.configuration = emptyConfiguration
        pillsHaveContent = false
        appliedBody = nil
        appliedTables = Array(repeating: nil, count: appliedTables.count)
    }

    // MARK: Links

    enum LinkDecision: Equatable {
        /// http(s) and mailto: UIKit's default action.
        case system
        /// Item / conversation links (in-app), swallowed links, and blocked
        /// schemes (the copy prompt).
        case inApp
    }

    static func linkDecision(for url: URL, router: TimelineLinkRouter = TimelineLinkRouter()) -> LinkDecision {
        router.isSystemLink(url) ? .system : .inApp
    }

    func textView(_ textView: UITextView, primaryActionFor textItem: UITextItem,
                  defaultAction: UIAction) -> UIAction? {
        guard case .link(let url) = textItem.content else { return defaultAction }
        switch Self.linkDecision(for: url, router: router) {
        case .system:
            return defaultAction
        case .inApp:
            let router = router
            return UIAction { _ in router.route(url) }
        }
    }

    func textView(_ textView: UITextView, menuConfigurationFor textItem: UITextItem,
                  defaultMenu: UIMenu) -> UITextItem.MenuConfiguration? {
        router.menuConfiguration(for: textItem, defaultMenu: defaultMenu)
    }

    // MARK: Menus

    /// Whether a press at `pointInCell` lands on message text — those
    /// presses belong to the text view (selection, links, its edit menu).
    /// Only the text itself counts: a press on the blank space between
    /// paragraphs or past the end of a short line opens the row's Copy
    /// menu, as one on the bubble's padding does (`bodyView` lets such
    /// presses through). A code segment's own text view counts too: its
    /// inner `codeTextView` is selectable the same way, and a long-press
    /// there must yield to that selection rather than compete with the
    /// row's context menu.
    func isTextHit(_ pointInCell: CGPoint) -> Bool {
        if bodyView.point(inside: bodyView.convert(pointInCell, from: self), with: nil) { return true }
        return segmentViews.contains { view in
            guard let code = view as? CodeBlockSegmentView, !code.isHidden else { return false }
            let textView = code.codeTextView
            return textView.convert(textView.bounds, to: self).contains(pointInCell)
        }
    }

    /// Selection's edit menu gains a whole-message copy of the markdown
    /// source — what the SwiftUI path's Copy menu put on the pasteboard.
    func textView(_ textView: UITextView, editMenuForTextIn range: NSRange,
                  suggestedActions: [UIMenuElement]) -> UIMenu? {
        guard let content = render?.content else { return nil }
        let body = content.body
        let copyMessage = UIAction(title: "Copy Message", image: UIImage(systemName: "doc.on.doc")) { _ in
            Pasteboard.copy(body)
        }
        // Reply quotes the selected passage, first in the menu.
        var reply: [UIMenuElement] = []
        if let quoteAction, range.length > 0, Int64(content.itemID) != nil {
            let passage = selectedText(in: range)
            reply = [UIAction(title: "Reply", image: UIImage(systemName: "arrowshape.turn.up.left")) { [weak self] _ in
                quoteAction(content, passage)
                self?.bodyView.selectedRange = NSRange(location: 0, length: 0)
            }]
        }
        return UIMenu(children: reply + suggestedActions + [copyMessage])
    }

    /// The selection as its text reads: what Copy puts on the pasteboard.
    private func selectedText(in range: NSRange) -> String {
        let body = bodyView.body
        if body.blocks.contains(where: { NSLocationInRange($0.location, range) }) { return body.copyText(in: range) }
        let string = body.text.string as NSString
        guard NSMaxRange(range) <= string.length else { return "" }
        return string.substring(with: range)
    }

    /// Reply with a quote (`ChatTimelineActions.quote`), from the factory
    /// the cell was configured with.
    private var quoteAction: ((TextRowContent, String?) -> Void)?

    /// The text view, while it holds a selection (`TimelineSelectionAutoscroller`).
    var selectingTextView: UITextView? {
        bodyView.isFirstResponder && bodyView.selectedRange.length > 0 ? bodyView : nil
    }

    // MARK: Test seams

    var segmentViewsForTesting: [UIView] { segmentViews }
    var bodyViewForTesting: TimelineBodyTextView { bodyView }
    var bubbleForTesting: UIView { bubble }
    var sendStateForTesting: SendStateView { sendStateView }
}
