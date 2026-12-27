#if os(macOS)
import XCTest
import AppKit
import SwiftUI
import MatronDesignSystem
import MatronModels
@testable import MatronMac

/// The cross-card selection over the native item thread, through the real
/// controller in a window, and the SwiftUI face that hosts it.
@MainActor
final class MacItemThreadSelectionTests: XCTestCase {
    private var window: NSWindow!
    private let selection = MessageSelectionController()

    override func tearDown() {
        window?.close()
        window = nil
        super.tearDown()
    }

    private func detail(_ model: ItemDetailView.Model) -> ItemDetailView {
        ItemDetailView(model: model, draft: ItemReplyDraft(get: { "" }, set: { _ in }), image: { _ in nil },
                       onOpenAttachment: { _ in }, onOpenLink: { _ in }, onOpenConversation: { _ in },
                       onSubmit: {}, onAttach: {}, onVoiceNote: {}, onClose: { _ in })
    }

    private func factory(_ model: ItemDetailView.Model) -> MacItemPieceFactory {
        MacItemPieceFactory(detail: detail(model), environment: MacItemThreadEnvironment(), selection: selection)
    }

    private func makeWindow(width: CGFloat = 600, height: CGFloat = 500) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        return window
    }

    private func mount(_ model: ItemDetailView.Model) -> MacItemThreadController {
        let controller = MacItemThreadController(factory: factory(model))
        window = makeWindow()
        window.contentViewController = controller
        window.setContentSize(NSSize(width: 600, height: 500))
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

    /// Selects from the item body's first character to the middle of a
    /// comment, scrolling there first as a drag does.
    /// - Returns: what the drag landed on, for a failure to say why.
    private func drag(fromBodyOf model: ItemDetailView.Model, toMiddleOf commentID: String,
                      in c: MacItemThreadController) throws -> String {
        XCTAssertTrue(selection.beginCrossMessage(anchorID: ItemDetailView.bodySelectionID(for: model.item.id), charIndex: 0))
        let index = try XCTUnwrap(c.rowIndex(of: "comment:" + commentID))
        // Cards measured as they mount on the way move the comment down, so
        // scroll again until its row stays put: a point taken from a row
        // still moving lands on the card above it.
        var rowTop: CGFloat = -1
        for _ in 0..<6 where c.tableView.rect(ofRow: index).minY != rowTop {
            rowTop = c.tableView.rect(ofRow: index).minY
            c.scrollView.contentView.scroll(to: NSPoint(x: 0, y: rowTop))
            c.scrollView.reflectScrolledClipView(c.scrollView.contentView)
            settle()
        }
        c.tableView.layoutSubtreeIfNeeded()
        // Cards scrolled in can show for a moment with zero-sized bodies,
        // until the thread measures them. A point taken then misses every
        // view and goes to the nearest target, which on a slow runner was
        // comment 29.
        func card() -> MacItemCardCell? {
            c.tableView.view(atColumn: 0, row: index, makeIfNecessary: false) as? MacItemCardCell
        }
        let deadline = Date().addingTimeInterval(2)
        while (card()?.visibleBodies.first?.bounds.height ?? 0) == 0, Date() < deadline { settle() }
        let cell = try XCTUnwrap(card())
        let body = try XCTUnwrap(cell.visibleBodies.first)
        XCTAssertGreaterThan(body.bounds.height, 0, "\(commentID)'s body was never laid out")
        let frame = body.convert(body.bounds, to: nil)
        let point = NSPoint(x: frame.midX, y: frame.midY)
        let hit = selection.hitTester(point, window)
        let others = c.tableView.subviews.compactMap { rowView -> String? in
            guard let card = (rowView as? NSTableRowView)?.view(atColumn: 0) as? MacItemCardCell else { return nil }
            let ids = card.visibleBodies.map { "\($0.itemID ?? "nil")@\($0.convert($0.bounds, to: nil))" }
            return "\(card.rowID): \(ids)"
        }
        let landing = "body \(body.itemID ?? "nil") in cell \(cell.rowID), point \(point), "
            + "hit \(hit?.selectionItemID ?? "nil"), window \(window.contentView?.bounds ?? .zero), cards \(others)"
        selection.extend(toWindowPoint: point, window: window)
        selection.finish()
        return landing
    }

    /// From the body's first character to the middle of comment 30, with
    /// the body and most comments between scrolled off and unmounted: the
    /// copy is every card between, whole and in order, under who wrote it
    /// and when, then the part of comment 30 above the pointer.
    func test_dragAcrossUnmountedCardsCopiesTranscript() throws {
        let model = MacItemThreadFixtures.model(comments: 40)
        let c = mount(model)
        let landing = try drag(fromBodyOf: model, toMiddleOf: "c30", in: c)

        let spans = selection.selectedSpans()
        XCTAssertEqual(spans.first?.id, ItemDetailView.bodySelectionID(for: model.item.id))
        XCTAssertEqual(spans.last?.id, "c30", landing)

        // Written out here from the model, not asked of `transcript` with
        // the selection's own spans: that is what the copy does itself.
        func entry(_ comment: TrackerComment) -> TranscriptEntry {
            TranscriptEntry(timestamp: comment.createdAt, name: comment.author == .user ? "Me" : "Agent", text: comment.body)
        }
        let whole = [TranscriptEntry(timestamp: model.item.createdAt, name: "Agent", text: model.item.body)]
            + model.comments[0..<30].map(entry)
        let copied = try XCTUnwrap(selection.transcriptProvider?())
        let expected = TranscriptFormatter.format(whole) + "\n"
        XCTAssertTrue(copied.text.hasPrefix(expected), "\(copied.text.commonPrefix(with: expected).suffix(120))")
        XCTAssertEqual(copied.messageCount, 32)
        let last = copied.text.dropFirst(expected.count)
        let lastWhole = TranscriptFormatter.format([entry(model.comments[30])])
        XCTAssertTrue(last.contains("Me: Comment 30. **Done.**"), "\(last)")
        XCTAssertLessThan(last.count, lastWhole.count, "only the part above the pointer is selected")
    }

    /// A card off screen whose text goes round an inline picture has one
    /// text view per stretch of text when it is built, and none here: both
    /// stretches are still copied, as one entry, with its attachments.
    func test_dragAcrossAnUnmountedCardWithInlineAttachmentsCopiesAllItsText() throws {
        var model = MacItemThreadFixtures.model(comments: 30)
        model.comments[3] = MacItemThreadFixtures.comment(
            3, body: "Before the picture.\n\n![A login page](attachment:b1)\n\nAfter **the** picture.",
            attachments: [MacItemThreadFixtures.image("b1"),
                          TrackerAttachment(blobRef: "b2", mime: "text/plain", name: "log.txt", size: 10)])
        let c = mount(model)
        let landing = try drag(fromBodyOf: model, toMiddleOf: "c20", in: c)
        let row = try XCTUnwrap(c.rowIndex(of: "comment:c3"))
        XCTAssertNil(c.tableView.view(atColumn: 0, row: row, makeIfNecessary: false), "the card is built; the test proves nothing")

        let spans = selection.selectedSpans()
        XCTAssertEqual(spans.last?.id, "c20", landing)
        XCTAssertEqual(spans.map(\.id).filter { $0.hasPrefix("c3") }, ["c3", "c3#seg1"])
        let copied = try XCTUnwrap(selection.transcriptProvider?())
        let card = TranscriptFormatter.format([TranscriptEntry(
            timestamp: model.comments[3].createdAt, name: "Me",
            text: "Before the picture.\nAfter **the** picture.\n[Photo]\n[File: log.txt]")])
        XCTAssertTrue(copied.text.contains("\n" + card + "\n"), copied.text)
        XCTAssertEqual(copied.messageCount, 22)
    }

    func test_selectionOrderFollowsModel() {
        let c = mount(MacItemThreadFixtures.model(comments: 3))
        XCTAssertEqual(selection.orderedIDs, ["body:it_fx", "c0", "c1", "c2"])
        c.update(factory: factory(MacItemThreadFixtures.model(comments: 4)))
        settle()
        XCTAssertEqual(selection.orderedIDs, ["body:it_fx", "c0", "c1", "c2", "c3"])
    }

    /// The face: the table under the pinned resolve control, the composer
    /// under a divider, and the thread's selection cleared when it goes.
    func test_nativeThreadHostsTheTableAndComposer() throws {
        let host = NSHostingView(rootView: MacItemNativeThread(detail: detail(MacItemThreadFixtures.model(comments: 5))))
        window = makeWindow()
        window.contentView = host
        window.orderFront(nil)
        settle(0.2)
        let table = try XCTUnwrap(Self.find(in: host) { $0.accessibilityIdentifier() == "item.thread" })
        XCTAssertGreaterThan(table.frame.height, 0)
        // The composer: a text input below the table, outside it.
        let tableBottom = table.convert(table.visibleRect, to: nil).minY
        let input = Self.find(in: host) { view in
            (view is NSTextView || view is NSTextField) && !view.isDescendant(of: table)
                && view.convert(view.bounds, to: nil).maxY <= tableBottom + 1
        }
        XCTAssertNotNil(input, "the reply composer is drawn under the thread")
    }

    private static func find(in view: NSView, where match: (NSView) -> Bool) -> NSView? {
        if match(view) { return view }
        for sub in view.subviews { if let hit = find(in: sub, where: match) { return hit } }
        return nil
    }
}
#endif
