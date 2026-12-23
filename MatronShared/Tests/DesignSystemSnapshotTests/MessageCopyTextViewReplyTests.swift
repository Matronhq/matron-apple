#if os(macOS)
import AppKit
import XCTest
@testable import MatronDesignSystem

/// Reply with a quote from a Mac message's own menu: "Reply" leads the
/// right-click menu when the timeline offers it, quoting the selected
/// passage, or the whole message with no selection.
@MainActor
final class MessageCopyTextViewReplyTests: XCTestCase {
    private final class KeyableWindow: NSWindow {
        override var canBecomeKey: Bool { true }
    }

    private var window: NSWindow!
    private var textView: MessageCopyTextView!

    override func setUp() {
        super.setUp()
        textView = MessageCopyTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 60))
        textView.isEditable = false
        textView.isSelectable = true
        textView.markdownSource = "The build is **ready** now."
        textView.textStorage?.setAttributedString(MarkdownAttributed.attributedString(for: "The build is **ready** now."))
        window = KeyableWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 60),
                               styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = textView
    }

    override func tearDown() {
        window.contentView = nil
        window = nil
        super.tearDown()
    }

    private func rightClick(at point: NSPoint = NSPoint(x: 5, y: 5)) -> NSEvent {
        NSEvent.mouseEvent(with: .rightMouseDown, location: point, modifierFlags: [],
                           timestamp: 0, windowNumber: window.windowNumber, context: nil,
                           eventNumber: 0, clickCount: 1, pressure: 1)!
    }

    func testNoReplyWithoutTheTimelinesAction() {
        XCTAssertFalse((textView.menu(for: rightClick())?.items ?? []).contains { $0.title == "Reply" })
    }

    func testReplyLeadsTheMenuAndQuotesTheWholeMessageWithoutASelection() throws {
        var heard: [String?] = []
        textView.onReply = { heard.append($0) }
        let menu = try XCTUnwrap(textView.menu(for: rightClick()))
        let item = try XCTUnwrap(menu.items.first)
        XCTAssertEqual(item.title, "Reply")
        textView.replyWithQuote(item)
        XCTAssertEqual(heard, [nil])
    }

    func testReplyQuotesTheSelectedPassage() throws {
        var heard: [String?] = []
        textView.onReply = { heard.append($0) }
        textView.setSelectedRange(NSRange(location: 4, length: 5))
        // A right-click inside the selection, as a user makes it.
        let layout = try XCTUnwrap(textView.layoutManager), container = try XCTUnwrap(textView.textContainer)
        let glyphs = layout.glyphRange(forCharacterRange: NSRange(location: 6, length: 1), actualCharacterRange: nil)
        let rect = layout.boundingRect(forGlyphRange: glyphs, in: container)
        let inView = NSPoint(x: rect.midX + textView.textContainerOrigin.x, y: rect.midY + textView.textContainerOrigin.y)
        let item = try XCTUnwrap(textView.menu(for: rightClick(at: textView.convert(inView, to: nil)))?.items.first)
        textView.replyWithQuote(item)
        XCTAssertEqual(heard, ["build"])
        XCTAssertEqual(textView.selectedRange().length, 0, "the selection goes once it is quoted")
    }
}
#endif
