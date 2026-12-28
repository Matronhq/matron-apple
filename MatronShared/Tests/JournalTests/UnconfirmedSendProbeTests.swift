import XCTest
import Foundation
import MatronModels
@testable import MatronJournal

/// Wi-Fi with no way out (a sign-in page, a dead uplink) leaves the socket
/// open and the path "satisfied": sends are written and nothing answers.
/// The engine must find that out soon after a send goes unanswered, not at
/// the watchdog's next minute.
final class UnconfirmedSendProbeTests: XCTestCase {
    private func helloOK(_ head: Int64) -> String {
        #"{"kind":"control","op":"hello_ok","seq":\#(head)}"#
    }

    private func seededStore() throws -> JournalStore {
        let store = try JournalStore(databaseURL: nil, ownSender: "user:alice")
        try store.applyColdSnapshot([ConvoSummaryDTO(id: "c1", title: "", sessionState: "running",
                                                     lastSeq: 0, snippet: "", createdAt: 0)], headSeq: 0)
        return store
    }

    private func makeEngine(store: JournalStore, connector: FakeConnector) -> JournalSyncEngine {
        JournalSyncEngine(api: JournalAPI(serverURL: URL(string: "https://x")!), store: store,
                          connector: connector, token: "t", ownSender: "user:alice", search: nil,
                          backoffBaseSeconds: 0.01, unconfirmedSendProbeAfter: .milliseconds(100),
                          pathMonitorFactory: FakePathMonitors().factory)
    }

    private func sends(_ socket: FakeWebSocketConnection, localID: String) -> Int {
        socket.sent.filter { $0.contains("\"\(localID)\"") }.count
    }

    private func waitUntil(_ condition: () -> Bool, timeout: TimeInterval = 5) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    func testASocketThatTakesASendAndAnswersNoPingIsReplaced() async throws {
        let first = FakeWebSocketConnection()
        first.serve(helloOK(0))
        let second = FakeWebSocketConnection()
        second.serve(helloOK(0))
        let connector = FakeConnector([first, second])
        let engine = makeEngine(store: try seededStore(), connector: connector)
        await engine.beginSync()
        try await engine.waitUntilReady()
        // From here the first socket is a black hole: writes go, no pong.
        first.pingError = JournalConnectionError.socketClosed

        try await engine.sendMessage(convoID: "c1", body: "hi", localID: "L1")
        await waitUntil { self.sends(first, localID: "L1") == 1 }
        XCTAssertEqual(sends(first, localID: "L1"), 1)

        // The new socket carries the same send again, under the same id.
        await waitUntil { self.sends(second, localID: "L1") == 1 }
        XCTAssertEqual(sends(second, localID: "L1"), 1)
        XCTAssertEqual(connector.connectCount, 2)
        let pending = await engine.hasPendingOutbox
        XCTAssertTrue(pending, "still queued until the journal confirms it")
        await engine.endSync()
    }

    /// A journal that is only slow answers the ping: the socket stays and
    /// the send is not written twice.
    func testASocketThatAnswersThePingIsKept() async throws {
        let first = FakeWebSocketConnection()
        first.serve(helloOK(0))
        let second = FakeWebSocketConnection()
        second.serve(helloOK(0))
        let connector = FakeConnector([first, second])
        let engine = makeEngine(store: try seededStore(), connector: connector)
        await engine.beginSync()
        try await engine.waitUntilReady()

        try await engine.sendMessage(convoID: "c1", body: "hi", localID: "L1")
        await waitUntil { first.pingCount >= 2 }
        XCTAssertGreaterThanOrEqual(first.pingCount, 1, "the quiet socket was asked")
        XCTAssertEqual(connector.connectCount, 1)
        XCTAssertEqual(sends(first, localID: "L1"), 1)
        await engine.endSync()
    }

    /// With nothing waiting for a confirmation the socket is left alone.
    func testNoPingWithNothingUnconfirmed() async throws {
        let first = FakeWebSocketConnection()
        first.serve(helloOK(0))
        let connector = FakeConnector([first])
        let engine = makeEngine(store: try seededStore(), connector: connector)
        await engine.beginSync()
        try await engine.waitUntilReady()
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(first.pingCount, 0)
        XCTAssertEqual(connector.connectCount, 1)
        await engine.endSync()
    }
}
