import XCTest
import Foundation
import os
import MatronSearch
@testable import MatronJournal

/// The `forYou` sync scope (protocol "Sync scope"): the wire, the mirror's
/// record of how far each conversation is complete, and the engine.
final class SyncScopeWireTests: XCTestCase {
    func testHelloNamesTheScopeOnlyWhenGiven() throws {
        func hello(_ op: ClientOp) throws -> [String: Any] {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data(op.encoded().utf8)) as? [String: Any])
        }
        XCTAssertNil(try hello(.hello(token: "t", cursor: 1))["sync"])
        XCTAssertEqual(try hello(.hello(token: "t", cursor: 1, sync: .forYou))["sync"] as? String, "for_you")
        XCTAssertEqual(try hello(.hello(token: "t", cursor: 1, sync: .everything))["sync"] as? String, "everything")
    }

    func testHelloOKCarriesTheScopeItGot() {
        guard case let .helloOK(_, _, _, sync, _)? = ServerFrame.decode(#"{"kind":"control","op":"hello_ok","seq":3,"sync":"for_you"}"#) else {
            return XCTFail("expected hello_ok")
        }
        XCTAssertEqual(sync, .forYou)
        guard case let .helloOK(_, _, _, older, _)? = ServerFrame.decode(#"{"kind":"control","op":"hello_ok","seq":3}"#) else {
            return XCTFail("expected hello_ok")
        }
        XCTAssertNil(older, "a journal that predates sync scopes says nothing")
    }

    func testCursorFrame() {
        XCTAssertEqual(ServerFrame.decode(#"{"kind":"control","op":"cursor","seq":812}"#), .cursor(seq: 812))
        XCTAssertNil(ServerFrame.decode(#"{"kind":"control","op":"cursor"}"#))
    }

    func testTheSettingDefaultsToEverything() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "sync-scope-\(UUID().uuidString)"))
        XCTAssertEqual(SyncScope.stored(in: defaults), .everything)
        SyncScope.forYou.store(in: defaults)
        XCTAssertEqual(SyncScope.stored(in: defaults), .forYou)
        defaults.set("junk", forKey: SyncScope.defaultsKey)
        XCTAssertEqual(SyncScope.stored(in: defaults), .everything)
    }
}

final class SyncScopeStoreTests: XCTestCase {
    private func event(_ seq: Int64, _ convo: String = "c1", type: String = "text") -> JournalEvent {
        JournalEvent(seq: seq, convoID: convo, ts: Date(timeIntervalSince1970: Double(seq)), sender: "agent:box-a",
                     type: type, payloadData: Data(#"{"body":"m\#(seq)"}"#.utf8))
    }

    private func seededStore(cursor: Int64 = 0) throws -> JournalStore {
        let store = try makeTestStore(.queue)
        try store.applyColdSnapshot(["c1", "c2"].map {
            ConvoSummaryDTO(id: $0, title: $0, sessionState: "done", lastSeq: 0, snippet: "", createdAt: 0)
        }, headSeq: cursor)
        return store
    }

    func testAdvanceCursorNeverMovesBack() throws {
        let store = try seededStore(cursor: 10)
        try store.advanceCursor(to: 40)
        XCTAssertEqual(store.cursor, 40)
        try store.advanceCursor(to: 20)
        XCTAssertEqual(store.cursor, 40)
    }

    func testTheSwitchPointIsKeptFromTheFirstSwitch() throws {
        let store = try seededStore(cursor: 10)
        XCTAssertNil(try store.forYouSince())
        XCTAssertEqual(try store.syncedSeq(convoID: "c1"), 0)
        try store.markForYouStart()
        try store.advanceCursor(to: 50)
        try store.markForYouStart()
        XCTAssertEqual(try store.forYouSince(), 10)
        XCTAssertEqual(try store.syncedSeq(convoID: "c1"), 10, "every conversation is complete up to the switch")
        try store.setSyncedSeq(30, convoID: "c1")
        try store.setSyncedSeq(20, convoID: "c1")
        XCTAssertEqual(try store.syncedSeq(convoID: "c1"), 30)
        XCTAssertEqual(try store.syncedSeq(convoID: "c2"), 10)
        try store.wipe()
        XCTAssertNil(try store.forYouSince())
        XCTAssertEqual(try store.syncedSeq(convoID: "c1"), 0)
    }

    func testATailThatReachesTheMirrorKeepsItsOlderEvents() throws {
        let store = try seededStore()
        try store.insertHistory([event(1), event(2), event(3, "c2")])
        let dropped = try store.insertConversationTail([event(2), event(5), event(9)], convoID: "c1", reachesSyncedSeq: true)
        XCTAssertEqual(dropped, [])
        XCTAssertEqual(try store.events(convoID: "c1").map(\.seq), [1, 2, 5, 9])
        XCTAssertEqual(try store.syncedSeq(convoID: "c1"), 9)
    }

    func testATailBehindAGapDropsTheStrandedEventsOfThatConversationOnly() throws {
        let store = try seededStore()
        try store.insertHistory([event(1), event(2), event(3, "c2")])
        let dropped = try store.insertConversationTail([event(20), event(21)], convoID: "c1", reachesSyncedSeq: false)
        XCTAssertEqual(dropped, [1, 2])
        XCTAssertEqual(try store.events(convoID: "c1").map(\.seq), [20, 21])
        XCTAssertEqual(try store.events(convoID: "c2").map(\.seq), [3])
        XCTAssertEqual(try store.minSeq(convoID: "c1"), 20, "scrolling back pages below the new oldest event")
    }

    func testAnEventStoredAheadOfTheReplayIsCountedOnce() throws {
        let store = try seededStore(cursor: 10)
        try store.insertHistory([event(30), event(31)])
        XCTAssertEqual(try store.conversation(id: "c1")?.unreadCount, 2)
        XCTAssertEqual(store.cursor, 10, "history never moves the cursor")
        XCTAssertTrue(try store.applyJournal(event(30)))
        XCTAssertTrue(try store.applyJournal(event(31)))
        XCTAssertTrue(try store.applyJournal(event(32)))
        XCTAssertEqual(try store.conversation(id: "c1")?.unreadCount, 3)
        XCTAssertEqual(try store.events(convoID: "c1").map(\.seq), [30, 31, 32])
        XCTAssertEqual(store.cursor, 32)
    }

    func testEventsStoredAheadForAConversationNotYetHereAreCountedWhenItArrives() throws {
        let store = try seededStore(cursor: 10)
        try store.insertHistory([event(30, "c9"), event(31, "c9")])
        XCTAssertNil(try store.conversation(id: "c9"), "history makes no conversation")
        XCTAssertTrue(try store.applyJournal(event(30, "c9")))
        XCTAssertEqual(try store.conversation(id: "c9")?.unreadCount, 2)
        XCTAssertTrue(try store.applyJournal(event(31, "c9")))
        XCTAssertEqual(try store.conversation(id: "c9")?.unreadCount, 2)
    }

    func testEventsStoredAheadAreCountedWhenASummaryMakesTheConversation() throws {
        let store = try seededStore(cursor: 10)
        try store.insertHistory([event(30, "c9"), event(31, "c9")])
        try store.refreshSummaries([ConvoSummaryDTO(id: "c9", title: "c9", sessionState: "done", lastSeq: 31,
                                                    snippet: "", createdAt: 0)])
        XCTAssertEqual(try store.conversation(id: "c9")?.unreadCount, 2)
        XCTAssertTrue(try store.applyJournal(event(30, "c9")))
        XCTAssertTrue(try store.applyJournal(event(31, "c9")))
        XCTAssertEqual(try store.conversation(id: "c9")?.unreadCount, 2)
    }

    func testARefreshAdoptsTheJournalsUnreadCountsOnlyWhenAsked() throws {
        let store = try seededStore()
        let summary = ConvoSummaryDTO(id: "c1", title: "c1", sessionState: "done", lastSeq: 5, snippet: "hi",
                                      createdAt: 0, unreadCount: 4)
        try store.refreshSummaries([summary])
        XCTAssertEqual(try store.conversation(id: "c1")?.unreadCount, 0)
        try store.refreshSummaries([summary], adoptUnread: true)
        XCTAssertEqual(try store.conversation(id: "c1")?.unreadCount, 4)
        let fresh = ConvoSummaryDTO(id: "c3", title: "c3", sessionState: "done", lastSeq: 6, snippet: "",
                                    createdAt: 0, unreadCount: 2)
        try store.refreshSummaries([fresh], adoptUnread: true)
        XCTAssertEqual(try store.conversation(id: "c3")?.unreadCount, 2)
    }
}

/// Serves `GET /convo/:id/messages` pages from `events`, newest first, the
/// way the journal pages them, and records each request.
final class MessagesStubURLProtocol: URLProtocol {
    private struct State {
        var events: [[String: Any]] = []
        var requests: [URLRequest] = []
        var failuresLeft = 0
        var holdNextFor: String?
        var holdNextSnapshot = false
        var held: (() -> Void)?
    }
    /// The engine's requests land on URLSession's queue while a test reads.
    private static let state = OSAllocatedUnfairLock(uncheckedState: State())

    static var events: [[String: Any]] {
        get { state.withLockUnchecked { $0.events } }
        set { state.withLockUnchecked { $0.events = newValue } }
    }
    /// How many `/messages` requests answer 500 before the stub serves pages.
    static var failuresLeft: Int {
        get { state.withLockUnchecked { $0.failuresLeft } }
        set { state.withLockUnchecked { $0.failuresLeft = newValue } }
    }
    /// The next `/messages` request for this conversation is answered with
    /// the page as it stood when it arrived, but only on `releaseHeld()`.
    static var holdNextFor: String? {
        get { state.withLockUnchecked { $0.holdNextFor } }
        set { state.withLockUnchecked { $0.holdNextFor = newValue } }
    }
    /// The next `/snapshot` request is answered only on `releaseHeld()`.
    static var holdNextSnapshot: Bool {
        get { state.withLockUnchecked { $0.holdNextSnapshot } }
        set { state.withLockUnchecked { $0.holdNextSnapshot = newValue } }
    }
    static var isHolding: Bool { state.withLockUnchecked { $0.held != nil } }
    static func releaseHeld() {
        let answer = state.withLockUnchecked { s -> (() -> Void)? in
            defer { s.held = nil }
            return s.held
        }
        answer?()
    }
    static func reset() { state.withLockUnchecked { $0 = State() } }
    /// The conversation fetches only; every connect also asks for `/snapshot`.
    static var messageRequests: [URLRequest] {
        state.withLockUnchecked { $0.requests }.filter { $0.url?.path.hasSuffix("/messages") == true }
    }

    static var snapshotRequests: Int {
        state.withLockUnchecked { $0.requests }.filter { $0.url?.path.hasSuffix("/snapshot") == true }.count
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let failing = Self.state.withLockUnchecked { s -> Bool in
            s.requests.append(request)
            guard request.url?.path.hasSuffix("/messages") == true, s.failuresLeft > 0 else { return false }
            s.failuresLeft -= 1
            return true
        }
        let items = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let limit = items.first { $0.name == "limit" }?.value.flatMap(Int.init) ?? 50
        let before = items.first { $0.name == "before_seq" }?.value.flatMap(Int64.init)
        guard request.url?.path.hasSuffix("/messages") == true else {
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            let answer = { [client] in
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: Data("{}".utf8))
                client?.urlProtocolDidFinishLoading(self)
            }
            let held = Self.state.withLockUnchecked { s -> Bool in
                guard s.holdNextSnapshot, request.url?.path.hasSuffix("/snapshot") == true else { return false }
                s.holdNextSnapshot = false
                s.held = answer
                return true
            }
            if !held { answer() }
            return
        }
        if failing {
            let response = HTTPURLResponse(url: request.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data("{}".utf8))
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        let page = Self.events
            .filter { before == nil || (($0["seq"] as? Int64) ?? 0) < before! }
            .suffix(limit)
        let body = try! JSONSerialization.data(withJSONObject: ["events": Array(page)])
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                                       headerFields: ["Content-Type": "application/json"])!
        let answer = { [client] in
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
        }
        let held = Self.state.withLockUnchecked { s -> Bool in
            guard let convo = s.holdNextFor, request.url?.path.contains("/convo/\(convo)/") == true else { return false }
            s.holdNextFor = nil
            s.held = answer
            return true
        }
        if !held { answer() }
    }
    override func stopLoading() {}
}

final class SyncScopeEngineTests: XCTestCase {
    override func setUp() {
        MessagesStubURLProtocol.reset()
    }

    private func stubbedAPI() -> JournalAPI {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MessagesStubURLProtocol.self]
        return JournalAPI(serverURL: URL(string: "https://chat.example.com")!,
                          urlSession: URLSession(configuration: config), token: "t")
    }

    private func seededStore(cursor: Int64) throws -> JournalStore {
        let store = try makeTestStore(.queue)
        try store.applyColdSnapshot(["c1", "coord"].map {
            ConvoSummaryDTO(id: $0, title: $0, sessionState: "done", lastSeq: 0, snippet: "", createdAt: 0)
        }, headSeq: cursor)
        return store
    }

    private func sentJSON(_ socket: FakeWebSocketConnection) -> [[String: Any]] {
        socket.sent.compactMap { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any] }
    }

    private func until(_ what: String, _ condition: () throws -> Bool) async throws {
        for _ in 0..<300 {
            if (try? condition()) == true { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("timed out waiting for \(what)")
    }

    private func frame(_ seq: Int64, _ convo: String, _ type: String = "text") -> [String: Any] {
        ["kind": "journal", "seq": seq, "convo_id": convo, "ts": seq * 1000, "sender": "agent:box-a",
         "type": type, "payload": ["body": "m\(seq)"]]
    }

    private func serve(_ socket: FakeWebSocketConnection, _ obj: [String: Any]) throws {
        socket.serve(String(decoding: try JSONSerialization.data(withJSONObject: obj), as: UTF8.self))
    }

    func testAForYouReplayEndsAtTheHeadTheCursorFrameNames() async throws {
        let socket = FakeWebSocketConnection()
        let store = try seededStore(cursor: 10)
        let stats = SyncStatsRecorder(defaults: UserDefaults(suiteName: "stats-\(UUID().uuidString)")!)
        let engine = JournalSyncEngine(api: stubbedAPI(), store: store, connector: FakeConnector([socket]), token: "t",
                                       ownSender: "user:alice", search: nil, backoffBaseSeconds: 0.01,
                                       syncScope: .forYou, stats: stats)
        socket.serve(#"{"kind":"control","op":"hello_ok","seq":100,"sync":"for_you"}"#)
        try serve(socket, frame(42, "c1", "item"))
        try serve(socket, frame(57, "coord"))
        socket.serve(#"{"kind":"control","op":"cursor","seq":100}"#)
        await engine.beginSync()
        try await engine.waitUntilReady()
        XCTAssertEqual(sentJSON(socket).first?["sync"] as? String, "for_you")
        XCTAssertEqual(store.cursor, 100)
        XCTAssertEqual(try store.events(convoID: "coord").map(\.seq), [57])
        XCTAssertTrue(sentJSON(socket).contains { $0["op"] as? String == "ack" && $0["cursor"] as? Int64 == 100 })
        XCTAssertEqual(stats.snapshot().today.events, 2)
        XCTAssertEqual(stats.snapshot().today.catchUps, 1)
        await engine.endSync()
    }

    /// The app is frozen mid-catch-up and, on waking, the replay finishes
    /// before the ticker runs again. The gap since the last tick still
    /// shows the freeze, so the catch-up is left out.
    func testACatchUpThatSpansAFreezeIsNotCounted() async throws {
        let stats = try await catchUpStats(tick: .seconds(60), freezeLimit: .milliseconds(20))
        XCTAssertEqual(stats.catchUps, 0)
        XCTAssertEqual(stats.catchUpSeconds, 0)
    }

    /// A catch-up the process ran through: the ticker kept up, so it counts.
    func testACatchUpThatKeepsTickingCounts() async throws {
        let stats = try await catchUpStats(tick: .milliseconds(10), freezeLimit: .seconds(5))
        XCTAssertEqual(stats.catchUps, 1)
        XCTAssertGreaterThan(stats.catchUpSeconds, 0)
    }

    /// Starts a catch-up, holds it open for a moment, then ends it.
    private func catchUpStats(tick: Duration, freezeLimit: Duration) async throws -> SyncDayStats {
        let socket = FakeWebSocketConnection()
        let stats = SyncStatsRecorder(defaults: UserDefaults(suiteName: "stats-\(UUID().uuidString)")!)
        let engine = JournalSyncEngine(api: stubbedAPI(), store: try seededStore(cursor: 10),
                                       connector: FakeConnector([socket]), token: "t", ownSender: "user:alice",
                                       search: nil, backoffBaseSeconds: 0.01, syncScope: .forYou, stats: stats)
        await engine.setCatchUpTimer(tick: tick, freezeLimit: freezeLimit)
        socket.serve(#"{"kind":"control","op":"hello_ok","seq":100,"sync":"for_you"}"#)
        try serve(socket, frame(42, "c1"))
        await engine.beginSync()
        for await state in engine.stateStream() {
            if case .catchingUp = state { break }
        }
        try await Task.sleep(for: .milliseconds(100))
        socket.serve(#"{"kind":"control","op":"cursor","seq":100}"#)
        try await engine.waitUntilReady()
        await engine.endSync()
        return stats.snapshot().today
    }

    func testABackgroundWakeIsOnDiskAtOnce() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "stats-\(UUID().uuidString)"))
        let stats = SyncStatsRecorder(defaults: defaults)
        // Starts the write interval, so only an immediate write can pass.
        stats.noteEvents(1)
        stats.noteBackgroundWake()
        XCTAssertEqual(SyncStatsRecorder(defaults: defaults).snapshot().today.backgroundWakes, 1)
    }

    func testFlushWritesWhatTheIntervalHeldBack() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "stats-\(UUID().uuidString)"))
        let stats = SyncStatsRecorder(defaults: defaults)
        stats.noteBackgroundWake()
        stats.noteEvents(3)
        stats.noteCatchUp(seconds: 2)
        stats.flush()
        let stored = SyncStatsRecorder(defaults: defaults).snapshot().today
        XCTAssertEqual(stored.backgroundWakes, 1)
        XCTAssertEqual(stored.events, 3)
        XCTAssertEqual(stored.catchUps, 1)
    }

    func testADayStoredBeforeWakesWereCountedStillDecodes() throws {
        let stored = Data(#"{"events":7,"catchUps":2,"catchUpSeconds":3.5,"conversationFetches":1}"#.utf8)
        let day = try JSONDecoder().decode(SyncDayStats.self, from: stored)
        XCTAssertEqual(day.events, 7)
        XCTAssertEqual(day.catchUps, 2)
        XCTAssertEqual(day.catchUpSeconds, 3.5)
        XCTAssertEqual(day.conversationFetches, 1)
        XCTAssertEqual(day.backgroundWakes, 0)
    }

    func testOpeningAConversationFetchesWhatItIsMissing() async throws {
        let socket = FakeWebSocketConnection()
        let store = try seededStore(cursor: 10)
        try store.markForYouStart()
        try store.insertHistory([JournalEvent(frameObject: frame(5, "c1"))!])
        // The journal has 5 (already here), 30 and 31 for c1.
        MessagesStubURLProtocol.events = [frame(5, "c1"), frame(30, "c1"), frame(31, "c1")]
        let engine = JournalSyncEngine(api: stubbedAPI(), store: store, connector: FakeConnector([socket]), token: "t",
                                       ownSender: "user:alice", search: nil, backoffBaseSeconds: 0.01,
                                       syncScope: .forYou)
        socket.serve(#"{"kind":"control","op":"hello_ok","seq":40,"sync":"for_you"}"#)
        socket.serve(#"{"kind":"control","op":"cursor","seq":40}"#)
        await engine.beginSync()
        try await engine.waitUntilReady()
        await engine.registerViewer(UUID(), convoID: "c1")
        try await until("the fetch") { try store.events(convoID: "c1").map(\.seq) == [5, 30, 31] }
        XCTAssertEqual(MessagesStubURLProtocol.messageRequests.count, 1, "one page reached the stored events")
        XCTAssertEqual(try store.syncedSeq(convoID: "c1"), 31)
        await engine.endSync()
    }

    private func connectedEngine(scope: SyncScope, beforeConnect: (JournalSyncEngine) async -> Void = { _ in }) async throws -> JournalSyncEngine {
        let socket = FakeWebSocketConnection()
        let store = try seededStore(cursor: 10)
        let engine = JournalSyncEngine(api: stubbedAPI(), store: store, connector: FakeConnector([socket]), token: "t",
                                       ownSender: "user:alice", search: nil, backoffBaseSeconds: 0.01,
                                       syncScope: scope)
        if scope == .forYou {
            socket.serve(#"{"kind":"control","op":"hello_ok","seq":10,"sync":"for_you"}"#)
            socket.serve(#"{"kind":"control","op":"cursor","seq":10}"#)
        } else {
            socket.serve(#"{"kind":"control","op":"hello_ok","seq":10}"#)
        }
        await beforeConnect(engine)
        await engine.beginSync()
        try await engine.waitUntilReady()
        return engine
    }

    func testOnForYouAConnectDoesNotFetchTheConversationList() async throws {
        let engine = try await connectedEngine(scope: .forYou)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(MessagesStubURLProtocol.snapshotRequests, 0, "nothing on screen reads the list")
        await engine.endSync()
    }

    func testOnForYouAConnectFetchesTheListWhileTheChatListIsOnScreen() async throws {
        let engine = try await connectedEngine(scope: .forYou) { engine in
            await engine.chatListAppeared(UUID())
        }
        try await until("the connect's list fetch") { MessagesStubURLProtocol.snapshotRequests == 2 }
        await engine.endSync()
    }

    func testOnForYouAListLeftOnScreenInTheBackgroundDoesNotFetchOnAWake() async {
        let activity = AppActivity(active: false)
        let engine = JournalSyncEngine(api: stubbedAPI(), store: try! seededStore(cursor: 10),
                                       connector: FakeConnector([]), token: "t", ownSender: "user:alice",
                                       search: nil, syncScope: .forYou, activity: activity)
        await engine.chatListAppeared(UUID())
        let inBackground = await engine.refreshesSummariesOnConnect
        XCTAssertFalse(inBackground)
        activity.setActive(true)
        let inFront = await engine.refreshesSummariesOnConnect
        XCTAssertTrue(inFront)
    }

    func testAListFetchThatLandsAfterABackgroundReconnectDoesNotMarkTheListCurrent() async throws {
        let activity = AppActivity(active: true)
        let socket = FakeWebSocketConnection()
        let engine = JournalSyncEngine(api: stubbedAPI(), store: try seededStore(cursor: 10),
                                       connector: FakeConnector([socket]), token: "t", ownSender: "user:alice",
                                       search: nil, backoffBaseSeconds: 0.01, syncScope: .forYou,
                                       activity: activity)
        MessagesStubURLProtocol.holdNextSnapshot = true
        let appeared = Task { await engine.chatListAppeared(UUID()) }
        try await until("the list's fetch is in flight") { MessagesStubURLProtocol.isHolding }

        // The app goes to the background and a wake reconnects: that socket
        // does not fetch the list, so what it missed is not in the summaries.
        activity.setActive(false)
        socket.serve(#"{"kind":"control","op":"hello_ok","seq":10,"sync":"for_you"}"#)
        socket.serve(#"{"kind":"control","op":"cursor","seq":10}"#)
        await engine.beginSync()
        try await engine.waitUntilReady()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(MessagesStubURLProtocol.snapshotRequests, 1, "the background connect fetches nothing")

        // The older fetch lands afterwards.
        MessagesStubURLProtocol.releaseHeld()
        await appeared.value

        activity.setActive(true)
        await engine.refreshSummariesForList()
        XCTAssertEqual(MessagesStubURLProtocol.snapshotRequests, 2,
                       "the list fetches again: the older fetch predates the reconnect")
        await engine.endSync()
    }

    func testOnForYouAChatListThatLeftNoLongerCounts() async {
        let engine = JournalSyncEngine(api: stubbedAPI(), store: try! seededStore(cursor: 10),
                                       connector: FakeConnector([]), token: "t", ownSender: "user:alice",
                                       search: nil, syncScope: .forYou)
        let token = UUID()
        await engine.chatListAppeared(token)
        let onScreen = await engine.refreshesSummariesOnConnect
        XCTAssertTrue(onScreen)
        await engine.chatListDisappeared(token)
        let gone = await engine.refreshesSummariesOnConnect
        XCTAssertFalse(gone)
    }

    func testOnEverythingAConnectFetchesTheConversationList() async throws {
        let engine = try await connectedEngine(scope: .everything)
        try await until("the list fetch") { MessagesStubURLProtocol.snapshotRequests == 1 }
        await engine.endSync()
    }

    func testOnEverythingOpeningAConversationFetchesNothing() async throws {
        let socket = FakeWebSocketConnection()
        let store = try seededStore(cursor: 10)
        let engine = JournalSyncEngine(api: stubbedAPI(), store: store, connector: FakeConnector([socket]), token: "t",
                                       ownSender: "user:alice", search: nil, backoffBaseSeconds: 0.01)
        socket.serve(#"{"kind":"control","op":"hello_ok","seq":10}"#)
        await engine.beginSync()
        try await engine.waitUntilReady()
        await engine.registerViewer(UUID(), convoID: "c1")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(MessagesStubURLProtocol.messageRequests.count, 0)
        XCTAssertEqual(sentJSON(socket).first?["sync"] as? String, "everything",
                       "named, so a device switched back is cleared on the journal")
        await engine.endSync()
    }

    func testAChatOpenedDuringTheReplayIsFetchedOnlyAfterIt() async throws {
        let socket = FakeWebSocketConnection()
        let store = try seededStore(cursor: 10)
        try store.markForYouStart()
        MessagesStubURLProtocol.events = [frame(30, "c1")]
        let engine = JournalSyncEngine(api: stubbedAPI(), store: store, connector: FakeConnector([socket]), token: "t",
                                       ownSender: "user:alice", search: nil, backoffBaseSeconds: 0.01,
                                       syncScope: .forYou)
        socket.serve(#"{"kind":"control","op":"hello_ok","seq":40,"sync":"for_you"}"#)
        let states = engine.stateStream()
        await engine.beginSync()
        for await state in states { if case .catchingUp = state { break } }
        await engine.registerViewer(UUID(), convoID: "c1")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(MessagesStubURLProtocol.messageRequests.count, 0, "the replay is still running")
        socket.serve(#"{"kind":"control","op":"cursor","seq":40}"#)
        try await until("the fetch") { try store.events(convoID: "c1").map(\.seq) == [30] }
        await engine.endSync()
    }

    /// On "For you only" the socket carries `session_status` for the
    /// Coordinator conversation and no other, so only its stored state is
    /// live. On "Everything" every conversation's is.
    func testOnlyTheCoordinatorsSessionStateIsLiveOnForYou() async throws {
        let socket = FakeWebSocketConnection()
        let store = try seededStore(cursor: 10)
        let engine = JournalSyncEngine(api: stubbedAPI(), store: store, connector: FakeConnector([socket]), token: "t",
                                       ownSender: "user:alice", search: nil, backoffBaseSeconds: 0.01,
                                       syncScope: .forYou)
        socket.serve(#"{"kind":"control","op":"hello_ok","seq":10,"sync":"for_you","coordinator_convo_id":"c-coord"}"#)
        socket.serve(#"{"kind":"control","op":"cursor","seq":10}"#)
        await engine.beginSync()
        try await engine.waitUntilReady()
        let coordinator = await engine.followsSessionStateLive(convoID: "c-coord")
        let other = await engine.followsSessionStateLive(convoID: "c1")
        XCTAssertTrue(coordinator)
        XCTAssertFalse(other)
        await engine.endSync()

        let everything = JournalSyncEngine(api: stubbedAPI(), store: try seededStore(cursor: 10),
                                           connector: FakeConnector([]), token: "t", ownSender: "user:alice",
                                           search: nil, syncScope: .everything)
        let live = await everything.followsSessionStateLive(convoID: "c1")
        XCTAssertTrue(live)
    }

    /// An item thread follows the conversation its replies queue in. On
    /// "For you only" that views the conversation, so its queued cards are
    /// fetched and then carried, and letting go stops viewing it. The
    /// Coordinator's conversation, already carried, takes no hold.
    func testFollowingAConversationViewsItOnlyWhereItIsNotCarried() async throws {
        let socket = FakeWebSocketConnection()
        let store = try seededStore(cursor: 10)
        try store.markForYouStart()
        MessagesStubURLProtocol.events = [frame(30, "c1")]
        let engine = JournalSyncEngine(api: stubbedAPI(), store: store, connector: FakeConnector([socket]), token: "t",
                                       ownSender: "user:alice", search: nil, backoffBaseSeconds: 0.01,
                                       syncScope: .forYou)
        socket.serve(#"{"kind":"control","op":"hello_ok","seq":40,"sync":"for_you","coordinator_convo_id":"c-coord"}"#)
        socket.serve(#"{"kind":"control","op":"cursor","seq":40}"#)
        await engine.beginSync()
        try await engine.waitUntilReady()
        func viewing() -> [String]? {
            sentJSON(socket).last(where: { $0["op"] as? String == "viewing" })?["convo_ids"] as? [String]
        }

        let coordinator = await engine.followConversation(UUID(), convoID: "c-coord")
        XCTAssertFalse(coordinator, "the socket already carries the Coordinator's conversation")
        XCTAssertNil(viewing())

        let token = UUID()
        let took = await engine.followConversation(token, convoID: "c1")
        XCTAssertTrue(took)
        try await until("the fetch") { try store.events(convoID: "c1").map(\.seq) == [30] }
        XCTAssertEqual(viewing(), ["c1"])

        // Chats on screen come first under the journal's cap of four: the
        // followed conversation is the one left out, not a chat.
        let chats = (1...4).map { _ in UUID() }
        for (chat, id) in zip(chats, ["a", "b", "c", "d"]) { await engine.registerViewer(chat, convoID: id) }
        XCTAssertEqual(viewing(), ["a", "b", "c", "d"])
        XCTAssertEqual(sentJSON(socket).last(where: { $0["op"] as? String == "viewing" })?["convo_id"] as? String, "d")
        await engine.unregisterViewer(chats[0])
        XCTAssertEqual(viewing(), ["c1", "b", "c", "d"])
        for chat in chats.dropFirst() { await engine.unregisterViewer(chat) }

        await engine.unfollowConversation(token)
        XCTAssertEqual(viewing(), [])
        let empty = await engine.followConversation(UUID(), convoID: "")
        XCTAssertFalse(empty, "an item with no origin conversation here")
        await engine.endSync()

        let everything = JournalSyncEngine(api: stubbedAPI(), store: try seededStore(cursor: 10),
                                           connector: FakeConnector([]), token: "t", ownSender: "user:alice",
                                           search: nil, syncScope: .everything)
        let onEverything = await everything.followConversation(UUID(), convoID: "c1")
        XCTAssertFalse(onEverything)
    }

    func testSwitchingBackToEverythingRebuildsTheMirror() async throws {
        let first = FakeWebSocketConnection()
        let second = FakeWebSocketConnection()
        let store = try seededStore(cursor: 10)
        let engine = JournalSyncEngine(api: stubbedAPI(), store: store, connector: FakeConnector([first, second]),
                                       token: "t", ownSender: "user:alice", search: nil, backoffBaseSeconds: 0.01,
                                       syncScope: .forYou)
        first.serve(#"{"kind":"control","op":"hello_ok","seq":10,"sync":"for_you"}"#)
        first.serve(#"{"kind":"control","op":"cursor","seq":10}"#)
        await engine.beginSync()
        try await engine.waitUntilReady()
        second.serve(#"{"kind":"control","op":"hello_ok","seq":10,"sync":"everything"}"#)
        await engine.setSyncScope(.everything)
        try await until("the second hello") { !second.sent.isEmpty }
        XCTAssertEqual(sentJSON(second).first?["sync"] as? String, "everything")
        XCTAssertEqual(try store.conversations().map(\.id), [], "rebuilt from the (empty) snapshot")
        await engine.endSync()
    }

    func testAGapLongerThanTheFetchDropsTheStrandedEvents() async throws {
        let socket = FakeWebSocketConnection()
        let store = try seededStore(cursor: 10)
        try store.markForYouStart()
        try store.insertHistory([JournalEvent(frameObject: frame(5, "c1"))!])
        MessagesStubURLProtocol.events = [frame(5, "c1")] + (100..<800).map { frame(Int64($0), "c1") }
        let engine = JournalSyncEngine(api: stubbedAPI(), store: store, connector: FakeConnector([socket]), token: "t",
                                       ownSender: "user:alice", search: nil, backoffBaseSeconds: 0.01,
                                       syncScope: .forYou)
        socket.serve(#"{"kind":"control","op":"hello_ok","seq":900,"sync":"for_you"}"#)
        socket.serve(#"{"kind":"control","op":"cursor","seq":900}"#)
        await engine.beginSync()
        try await engine.waitUntilReady()
        await engine.registerViewer(UUID(), convoID: "c1")
        try await until("the fetch") { try store.minSeq(convoID: "c1") == 200 }
        XCTAssertEqual(MessagesStubURLProtocol.messageRequests.count, JournalSyncEngine.conversationMaxPages)
        XCTAssertEqual(try store.events(convoID: "c1").count, 600)
        await engine.endSync()
    }

    func testTheDroppedEventsLeaveTheSearchIndex() async throws {
        let socket = FakeWebSocketConnection()
        let store = try seededStore(cursor: 10)
        try store.markForYouStart()
        try store.insertHistory([JournalEvent(frameObject: frame(5, "c1"))!])
        MessagesStubURLProtocol.events = [frame(5, "c1")] + (100..<800).map { frame(Int64($0), "c1") }
        let search = RemovalRecordingSearch()
        let engine = JournalSyncEngine(api: stubbedAPI(), store: store, connector: FakeConnector([socket]), token: "t",
                                       ownSender: "user:alice", search: search, backoffBaseSeconds: 0.01,
                                       syncScope: .forYou)
        socket.serve(#"{"kind":"control","op":"hello_ok","seq":900,"sync":"for_you"}"#)
        socket.serve(#"{"kind":"control","op":"cursor","seq":900}"#)
        await engine.beginSync()
        try await engine.waitUntilReady()
        await engine.registerViewer(UUID(), convoID: "c1")
        for _ in 0..<300 where await search.removed.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        let removed = await search.removed
        XCTAssertEqual(removed, ["5"])
        await engine.endSync()
    }

    func testAFailedFetchIsRetriedWhileTheChatStaysOpen() async throws {
        let socket = FakeWebSocketConnection()
        let store = try seededStore(cursor: 10)
        try store.markForYouStart()
        MessagesStubURLProtocol.events = [frame(30, "c1")]
        MessagesStubURLProtocol.failuresLeft = 2
        let engine = JournalSyncEngine(api: stubbedAPI(), store: store, connector: FakeConnector([socket]), token: "t",
                                       ownSender: "user:alice", search: nil, backoffBaseSeconds: 0.01,
                                       syncScope: .forYou)
        socket.serve(#"{"kind":"control","op":"hello_ok","seq":40,"sync":"for_you"}"#)
        socket.serve(#"{"kind":"control","op":"cursor","seq":40}"#)
        await engine.beginSync()
        try await engine.waitUntilReady()
        await engine.registerViewer(UUID(), convoID: "c1")
        try await until("the third attempt") { try store.events(convoID: "c1").map(\.seq) == [30] }
        XCTAssertEqual(MessagesStubURLProtocol.messageRequests.count, 3)
        await engine.endSync()
    }

    func testAFetchForAClosedChatIsNotRetried() async throws {
        let socket = FakeWebSocketConnection()
        let store = try seededStore(cursor: 10)
        try store.markForYouStart()
        MessagesStubURLProtocol.events = [frame(30, "c1")]
        MessagesStubURLProtocol.failuresLeft = 1
        let engine = JournalSyncEngine(api: stubbedAPI(), store: store, connector: FakeConnector([socket]), token: "t",
                                       ownSender: "user:alice", search: nil, backoffBaseSeconds: 0.2,
                                       syncScope: .forYou)
        socket.serve(#"{"kind":"control","op":"hello_ok","seq":40,"sync":"for_you"}"#)
        socket.serve(#"{"kind":"control","op":"cursor","seq":40}"#)
        await engine.beginSync()
        try await engine.waitUntilReady()
        let token = UUID()
        await engine.registerViewer(token, convoID: "c1")
        try await until("the failed attempt") { MessagesStubURLProtocol.messageRequests.count == 1 }
        await engine.unregisterViewer(token)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(MessagesStubURLProtocol.messageRequests.count, 1)
        await engine.endSync()
    }

    func testAChatPushedOutOfTheViewedSetIsNotMarkedComplete() async throws {
        let socket = FakeWebSocketConnection()
        let store = try seededStore(cursor: 10)
        try store.markForYouStart()
        MessagesStubURLProtocol.events = [frame(30, "c1"), frame(31, "c1")]
        let engine = JournalSyncEngine(api: stubbedAPI(), store: store, connector: FakeConnector([socket]), token: "t",
                                       ownSender: "user:alice", search: nil, backoffBaseSeconds: 0.01,
                                       syncScope: .forYou)
        socket.serve(#"{"kind":"control","op":"hello_ok","seq":40,"sync":"for_you"}"#)
        socket.serve(#"{"kind":"control","op":"cursor","seq":40}"#)
        await engine.beginSync()
        try await engine.waitUntilReady()
        let first = UUID()
        await engine.registerViewer(first, convoID: "c1")
        try await until("the fetch") { try store.syncedSeq(convoID: "c1") == 31 }
        // The journal carries four: the fifth chat pushes c1 out.
        for convo in ["c2", "c3", "c4", "c5"] { await engine.registerViewer(UUID(), convoID: convo) }
        try await until("the other fetches") { MessagesStubURLProtocol.messageRequests.count == 5 }
        try store.advanceCursor(to: 60)
        await engine.unregisterViewer(first)
        XCTAssertEqual(try store.syncedSeq(convoID: "c1"), 31, "c1 missed what came after it left the set")
        await engine.endSync()
    }

    func testAReconnectJudgesCompletenessByItsOwnViewedSet() async throws {
        let first = FakeWebSocketConnection(), second = FakeWebSocketConnection()
        let store = try seededStore(cursor: 10)
        try store.markForYouStart()
        MessagesStubURLProtocol.events = [frame(30, "c1"), frame(31, "c1")]
        let engine = JournalSyncEngine(api: stubbedAPI(), store: store, connector: FakeConnector([first, second]),
                                       token: "t", ownSender: "user:alice", search: nil, backoffBaseSeconds: 0.01,
                                       syncScope: .forYou)
        first.serve(#"{"kind":"control","op":"hello_ok","seq":40,"sync":"for_you"}"#)
        first.serve(#"{"kind":"control","op":"cursor","seq":40}"#)
        await engine.beginSync()
        try await engine.waitUntilReady()
        let c1 = UUID()
        await engine.registerViewer(c1, convoID: "c1")
        for convo in ["c2", "c3", "c4", "c5"] { await engine.registerViewer(UUID(), convoID: convo) }
        // Focusing c1 brings it back into the set on this socket only.
        await engine.resendViewing(for: "c1")
        try await until("the fetches") { MessagesStubURLProtocol.messageRequests.count >= 6 }
        // The next socket names the four most recent: c1 is not among them.
        second.serve(#"{"kind":"control","op":"hello_ok","seq":40,"sync":"for_you"}"#)
        second.serve(#"{"kind":"control","op":"cursor","seq":40}"#)
        first.closeFromServer()
        try await until("the second socket's catch-ups") { MessagesStubURLProtocol.messageRequests.count >= 10 }
        try await Task.sleep(for: .milliseconds(100))
        try store.advanceCursor(to: 60)
        await engine.unregisterViewer(c1)
        XCTAssertEqual(try store.syncedSeq(convoID: "c1"), 31, "the second socket never carried c1")
        await engine.endSync()
    }

    func testAChatCarriedAgainWhileItsFetchRunsIsFetchedAgain() async throws {
        let socket = FakeWebSocketConnection()
        let store = try seededStore(cursor: 10)
        try store.markForYouStart()
        MessagesStubURLProtocol.events = [frame(30, "c1"), frame(31, "c1")]
        MessagesStubURLProtocol.holdNextFor = "c1"
        let engine = JournalSyncEngine(api: stubbedAPI(), store: store, connector: FakeConnector([socket]), token: "t",
                                       ownSender: "user:alice", search: nil, backoffBaseSeconds: 0.01,
                                       syncScope: .forYou)
        socket.serve(#"{"kind":"control","op":"hello_ok","seq":40,"sync":"for_you"}"#)
        socket.serve(#"{"kind":"control","op":"cursor","seq":40}"#)
        await engine.beginSync()
        try await engine.waitUntilReady()
        let c1 = UUID()
        await engine.registerViewer(c1, convoID: "c1")
        try await until("c1's first fetch") { MessagesStubURLProtocol.isHolding }
        // While that fetch is out, c5 pushes c1 out of the set and focusing
        // brings it back. In between the socket did not carry c1, and the
        // held page predates what landed then.
        for convo in ["c2", "c3", "c4", "c5"] { await engine.registerViewer(UUID(), convoID: convo) }
        MessagesStubURLProtocol.events.append(frame(35, "c1"))
        await engine.resendViewing(for: "c1")
        MessagesStubURLProtocol.releaseHeld()
        try await until("c1 fetched again") {
            MessagesStubURLProtocol.messageRequests.filter { $0.url?.path.contains("/convo/c1/") == true }.count == 2
        }
        try await until("the gap's event") { try store.events(convoID: "c1").map(\.seq) == [30, 31, 35] }
        try store.advanceCursor(to: 60)
        await engine.unregisterViewer(c1)
        XCTAssertEqual(try store.syncedSeq(convoID: "c1"), 60, "the second fetch made c1 complete")
        // Focusing c1 pushed c2 out and closing c1 brought it back: wait for
        // that fetch too, so it does not land in the next test.
        let fetched = { MessagesStubURLProtocol.messageRequests.compactMap { $0.url?.pathComponents.dropLast().last }.sorted() }
        try await until("every fetch") { fetched() == ["c1", "c1", "c2", "c2", "c3", "c4", "c5"] }
        await engine.endSync()
    }

    func testAChatClosedAndReopenedWhileItsFetchRunsIsFetchedAgain() async throws {
        let socket = FakeWebSocketConnection()
        let store = try seededStore(cursor: 10)
        try store.markForYouStart()
        MessagesStubURLProtocol.events = [frame(30, "c1"), frame(31, "c1")]
        MessagesStubURLProtocol.holdNextFor = "c1"
        let engine = JournalSyncEngine(api: stubbedAPI(), store: store, connector: FakeConnector([socket]), token: "t",
                                       ownSender: "user:alice", search: nil, backoffBaseSeconds: 0.01,
                                       syncScope: .forYou)
        socket.serve(#"{"kind":"control","op":"hello_ok","seq":40,"sync":"for_you"}"#)
        socket.serve(#"{"kind":"control","op":"cursor","seq":40}"#)
        await engine.beginSync()
        try await engine.waitUntilReady()
        let first = UUID()
        await engine.registerViewer(first, convoID: "c1")
        try await until("c1's first fetch") { MessagesStubURLProtocol.isHolding }
        // Closed and opened again while that fetch is out: in between the
        // socket did not carry c1.
        await engine.unregisterViewer(first)
        MessagesStubURLProtocol.events.append(frame(35, "c1"))
        let reopened = UUID()
        await engine.registerViewer(reopened, convoID: "c1")
        MessagesStubURLProtocol.releaseHeld()
        try await until("c1 fetched again") { MessagesStubURLProtocol.messageRequests.count == 2 }
        try await until("the gap's event") { try store.events(convoID: "c1").map(\.seq) == [30, 31, 35] }
        try store.advanceCursor(to: 60)
        await engine.unregisterViewer(reopened)
        XCTAssertEqual(try store.syncedSeq(convoID: "c1"), 60, "the second fetch made c1 complete")
        await engine.endSync()
    }

    func testAJournalWithoutScopesNeverTriggersAFetch() async throws {
        let socket = FakeWebSocketConnection()
        let store = try seededStore(cursor: 10)
        MessagesStubURLProtocol.events = [frame(30, "c1")]
        let engine = JournalSyncEngine(api: stubbedAPI(), store: store, connector: FakeConnector([socket]), token: "t",
                                       ownSender: "user:alice", search: nil, backoffBaseSeconds: 0.01,
                                       syncScope: .forYou)
        // No `sync` in hello_ok: this journal carries everything.
        socket.serve(#"{"kind":"control","op":"hello_ok","seq":10}"#)
        socket.serve(#"{"kind":"control","op":"cursor","seq":10}"#)
        await engine.beginSync()
        try await engine.waitUntilReady()
        await engine.registerViewer(UUID(), convoID: "c1")
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(MessagesStubURLProtocol.messageRequests.count, 0)
        await engine.endSync()
    }

    func testClosingAChatRecordsHowFarItIsComplete() async throws {
        let socket = FakeWebSocketConnection()
        let store = try seededStore(cursor: 10)
        try store.markForYouStart()
        MessagesStubURLProtocol.events = [frame(30, "c1")]
        let engine = JournalSyncEngine(api: stubbedAPI(), store: store, connector: FakeConnector([socket]), token: "t",
                                       ownSender: "user:alice", search: nil, backoffBaseSeconds: 0.01,
                                       syncScope: .forYou)
        socket.serve(#"{"kind":"control","op":"hello_ok","seq":40,"sync":"for_you"}"#)
        socket.serve(#"{"kind":"control","op":"cursor","seq":40}"#)
        await engine.beginSync()
        try await engine.waitUntilReady()
        let viewer = UUID()
        await engine.registerViewer(viewer, convoID: "c1")
        try await until("the fetch") { try store.syncedSeq(convoID: "c1") == 30 }
        // Live while it is open.
        try serve(socket, frame(45, "c1"))
        try await until("the live frame") { store.cursor == 45 }
        await engine.unregisterViewer(viewer)
        XCTAssertEqual(try store.syncedSeq(convoID: "c1"), 45)
        await engine.endSync()
    }

    // MARK: Open screen first

    private func unread(_ store: JournalStore, _ convoID: String) throws -> Int {
        try XCTUnwrap(store.conversation(id: convoID)).unreadCount
    }

    func testAChatOnScreenIsFetchedAheadOfALongReplay() async throws {
        let socket = FakeWebSocketConnection()
        let store = try seededStore(cursor: 10)
        MessagesStubURLProtocol.events = [frame(1500, "c1"), frame(1990, "c1")]
        let engine = JournalSyncEngine(api: stubbedAPI(), store: store, connector: FakeConnector([socket]), token: "t",
                                       ownSender: "user:alice", search: nil, backoffBaseSeconds: 0.01)
        socket.serve(#"{"kind":"control","op":"hello_ok","seq":2000}"#)
        await engine.registerViewer(UUID(), convoID: "c1")
        await engine.beginSync()
        try await until("the fetch") { try store.events(convoID: "c1").map(\.seq) == [1500, 1990] }
        XCTAssertEqual(store.cursor, 10, "the replay has brought nothing yet")
        XCTAssertEqual(MessagesStubURLProtocol.messageRequests.count, 1)
        XCTAssertEqual(try unread(store, "c1"), 2)
        // The replay then brings the same events, and everything else.
        try serve(socket, frame(1500, "c1"))
        try serve(socket, frame(1600, "coord"))
        try serve(socket, frame(1990, "c1"))
        try serve(socket, frame(2000, "coord"))
        try await until("the replay") { store.cursor == 2000 }
        XCTAssertEqual(try store.events(convoID: "c1").map(\.seq), [1500, 1990])
        XCTAssertEqual(try unread(store, "c1"), 2, "an event fetched ahead is counted once")
        XCTAssertEqual(try unread(store, "coord"), 2)
        await engine.endSync()
    }

    func testAChatOpenedDuringALongReplayIsFetchedAtOnce() async throws {
        let socket = FakeWebSocketConnection()
        let store = try seededStore(cursor: 10)
        MessagesStubURLProtocol.events = [frame(1990, "c1")]
        let engine = JournalSyncEngine(api: stubbedAPI(), store: store, connector: FakeConnector([socket]), token: "t",
                                       ownSender: "user:alice", search: nil, backoffBaseSeconds: 0.01)
        socket.serve(#"{"kind":"control","op":"hello_ok","seq":2000}"#)
        let states = engine.stateStream()
        await engine.beginSync()
        for await state in states { if case .catchingUp = state { break } }
        XCTAssertEqual(MessagesStubURLProtocol.messageRequests.count, 0, "nothing is on screen")
        await engine.registerViewer(UUID(), convoID: "c1")
        try await until("the fetch") { try store.events(convoID: "c1").map(\.seq) == [1990] }
        XCTAssertEqual(store.cursor, 10)
        await engine.endSync()
    }

    func testAShortReplayFetchesNothing() async throws {
        let socket = FakeWebSocketConnection()
        let store = try seededStore(cursor: 10)
        MessagesStubURLProtocol.events = [frame(30, "c1")]
        let engine = JournalSyncEngine(api: stubbedAPI(), store: store, connector: FakeConnector([socket]), token: "t",
                                       ownSender: "user:alice", search: nil, backoffBaseSeconds: 0.01)
        socket.serve(#"{"kind":"control","op":"hello_ok","seq":40}"#)
        let states = engine.stateStream()
        await engine.registerViewer(UUID(), convoID: "c1")
        await engine.beginSync()
        for await state in states { if case .catchingUp = state { break } }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(MessagesStubURLProtocol.messageRequests.count, 0, "the replay is quicker than a fetch")
        await engine.endSync()
    }

    func testTheFetchAheadStopsAtWhatTheMirrorHolds() async throws {
        let socket = FakeWebSocketConnection()
        let store = try seededStore(cursor: 10)
        try store.insertHistory([JournalEvent(frameObject: frame(5, "c1"))!])
        MessagesStubURLProtocol.events = [frame(5, "c1")] + (0..<250).map { frame(1000 + Int64($0), "c1") }
        let engine = JournalSyncEngine(api: stubbedAPI(), store: store, connector: FakeConnector([socket]), token: "t",
                                       ownSender: "user:alice", search: nil, backoffBaseSeconds: 0.01)
        socket.serve(#"{"kind":"control","op":"hello_ok","seq":2000}"#)
        await engine.registerViewer(UUID(), convoID: "c1")
        await engine.beginSync()
        try await until("the fetch") { try store.events(convoID: "c1").count == 251 }
        XCTAssertEqual(MessagesStubURLProtocol.messageRequests.count, 2, "the second page reached the cursor")
        await engine.endSync()
    }

    func testAFetchAheadThatDoesNotReachTheMirrorStoresNothing() async throws {
        let socket = FakeWebSocketConnection()
        let store = try seededStore(cursor: 10)
        try store.insertHistory([JournalEvent(frameObject: frame(5, "c1"))!])
        let pages = Int64(JournalSyncEngine.openScreenMaxPages * JournalSyncEngine.conversationPageSize)
        MessagesStubURLProtocol.events = [frame(5, "c1")] + (0..<(pages + 100)).map { frame(1000 + $0, "c1") }
        let engine = JournalSyncEngine(api: stubbedAPI(), store: store, connector: FakeConnector([socket]), token: "t",
                                       ownSender: "user:alice", search: nil, backoffBaseSeconds: 0.01)
        socket.serve(#"{"kind":"control","op":"hello_ok","seq":5000}"#)
        await engine.registerViewer(UUID(), convoID: "c1")
        await engine.beginSync()
        try await until("every page") {
            MessagesStubURLProtocol.messageRequests.count == JournalSyncEngine.openScreenMaxPages
        }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(try store.events(convoID: "c1").map(\.seq), [5],
                       "the newest events must not sit right under the old ones")
        await engine.endSync()
    }

    func testOnForYouAnAnswerThatArrivesAfterTheReplayIsDropped() async throws {
        let socket = FakeWebSocketConnection()
        let store = try seededStore(cursor: 10)
        try store.markForYouStart()
        MessagesStubURLProtocol.events = [frame(1990, "c1")]
        MessagesStubURLProtocol.holdNextFor = "c1"
        let engine = JournalSyncEngine(api: stubbedAPI(), store: store, connector: FakeConnector([socket]), token: "t",
                                       ownSender: "user:alice", search: nil, backoffBaseSeconds: 0.01,
                                       syncScope: .forYou)
        socket.serve(#"{"kind":"control","op":"hello_ok","seq":2000,"sync":"for_you"}"#)
        await engine.registerViewer(UUID(), convoID: "c1")
        await engine.beginSync()
        try await until("the held fetch ahead") { MessagesStubURLProtocol.isHolding }
        // The replay ends, and its own fetch finds the journal moved on.
        MessagesStubURLProtocol.events = [frame(2001, "c1")]
        socket.serve(#"{"kind":"control","op":"cursor","seq":2001}"#)
        try await until("the fetch after the replay") { try store.syncedSeq(convoID: "c1") == 2001 }
        MessagesStubURLProtocol.releaseHeld()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(try store.events(convoID: "c1").map(\.seq), [2001], "the late answer is not stored")
        await engine.endSync()
    }

    func testAnAnswerForASocketSinceClosedIsDropped() async throws {
        let first = FakeWebSocketConnection()
        let store = try seededStore(cursor: 10)
        MessagesStubURLProtocol.events = [frame(1990, "c1")]
        MessagesStubURLProtocol.holdNextFor = "c1"
        let engine = JournalSyncEngine(api: stubbedAPI(), store: store, connector: FakeConnector([first]), token: "t",
                                       ownSender: "user:alice", search: nil, backoffBaseSeconds: 0.01)
        first.serve(#"{"kind":"control","op":"hello_ok","seq":2000}"#)
        await engine.registerViewer(UUID(), convoID: "c1")
        await engine.beginSync()
        try await until("the held fetch") { MessagesStubURLProtocol.isHolding }
        await engine.endSync()
        MessagesStubURLProtocol.releaseHeld()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(try store.events(convoID: "c1").map(\.seq), [], "its socket is gone")
    }

    func testOnForYouAChatOnScreenIsFetchedBeforeTheReplayEnds() async throws {
        let socket = FakeWebSocketConnection()
        let store = try seededStore(cursor: 10)
        try store.markForYouStart()
        MessagesStubURLProtocol.events = [frame(1990, "c1")]
        let engine = JournalSyncEngine(api: stubbedAPI(), store: store, connector: FakeConnector([socket]), token: "t",
                                       ownSender: "user:alice", search: nil, backoffBaseSeconds: 0.01,
                                       syncScope: .forYou)
        socket.serve(#"{"kind":"control","op":"hello_ok","seq":2000,"sync":"for_you"}"#)
        await engine.registerViewer(UUID(), convoID: "c1")
        await engine.beginSync()
        try await until("the fetch ahead") { try store.events(convoID: "c1").map(\.seq) == [1990] }
        XCTAssertEqual(try store.syncedSeq(convoID: "c1"), 10, "only the fetch after the replay says how far it is complete")
        // The journal wrote one more before the replay ended.
        MessagesStubURLProtocol.events = [frame(1990, "c1"), frame(2001, "c1")]
        socket.serve(#"{"kind":"control","op":"cursor","seq":2001}"#)
        try await until("the fetch after the replay") { try store.events(convoID: "c1").map(\.seq) == [1990, 2001] }
        try await until("its record") { try store.syncedSeq(convoID: "c1") == 2001 }
        await engine.endSync()
    }

    func testAMirrorLeftOnForYouIsRebuiltWhenTheAppStartsOnEverything() async throws {
        // Switched back offline, or killed before reconnecting: the setting
        // says everything, the store still carries the forYou marker.
        let socket = FakeWebSocketConnection()
        let store = try seededStore(cursor: 10)
        try store.markForYouStart()
        let engine = JournalSyncEngine(api: stubbedAPI(), store: store, connector: FakeConnector([socket]), token: "t",
                                       ownSender: "user:alice", search: nil, backoffBaseSeconds: 0.01)
        socket.serve(#"{"kind":"control","op":"hello_ok","seq":0,"sync":"everything"}"#)
        await engine.beginSync()
        try await engine.waitUntilReady()
        XCTAssertNil(try store.forYouSince())
        XCTAssertEqual(try store.conversations().map(\.id), [], "rebuilt from the (empty) snapshot")
        await engine.endSync()
    }

    func testStartingOnForYouRecordsTheSwitchPoint() async throws {
        let socket = FakeWebSocketConnection()
        let store = try seededStore(cursor: 10)
        let engine = JournalSyncEngine(api: stubbedAPI(), store: store, connector: FakeConnector([socket]), token: "t",
                                       ownSender: "user:alice", search: nil, backoffBaseSeconds: 0.01,
                                       syncScope: .forYou)
        socket.serve(#"{"kind":"control","op":"hello_ok","seq":10,"sync":"for_you"}"#)
        socket.serve(#"{"kind":"control","op":"cursor","seq":10}"#)
        await engine.beginSync()
        try await engine.waitUntilReady()
        XCTAssertEqual(try store.forYouSince(), 10)
        await engine.endSync()
    }
}

/// Records what the engine retires from the index.
private actor RemovalRecordingSearch: SearchService {
    private(set) var removed: [String] = []
    func index(roomID: String, eventID: String, sender: String, timestamp: Date, body: String) async throws {}
    func indexBatch(_ entries: [SearchIndexEntry]) async throws {}
    func remove(eventID: String) async throws { removed.append(eventID) }
    func removeAll(eventIDs: [String]) async throws { removed.append(contentsOf: eventIDs) }
    func query(_ text: String, limit: Int) async throws -> [SearchHit] { [] }
    func wipe() async throws {}
    func resetBackfill() async throws {}
}
