import Foundation
import MatronModels
import MatronJournal

/// The store reads behind the item detail's context block:
/// the item's mission and its owner conversation, both followed live. A
/// slice, like `ItemsStoreReading`, so tests fake it; conformance for the
/// real store is declared here since `MatronJournal` cannot import this
/// module.
public protocol ItemContextReading: Sendable {
    func missionStream(id: String) -> AsyncStream<Mission?>
    /// Whether this device has the conversation (the gate on the owner
    /// row's tap) and its `"<box> · <title>"` label.
    func conversationOriginStream(id: String) -> AsyncStream<JournalStore.ConversationOrigin>
    /// Which of `ids` this device has a conversation row for, followed
    /// live: the gate on a comment caption's conversation tap, as
    /// `conversationOriginStream` is the gate on the owner row's.
    func knownConversationIDsStream(among ids: Set<String>) -> AsyncStream<Set<String>>
    /// One conversation's session state (`"running"` while its agent is
    /// mid-turn), followed live. An item's `working` state is derived by
    /// the journal when the item is read, so the item detail re-reads the
    /// item each time its owner conversation's state changes here.
    func sessionStateStream(convoID: String) -> AsyncStream<String>
    /// One conversation's coloured session tag (box letter and session
    /// short), for the owner pill — the same tag the chat list draws.
    /// Read again each time the owner's origin changes.
    func sessionTag(convoID: String) -> SessionTagInputs?
    /// Live box names and tag letters: the owner pill's tag is re-derived
    /// on each, so a box renamed or re-lettered while the item is open
    /// shows at once.
    func agentRosterStream() -> AsyncStream<(names: [Int64: String], tagChars: [Int64: String])>
}

public extension ItemContextReading {
    /// A store that cannot say knows none, so no caption offers a tap.
    func knownConversationIDsStream(among ids: Set<String>) -> AsyncStream<Set<String>> {
        AsyncStream { $0.yield([]); $0.finish() }
    }

    /// A store that cannot say never reports a change.
    func sessionStateStream(convoID: String) -> AsyncStream<String> {
        AsyncStream { $0.finish() }
    }

    /// A store that cannot say has no tag: the pill falls back to the
    /// short in the journal's title, if any.
    func sessionTag(convoID: String) -> SessionTagInputs? { nil }

    /// A store that cannot say never reports a roster change.
    func agentRosterStream() -> AsyncStream<(names: [Int64: String], tagChars: [Int64: String])> {
        AsyncStream { $0.finish() }
    }
}

extension JournalStore: ItemContextReading {}

/// Says whether a conversation's stored session state is kept current on
/// this device (`JournalSyncEngine.followsSessionStateLive`). The item
/// detail checks the journal's `working` against that state only when it is.
public protocol SessionStateLiveness: Sendable {
    func followsSessionStateLive(convoID: String) async -> Bool
}

extension JournalSyncEngine: SessionStateLiveness {}
