import Foundation
import MatronJournal
import MatronModels

/// Derives `QueuedReplyState` (MatronModels) from a conversation's
/// `queued_release` cards.

public enum ItemQueuedReplies {
    /// Derives the queue state of each of `itemID`'s replies (by comment id)
    /// from the origin conversation's `queued_release` cards and releases,
    /// oldest first. A delivered reply is absent — it reads as sent, which is
    /// what it is. Earliest release wins, as in `ChatViewModel`: the
    /// realistic double is a committed `send` followed by a boot reconcile's
    /// `expired`, and the send is what happened. Only bridge-authored rows
    /// (`agent:` senders) count — a card or release is the bridge's word
    /// about its own queue.
    public static func derive(rows: [JournalEvent], itemID: String) -> [String: QueuedReplyState] {
        struct Card { let commentID: String; let convoID: String; let seq: Int64; let sendOne: Bool }
        var cards: [String: Card] = [:] // prompt_id → card
        var released: [String: String] = [:] // prompt_id → first release action
        for row in rows where row.sender.hasPrefix("agent:") {
            let p = row.payload
            guard (p["kind"] as? String) == "queued_release", let promptID = p["prompt_id"] as? String else { continue }
            switch row.type {
            case JournalEventType.prompt:
                guard let item = p["item"] as? [String: Any], (item["item_id"] as? String) == itemID,
                      let commentID = item["comment_id"] as? String, !commentID.isEmpty else { continue }
                let actions = (p["actions"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }
                cards[promptID] = Card(commentID: commentID, convoID: row.convoID, seq: row.seq,
                                       sendOne: actions.contains("send_one"))
            case JournalEventType.promptReply:
                guard let action = p["action"] as? String, released[promptID] == nil else { continue }
                released[promptID] = action
            default:
                continue
            }
        }
        var out: [String: QueuedReplyState] = [:]
        for (promptID, card) in cards {
            switch released[promptID] {
            case nil: out[card.commentID] = .queued(convoID: card.convoID, targetSeq: card.seq, offersSendOne: card.sendOne)
            case "cancel": out[card.commentID] = .cancelled
            case "expired": out[card.commentID] = .notDelivered
            default: continue // send / send_one: delivered
            }
        }
        return out
    }

    /// The replies (by comment id) whose live card can be edited from the
    /// thread: the bridge holds the reply (`edit`) while its text is edited
    /// in the reply box, and sending the edit cancels the original (which
    /// withdraws it) before the edited reply goes as a new comment. The
    /// card says so with `edit: {mode: "resend"}`.
    public static func editable(rows: [JournalEvent], itemID: String) -> Set<String> {
        var cards: [String: String] = [:] // prompt_id → comment id
        var released: Set<String> = []
        for row in rows where row.sender.hasPrefix("agent:") {
            let p = row.payload
            guard (p["kind"] as? String) == "queued_release", let promptID = p["prompt_id"] as? String else { continue }
            switch row.type {
            case JournalEventType.prompt:
                guard let item = p["item"] as? [String: Any], (item["item_id"] as? String) == itemID,
                      let commentID = item["comment_id"] as? String, !commentID.isEmpty,
                      ((p["edit"] as? [String: Any])?["mode"] as? String) == "resend" else { continue }
                cards[promptID] = commentID
            case JournalEventType.promptReply:
                released.insert(promptID)
            default:
                continue
            }
        }
        return Set(cards.filter { !released.contains($0.key) }.values)
    }

    /// `comments` without the cancelled replies an edit stands in for
    /// (`replaced`, by comment id). Only the user's own replies are ever
    /// left out, whatever a `replaces` names.
    public static func hidingReplaced(_ comments: [TrackerComment], replaced: Set<String>) -> [TrackerComment] {
        guard !replaced.isEmpty else { return comments }
        return comments.filter { !($0.author == .user && $0.kind == .comment && replaced.contains($0.id)) }
    }

    /// The card choices an edit from the thread sends.
    public static let editChoice = "edit"
    public static let editCancelChoice = "edit_cancel"

    /// The card choice a Send now taps: just this reply when the card can,
    /// otherwise the whole queue (which includes this reply).
    public static func sendNowChoice(offersSendOne: Bool) -> String { offersSendOne ? "send_one" : "send" }

    /// The card choice a Cancel taps. The bridge's `cancel` always withdraws
    /// just the card's own message, whatever else is queued behind it.
    public static let cancelChoice = "cancel"
}

/// The origin conversation's `queued_release` cards and releases, live.
public protocol QueuedRepliesReading: Sendable {
    func queuedReleaseEventsStream(convoID: String) -> AsyncStream<[JournalEvent]>
}

extension JournalStore: QueuedRepliesReading {}

/// Keeps the origin conversation's events reaching this device while an
/// item thread is open (`JournalSyncEngine.followConversation`). On "For
/// you only" the socket carries a conversation's queued cards only while
/// it is viewed; without this the thread never sees the card, so it can't
/// offer Send now.
public protocol QueuedRepliesFollowing: Sendable {
    /// Returns whether `token` now holds `convoID`; only then is it let go.
    func followConversation(_ token: UUID, convoID: String) async -> Bool
    func unfollowConversation(_ token: UUID) async
}

extension JournalSyncEngine: QueuedRepliesFollowing {}

/// One item thread's hold on its origin conversation. Follows and leaves
/// run one after another, so a leave never overtakes the follow it undoes,
/// and only a token the engine took is let go. Following the conversation
/// already held changes nothing, so the thread can ask again whenever it
/// re-reads the item: a hold refused earlier (on "Everything", or while
/// the conversation was the Coordinator's) is taken once it is needed.
@MainActor
final class OriginConversationFollow {
    private let follower: any QueuedRepliesFollowing
    private var chain: Task<Void, Never>?
    private var held: (token: UUID, convoID: String)?

    init(_ follower: any QueuedRepliesFollowing) { self.follower = follower }

    /// Follows `convoID` in place of whatever was followed before; `nil`
    /// or an empty id (an item with no origin here) lets go.
    func follow(_ convoID: String?) {
        let previous = chain
        chain = Task { @MainActor in
            await previous?.value
            let wanted = convoID.flatMap { $0.isEmpty ? nil : $0 }
            if let held = self.held, held.convoID == wanted { return }
            if let held = self.held {
                self.held = nil
                await self.follower.unfollowConversation(held.token)
            }
            guard let wanted else { return }
            let token = UUID()
            if await self.follower.followConversation(token, convoID: wanted) { self.held = (token, wanted) }
        }
    }
}

/// Answers a queued card — the same `prompt_reply` a tap on the card in the
/// conversation sends, so the bridge's router (and its provenance checks by
/// the card's seq) handles it exactly as it does there.
public protocol QueuedReplySending: Sendable {
    func sendQueuedRelease(convoID: String, targetSeq: Int64, choice: String) async throws
}

extension JournalSyncEngine: QueuedReplySending {
    public func sendQueuedRelease(convoID: String, targetSeq: Int64, choice: String) async throws {
        try await sendOp(.promptReply(convoID: convoID, targetSeq: targetSeq, choice: choice, text: nil))
    }
}
