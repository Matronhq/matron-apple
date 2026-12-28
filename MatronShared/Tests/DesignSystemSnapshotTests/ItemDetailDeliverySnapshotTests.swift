import SwiftUI
import XCTest
import MatronModels
@testable import MatronDesignSystem

/// Item thread fixes:
/// - an image with a journal-stamped size reserves its real box, so the
///   thread is laid out the same before and after the bytes arrive;
/// - a reply the agent hasn't got yet says so, with Send now — and
///   (2026-10-06) Cancel beside it, and Edit and resend once it's cancelled.
@MainActor
final class ItemDetailDeliverySnapshotTests: XCTestCase {
    private static let t0 = Date(timeIntervalSince1970: 1_770_000_000)

    private func imageThread(loaded: Bool, sized: Bool = true) -> some View {
        let item = TrackerItem(id: "it_1", num: 31, kind: .decision, awaiting: .user, title: "Header layout",
                               body: "Which header?", originConvoID: "c1", createdAt: Self.t0, updatedAt: Self.t0, commentCount: 2)
        let comments = [
            TrackerComment(id: "c1", itemID: "it_1", author: .agent, body: "Before and after:",
                           attachments: [TrackerAttachment(blobRef: "wide", mime: "image/png", name: "wide.png", size: 52_000,
                                                           width: sized ? 1600 : nil, height: sized ? 900 : nil),
                                         TrackerAttachment(blobRef: "tall", mime: "image/jpeg", name: "tall.jpg", size: 91_000,
                                                           width: sized ? 1179 : nil, height: sized ? 2556 : nil)],
                           createdAt: Self.t0.addingTimeInterval(60)),
            TrackerComment(id: "c2", itemID: "it_1", author: .user, body: "The first one.", createdAt: Self.t0.addingTimeInterval(120)),
        ]
        let model = ItemDetailView.Model(item: item, comments: comments, pending: [], availableResolutions: [.decided], isBusy: false)
        return ItemDetailView(model: model, draft: .constant(""),
                              image: { a in
                                  guard loaded, let px = a.pixelSize else { return nil }
                                  return Image(size: px, label: Text(a.name)) { ctx in
                                      ctx.fill(Path(CGRect(origin: .zero, size: px)), with: .color(a.blobRef == "wide" ? .teal : .orange))
                                  }
                              },
                              onOpenAttachment: { _ in }, onOpenLink: { _ in }, onOpenConversation: { _ in },
                              onSubmit: {}, onAttach: {}, onVoiceNote: {}, onClose: { _ in },
                              now: Self.t0.addingTimeInterval(600))
            .frame(width: 380, height: 900)
    }

    /// Placeholder and loaded image take the same box: the two snapshots
    /// differ only inside the image frames.
    func testSizedImagesReserveTheirBoxBeforeLoading() {
        assertVariants(of: imageThread(loaded: false), named: "ItemDetail_sizedImages_placeholder")
        assertVariants(of: imageThread(loaded: true), named: "ItemDetail_sizedImages_loaded")
        // Without a size (an older journal) the placeholder is the old
        // 280-pt square, and the thread moves when the image lands.
        assertVariants(of: imageThread(loaded: false, sized: false), named: "ItemDetail_unsizedImages_placeholder")
    }

    /// A reply that didn't send names the files it carries, so the person
    /// knows which ones are still waiting; one on its way just counts them.
    func testAFailedReplyNamesItsFiles() {
        let sending = ItemDetailView.PendingComment(id: "L1", body: "", attachmentCount: 2, attempts: 0, lastError: nil,
                                                    attachmentNames: ["a.csv", "b.csv"])
        XCTAssertEqual(ItemDetailView.pendingAttachmentsLine(sending), "2 attachments")
        let refused = ItemDetailView.PendingComment(id: "L1", body: "", attachmentCount: 2, attempts: 1,
                                                    lastError: "The journal refused this reply (error 400).", attachmentNames: ["a.csv", "b.csv"])
        XCTAssertEqual(ItemDetailView.pendingAttachmentsLine(refused), "2 attachments: a.csv, b.csv")
    }

    /// A reply still being delivered is waiting, whatever its last
    /// attempt said: only one the journal refused reads as failed.
    func testAReplyWithNoConnectionIsWaitingNotFailed() {
        let offline = ItemDetailView.PendingComment(id: "L1", body: "hi", attachmentCount: 1, attempts: 2,
                                                    lastError: "The Internet connection appears to be offline.",
                                                    attachmentNames: ["a.csv"], isWaiting: true)
        XCTAssertEqual(ItemDetailView.pendingState(offline), .queued)
        let fresh = ItemDetailView.PendingComment(id: "L2", body: "hi", attachmentCount: 0, attempts: 0, lastError: nil, isWaiting: true)
        XCTAssertEqual(ItemDetailView.pendingState(fresh), .sending)
        let refused = ItemDetailView.PendingComment(id: "L3", body: "hi", attachmentCount: 0, attempts: 1,
                                                    lastError: "The journal refused this reply (error 400).")
        XCTAssertEqual(ItemDetailView.pendingState(refused), .failed(reason: "The journal refused this reply (error 400)."))
    }

    /// A reply on its first attempt offers no Cancel (it may already have
    /// landed), unless its files are still uploading: nothing has been
    /// posted until they are.
    func testAReplyStillUploadingItsFilesCanBeCancelled() {
        let posting = ItemDetailView.PendingComment(id: "L1", body: "hi", attachmentCount: 0, attempts: 0, lastError: nil, isWaiting: true)
        XCTAssertFalse(ItemDetailView.offersPendingControls(posting))
        let uploading = ItemDetailView.PendingComment(id: "L2", body: "hi", attachmentCount: 1, attempts: 0, lastError: nil,
                                                      attachmentNames: ["clip.mov"], isWaiting: true, holdsFiles: true)
        XCTAssertEqual(ItemDetailView.pendingState(uploading), .sending)
        XCTAssertTrue(ItemDetailView.offersPendingControls(uploading))
        let waiting = ItemDetailView.PendingComment(id: "L3", body: "hi", attachmentCount: 0, attempts: 1, lastError: "offline", isWaiting: true)
        XCTAssertTrue(ItemDetailView.offersPendingControls(waiting))
    }

    func testQueuedRepliesSayTheyAreQueuedWithSendNow() {
        let item = TrackerItem(id: "it_2", num: 32, kind: .question, awaiting: .agent, title: "Ship tonight?",
                               body: "Ready to merge.", originConvoID: "c1", createdAt: Self.t0, updatedAt: Self.t0, commentCount: 5)
        let comments = [
            TrackerComment(id: "d1", itemID: "it_2", author: .user, body: "Yes, ship it.", createdAt: Self.t0.addingTimeInterval(60)),
            TrackerComment(id: "d2", itemID: "it_2", author: .user, body: "And deploy the journal first.", createdAt: Self.t0.addingTimeInterval(90)),
            TrackerComment(id: "d3", itemID: "it_2", author: .user, body: "Actually wait.", createdAt: Self.t0.addingTimeInterval(120)),
            TrackerComment(id: "d4", itemID: "it_2", author: .user, body: "Ignore that.", createdAt: Self.t0.addingTimeInterval(150)),
            TrackerComment(id: "d5", itemID: "it_2", author: .user, body: "Hold the deploy.", createdAt: Self.t0.addingTimeInterval(180)),
        ]
        let model = ItemDetailView.Model(
            item: item, comments: comments,
            pending: [.init(id: "L1", body: "Offline reply", attachmentCount: 0, attempts: 3, lastError: nil)],
            availableResolutions: [.answered], isBusy: false,
            queuedReplies: ["d2": .queued(convoID: "c1", targetSeq: 10, offersSendOne: true), "d3": .sending,
                            "d4": .cancelled, "d5": .cancelling])
        let view = ItemDetailView(model: model, draft: .constant(""), image: { _ in nil },
                                  onOpenAttachment: { _ in }, onOpenLink: { _ in }, onOpenConversation: { _ in },
                                  onSubmit: {}, onAttach: {}, onVoiceNote: {}, onClose: { _ in },
                                  now: Self.t0.addingTimeInterval(600),
                                  replyDelivery: .init(sendQueuedNow: { _ in }, cancelQueued: { _ in }, editAndResend: { _ in },
                                                       sendPendingNow: {}, cancelPending: { _ in }))
            .frame(width: 380, height: 1000)
        assertVariants(of: view, named: "ItemDetail_queuedReplies")
    }

    /// A queued reply whose card can be edited offers Edit beside Cancel and
    /// Send now; the one being edited says it is held, with Cancel edit.
    func testQueuedRepliesOfferEditAndShowTheOneBeingEdited() {
        let item = TrackerItem(id: "it_3", num: 33, kind: .question, awaiting: .agent, title: "Ship tonight?",
                               body: "Ready to merge.", originConvoID: "c1", createdAt: Self.t0, updatedAt: Self.t0, commentCount: 2)
        let comments = [
            TrackerComment(id: "e1", itemID: "it_3", author: .user, body: "Yes, ship it.", createdAt: Self.t0.addingTimeInterval(60)),
            TrackerComment(id: "e2", itemID: "it_3", author: .user, body: "And deploy the journal first.", createdAt: Self.t0.addingTimeInterval(90)),
        ]
        func view(editing: String?) -> AnyView {
            let model = ItemDetailView.Model(
                item: item, comments: comments, pending: [], availableResolutions: [.answered], isBusy: false,
                queuedReplies: ["e1": .queued(convoID: "c1", targetSeq: 10, offersSendOne: true),
                                "e2": .queued(convoID: "c1", targetSeq: 11, offersSendOne: true)],
                editableQueuedReplies: ["e1", "e2"], editingQueuedReplyID: editing)
            return AnyView(ItemDetailView(model: model, draft: .constant(editing == nil ? "" : "And deploy the journal and the bridge first."),
                                  image: { _ in nil },
                                  onOpenAttachment: { _ in }, onOpenLink: { _ in }, onOpenConversation: { _ in },
                                  onSubmit: {}, onAttach: {}, onVoiceNote: {}, onClose: { _ in },
                                  now: Self.t0.addingTimeInterval(600),
                                  replyDelivery: .init(sendQueuedNow: { _ in }, cancelQueued: { _ in }, editAndResend: { _ in },
                                                       sendPendingNow: {}, cancelPending: { _ in },
                                                       editQueued: { _ in }, cancelQueuedEdit: {}))
                .frame(width: 380, height: 700))
        }
        assertVariants(of: view(editing: nil), named: "ItemDetail_queuedReplies_edit")
        assertVariants(of: view(editing: "e2"), named: "ItemDetail_queuedReplies_editing")
    }
}
