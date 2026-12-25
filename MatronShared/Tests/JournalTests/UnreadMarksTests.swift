import XCTest
import Foundation
@testable import MatronJournal

/// The wire side of marked-unread conversations: the change decode, the
/// hello's `unread_marks_since`, `hello_ok.unread_marks` and the live frame.
final class UnreadMarksWireTests: XCTestCase {
    func testAChangeDecodesAndBadOnesAreDropped() throws {
        let delta = try XCTUnwrap(UnreadMarksDelta.decode([
            "changes": [
                ["convo_id": "c1", "marked_unread": true, "unread_count": 1],
                ["convo_id": "c2", "marked_unread": false, "unread_count": 0],
                ["convo_id": "c3", "marked_unread": true],
                ["convo_id": "", "marked_unread": true, "unread_count": 1],
                ["convo_id": "c4", "marked_unread": 1, "unread_count": 1],
                ["marked_unread": true, "unread_count": 1],
            ] as [Any],
            "at": 1234,
        ] as [String: Any]))
        XCTAssertEqual(delta.at, 1234)
        XCTAssertEqual(delta.changes, [
            UnreadMarkChange(convoID: "c1", markedUnread: true, unreadCount: 1),
            UnreadMarkChange(convoID: "c2", markedUnread: false, unreadCount: 0),
            UnreadMarkChange(convoID: "c3", markedUnread: true, unreadCount: 0),
        ], "no id, an empty id or a non-boolean mark is dropped; a missing count reads as 0")
        XCTAssertNil(UnreadMarksDelta.decode(nil), "a journal without marks sends no key")
        XCTAssertNil(UnreadMarksDelta.decode(["at": 5]))
        XCTAssertEqual(UnreadMarksDelta.decode(["changes": [Any]()])?.at, 0, "a missing at reads as 0")
    }

    func testTheHelloAsksOnlyWhenTold() throws {
        func obj(_ op: ClientOp) throws -> [String: Any] {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data(op.encoded().utf8)) as? [String: Any])
        }
        XCTAssertNil(try obj(.hello(token: "t", cursor: 5))["unread_marks_since"])
        XCTAssertEqual(try obj(.hello(token: "t", cursor: 5, unreadMarksSince: 0))["unread_marks_since"] as? Int64, 0)
        XCTAssertEqual(try obj(.hello(token: "t", cursor: 5, unreadMarksSince: 77))["unread_marks_since"] as? Int64, 77)
    }

    func testHelloOKCarriesTheMarks() throws {
        let text = #"{"kind":"control","op":"hello_ok","seq":3,"unread_marks":{"changes":[{"convo_id":"c1","marked_unread":true,"unread_count":1}],"at":90}}"#
        guard case let .helloOK(_, _, _, _, marks)? = ServerFrame.decode(text) else { return XCTFail("expected hello_ok") }
        XCTAssertEqual(marks, UnreadMarksDelta(changes: [UnreadMarkChange(convoID: "c1", markedUnread: true, unreadCount: 1)], at: 90))
        guard case let .helloOK(_, _, _, _, none)? = ServerFrame.decode(#"{"kind":"control","op":"hello_ok","seq":3}"#) else {
            return XCTFail("expected hello_ok")
        }
        XCTAssertNil(none, "an older journal")
    }

    func testTheLiveFrameDecodes() {
        XCTAssertEqual(ServerFrame.decode(#"{"kind":"unread_marks","changes":[{"convo_id":"c1","marked_unread":false,"unread_count":0}],"at":120}"#),
                       .unreadMarks(UnreadMarksDelta(changes: [UnreadMarkChange(convoID: "c1", markedUnread: false, unreadCount: 0)], at: 120)))
        XCTAssertNil(ServerFrame.decode(#"{"kind":"unread_marks","at":120}"#))
    }
}

/// The store's side: the column, the count the apps show, and the cursor.
final class JournalStoreUnreadMarksTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_900_000_000)

    private func message(_ seq: Int64, convo: String = "a", sender: String = "agent:a") -> JournalEvent {
        JournalEvent(seq: seq, convoID: convo, ts: t0.addingTimeInterval(Double(seq)), sender: sender,
                     type: JournalEventType.text, payloadData: Data(#"{"body":"m\#(seq)"}"#.utf8))
    }

    private func readMarker(_ seq: Int64, convo: String = "a", upTo: Int64) -> JournalEvent {
        JournalEvent(seq: seq, convoID: convo, ts: t0.addingTimeInterval(Double(seq)), sender: "user:alice",
                     type: JournalEventType.readMarker,
                     payloadData: Data(#"{"convo_id":"\#(convo)","up_to_seq":\#(upTo)}"#.utf8))
    }

    private func subChat(_ seq: Int64, convo: String, parent: String) -> JournalEvent {
        JournalEvent(seq: seq, convoID: convo, ts: t0, sender: "agent:a", type: JournalEventType.convoMeta,
                     payloadData: Data(#"{"title":"Sub","parent_convo_id":"\#(parent)"}"#.utf8))
    }

    private func row(_ store: JournalStore, _ id: String = "a") throws -> ConversationRecord {
        try XCTUnwrap(store.conversation(id: id))
    }

    func testAMarkedReadConversationCountsAsOneAndMessagesCountOnce() throws {
        let store = try makeTestStore(.queue)
        try store.applyJournal(message(1))
        try store.applyJournal(readMarker(2, upTo: 1))
        XCTAssertEqual(try row(store).displayUnreadCount, 0)

        XCTAssertEqual(try store.setMarkedUnread(["a"], unread: true), ["a"])
        XCTAssertEqual(try row(store).displayUnreadCount, 1, "no unread messages: the mark counts as 1")
        XCTAssertEqual(try store.conversations().first?.displayUnreadCount, 1, "the chat list sees it")

        try store.applyJournal(message(3))
        XCTAssertEqual(try row(store).displayUnreadCount, 1, "the first message replaces the mark's 1")
        try store.applyJournal(message(4))
        XCTAssertEqual(try row(store).displayUnreadCount, 2)
        XCTAssertTrue(try row(store).markedUnread, "the mark stays until the user reads")

        XCTAssertEqual(try store.setMarkedUnread(["a"], unread: true), [], "already marked: nothing changes")
        XCTAssertEqual(try store.setMarkedUnread(["a"], unread: false), ["a"])
        XCTAssertEqual(try row(store).displayUnreadCount, 2)
    }

    func testASubChatIsNeverMarkedButItsMarkCanBeCleared() throws {
        let store = try makeTestStore(.queue)
        try store.applyJournal(message(1, convo: "p"))
        try store.applyJournal(subChat(2, convo: "p:sub:x", parent: "p"))
        XCTAssertEqual(try store.setMarkedUnread(["p:sub:x"], unread: true), [])
        XCTAssertFalse(try row(store, "p:sub:x").markedUnread)

        // A journal change naming a sub-chat does not mark it either.
        try store.applyUnreadMarkChanges([UnreadMarkChange(convoID: "p:sub:x", markedUnread: true, unreadCount: 0)],
                                         advancingSinceTo: nil)
        XCTAssertFalse(try row(store, "p:sub:x").markedUnread)
        XCTAssertEqual(try row(store, "p:sub:x").displayUnreadCount, 0)
    }

    func testJournalChangesSetTheMarkLowerTheCountAndMoveTheCursor() throws {
        let store = try makeTestStore(.queue)
        try store.applyJournal(message(1))
        try store.applyJournal(message(2))
        XCTAssertNil(try store.unreadMarksSince())

        try store.applyUnreadMarkChanges([
            UnreadMarkChange(convoID: "a", markedUnread: true, unreadCount: 2),
            UnreadMarkChange(convoID: "missing", markedUnread: true, unreadCount: 1),
        ], advancingSinceTo: 100)
        XCTAssertTrue(try row(store).markedUnread)
        XCTAssertEqual(try row(store).unreadCount, 2)
        XCTAssertEqual(try store.unreadMarksSince(), 100, "the first change creates the cursor")

        // A higher count (the journal ahead of a replay still to come)
        // never raises the stored one; those messages count as they land.
        try store.applyUnreadMarkChanges([UnreadMarkChange(convoID: "a", markedUnread: true, unreadCount: 5)],
                                         advancingSinceTo: 90)
        XCTAssertEqual(try row(store).unreadCount, 2)
        XCTAssertEqual(try store.unreadMarksSince(), 100, "the cursor only moves forward")

        // Read on another device: cleared, and the count with it.
        try store.applyUnreadMarkChanges([UnreadMarkChange(convoID: "a", markedUnread: false, unreadCount: 0)],
                                         advancingSinceTo: nil)
        XCTAssertFalse(try row(store).markedUnread)
        XCTAssertEqual(try row(store).displayUnreadCount, 0)
        XCTAssertEqual(try store.unreadMarksSince(), 100, "no at (a POST answer): the cursor stays")
    }
}

/// The unmarks owed to the journal outlive a mirror rebuild, not sign-out.
final class JournalStoreUnmarkRetriesTests: XCTestCase {
    func testOneApplyOfMarkChangesSavesTheMarksTheCursorAndTheOwedUnmarks() throws {
        let store = try makeTestStore(.queue)
        try store.applyColdSnapshot([ConvoSummaryDTO(id: "a", title: "a", sessionState: "done", lastSeq: 0, snippet: "",
                                                     createdAt: 0)], headSeq: 0)
        try store.applyUnreadMarkChanges([UnreadMarkChange(convoID: "a", markedUnread: true, unreadCount: 1)],
                                         advancingSinceTo: 30, unmarkRetries: ["b", "c"], unmarkRetryEchoes: ["b"])
        XCTAssertEqual(try store.conversation(id: "a")?.markedUnread, true)
        XCTAssertEqual(try store.unreadMarksSince(), 30)
        XCTAssertEqual(try store.unmarkRetries(), ["b", "c"])
        XCTAssertEqual(try store.unmarkRetryEchoes(), ["b"])

        // Without them, the saved sets stay as they are.
        try store.applyUnreadMarkChanges([UnreadMarkChange(convoID: "a", markedUnread: false, unreadCount: 0)],
                                         advancingSinceTo: 40)
        XCTAssertEqual(try store.unreadMarksSince(), 40)
        XCTAssertEqual(try store.unmarkRetries(), ["b", "c"])
        XCTAssertEqual(try store.unmarkRetryEchoes(), ["b"])
        // Empty sets clear them.
        try store.applyUnreadMarkChanges([], advancingSinceTo: 50, unmarkRetries: [], unmarkRetryEchoes: [])
        XCTAssertEqual(try store.unmarkRetries(), [])
        XCTAssertEqual(try store.unmarkRetryEchoes(), [])
    }

    func testAMirrorWipeKeepsOwedUnmarksAndSignOutClearsThem() throws {
        let store = try makeTestStore(.queue)
        try store.setUnmarkRetries(["a"])
        try store.setUnmarkRetryEchoes(["a"])
        try store.wipe()
        XCTAssertEqual(try store.unmarkRetries(), ["a"], "snapshot_required must not drop an unsent unmark")
        XCTAssertEqual(try store.unmarkRetryEchoes(), ["a"])
        try store.wipeOutbox()
        XCTAssertEqual(try store.unmarkRetries(), [], "sign-out does")
        XCTAssertEqual(try store.unmarkRetryEchoes(), [])
    }
}

/// Marks for conversations not stored yet, and reading a row whose count
/// was adopted from the journal.
final class JournalStoreUnreadMarksPendingTests: XCTestCase {
    private func dto(_ id: String, lastSeq: Int64 = 0, unread: Int? = nil, parent: String? = nil) -> ConvoSummaryDTO {
        ConvoSummaryDTO(id: id, title: id, sessionState: "done", lastSeq: lastSeq, snippet: "", createdAt: 0,
                        parentConvoID: parent, unreadCount: unread)
    }

    func testAMarkForAConversationNotStoredYetWaitsForItsRow() throws {
        let store = try makeTestStore(.queue)
        try store.applyColdSnapshot([dto("a")], headSeq: 0)
        try store.applyUnreadMarkChanges([
            UnreadMarkChange(convoID: "new", markedUnread: true, unreadCount: 1),
            UnreadMarkChange(convoID: "sub", markedUnread: true, unreadCount: 0),
            UnreadMarkChange(convoID: "later-cleared", markedUnread: true, unreadCount: 1),
        ], advancingSinceTo: 100)
        try store.applyUnreadMarkChanges([UnreadMarkChange(convoID: "later-cleared", markedUnread: false, unreadCount: 0)],
                                         advancingSinceTo: 110)
        XCTAssertEqual(try store.unreadMarksSince(), 110, "the cursor moves on")
        XCTAssertEqual(try store.pendingUnreadMarks(), ["new", "sub"])

        // The summary refresh after the replay stores the new rows.
        try store.refreshSummaries([dto("new"), dto("sub", parent: "a"), dto("later-cleared")])
        XCTAssertEqual(try store.conversation(id: "new")?.displayUnreadCount, 1, "the row arrives marked")
        XCTAssertFalse(try XCTUnwrap(store.conversation(id: "sub")).markedUnread, "a sub-chat is never marked")
        XCTAssertFalse(try XCTUnwrap(store.conversation(id: "later-cleared")).markedUnread)
        XCTAssertEqual(try store.pendingUnreadMarks(), [])
    }

    func testAMarkWaitingForItsRowIsGivenToARowAFrameCreates() throws {
        let store = try makeTestStore(.queue)
        try store.applyUnreadMarkChanges([UnreadMarkChange(convoID: "b", markedUnread: true, unreadCount: 1)],
                                         advancingSinceTo: 5)
        try store.applyJournal(JournalEvent(seq: 1, convoID: "b", ts: Date(), sender: "user:alice",
                                            type: JournalEventType.text, payloadData: Data(#"{"body":"hi"}"#.utf8)))
        XCTAssertEqual(try store.conversation(id: "b")?.displayUnreadCount, 1)
    }

    func testReadingKeepsAMessageThatArrivedAfterTheMarker() throws {
        let store = try makeTestStore(.queue)
        let msg = { (seq: Int64) in
            JournalEvent(seq: seq, convoID: "a", ts: Date(), sender: "agent:a", type: JournalEventType.text,
                         payloadData: Data(#"{"body":"m"}"#.utf8))
        }
        try store.applyJournal(msg(1))
        try store.setMarkedUnread(["a"], unread: true)
        // The marker goes out up to 1; message 2 lands before the read is
        // noted here.
        try store.applyJournal(msg(2))
        try store.noteRead(["a"], upTo: ["a": 1])
        XCTAssertFalse(try XCTUnwrap(store.conversation(id: "a")).markedUnread)
        XCTAssertEqual(try store.conversation(id: "a")?.displayUnreadCount, 1, "message 2 is still unread")
    }

    private func agentMessage(_ seq: Int64) -> JournalEvent {
        JournalEvent(seq: seq, convoID: "a", ts: Date(), sender: "agent:a", type: JournalEventType.text,
                     payloadData: Data(#"{"body":"m"}"#.utf8))
    }

    func testAShortMarkerTakesTheMessagesItReadOffAnAdoptedCount() throws {
        let store = try makeTestStore(.queue)
        try store.applyJournal(agentMessage(1))
        try store.applyJournal(agentMessage(2))
        // The journal counts 5: messages 1 to 5, of which 1 and 2 are here.
        try store.refreshSummaries([dto("a", lastSeq: 5, unread: 5)], adoptUnread: true)
        try store.noteRead(["a"], upTo: ["a": 2])
        XCTAssertEqual(try store.conversation(id: "a")?.displayUnreadCount, 3, "3 to 5 are past the marker; 1 and 2 are read")
    }

    func testAShortMarkerKeepsAnAdoptedOneItCannotTellFromTheMark() throws {
        let store = try makeTestStore(.queue)
        try store.applyJournal(agentMessage(1))
        try store.applyJournal(JournalEvent(seq: 2, convoID: "a", ts: Date(), sender: "user:alice",
                                            type: JournalEventType.readMarker,
                                            payloadData: Data(#"{"convo_id":"a","up_to_seq":1}"#.utf8)))
        // Marked, and the journal counts 1 with events 3 and 4 not stored
        // here: the 1 may be the mark's, or a real message past the marker.
        try store.refreshSummaries([dto("a", lastSeq: 4, unread: 1)], adoptUnread: true)
        try store.setMarkedUnread(["a"], unread: true)
        try store.noteRead(["a"], upTo: ["a": 2])
        let row = try XCTUnwrap(store.conversation(id: "a"))
        XCTAssertFalse(row.markedUnread)
        XCTAssertEqual(row.displayUnreadCount, 1, "a real message past the marker must not be hidden")
    }

    func testAMarkerReachingTheNewestSeqClearsAnAdoptedOne() throws {
        let store = try makeTestStore(.queue)
        try store.applyJournal(agentMessage(1))
        try store.refreshSummaries([dto("a", lastSeq: 4, unread: 1)], adoptUnread: true)
        try store.setMarkedUnread(["a"], unread: true)
        try store.noteRead(["a"], upTo: ["a": 4])
        XCTAssertEqual(try store.conversation(id: "a")?.displayUnreadCount, 0)
    }

    func testReadingClearsACountTheJournalGaveForTheMark() throws {
        let store = try makeTestStore(.queue)
        try store.applyColdSnapshot([dto("a", lastSeq: 3)], headSeq: 3)
        // A device that does not mirror everything adopts the journal's
        // count, which for a marked conversation is the mark's 1.
        try store.refreshSummaries([dto("a", lastSeq: 3, unread: 1)], adoptUnread: true)
        try store.setMarkedUnread(["a"], unread: true)
        XCTAssertEqual(try store.conversation(id: "a")?.unreadCount, 1)
        try store.noteRead(["a"], upTo: ["a": 3])
        XCTAssertEqual(try store.conversation(id: "a")?.displayUnreadCount, 0)
    }
}

/// `UnreadMarksSync` against a real store and a fake journal.
final class UnreadMarksSyncTests: XCTestCase {
    private actor FakeWriter: UnreadMarksWriting {
        var calls: [(ids: [String], unread: Bool)] = []
        var failing = false
        var answer: [UnreadMarkChange] = []
        var gate: CheckedContinuation<Void, Never>?
        var holds = false
        var failsOnce: JournalAPIError?

        var failingUnmarks = false

        func setFailing(_ value: Bool) { failing = value }
        func setFailingUnmarks(_ value: Bool) { failingUnmarks = value }
        /// The next call fails with `error`; the ones after it do as
        /// `failing` says.
        func failOnce(_ error: JournalAPIError = .transport("offline")) { failsOnce = error }
        func setAnswer(_ changes: [UnreadMarkChange]) { answer = changes }
        func hold() { holds = true }
        func release() {
            holds = false
            gate?.resume()
            gate = nil
        }

        /// Lets the call waiting at the gate go on and holds the next one.
        func releaseOne() {
            gate?.resume()
            gate = nil
        }

        func setMarkedUnread(_ convoIDs: [String], unread: Bool) async throws -> [UnreadMarkChange] {
            calls.append((convoIDs, unread))
            if holds { await withCheckedContinuation { gate = $0 } }
            if let error = failsOnce {
                failsOnce = nil
                throw error
            }
            if failing || (failingUnmarks && !unread) { throw JournalAPIError.transport("offline") }
            return answer
        }
    }

    private func seeded(_ ids: [String]) throws -> JournalStore {
        let store = try makeTestStore(.queue)
        try store.applyColdSnapshot(ids.map {
            ConvoSummaryDTO(id: $0, title: $0, sessionState: "done", lastSeq: 0, snippet: "", createdAt: 0)
        }, headSeq: 0)
        return store
    }

    private func marked(_ store: JournalStore) throws -> Set<String> {
        Set(try store.conversations().filter(\.markedUnread).map(\.id))
    }

    private func synced(_ store: JournalStore, _ writer: FakeWriter,
                        retryDelay: Duration = .seconds(60)) async -> UnreadMarksSync {
        let sync = UnreadMarksSync(store: store, writer: writer, retryDelay: retryDelay)
        await sync.applyHello(UnreadMarksDelta(changes: [], at: 10))
        return sync
    }

    func testAMarkShowsAtOnceAndIsSent() async throws {
        let store = try seeded(["a", "b"])
        let writer = FakeWriter()
        await writer.hold()
        let sync = await synced(store, writer)
        await sync.setMarkedUnread(["a"], unread: true)
        XCTAssertEqual(try marked(store), ["a"], "optimistic: before the POST lands")
        XCTAssertEqual(try store.conversation(id: "a")?.displayUnreadCount, 1)
        await writer.release()
        await sync.waitUntilIdle()
        let calls = await writer.calls
        XCTAssertEqual(calls.map(\.ids), [["a"]])
        XCTAssertEqual(calls.map(\.unread), [true])
        XCTAssertEqual(try marked(store), ["a"])
        XCTAssertEqual(try store.unreadMarksSince(), 10, "a POST never moves the cursor")
    }

    func testARefusedMarkIsPutBack() async throws {
        let store = try seeded(["a"])
        let writer = FakeWriter()
        await writer.setFailing(true)
        let sync = await synced(store, writer)
        await sync.setMarkedUnread(["a"], unread: true)
        await sync.waitUntilIdle()
        XCTAssertEqual(try marked(store), [], "rolled back")
        XCTAssertEqual(try store.conversation(id: "a")?.displayUnreadCount, 0)
    }

    func testANewerChoiceIsSentAfterTheOneGoingOut() async throws {
        let store = try seeded(["a"])
        let writer = FakeWriter()
        await writer.hold()
        await writer.setFailing(true)
        let sync = await synced(store, writer)
        await sync.setMarkedUnread(["a"], unread: true)
        // The user unmarks while the mark is still going out.
        await sync.setMarkedUnread(["a"], unread: false)
        await writer.setFailing(false)
        await writer.release()
        await sync.waitUntilIdle()
        XCTAssertEqual(try marked(store), [], "the user's latest choice stands")
        let calls = await writer.calls
        XCTAssertEqual(calls.last?.unread, false)
    }

    func testAFrameLeavesAConversationWithAWriteGoingOutAlone() async throws {
        let store = try seeded(["a", "b"])
        let writer = FakeWriter()
        await writer.hold()
        let sync = await synced(store, writer)
        await sync.setMarkedUnread(["a"], unread: true)
        await sync.apply(UnreadMarksDelta(changes: [
            UnreadMarkChange(convoID: "a", markedUnread: false, unreadCount: 0),
            UnreadMarkChange(convoID: "b", markedUnread: true, unreadCount: 1),
        ], at: 20))
        XCTAssertEqual(try marked(store), ["a", "b"])
        XCTAssertEqual(try store.unreadMarksSince(), 20)
        await writer.release()
        await sync.waitUntilIdle()
    }

    func testReadingDropsTheMarkAndAPendingOne() async throws {
        let store = try seeded(["a"])
        let writer = FakeWriter()
        await writer.hold()
        let sync = await synced(store, writer)
        await sync.setMarkedUnread(["a"], unread: true)
        await sync.noteRead(["a"], upTo: ["a": 0])
        XCTAssertEqual(try marked(store), [])
        await writer.setFailing(true)
        await writer.release()
        await sync.waitUntilIdle()
        XCTAssertEqual(try marked(store), [], "a refused mark the user has read since is not put back")
    }

    func testReadingWhileAMarkIsGoingOutTakesTheMarkOffAgain() async throws {
        let store = try seeded(["a"])
        let writer = FakeWriter()
        await writer.hold()
        // The journal takes the mark (after the read_marker, in the worst
        // case) and says so.
        await writer.setAnswer([UnreadMarkChange(convoID: "a", markedUnread: true, unreadCount: 1)])
        let sync = await synced(store, writer)
        await sync.setMarkedUnread(["a"], unread: true)
        for _ in 0..<200 { if await writer.calls.count == 1 { break }; try await Task.sleep(for: .milliseconds(5)) }
        await sync.noteRead(["a"], upTo: ["a": 0])
        XCTAssertEqual(try marked(store), [])
        await writer.setAnswer([])
        await writer.release()
        await sync.waitUntilIdle()
        XCTAssertEqual(try marked(store), [], "the mark's answer does not put it back")
        let calls = await writer.calls
        XCTAssertEqual(calls.map(\.unread), [true, false], "and the journal is told to take it off")
        XCTAssertEqual(calls.last?.ids, ["a"])
    }

    func testReadingAMarkNotSentYetSendsNothing() async throws {
        let store = try seeded(["a"])
        let writer = FakeWriter()
        let sync = UnreadMarksSync(store: store, writer: writer)
        await sync.applyHello(nil)
        await sync.setMarkedUnread(["a"], unread: true)
        await sync.noteRead(["a"], upTo: ["a": 0])
        await sync.waitUntilIdle()
        let calls = await writer.calls
        XCTAssertTrue(calls.isEmpty)
        XCTAssertEqual(try marked(store), [])
    }

    func testAFailedUnmarkIsNotUndoneOnceTheConversationIsRead() async throws {
        let store = try seeded(["a"])
        let writer = FakeWriter()
        let sync = await synced(store, writer)
        await sync.apply(UnreadMarksDelta(changes: [UnreadMarkChange(convoID: "a", markedUnread: true, unreadCount: 1)], at: 20))
        await writer.hold()
        await writer.setFailing(true)
        await sync.setMarkedUnread(["a"], unread: false)
        for _ in 0..<200 { if await writer.calls.count == 1 { break }; try await Task.sleep(for: .milliseconds(5)) }
        // Read with a read_marker while the unmark is out: the journal
        // clears the mark on that, whatever the POST does.
        await sync.noteRead(["a"], upTo: ["a": 4])
        await writer.release()
        await sync.waitUntilIdle()
        XCTAssertEqual(try marked(store), [], "the refused unmark does not bring the mark back")
    }

    func testAFailedUnmarkTheJournalAlreadyConfirmedIsNotUndone() async throws {
        let store = try seeded(["a"])
        let writer = FakeWriter()
        let sync = await synced(store, writer)
        await sync.apply(UnreadMarksDelta(changes: [UnreadMarkChange(convoID: "a", markedUnread: true, unreadCount: 1)], at: 20))
        await writer.hold()
        await writer.setFailing(true)
        await sync.setMarkedUnread(["a"], unread: false)
        // The journal's frame says the mark is off (another device, or a
        // read marker) while this unmark is still out.
        await sync.apply(UnreadMarksDelta(changes: [UnreadMarkChange(convoID: "a", markedUnread: false, unreadCount: 0)], at: 30))
        await writer.release()
        await sync.waitUntilIdle()
        XCTAssertEqual(try marked(store), [], "the journal already agrees: nothing to roll back")
    }

    func testAnUnmarkAfterAReadThatFailsIsSentAgainOnTheNextConnect() async throws {
        let store = try seeded(["a"])
        let writer = FakeWriter()
        await writer.hold()
        let sync = await synced(store, writer)
        await sync.setMarkedUnread(["a"], unread: true)
        for _ in 0..<200 { if await writer.calls.count == 1 { break }; try await Task.sleep(for: .milliseconds(5)) }
        // Read while the mark is out; the journal took the read first, so
        // only the follow-up unmark can clear the mark, and it fails.
        await sync.noteRead(["a"], upTo: ["a": 0])
        await writer.setAnswer([UnreadMarkChange(convoID: "a", markedUnread: true, unreadCount: 1)])
        await writer.setFailingUnmarks(true)
        await writer.release()
        await sync.waitUntilIdle()
        XCTAssertEqual(try marked(store), [])

        // Next connect: the journal still has this device's mark.
        await writer.setFailingUnmarks(false)
        await sync.applyHello(UnreadMarksDelta(changes: [UnreadMarkChange(convoID: "a", markedUnread: true, unreadCount: 1)],
                                               at: 40))
        await sync.waitUntilIdle()
        let calls = await writer.calls
        XCTAssertEqual(calls.map(\.unread), [true, false, false], "the unmark is sent again")
        XCTAssertEqual(calls.last?.ids, ["a"])
        XCTAssertEqual(try marked(store), [], "and the hello's stale mark does not come back")
    }

    func testMarkingAgainDropsAnUnmarkWaitingToBeSentAgain() async throws {
        let store = try seeded(["a"])
        let writer = FakeWriter()
        await writer.hold()
        let sync = await synced(store, writer)
        await sync.setMarkedUnread(["a"], unread: true)
        for _ in 0..<200 { if await writer.calls.count == 1 { break }; try await Task.sleep(for: .milliseconds(5)) }
        await sync.noteRead(["a"], upTo: ["a": 0])
        await writer.setFailing(true)
        await writer.release()
        await sync.waitUntilIdle()
        await writer.setFailing(false)
        await sync.setMarkedUnread(["a"], unread: true)
        await sync.waitUntilIdle()
        await sync.applyHello(UnreadMarksDelta(changes: [], at: 40))
        await sync.waitUntilIdle()
        let calls = await writer.calls
        XCTAssertEqual(calls.map(\.unread), [true, false, true], "the user's newer mark wins; no stale unmark")
        XCTAssertEqual(try marked(store), ["a"])
    }

    private func waitForCalls(_ writer: FakeWriter, _ n: Int) async throws {
        for _ in 0..<400 { if await writer.calls.count >= n { return }; try await Task.sleep(for: .milliseconds(5)) }
    }

    /// A mark is out, the user reads the conversation, and the unmark that
    /// follows the read fails.
    private func failedUnmarkAfterRead(_ store: JournalStore, _ writer: FakeWriter,
                                       retryDelay: Duration = .seconds(60)) async throws -> UnreadMarksSync {
        await writer.hold()
        let sync = await synced(store, writer, retryDelay: retryDelay)
        await sync.setMarkedUnread(["a"], unread: true)
        try await waitForCalls(writer, 1)
        await sync.noteRead(["a"], upTo: ["a": 0])
        await writer.setFailing(true)
        await writer.release()
        await sync.waitUntilIdle()
        await writer.setFailing(false)
        return sync
    }

    func testAFailedUnmarkAfterAReadIsSentAgainAfterARestart() async throws {
        let store = try seeded(["a"])
        let writer = FakeWriter()
        _ = try await failedUnmarkAfterRead(store, writer)
        // The app quits. The mark's frame already moved the cursor, so the
        // next hello does not bring it back.
        let relaunched = UnreadMarksSync(store: store, writer: writer)
        await relaunched.applyHello(UnreadMarksDelta(changes: [], at: 40))
        await relaunched.waitUntilIdle()
        let calls = await writer.calls
        XCTAssertEqual(calls.map(\.unread), [true, false, false], "the unmark is sent again after a relaunch")
        XCTAssertEqual(calls.last?.ids, ["a"])

        // Sent: a further relaunch has nothing to send.
        let again = UnreadMarksSync(store: store, writer: writer)
        await again.applyHello(UnreadMarksDelta(changes: [], at: 50))
        await again.waitUntilIdle()
        let after = await writer.calls
        XCTAssertEqual(after.count, 3)
    }

    func testAFailedUnmarkAfterAReadIsSentAgainSoonWhileConnected() async throws {
        let store = try seeded(["a"])
        let writer = FakeWriter()
        let sync = try await failedUnmarkAfterRead(store, writer, retryDelay: .milliseconds(20))
        // No reconnect: the retry comes on its own.
        try await waitForCalls(writer, 3)
        await sync.waitUntilIdle()
        let calls = await writer.calls
        XCTAssertEqual(calls.map(\.unread), [true, false, false])
        XCTAssertEqual(calls.last?.ids, ["a"])
    }

    func testAMarkMadeWhileMarksAreNotSyncedCancelsAWaitingUnmark() async throws {
        let store = try seeded(["a"])
        let writer = FakeWriter()
        let sync = try await failedUnmarkAfterRead(store, writer)
        // A journal without marks for a while; the user marks it again.
        await sync.applyHello(nil)
        await sync.setMarkedUnread(["a"], unread: true)
        await sync.applyHello(UnreadMarksDelta(changes: [], at: 40))
        await sync.waitUntilIdle()
        let calls = await writer.calls
        XCTAssertEqual(calls.map(\.unread), [true, false], "the older unmark is not sent over the newer mark")
        XCTAssertEqual(try marked(store), ["a"])
    }

    func testAnUnmarkTheJournalConfirmedIsNotSentAgain() async throws {
        let store = try seeded(["a"])
        let writer = FakeWriter()
        let sync = await synced(store, writer)
        await sync.apply(UnreadMarksDelta(changes: [UnreadMarkChange(convoID: "a", markedUnread: true, unreadCount: 1)], at: 20))
        await writer.hold()
        await writer.setFailing(true)
        await sync.setMarkedUnread(["a"], unread: false)
        try await waitForCalls(writer, 1)
        await sync.apply(UnreadMarksDelta(changes: [UnreadMarkChange(convoID: "a", markedUnread: false, unreadCount: 0)], at: 30))
        await writer.release()
        await sync.waitUntilIdle()
        await writer.setFailing(false)
        // Another device marks it afterwards.
        await sync.applyHello(UnreadMarksDelta(changes: [UnreadMarkChange(convoID: "a", markedUnread: true, unreadCount: 1)],
                                               at: 40))
        await sync.waitUntilIdle()
        let calls = await writer.calls
        XCTAssertEqual(calls.map(\.unread), [false], "nothing to retry: the journal had taken the unmark")
        XCTAssertEqual(try marked(store), ["a"], "and the other device's mark shows")
    }

    func testAFailedWriteLeavesANewerSameChoiceAlone() async throws {
        let store = try seeded(["a"])
        let writer = FakeWriter()
        await writer.hold()
        await writer.failOnce()
        let sync = await synced(store, writer)
        await sync.setMarkedUnread(["a"], unread: true)
        try await waitForCalls(writer, 1)
        // Read, then marked again, while the first mark is still out.
        await sync.noteRead(["a"], upTo: ["a": 0])
        await sync.setMarkedUnread(["a"], unread: true)
        await writer.release()
        await sync.waitUntilIdle()
        XCTAssertEqual(try marked(store), ["a"], "the first mark's failure does not roll back the newer one")
        let calls = await writer.calls
        XCTAssertEqual(calls.last?.unread, true, "and the newer mark is sent")
        XCTAssertEqual(calls.count, 2)
    }

    func testAFeedChangeAfterTheFeedConfirmedAWriteWins() async throws {
        let store = try seeded(["a"])
        let writer = FakeWriter()
        await writer.hold()
        await writer.setAnswer([UnreadMarkChange(convoID: "a", markedUnread: true, unreadCount: 1)])
        let sync = await synced(store, writer)
        await sync.setMarkedUnread(["a"], unread: true)
        try await waitForCalls(writer, 1)
        // The feed confirms the mark, then another device reads it, all
        // before this POST's answer is back.
        await sync.apply(UnreadMarksDelta(changes: [UnreadMarkChange(convoID: "a", markedUnread: true, unreadCount: 1)], at: 20))
        await sync.apply(UnreadMarksDelta(changes: [UnreadMarkChange(convoID: "a", markedUnread: false, unreadCount: 0)], at: 30))
        XCTAssertEqual(try marked(store), [])
        await writer.release()
        await sync.waitUntilIdle()
        XCTAssertEqual(try marked(store), [], "the older POST answer does not put the mark back")
    }

    func testAPostAnswerDoesNotLowerACountOfNewerMessages() async throws {
        let store = try seeded(["a"])
        let writer = FakeWriter()
        await writer.hold()
        // The journal answers with the count when it took the mark.
        await writer.setAnswer([UnreadMarkChange(convoID: "a", markedUnread: true, unreadCount: 1)])
        let sync = await synced(store, writer)
        await sync.setMarkedUnread(["a"], unread: true)
        try await waitForCalls(writer, 1)
        for seq in Int64(1)...2 {
            try store.applyJournal(JournalEvent(seq: seq, convoID: "a", ts: Date(), sender: "agent:a",
                                                type: JournalEventType.text, payloadData: Data(#"{"body":"m"}"#.utf8)))
        }
        XCTAssertEqual(try store.conversation(id: "a")?.unreadCount, 2)
        await writer.release()
        await sync.waitUntilIdle()
        XCTAssertEqual(try store.conversation(id: "a")?.unreadCount, 2, "two messages arrived after the answer was formed")
    }

    func testAMarkChosenWhileTheReadMarkerIsSentIsKept() async throws {
        let store = try seeded(["a"])
        let writer = FakeWriter()
        let sync = await synced(store, writer)
        let read = await sync.readStarting(["a"])
        // The user marks it while the read_marker is on its way.
        await sync.setMarkedUnread(["a"], unread: true)
        await sync.noteRead(["a"], upTo: ["a": 4], since: read)
        XCTAssertEqual(try marked(store), ["a"], "the later choice stands")
        await sync.readSettled(read)
        await sync.waitUntilIdle()
        let calls = await writer.calls
        XCTAssertEqual(calls.last?.unread, true)
    }

    func testAMarkChosenWhileTheReadMarkerIsSentIsKeptWithoutJournalMarks() async throws {
        let store = try seeded(["a"])
        let writer = FakeWriter()
        let sync = UnreadMarksSync(store: store, writer: writer)
        await sync.applyHello(nil)
        let read = await sync.readStarting(["a"])
        await sync.setMarkedUnread(["a"], unread: true)
        await sync.noteRead(["a"], upTo: ["a": 4], since: read)
        await sync.readSettled(read)
        XCTAssertEqual(try marked(store), ["a"])
    }

    func testAReadStartedAfterAMarkStillClearsIt() async throws {
        let store = try seeded(["a"])
        let writer = FakeWriter()
        let sync = await synced(store, writer)
        await sync.setMarkedUnread(["a"], unread: true)
        await sync.waitUntilIdle()
        let read = await sync.readStarting(["a"])
        await sync.noteRead(["a"], upTo: ["a": 4], since: read)
        await sync.readSettled(read)
        XCTAssertEqual(try marked(store), [])
    }

    func testAMarkChosenDuringAReadIsHeldUntilTheJournalHasTheMarker() async throws {
        let store = try seeded(["a"])
        let writer = FakeWriter()
        let sync = await synced(store, writer)
        let read = await sync.readStarting(["a"])
        await sync.setMarkedUnread(["a"], unread: true)
        await sync.waitUntilIdle()
        var calls = await writer.calls
        XCTAssertTrue(calls.isEmpty, "not sent while the marker may still be on its way")
        await sync.noteRead(["a"], upTo: ["a": 4], since: read)
        await sync.waitUntilIdle()
        calls = await writer.calls
        XCTAssertTrue(calls.isEmpty, "a marker written to the socket is not yet one the journal has")
        await sync.readSettled(read)
        await sync.waitUntilIdle()
        calls = await writer.calls
        XCTAssertEqual(calls.map(\.unread), [true], "sent once the journal has the marker")
        XCTAssertEqual(try marked(store), ["a"])
    }

    func testTheMarkersFrameDoesNotUndoAMarkChosenDuringTheRead() async throws {
        let store = try seeded(["a"])
        let writer = FakeWriter()
        let sync = await synced(store, writer)
        await sync.apply(UnreadMarksDelta(changes: [UnreadMarkChange(convoID: "a", markedUnread: true, unreadCount: 1)], at: 15))
        let read = await sync.readStarting(["a"])
        await sync.setMarkedUnread(["a"], unread: false)
        await sync.setMarkedUnread(["a"], unread: true)
        await sync.waitUntilIdle()
        // The journal takes the marker and says the mark is off before
        // this device notes the read.
        await sync.apply(UnreadMarksDelta(changes: [UnreadMarkChange(convoID: "a", markedUnread: false, unreadCount: 0)], at: 20))
        await sync.noteRead(["a"], upTo: ["a": 4], since: read)
        XCTAssertEqual(try marked(store), ["a"], "the choice made after the read started wins")
        await sync.readSettled(read)
        await sync.waitUntilIdle()
        let calls = await writer.calls
        XCTAssertEqual(calls.last?.unread, true, "and is sent after the marker")
    }

    func testAMarkChosenDuringAReadOfARowWithNoEventIsKept() async throws {
        let store = try seeded(["a"])
        let writer = FakeWriter()
        let sync = await synced(store, writer)
        let read = await sync.readStarting(["a"])
        await sync.setMarkedUnread(["a"], unread: true)
        await sync.clearWithoutMarker(["a"], since: read)
        XCTAssertEqual(try marked(store), ["a"])
        await sync.readSettled(read)
        await sync.waitUntilIdle()
        let calls = await writer.calls
        XCTAssertEqual(calls.map(\.unread), [true], "no unmark goes out over the newer mark")
    }

    func testAFrameAgreeingWithAQueuedWriteStillLowersTheCount() async throws {
        let store = try seeded(["a", "b"])
        // A count adopted from the journal that included an old mark.
        try store.refreshSummaries([ConvoSummaryDTO(id: "a", title: "a", sessionState: "done", lastSeq: 0, snippet: "",
                                                    createdAt: 0, unreadCount: 3)], adoptUnread: true)
        let writer = FakeWriter()
        await writer.hold()
        let sync = await synced(store, writer)
        await sync.setMarkedUnread(["b"], unread: true)
        try await waitForCalls(writer, 1)
        // Queued behind b's POST.
        await sync.setMarkedUnread(["a"], unread: true)
        await sync.apply(UnreadMarksDelta(changes: [UnreadMarkChange(convoID: "a", markedUnread: true, unreadCount: 1)], at: 20))
        XCTAssertEqual(try store.conversation(id: "a")?.unreadCount, 1, "the journal's count is taken")
        await writer.release()
        await sync.waitUntilIdle()
    }

    func testAStaleAgreeingFrameKeepsTheUnmarkAfterAReadRetrying() async throws {
        let store = try seeded(["a"])
        let writer = FakeWriter()
        await writer.hold()
        let sync = await synced(store, writer, retryDelay: .milliseconds(20))
        await sync.setMarkedUnread(["a"], unread: true)
        try await waitForCalls(writer, 1)
        await sync.noteRead(["a"], upTo: ["a": 0])
        // A frame from before the mark landed says it is off.
        await sync.apply(UnreadMarksDelta(changes: [UnreadMarkChange(convoID: "a", markedUnread: false, unreadCount: 0)], at: 20))
        await writer.setFailingUnmarks(true)
        await writer.release()
        await sync.waitUntilIdle()
        await writer.setFailingUnmarks(false)
        try await waitForCalls(writer, 3)
        await sync.waitUntilIdle()
        let calls = await writer.calls
        XCTAssertEqual(calls.map(\.unread), [true, false, false], "the refused unmark is still sent again")
    }

    func testAnotherDevicesMarkCancelsAWaitingUnmark() async throws {
        let store = try seeded(["a"])
        let writer = FakeWriter()
        // This device's mark changed nothing (its answer lists no change),
        // so no change of its own is due; another device marks it now.
        let sync = try await landedMarkThenFailedUnmark(store, writer, markChanged: false)
        await sync.apply(UnreadMarksDelta(changes: [UnreadMarkChange(convoID: "a", markedUnread: true, unreadCount: 1)], at: 40))
        XCTAssertEqual(try marked(store), ["a"], "the other device's mark shows")
        await sync.applyHello(UnreadMarksDelta(changes: [], at: 50))
        await sync.waitUntilIdle()
        let calls = await writer.calls
        XCTAssertEqual(calls.map(\.unread), [true, false], "and the waiting unmark does not take it off")
    }

    /// A mark goes out and lands, the user reads the conversation while it
    /// is out, and the unmark that follows fails.
    private func landedMarkThenFailedUnmark(_ store: JournalStore, _ writer: FakeWriter,
                                            markChanged: Bool = true) async throws -> UnreadMarksSync {
        await writer.hold()
        // The journal took the mark: its answer lists the change.
        await writer.setAnswer(markChanged ? [UnreadMarkChange(convoID: "a", markedUnread: true, unreadCount: 1)] : [])
        let sync = await synced(store, writer)
        await sync.setMarkedUnread(["a"], unread: true)
        try await waitForCalls(writer, 1)
        await sync.noteRead(["a"], upTo: ["a": 0])
        await writer.setFailingUnmarks(true)
        await writer.release()
        await sync.waitUntilIdle()
        await writer.setFailingUnmarks(false)
        return sync
    }

    func testAMarkWhoseAnswerWasLostStillCountsAsThisDevicesOwnWhenItsChangeComes() async throws {
        try await assertAMarkThatMayHaveLandedCountsAsOwn(failingWith: .transport("offline"))
    }

    func testAMarkAnswered5xxStillCountsAsThisDevicesOwnWhenItsChangeComes() async throws {
        // A proxy's timeout can come after the journal took the mark.
        try await assertAMarkThatMayHaveLandedCountsAsOwn(failingWith: .http(status: 502, message: "bad gateway"))
    }

    private func assertAMarkThatMayHaveLandedCountsAsOwn(failingWith error: JournalAPIError,
                                                         file: StaticString = #filePath,
                                                         line: UInt = #line) async throws {
        let store = try seeded(["a"])
        let writer = FakeWriter()
        await writer.hold()
        let sync = await synced(store, writer)
        await sync.setMarkedUnread(["a"], unread: true)
        try await waitForCalls(writer, 1)
        await sync.noteRead(["a"], upTo: ["a": 0])
        // The journal takes the mark after the read, but its answer is
        // lost: the POST throws. The unmark goes out straight after.
        await writer.failOnce(error)
        await writer.releaseOne()
        try await waitForCalls(writer, 2)
        // The mark's change arrives while the unmark is out, which the
        // same flaky network then refuses.
        await sync.apply(UnreadMarksDelta(changes: [UnreadMarkChange(convoID: "a", markedUnread: true, unreadCount: 1)], at: 20))
        await writer.setFailingUnmarks(true)
        await writer.release()
        await sync.waitUntilIdle()
        await writer.setFailingUnmarks(false)
        XCTAssertEqual(try marked(store), [], "read on this device", file: file, line: line)

        await sync.applyHello(UnreadMarksDelta(changes: [], at: 50))
        await sync.waitUntilIdle()
        let calls = await writer.calls
        XCTAssertEqual(calls.map(\.unread), [true, false, false], "the unmark is still owed and sent again",
                       file: file, line: line)
        XCTAssertEqual(try marked(store), [], file: file, line: line)
    }

    func testAMarkRefusedWithA4xxNeverCountsAsThisDevicesOwn() async throws {
        let store = try seeded(["a"])
        let writer = FakeWriter()
        await writer.hold()
        let sync = await synced(store, writer)
        await sync.setMarkedUnread(["a"], unread: true)
        try await waitForCalls(writer, 1)
        await sync.noteRead(["a"], upTo: ["a": 0])
        // The journal refuses the mark before writing it, and the unmark
        // after the read is refused too.
        await writer.failOnce(.http(status: 400, message: "bad request"))
        await writer.setFailingUnmarks(true)
        await writer.release()
        await sync.waitUntilIdle()
        await writer.setFailingUnmarks(false)
        // So a mark on the feed now is another device's.
        await sync.apply(UnreadMarksDelta(changes: [UnreadMarkChange(convoID: "a", markedUnread: true, unreadCount: 1)], at: 40))
        XCTAssertEqual(try marked(store), ["a"], "the other device's mark shows")
        await sync.applyHello(UnreadMarksDelta(changes: [], at: 50))
        await sync.waitUntilIdle()
        let calls = await writer.calls
        XCTAssertEqual(calls.map(\.unread), [true, false], "and the waiting unmark does not take it off")
    }

    func testAfterAFailedApplyTheOwedUnmarksWaitToBeSavedWithTheCursor() async throws {
        let store = try seeded(["a", "b"])
        let writer = FakeWriter()
        let sync = try await landedMarkThenFailedUnmark(store, writer, markChanged: false)
        XCTAssertEqual(try store.unmarkRetries(), ["a"])
        // The store refuses to move the cursor.
        try await store.db.write { db in
            for event in ["INSERT", "UPDATE"] {
                try db.execute(sql: """
                    CREATE TRIGGER no_cursor_\(event) BEFORE \(event) ON meta WHEN NEW.key = 'unread_marks_since'
                    BEGIN SELECT RAISE(ABORT, 'cursor refused'); END
                    """)
            }
        }
        // The journal's unmark settles the owed one, but is not saved.
        await sync.apply(UnreadMarksDelta(changes: [UnreadMarkChange(convoID: "a", markedUnread: false, unreadCount: 0)], at: 40))
        XCTAssertEqual(try store.unreadMarksSince(), 10)
        XCTAssertEqual(try store.unmarkRetries(), ["a"], "kept with the cursor it belongs to")
        // Nor by a write that goes out meanwhile.
        await sync.setMarkedUnread(["b"], unread: true)
        await sync.waitUntilIdle()
        XCTAssertEqual(try store.unmarkRetries(), ["a"])

        try await store.db.write { db in
            try db.execute(sql: "DROP TRIGGER no_cursor_INSERT; DROP TRIGGER no_cursor_UPDATE")
        }
        await sync.apply(UnreadMarksDelta(changes: [], at: 50))
        XCTAssertEqual(try store.unreadMarksSince(), 50)
        XCTAssertEqual(try store.unmarkRetries(), [], "saved with the next cursor")
    }

    func testAStaleUnmarkDoesNotSettleAnUnmarkOutWhileThisDevicesMarkIsDue() async throws {
        let store = try seeded(["a"])
        let writer = FakeWriter()
        await writer.setAnswer([UnreadMarkChange(convoID: "a", markedUnread: true, unreadCount: 1)])
        let sync = await synced(store, writer)
        // A first mark lands and comes back; the user reads it. That
        // read's unmark is still on its way on the feed.
        await sync.setMarkedUnread(["a"], unread: true)
        await sync.waitUntilIdle()
        await sync.apply(UnreadMarksDelta(changes: [UnreadMarkChange(convoID: "a", markedUnread: true, unreadCount: 1)], at: 15))
        await sync.noteRead(["a"], upTo: ["a": 0])
        // A second mark, read again while it is out.
        await writer.hold()
        await sync.setMarkedUnread(["a"], unread: true)
        try await waitForCalls(writer, 2)
        await sync.noteRead(["a"], upTo: ["a": 0])
        // It lands (its answer lists the change); the unmark goes out.
        await writer.releaseOne()
        try await waitForCalls(writer, 3)
        // The first read's unmark arrives late: older than the second mark.
        await sync.apply(UnreadMarksDelta(changes: [UnreadMarkChange(convoID: "a", markedUnread: false, unreadCount: 0)], at: 20))
        await writer.setFailingUnmarks(true)
        await writer.release()
        await sync.waitUntilIdle()
        await writer.setFailingUnmarks(false)
        // Then the second mark's change.
        await sync.apply(UnreadMarksDelta(changes: [UnreadMarkChange(convoID: "a", markedUnread: true, unreadCount: 1)], at: 30))
        XCTAssertEqual(try marked(store), [], "the row stays read")

        await sync.applyHello(UnreadMarksDelta(changes: [], at: 40))
        await sync.waitUntilIdle()
        let calls = await writer.calls
        XCTAssertEqual(calls.map(\.unread), [true, true, false, false], "the refused unmark is sent again")
        XCTAssertEqual(try marked(store), [])
    }

    func testTheFrameOfThisDevicesOwnMarkLeavesTheUnmarkWaiting() async throws {
        let store = try seeded(["a"])
        let writer = FakeWriter()
        let sync = try await landedMarkThenFailedUnmark(store, writer)
        // The journal took the mark after the read: its frame is this
        // device's own mark, which the unmark is there to take off.
        await sync.apply(UnreadMarksDelta(changes: [UnreadMarkChange(convoID: "a", markedUnread: true, unreadCount: 1)], at: 40))
        await sync.applyHello(UnreadMarksDelta(changes: [], at: 50))
        await sync.waitUntilIdle()
        let calls = await writer.calls
        XCTAssertEqual(calls.map(\.unread), [true, false, false], "the unmark is still sent")
        XCTAssertEqual(try marked(store), [])
    }

    func testAnEarlyFrameOfThisDevicesMarkIsNotExpectedAgain() async throws {
        let store = try seeded(["a"])
        let writer = FakeWriter()
        await writer.hold()
        let sync = await synced(store, writer)
        await sync.setMarkedUnread(["a"], unread: true)
        try await waitForCalls(writer, 1)
        // The mark's own change comes back while its POST is out, before
        // the read.
        await sync.apply(UnreadMarksDelta(changes: [UnreadMarkChange(convoID: "a", markedUnread: true, unreadCount: 1)], at: 20))
        let read = await sync.readStarting(["a"])
        await sync.noteRead(["a"], upTo: ["a": 4], since: read)
        await writer.release()
        await sync.waitUntilIdle()
        // While the unmark after the read waits for the marker: the read
        // clears the mark, then another device marks it.
        await sync.apply(UnreadMarksDelta(changes: [UnreadMarkChange(convoID: "a", markedUnread: false, unreadCount: 0)], at: 30))
        await sync.apply(UnreadMarksDelta(changes: [UnreadMarkChange(convoID: "a", markedUnread: true, unreadCount: 1)], at: 40))
        await sync.readSettled(read)
        await sync.waitUntilIdle()
        let calls = await writer.calls
        XCTAssertEqual(calls.map(\.unread), [true], "the other device's mark is not taken for this one's")
        XCTAssertEqual(try marked(store), ["a"])
    }

    func testAnUnmarkOnTheFeedBeforeThisDevicesMarkLandedLeavesTheUnmarkOwed() async throws {
        let store = try seeded(["a"])
        let writer = FakeWriter()
        let sync = try await landedMarkThenFailedUnmark(store, writer)
        // The journal held an older mark: the read cleared it, then this
        // device's mark landed. Its change comes after the read's.
        await sync.apply(UnreadMarksDelta(changes: [UnreadMarkChange(convoID: "a", markedUnread: false, unreadCount: 0)], at: 30))
        await sync.apply(UnreadMarksDelta(changes: [UnreadMarkChange(convoID: "a", markedUnread: true, unreadCount: 1)], at: 40))
        await sync.applyHello(UnreadMarksDelta(changes: [], at: 50))
        await sync.waitUntilIdle()
        let calls = await writer.calls
        XCTAssertEqual(calls.map(\.unread), [true, false, false], "this device's mark is still taken off")
        XCTAssertEqual(try marked(store), [])
    }

    func testAMarkThatChangedNothingExpectsNoChangeOnTheFeed() async throws {
        let store = try seeded(["a"])
        let writer = FakeWriter()
        await writer.hold()
        let sync = await synced(store, writer)
        await sync.setMarkedUnread(["a"], unread: true)
        try await waitForCalls(writer, 1)
        let read = await sync.readStarting(["a"])
        await sync.noteRead(["a"], upTo: ["a": 4], since: read)
        // The journal was marked already: the POST changed nothing, and
        // its answer lists no change.
        await writer.release()
        await sync.waitUntilIdle()
        // While the unmark after the read waits for the marker: the read
        // clears the mark, then another device marks it.
        await sync.apply(UnreadMarksDelta(changes: [UnreadMarkChange(convoID: "a", markedUnread: false, unreadCount: 0)], at: 30))
        await sync.apply(UnreadMarksDelta(changes: [UnreadMarkChange(convoID: "a", markedUnread: true, unreadCount: 1)], at: 40))
        await sync.readSettled(read)
        await sync.waitUntilIdle()
        let calls = await writer.calls
        XCTAssertEqual(calls.map(\.unread), [true], "no change of this device's was due: the mark is the other device's")
        XCTAssertEqual(try marked(store), ["a"])
    }

    func testAfterARelaunchTheHellosReplayOfThisDevicesMarkLeavesTheUnmarkOwed() async throws {
        let store = try seeded(["a"])
        let writer = FakeWriter()
        _ = try await landedMarkThenFailedUnmark(store, writer)
        // The app quits before the mark's change arrives; the hello brings it.
        let relaunched = UnreadMarksSync(store: store, writer: writer)
        await relaunched.applyHello(UnreadMarksDelta(changes: [UnreadMarkChange(convoID: "a", markedUnread: true, unreadCount: 1)],
                                                     at: 50))
        await relaunched.waitUntilIdle()
        let calls = await writer.calls
        XCTAssertEqual(calls.map(\.unread), [true, false, false], "the unmark is still sent")
        XCTAssertEqual(try marked(store), [])
    }

    func testAFullReplayHelloLeavesTheUnmarkOwed() async throws {
        let store = try seeded(["a"])
        let writer = FakeWriter()
        let sync = try await landedMarkThenFailedUnmark(store, writer)
        await sync.apply(UnreadMarksDelta(changes: [UnreadMarkChange(convoID: "a", markedUnread: true, unreadCount: 1)], at: 40))
        // A mirror rebuild: no cursor, so the hello lists every mark the
        // journal holds, this device's own included, in no order.
        try store.wipe()
        try store.applyColdSnapshot([ConvoSummaryDTO(id: "a", title: "a", sessionState: "done", lastSeq: 0, snippet: "",
                                                     createdAt: 0)], headSeq: 0)
        await sync.applyHello(UnreadMarksDelta(changes: [UnreadMarkChange(convoID: "a", markedUnread: true, unreadCount: 1)],
                                               at: 60))
        await sync.waitUntilIdle()
        let calls = await writer.calls
        XCTAssertEqual(calls.map(\.unread), [true, false, false], "a full list proves no other device acted")
        XCTAssertEqual(try marked(store), [])
    }

    func testWithoutJournalMarksTheyStayLocal() async throws {
        let store = try seeded(["a"])
        let writer = FakeWriter()
        let sync = UnreadMarksSync(store: store, writer: writer)
        await sync.applyHello(nil)
        await sync.setMarkedUnread(["a"], unread: true)
        await sync.waitUntilIdle()
        XCTAssertEqual(try marked(store), ["a"])
        let calls = await writer.calls
        XCTAssertTrue(calls.isEmpty)
        XCTAssertEqual(sync.helloUnreadMarksSince(), 0)
    }
}

/// The engine's wiring: `unread_marks_since` in the hello, the hello's
/// marks applied, live frames, and Mark as Read's `read_marker`.
final class JournalSyncEngineUnreadMarksTests: XCTestCase {
    private func seededStore() throws -> JournalStore {
        let store = try makeTestStore(.queue)
        try store.applyColdSnapshot([
            ConvoSummaryDTO(id: "c1", title: "c1", sessionState: "done", lastSeq: 4, snippet: "", createdAt: 0),
            ConvoSummaryDTO(id: "c2", title: "c2", sessionState: "done", lastSeq: 0, snippet: "", createdAt: 0),
        ], headSeq: 4)
        return store
    }

    private func makeEngine(_ store: JournalStore, _ socket: FakeWebSocketConnection,
                            writer: (any UnreadMarksWriting)? = nil) -> JournalSyncEngine {
        JournalSyncEngine(api: JournalAPI(serverURL: URL(string: "https://example.com")!), store: store,
                          connector: FakeConnector([socket]), token: "t", ownSender: "user:alice",
                          search: nil, backoffBaseSeconds: 0.01, unreadMarksWriter: writer)
    }

    /// Records `POST /unread-marks` instead of making it.
    private actor RecordingWriter: UnreadMarksWriting {
        var calls: [(ids: [String], unread: Bool)] = []
        func setMarkedUnread(_ convoIDs: [String], unread: Bool) async throws -> [UnreadMarkChange] {
            calls.append((convoIDs, unread))
            return []
        }
    }

    func testAMarkChosenAfterMarkReadReturnsWaitsForTheJournalToHaveTheMarker() async throws {
        let socket = FakeWebSocketConnection()
        socket.serve(#"{"kind":"control","op":"hello_ok","seq":4,"unread_marks":{"changes":[],"at":150}}"#)
        let store = try seededStore()
        let writer = RecordingWriter()
        let engine = makeEngine(store, socket, writer: writer)
        await engine.beginSync()
        try await engine.waitUntilReady()
        // The journal has not answered the ping that follows the marker.
        socket.holdPings()

        try await engine.markRead(["c1"])
        XCTAssertNotNil(sent(socket).last { $0["op"] as? String == "read_marker" })
        // Mark as Unread straight after: the marker may not be stored yet.
        await engine.unreadMarks.setMarkedUnread(["c1"], unread: true)
        for _ in 0..<100 where socket.pingCount == 0 { try await Task.sleep(for: .milliseconds(10)) }
        await engine.unreadMarks.waitUntilIdle()
        var calls = await writer.calls
        XCTAssertTrue(calls.isEmpty, "the mark waits for the journal to have the marker")
        XCTAssertEqual(try store.conversation(id: "c1")?.markedUnread, true)

        socket.releasePings()
        for _ in 0..<200 where await writer.calls.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        calls = await writer.calls
        XCTAssertEqual(calls.map(\.unread), [true], "and goes once it has")
        XCTAssertEqual(calls.first?.ids, ["c1"])
        await engine.endSync()
    }

    private func sent(_ socket: FakeWebSocketConnection) -> [[String: Any]] {
        socket.sent.compactMap { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any] }
    }

    func testHelloAsksForMarksAndAppliesTheAnswerAndFrames() async throws {
        let socket = FakeWebSocketConnection()
        socket.serve(#"{"kind":"control","op":"hello_ok","seq":4,"unread_marks":{"changes":[{"convo_id":"c1","marked_unread":true,"unread_count":1}],"at":150}}"#)
        let store = try seededStore()
        let engine = makeEngine(store, socket)
        await engine.beginSync()
        try await engine.waitUntilReady()
        XCTAssertEqual(sent(socket).first?["unread_marks_since"] as? Int64, 0, "no cursor yet: every mark")
        XCTAssertEqual(try store.conversation(id: "c1")?.displayUnreadCount, 1)
        XCTAssertEqual(try store.unreadMarksSince(), 150)

        socket.serve(#"{"kind":"unread_marks","changes":[{"convo_id":"c1","marked_unread":false,"unread_count":0},{"convo_id":"c2","marked_unread":true,"unread_count":1}],"at":250}"#)
        for _ in 0..<200 where (try? store.unreadMarksSince()) != 250 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(try store.conversation(id: "c1")?.displayUnreadCount, 0)
        XCTAssertEqual(try store.conversation(id: "c2")?.displayUnreadCount, 1)
        await engine.endSync()
    }

    func testAStoredCursorIsSentInTheHello() async throws {
        let socket = FakeWebSocketConnection()
        socket.serve(#"{"kind":"control","op":"hello_ok","seq":4,"unread_marks":{"changes":[],"at":80}}"#)
        let store = try seededStore()
        try store.setUnreadMarksSince(70)
        let engine = makeEngine(store, socket)
        await engine.beginSync()
        try await engine.waitUntilReady()
        XCTAssertEqual(sent(socket).first?["unread_marks_since"] as? Int64, 70)
        XCTAssertEqual(try store.unreadMarksSince(), 80)
        await engine.endSync()
    }

    /// Mark read with the journal's pong held, then Mark as Unread.
    private func markWhileThePongIsHeld(_ socket: FakeWebSocketConnection, _ engine: JournalSyncEngine,
                                        evenAfterClose: Bool = false) async throws {
        socket.holdPings(evenAfterClose: evenAfterClose)
        try await engine.markRead(["c1"])
        await engine.unreadMarks.setMarkedUnread(["c1"], unread: true)
        for _ in 0..<100 where socket.pingCount == 0 { try await Task.sleep(for: .milliseconds(10)) }
    }

    func testAHeldMarkWaitsForThePongHoweverLongItTakes() async throws {
        let socket = FakeWebSocketConnection()
        socket.serve(#"{"kind":"control","op":"hello_ok","seq":4,"unread_marks":{"changes":[],"at":150}}"#)
        let store = try seededStore()
        let writer = RecordingWriter()
        let engine = makeEngine(store, socket, writer: writer)
        await engine.beginSync()
        try await engine.waitUntilReady()
        try await markWhileThePongIsHeld(socket, engine)
        // A stalled journal: the pong takes longer than any timer would
        // allow, and the marker may still be waiting to be stored.
        try await Task.sleep(for: .milliseconds(5_600))
        await engine.unreadMarks.waitUntilIdle()
        var calls = await writer.calls
        XCTAssertTrue(calls.isEmpty, "no timer releases the mark ahead of the marker")

        socket.releasePings()
        for _ in 0..<200 where await writer.calls.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        calls = await writer.calls
        XCTAssertEqual(calls.map(\.unread), [true])
        await engine.endSync()
    }

    func testAHeldMarkGoesOutWhenTheSocketClosesEvenIfItsPingNeverEnds() async throws {
        let socket = FakeWebSocketConnection()
        socket.serve(#"{"kind":"control","op":"hello_ok","seq":4,"unread_marks":{"changes":[],"at":150}}"#)
        let next = FakeWebSocketConnection()
        next.serve(#"{"kind":"control","op":"hello_ok","seq":4,"unread_marks":{"changes":[],"at":150}}"#)
        let store = try seededStore()
        let writer = RecordingWriter()
        let engine = JournalSyncEngine(api: JournalAPI(serverURL: URL(string: "https://example.com")!), store: store,
                                       connector: FakeConnector([socket, next]), token: "t", ownSender: "user:alice",
                                       search: nil, backoffBaseSeconds: 0.01, unreadMarksWriter: writer)
        await engine.beginSync()
        try await engine.waitUntilReady()
        try await markWhileThePongIsHeld(socket, engine, evenAfterClose: true)

        // The socket goes; the engine reconnects. Its ping never ends, but
        // the hold does: nothing waits for a closed connection.
        socket.closeFromServer()
        for _ in 0..<200 where await writer.calls.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        let calls = await writer.calls
        XCTAssertEqual(calls.map(\.unread), [true])
        socket.releasePings()
        await engine.endSync()
    }

    func testMarkReadSendsAReadMarkerForAConversationWithNothingUnreadButItsMark() async throws {
        let socket = FakeWebSocketConnection()
        socket.serve(#"{"kind":"control","op":"hello_ok","seq":4,"unread_marks":{"changes":[{"convo_id":"c1","marked_unread":true,"unread_count":1}],"at":150}}"#)
        let store = try seededStore()
        let engine = makeEngine(store, socket)
        await engine.beginSync()
        try await engine.waitUntilReady()
        XCTAssertEqual(try store.conversation(id: "c1")?.unreadCount, 0, "no unread messages")
        XCTAssertEqual(try store.conversation(id: "c1")?.displayUnreadCount, 1)

        try await engine.markRead(["c1"])
        let marker = try XCTUnwrap(sent(socket).last { $0["op"] as? String == "read_marker" })
        XCTAssertEqual(marker["convo_id"] as? String, "c1")
        XCTAssertEqual(marker["up_to_seq"] as? Int64, 4, "the row's newest seq: no events stored")
        XCTAssertEqual(try store.conversation(id: "c1")?.displayUnreadCount, 0, "the mark is dropped at once")
        await engine.endSync()
    }

    func testMarkReadOnAConversationWithNoEventTakesTheMarkOffWithoutAMarker() async throws {
        let socket = FakeWebSocketConnection()
        // A journal without marks, so the unmark stays local and no POST
        // leaves the test; `UnreadMarksSyncTests` covers the POST itself.
        socket.serve(#"{"kind":"control","op":"hello_ok","seq":4}"#)
        let store = try seededStore()
        let engine = makeEngine(store, socket)
        await engine.beginSync()
        try await engine.waitUntilReady()
        await engine.unreadMarks.setMarkedUnread(["c2"], unread: true)
        XCTAssertEqual(try store.conversation(id: "c2")?.displayUnreadCount, 1)
        XCTAssertEqual(try store.conversation(id: "c2")?.lastSeq, 0)

        try await engine.markRead(["c2"])
        XCTAssertNil(sent(socket).last { $0["op"] as? String == "read_marker" }, "no seq to send")
        XCTAssertEqual(try store.conversation(id: "c2")?.displayUnreadCount, 0, "the mark is taken off directly")
        await engine.endSync()
    }
}
