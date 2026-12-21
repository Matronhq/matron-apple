#if os(macOS)
import XCTest
import AppKit
@testable import MatronDesignSystem

@MainActor final class MessageSelectionVirtualisedTests: XCTestCase {
    final class Target: CrossSelectionTarget {
        let selectionItemID: String?
        let storageLength: Int
        var frameInWindow: NSRect
        var range: NSRange?
        init(_ id: String, length: Int, y: CGFloat) { selectionItemID = id; storageLength = length; frameInWindow = NSRect(x: 0, y: y, width: 100, height: 20) }
        var index = 2
        func characterIndex(atWindowPoint point: NSPoint) -> Int { index }
        func setCrossSelection(_ range: NSRange?) { self.range = range }
        func crossSelectionMarkdown() -> String { "live-\(selectionItemID!)" }
    }

    private func controller() -> MessageSelectionController {
        let c = MessageSelectionController()
        c.orderedIDs = ["a", "b", "c", "d"]
        c.contentProvider = { id in (NSAttributedString(string: "text-\(id)"), "src-\(id)") }
        return c
    }

    func test_unmountedMiddleRowsCopyFromProvider() {
        let c = controller()
        let a = Target("a", length: 6, y: 100), d = Target("d", length: 6, y: 0)
        c.register(a); c.register(d)
        XCTAssertTrue(c.beginCrossMessage(anchorID: "a", charIndex: 2))
        c.hitTester = { _, _ in d }
        c.extend(toWindowPoint: .zero, window: nil)
        let spans = c.selectedSpans()
        XCTAssertEqual(spans.map(\.id), ["a", "b", "c", "d"])
        XCTAssertEqual(spans[1].text, "src-b")          // full span of an unmounted row = verbatim source
        XCTAssertEqual(spans[2].text, "src-c")
        XCTAssertEqual(spans[0].text, "live-a")
    }

    func test_registeringMidSelectionReceivesItsSpan() {
        let c = controller()
        let a = Target("a", length: 6, y: 100), d = Target("d", length: 6, y: 0)
        c.register(a); c.register(d)
        c.beginCrossMessage(anchorID: "a", charIndex: 2)
        c.hitTester = { _, _ in d }
        c.extend(toWindowPoint: .zero, window: nil)
        let b = Target("b", length: 9, y: 60)
        c.register(b)                                    // scrolled into view by autoscroll
        XCTAssertEqual(b.range, NSRange(location: 0, length: 9))
    }

    /// Review gap 7f: the ANCHOR row scrolls out mid-selection and back in
    /// (a new view registers for it): it gets its PARTIAL range — press
    /// point to end when dragging down — not the full row.
    func test_reregisteredAnchorRowReceivesItsPartialSpan() {
        let c = controller()
        let a = Target("a", length: 6, y: 100), d = Target("d", length: 6, y: 0)
        c.register(a); c.register(d)
        XCTAssertTrue(c.beginCrossMessage(anchorID: "a", charIndex: 2))
        c.hitTester = { _, _ in d }
        c.extend(toWindowPoint: .zero, window: nil)
        XCTAssertEqual(a.range, NSRange(location: 2, length: 4))
        c.unregister(a)                                  // anchor scrolled away
        let remounted = Target("a", length: 6, y: 100)
        c.register(remounted)                            // …and back, in a recycled view
        XCTAssertEqual(remounted.range, NSRange(location: 2, length: 4))
        XCTAssertEqual(c.selectedSpans().first?.text, "live-a")
    }

    func test_partialSpanOfUnmountedEndReconstructsMarkdown() {
        let c = controller()
        let d = Target("d", length: 6, y: 0)
        c.register(d)
        c.beginCrossMessage(anchorID: "d", charIndex: 3)
        let a = Target("a", length: 6, y: 100)
        c.register(a)
        c.hitTester = { _, _ in a }
        c.extend(toWindowPoint: .zero, window: nil)
        c.unregister(d)                                  // anchor scrolled away
        XCTAssertEqual(c.selectedSpans().last?.text, "tex")   // anchor at 3, dragging up → partial (0,3) of the unmounted anchor, reconstructed from the provider's attributed string
    }

    /// An unmounted row that HAS text but none of it selected (the pointer
    /// sat in the gap above it) reports `""`, as a mounted one does: `nil`
    /// would say it has no text at all, and a captioned image would then
    /// copy as its bare marker.
    func test_unmountedEndWithNothingSelectedIsEmptyNotNil() {
        let c = controller()
        let a = Target("a", length: 6, y: 100), d = Target("d", length: 6, y: 0)
        c.register(a); c.register(d)
        XCTAssertTrue(c.beginCrossMessage(anchorID: "a", charIndex: 2))
        d.index = 0                                      // head at the very start of d
        c.hitTester = { _, _ in d }
        c.extend(toWindowPoint: .zero, window: nil)
        c.unregister(d)                                  // d scrolls out
        XCTAssertEqual(c.selectedSpans().last, SelectedSpan(id: "d", text: ""))
    }

    /// A fully selected unmounted row whose text grows after the selection
    /// was made (a tracker link's title arriving) still copies whole.
    func test_unmountedRowThatGrowsStillCopiesWhole() {
        let c = controller()
        let a = Target("a", length: 6, y: 100), d = Target("d", length: 6, y: 0)
        c.register(a); c.register(d)
        XCTAssertTrue(c.beginCrossMessage(anchorID: "a", charIndex: 2))
        c.hitTester = { _, _ in d }
        c.extend(toWindowPoint: .zero, window: nil)
        c.finish()
        c.contentProvider = { id in (NSAttributedString(string: "text-\(id) and a title"), "src-\(id)") }
        XCTAssertEqual(c.selectedSpans()[1].text, "src-b")
        c.clear()
    }

    /// A text view that appears inside a finished selection (a voice note's
    /// words arriving: the row order gains their id) is selected too.
    func test_idAddedInsideAFinishedSelectionIsSelected() {
        let c = controller()
        c.contentProvider = nil
        let a = Target("a", length: 6, y: 100), d = Target("d", length: 6, y: 0)
        c.register(a); c.register(d)
        XCTAssertTrue(c.beginCrossMessage(anchorID: "a", charIndex: 2))
        c.hitTester = { _, _ in d }
        c.extend(toWindowPoint: .zero, window: nil)
        c.finish()
        c.orderedIDs = ["a", "b", "c:words", "c", "d"]
        XCTAssertTrue(c.hasSelection)
        let words = Target("c:words", length: 9, y: 40)
        c.register(words)
        XCTAssertEqual(words.range, NSRange(location: 0, length: 9))
        XCTAssertEqual(c.selectedSpans().map(\.id), ["a", "b", "c:words", "c", "d"])
        XCTAssertEqual(c.selectedSpans()[2].text, "live-c:words")
        c.clear()
    }

    /// The menus copy the snapshot taken when the selection was finished.
    /// Text that joins the selection afterwards is in it too.
    func test_textJoiningAFinishedSelectionReachesTheMenuSnapshot() async {
        let c = controller()
        c.contentProvider = nil
        c.transcriptProvider = { [unowned c] in
            let texts = c.selectedSpans().compactMap(\.text)
            return SelectionTranscript(text: texts.joined(separator: ","), messageCount: texts.count)
        }
        let a = Target("a", length: 6, y: 100), d = Target("d", length: 6, y: 0)
        c.register(a); c.register(d)
        XCTAssertTrue(c.beginCrossMessage(anchorID: "a", charIndex: 2))
        c.hitTester = { _, _ in d }
        c.extend(toWindowPoint: .zero, window: nil)
        c.finish()
        XCTAssertEqual(c.finishedTranscript?.text, "live-a,live-d")
        c.orderedIDs = ["a", "b", "c:words", "c", "d"]
        let words = Target("c:words", length: 9, y: 40)
        c.register(words)
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
        XCTAssertEqual(c.finishedTranscript?.text, "live-a,live-c:words,live-d")
        c.clear()
    }

    /// A selected row that registers again with text of another length
    /// (its text grew while it was away) changes what the selection holds:
    /// the menu snapshot is taken again.
    func test_aRowBackWithLongerTextReachesTheMenuSnapshot() async {
        let c = controller()
        var taken = 0
        c.transcriptProvider = { taken += 1; return SelectionTranscript(text: "t\(taken)", messageCount: 1) }
        let a = Target("a", length: 6, y: 100), d = Target("d", length: 6, y: 0)
        c.register(a); c.register(d)
        XCTAssertTrue(c.beginCrossMessage(anchorID: "a", charIndex: 2))
        c.hitTester = { _, _ in d }
        c.extend(toWindowPoint: .zero, window: nil)
        c.finish()
        XCTAssertEqual(taken, 1)
        c.register(Target("b", length: 9, y: 60))        // stored from the provider's 6 characters; now 9
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
        XCTAssertEqual(taken, 2)
        c.register(Target("b", length: 9, y: 60))        // same range again: nothing new
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
        XCTAssertEqual(taken, 2)
        c.clear()
    }
}
#endif
