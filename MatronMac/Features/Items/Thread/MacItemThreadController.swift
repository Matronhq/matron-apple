import AppKit
import SwiftUI
import MatronDesignSystem
import MatronModels

/// The Mac item thread as a table: only the rows on screen exist as views,
/// each card's text is measured once per width and cached, and every row's
/// height is final from its first layout, so nothing moves as the thread
/// scrolls. Cards (the body and comments) are native text on a bubble
/// ground; every other row, and each card's non-text pieces, are the
/// SwiftUI item view's own (`ItemDetailView.showing(only:)`). The Mac twin
/// of iOS `ItemThreadController`.
@MainActor
final class MacItemThreadController: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    struct Geometry: Equatable {
        var atBottom = false
        var atTop = false
        var scrollable = false
        var placed = false
    }

    private enum Measured: Equatable {
        case card(MacItemCardLayout)
        case hosted(CGFloat)

        var height: CGFloat {
            switch self {
            case .card(let layout): return layout.height
            case .hosted(let height): return height
            }
        }
    }

    private struct CacheEntry {
        let content: ItemThreadRowContent
        let width: CGFloat
        let measured: Measured
    }

    /// What a row's hosted pieces took on screen, where a cell reported
    /// it, for as long as the row's content stays the same.
    private struct ScreenHeights {
        let content: ItemThreadRowContent
        var row: CGFloat?
        var pieces: [ItemDetailView.Piece: CGFloat] = [:]
    }

    private enum Keep { case nothing, position, tail }

    /// Everything the thread's rows are built from. Building them reads
    /// every card's text, and SwiftUI updates the thread for much that
    /// changes no row (an image arriving, the jump button showing), so the
    /// rows are built again only when one of these is different.
    private struct RowInputs: Equatable {
        let rows: [ItemThreadRow]
        let model: ItemDetailView.Model
        let answersCommentActions: Bool
        let now: Date
        let expandedFences: Set<String>
        let linkOrigin: TrackerLinkOrigin?
        let linkAnswers: [TrackerLinkTarget: TrackerLinkLookup]
        let fillsTitleBar: Bool
    }

    private(set) var factory: MacItemPieceFactory
    var onGeometryChange: (Geometry) -> Void = { _ in }

    private(set) var scrollView: MacTimelineScrollView!
    private(set) var tableView: TimelineTableView!
    private var coalescer: MacFrameCoalescer?
    private let sizer = MacItemPieceSizer()
    private var contents: [ItemThreadRowContent] = []
    /// What `contents` was built from and when, and the same once the table
    /// has laid it out (`nil` until then).
    private var builtFrom: (inputs: RowInputs, at: Date)?
    private var laidOutInputs: RowInputs?
    private var measured: [Measured] = []
    private var rowIDs: [String] = []
    private var cache: [String: CacheEntry] = [:]
    private var screenHeights: [String: ScreenHeights] = [:]
    /// Selection id → markdown source of every drawn text part, for the
    /// cross-card selection over rows that are not on screen.
    private var sourceBySelectionID: [String: (source: String, links: TrackerLinkLookups?)] = [:]
    private var measuredWidth: CGFloat = 0
    /// An update or a layout came while the pane was collapsed to no width.
    /// Its rows stay the ones the reader last saw; when it opens again,
    /// even at the width it had, it takes the thread as it is by then, and
    /// what changed is judged against those rows, as one update.
    private var rowsAreDue = false
    private var shownItemID: String?
    private var threadWasLoaded = false
    private var isInSwiftUIUpdate = false
    private var isApplying = false
    private var catchUp: DispatchWorkItem?
    private var jumpToTopKey: Any?
    private var commentsByID: [String: TrackerComment] = [:]
    /// Each card's selection ids, from one scan of its body, for as long
    /// as the body and attachments stay the same (a posted comment's do).
    private var cardIDs: [String: (body: String, attachments: [TrackerAttachment], ids: (all: [String], drawn: [String]))] = [:]
    private(set) var geometry = Geometry()
    /// Test seams.
    /// Stands in for the off-window sizer: what a piece measures there,
    /// which can differ from what it takes on screen.
    var measurePieceForTesting: ((ItemDetailView.Piece, CGFloat) -> CGSize?)?
    private(set) var measureCount = 0
    /// How many times the whole thread's rows were built from the model.
    private(set) var contentBuildCount = 0
    private(set) var builtCellCount = 0
    var rowCount: Int { rowIDs.count }
    func rowIndex(of id: String) -> Int? { rowIDs.firstIndex(of: id) }
    /// Rows still measured at an earlier width.
    var staleRowCountForTesting: Int { staleRowCount }
    private var staleRowCount: Int { cache.values.filter { $0.width != measuredWidth }.count }
    func cardFrameForTesting(row: Int) -> CGRect? {
        guard row < measured.count, case .card(let layout) = measured[row] else { return nil }
        return layout.cardFrame
    }
    /// How long the width must hold still before rows off screen are
    /// measured at it.
    var widthCatchUpDelay: TimeInterval = 0.3

    init(factory: MacItemPieceFactory) {
        self.factory = factory
        super.init(nibName: nil, bundle: nil)
        contents = buildContents()
        installSelection()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    // MARK: View

    override func loadView() {
        let scrollView = MacTimelineScrollView(frame: .zero)
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.automaticallyAdjustsContentInsets = false

        let tableView = TimelineTableView()
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("thread"))
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.intercellSpacing = .zero
        tableView.backgroundColor = .clear
        tableView.selectionHighlightStyle = .none
        tableView.usesAutomaticRowHeights = false
        tableView.style = .plain
        tableView.gridStyleMask = []
        tableView.focusRingType = .none
        tableView.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        tableView.setAccessibilityIdentifier("item.thread")
        tableView.dataSource = self
        tableView.delegate = self
        scrollView.documentView = tableView
        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(clipBoundsChanged),
                                               name: NSView.boundsDidChangeNotification, object: scrollView.contentView)
        self.scrollView = scrollView
        self.tableView = tableView
        applyInsets()
        view = scrollView
        coalescer = MacFrameCoalescer(view: scrollView) { [weak self] in self?.widthSettled() }
        tableView.onEndLiveResize = { [weak self] in self?.catchUpWidth() }
        installJumpToTopKey()
    }

    /// The SwiftUI thread's `.padding()`, and on Decisions its clearance
    /// under the clear title bar; the stack's 1-point anchor row at the foot.
    private func applyInsets() {
        let top = ItemTypography.threadPadding + (factory.environment.fillsTitleBar ? ItemDetailView.titleBarClearance : 0)
        let insets = NSEdgeInsets(top: top, left: 0, bottom: 1 + ItemTypography.threadPadding, right: 0)
        let current = scrollView.contentInsets
        guard current.top != insets.top || current.bottom != insets.bottom else { return }
        scrollView.contentInsets = insets
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        let width = scrollView.contentView.bounds.width
        guard width > 0, width != measuredWidth || rowsAreDue else { return }
        if measuredWidth == 0 {
            tableView.sizeLastColumnToFit()
            layOut()
        } else {
            // A window or split-view drag steps the width once per pixel:
            // one relayout per frame, keeping the reader's row.
            coalescer?.request()
        }
    }

    /// Measures the rows a width step left at an earlier width.
    func catchUpWidth() {
        catchUp?.cancel()
        catchUp = nil
        guard staleRowCount > 0 else { return }
        relayout(keeping: currentKeep)
    }

    private var currentKeep: Keep {
        geometry.placed ? (geometry.atBottom && geometry.scrollable ? .tail : .position) : .nothing
    }

    /// A window or split-view drag steps the width once per frame: each
    /// step measures the rows near the screen at the new width and leaves
    /// the rest as they were, off screen, until the width holds still.
    private func widthSettled() {
        tableView.sizeLastColumnToFit()
        layOut(onlyNearScreen: true)
        catchUp?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.catchUpWidth() }
        catchUp = work
        DispatchQueue.main.asyncAfter(deadline: .now() + widthCatchUpDelay, execute: work)
    }

    private func layOut(onlyNearScreen: Bool = false) {
        if rowsAreDue {
            takeRows(onlyNearScreen: onlyNearScreen)
        } else {
            relayout(keeping: currentKeep, onlyNearScreen: onlyNearScreen)
        }
    }

    // MARK: Updates

    /// Takes the thread's new state. Rows whose content is unchanged keep
    /// their measurement; a reader at the tail follows a reply that lands.
    func update(factory: MacItemPieceFactory, inSwiftUIUpdate: Bool = false) {
        isInSwiftUIUpdate = inSwiftUIUpdate
        defer { isInSwiftUIUpdate = false }
        let swapped = shownItemID != nil && shownItemID != factory.detail.threadModel.item.id
        let sameSelection = self.factory.selection === factory.selection
        self.factory = factory
        if !swapped, sameSelection, rowsAreUpToDate {
            // No row changed, so none is built or measured; the ones on
            // screen take the new view, whose images and actions may differ.
            withoutAnimation { reconfigureMountedRows() }
            return
        }
        installSelection()
        guard isViewLoaded else { return }
        applyInsets()
        if swapped {
            // Decisions swaps items under one controller: start over.
            geometry = Geometry()
            cache.removeAll()
            screenHeights.removeAll()
            cardIDs.removeAll()
            expandedFences.removeAll()
            contents = []
            laidOutInputs = nil
            rowIDs = []
            measured = []
            tableView.reloadData()
        }
        takeRows(onlyNearScreen: catchUp != nil)
    }

    /// Builds the rows from the thread as it is now and lays them out,
    /// following a new reply where the reader was at the tail.
    private func takeRows(onlyNearScreen: Bool) {
        guard scrollView.contentView.bounds.width > 0 else {
            rowsAreDue = true
            return
        }
        rowsAreDue = false
        let oldCount = rowCountForFollowing
        let showedWorking = contents.last?.row == .working
        let wasLoaded = threadWasLoaded
        let detail = factory.detail
        threadWasLoaded = detail.threadModel.loadedCommentCount != nil
        contents = buildContents()
        if !geometry.placed {
            relayout(keeping: .nothing)
            return
        }
        let follow = ItemDetailView.shouldFollowTail(
            loadedCount: detail.threadModel.loadedCommentCount, startsAtBottom: detail.threadStartsAtBottom,
            placed: geometry.placed, atBottom: geometry.atBottom, oldCount: oldCount, newCount: rowCountForFollowing)
        // A reader at the tail stays there when a row changes height where
        // they are (a voice note's transcript arriving).
        let pinned = oldCount == rowCountForFollowing && geometry.atBottom && geometry.scrollable
        let followWorking = ItemDetailView.shouldFollowWorking(
            appeared: contents.last?.row == .working && !showedWorking, startsAtBottom: detail.threadStartsAtBottom,
            placed: geometry.placed, atBottom: geometry.atBottom, wasLoaded: wasLoaded)
        relayout(keeping: follow || pinned || followWorking ? .tail : .position, onlyNearScreen: onlyNearScreen)
    }

    private var rowInputs: RowInputs {
        let detail = factory.detail
        let titles = factory.environment.trackerNumberLinks?.titles
        return RowInputs(rows: detail.threadRows, model: detail.threadModel,
                         answersCommentActions: detail.answersCommentActions, now: detail.threadNow,
                         expandedFences: expandedFences, linkOrigin: titles?.origin, linkAnswers: titles?.answers ?? [:],
                         fillsTitleBar: factory.environment.fillsTitleBar)
    }

    /// Whether the table already shows what `factory` would build. Building
    /// the rows is also what asks again about a tracker link whose lookup
    /// failed, so with links to ask about they are never older than that.
    private var rowsAreUpToDate: Bool {
        guard isViewLoaded, !isApplying, !rowsAreDue, geometry.placed, let builtFrom, let laidOutInputs,
              scrollView.contentView.bounds.width == measuredWidth else { return false }
        if factory.environment.trackerNumberLinks?.titles != nil,
           Date().timeIntervalSince(builtFrom.at) >= TrackerLinkTitles.failureRetry { return false }
        return laidOutInputs == rowInputs
    }

    private func buildContents() -> [ItemThreadRowContent] {
        contentBuildCount += 1
        builtFrom = (rowInputs, Date())
        // Not laid out until `relayout` takes them.
        laidOutInputs = nil
        let detail = factory.detail
        commentsByID = Dictionary(detail.threadModel.comments.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let linkTitles = factory.environment.trackerNumberLinks?.titles
        return ItemThreadContentBuilder.contents(rows: detail.threadRows, model: detail.threadModel,
                                                 answersCommentActions: detail.answersCommentActions, now: detail.threadNow,
                                                 expandedFences: expandedFences,
                                                 trackerLinks: { linkTitles?.lookups(for: $0) })
    }

    /// Comments and pending replies: what "the thread grew" counts.
    private var rowCountForFollowing: Int {
        contents.reduce(0) { count, content in
            switch content.row {
            case .comment, .pending: return count + 1
            default: return count
            }
        }
    }

    private func relayout(keeping keep: Keep, onlyNearScreen: Bool = false) {
        let width = scrollView.contentView.bounds.width
        guard width > 0 else {
            rowsAreDue = true
            return
        }
        guard !isApplying else { return }
        isApplying = true
        defer { isApplying = false }
        if width != measuredWidth {
            // Cache entries keep their width: a row off screen during a
            // width drag stays as it was until `catchUpWidth`.
            screenHeights.removeAll()
            measuredWidth = width
        }
        let anchor = keep == .position ? currentAnchor() : nil
        let near = onlyNearScreen ? rowIDsNearScreen() : nil

        let oldIDs = rowIDs
        let oldMeasured = measured
        measured = contents.map { content in
            if let near, !near.contains(content.row.id), let entry = cache[content.row.id], entry.content == content {
                return entry.measured
            }
            return measure(content)
        }
        rowIDs = contents.map(\.row.id)
        let ids = Set(rowIDs)
        cache = cache.filter { ids.contains($0.key) }
        screenHeights = screenHeights.filter { ids.contains($0.key) }
        indexSources()
        shownItemID = factory.detail.threadModel.item.id
        laidOutInputs = builtFrom?.inputs

        scrollView.isApplyingProgrammaticScroll = true
        defer { scrollView.isApplyingProgrammaticScroll = false }
        withoutAnimation {
            if oldIDs == rowIDs {
                var changed = IndexSet()
                for index in rowIDs.indices where oldMeasured[index] != measured[index] { changed.insert(index) }
                if !changed.isEmpty { tableView.noteHeightOfRows(withIndexesChanged: changed) }
                reconfigureMountedRows()
            } else {
                tableView.reloadData()
            }
        }
        tableView.layoutSubtreeIfNeeded()

        switch keep {
        case .tail:
            scrollToBottom()
        case .position:
            if let anchor, let index = rowIDs.firstIndex(of: anchor.id) {
                setOffset(tableView.rect(ofRow: index).minY - anchor.offset)
            }
        case .nothing:
            break
        }
        placeInitiallyIfNeeded()
        isApplying = false
        reportGeometry()
    }

    private func withoutAnimation(_ work: () -> Void) {
        NSAnimationContext.beginGrouping()
        NSAnimationContext.current.duration = 0
        work()
        NSAnimationContext.endGrouping()
    }

    private func indexSources() {
        sourceBySelectionID.removeAll(keepingCapacity: true)
        for case .card(let layout) in measured {
            for case .text(let id, let source, let links) in layout.parts { sourceBySelectionID[id] = (source, links) }
        }
    }

    private func measure(_ content: ItemThreadRowContent) -> Measured {
        let id = content.row.id
        if let entry = cache[id], entry.content == content, entry.width == measuredWidth { return entry.measured }
        measureCount += 1
        let onScreen = screenHeights[id].flatMap { $0.content == content ? $0 : nil }
        if onScreen == nil { screenHeights[id] = nil }
        let width = measuredWidth
        let result: Measured
        switch content {
        case .card(let card):
            result = .card(MacItemCardGeometry.layout(card, textSelectionIDs: textSelectionIDs(for: card.row),
                                                      rowWidth: width) { piece, pieceWidth in
                var size = self.measurePieceForTesting?(piece, pieceWidth)
                    ?? self.sizer.size(of: self.factory.view(piece), maxWidth: pieceWidth)
                if let height = onScreen?.pieces[piece] { size.height = height }
                return size
            })
        case .hosted(let row, _):
            result = .hosted(onScreen?.row ?? sizer.size(of: factory.view(.row(row)), maxWidth: width).height)
        }
        cache[id] = CacheEntry(content: content, width: width, measured: result)
        return result
    }

    private func textSelectionIDs(for row: ItemThreadRow) -> [String] {
        let model = factory.detail.threadModel
        switch row {
        case .body:
            return ids(ofCard: ItemDetailView.bodySelectionID(for: model.item.id), body: model.item.body,
                       attachments: model.item.attachments).drawn
        case .comment(let id):
            guard let comment = commentsByID[id] else { return [] }
            return ids(ofCard: id, body: comment.threadBody, attachments: comment.attachments).drawn
        default:
            return []
        }
    }

    private func ids(ofCard card: String, body: String, attachments: [TrackerAttachment]) -> (all: [String], drawn: [String]) {
        if let known = cardIDs[card], known.body == body, known.attachments == attachments { return known.ids }
        let ids = MacItemCardGeometry.selectionIDs(cardID: card, body: body, attachments: attachments)
        cardIDs[card] = (body, attachments, ids)
        return ids
    }

    // MARK: Hosted height reports

    /// A hosted row, or one hosted piece of a card, settled at a height
    /// other than measured: what is on screen is what the reader sees, so
    /// the row is laid out again with it, for as long as its content stays
    /// the same.
    ///
    /// `content` and `width` are what the cell was showing when it
    /// measured. A report lands a turn later, when its row can hold
    /// something else: the header, body and divider keep their row ids when
    /// Decisions swaps items in place. The cell measures again for what it
    /// shows now, so a report about anything else is dropped.
    private func reported(_ height: CGFloat, rowID: String, piece: ItemDetailView.Piece? = nil,
                          content: ItemThreadRowContent, width: CGFloat) {
        guard let entry = cache[rowID], entry.content == content, width == measuredWidth else { return }
        var known = screenHeights[rowID].flatMap { $0.content == content ? $0 : nil } ?? ScreenHeights(content: content)
        if let piece { known.pieces[piece] = height } else { known.row = height }
        screenHeights[rowID] = known
        cache[rowID] = nil
        relayout(keeping: geometry.atBottom && geometry.scrollable ? .tail : .position, onlyNearScreen: catchUp != nil)
    }

    // MARK: Scrolling

    private var minOffset: CGFloat { -scrollView.contentInsets.top }

    private var maxOffset: CGFloat {
        max(minOffset, tableView.frame.height - scrollView.contentView.bounds.height + scrollView.contentInsets.bottom)
    }

    /// The first row on screen, and how far its top is below the viewport's.
    private func currentAnchor() -> (id: String, offset: CGFloat)? {
        let top = scrollView.contentView.bounds.minY
        let visible = tableView.rows(in: NSRect(x: 0, y: max(0, top), width: 1, height: 1))
        let index = visible.length > 0 ? visible.location : (top < 0 ? 0 : NSNotFound)
        guard index != NSNotFound, index < rowIDs.count else { return nil }
        return (rowIDs[index], tableView.rect(ofRow: index).minY - top)
    }

    private func setOffset(_ y: CGFloat) {
        let clamped = min(max(y, minOffset), maxOffset)
        guard abs(scrollView.contentView.bounds.minY - clamped) > 0.5 else { return }
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: clamped))
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    func scrollToBottom() {
        setOffset(maxOffset)
        reportGeometry()
    }

    func scrollToTop() {
        setOffset(minOffset)
        reportGeometry()
    }

    /// ⌘↑ jumps to the top of the thread, unless the reader is typing:
    /// in a text field it keeps its own meaning (caret to the start).
    private func installJumpToTopKey() {
        guard jumpToTopKey == nil else { return }
        jumpToTopKey = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, Self.isJumpToTopKey(event), self.takesJumpToTopKey(in: event.window) else { return event }
            self.scrollToTop()
            return nil
        }
    }

    static func isJumpToTopKey(_ event: NSEvent) -> Bool {
        event.type == .keyDown && event.keyCode == 126
            && event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command
    }

    /// Only for the window this thread is showing in, and never while an
    /// editable text view has the keyboard.
    func takesJumpToTopKey(in window: NSWindow?) -> Bool {
        guard let window, window === view.window, !view.isHiddenOrHasHiddenAncestor else { return false }
        if let text = window.firstResponder as? NSText, text.isEditable { return false }
        return true
    }

    private func placeInitiallyIfNeeded() {
        guard !geometry.placed, measuredWidth > 0, !rowIDs.isEmpty else { return }
        geometry.placed = true
        if factory.detail.threadStartsAtBottom {
            setOffset(maxOffset)
        } else {
            setOffset(minOffset)
        }
        let placed = geometry
        notify { [onGeometryChange] in onGeometryChange(placed) }
    }

    /// The reader scrolled. A move made while rows are being applied is the
    /// table settling, half-updated: `relayout` reports once it is done.
    @objc private func clipBoundsChanged() {
        guard !isApplying else { return }
        reportGeometry()
    }

    /// Tells SwiftUI: at once, or after the view update it is in the
    /// middle of.
    private func notify(_ report: @escaping @MainActor () -> Void) {
        if isInSwiftUIUpdate {
            DispatchQueue.main.async(execute: report)
        } else {
            report()
        }
    }

    private func reportGeometry() {
        guard geometry.placed else { return }
        let clip = scrollView.contentView.bounds
        var next = geometry
        let insets = scrollView.contentInsets
        next.scrollable = tableView.frame.height + insets.top + insets.bottom > clip.height + 8
        next.atBottom = clip.minY >= maxOffset - 8
        next.atTop = clip.minY <= minOffset + 8
        guard next != geometry else { return }
        let bottomChanged = next.atBottom != geometry.atBottom
        geometry = next
        notify { [onGeometryChange, detail = factory.detail] in
            onGeometryChange(next)
            if bottomChanged { detail.reportBottomVisibility(next.atBottom) }
        }
    }

    // MARK: Selection

    /// The cross-card selection over this thread: the SwiftUI thread's row
    /// order and transcript, and the text of cards not on screen.
    private func installSelection() {
        let selection = factory.selection
        let model = factory.detail.threadModel
        let order = ItemDetailView.selectionOrder(item: model.item, comments: model.comments,
                                                  showsBody: ItemDetailView.drawsBody(model)) { [self] card, body, attachments in
            ids(ofCard: card, body: body, attachments: attachments).all
        }
        if selection.orderedIDs != order { selection.orderedIDs = order }
        selection.transcriptProvider = { [weak selection] in
            guard let selection else { return SelectionTranscript(text: "", messageCount: 0) }
            return ItemDetailView.transcript(item: model.item, comments: model.comments, spans: selection.selectedSpans())
        }
        selection.contentProvider = { [weak self] id in
            guard let (source, links) = self?.sourceBySelectionID[id] else { return nil }
            return (MacItemCardGeometry.rendered(source, trackerLinks: links).attributed, source)
        }
    }

    func tearDown() {
        if let jumpToTopKey { NSEvent.removeMonitor(jumpToTopKey) }
        jumpToTopKey = nil
        if let clip = scrollView?.contentView {
            NotificationCenter.default.removeObserver(self, name: NSView.boundsDidChangeNotification, object: clip)
        }
        factory.selection.clear()
        coalescer?.invalidate()
        catchUp?.cancel()
        catchUp = nil
    }

    // MARK: Table

    private var routing: MacTimelineLinkRouting {
        let environment = factory.environment
        return MacTimelineLinkRouting(openTrackerItem: environment.openTrackerItem,
                                      openConversation: environment.openConversation,
                                      openPageLink: environment.openPageLink,
                                      trackerNumberLinks: environment.trackerNumberLinks,
                                      conversationLinkHost: environment.conversationLinkHost,
                                      foldLink: { [weak self] link in self?.handleFoldLink(link) })
    }

    /// The `collapsed` code blocks the reader has opened (`CollapsedFences`
    /// ids). Cleared when the controller swaps items; a toggle draws the
    /// thread again.
    private var expandedFences = Set<String>()

    func handleFoldLink(_ link: CollapsedFences.Link) {
        switch link {
        case .toggle(let id):
            if expandedFences.remove(id) == nil { expandedFences.insert(id) }
            update(factory: factory)
        case .copy(let id):
            if let code = ItemThreadContentBuilder.foldedCode(id, in: contents) { Pasteboard.copy(code) }
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { measured.count }

    /// The row and the gap below it.
    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        guard row < measured.count else { return 1 }
        return max(1, measured[row].height + ItemTypography.threadSpacing)
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row < measured.count else { return nil }
        let view: NSView
        switch measured[row] {
        case .card:
            let cell = tableView.makeView(withIdentifier: MacItemCardCell.identifier, owner: nil) as? MacItemCardCell
                ?? makeCardCell()
            view = cell
        case .hosted:
            let cell = tableView.makeView(withIdentifier: MacItemHostedCell.identifier, owner: nil) as? MacItemHostedCell
                ?? makeHostedCell()
            view = cell
        }
        configure(view, row: row)
        return view
    }

    private func makeCardCell() -> MacItemCardCell {
        builtCellCount += 1
        let cell = MacItemCardCell(frame: .zero)
        cell.identifier = MacItemCardCell.identifier
        return cell
    }

    private func makeHostedCell() -> MacItemHostedCell {
        builtCellCount += 1
        let cell = MacItemHostedCell(frame: .zero)
        cell.identifier = MacItemHostedCell.identifier
        return cell
    }

    private func configure(_ view: NSView, row: Int) {
        let id = rowIDs[row]
        let (content, width) = (contents[row], measuredWidth)
        switch (measured[row], content, view) {
        case (.card(let layout), .card(let card), let cell as MacItemCardCell):
            cell.onHeightChange = { [weak self] id, piece, height in
                self?.reported(height, rowID: id, piece: piece, content: content, width: width)
            }
            cell.configure(rowID: id, layout: layout, copyText: card.copyText, mine: card.mine,
                           dimmed: card.hasDelivery, factory: factory,
                           selection: factory.selection, routing: routing)
        case (.hosted(let height), .hosted(let threadRow, _), let cell as MacItemHostedCell):
            cell.onHeightChange = { [weak self] id, height in
                self?.reported(height, rowID: id, content: content, width: width)
            }
            cell.configure(rowID: id, expectedHeight: height, view: factory.view(.row(threadRow)))
        default:
            break
        }
    }

    /// Every row with a cell — on screen, and those AppKit keeps ready just
    /// off it — takes the new state in place where its kind still matches
    /// the cell; the rest are reloaded.
    private func reconfigureMountedRows() {
        var reload = IndexSet()
        for row in mountedRows() {
            guard let view = tableView.view(atColumn: 0, row: row, makeIfNecessary: false) else { continue }
            switch (measured[row], view) {
            case (.card, is MacItemCardCell), (.hosted, is MacItemHostedCell):
                configure(view, row: row)
            default:
                reload.insert(row)
            }
        }
        if !reload.isEmpty { tableView.reloadData(forRowIndexes: reload, columnIndexes: IndexSet(integer: 0)) }
    }

    private func mountedRows() -> [Int] {
        var rows: [Int] = []
        tableView.enumerateAvailableRowViews { _, row in
            if row >= 0, row < self.measured.count { rows.append(row) }
        }
        return rows
    }

    /// The rows a width step measures: a screen above and below the one
    /// in view, and every row with a cell.
    private func rowIDsNearScreen() -> Set<String> {
        let visible = tableView.visibleRect
        let range = tableView.rows(in: visible.insetBy(dx: 0, dy: -visible.height))
        var ids = Set<String>()
        if range.length > 0 {
            for row in range.location..<min(range.location + range.length, rowIDs.count) { ids.insert(rowIDs[row]) }
        }
        for row in mountedRows() where row < rowIDs.count { ids.insert(rowIDs[row]) }
        return ids
    }
}
