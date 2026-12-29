import Foundation

/// Everything this device still has queued to send for one account: the
/// chat outbox (whatever `JournalSyncEngine.hasPendingOutbox` covers) and
/// the item outbox (comments, answers and new items written offline).
///
/// A host reads it to decide whether to keep the process awake after the
/// app leaves the screen, whether a background wake has work to do, and
/// what to tell the user when something is still waiting.
public struct QueuedSends: Sendable {
    /// The queue at one moment.
    public struct Snapshot: Equatable, Sendable {
        /// Something is still waiting to go out.
        public var pending: Bool
        /// How many queued sends could be counted. May be 0 while `pending`
        /// is true: the engine can hold work that is not a countable row.
        public var count: Int

        public init(pending: Bool, count: Int) {
            self.pending = pending
            self.count = count
        }

        public static let empty = Snapshot(pending: false, count: 0)
    }

    private let engine: JournalSyncEngine
    private let store: JournalStore

    public init(engine: JournalSyncEngine, store: JournalStore) {
        self.engine = engine
        self.store = store
    }

    /// Sends refused by the journal are not counted: they wait for the
    /// user's Retry or Discard, not for a connection.
    public func snapshot() async -> Snapshot {
        let messages = (try? store.outboxPending().count) ?? 0
        let itemWrites = (try? store.itemOutboxPending().count) ?? 0
        let enginePending = await engine.hasPendingOutbox
        return Snapshot(pending: enginePending || messages > 0 || itemWrites > 0, count: messages + itemWrites)
    }

    public var hasPending: Bool {
        get async { await snapshot().pending }
    }
}
