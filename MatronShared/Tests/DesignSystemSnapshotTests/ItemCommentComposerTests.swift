import XCTest
import SwiftUI
@testable import MatronDesignSystem

/// Pins `ItemCommentComposer.canSubmit(_:hasAttachments:)` — the single
/// predicate shared by the send button's enabled state and plain Return's send
/// decision. Mirrors `ComposerViewModel.canSend`: all-whitespace can't send,
/// a staged attachment on its own can.
final class ItemCommentComposerTests: XCTestCase {
    func test_canSubmit_false_forEmptyDraft() {
        XCTAssertFalse(ItemCommentComposer.canSubmit(""))
    }

    func test_canSubmit_false_forWhitespaceOnlyDraft() {
        XCTAssertFalse(ItemCommentComposer.canSubmit("   \n\t  "))
    }

    func test_canSubmit_true_forNonBlankDraft() {
        XCTAssertTrue(ItemCommentComposer.canSubmit("fix the tests"))
    }

    func test_canSubmit_true_whenSurroundedByWhitespace() {
        // Trimmed, not rejected outright — matches `ComposerViewModel`'s
        // own predicate (leading/trailing whitespace around real content
        // is still a sendable message).
        XCTAssertTrue(ItemCommentComposer.canSubmit("  hi  "))
    }

    func test_canSubmit_true_forAStagedAttachmentWithNoText() {
        XCTAssertTrue(ItemCommentComposer.canSubmit("", hasAttachments: true))
        XCTAssertTrue(ItemCommentComposer.canSubmit("  \n ", hasAttachments: true))
    }

    func test_canSubmit_true_forTextAndAttachments() {
        XCTAssertTrue(ItemCommentComposer.canSubmit("see attached", hasAttachments: true))
    }

    /// A recording note is something to send on its own: send is live
    /// with nothing typed, and it is the one send for text and note alike.
    @MainActor
    func test_isSendable_whileANoteRecords_evenWithNothingTyped() {
        let recording = ItemCommentRecording(start: Date(), onCancel: {}, microphone: AnyView(EmptyView()))
        XCTAssertTrue(ItemCommentComposer.isSendable("", hasAttachments: false, recording: recording))
        XCTAssertTrue(ItemCommentComposer.isSendable("pasted text", hasAttachments: true, recording: recording))
    }

    /// While the microphone starts, send holds, so the text can't go
    /// without the note that is about to record.
    @MainActor
    func test_isSendable_false_whileTheMicStarts() {
        let recording = ItemCommentRecording(start: nil, onCancel: {}, microphone: AnyView(EmptyView()))
        XCTAssertFalse(ItemCommentComposer.isSendable("pasted text", hasAttachments: true, recording: recording))
    }

    func test_isSendable_withNoNote_isCanSubmit() {
        XCTAssertFalse(ItemCommentComposer.isSendable(" ", hasAttachments: false, recording: nil))
        XCTAssertTrue(ItemCommentComposer.isSendable("hi", hasAttachments: false, recording: nil))
        XCTAssertTrue(ItemCommentComposer.isSendable("", hasAttachments: true, recording: nil))
    }
}
