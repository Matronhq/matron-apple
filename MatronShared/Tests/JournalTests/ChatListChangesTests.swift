import GRDB
import os
import XCTest
@testable import MatronJournal

/// The chat list as changes (`GET /snapshot?since=`): the app stores the
/// version its list came with and asks for only what changed since.
final class ChatListChangesTests: XCTestCase {
    private func row(_ id: String, title: String? = nil, lastSeq: Int64 = 4, unread: Int = 0) -> ConvoSummaryDTO {
        ConvoSummaryDTO(id: id, title: title ?? id, sessionState: "done", lastSeq: lastSeq, snippet: "s\(lastSeq)",
                        createdAt: 0, unreadCount: unread)
    }

    /// `c1` with two unread, `c2` and `c3` with none, at version `L.1`.
    private func seededStore() throws -> JournalStore {
        let store = try makeTestStore(.queue)
        try store.refreshSummaries([row("c1", unread: 2), row("c2"), row("c3")], adoptUnread: true, listVersion: "L.1")
        return store
    }

    private func unread(_ store: JournalStore) throws -> [String: Int] {
        Dictionary(uniqueKeysWithValues: try store.conversations().map { ($0.id, $0.unreadCount) })
    }

    private func event(_ seq: Int64, _ convo: String) -> JournalEvent {
        JournalEvent(seq: seq, convoID: convo, ts: Date(timeIntervalSince1970: 1), sender: "agent:box-a",
                     type: "text", payloadData: Data(#"{"body":"hi"}"#.utf8))
    }

    // MARK: The store

    func testChangesUpdateTheRowsTheyNameAndLeaveTheOthers() throws {
        let store = try seededStore()
        let stored = try store.refreshSummaries([row("c2", title: "New name", lastSeq: 9, unread: 1), row("c4")],
                                                adoptUnread: true, listVersion: "L.2", changesSince: "L.1")
        XCTAssertTrue(stored)
        XCTAssertEqual(store.listVersion, "L.2")
        XCTAssertEqual(try store.conversation(id: "c2")?.title, "New name")
        XCTAssertEqual(try store.conversation(id: "c2")?.snippet, "s9")
        XCTAssertEqual(try unread(store), ["c1": 2, "c2": 1, "c3": 0, "c4": 0])
    }

    /// The mirror was replaced while the fetch was out: its rows may not
    /// include what these changes leave out.
    func testChangesToAnotherVersionAreNotStored() throws {
        let store = try seededStore()
        for (version, expected) in [("L.2", "L.1"), ("", "L.1")] {
            XCTAssertFalse(try store.refreshSummaries([row("c2", title: "New name")], adoptUnread: true,
                                                      listVersion: "L.3", changesSince: version))
            XCTAssertEqual(store.listVersion, expected)
        }
        XCTAssertEqual(try store.conversation(id: "c2")?.title, "c2")
        try store.wipe()
        XCTAssertNil(store.listVersion)
        XCTAssertFalse(try store.refreshSummaries([row("c2")], adoptUnread: true, listVersion: "L.2", changesSince: "L.1"))
        XCTAssertTrue(try store.conversations().isEmpty, "a few rows on an empty mirror would hide the rest for good")
        XCTAssertNil(store.listVersion)
    }

    /// On `forYou` this device's own counts drift from the journal's. A
    /// whole list puts them right, so a list of changes has to as well.
    func testUnreadCountsThatDriftedHereGoBackToTheJournals() throws {
        let store = try seededStore()
        XCTAssertTrue(try store.applyJournal(event(5, "c1")))
        XCTAssertTrue(try store.applyJournal(event(6, "c3")))
        XCTAssertEqual(try unread(store), ["c1": 3, "c2": 0, "c3": 1])

        try store.refreshSummaries([], adoptUnread: true, listVersion: "L.1", changesSince: "L.1")
        XCTAssertEqual(try unread(store), ["c1": 2, "c2": 0, "c3": 0])
    }

    /// A new conversation's first messages can arrive before any list names
    /// it: the journal has said nothing about its count yet.
    func testAConversationNoListHasNamedYetKeepsItsCount() throws {
        let store = try seededStore()
        XCTAssertTrue(try store.applyJournal(event(5, "new")))
        try store.refreshSummaries([], adoptUnread: true, listVersion: "L.1", changesSince: "L.1")
        XCTAssertEqual(try unread(store), ["c1": 2, "c2": 0, "c3": 0, "new": 1])
        try store.refreshSummaries([row("new", lastSeq: 6, unread: 2)], adoptUnread: true,
                                   listVersion: "L.2", changesSince: "L.1")
        XCTAssertEqual(try unread(store)["new"], 2)
    }

    func testADeviceThatCountsForItselfKeepsItsCounts() throws {
        let store = try seededStore()
        XCTAssertTrue(try store.applyJournal(event(5, "c1")))
        try store.refreshSummaries([row("c2", unread: 7)], listVersion: "L.2", changesSince: "L.1")
        XCTAssertEqual(try unread(store), ["c1": 3, "c2": 0, "c3": 0])
    }

    /// A first list leaves every conversation read. The next refresh shows
    /// the journal's counts although it names no conversation.
    func testCountsFromAFirstListShowAtTheNextRefresh() throws {
        for replace in [false, true] {
            let store = try makeTestStore(.queue)
            let rows = [row("c1", unread: 2), row("c2")]
            if replace {
                try store.replaceMirror(with: rows, headSeq: 4, listVersion: "L.1")
            } else {
                try store.applyColdSnapshot(rows, headSeq: 4, listVersion: "L.1")
            }
            XCTAssertEqual(store.listVersion, "L.1")
            XCTAssertEqual(try unread(store), ["c1": 0, "c2": 0])
            try store.refreshSummaries([], adoptUnread: true, listVersion: "L.1", changesSince: "L.1")
            XCTAssertEqual(try unread(store), ["c1": 2, "c2": 0])
        }
    }

    func testAWriteThatFailsKeepsTheOldVersion() throws {
        let store = try makeTestStore(.queue, observesSuspension: true)
        try store.refreshSummaries([row("c1"), row("c2"), row("c3")], adoptUnread: true, listVersion: "L.1")
        store.afterSummaryRowForTesting = { NotificationCenter.default.post(name: Database.suspendNotification, object: nil) }
        defer { NotificationCenter.default.post(name: Database.resumeNotification, object: nil) }
        XCTAssertThrowsError(try store.refreshSummaries([row("c2", title: "A"), row("c3", title: "B")], adoptUnread: true,
                                                        listVersion: "L.2", changesSince: "L.1"))
        store.afterSummaryRowForTesting = nil
        NotificationCenter.default.post(name: Database.resumeNotification, object: nil)
        XCTAssertEqual(store.listVersion, "L.1")
        XCTAssertEqual(try store.conversation(id: "c2")?.title, "c2")
    }

    func testAListWithoutAVersionForgetsTheStoredOne() throws {
        let store = try seededStore()
        try store.refreshSummaries([row("c1"), row("c2"), row("c3")], adoptUnread: true)
        XCTAssertNil(store.listVersion)
    }

    /// More changed rows than are looked up one by one.
    func testManyChangesAtOnce() throws {
        let store = try seededStore()
        let many = (1...450).map { row("c\($0)", title: "New \($0)", lastSeq: 9, unread: $0 % 2) }
        try store.refreshSummaries(many, adoptUnread: true, listVersion: "L.2", changesSince: "L.1")
        XCTAssertEqual(try store.conversations().count, 450)
        XCTAssertEqual(try store.conversation(id: "c3")?.title, "New 3")
        XCTAssertEqual(try unread(store).values.reduce(0, +), 225)
    }

    // MARK: The engine

    private func makeEngine(_ store: JournalStore, _ stub: URLProtocol.Type = StubURLProtocol.self) -> JournalSyncEngine {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [stub]
        let api = JournalAPI(serverURL: URL(string: "https://chat.example.com")!,
                             urlSession: URLSession(configuration: config), token: "t")
        return JournalSyncEngine(api: api, store: store, connector: FakeConnector([]), token: "t",
                                 ownSender: "user:alice", search: nil, syncScope: .forYou)
    }

    private func refresh(_ engine: JournalSyncEngine, answer: String) async -> String? {
        StubURLProtocol.responses = ["/snapshot": (200, answer)]
        await engine.refreshSummaries()
        return StubURLProtocol.lastRequest?.url?.query
    }

    func testARefreshAsksForWhatChangedSinceTheStoredList() async throws {
        let store = try makeTestStore(.queue)
        let engine = makeEngine(store)
        let first = await refresh(engine, answer: #"""
            {"conversations":[{"id":"c1","title":"One","last_seq":4,"unread_count":2},{"id":"c2","title":"Two","last_seq":4,"unread_count":0}],
             "agents":[],"seq":4,"list_version":"Ab-_.1"}
            """#)
        XCTAssertEqual(first, "since=", "no list yet: a whole one, with its version")
        XCTAssertEqual(try unread(store), ["c1": 2, "c2": 0])

        let second = await refresh(engine, answer: #"""
            {"conversations":[{"id":"c2","title":"Two again","last_seq":5,"unread_count":1}],
             "agents":[],"seq":5,"list_version":"Ab-_.2","partial":true}
            """#)
        XCTAssertEqual(second, "since=Ab-_.1")
        XCTAssertEqual(try store.conversations().map(\.title).sorted(), ["One", "Two again"])
        XCTAssertEqual(try unread(store), ["c1": 2, "c2": 1])

        // The journal restarted and no longer knows the version: a whole list.
        let third = await refresh(engine, answer: #"""
            {"conversations":[{"id":"c1","title":"One","last_seq":4,"unread_count":0},{"id":"c2","title":"Two again","last_seq":5,"unread_count":1}],
             "agents":[],"seq":5,"list_version":"Cd01.1"}
            """#)
        XCTAssertEqual(third, "since=Ab-_.2")
        XCTAssertEqual(try unread(store), ["c1": 0, "c2": 1])
        XCTAssertEqual(store.listVersion, "Cd01.1")
    }

    /// Two refreshes ask from the same list. The one that comes back second
    /// may be the older or the newer, and may be a whole list (the journal
    /// restarted in between), so it is asked for again from the stored one.
    func testARefreshOvertakenByAnotherAsksAgain() async throws {
        for (version, partial) in [("L.3", true), ("M.1", false)] {
            HeldURLProtocol.reset()
            let store = try seededStore()
            let engine = makeEngine(store, HeldURLProtocol.self)
            func answer(_ i: Int, _ title: String, _ version: String, partial: Bool) {
                HeldURLProtocol.answer(i, #"{"conversations":[{"id":"c2","title":"\#(title)","last_seq":4,"unread_count":0}],"agents":[],"seq":4,"list_version":"\#(version)","partial":\#(partial)}"#)
            }
            let first = Task { await engine.refreshSummaries() }
            try await HeldURLProtocol.waitFor(1)
            let second = Task { await engine.refreshSummaries() }
            try await HeldURLProtocol.waitFor(2)
            answer(0, "first", "L.2", partial: true)
            await first.value
            answer(1, "second", version, partial: partial)
            try await HeldURLProtocol.waitFor(3)
            XCTAssertEqual(try store.conversation(id: "c2")?.title, "first")
            XCTAssertEqual(store.listVersion, "L.2")
            answer(2, "latest", "L.4", partial: true)
            await second.value
            XCTAssertEqual(HeldURLProtocol.queries, ["since=L.1", "since=L.1", "since=L.2"])
            XCTAssertEqual(try store.conversation(id: "c2")?.title, "latest")
            XCTAssertEqual(store.listVersion, "L.4")
        }
    }

    /// The dropped answer may have been the newer one, so when asking again
    /// fails the list is still due: its next appearance fetches at once.
    func testAListIsStillDueWhenAskingAgainFails() async throws {
        HeldURLProtocol.reset()
        let store = try seededStore()
        let engine = makeEngine(store, HeldURLProtocol.self)
        func answer(_ i: Int, _ version: String) {
            HeldURLProtocol.answer(i, #"{"conversations":[],"agents":[],"seq":4,"list_version":"\#(version)","partial":true}"#)
        }
        let first = Task { await engine.refreshSummaries() }
        try await HeldURLProtocol.waitFor(1)
        let second = Task { await engine.refreshSummaries() }
        try await HeldURLProtocol.waitFor(2)
        answer(0, "L.2")
        await first.value
        answer(1, "L.3")
        try await HeldURLProtocol.waitFor(3)
        HeldURLProtocol.fail(2)
        await second.value

        let appeared = Task { await engine.refreshSummariesForList() }
        try await HeldURLProtocol.waitFor(4)
        answer(3, "L.4")
        await appeared.value
        XCTAssertEqual(store.listVersion, "L.4")
    }

    /// A journal that predates `since` ignores it and gives no version.
    func testAnOlderJournalIsAskedForTheWholeListEachTime() async throws {
        let store = try makeTestStore(.queue)
        let engine = makeEngine(store)
        let answer = #"{"conversations":[{"id":"c1","title":"One","last_seq":4,"unread_count":2}],"agents":[],"seq":4}"#
        for _ in 0..<2 {
            let asked = await refresh(engine, answer: answer)
            XCTAssertEqual(asked, "since=")
            XCTAssertEqual(try unread(store), ["c1": 2])
        }
    }
}

/// Holds every request until the test answers it, by the order they came in.
private final class HeldURLProtocol: URLProtocol {
    private static let held = OSAllocatedUnfairLock(uncheckedState: [HeldURLProtocol]())

    static func reset() { held.withLockUnchecked { $0 = [] } }
    static var queries: [String?] { held.withLockUnchecked { $0.map { $0.request.url?.query } } }

    static func waitFor(_ count: Int) async throws {
        let deadline = Date().addingTimeInterval(5)
        while queries.count < count {
            guard Date() < deadline else { throw URLError(.timedOut) }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    static func answer(_ index: Int, _ body: String) {
        let one = held.withLockUnchecked { $0[index] }
        let response = HTTPURLResponse(url: one.request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        one.client?.urlProtocol(one, didReceive: response, cacheStoragePolicy: .notAllowed)
        one.client?.urlProtocol(one, didLoad: Data(body.utf8))
        one.client?.urlProtocolDidFinishLoading(one)
    }

    static func fail(_ index: Int) {
        let one = held.withLockUnchecked { $0[index] }
        one.client?.urlProtocol(one, didFailWithError: URLError(.networkConnectionLost))
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { Self.held.withLockUnchecked { $0.append(self) } }
    override func stopLoading() {}
}
