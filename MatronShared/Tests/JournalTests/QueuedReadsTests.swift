import XCTest
import Foundation
import MatronModels
@testable import MatronJournal

/// Mark as Read with no connection: the conversation reads as read at
/// once, and its `read_marker` is kept until a socket can carry it.
final class QueuedReadsTests: XCTestCase {
    private actor RecordingWriter: UnreadMarksWriting {
        var calls: [(ids: [String], unread: Bool)] = []
        func setMarkedUnread(_ convoIDs: [String], unread: Bool) async throws -> [UnreadMarkChange] {
            calls.append((convoIDs, unread))
            return []
        }
    }

    /// `c1` has four events, all unread and none stored here.
    private func seededStore() throws -> JournalStore {
        let store = try makeTestStore(.queue)
        try store.applyColdSnapshot([
            ConvoSummaryDTO(id: "c1", title: "c1", sessionState: "done", lastSeq: 4, snippet: "", createdAt: 0),
            ConvoSummaryDTO(id: "c2", title: "c2", sessionState: "done", lastSeq: 4, snippet: "", createdAt: 0),
        ], headSeq: 4)
        return store
    }

    private func makeEngine(_ store: JournalStore, _ sockets: [FakeWebSocketConnection],
                            writer: any UnreadMarksWriting = RecordingWriter()) -> JournalSyncEngine {
        JournalSyncEngine(api: JournalAPI(serverURL: URL(string: "https://example.com")!), store: store,
                          connector: FakeConnector(sockets), token: "t", ownSender: "user:alice",
                          search: nil, backoffBaseSeconds: 0.01, unreadMarksWriter: writer)
    }

    private func readMarkers(_ socket: FakeWebSocketConnection) -> [[String: Any]] {
        socket.sent.compactMap { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any] }
            .filter { $0["op"] as? String == "read_marker" }
    }

    private func waitUntil(_ condition: () throws -> Bool) async throws {
        let deadline = Date().addingTimeInterval(5)
        while try !condition(), Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private let helloOK = #"{"kind":"control","op":"hello_ok","seq":4,"unread_marks":{"changes":[],"at":150}}"#

    // MARK: The queue

    func testAQueuedReadShowsAtOnceAndIsKeptAcrossARelaunch() async throws {
        let store = try seededStore()
        try store.refreshSummaries([ConvoSummaryDTO(id: "c1", title: "c1", sessionState: "done", lastSeq: 4,
                                                    snippet: "", createdAt: 0, unreadCount: 2)], adoptUnread: true)
        XCTAssertEqual(try store.conversation(id: "c1")?.displayUnreadCount, 2)
        let sync = UnreadMarksSync(store: store, writer: RecordingWriter())

        await sync.queueRead(["c1": 4])

        XCTAssertEqual(try store.conversation(id: "c1")?.displayUnreadCount, 0, "read now, not on reconnect")
        XCTAssertEqual(try store.queuedReads(), ["c1": 4])
        let relaunched = UnreadMarksSync(store: store, writer: RecordingWriter())
        let kept = await relaunched.queuedReadMarkers()
        XCTAssertEqual(kept, ["c1": 4])
    }

    /// A mirror reset in the middle of a session (a long gap offline ends
    /// in one) refetches everything, but the reads and archive choices
    /// still to be sent exist nowhere else.
    func testAMirrorResetKeepsQueuedReadsAndArchiveChoices() throws {
        let store = try seededStore()
        try store.setQueuedReads(["c1": 4])
        try store.setPendingArchiveWrites(["c2": true])

        try store.replaceMirror(with: [], headSeq: 0)

        XCTAssertNil(try store.conversation(id: "c1"), "the mirror itself is replaced")
        XCTAssertEqual(try store.queuedReads(), ["c1": 4])
        XCTAssertEqual(try store.pendingArchiveWrites(), ["c2": true])
    }

    /// Sign-out's wipe leaves nothing for the next account.
    func testAPlainWipeDropsQueuedReadsAndArchiveChoices() throws {
        let store = try seededStore()
        try store.setQueuedReads(["c1": 4])
        try store.setPendingArchiveWrites(["c2": true])

        try store.wipe()

        XCTAssertEqual(try store.queuedReads(), [:])
        XCTAssertEqual(try store.pendingArchiveWrites(), [:])
    }

    func testALaterReadReplacesAnEarlierOneAndNeverGoesBack() async throws {
        let store = try seededStore()
        let sync = UnreadMarksSync(store: store, writer: RecordingWriter())
        await sync.queueRead(["c1": 2])
        await sync.queueRead(["c1": 4])
        await sync.queueRead(["c1": 3])
        let queued = await sync.queuedReadMarkers()
        XCTAssertEqual(queued, ["c1": 4])
    }

    /// The last choice wins: marked unread after the read, the marker that
    /// would clear the mark is not sent.
    func testAMarkAsUnreadAfterAQueuedReadDropsIt() async throws {
        let store = try seededStore()
        let sync = UnreadMarksSync(store: store, writer: RecordingWriter())
        await sync.queueRead(["c1": 4, "c2": 4])
        await sync.setMarkedUnread(["c1"], unread: true)
        let queued = await sync.queuedReadMarkers()
        XCTAssertEqual(queued, ["c2": 4])
        XCTAssertEqual(try store.queuedReads(), ["c2": 4])
    }

    func testHandledDropsOnlyTheMarkerThatWasSent() async throws {
        let store = try seededStore()
        let sync = UnreadMarksSync(store: store, writer: RecordingWriter())
        await sync.queueRead(["c1": 2, "c2": 4])
        let sent = await sync.queuedReadMarkers()
        // Read further while those were going out.
        await sync.queueRead(["c1": 4])
        await sync.queuedReadMarkersHandled(sent)
        let queued = await sync.queuedReadMarkers()
        XCTAssertEqual(queued, ["c1": 4])
        XCTAssertEqual(try store.queuedReads(), ["c1": 4])
    }

    // MARK: The engine

    func testMarkReadWithNoConnectionIsSentWhenTheSocketIsUp() async throws {
        let socket = FakeWebSocketConnection()
        socket.serve(helloOK)
        let store = try seededStore()
        try store.refreshSummaries([ConvoSummaryDTO(id: "c1", title: "c1", sessionState: "done", lastSeq: 4,
                                                    snippet: "", createdAt: 0, unreadCount: 2)], adoptUnread: true)
        let engine = makeEngine(store, [socket])

        // Not connected yet.
        try await engine.markRead(["c1"])
        XCTAssertEqual(try store.conversation(id: "c1")?.displayUnreadCount, 0)
        XCTAssertEqual(try store.queuedReads(), ["c1": 4])
        XCTAssertTrue(readMarkers(socket).isEmpty)

        await engine.beginSync()
        try await engine.waitUntilReady()
        try await waitUntil { try store.queuedReads().isEmpty }
        let markers = readMarkers(socket)
        XCTAssertEqual(markers.count, 1)
        XCTAssertEqual(markers.first?["convo_id"] as? String, "c1")
        XCTAssertEqual((markers.first?["up_to_seq"] as? NSNumber)?.int64Value, 4)
        XCTAssertEqual(try store.queuedReads(), [:])
        await engine.endSync()
    }

    /// A marker is dropped only once the journal has handled it. A socket
    /// that dies first leaves it for the next one.
    func testAMarkerTheJournalDidNotConfirmIsSentAgainOnTheNextSocket() async throws {
        let first = FakeWebSocketConnection()
        first.serve(helloOK)
        // The journal never answers the ping that follows the marker.
        first.holdPings()
        let second = FakeWebSocketConnection()
        second.serve(helloOK)
        let store = try seededStore()
        try store.setQueuedReads(["c1": 4])
        let engine = makeEngine(store, [first, second])

        await engine.beginSync()
        try await waitUntil { !self.readMarkers(first).isEmpty }
        XCTAssertEqual(try store.queuedReads(), ["c1": 4], "not confirmed yet")
        first.closeFromServer()

        try await waitUntil { try store.queuedReads().isEmpty }
        XCTAssertEqual(readMarkers(second).count, 1)
        XCTAssertEqual(try store.queuedReads(), [:])
        await engine.endSync()
    }

    /// The journal counts unread from the last marker it gets: an older one
    /// sent after another device read further would bring messages back.
    func testAMarkerAnotherDeviceHasPassedIsDroppedUnsent() async throws {
        let socket = FakeWebSocketConnection()
        socket.serve(helloOK)
        let store = try seededStore()
        try store.noteRead(["c1"], upTo: ["c1": 4])
        try store.setQueuedReads(["c1": 2])
        let engine = makeEngine(store, [socket])

        await engine.beginSync()
        try await engine.waitUntilReady()
        try await waitUntil { try store.queuedReads().isEmpty }
        XCTAssertEqual(try store.queuedReads(), [:])
        XCTAssertTrue(readMarkers(socket).isEmpty)
        await engine.endSync()
    }

    /// A chat read further while the queued markers go out: its newer
    /// marker is written before the row moves on, and the older one must
    /// not follow it.
    func testAnOlderQueuedMarkerDoesNotFollowANewerOne() async throws {
        let first = FakeWebSocketConnection()
        first.serve(helloOK)
        first.holdSends(containing: "read_marker")
        let second = FakeWebSocketConnection()
        second.serve(helloOK)
        let store = try seededStore()
        try store.setReadPosition(convoID: "c2", upTo: 2)
        try store.setQueuedReads(["c1": 4, "c2": 2])
        let engine = makeEngine(store, [first, second])

        await engine.beginSync()
        try await waitUntil { first.heldCount == 1 }
        let reading = Task { try await engine.markRead(["c2"]) }
        try await waitUntil { first.heldCount == 2 }
        // c1's marker is out, so c2's turn comes with its newer one still
        // at the gate: either c2 is passed over, or a third send waits.
        first.releaseOldestHeldSend()
        try await waitUntil { try store.queuedReads()["c1"] == nil || first.heldCount == 2 }
        first.releaseHeldSends()
        try await reading.value

        let toC2 = readMarkers(first).filter { $0["convo_id"] as? String == "c2" }
        XCTAssertEqual(toC2.map { ($0["up_to_seq"] as? NSNumber)?.int64Value }, [4])
        first.closeFromServer()
        try await waitUntil { try store.queuedReads().isEmpty }
        XCTAssertEqual(try store.queuedReads(), [:], "the older one is done with")
        XCTAssertTrue(readMarkers(second).isEmpty)
        await engine.endSync()
    }
}
