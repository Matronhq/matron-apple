#if os(macOS)
import XCTest
import AppKit
import SwiftUI
import MatronDesignSystem
import MatronModels
@testable import MatronMac

@MainActor private final class FrameObserver: NSObject {
    private let onChange: () -> Void
    init(onChange: @escaping () -> Void) { self.onChange = onChange }
    @objc func changed() { onChange() }
}

/// The native item thread's table in a real window.
@MainActor
final class MacItemThreadControllerTests: XCTestCase {
    private var window: NSWindow!
    private var bottomReports: [Bool] = []

    override func tearDown() {
        window?.close()
        window = nil
        super.tearDown()
    }

    private func detail(_ model: ItemDetailView.Model, startsAtBottom: Bool = false, now: Date = Date(),
                        image: @escaping (TrackerAttachment) -> Image? = { _ in nil }) -> ItemDetailView {
        ItemDetailView(model: model, draft: ItemReplyDraft(get: { "" }, set: { _ in }), image: image,
                       onOpenAttachment: { _ in }, onOpenLink: { _ in }, onOpenConversation: { _ in },
                       onSubmit: {}, onAttach: {}, onVoiceNote: {}, onClose: { _ in },
                       now: now, startsAtBottom: startsAtBottom,
                       onBottomVisibilityChange: { [weak self] in self?.bottomReports.append($0) })
    }

    private let selection = MessageSelectionController()

    private func factory(_ model: ItemDetailView.Model, startsAtBottom: Bool = false) -> MacItemPieceFactory {
        MacItemPieceFactory(detail: detail(model, startsAtBottom: startsAtBottom), environment: MacItemThreadEnvironment(),
                            selection: selection)
    }

    private func mount(_ model: ItemDetailView.Model, startsAtBottom: Bool = false, width: CGFloat = 600,
                       height: CGFloat = 500,
                       measurePiece: ((ItemDetailView.Piece, CGFloat) -> CGSize?)? = nil) -> MacItemThreadController {
        let controller = MacItemThreadController(factory: factory(model, startsAtBottom: startsAtBottom))
        controller.measurePieceForTesting = measurePiece
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height), styleMask: [.titled, .resizable],
                          backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        window.setContentSize(NSSize(width: width, height: height))
        window.orderFront(nil)
        settle()
        return controller
    }

    private func settle(_ seconds: TimeInterval = 0.05) {
        for _ in 0..<4 {
            RunLoop.main.run(until: Date().addingTimeInterval(seconds / 4))
            window?.contentView?.layoutSubtreeIfNeeded()
            window?.displayIfNeeded()
        }
    }

    private func clip(_ c: MacItemThreadController) -> NSClipView { c.scrollView.contentView }

    /// A row's top in the window's viewport: where the reader sees it.
    private func onScreenY(_ c: MacItemThreadController, row id: String) throws -> CGFloat {
        let index = try XCTUnwrap(c.rowIndex(of: id))
        return c.tableView.rect(ofRow: index).minY - clip(c).bounds.minY
    }

    private func scroll(_ c: MacItemThreadController, toTopOf id: String) throws {
        let index = try XCTUnwrap(c.rowIndex(of: id))
        clip(c).scroll(to: NSPoint(x: 0, y: c.tableView.rect(ofRow: index).minY))
        c.scrollView.reflectScrolledClipView(clip(c))
        settle()
    }

    /// Opening a folded `collapsed` block grows its card's row to fit the
    /// code; folding it again gives the height back.
    func test_openingAFoldedBlockGrowsTheRow() throws {
        let json = (0..<12).map { "\"key\($0)\": \"value \($0)\"" }.joined(separator: ",\n")
        let body = "Send this?\n\n```json collapsed\n{\n\(json)\n}\n```\n\nAllow once or Decline."
        let c = mount(MacItemThreadFixtures.model(comments: 1, body: body), height: 900)
        func height() throws -> CGFloat {
            c.tableView.rect(ofRow: try XCTUnwrap(c.rowIndex(of: ItemThreadRow.body.id))).height
        }
        let folded = try height()
        let id = CollapsedFences.foldID(key: "\(ItemThreadRow.body.id)#0", index: 0)
        c.handleFoldLink(.toggle(id))
        settle()
        let open = try height()
        XCTAssertGreaterThan(open, folded + 12 * 10, "the open block's lines are in the row")
        c.handleFoldLink(.toggle(id))
        settle()
        XCTAssertEqual(try height(), folded, accuracy: 0.5)
    }

    func test_opensAtTopUnlessStartsAtBottom() {
        let top = mount(MacItemThreadFixtures.model(comments: 40))
        XCTAssertEqual(clip(top).bounds.minY, -top.scrollView.contentInsets.top, accuracy: 1)
        XCTAssertTrue(top.geometry.placed)
        XCTAssertFalse(top.geometry.atBottom)
        window.close()
        let bottom = mount(MacItemThreadFixtures.model(comments: 40), startsAtBottom: true)
        XCTAssertTrue(bottom.geometry.atBottom)
        XCTAssertEqual(clip(bottom).bounds.maxY, bottom.tableView.frame.maxY + bottom.scrollView.contentInsets.bottom,
                       accuracy: 1)
    }

    func test_scrollToTopFromTheBottom() {
        let c = mount(MacItemThreadFixtures.model(comments: 40), startsAtBottom: true)
        XCTAssertTrue(c.geometry.scrollable)
        XCTAssertFalse(c.geometry.atTop)
        c.scrollToTop()
        settle()
        XCTAssertEqual(clip(c).bounds.minY, -c.scrollView.contentInsets.top, accuracy: 1)
        XCTAssertTrue(c.geometry.atTop)
        XCTAssertFalse(c.geometry.atBottom)
    }

    func test_atTopFollowsTheReader() throws {
        let c = mount(MacItemThreadFixtures.model(comments: 40))
        XCTAssertTrue(c.geometry.atTop)
        try scroll(c, toTopOf: "comment:c10")
        XCTAssertFalse(c.geometry.atTop)
    }

    func test_jumpToTopKeyIsOnlyForThisWindowAndNotWhileTyping() {
        let c = mount(MacItemThreadFixtures.model(comments: 40))
        XCTAssertTrue(c.takesJumpToTopKey(in: window))
        XCTAssertFalse(c.takesJumpToTopKey(in: nil))
        let other = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
        other.isReleasedWhenClosed = false
        XCTAssertFalse(c.takesJumpToTopKey(in: other))
        let field = NSTextView(frame: NSRect(x: 0, y: 0, width: 100, height: 20))
        c.view.addSubview(field)
        XCTAssertTrue(window.makeFirstResponder(field))
        XCTAssertFalse(c.takesJumpToTopKey(in: window))
        field.isEditable = false
        XCTAssertTrue(c.takesJumpToTopKey(in: window))
    }

    func test_buildsOnlyRowsOnScreen() {
        let c = mount(MacItemThreadFixtures.model(comments: 80))
        XCTAssertGreaterThan(c.rowCount, 80)
        XCTAssertLessThan(c.builtCellCount, 15)
    }

    func test_unchangedUpdateMeasuresNothing() {
        let model = MacItemThreadFixtures.model(comments: 20)
        let c = mount(model)
        let measured = c.measureCount
        c.update(factory: factory(model))
        settle()
        XCTAssertEqual(c.measureCount, measured)
    }

    func test_newCommentAtBottomFollows() {
        let c = mount(MacItemThreadFixtures.model(comments: 30), startsAtBottom: true)
        XCTAssertTrue(c.geometry.atBottom)
        c.update(factory: factory(MacItemThreadFixtures.model(comments: 31), startsAtBottom: true))
        settle()
        XCTAssertTrue(c.geometry.atBottom)
        XCTAssertEqual(clip(c).bounds.maxY, c.tableView.frame.maxY + c.scrollView.contentInsets.bottom, accuracy: 1)
    }

    func test_newCommentWhenScrolledUpDoesNotMove() throws {
        let c = mount(MacItemThreadFixtures.model(comments: 30))
        try scroll(c, toTopOf: "comment:c10")
        let before = try onScreenY(c, row: "comment:c10")
        c.update(factory: factory(MacItemThreadFixtures.model(comments: 31)))
        settle()
        XCTAssertEqual(try onScreenY(c, row: "comment:c10"), before, accuracy: 1)
        XCTAssertFalse(c.geometry.atBottom)
    }

    func test_rowAboveGrowingKeepsAnchor() throws {
        let model = MacItemThreadFixtures.model(comments: 50)
        let c = mount(model)
        try scroll(c, toTopOf: "comment:c40")
        let before = try onScreenY(c, row: "comment:c40")
        var grown = model
        grown.comments[10] = MacItemThreadFixtures.comment(10, body: String(repeating: MacItemThreadFixtures.paragraph + "\n\n", count: 3))
        c.update(factory: factory(grown))
        settle()
        XCTAssertEqual(try onScreenY(c, row: "comment:c40"), before, accuracy: 1)
    }

    func test_widthChangeKeepsAnchorAndMeasuresOnce() throws {
        let c = mount(MacItemThreadFixtures.model(comments: 40))
        try scroll(c, toTopOf: "comment:c20")
        let measured = c.measureCount
        window.setContentSize(NSSize(width: 700, height: 500))
        settle(0.3)
        XCTAssertLessThanOrEqual(c.measureCount - measured, c.rowCount)
        XCTAssertEqual(try onScreenY(c, row: "comment:c20"), 0, accuracy: 2)
    }

    /// A piece measured off-window shorter than it draws: the cell reports
    /// its real height and the row grows, pushing the rows below down.
    func test_hostedPieceGrowthMovesRowsBelowWithoutOverlap() throws {
        let c = mount(MacItemThreadFixtures.model(comments: 5)) { piece, width in
            if case .caption = piece { return CGSize(width: 100, height: 2) }
            return nil
        }
        let index = try XCTUnwrap(c.rowIndex(of: "comment:c1"))
        let measuredWrong = 2 + MacItemCardGeometry.partSpacing
        // Before the report lands, the card was laid out with a 2-point
        // caption; after it, with the caption's real height.
        settle(0.2)
        let rect = c.tableView.rect(ofRow: index)
        let card = try XCTUnwrap(c.tableView.view(atColumn: 0, row: index, makeIfNecessary: false) as? MacItemCardCell)
        let body = try XCTUnwrap(card.visibleBodies.first)
        let caption = try XCTUnwrap(card.visibleHostFrames.first)
        XCTAssertGreaterThan(caption.height, measuredWrong)
        XCTAssertGreaterThanOrEqual(body.frame.minY, caption.maxY + MacItemCardGeometry.partSpacing - 0.5)
        XCTAssertLessThanOrEqual(card.groundFrame.maxY, rect.height - ItemTypography.threadSpacing + 0.5)
        let next = c.tableView.rect(ofRow: index + 1)
        XCTAssertGreaterThanOrEqual(next.minY, rect.maxY - 0.5)
    }

    func test_inPlaceItemSwapResets() throws {
        let c = mount(MacItemThreadFixtures.model(id: "it_a", comments: 40))
        try scroll(c, toTopOf: "comment:c20")
        c.update(factory: factory(MacItemThreadFixtures.model(id: "it_b", comments: 3)))
        settle()
        XCTAssertEqual(c.rowCount, c.tableView.numberOfRows)
        XCTAssertEqual(clip(c).bounds.minY, -c.scrollView.contentInsets.top, accuracy: 1)
        XCTAssertNil(c.rowIndex(of: "comment:c20"))
    }

    /// The header's row id is the same for every item. A height the old
    /// item's header reported just before the swap, landing after it, is not
    /// the new header's: crediting it drew the new thread at the wrong
    /// height for a frame.
    func test_heightReportedBeforeAnItemSwapIsNotTheNewItems() throws {
        let c = mount(MacItemThreadFixtures.model(id: "it_a", comments: 2))
        let row = try XCTUnwrap(c.rowIndex(of: ItemThreadRow.header.id))
        let cell = try XCTUnwrap(c.tableView.view(atColumn: 0, row: row, makeIfNecessary: false) as? MacItemHostedCell)
        // The old header grows to 333 points, and its cell queues that report.
        cell.configure(rowID: ItemThreadRow.header.id, expectedHeight: 5, view: AnyView(Color.clear.frame(height: 333)))
        cell.layoutSubtreeIfNeeded()

        c.update(factory: factory(MacItemThreadFixtures.model(id: "it_b", comments: 2, title: "Another title")))
        let header = c.tableView.rect(ofRow: row).height
        var heights: [CGFloat] = []
        c.tableView.postsFrameChangedNotifications = true
        let observer = FrameObserver { heights.append(c.tableView.rect(ofRow: row).height) }
        NotificationCenter.default.addObserver(observer, selector: #selector(FrameObserver.changed),
                                               name: NSView.frameDidChangeNotification, object: c.tableView)
        defer { NotificationCenter.default.removeObserver(observer) }
        settle(0.2)
        XCTAssertFalse(heights.contains { $0 > 300 }, "the new header took the old one's height: \(heights)")
        XCTAssertEqual(c.tableView.rect(ofRow: row).height, header, accuracy: 0.5)
    }

    /// The same for a piece of the body card, whose row id is shared too,
    /// and for a report made at a width the thread no longer has.
    func test_lateReportForOtherContentOrWidthIsDropped() throws {
        let c = mount(MacItemThreadFixtures.model(id: "it_a", comments: 2))
        let row = try XCTUnwrap(c.rowIndex(of: ItemThreadRow.body.id))
        func card() throws -> MacItemCardCell {
            try XCTUnwrap(c.tableView.view(atColumn: 0, row: row, makeIfNecessary: false) as? MacItemCardCell)
        }
        let caption = ItemDetailView.Piece.caption(.body)
        let beforeSwap = try XCTUnwrap(try card().onHeightChange)
        c.update(factory: factory(MacItemThreadFixtures.model(id: "it_b", comments: 2, body: "Another body")))
        let swapped = c.tableView.rect(ofRow: row).height
        beforeSwap(ItemThreadRow.body.id, caption, 400)
        XCTAssertEqual(c.tableView.rect(ofRow: row).height, swapped, accuracy: 0.5, "a report from the old item")

        let beforeResize = try XCTUnwrap(try card().onHeightChange)
        window.setContentSize(NSSize(width: 500, height: 500))
        settle(0.3)
        let resized = c.tableView.rect(ofRow: row).height
        beforeResize(ItemThreadRow.body.id, caption, 400)
        XCTAssertEqual(c.tableView.rect(ofRow: row).height, resized, accuracy: 0.5, "a report from the old width")

        // One for what the row shows now is still taken.
        let current = try XCTUnwrap(try card().onHeightChange)
        current(ItemThreadRow.body.id, caption, 400)
        XCTAssertGreaterThan(c.tableView.rect(ofRow: row).height, 400)
    }

    /// SwiftUI updates the thread for reasons that change no row (an image
    /// arriving, the jump button showing). Those must not build every row
    /// again, but the rows on screen still draw from the new view.
    func test_updateThatChangesNoRowBuildsNoneAndRedrawsThoseOnScreen() throws {
        let now = Date(timeIntervalSince1970: 1_700_100_000)
        var model = MacItemThreadFixtures.model(comments: 40)
        model.comments[0] = MacItemThreadFixtures.comment(0, attachments: [MacItemThreadFixtures.image("b1")])
        func factory(_ model: ItemDetailView.Model, now: Date = now, asked: @escaping (String) -> Void = { _ in }) -> MacItemPieceFactory {
            MacItemPieceFactory(detail: detail(model, now: now, image: { asked($0.blobRef); return nil }),
                                environment: MacItemThreadEnvironment(), selection: selection)
        }
        let c = mount(model, height: 900)
        c.update(factory: factory(model))
        settle()
        let built = c.contentBuildCount
        var asked: [String] = []
        c.update(factory: factory(model) { asked.append($0) })
        settle()
        XCTAssertEqual(c.contentBuildCount, built, "nothing changed, yet every row was built again")
        XCTAssertTrue(asked.contains("b1"), "the card on screen still draws through the old view")

        // Anything a row draws from builds them again.
        c.update(factory: factory(model, now: now.addingTimeInterval(60)))
        XCTAssertEqual(c.contentBuildCount, built + 1, "the captions' dates moved on")
        model.comments[3] = MacItemThreadFixtures.comment(3, body: "Edited")
        c.update(factory: factory(model, now: now.addingTimeInterval(60)))
        XCTAssertEqual(c.contentBuildCount, built + 2, "a comment changed")
    }

    /// A pane collapsed to no width builds no rows. The next update after it
    /// opens builds them, though it changes nothing itself.
    func test_updateWhileThePaneIsCollapsedIsTakenWhenItReopens() {
        let now = Date(timeIntervalSince1970: 1_700_100_000)
        let shown = MacItemThreadFixtures.model(comments: 3)
        var edited = shown
        edited.comments[0] = MacItemThreadFixtures.comment(0, body: "Edited")
        func factory(_ model: ItemDetailView.Model) -> MacItemPieceFactory {
            MacItemPieceFactory(detail: detail(model, now: now), environment: MacItemThreadEnvironment(), selection: selection)
        }
        let c = mount(shown)
        c.update(factory: factory(shown))
        let size = c.view.frame.size
        c.view.setFrameSize(NSSize(width: 0, height: size.height))
        let built = c.contentBuildCount
        c.update(factory: factory(edited))
        XCTAssertEqual(c.contentBuildCount, built, "rows were built for a pane that shows none")
        c.view.setFrameSize(size)
        c.update(factory: factory(edited))
        XCTAssertEqual(c.contentBuildCount, built + 1, "the update that came while collapsed is lost")
        c.update(factory: factory(edited))
        XCTAssertEqual(c.contentBuildCount, built + 1)
    }

    /// Clicking the blank space below a short thread leaves a half-typed
    /// reply the keyboard. With nothing typed the thread takes it, so its
    /// keys scroll.
    func test_clickOnBlankSpaceKeepsAHalfTypedReplyFocused() {
        let c = mount(MacItemThreadFixtures.model(comments: 0))
        let reply = ComposerTextView(frame: NSRect(x: 0, y: 0, width: 80, height: 20))
        c.view.addSubview(reply)
        let point = NSPoint(x: 300, y: 30)
        XCTAssertTrue(window.contentView?.superview?.hitTest(point) === c.tableView, "the click is not on blank space")

        reply.string = "Half a rep"
        XCTAssertTrue(window.makeFirstResponder(reply))
        click(at: point)
        XCTAssertTrue(window.firstResponder === reply, "the click took the keyboard from the reply")

        reply.string = ""
        click(at: point)
        XCTAssertTrue(window.firstResponder === c.tableView)
    }

    private func click(at point: NSPoint) {
        func event(_ type: NSEvent.EventType) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                               windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        // The up waits in the queue for the tracking loop the down starts.
        NSApp.postEvent(event(.leftMouseUp), atStart: false)
        window.sendEvent(event(.leftMouseDown))
        while let up = NSApp.nextEvent(matching: .leftMouseUp, until: Date(), inMode: .default, dequeue: true) {
            window.sendEvent(up)
        }
    }

    /// A title long enough to wrap: the hosted header keeps the height the
    /// sizer measured at the row's width, not one measured unwrapped.
    func test_wrappedTitleKeepsItsMeasuredHeight() throws {
        let title = String(repeating: "A long item title that wraps across the reading column ", count: 3)
        let model = MacItemThreadFixtures.model(comments: 3, title: title)
        let c = mount(model)
        settle(0.3)
        let index = try XCTUnwrap(c.rowIndex(of: ItemThreadRow.header.id))
        let rowWidth = c.tableView.rect(ofRow: index).width
        let measured = MacItemPieceSizer().size(of: factory(model).view(.row(.header)), maxWidth: rowWidth).height
        XCTAssertGreaterThan(measured, 60, "the title wraps")
        XCTAssertEqual(c.tableView.rect(ofRow: index).height, measured + ItemTypography.threadSpacing, accuracy: 1)
    }

    /// AppKit keeps cells mounted just off screen; after a width change
    /// they are laid out for the new width too, not only the visible ones.
    func test_widthChangeUpdatesMountedRowsOffScreen() throws {
        let c = mount(MacItemThreadFixtures.model(comments: 40))
        try scroll(c, toTopOf: "comment:c20")
        try scroll(c, toTopOf: "comment:c22")
        window.setContentSize(NSSize(width: 420, height: 500))
        settle(0.3)
        c.catchUpWidth()
        settle()
        var checked = 0
        var offScreen = 0
        for row in 0..<c.tableView.numberOfRows {
            guard let cell = c.tableView.view(atColumn: 0, row: row, makeIfNecessary: false) as? MacItemCardCell else { continue }
            checked += 1
            if !c.tableView.visibleRect.intersects(c.tableView.rect(ofRow: row)) { offScreen += 1 }
            XCTAssertEqual(cell.groundFrame, c.cardFrameForTesting(row: row), "row \(row)")
        }
        XCTAssertGreaterThan(checked, 0)
        XCTAssertGreaterThan(offScreen, 0, "the table kept no cells off screen; the test proves nothing")
    }

    /// A divider drag steps the width every frame: each step measures the
    /// rows near the screen only; the rest follow once, when it settles.
    func test_widthStepMeasuresOnlyRowsNearScreen() throws {
        let c = mount(MacItemThreadFixtures.model(comments: 80))
        c.widthCatchUpDelay = 60
        try scroll(c, toTopOf: "comment:c40")
        let before = c.measureCount
        window.setContentSize(NSSize(width: 560, height: 500))
        settle(0.2)
        XCTAssertLessThan(c.measureCount - before, 40, "a step re-measured the whole thread")
        XCTAssertGreaterThan(c.staleRowCountForTesting, 0)
        XCTAssertEqual(try onScreenY(c, row: "comment:c40"), 0, accuracy: 2)
        c.catchUpWidth()
        settle()
        XCTAssertEqual(c.staleRowCountForTesting, 0)
        XCTAssertLessThanOrEqual(c.measureCount - before, c.rowCount)
        XCTAssertEqual(try onScreenY(c, row: "comment:c40"), 0, accuracy: 2)
    }

    /// The pane can collapse before the rows a width step left are measured.
    /// They are measured when it opens again, at the width it had.
    func test_rowsLeftByAWidthStepAreMeasuredWhenACollapsedPaneReopens() throws {
        let c = mount(MacItemThreadFixtures.model(comments: 80))
        c.widthCatchUpDelay = 60
        try scroll(c, toTopOf: "comment:c40")
        window.setContentSize(NSSize(width: 560, height: 500))
        for _ in 0..<40 where c.staleRowCountForTesting == 0 { settle(0.05) }
        XCTAssertGreaterThan(c.staleRowCountForTesting, 0, "nothing was left to measure")
        c.widthCatchUpDelay = 0.05
        whileCollapsed(c) {
            c.catchUpWidth()
            XCTAssertGreaterThan(c.staleRowCountForTesting, 0, "measured with no width")
        }
        for _ in 0..<40 where c.staleRowCountForTesting > 0 { settle(0.05) }
        XCTAssertEqual(c.staleRowCountForTesting, 0)
        XCTAssertEqual(try onScreenY(c, row: "comment:c40"), 0, accuracy: 2)
    }

    /// A reply that lands while the pane is collapsed is followed when it
    /// opens again, as it would have been on screen.
    func test_replyThatLandsWhileThePaneIsCollapsedIsFollowedWhenItReopens() {
        let c = mount(MacItemThreadFixtures.model(comments: 0), height: 700)
        XCTAssertTrue(c.geometry.atBottom)
        XCTAssertFalse(c.geometry.scrollable)
        var model = MacItemThreadFixtures.model(comments: 1)
        model.comments[0] = MacItemThreadFixtures.comment(0, body: String(repeating: "A long reply. ", count: 400))
        model.loadedCommentCount = 0
        whileCollapsed(c) {
            c.update(factory: factory(model))
            c.update(factory: factory(model))
        }
        for _ in 0..<40 where !c.geometry.scrollable { settle(0.05) }
        XCTAssertTrue(c.geometry.scrollable)
        XCTAssertTrue(c.geometry.atBottom, "the reply is below the fold")
    }

    /// Comments that arrive with the opening load are not new replies: a
    /// reader at the foot of what was there keeps their place, however many
    /// updates came while the pane was collapsed.
    func test_loadThatLandsWhileThePaneIsCollapsedKeepsTheReadersPlace() throws {
        var model = MacItemThreadFixtures.model(comments: 30)
        model.loadedCommentCount = nil
        let c = mount(model)
        c.scrollToBottom()
        XCTAssertTrue(c.geometry.atBottom)
        let before = try onScreenY(c, row: "comment:c29")
        let loaded = MacItemThreadFixtures.model(comments: 35)
        var edited = loaded
        edited.comments[34] = MacItemThreadFixtures.comment(34, body: "Edited")
        whileCollapsed(c) {
            c.update(factory: factory(loaded))
            c.update(factory: factory(edited))
        }
        for _ in 0..<40 where c.rowIndex(of: "comment:c34") == nil { settle(0.05) }
        settle(0.2)
        XCTAssertNotNil(c.rowIndex(of: "comment:c34"))
        XCTAssertEqual(try onScreenY(c, row: "comment:c29"), before, accuracy: 2)
    }

    private func whileCollapsed(_ c: MacItemThreadController, _ work: () -> Void) {
        let size = c.view.frame.size
        c.view.setFrameSize(NSSize(width: 0, height: size.height))
        work()
        c.view.setFrameSize(size)
    }

    /// Once dismantled, the controller stops listening to its scroll view:
    /// scrolling what is left of it reports nothing.
    func test_tearDownStopsScrollReports() throws {
        let c = mount(MacItemThreadFixtures.model(comments: 30))
        c.tearDown()
        var reports = 0
        c.onGeometryChange = { _ in reports += 1 }
        bottomReports = []
        try scroll(c, toTopOf: "comment:c20")
        try scroll(c, toTopOf: "comment:c29")
        XCTAssertEqual(reports, 0)
        XCTAssertEqual(bottomReports, [])
    }

    func test_reportsBottomVisibility() throws {
        let c = mount(MacItemThreadFixtures.model(comments: 30))
        settle()
        bottomReports = []
        c.scrollToBottom()
        settle()
        XCTAssertEqual(bottomReports.last, true)
        try scroll(c, toTopOf: "comment:c2")
        XCTAssertEqual(bottomReports.last, false)
    }
}
#endif
