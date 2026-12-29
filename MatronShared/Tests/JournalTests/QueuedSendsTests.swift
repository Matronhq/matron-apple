import XCTest
import Foundation
import MatronModels
@testable import MatronJournal

/// `QueuedSends` is what a host asks before letting the process sleep and
/// before telling the user something is still waiting: it has to see every
/// queue, and nothing that only the user can move.
final class QueuedSendsTests: XCTestCase {
    private func seededStore() throws -> JournalStore {
        let store = try JournalStore(databaseURL: nil, ownSender: "user:alice")
        try store.applyColdSnapshot([ConvoSummaryDTO(id: "c1", title: "", sessionState: "running",
                                                     lastSeq: 0, snippet: "", createdAt: 0)], headSeq: 0)
        return store
    }

    /// No socket is ever offered, so whatever is queued stays queued.
    private func makeQueue(store: JournalStore) -> (QueuedSends, JournalSyncEngine) {
        let engine = JournalSyncEngine(api: JournalAPI(serverURL: URL(string: "https://x")!), store: store,
                                       connector: FakeConnector([]), token: "t", ownSender: "user:alice", search: nil,
                                       backoffBaseSeconds: 0.01, pathMonitorFactory: FakePathMonitors().factory)
        return (QueuedSends(engine: engine, store: store), engine)
    }

    private func comment(_ localID: String, at: Int64 = 1) -> ItemOutboxRecord {
        ItemOutboxRecord(localID: localID, itemID: "i1", op: "comment", payloadJSON: "{}", createdAt: at,
                         attempts: 0, lastError: nil)
    }

    func testNothingQueued() async throws {
        let (queue, _) = makeQueue(store: try seededStore())
        let snapshot = await queue.snapshot()
        XCTAssertEqual(snapshot, .empty)
        let pending = await queue.hasPending
        XCTAssertFalse(pending)
    }

    func testAQueuedMessageIsPending() async throws {
        let (queue, engine) = makeQueue(store: try seededStore())
        try await engine.sendMessage(convoID: "c1", body: "hi", localID: "L1")
        let snapshot = await queue.snapshot()
        XCTAssertEqual(snapshot, QueuedSends.Snapshot(pending: true, count: 1))
    }

    /// The item outbox is not the engine's: the chat outbox being empty
    /// must not read as "nothing to send".
    func testAQueuedItemReplyIsPendingWithTheChatOutboxEmpty() async throws {
        let store = try seededStore()
        let (queue, engine) = makeQueue(store: store)
        try store.itemOutboxInsert(comment("R1"))
        let enginePending = await engine.hasPendingOutbox
        XCTAssertFalse(enginePending)
        let snapshot = await queue.snapshot()
        XCTAssertEqual(snapshot, QueuedSends.Snapshot(pending: true, count: 1))
    }

    func testBothQueuesAreCounted() async throws {
        let store = try seededStore()
        let (queue, engine) = makeQueue(store: store)
        try await engine.sendMessage(convoID: "c1", body: "hi", localID: "L1")
        try store.itemOutboxInsert([comment("R1", at: 1), comment("R2", at: 2)])
        let snapshot = await queue.snapshot()
        XCTAssertEqual(snapshot, QueuedSends.Snapshot(pending: true, count: 3))
    }

    /// A reply the journal refused waits for Retry or Discard, not for a
    /// connection: it holds nothing awake and is not announced as waiting.
    func testARefusedItemReplyIsNotPending() async throws {
        let store = try seededStore()
        let (queue, _) = makeQueue(store: store)
        try store.itemOutboxInsert(comment("R1"))
        try store.itemOutboxReject(localID: "R1", reason: "refused", holdingLaterPartsWith: "held", at: 5)
        let snapshot = await queue.snapshot()
        XCTAssertEqual(snapshot, .empty)
    }
}
