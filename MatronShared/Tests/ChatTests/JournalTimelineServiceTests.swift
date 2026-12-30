import XCTest
import Foundation
import MatronJournal
import MatronModels
import MatronSearch
@testable import MatronChat

final class JournalTimelineServiceTests: XCTestCase {
    // MARK: Fixtures

    private func makeStore(convoID: String = "c1", ownDeviceID: Int64? = nil,
                           metrics: StoreMetrics = .shared) throws -> JournalStore {
        let store = try JournalStore(databaseURL: nil, ownSender: "user:alice", ownDeviceID: ownDeviceID, metrics: metrics)
        try store.applyColdSnapshot([
            ConvoSummaryDTO(id: convoID, title: "", sessionState: "running",
                            lastSeq: 0, snippet: "", createdAt: 0),
        ], headSeq: 0)
        return store
    }

    private func makeEngine(store: JournalStore, connector: any WebSocketConnecting, api: JournalAPI,
                            unreadMarksWriter: (any UnreadMarksWriting)? = nil) -> JournalSyncEngine {
        JournalSyncEngine(api: api, store: store, connector: connector,
                          token: "t", ownSender: "user:alice", search: nil,
                          backoffBaseSeconds: 0.01, unreadMarksWriter: unreadMarksWriter)
    }

    private func makeSession() -> UserSession {
        UserSession(userID: "alice", deviceID: "d1", homeserverURL: URL(string: "https://x")!, accessToken: "t")
    }

    private func helloOK(_ head: Int64) -> String {
        #"{"kind":"control","op":"hello_ok","seq":\#(head)}"#
    }

    private func journalFrame(seq: Int64, convo: String = "c1", sender: String = "agent:a",
                              type: String = "text", payload: [String: Any],
                              senderDeviceID: Int64? = nil) -> String {
        var obj: [String: Any] = [
            "kind": "journal", "seq": seq, "convo_id": convo, "ts": seq * 1000,
            "sender": sender, "type": type, "payload": payload,
        ]
        if let senderDeviceID { obj["sender_device_id"] = senderDeviceID }
        let data = try! JSONSerialization.data(withJSONObject: obj)
        return String(decoding: data, as: UTF8.self)
    }

    // 10s, not 3: locally every wait resolves in well under a second, but
    // the CI runner (coverage-instrumented `swift test` on a shared 3-core
    // macos-15 box) blew a 3s window once on a wait whose three
    // predecessors in the same test had all just passed — starvation, not
    // a lost wakeup. A genuine lost wakeup still fails, just 7s later.
    private func waitUntil(
        timeout: TimeInterval = 10, file: StaticString = #filePath, line: UInt = #line,
        _ predicate: @escaping @Sendable () async -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await predicate() { return }
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTFail("timed out waiting for condition", file: file, line: line)
    }

    /// Collects every `items()` snapshot into an actor-protected array so the
    /// test can poll `values.last` from a plain `Task.sleep` loop instead of
    /// juggling an `inout` `AsyncIterator` across concurrency domains.
    private actor ItemsCollector {
        private(set) var values: [[TimelineItem]] = []
        func add(_ items: [TimelineItem]) { values.append(items) }
    }

    private func collectItems(_ stream: AsyncThrowingStream<[TimelineItem], Error>) -> (ItemsCollector, Task<Void, Never>) {
        let collector = ItemsCollector()
        let task = Task {
            do {
                for try await items in stream { await collector.add(items) }
            } catch {}
        }
        return (collector, task)
    }

    // MARK: (a) store events surface as mapped items

    // A device that adopts the journal's counts holds a marked
    // conversation's synthetic 1. Opening it must clear that 1 when there
    // is no event to send a marker for…
    func testOpeningAMarkedConversationWithNoEventClearsTheMarksCount() async throws {
        let store = try makeStore()
        try store.refreshSummaries([ConvoSummaryDTO(id: "c1", title: "", sessionState: "running", lastSeq: 0,
                                                    snippet: "", createdAt: 0, unreadCount: 1)], adoptUnread: true)
        let socket = FakeJournalSocket()
        socket.serve(helloOK(0))
        let api = JournalAPI(serverURL: URL(string: "https://x")!)
        let engine = makeEngine(store: store, connector: FakeJournalConnector([socket]), api: api)
        let service = JournalTimelineService(convoID: "c1", store: store, engine: engine, api: api, session: makeSession())
        await engine.beginSync()
        try await engine.waitUntilReady()
        await engine.unreadMarks.setMarkedUnread(["c1"], unread: true)
        XCTAssertEqual(try store.conversation(id: "c1")?.displayUnreadCount, 1)

        try await service.markAsRead()
        XCTAssertEqual(try store.conversation(id: "c1")?.displayUnreadCount, 0)
        await engine.endSync()
    }

    /// Records `POST /unread-marks` instead of making it.
    private actor RecordingMarksWriter: UnreadMarksWriting {
        var calls: [(ids: [String], unread: Bool)] = []
        func setMarkedUnread(_ convoIDs: [String], unread: Bool) async throws -> [UnreadMarkChange] {
            calls.append((convoIDs, unread))
            return []
        }
    }

    // Opening a chat sends its read_marker over the socket; a Mark as
    // Unread right after goes over HTTP, so it must wait until the journal
    // has the marker, or the marker clears it there.
    func testAMarkChosenRightAfterOpeningAChatWaitsForTheJournalToHaveTheMarker() async throws {
        let store = try makeStore()
        try store.applyJournal(JournalEvent(seq: 1, convoID: "c1", ts: Date(), sender: "agent:a", type: "text",
                                            payloadData: Data(#"{"body":"m"}"#.utf8)))
        let socket = FakeJournalSocket()
        socket.serve(#"{"kind":"control","op":"hello_ok","seq":1,"unread_marks":{"changes":[],"at":10}}"#)
        let api = JournalAPI(serverURL: URL(string: "https://x")!)
        let writer = RecordingMarksWriter()
        let engine = makeEngine(store: store, connector: FakeJournalConnector([socket]), api: api,
                                unreadMarksWriter: writer)
        let service = JournalTimelineService(convoID: "c1", store: store, engine: engine, api: api, session: makeSession())
        await engine.beginSync()
        try await engine.waitUntilReady()
        socket.holdPings()

        try await service.markAsRead()
        await engine.unreadMarks.setMarkedUnread(["c1"], unread: true)
        for _ in 0..<100 where socket.pingCount == 0 { try await Task.sleep(for: .milliseconds(10)) }
        try await Task.sleep(for: .milliseconds(100))
        var calls = await writer.calls
        XCTAssertTrue(calls.isEmpty, "held until the journal answers the ping after the marker")

        socket.releasePings()
        for _ in 0..<200 where await writer.calls.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        calls = await writer.calls
        XCTAssertEqual(calls.map(\.unread), [true])
        XCTAssertEqual(try store.conversation(id: "c1")?.markedUnread, true)
        await engine.endSync()
    }

    // …and must not clear messages past the marker it sent: with only part
    // of the history stored, the marker stops short of the row's newest seq.
    func testOpeningAMarkedConversationKeepsMessagesPastAShortMarker() async throws {
        let store = try makeStore()
        for seq: Int64 in 1...2 {
            try store.applyJournal(JournalEvent(seq: seq, convoID: "c1", ts: Date(), sender: "agent:a", type: "text",
                                                payloadData: Data(#"{"body":"m"}"#.utf8)))
        }
        try store.refreshSummaries([ConvoSummaryDTO(id: "c1", title: "", sessionState: "running", lastSeq: 5,
                                                    snippet: "", createdAt: 0, unreadCount: 5)], adoptUnread: true)
        let socket = FakeJournalSocket()
        socket.serve(helloOK(2))
        let api = JournalAPI(serverURL: URL(string: "https://x")!)
        let engine = makeEngine(store: store, connector: FakeJournalConnector([socket]), api: api)
        let service = JournalTimelineService(convoID: "c1", store: store, engine: engine, api: api, session: makeSession())
        await engine.beginSync()
        try await engine.waitUntilReady()
        await engine.unreadMarks.setMarkedUnread(["c1"], unread: true)

        try await service.markAsRead()
        let row = try XCTUnwrap(store.conversation(id: "c1"))
        XCTAssertFalse(row.markedUnread)
        XCTAssertEqual(row.displayUnreadCount, 3, "messages 3 to 5 are past the marker; 1 and 2 are read")
        await engine.endSync()
    }

    func testStoreEventsSurfaceAsMappedItems() async throws {
        let store = try makeStore()
        try store.applyJournal(JournalEvent(
            seq: 1, convoID: "c1", ts: Date(), sender: "agent:a", type: "text",
            payloadData: Data(#"{"body":"hello"}"#.utf8)))

        let socket = FakeJournalSocket()
        socket.serve(helloOK(1))
        let api = JournalAPI(serverURL: URL(string: "https://x")!)
        let engine = makeEngine(store: store, connector: FakeJournalConnector([socket]), api: api)
        let service = JournalTimelineService(convoID: "c1", store: store, engine: engine, api: api, session: makeSession())
        await engine.beginSync()
        try await engine.waitUntilReady()

        let (collector, task) = collectItems(service.items())
        try await waitUntil { await collector.values.last?.count == 1 }

        let items = await collector.values.last!
        XCTAssertEqual(items.first?.id, "1")
        XCTAssertEqual(items.first?.sendState, .sent)
        if case let .text(body, _) = items.first?.kind {
            XCTAssertEqual(body, "hello")
        } else {
            XCTFail("expected .text kind")
        }

        task.cancel()
        await engine.endSync()
    }

    // MARK: (b) ephemeral overlay inserts + a matching finalize removes it

    func testEphemeralOverlayInsertsAndFinalizeRemoves() async throws {
        let store = try makeStore()
        let socket = FakeJournalSocket()
        socket.serve(helloOK(0))
        let api = JournalAPI(serverURL: URL(string: "https://x")!)
        let engine = makeEngine(store: store, connector: FakeJournalConnector([socket]), api: api)
        let service = JournalTimelineService(convoID: "c1", store: store, engine: engine, api: api, session: makeSession())
        await engine.beginSync()
        try await engine.waitUntilReady()

        let (collector, task) = collectItems(service.items())
        try await waitUntil { await collector.values.last != nil } // initial empty snapshot

        socket.serve(#"{"kind":"ephemeral","convo_id":"c1","message_ref":"m1","replace_text":"thinking…"}"#)
        try await waitUntil { await collector.values.last?.contains { $0.id == "eph:m1" } == true }
        let overlaid = await collector.values.last!
        XCTAssertEqual(overlaid.count, 1)
        if case let .text(body, _) = overlaid.first?.kind {
            XCTAssertEqual(body, "thinking…")
        } else {
            XCTFail("expected streaming .text kind")
        }
        XCTAssertFalse(overlaid.first?.isOwn ?? true)

        // Finalize: a real journal event carrying the same message_ref lands.
        socket.serve(journalFrame(seq: 1, type: "text", payload: ["body": "final answer", "message_ref": "m1"]))
        try await waitUntil {
            guard let last = await collector.values.last else { return false }
            return last.count == 1 && !last.contains { $0.id == "eph:m1" }
        }
        let finalItems = await collector.values.last!
        XCTAssertEqual(finalItems.first?.id, "1")

        task.cancel()
        await engine.endSync()
    }

    // MARK: (b2) activity ephemeral surfaces a trailing indicator row; idle clears it

    func testActivityIndicatorAppearsAndIdleClears() async throws {
        let store = try makeStore()
        let socket = FakeJournalSocket()
        socket.serve(helloOK(0))
        let api = JournalAPI(serverURL: URL(string: "https://x")!)
        let engine = makeEngine(store: store, connector: FakeJournalConnector([socket]), api: api)
        let service = JournalTimelineService(convoID: "c1", store: store, engine: engine, api: api, session: makeSession())
        await engine.beginSync()
        try await engine.waitUntilReady()

        let (collector, task) = collectItems(service.items())
        try await waitUntil { await collector.values.last != nil }

        socket.serve(#"{"kind":"ephemeral","convo_id":"c1","activity":{"state":"tool","detail":"Bash"}}"#)
        try await waitUntil { await collector.values.last?.contains { $0.id == "activity" } == true }
        let withIndicator = await collector.values.last!
        guard case let .activityIndicator(label) = withIndicator.first(where: { $0.id == "activity" })?.kind else {
            return XCTFail("expected an activityIndicator row")
        }
        XCTAssertEqual(label, "Running Bash")

        // idle clears the indicator.
        socket.serve(#"{"kind":"ephemeral","convo_id":"c1","activity":{"state":"idle"}}"#)
        try await waitUntil { await collector.values.last?.contains { $0.id == "activity" } == false }

        task.cancel()
        await engine.endSync()
    }

    // MARK: (b3) finalize with no message_ref still retires the overlay by body

    func testFinalizeWithoutMessageRefRetiresOverlayByBody() async throws {
        let store = try makeStore()
        let socket = FakeJournalSocket()
        socket.serve(helloOK(0))
        let api = JournalAPI(serverURL: URL(string: "https://x")!)
        let engine = makeEngine(store: store, connector: FakeJournalConnector([socket]), api: api)
        let service = JournalTimelineService(convoID: "c1", store: store, engine: engine, api: api, session: makeSession())
        await engine.beginSync()
        try await engine.waitUntilReady()

        let (collector, task) = collectItems(service.items())
        try await waitUntil { await collector.values.last != nil }

        // Stream builds an overlay to the final text.
        socket.serve(#"{"kind":"ephemeral","convo_id":"c1","message_ref":"m1","replace_text":"final answer"}"#)
        try await waitUntil { await collector.values.last?.contains { $0.id == "eph:m1" } == true }

        // Finalize lands as a real row whose body matches — but WITHOUT the
        // message_ref in its payload (the bridge omitted it). The body-match
        // fallback must still retire the overlay so it doesn't double-show.
        socket.serve(journalFrame(seq: 1, type: "text", payload: ["body": "final answer"]))
        try await waitUntil {
            guard let last = await collector.values.last else { return false }
            return last.count == 1 && !last.contains { $0.id == "eph:m1" }
        }
        let finalItems = await collector.values.last!
        XCTAssertEqual(finalItems.first?.id, "1")

        task.cancel()
        await engine.endSync()
    }

    // MARK: (c) sendText emits a .sending local echo immediately, op reaches
    // the socket, and the echo reconciles when the own journal row arrives

    func testSendTextEmitsLocalEchoOpReachesSocketAndReconciles() async throws {
        let store = try makeStore()
        let socket = FakeJournalSocket()
        socket.serve(helloOK(0))
        let api = JournalAPI(serverURL: URL(string: "https://x")!)
        let engine = makeEngine(store: store, connector: FakeJournalConnector([socket]), api: api)
        let service = JournalTimelineService(convoID: "c1", store: store, engine: engine, api: api, session: makeSession())
        await engine.beginSync()
        try await engine.waitUntilReady()

        let (collector, task) = collectItems(service.items())
        try await waitUntil { await collector.values.last != nil }

        try await service.sendText("hi there", inReplyTo: nil)

        try await waitUntil { await collector.values.last?.contains { $0.sendState == .sending && $0.isOwn } == true }
        let echoed = await collector.values.last!
        XCTAssertEqual(echoed.count, 1)
        XCTAssertEqual(echoed.first?.sendState, .sending)
        if case let .text(body, _) = echoed.first?.kind {
            XCTAssertEqual(body, "hi there")
        } else {
            XCTFail("expected echo .text kind")
        }

        try await waitUntil { socket.lastSentObject?["op"] as? String == "send" }
        let sentPayload = socket.lastSentObject
        XCTAssertEqual(sentPayload?["convo_id"] as? String, "c1")
        XCTAssertEqual((sentPayload?["payload"] as? [String: Any])?["body"] as? String, "hi there")

        // The own journal row arrives: the echo must reconcile away, leaving
        // only the real (sent) item.
        socket.serve(journalFrame(seq: 1, sender: "user:alice", type: "text", payload: ["body": "hi there"]))
        try await waitUntil {
            guard let last = await collector.values.last else { return false }
            return last.count == 1 && last.first?.sendState == .sent
        }
        let reconciled = await collector.values.last!
        XCTAssertEqual(reconciled.first?.id, "1")
        XCTAssertTrue(reconciled.first?.isOwn ?? false)

        task.cancel()
        await engine.endSync()
    }

    /// The same words sent from another of the user's devices are not this
    /// device's send landing: its echo stays until its own row arrives, and
    /// no snapshot in between is without it.
    func testAnotherDevicesRowWithTheSameTextKeepsTheEcho() async throws {
        let store = try makeStore(ownDeviceID: 7)
        let socket = FakeJournalSocket()
        socket.serve(helloOK(0))
        let api = JournalAPI(serverURL: URL(string: "https://x")!)
        let engine = makeEngine(store: store, connector: FakeJournalConnector([socket]), api: api)
        let service = JournalTimelineService(convoID: "c1", store: store, engine: engine, api: api, session: makeSession())
        await engine.beginSync()
        try await engine.waitUntilReady()
        let (collector, task) = collectItems(service.items())
        try await waitUntil { await collector.values.last != nil }
        try await service.sendText("ok", inReplyTo: nil)
        try await waitUntil { socket.lastSentObject?["op"] as? String == "send" }
        try await waitUntil { await collector.values.last?.contains { $0.sendState == .sending } == true }

        socket.serve(journalFrame(seq: 1, sender: "user:alice", payload: ["body": "ok"], senderDeviceID: 9))
        socket.serve(journalFrame(seq: 2, payload: ["body": "noted"]))
        try await waitUntil { await collector.values.last?.contains { $0.id == "2" } == true }
        for snapshot in await collector.values where snapshot.contains(where: { $0.id == "1" }) {
            XCTAssertTrue(snapshot.contains { $0.sendState == .sending }, "another device's row must not hide this device's send")
        }
        XCTAssertEqual(try store.outboxRows(convoID: "c1").count, 1, "the send is still unconfirmed")

        socket.serve(journalFrame(seq: 3, sender: "user:alice", payload: ["body": "ok"], senderDeviceID: 7))
        try await waitUntil { await collector.values.last?.map(\.id) == ["1", "2", "3"] }

        task.cancel()
        await engine.endSync()
    }

    // MARK: (d) sendText(inReplyTo:) sends a prompt_reply op

    func testSendTextWithReplyToSendsPromptReplyOp() async throws {
        let store = try makeStore()
        let socket = FakeJournalSocket()
        socket.serve(helloOK(0))
        let api = JournalAPI(serverURL: URL(string: "https://x")!)
        let engine = makeEngine(store: store, connector: FakeJournalConnector([socket]), api: api)
        let service = JournalTimelineService(convoID: "c1", store: store, engine: engine, api: api, session: makeSession())
        await engine.beginSync()
        try await engine.waitUntilReady()

        try await service.sendText("yes please", inReplyTo: "3")

        try await waitUntil { socket.lastSentObject?["op"] as? String == "prompt_reply" }
        let sent = socket.lastSentObject
        XCTAssertEqual((sent?["target_seq"] as? NSNumber)?.int64Value, 3)
        XCTAssertEqual(sent?["text"] as? String, "yes please")
        XCTAssertTrue(sent?["choice"] is NSNull, "no button choice on a free-text reply")
        XCTAssertEqual(sent?["convo_id"] as? String, "c1")

        await engine.endSync()
    }

    // MARK: (e) markAsRead sends read_marker with the max seq

    func testMarkAsReadSendsReadMarkerWithMaxSeq() async throws {
        let store = try makeStore()
        try store.applyJournal(JournalEvent(
            seq: 1, convoID: "c1", ts: Date(), sender: "agent:a", type: "text",
            payloadData: Data(#"{"body":"a"}"#.utf8)))
        try store.applyJournal(JournalEvent(
            seq: 2, convoID: "c1", ts: Date(), sender: "agent:a", type: "text",
            payloadData: Data(#"{"body":"b"}"#.utf8)))

        let socket = FakeJournalSocket()
        socket.serve(helloOK(2))
        let api = JournalAPI(serverURL: URL(string: "https://x")!)
        let engine = makeEngine(store: store, connector: FakeJournalConnector([socket]), api: api)
        let service = JournalTimelineService(convoID: "c1", store: store, engine: engine, api: api, session: makeSession())
        await engine.beginSync()
        try await engine.waitUntilReady()

        try await service.markAsRead()

        try await waitUntil { socket.lastSentObject?["op"] as? String == "read_marker" }
        let sent = socket.lastSentObject
        XCTAssertEqual((sent?["up_to_seq"] as? NSNumber)?.int64Value, 2)
        XCTAssertEqual(sent?["convo_id"] as? String, "c1")

        await engine.endSync()
    }

    // MARK: sendFile / sendImage upload the bytes then send a media op

    /// Builds a service whose `api` uploads to a stubbed `POST /media`
    /// returning `mediaID`, with a live socket to capture the emitted op.
    private func makeMediaService(mediaID: String, socket: FakeJournalSocket)
        throws -> (JournalTimelineService, JournalSyncEngine) {
        let store = try makeStore()
        socket.serve(helloOK(0))
        PaginateStubURLProtocol.responses = ["/media": (200, #"{"media_id":"\#(mediaID)"}"#)]
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PaginateStubURLProtocol.self]
        let api = JournalAPI(serverURL: URL(string: "https://x")!, urlSession: URLSession(configuration: config))
        let engine = makeEngine(store: store, connector: FakeJournalConnector([socket]), api: api)
        let service = JournalTimelineService(convoID: "c1", store: store, engine: engine, api: api, session: makeSession())
        return (service, engine)
    }

    func testSendFileUploadsMediaAndSendsFileOp() async throws {
        let socket = FakeJournalSocket()
        let (service, engine) = try makeMediaService(mediaID: "blob-9", socket: socket)
        await engine.beginSync()
        try await engine.waitUntilReady()

        try await service.sendFile(Data("hello".utf8), filename: "notes.txt", mimeType: "text/plain", caption: nil)

        try await waitUntil { socket.lastSentObject?["op"] as? String == "send" }
        let sent = socket.lastSentObject
        XCTAssertEqual(sent?["type"] as? String, "file")
        XCTAssertEqual(sent?["blob_ref"] as? String, "blob-9")
        XCTAssertEqual(sent?["convo_id"] as? String, "c1")
        XCTAssertNotNil(sent?["local_id"] as? String)
        let payload = sent?["payload"] as? [String: Any]
        XCTAssertEqual(payload?["blob_ref"] as? String, "blob-9")
        XCTAssertEqual(payload?["name"] as? String, "notes.txt")
        XCTAssertEqual(payload?["content_type"] as? String, "text/plain")
        XCTAssertEqual(payload?["size"] as? Int, 5)

        await engine.endSync()
    }

    func testSendImageUploadsMediaAndSendsImageOp() async throws {
        let socket = FakeJournalSocket()
        let (service, engine) = try makeMediaService(mediaID: "blob-img", socket: socket)
        await engine.beginSync()
        try await engine.waitUntilReady()

        try await service.sendImage(Data("PNGBYTES".utf8), filename: "cat.png", mimeType: "image/png", caption: "what breed?")

        try await waitUntil { socket.lastSentObject?["op"] as? String == "send" }
        let sent = socket.lastSentObject
        XCTAssertEqual(sent?["type"] as? String, "image")
        XCTAssertEqual(sent?["blob_ref"] as? String, "blob-img")
        let payload = sent?["payload"] as? [String: Any]
        XCTAssertEqual(payload?["content_type"] as? String, "image/png")
        XCTAssertEqual(payload?["size"] as? Int, 8)
        // End of the app's half of the caption's journey: it has to be on
        // the actual bytes leaving the socket, not just in the enum.
        XCTAssertEqual(payload?["caption"] as? String, "what breed?")

        await engine.endSync()
    }

    // MARK: paginateBackward inserts history + feeds search, returns false on an empty page

    func testPaginateBackwardInsertsHistoryAndIndexesSearch() async throws {
        let store = try makeStore()
        try store.applyJournal(JournalEvent(
            seq: 10, convoID: "c1", ts: Date(), sender: "agent:a", type: "text",
            payloadData: Data(#"{"body":"recent"}"#.utf8)))

        PaginateStubURLProtocol.responses = [
            "/convo/c1/messages": (200, """
                {"events":[{"seq":8,"convo_id":"c1","ts":8000,"sender":"agent:a","type":"text","payload":{"body":"older msg"}}]}
                """),
        ]
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PaginateStubURLProtocol.self]
        let api = JournalAPI(serverURL: URL(string: "https://x")!, urlSession: URLSession(configuration: config))
        let engine = makeEngine(store: store, connector: FakeJournalConnector([]), api: api)
        let search = RecordingSearchService()
        let service = JournalTimelineService(convoID: "c1", store: store, engine: engine, api: api,
                                             session: makeSession(), search: search)

        let hasMore = try await service.paginateBackward(requestSize: 20)
        XCTAssertTrue(hasMore)
        XCTAssertEqual(try store.events(convoID: "c1").map(\.seq), [8, 10])

        let query = PaginateStubURLProtocol.lastRequest?.url?.query ?? ""
        XCTAssertTrue(query.contains("before_seq=10"))
        XCTAssertTrue(query.contains("limit=20"))

        let indexed = await search.indexed
        XCTAssertEqual(indexed.count, 1)
        XCTAssertEqual(indexed.first?.body, "older msg")
        XCTAssertEqual(indexed.first?.eventID, "8")
    }

    /// A history page that arrives after the timeline's sign-in was signed
    /// out still lands in the mirror, but never in the shared search index.
    /// The check runs at write time: the service was built while signed in.
    func testPaginateBackwardSkipsTheSearchIndexOnceSignedOut() async throws {
        let store = try makeStore()
        try store.applyJournal(JournalEvent(
            seq: 10, convoID: "c1", ts: Date(), sender: "agent:a", type: "text",
            payloadData: Data(#"{"body":"recent"}"#.utf8)))
        PaginateStubURLProtocol.responses = [
            "/convo/c1/messages": (200, """
                {"events":[{"seq":8,"convo_id":"c1","ts":8000,"sender":"agent:a","type":"text","payload":{"body":"older msg"}}]}
                """),
        ]
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PaginateStubURLProtocol.self]
        let api = JournalAPI(serverURL: URL(string: "https://x")!, urlSession: URLSession(configuration: config))
        let engine = makeEngine(store: store, connector: FakeJournalConnector([]), api: api)
        let search = RecordingSearchService()
        let signedIn = SignInFlag()
        let service = JournalTimelineService(convoID: "c1", store: store, engine: engine, api: api,
                                             session: makeSession(), search: search,
                                             isSignInCurrent: { await signedIn.value })

        await signedIn.set(false)
        let hasMore = try await service.paginateBackward(requestSize: 20)

        XCTAssertTrue(hasMore)
        XCTAssertEqual(try store.events(convoID: "c1").map(\.seq), [8, 10])
        let indexed = await search.indexed
        XCTAssertTrue(indexed.isEmpty, "a signed-out sign-in's history must not reach the search index")
    }

    func testPaginateBackwardReturnsFalseOnEmptyPage() async throws {
        let store = try makeStore()
        PaginateStubURLProtocol.responses = ["/convo/c1/messages": (200, #"{"events":[]}"#)]
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PaginateStubURLProtocol.self]
        let api = JournalAPI(serverURL: URL(string: "https://x")!, urlSession: URLSession(configuration: config))
        let engine = makeEngine(store: store, connector: FakeJournalConnector([]), api: api)
        let service = JournalTimelineService(convoID: "c1", store: store, engine: engine, api: api, session: makeSession())

        let hasMore = try await service.paginateBackward(requestSize: 20)
        XCTAssertFalse(hasMore)
        XCTAssertTrue(try store.events(convoID: "c1").isEmpty)
    }

    // MARK: windowed events fetch — the observation carries only a tail
    // anchor's worth of rows; older mirror rows reveal via paginateBackward
    // without touching the network, and rows below the mirror still come
    // from the server.

    private func textEvent(_ seq: Int64, convo: String = "c1") -> JournalEvent {
        JournalEvent(seq: seq, convoID: convo, ts: Date(timeIntervalSince1970: Double(seq)),
                     sender: "agent:a", type: "text",
                     payloadData: Data(#"{"body":"m\#(seq)"}"#.utf8))
    }

    func testWindowedFetchRevealsOlderMirrorRowsLocally() async throws {
        let store = try makeStore()
        for seq in 1...6 { try store.applyJournal(textEvent(Int64(seq))) }

        PaginateStubURLProtocol.responses = [:]
        PaginateStubURLProtocol.lastRequest = nil
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PaginateStubURLProtocol.self]
        let api = JournalAPI(serverURL: URL(string: "https://x")!, urlSession: URLSession(configuration: config))
        let engine = makeEngine(store: store, connector: FakeJournalConnector([]), api: api)
        let service = JournalTimelineService(convoID: "c1", store: store, engine: engine, api: api,
                                             session: makeSession(), fetchWindow: 3)

        let (collector, task) = collectItems(service.items())
        try await waitUntil { await collector.values.last?.count == 3 }
        var items = await collector.values.last!
        XCTAssertEqual(items.map(\.id), ["4", "5", "6"],
                       "first snapshot carries only the tail window")

        // Older rows already sit in the mirror — paginating must reveal
        // them without a network request.
        let hasMore = try await service.paginateBackward(requestSize: 20)
        XCTAssertTrue(hasMore)
        try await waitUntil { await collector.values.last?.count == 6 }
        items = await collector.values.last!
        XCTAssertEqual(items.map(\.id), ["1", "2", "3", "4", "5", "6"])
        XCTAssertNil(PaginateStubURLProtocol.lastRequest,
                     "local reveal must not hit the server")

        // Live rows keep landing above the anchor and append after the
        // revealed prefix.
        try store.applyJournal(textEvent(7))
        try await waitUntil { await collector.values.last?.count == 7 }
        items = await collector.values.last!
        XCTAssertEqual(items.last?.id, "7")

        task.cancel()
    }

    func testPaginationFallsBackToNetworkBelowLocalMirror() async throws {
        let store = try makeStore()
        for seq in 4...6 { try store.applyJournal(textEvent(Int64(seq))) }

        PaginateStubURLProtocol.responses = [
            "/convo/c1/messages": (200, """
                {"events":[
                  {"seq":2,"convo_id":"c1","ts":2000,"sender":"agent:a","type":"text","payload":{"body":"m2"}},
                  {"seq":3,"convo_id":"c1","ts":3000,"sender":"agent:a","type":"text","payload":{"body":"m3"}}
                ]}
                """),
        ]
        PaginateStubURLProtocol.lastRequest = nil
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PaginateStubURLProtocol.self]
        let api = JournalAPI(serverURL: URL(string: "https://x")!, urlSession: URLSession(configuration: config))
        let engine = makeEngine(store: store, connector: FakeJournalConnector([]), api: api)
        let service = JournalTimelineService(convoID: "c1", store: store, engine: engine, api: api,
                                             session: makeSession(), fetchWindow: 2)

        let (collector, task) = collectItems(service.items())
        try await waitUntil { await collector.values.last?.count == 2 }

        // First paginate reveals seq 4 from the mirror (below the anchor
        // at 5), still no network.
        let revealedLocally = try await service.paginateBackward(requestSize: 20)
        XCTAssertTrue(revealedLocally)
        try await waitUntil { await collector.values.last?.count == 3 }
        XCTAssertNil(PaginateStubURLProtocol.lastRequest)

        // Mirror exhausted — the next paginate goes to the server below
        // seq 4, and the fetched rows must surface in the snapshot even
        // though the anchored observation can never deliver them.
        let fetchedRemotely = try await service.paginateBackward(requestSize: 20)
        XCTAssertTrue(fetchedRemotely)
        try await waitUntil { await collector.values.last?.count == 5 }
        let items = await collector.values.last!
        XCTAssertEqual(items.map(\.id), ["2", "3", "4", "5", "6"])
        let query = PaginateStubURLProtocol.lastRequest?.url?.query ?? ""
        XCTAssertTrue(query.contains("before_seq=4"), "unexpected query: \(query)")
        XCTAssertEqual(try store.events(convoID: "c1").map(\.seq), [2, 3, 4, 5, 6],
                       "network page must also persist to the mirror")

        task.cancel()
    }

    /// Re-open after events landed while no subscription was live: the
    /// retained rows end BELOW the fresh anchor, and carrying them as the
    /// revealed prefix would render a contiguous block of history as
    /// silently missing (review 2026-08-26, Critical #1). The rebase must
    /// drop the prefix instead — pagination brings those rows straight
    /// back from the mirror.
    func testReopenAfterOfflineGapNeverShowsAHole() async throws {
        let store = try makeStore()
        for seq in 1...6 { try store.applyJournal(textEvent(Int64(seq))) }
        let api = JournalAPI(serverURL: URL(string: "https://x")!)
        let engine = makeEngine(store: store, connector: FakeJournalConnector([]), api: api)
        let service = JournalTimelineService(convoID: "c1", store: store, engine: engine, api: api,
                                             session: makeSession(), fetchWindow: 2)

        let (first, firstTask) = collectItems(service.items())
        try await waitUntil { await first.values.last?.map(\.id) == ["5", "6"] }
        firstTask.cancel()

        // Room closed; a long agent turn writes past the fetch window.
        for seq in 7...9 { try store.applyJournal(textEvent(Int64(seq))) }

        let (second, secondTask) = collectItems(service.items())
        try await waitUntil { await second.values.last?.map(\.id) == ["8", "9"] }
        let hasMore = try await service.paginateBackward(requestSize: 20)
        XCTAssertTrue(hasMore)
        try await waitUntil { await second.values.last?.count == 9 }
        let items = await second.values.last!
        XCTAssertEqual(items.map(\.id), (1...9).map(String.init))

        // No delivered snapshot may ever contain the hole (6 next to 8) —
        // every snapshot in this fixture is a contiguous run by construction.
        for snapshot in await second.values {
            let seqs = snapshot.compactMap { Int64($0.id) }
            for (a, b) in zip(seqs, seqs.dropFirst()) {
                XCTAssertEqual(b, a + 1, "non-contiguous snapshot delivered: \(seqs)")
            }
        }
        secondTask.cancel()
    }

    /// Re-open with NO intervening events: the retained rows reach the new
    /// anchor, so revealed history must survive the re-subscription with no
    /// shrink and no duplicate seqs.
    func testReopenWithNoNewEventsKeepsRevealedHistory() async throws {
        let store = try makeStore()
        for seq in 1...6 { try store.applyJournal(textEvent(Int64(seq))) }
        let api = JournalAPI(serverURL: URL(string: "https://x")!)
        let engine = makeEngine(store: store, connector: FakeJournalConnector([]), api: api)
        let service = JournalTimelineService(convoID: "c1", store: store, engine: engine, api: api,
                                             session: makeSession(), fetchWindow: 2)

        let (first, firstTask) = collectItems(service.items())
        try await waitUntil { await first.values.last?.count == 2 }
        _ = try await service.paginateBackward(requestSize: 20)
        try await waitUntil { await first.values.last?.count == 6 }
        firstTask.cancel()

        let (second, secondTask) = collectItems(service.items())
        // The retained list must persist across the re-subscription's first
        // delivery — give the pipeline a beat, then check every snapshot.
        try await waitUntil { await !second.values.isEmpty }
        try await Task.sleep(for: .milliseconds(300))
        for snapshot in await second.values {
            XCTAssertEqual(snapshot.map(\.id), (1...6).map(String.init),
                           "revealed history shrank or duplicated across re-open")
        }
        secondTask.cancel()
    }

    /// A mirror wipe under an open subscription must surface an EMPTY
    /// snapshot — ChatViewModel's content→empty transition is the only
    /// trigger for its history refill. Retaining the revealed prefix hid
    /// the wipe and stranded the timeline on rows the store no longer has
    /// (review 2026-08-26, Critical #2).
    func testWipeUnderOpenSubscriptionEmptiesSnapshot() async throws {
        let store = try makeStore()
        for seq in 1...6 { try store.applyJournal(textEvent(Int64(seq))) }
        let api = JournalAPI(serverURL: URL(string: "https://x")!)
        let engine = makeEngine(store: store, connector: FakeJournalConnector([]), api: api)
        let service = JournalTimelineService(convoID: "c1", store: store, engine: engine, api: api,
                                             session: makeSession(), fetchWindow: 2)

        let (collector, task) = collectItems(service.items())
        try await waitUntil { await collector.values.last?.count == 2 }
        _ = try await service.paginateBackward(requestSize: 20)
        try await waitUntil { await collector.values.last?.count == 6 }

        try store.wipe()
        try await waitUntil { await collector.values.last?.isEmpty == true }
        task.cancel()
    }

    // MARK: Change feed path

    private func eventTailFetches(_ metrics: StoreMetrics) -> Int {
        metrics.drain().observations.first { $0.name == "eventTail" }?.fires ?? 0
    }

    /// A frame in another conversation costs the open chat no event read
    /// at all; a frame in its own conversation costs one.
    func testAForeignConversationFrameCausesNoEventFetch() async throws {
        let metrics = StoreMetrics()
        let store = try makeStore(metrics: metrics)
        try store.ensureConversation(id: "c2", title: "Other")
        try store.applyJournal(textEvent(1))
        let api = JournalAPI(serverURL: URL(string: "https://x")!)
        let engine = makeEngine(store: store, connector: FakeJournalConnector([]), api: api)
        let service = JournalTimelineService(convoID: "c1", store: store, engine: engine, api: api, session: makeSession())

        let (collector, task) = collectItems(service.items())
        defer { task.cancel() }
        try await waitUntil { await collector.values.last?.map(\.id) == ["1"] }
        _ = eventTailFetches(metrics)

        for seq in Int64(2)...11 { try store.applyJournal(textEvent(seq, convo: "c2")) }
        try store.applyJournal(textEvent(12))
        try await waitUntil { await collector.values.last?.map(\.id) == ["1", "12"] }
        XCTAssertEqual(eventTailFetches(metrics), 1, "ten foreign frames read nothing; the own frame once")
    }

    /// A row already on screen that the store rewrites in place is mapped
    /// again: the retention sweep tombstones a 30-day-old tool output, and
    /// the next snapshot shows the tombstone, not the memoised card.
    func testATombstoneOfASeenRowIsPickedUp() async throws {
        let store = try makeStore()
        let old = Date(timeIntervalSince1970: 1_800_000_000)
        try store.applyJournal(textEvent(1))
        try store.applyJournal(JournalEvent(
            seq: 2, convoID: "c1", ts: old, sender: "agent:a", type: JournalEventType.toolOutput,
            payloadData: try JSONSerialization.data(withJSONObject: ["command": "make", "output": "long log", "exit_code": 0])),
            now: old)
        let api = JournalAPI(serverURL: URL(string: "https://x")!)
        let engine = makeEngine(store: store, connector: FakeJournalConnector([]), api: api)
        let service = JournalTimelineService(convoID: "c1", store: store, engine: engine, api: api, session: makeSession())

        let (collector, task) = collectItems(service.items())
        defer { task.cancel() }
        try await waitUntil { await collector.values.last?.count == 2 }
        let shown = await collector.values.last
        let before = try XCTUnwrap(shown?.first { $0.id == "2" })

        XCTAssertEqual(try store.applyRetention(now: old.addingTimeInterval(40 * 24 * 3600)), [2])

        try await waitUntil { await collector.values.last?.first { $0.id == "2" } != before }
        let latest = await collector.values.last
        let after = try XCTUnwrap(latest?.first { $0.id == "2" })
        let rewritten = try XCTUnwrap(try store.events(convoID: "c1").first { $0.seq == 2 })
        XCTAssertEqual(after, JournalTimelineMapper.timelineItem(from: rewritten, ownSender: "user:alice",
                                                                 serverURL: api.serverURL),
                       "the snapshot shows the stored row as it is now")
        XCTAssertEqual(latest?.map(\.id), ["1", "2"])
    }

    // MARK: OverlayState merge invariants (unit level)

    func testOverlayPrependOlderDropsRowsAtOrAboveMergedHead() async {
        let overlay = JournalTimelineService.OverlayState(staleness: 30)
        let epoch = await overlay.rebaseForNewTailSubscription(anchor: 0)
        await overlay.setTail([textEvent(3), textEvent(4)], epoch: epoch)
        // Rows at/above the merged head (4, 5) must be dropped wholesale —
        // they'd double-render seqs the observation already owns. The kept
        // row must also be sorted into place regardless of input order.
        await overlay.prependOlder([textEvent(4), textEvent(2), textEvent(5)])
        let seqs = await overlay.events.map(\.seq)
        XCTAssertEqual(seqs, [2, 3, 4])
    }

    /// "For you only": opening a chat fetched its newest events and the
    /// store dropped the older ones behind a gap. Rows revealed earlier
    /// must go too, or they render right above the new tail as if nothing
    /// came between, and the reveal boundary sticks below them.
    func testOverlayDropOlderForgetsRowsAcrossAFetchedGap() async {
        let overlay = JournalTimelineService.OverlayState(staleness: 30)
        let e0 = await overlay.rebaseForNewTailSubscription(anchor: 5)
        await overlay.setTail([textEvent(5), textEvent(6)], epoch: e0)
        await overlay.prependOlder([textEvent(3), textEvent(4)])
        // The fetch lands 900+ and the store drops 3...6.
        await overlay.setTail([textEvent(900), textEvent(901)], epoch: e0)
        let before = await overlay.events.map(\.seq)
        XCTAssertEqual(before, [3, 4, 900, 901], "without the reset, the stale prefix stays")
        await overlay.dropOlder()
        let after = await overlay.events.map(\.seq)
        XCTAssertEqual(after, [900, 901])
        let boundary = await overlay.localRevealBoundary
        XCTAssertEqual(boundary, 900, "scrolling back pages below the fresh tail")
    }

    /// The re-open history hole's RACING variant (Bugbot, PR #171): after
    /// a rebase drops a non-contiguous prefix, `events` still shows the
    /// stale pre-gap rows. A local reveal landing BEFORE the new tail's
    /// first delivery used to key off that stale head — revealing only
    /// rows below it, so once the tail landed the span between the stale
    /// head and the new anchor was permanently unreachable (the reveal
    /// boundary had moved below it forever). The reveal boundary must be
    /// the pending anchor, and `prependOlder` must accept everything
    /// below it — including rows at/above the stale displayed head.
    func testOverlayRevealDuringRebaseGapLeavesNoHole() async {
        let overlay = JournalTimelineService.OverlayState(staleness: 30)
        // Previous session: tail window [5, 6].
        let e0 = await overlay.rebaseForNewTailSubscription(anchor: 5)
        await overlay.setTail([textEvent(5), textEvent(6)], epoch: e0)
        // Re-open after events 7-9 landed offline: fresh anchor 8, the
        // held prefix (newest 6) is non-contiguous and gets dropped.
        let e1 = await overlay.rebaseForNewTailSubscription(anchor: 8)
        let boundary = await overlay.localRevealBoundary
        XCTAssertEqual(boundary, 8, "reveal below the NEW anchor, not the stale head")
        // The racing local reveal: the mirror page below the boundary.
        await overlay.prependOlder((1...7).map { textEvent($0) })
        var seqs = await overlay.events.map(\.seq)
        XCTAssertEqual(seqs, Array(1...7),
                       "pre-delivery reveal keeps the stale rows it re-covers")
        // First delivery of the new tail — the merged list must be whole.
        await overlay.setTail([textEvent(8), textEvent(9)], epoch: e1)
        seqs = await overlay.events.map(\.seq)
        XCTAssertEqual(seqs, Array(1...9), "no hole once the tail lands")
        // And the boundary is back to the merged head for later paginates.
        let settled = await overlay.localRevealBoundary
        XCTAssertEqual(settled, 1)
    }

    /// The retained-prefix flavor of the same rebase: when the held rows
    /// DO reach the new anchor, the boundary is the prefix's head — a
    /// reveal must not re-fetch (or double-accept) rows the prefix
    /// already covers.
    func testOverlayRevealBoundaryWithRetainedPrefixIsThePrefixHead() async {
        let overlay = JournalTimelineService.OverlayState(staleness: 30)
        let e0 = await overlay.rebaseForNewTailSubscription(anchor: 5)
        await overlay.setTail([textEvent(5), textEvent(6)], epoch: e0)
        _ = await overlay.rebaseForNewTailSubscription(anchor: 6)
        let boundary = await overlay.localRevealBoundary
        XCTAssertEqual(boundary, 5, "contiguous prefix keeps the reveal at its head")
        await overlay.prependOlder([textEvent(4), textEvent(5)])
        let seqs = await overlay.events.map(\.seq)
        XCTAssertEqual(seqs, [4, 5, 6], "row 5 must not double-render")
    }

    func testOverlayStaleEpochDeliveryIgnored() async {
        let overlay = JournalTimelineService.OverlayState(staleness: 30)
        let stale = await overlay.rebaseForNewTailSubscription(anchor: 0)
        let fresh = await overlay.rebaseForNewTailSubscription(anchor: 0)
        await overlay.setTail([textEvent(1)], epoch: stale)
        var seqs = await overlay.events.map(\.seq)
        XCTAssertEqual(seqs, [], "a superseded subscription's delivery must be dropped")
        await overlay.setTail([textEvent(1)], epoch: fresh)
        seqs = await overlay.events.map(\.seq)
        XCTAssertEqual(seqs, [1])
    }

    /// Opening a chat with no connection reads it at once, and keeps the
    /// marker to send when the connection is back.
    func testMarkAsReadOfflineReadsNowAndKeepsTheMarker() async throws {
        let store = try makeStore()
        try store.refreshSummaries([ConvoSummaryDTO(id: "c1", title: "", sessionState: "running", lastSeq: 3,
                                                    snippet: "", createdAt: 0, unreadCount: 2)], adoptUnread: true)
        XCTAssertEqual(try store.conversation(id: "c1")?.displayUnreadCount, 2)
        let api = JournalAPI(serverURL: URL(string: "https://x")!)
        // Never begun: no socket, as when offline.
        let engine = makeEngine(store: store, connector: FakeJournalConnector([]), api: api)
        let service = JournalTimelineService(convoID: "c1", store: store, engine: engine, api: api, session: makeSession())

        try await service.markAsRead()

        XCTAssertEqual(try store.conversation(id: "c1")?.displayUnreadCount, 0)
        XCTAssertEqual(try store.queuedReads(), ["c1": 3])
    }

    /// The socket dies under the write: the same as no connection, since
    /// nothing marks an open chat read a second time.
    func testMarkAsReadOnASocketThatDiesKeepsTheMarker() async throws {
        let store = try makeStore()
        for seq in 1...3 {
            try store.applyJournal(JournalEvent(
                seq: Int64(seq), convoID: "c1", ts: Date(), sender: "agent:a", type: "text",
                payloadData: Data(#"{"body":"a"}"#.utf8)))
        }
        let socket = FakeJournalSocket()
        socket.serve(helloOK(3))
        let api = JournalAPI(serverURL: URL(string: "https://x")!)
        let engine = makeEngine(store: store, connector: FakeJournalConnector([socket]), api: api)
        let service = JournalTimelineService(convoID: "c1", store: store, engine: engine, api: api, session: makeSession())
        await engine.beginSync()
        try await engine.waitUntilReady()
        socket.failsWrites = true

        try await service.markAsRead()

        XCTAssertEqual(try store.queuedReads(), ["c1": 3])
        await engine.endSync()
    }

    // MARK: (f) an offline sendText queues durably instead of throwing —
    // the echo renders as .queued and the composer keeps nothing back.

    func testSendTextOfflineQueuesAndRendersQueuedEcho() async throws {
        let store = try makeStore()
        let api = JournalAPI(serverURL: URL(string: "https://x")!)
        // No socket at all and `beginSync()` never called: `liveConnection`
        // stays nil, exactly like calling send while genuinely offline.
        let engine = makeEngine(store: store, connector: FakeJournalConnector([]), api: api)
        let service = JournalTimelineService(convoID: "c1", store: store, engine: engine, api: api, session: makeSession())

        let (collector, task) = collectItems(service.items())
        try await waitUntil { await collector.values.last != nil } // initial empty snapshot

        // Offline is no longer an error — the message queues durably.
        try await service.sendText("hi there", inReplyTo: nil)

        try await waitUntil {
            guard let last = await collector.values.last else { return false }
            return last.contains { $0.isOwn && $0.sendState == .queued }
        }
        let queued = await collector.values.last!
        XCTAssertEqual(queued.count, 1)
        XCTAssertEqual(queued.first?.sendState, .queued)
        if case let .text(body, _) = queued.first?.kind {
            XCTAssertEqual(body, "hi there")
        } else {
            XCTFail("expected echo .text kind")
        }
        // And it is durably in the outbox, ready for the next connection.
        XCTAssertEqual(try store.outboxPending().map(\.body), ["hi there"])

        task.cancel()
    }

    // MARK: tap-to-retry requeues a failed row; discard removes it

    func testRetrySendRequeuesFailedOutboxRow() async throws {
        let store = try makeStore()
        let api = JournalAPI(serverURL: URL(string: "https://x")!)
        let engine = makeEngine(store: store, connector: FakeJournalConnector([]), api: api)
        let service = JournalTimelineService(convoID: "c1", store: store, engine: engine, api: api, session: makeSession())
        try store.outboxInsert(localID: "F", convoID: "c1", body: "stuck", now: Date())
        try store.outboxMarkFailed(localID: "F", error: "rejected")

        await service.retrySend(itemID: "echo:F")
        XCTAssertEqual(try store.outboxPending().map(\.localID), ["F"],
                       "retry puts the failed row back in the flush set")

        await service.discardSend(itemID: "echo:F")
        XCTAssertTrue(try store.outboxRows(convoID: "c1").isEmpty,
                      "discard removes the unsent message")
    }

    /// Through the service: discarding an attempted, failed send takes its
    /// echo off the timeline with the row (it is never held for a row that
    /// is not coming).
    func testDiscardingAFailedSendTakesItsEchoOffTheTimeline() async throws {
        let store = try makeStore()
        let api = JournalAPI(serverURL: URL(string: "https://x")!)
        let engine = makeEngine(store: store, connector: FakeJournalConnector([]), api: api)
        let service = JournalTimelineService(convoID: "c1", store: store, engine: engine, api: api, session: makeSession())
        try store.outboxInsert(localID: "F", convoID: "c1", body: "stuck", now: Date())
        try store.outboxMarkAttempt(localID: "F")
        try store.outboxMarkFailed(localID: "F", error: "rejected")
        let (collector, task) = collectItems(service.items())
        defer { task.cancel() }
        try await waitUntil { await collector.values.last?.contains { $0.id == "echo:F" } == true }

        await service.discardSend(itemID: "echo:F")
        try await waitUntil { await collector.values.last?.contains { $0.id == "echo:F" } == false }
    }

    // MARK: a queued voice note shows as a waiting bubble until its own row lands

    private func recording() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("timeline-queue-tests-\(UUID().uuidString).m4a")
        try Data("audio".utf8).write(to: url)
        return url
    }

    func testQueuedVoiceNoteOfflineRendersAsAWaitingVoiceNote() async throws {
        let store = try makeStore()
        let api = JournalAPI(serverURL: URL(string: "https://x")!)
        // Never started: no connection, as when genuinely offline.
        let engine = makeEngine(store: store, connector: FakeJournalConnector([]), api: api)
        let service = JournalTimelineService(convoID: "c1", store: store, engine: engine, api: api, session: makeSession())
        XCTAssertTrue(service.queuesMedia)
        let (collector, task) = collectItems(service.items())
        defer { task.cancel() }
        try await waitUntil { await collector.values.last != nil }

        try await service.sendText("typed first", inReplyTo: nil)
        try await service.queueMedia(
            [QueuedMediaAttachment(fileURL: try recording(), type: "file", name: "voice-note.m4a",
                                   contentType: "audio/mp4")],
            caption: "with words")

        try await waitUntil { await collector.values.last?.count == 2 }
        let items = await collector.values.last!
        XCTAssertEqual(items.map(\.sendState), [.queued, .queued])
        let note = try XCTUnwrap(items.last)
        XCTAssertTrue(note.isOwn)
        XCTAssertEqual(note.voiceNote, VoiceNoteTranscript.none, "drawn as a voice note, not a file")
        guard case let .file(url, filename, caption, _, expired, contentType) = note.kind else {
            return XCTFail("expected a file bubble")
        }
        XCTAssertNil(url)
        XCTAssertEqual(filename, "voice-note.m4a")
        XCTAssertEqual(caption, "with words")
        XCTAssertFalse(expired)
        XCTAssertEqual(contentType, "audio/mp4")
        let row = try XCTUnwrap(try store.mediaOutboxPending().first)
        XCTAssertEqual(note.id, "echo:\(row.localID)")
    }

    /// A queued photo's bubble names its file in the queue, so the picture
    /// shows while it waits; a queued file's has nothing to open.
    func testAQueuedImageNamesItsFileOnThisDevice() {
        let photo = MediaOutboxRecord(localID: "M1", convoID: "c1", createdAt: 1_000, file: "M1.png", type: "image",
                                      name: "pic.png", contentType: "image/png", size: 7, caption: "look")
        let item = JournalTimelineService.pendingMediaItem(photo, ownSender: "user:alice", sendState: .queued)
        XCTAssertEqual(item.id, "echo:M1")
        XCTAssertEqual(item.sendState, .queued)
        XCTAssertNil(item.voiceNote)
        guard case let .image(url, caption, sizeBytes, expired) = item.kind else { return XCTFail("expected an image bubble") }
        XCTAssertEqual(url, MediaOutboxFiles.url(for: "M1.png"))
        XCTAssertEqual(caption, "look")
        XCTAssertEqual(sizeBytes, 7)
        XCTAssertFalse(expired)

        let document = MediaOutboxRecord(localID: "M2", convoID: "c1", createdAt: 1_000, file: "M2.pdf", type: "file",
                                         name: "notes.pdf", contentType: "application/pdf", size: 9)
        guard case let .file(fileURL, filename, _, _, _, _) = JournalTimelineService.pendingMediaItem(
            document, ownSender: "user:alice", sendState: .queued).kind else { return XCTFail("expected a file bubble") }
        XCTAssertNil(fileURL)
        XCTAssertEqual(filename, "notes.pdf")
    }

    func testQueuedVoiceNoteLeavesWhenItsOwnRowArrives() async throws {
        let store = try makeStore()
        let api = JournalAPI(serverURL: URL(string: "https://x")!)
        let engine = makeEngine(store: store, connector: FakeJournalConnector([]), api: api)
        let service = JournalTimelineService(convoID: "c1", store: store, engine: engine, api: api, session: makeSession())
        try store.mediaOutboxInsert([MediaOutboxRecord(
            localID: "M1", convoID: "c1", createdAt: 1_000, file: "M1.m4a", type: "file",
            name: "voice-note.m4a", contentType: "audio/mp4", size: 5, blobRef: "b1", attempts: 1)])
        let (collector, task) = collectItems(service.items())
        defer { task.cancel() }
        try await waitUntil { await collector.values.last?.contains { $0.id == "echo:M1" } == true }

        // Its own journal row confirms it: one bubble, the delivered one.
        _ = try store.applyJournal(JournalEvent(
            seq: 1, convoID: "c1", ts: Date(timeIntervalSince1970: 2), sender: "user:alice", type: JournalEventType.file,
            payloadData: Data(#"{"blob_ref":"b1","name":"voice-note.m4a","content_type":"audio/mp4"}"#.utf8)))
        try await waitUntil {
            guard let last = await collector.values.last else { return false }
            return last.map(\.id) == ["1"]
        }
        let items = await collector.values.last!
        XCTAssertEqual(items.first?.sendState, .sent)
        XCTAssertTrue(try store.mediaOutboxPending().isEmpty)
    }

    func testFailedQueuedVoiceNoteShowsFailedAndCanBeRetriedOrDiscarded() async throws {
        let store = try makeStore()
        let api = JournalAPI(serverURL: URL(string: "https://x")!)
        let engine = makeEngine(store: store, connector: FakeJournalConnector([]), api: api)
        let service = JournalTimelineService(convoID: "c1", store: store, engine: engine, api: api, session: makeSession())
        try store.mediaOutboxInsert([MediaOutboxRecord(
            localID: "M1", convoID: "c1", createdAt: 1_000, file: "M1.m4a", type: "file",
            name: "voice-note.m4a", contentType: "audio/mp4", size: 5,
            state: .failed, lastError: "This file is too large")])
        let (collector, task) = collectItems(service.items())
        defer { task.cancel() }
        try await waitUntil { await collector.values.last?.contains { $0.id == "echo:M1" } == true }
        let shown = await collector.values.last!
        XCTAssertEqual(shown.first?.sendState, .failed(reason: "This file is too large"))

        await service.retrySend(itemID: "echo:M1")
        XCTAssertEqual(try store.mediaOutboxPending().map(\.localID), ["M1"])

        await service.discardSend(itemID: "echo:M1")
        XCTAssertNil(try store.mediaOutboxRow(localID: "M1"))
        try await waitUntil { await collector.values.last?.contains { $0.id == "echo:M1" } == false }
    }

    func testDiscardingOneOfSeveralAttachmentsTakesTheWholeMessageOffTheTimeline() async throws {
        let store = try makeStore()
        let api = JournalAPI(serverURL: URL(string: "https://x")!)
        let engine = makeEngine(store: store, connector: FakeJournalConnector([]), api: api)
        let service = JournalTimelineService(convoID: "c1", store: store, engine: engine, api: api, session: makeSession())
        // Both were written once, so a row that just leaves reads as delivered.
        try store.mediaOutboxInsert((1...2).map { index in
            MediaOutboxRecord(
                localID: "M\(index)", convoID: "c1", createdAt: 1_000, position: index - 1, file: "M\(index).png",
                type: "image", name: "x.png", contentType: "image/png", size: 5,
                batch: AttachmentBatchTag(id: "B", index: index, total: 2),
                blobRef: "b\(index)", state: .failed, attempts: 1, lastError: "Not allowed")
        })
        let (collector, task) = collectItems(service.items())
        defer { task.cancel() }
        try await waitUntil { await collector.values.last?.map(\.id) == ["echo:M1", "echo:M2"] }

        await service.discardSend(itemID: "echo:M1")
        XCTAssertNil(try store.mediaOutboxRow(localID: "M2"))
        try await waitUntil { await collector.values.last?.isEmpty == true }
    }

    // MARK: prompt replies must target a real journal row

    func testSendButtonResponseRejectsNonNumericPromptID() async throws {
        let store = try makeStore()
        let api = JournalAPI(serverURL: URL(string: "https://x")!)
        let engine = makeEngine(store: store, connector: FakeJournalConnector([]), api: api)
        let service = JournalTimelineService(convoID: "c1", store: store, engine: engine, api: api, session: makeSession())
        do {
            try await service.sendButtonResponse(selectedValues: ["Yes"], inReplyTo: "echo:abc")
            XCTFail("expected invalidPromptReference — '?? 0' used to send target_seq 0")
        } catch {
            XCTAssertEqual(error as? JournalChatError, .invalidPromptReference("echo:abc"))
        }
    }

    // MARK: pending-send suppression (echo ↔ journal-row handoff)

    private func outboxRow(_ localID: String, body: String,
                           state: OutboxRecord.State = .queued,
                           createdAt: Int64 = 0, attempts: Int = 1) -> OutboxRecord {
        OutboxRecord(localID: localID, convoID: "c1", body: body,
                     createdAt: createdAt, state: state, attempts: attempts, lastError: nil)
    }

    func testSendStateMapping() async throws {
        // .connecting covers journal catch-up on a LIVE socket, where the
        // connect-flush has already written attempted rows to the wire —
        // those must read "Sending…", not "waiting to send when online"
        // (bugbot "Queued label while already on the wire"). Unattempted
        // rows genuinely haven't left; offline (backoff) queues everything.
        let overlay = JournalTimelineService.OverlayState(staleness: 30)
        let attempted = outboxRow("a", body: "x", attempts: 1)
        let unattempted = outboxRow("b", body: "y", attempts: 0)
        let failed = outboxRow("f", body: "z", state: .failed)

        await overlay.setSyncState(.connecting)
        var state = await overlay.sendState(for: attempted)
        XCTAssertEqual(state, .sending)
        state = await overlay.sendState(for: unattempted)
        XCTAssertEqual(state, .queued)

        await overlay.setSyncState(.running)
        state = await overlay.sendState(for: unattempted)
        XCTAssertEqual(state, .sending)

        await overlay.setSyncState(.offline(reason: nil))
        state = await overlay.sendState(for: attempted)
        XCTAssertEqual(state, .queued)
        state = await overlay.sendState(for: failed)
        XCTAssertEqual(state, .failed(reason: "Not delivered"))
    }

    func testReconcileDoesNotSuppressNeverAttemptedSend() async throws {
        // Mirrors outboxDeleteFirstMatching's `attempts > 0` rule: an own
        // row with the same body as a row this device NEVER sent (queued
        // offline; the twin came from another device) must not hide the
        // echo — the engine keeps the row and will still deliver it, so
        // hiding it would make a message the user watched disappear
        // reappear later (bugbot "UI suppresses without outbox delete").
        let overlay = JournalTimelineService.OverlayState(staleness: 30)
        await overlay.setOutbox([outboxRow("unsent", body: "dup", attempts: 0)])
        let ownEvent = JournalEvent(
            seq: 1, convoID: "c1", ts: Date(), sender: "user:alice", type: "text",
            payloadData: Data(#"{"body":"dup"}"#.utf8))
        await overlay.reconcile(with: [ownEvent], ownSender: "user:alice")
        let visible = await overlay.visibleSends
        XCTAssertEqual(visible.map(\.localID), ["unsent"],
                       "a never-attempted row stays visible — it is still owed delivery")
    }

    func testReconcileSuppressesSendWithLeadingByteOrderMark() async throws {
        // The journal row's parsed body has lost the U+FEFF the row still
        // has, and the engine confirms the two as the same message.
        let overlay = JournalTimelineService.OverlayState(staleness: 30)
        await overlay.setOutbox([outboxRow("bom", body: "\u{FEFF}hello")])
        let ownEvent = JournalEvent(
            seq: 1, convoID: "c1", ts: Date(), sender: "user:alice", type: "text",
            payloadData: Data(#"{"body":"\ufeffhello"}"#.utf8))
        await overlay.reconcile(with: [ownEvent], ownSender: "user:alice")
        let visible = await overlay.visibleSends
        XCTAssertTrue(visible.isEmpty)
    }

    func testReconcileSuppressesQueuedCopyBeforeFailedOnDuplicateBody() async throws {
        // Two pending sends with identical text: one failed, one queued
        // (delivered). The delivered copy's journal row must suppress the
        // *queued* echo, leaving the failed one visible.
        let overlay = JournalTimelineService.OverlayState(staleness: 30)
        await overlay.setOutbox([
            outboxRow("failed-one", body: "dup", state: .failed, createdAt: 1),
            outboxRow("delivered-one", body: "dup", state: .queued, createdAt: 2),
        ])

        let ownEvent = JournalEvent(
            seq: 1, convoID: "c1", ts: Date(), sender: "user:alice", type: "text",
            payloadData: Data(#"{"body":"dup"}"#.utf8))
        await overlay.reconcile(with: [ownEvent], ownSender: "user:alice")

        let visible = await overlay.visibleSends
        XCTAssertEqual(visible.map(\.localID), ["failed-one"],
                       "the delivered copy hides; the failed one stays visible")
    }

    /// The other order: the outbox observation reports the confirming
    /// delete before the events observation reports the row (on a pool
    /// they fetch on separate readers). The delete commits with the row,
    /// so the echo stays until the row reaches the overlay, and the
    /// message is never drawn as neither.
    func testAnEchoWhoseRowLeavesBeforeItsEventArrivesStaysUntilTheEvent() async throws {
        let overlay = JournalTimelineService.OverlayState(staleness: 30)
        await overlay.setOutbox([outboxRow("sent", body: "hi")])
        await overlay.reconcile(with: [], ownSender: "user:alice")
        await overlay.setOutbox([])                                     // the delete, delivered first
        await overlay.reconcile(with: [], ownSender: "user:alice")
        var visible = await overlay.visibleSends
        XCTAssertEqual(visible.map(\.localID), ["sent"], "the message must show as its echo until its row lands")
        let ownEvent = JournalEvent(
            seq: 1, convoID: "c1", ts: Date(), sender: "user:alice", type: "text",
            payloadData: Data(#"{"body":"hi"}"#.utf8))
        await overlay.reconcile(with: [ownEvent], ownSender: "user:alice")
        visible = await overlay.visibleSends
        XCTAssertTrue(visible.isEmpty, "the row has landed: the echo goes")
    }

    private func ownText(_ seq: Int64, _ body: String, fallback: Bool = false) -> JournalEvent {
        let payload = fallback ? #"{"body":"\#(body)","fallback_for":"it_1"}"# : #"{"body":"\#(body)"}"#
        return JournalEvent(seq: seq, convoID: "c1", ts: Date(), sender: "user:alice", type: "text",
                            payloadData: Data(payload.utf8))
    }

    private func agentText(_ seq: Int64) -> JournalEvent {
        JournalEvent(seq: seq, convoID: "c1", ts: Date(), sender: "agent:box-a", type: "text",
                     payloadData: Data(#"{"body":"earlier"}"#.utf8))
    }

    /// The confirmation can reach the overlay before the outbox observation
    /// reports the send as attempted: the two are observed separately. No
    /// later pass brings that journal row again, so when the row leaves
    /// the outbox its echo must not be held, or it shows "Sending…" under
    /// the delivered message until the staleness sweep.
    func testAnEchoConfirmedBeforeItsRowWasAttemptedIsNotHeldWhenItLeaves() async throws {
        let overlay = JournalTimelineService.OverlayState(staleness: 30)
        await overlay.setTail([agentText(1)], epoch: 0)                         // the chat's first load
        await overlay.reconcile(with: [agentText(1)], ownSender: "user:alice")
        await overlay.setOutbox([outboxRow("sent", body: "hi", attempts: 0)])
        await overlay.reconcile(with: [agentText(1), ownText(2, "hi")], ownSender: "user:alice")
        await overlay.setOutbox([outboxRow("sent", body: "hi", attempts: 1)])
        var visible = await overlay.visibleSends
        XCTAssertEqual(visible.map(\.localID), ["sent"], "a row still in the outbox is never hidden by a remembered row")
        await overlay.setOutbox([])
        visible = await overlay.visibleSends
        XCTAssertTrue(visible.isEmpty, "its journal row was already seen: nothing to hold the echo for")
    }

    /// Same, with the confirmation arriving before the outbox reports the
    /// row at all.
    func testAnEchoConfirmedBeforeTheOutboxReportedItIsNotHeldWhenItLeaves() async throws {
        let overlay = JournalTimelineService.OverlayState(staleness: 30)
        await overlay.setTail([agentText(1)], epoch: 0)
        await overlay.reconcile(with: [agentText(1)], ownSender: "user:alice")
        await overlay.reconcile(with: [agentText(1), ownText(2, "hi")], ownSender: "user:alice")
        await overlay.setOutbox([outboxRow("sent", body: "hi", attempts: 0)])
        await overlay.setOutbox([outboxRow("sent", body: "hi", attempts: 1)])
        await overlay.setOutbox([])
        let visible = await overlay.visibleSends
        XCTAssertTrue(visible.isEmpty)
    }

    /// A brand-new chat has no history: its first message's confirmation
    /// counts too.
    func testInAnEmptyChatTheFirstConfirmationIsRemembered() async throws {
        let overlay = JournalTimelineService.OverlayState(staleness: 30)
        await overlay.setTail([], epoch: 0)
        await overlay.reconcile(with: [ownText(1, "hi")], ownSender: "user:alice")
        await overlay.setOutbox([outboxRow("sent", body: "hi", attempts: 1)])
        await overlay.setOutbox([])
        let visible = await overlay.visibleSends
        XCTAssertTrue(visible.isEmpty)
    }

    /// Own rows in the chat's first load are history, not confirmations: a
    /// later send with the same words is still held until its own row.
    func testAnOwnRowFromTheFirstLoadDoesNotReleaseALaterEcho() async throws {
        let overlay = JournalTimelineService.OverlayState(staleness: 30)
        await overlay.setTail([ownText(1, "hi")], epoch: 0)
        await overlay.reconcile(with: [ownText(1, "hi")], ownSender: "user:alice")
        await overlay.setOutbox([outboxRow("sent", body: "hi")])
        await overlay.setOutbox([])
        let visible = await overlay.visibleSends
        XCTAssertEqual(visible.map(\.localID), ["sent"], "held until its own row lands")
    }

    /// The journal's hidden mirror of an item card is never a send's
    /// confirmation (the store ignores it too).
    func testAFallbackMirrorDoesNotReleaseAnEcho() async throws {
        let overlay = JournalTimelineService.OverlayState(staleness: 30)
        await overlay.setTail([agentText(1)], epoch: 0)
        await overlay.reconcile(with: [agentText(1)], ownSender: "user:alice")
        await overlay.reconcile(with: [agentText(1), ownText(2, "hi", fallback: true)], ownSender: "user:alice")
        await overlay.setOutbox([outboxRow("sent", body: "hi")])
        await overlay.setOutbox([])
        let visible = await overlay.visibleSends
        XCTAssertEqual(visible.map(\.localID), ["sent"])
    }

    /// Another device's row releases no echo in any order: not one still in
    /// the outbox, not a held one, and it is not remembered for a later one.
    func testAnotherDevicesRowReleasesNoEcho() async throws {
        let isOther: @Sendable (Int64) -> Bool = { $0 == 2 }
        let events = [agentText(1), ownText(2, "ok")]
        for order in ["inOutbox", "held", "later"] {
            let overlay = JournalTimelineService.OverlayState(staleness: 30)
            await overlay.setTail([agentText(1)], epoch: 0)
            await overlay.reconcile(with: [agentText(1)], ownSender: "user:alice", isFromAnotherDevice: isOther)
            if order != "later" { await overlay.setOutbox([outboxRow("mine", body: "ok")]) }
            if order == "held" { await overlay.setOutbox([]) }
            await overlay.reconcile(with: events, ownSender: "user:alice", isFromAnotherDevice: isOther)
            if order == "later" {
                await overlay.setOutbox([outboxRow("mine", body: "ok")])
                await overlay.setOutbox([])
            }
            var visible = await overlay.visibleSends
            XCTAssertEqual(visible.map(\.localID), ["mine"], order)
            await overlay.reconcile(with: events + [ownText(3, "ok")], ownSender: "user:alice", isFromAnotherDevice: isOther)
            visible = await overlay.visibleSends
            XCTAssertTrue(visible.isEmpty, "\(order): its own row confirms it")
        }
    }

    /// A remembered row is used once: a second send with the same words
    /// is held for its own row.
    func testARememberedRowReleasesOnlyOneEcho() async throws {
        let overlay = JournalTimelineService.OverlayState(staleness: 30)
        await overlay.setTail([agentText(1)], epoch: 0)
        await overlay.reconcile(with: [agentText(1)], ownSender: "user:alice")
        await overlay.reconcile(with: [agentText(1), ownText(2, "ok")], ownSender: "user:alice")
        await overlay.setOutbox([outboxRow("first", body: "ok", createdAt: 1), outboxRow("second", body: "ok", createdAt: 2)])
        await overlay.setOutbox([])
        let visible = await overlay.visibleSends
        XCTAssertEqual(visible.count, 1, "one row confirmed one send; the other waits for its own")
    }

    /// A remembered row past the staleness is never claimed, even before
    /// the next reconcile sweeps it: after the chat is closed and opened
    /// again, the outbox can report before any reconcile runs.
    func testARememberedRowPastTheStalenessReleasesNoEcho() async throws {
        let overlay = JournalTimelineService.OverlayState(staleness: 0.02)
        await overlay.setTail([agentText(1)], epoch: 0)
        await overlay.reconcile(with: [agentText(1)], ownSender: "user:alice")
        await overlay.reconcile(with: [agentText(1), ownText(2, "hi")], ownSender: "user:alice")
        try await Task.sleep(for: .milliseconds(60))
        await overlay.setOutbox([outboxRow("later", body: "hi", attempts: 1)])
        await overlay.setOutbox([])
        let visible = await overlay.visibleSends
        XCTAssertEqual(visible.map(\.localID), ["later"], "a stale remembered row confirms nothing: the echo waits for its own row")
    }

    /// Two held echoes with the same text, a failed one and a newer queued
    /// one, both deleted before either row arrives: the first row retires
    /// the queued echo, as the engine's delete did, and the failed one
    /// waits for its own row.
    func testAHeldEchoIsMatchedQueuedFirstLikeTheEngine() async throws {
        let overlay = JournalTimelineService.OverlayState(staleness: 30)
        await overlay.setOutbox([
            outboxRow("failed-one", body: "dup", state: .failed, createdAt: 1),
            outboxRow("delivered-one", body: "dup", state: .queued, createdAt: 2),
        ])
        await overlay.setOutbox([])
        let first = JournalEvent(
            seq: 1, convoID: "c1", ts: Date(), sender: "user:alice", type: "text",
            payloadData: Data(#"{"body":"dup"}"#.utf8))
        await overlay.reconcile(with: [first], ownSender: "user:alice")
        let visible = await overlay.visibleSends
        XCTAssertEqual(visible.map(\.localID), ["failed-one"],
                       "the queued copy's echo goes with the first row; the failed one waits for its own")
    }

    /// The held echo is no longer a durable send (its row was confirmed),
    /// so the overlay's staleness sweep is a safe backstop for it.
    func testAHeldEchoIsSweptAfterTheStaleness() async throws {
        let overlay = JournalTimelineService.OverlayState(staleness: 0.02)
        await overlay.setOutbox([outboxRow("sent", body: "hi")])
        await overlay.setOutbox([])
        try await Task.sleep(for: .milliseconds(60))
        await overlay.reconcile(with: [], ownSender: "user:alice")
        let visible = await overlay.visibleSends
        XCTAssertTrue(visible.isEmpty)
    }

    /// A discarded send has no row coming: its echo goes with its row.
    func testADiscardedEchoLeavesWithItsRow() async throws {
        let overlay = JournalTimelineService.OverlayState(staleness: 30)
        await overlay.setOutbox([outboxRow("failed", body: "hi", state: .failed)])
        await overlay.discard(localID: "failed")
        await overlay.setOutbox([])
        let visible = await overlay.visibleSends
        XCTAssertTrue(visible.isEmpty)
    }

    func testPendingSendsAreExemptFromStalenessSweep() async throws {
        // Outbox rows are durable at-least-once sends — a queued message
        // must never evaporate on a timer (2026-07-13: send on a dead
        // socket, message vanished 30s later).
        let overlay = JournalTimelineService.OverlayState(staleness: 0.02)
        await overlay.setOutbox([outboxRow("kept", body: "queued one")])
        try await Task.sleep(for: .milliseconds(60))
        await overlay.reconcile(with: [], ownSender: "user:alice")
        let visible = await overlay.visibleSends
        XCTAssertEqual(visible.map(\.localID), ["kept"])
    }

    func testDeliveredRetrySuppressesFailedEcho() async throws {
        // Only a failed copy matches the arriving own row → that row IS
        // the successful retry landing; the failure is resolved.
        let overlay = JournalTimelineService.OverlayState(staleness: 30)
        await overlay.setOutbox([outboxRow("failed-one", body: "dup", state: .failed)])
        let ownEvent = JournalEvent(
            seq: 1, convoID: "c1", ts: Date(), sender: "user:alice", type: "text",
            payloadData: Data(#"{"body":"dup"}"#.utf8))
        await overlay.reconcile(with: [ownEvent], ownSender: "user:alice")
        let visible = await overlay.visibleSends
        XCTAssertTrue(visible.isEmpty, "a delivered retry resolves the failed echo")
    }

    func testOldHistoryRowDoesNotSuppressFreshSend() async throws {
        // reconcile re-walks the FULL event list on every emit. An old own
        // message with the same body (seen in a prior reconcile) must not
        // hide a fresh pending send — only rows ARRIVING may (bugbot
        // "History clears failed echo").
        let overlay = JournalTimelineService.OverlayState(staleness: 30)
        let oldOwnRow = JournalEvent(
            seq: 5, convoID: "c1", ts: Date(), sender: "user:alice", type: "text",
            payloadData: Data(#"{"body":"dup"}"#.utf8))
        await overlay.reconcile(with: [oldOwnRow], ownSender: "user:alice") // row is now history
        await overlay.setOutbox([outboxRow("fresh", body: "dup")])
        await overlay.reconcile(with: [oldOwnRow], ownSender: "user:alice") // same list re-walked
        let visible = await overlay.visibleSends
        XCTAssertEqual(visible.map(\.localID), ["fresh"],
                       "an already-seen row must not hide a newer send")
    }

    func testSuppressionMarkerDropsWhenRowLeavesOutbox() async throws {
        // The engine's delivery-confirmed delete removes the row; the
        // suppression marker must go with it so the set can't pin memory
        // (and a reused localID could never be silently hidden).
        let overlay = JournalTimelineService.OverlayState(staleness: 30)
        await overlay.setOutbox([outboxRow("a", body: "dup")])
        let ownEvent = JournalEvent(
            seq: 1, convoID: "c1", ts: Date(), sender: "user:alice", type: "text",
            payloadData: Data(#"{"body":"dup"}"#.utf8))
        await overlay.reconcile(with: [ownEvent], ownSender: "user:alice")
        await overlay.setOutbox([]) // engine deleted the row
        await overlay.setOutbox([outboxRow("a", body: "new message")])
        let visible = await overlay.visibleSends
        XCTAssertEqual(visible.map(\.localID), ["a"], "marker must not outlive the row")
    }

    // MARK: (g) a stalled overlay (no finalize, no further activity) self-
    // prunes via the periodic sweep instead of sitting in the snapshot
    // forever waiting for the next store/ephemeral/echo event.

    func testStalledOverlaySelfPrunesViaPeriodicSweep() async throws {
        let store = try makeStore()
        let socket = FakeJournalSocket()
        socket.serve(helloOK(0))
        let api = JournalAPI(serverURL: URL(string: "https://x")!)
        let engine = makeEngine(store: store, connector: FakeJournalConnector([socket]), api: api)
        let service = JournalTimelineService(convoID: "c1", store: store, engine: engine, api: api,
                                             session: makeSession(),
                                             overlayStaleness: .milliseconds(80), sweepInterval: .milliseconds(40))
        await engine.beginSync()
        try await engine.waitUntilReady()

        let (collector, task) = collectItems(service.items())
        try await waitUntil { await collector.values.last != nil } // initial empty snapshot

        socket.serve(#"{"kind":"ephemeral","convo_id":"c1","message_ref":"m1","replace_text":"thinking…"}"#)
        try await waitUntil { await collector.values.last?.contains { $0.id == "eph:m1" } == true }

        // No further store/ephemeral/echo activity from here on: only the
        // periodic sweep can trigger the re-emit that lets `reconcile`'s
        // staleness cutoff prune this row.
        try await waitUntil(timeout: 1) {
            guard let last = await collector.values.last else { return false }
            return !last.contains { $0.id == "eph:m1" }
        }

        task.cancel()
        await engine.endSync()
    }

    // MARK: (h) tool_stream overlay — live command-output tiles

    /// Count of non-nil `viewing` ops the service has sent. The `items()`
    /// subscription itself sends one (baseline); every accepted resync
    /// request adds another. The teardown `viewing: null` is excluded.
    private func viewingCount(_ socket: FakeJournalSocket) -> Int {
        socket.sent.compactMap {
            (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any]
        }.filter { $0["op"] as? String == "viewing" && $0["convo_id"] is String }.count
    }

    private func toolStreamFrame(_ ref: String, _ event: String) -> String {
        #"{"kind":"ephemeral","convo_id":"c1","message_ref":"\#(ref)","tool_stream":\#(event)}"#
    }

    private func toolStreamItem(in items: [TimelineItem]?, ref: String) -> TimelineItem? {
        items?.first { $0.id == "toolstream:\(ref)" }
    }

    func testToolStreamAppendsCoalesceAndOverlapTrims() async throws {
        let store = try makeStore()
        let socket = FakeJournalSocket()
        socket.serve(helloOK(0))
        let api = JournalAPI(serverURL: URL(string: "https://x")!)
        let engine = makeEngine(store: store, connector: FakeJournalConnector([socket]), api: api)
        let service = JournalTimelineService(convoID: "c1", store: store, engine: engine, api: api, session: makeSession())
        await engine.beginSync()
        try await engine.waitUntilReady()
        let (collector, task) = collectItems(service.items())
        try await waitUntil { await collector.values.last != nil }

        socket.serve(toolStreamFrame("tu1", #"{"event":"append","offset":0,"chunk":"one"}"#))
        socket.serve(toolStreamFrame("tu1", #"{"event":"append","offset":3,"chunk":"two"}"#))
        // Idempotent retry: bytes 3..<6 resent with 3 extra on the end.
        socket.serve(toolStreamFrame("tu1", #"{"event":"append","offset":3,"chunk":"twoXYZ"}"#))

        try await waitUntil {
            guard case let .toolStreamLive(_, _, text, _)? =
                self.toolStreamItem(in: await collector.values.last, ref: "tu1")?.kind else { return false }
            return text == "onetwoXYZ"
        }

        task.cancel()
        await engine.endSync()
    }

    func testToolStreamSyncReplacesContentAndSuppliesMeta() async throws {
        let store = try makeStore()
        let socket = FakeJournalSocket()
        socket.serve(helloOK(0))
        let api = JournalAPI(serverURL: URL(string: "https://x")!)
        let engine = makeEngine(store: store, connector: FakeJournalConnector([socket]), api: api)
        let service = JournalTimelineService(convoID: "c1", store: store, engine: engine, api: api, session: makeSession())
        await engine.beginSync()
        try await engine.waitUntilReady()
        let (collector, task) = collectItems(service.items())
        try await waitUntil { await collector.values.last != nil }

        socket.serve(toolStreamFrame("tu1", #"{"event":"append","offset":0,"chunk":"junk"}"#))
        socket.serve(toolStreamFrame("tu1", #"{"event":"sync","meta":{"tool":"Bash","command":"make"},"offset":0,"content":"$ make\n","head_truncated":false}"#))

        try await waitUntil {
            guard case let .toolStreamLive(_, command, text, headTruncated)? =
                self.toolStreamItem(in: await collector.values.last, ref: "tu1")?.kind else { return false }
            return command == "make" && text == "$ make\n" && !headTruncated
        }

        task.cancel()
        await engine.endSync()
    }

    /// Final review C1: the Mac panel + main chat (or an iOS sheet over a
    /// chat) are two live timelines on one connection. Tearing one down
    /// must leave the other viewed — never a blanket `viewing: null`.
    func testTearingDownOneTimelineKeepsTheOtherViewed() async throws {
        let store = try makeStore()
        let socket = FakeJournalSocket()
        socket.serve(helloOK(0))
        let api = JournalAPI(serverURL: URL(string: "https://x")!)
        let engine = makeEngine(store: store, connector: FakeJournalConnector([socket]), api: api)
        let main = JournalTimelineService(convoID: "c1", store: store, engine: engine, api: api, session: makeSession())
        let panel = JournalTimelineService(convoID: "coord", store: store, engine: engine, api: api, session: makeSession())
        await engine.beginSync()
        try await engine.waitUntilReady()
        let (_, mainTask) = collectItems(main.items())
        try await waitUntil { self.lastViewing(socket)?["convo_ids"] as? [String] == ["c1"] }
        let (_, panelTask) = collectItems(panel.items())
        try await waitUntil { self.lastViewing(socket)?["convo_ids"] as? [String] == ["c1", "coord"] }

        panelTask.cancel()
        try await waitUntil { self.lastViewing(socket)?["convo_ids"] as? [String] == ["c1"] }
        XCTAssertEqual(lastViewing(socket)?["convo_id"] as? String, "c1")
        mainTask.cancel()
        try await waitUntil { self.lastViewing(socket)?["convo_ids"] as? [String] == [] }
        await engine.endSync()
    }

    private func lastViewing(_ socket: FakeJournalSocket) -> [String: Any]? {
        socket.sent.compactMap {
            (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any]
        }.last { $0["op"] as? String == "viewing" }
    }

    func testToolStreamGapDropsChunkAndResendsViewing() async throws {
        let store = try makeStore()
        let socket = FakeJournalSocket()
        socket.serve(helloOK(0))
        let api = JournalAPI(serverURL: URL(string: "https://x")!)
        let engine = makeEngine(store: store, connector: FakeJournalConnector([socket]), api: api)
        let service = JournalTimelineService(convoID: "c1", store: store, engine: engine, api: api, session: makeSession())
        await engine.beginSync()
        try await engine.waitUntilReady()
        let (collector, task) = collectItems(service.items())
        try await waitUntil { await collector.values.last != nil }
        try await waitUntil { self.viewingCount(socket) == 1 } // items() baseline

        // Buffer established via sync (no resync-debounce entry for tu1).
        socket.serve(toolStreamFrame("tu1", #"{"event":"sync","meta":{"tool":"Bash","command":"make"},"offset":0,"content":"ab","head_truncated":false}"#))
        try await waitUntil { self.toolStreamItem(in: await collector.values.last, ref: "tu1") != nil }
        XCTAssertEqual(viewingCount(socket), 1)

        // Gap: end is 2, offset 999 — chunk dropped, viewing re-sent.
        socket.serve(toolStreamFrame("tu1", #"{"event":"append","offset":999,"chunk":"lost"}"#))
        try await waitUntil { self.viewingCount(socket) == 2 }
        // A second gapped append inside the 2s debounce window adds nothing.
        socket.serve(toolStreamFrame("tu1", #"{"event":"append","offset":999,"chunk":"lost"}"#))
        // Deterministic emit boundary: land a journal row and wait for it.
        socket.serve(journalFrame(seq: 1, payload: ["body": "marker"]))
        try await waitUntil { await collector.values.last?.contains { $0.id == "1" } == true }

        XCTAssertEqual(viewingCount(socket), 2, "debounce must swallow the second gap resync")
        guard case let .toolStreamLive(_, _, text, _)? =
            toolStreamItem(in: await collector.values.last, ref: "tu1")?.kind else {
            return XCTFail("tile missing")
        }
        XCTAssertEqual(text, "ab", "gapped chunk must be dropped, not spliced")

        task.cancel()
        await engine.endSync()
    }

    func testToolStreamMidJoinWithoutSyncRequestsViewing() async throws {
        let store = try makeStore()
        let socket = FakeJournalSocket()
        socket.serve(helloOK(0))
        let api = JournalAPI(serverURL: URL(string: "https://x")!)
        let engine = makeEngine(store: store, connector: FakeJournalConnector([socket]), api: api)
        let service = JournalTimelineService(convoID: "c1", store: store, engine: engine, api: api, session: makeSession())
        await engine.beginSync()
        try await engine.waitUntilReady()
        let (collector, task) = collectItems(service.items())
        try await waitUntil { await collector.values.last != nil }
        try await waitUntil { self.viewingCount(socket) == 1 }

        // No offset-0 frame ever seen: nothing to render yet, but the
        // service must ask for scrollback (a sync) by re-sending viewing.
        socket.serve(toolStreamFrame("tu1", #"{"event":"append","offset":512,"chunk":"tail"}"#))
        try await waitUntil { self.viewingCount(socket) == 2 }
        let snapshot = await collector.values.last
        XCTAssertNil(toolStreamItem(in: snapshot, ref: "tu1"))

        task.cancel()
        await engine.endSync()
    }

    func testToolStreamEndRemovesTile() async throws {
        let store = try makeStore()
        let socket = FakeJournalSocket()
        socket.serve(helloOK(0))
        let api = JournalAPI(serverURL: URL(string: "https://x")!)
        let engine = makeEngine(store: store, connector: FakeJournalConnector([socket]), api: api)
        let service = JournalTimelineService(convoID: "c1", store: store, engine: engine, api: api, session: makeSession())
        await engine.beginSync()
        try await engine.waitUntilReady()
        let (collector, task) = collectItems(service.items())
        try await waitUntil { await collector.values.last != nil }

        socket.serve(toolStreamFrame("tu1", #"{"event":"append","offset":0,"chunk":"x"}"#))
        try await waitUntil { self.toolStreamItem(in: await collector.values.last, ref: "tu1") != nil }

        socket.serve(toolStreamFrame("tu1", #"{"event":"end","reason":"stale"}"#))
        try await waitUntil { self.toolStreamItem(in: await collector.values.last, ref: "tu1") == nil }

        task.cancel()
        await engine.endSync()
    }

    func testToolStreamEndRetiresRefAndLateAppendIsIgnored() async throws {
        // Companion to `testDurableToolOutputRetiresTileAndLateAppendIsIgnored`:
        // an `end` frame (server idle sweep freed the buffer) must retire the
        // ref exactly like a durable row does, so a reordered/late append
        // for the same ref can't recreate a tile the server already
        // disowned (bugbot: "tool_stream end leaves ref unretired").
        let store = try makeStore()
        let socket = FakeJournalSocket()
        socket.serve(helloOK(0))
        let api = JournalAPI(serverURL: URL(string: "https://x")!)
        let engine = makeEngine(store: store, connector: FakeJournalConnector([socket]), api: api)
        let service = JournalTimelineService(convoID: "c1", store: store, engine: engine, api: api, session: makeSession())
        await engine.beginSync()
        try await engine.waitUntilReady()
        let (collector, task) = collectItems(service.items())
        try await waitUntil { await collector.values.last != nil }

        socket.serve(toolStreamFrame("tu1", #"{"event":"append","offset":0,"chunk":"x"}"#))
        try await waitUntil { self.toolStreamItem(in: await collector.values.last, ref: "tu1") != nil }

        socket.serve(toolStreamFrame("tu1", #"{"event":"end","reason":"stale"}"#))
        try await waitUntil { self.toolStreamItem(in: await collector.values.last, ref: "tu1") == nil }
        let viewingsBeforeLate = viewingCount(socket)

        // Late/reordered append for the now-ended ref must not reopen the
        // tile, and must not trigger a resync viewing re-send.
        socket.serve(toolStreamFrame("tu1", #"{"event":"append","offset":1,"chunk":"late"}"#))
        socket.serve(journalFrame(seq: 1, payload: ["body": "marker"]))
        try await waitUntil { await collector.values.last?.contains { $0.id == "1" } == true }

        let afterLate = await collector.values.last
        XCTAssertNil(toolStreamItem(in: afterLate, ref: "tu1"),
                     "late append after `end` re-opened a retired tile")
        XCTAssertEqual(viewingCount(socket), viewingsBeforeLate,
                       "retired refs must not request resyncs")

        task.cancel()
        await engine.endSync()
    }

    func testDurableToolOutputRetiresTileAndLateAppendIsIgnored() async throws {
        let store = try makeStore()
        let socket = FakeJournalSocket()
        socket.serve(helloOK(0))
        let api = JournalAPI(serverURL: URL(string: "https://x")!)
        let engine = makeEngine(store: store, connector: FakeJournalConnector([socket]), api: api)
        let service = JournalTimelineService(convoID: "c1", store: store, engine: engine, api: api, session: makeSession())
        await engine.beginSync()
        try await engine.waitUntilReady()
        let (collector, task) = collectItems(service.items())
        try await waitUntil { await collector.values.last != nil }

        socket.serve(toolStreamFrame("tu1", #"{"event":"append","offset":0,"chunk":"$ make\n"}"#))
        try await waitUntil { self.toolStreamItem(in: await collector.values.last, ref: "tu1") != nil }
        let viewingsBeforeRetire = viewingCount(socket)

        // Durable completion row — the same payload shape finalize produces.
        socket.serve(journalFrame(seq: 1, type: "tool_output", payload: [
            "message_ref": "tu1", "command": "make", "exit_code": 0, "denied": false,
            "truncated": false, "snippet": "$ make", "blob_ref": "b1", "live_log": true,
        ]))
        try await waitUntil {
            guard let last = await collector.values.last else { return false }
            return last.contains { $0.id == "1" } && !last.contains { $0.id == "toolstream:tu1" }
        }

        // Late flush (protocol allows ≤200ms after the completion frame):
        // must not re-open the tile, and must not request a resync.
        socket.serve(toolStreamFrame("tu1", #"{"event":"append","offset":7,"chunk":"late"}"#))
        socket.serve(journalFrame(seq: 2, payload: ["body": "marker"]))
        try await waitUntil { await collector.values.last?.contains { $0.id == "2" } == true }

        let afterLate = await collector.values.last
        XCTAssertNil(toolStreamItem(in: afterLate, ref: "tu1"),
                     "late append re-opened a retired tile")
        XCTAssertEqual(viewingCount(socket), viewingsBeforeRetire,
                       "retired refs must not request resyncs")

        task.cancel()
        await engine.endSync()
    }

    func testToolStreamSurvivesTextStalenessSweepButNotToolStaleness() async throws {
        let store = try makeStore()
        let socket = FakeJournalSocket()
        socket.serve(helloOK(0))
        let api = JournalAPI(serverURL: URL(string: "https://x")!)
        let engine = makeEngine(store: store, connector: FakeJournalConnector([socket]), api: api)
        let service = JournalTimelineService(convoID: "c1", store: store, engine: engine, api: api,
                                             session: makeSession(),
                                             overlayStaleness: .milliseconds(80),
                                             sweepInterval: .milliseconds(40),
                                             toolStreamStaleness: .milliseconds(400))
        await engine.beginSync()
        try await engine.waitUntilReady()
        let (collector, task) = collectItems(service.items())
        try await waitUntil { await collector.values.last != nil }

        socket.serve(toolStreamFrame("tu1", #"{"event":"append","offset":0,"chunk":"quiet build"}"#))
        try await waitUntil { self.toolStreamItem(in: await collector.values.last, ref: "tu1") != nil }

        // Past the text-overlay staleness (80ms) with several sweeps ticked:
        // a quiet-but-running command's tile must survive.
        try await Task.sleep(for: .milliseconds(160))
        let midway = await collector.values.last
        XCTAssertNotNil(toolStreamItem(in: midway, ref: "tu1"),
                        "tool tile swept by the text staleness cutoff")

        // Past its own staleness it self-prunes via the sweep.
        try await waitUntil(timeout: 1) {
            self.toolStreamItem(in: await collector.values.last, ref: "tu1") == nil
        }

        task.cancel()
        await engine.endSync()
    }
}

// MARK: - Local test fakes
//
// ChatTests can't import JournalTests' fakes (separate SPM test target), so
// this mirrors the FakeWebSocketConnection / FakeConnector pair from
// MatronShared/Tests/JournalTests/FakeWebSocket.swift against the public
// `WebSocketConnection` / `WebSocketConnecting` protocols.

/// Scriptable fake socket. Push server frames with `serve(_:)`.
private final class FakeJournalSocket: WebSocketConnection, @unchecked Sendable {
    private let lock = NSLock()
    private var incoming: [String] = []
    private var waiters: [CheckedContinuation<String, Error>] = []
    private var closed = false
    private var _sent: [String] = []
    /// Read under the lock: the engine sends from its own task while a
    /// test polls this.
    var sent: [String] { lock.withLock { _sent } }

    func serve(_ text: String) {
        lock.lock()
        if let waiter = waiters.first {
            waiters.removeFirst()
            lock.unlock()
            waiter.resume(returning: text)
        } else {
            incoming.append(text)
            lock.unlock()
        }
    }

    func closeFromServer() {
        lock.lock()
        closed = true
        let pending = waiters
        waiters = []
        let pings = heldPings
        heldPings = []
        lock.unlock()
        pending.forEach { $0.resume(throwing: JournalConnectionError.socketClosed) }
        pings.forEach { $0.resume(throwing: JournalConnectionError.socketClosed) }
    }

    private var pingsHeld = false
    private var heldPings: [CheckedContinuation<Void, Error>] = []
    private var _pingCount = 0
    /// Pings asked for so far.
    var pingCount: Int { lock.withLock { _pingCount } }

    /// From now on a ping waits for `releasePings()` (or the socket
    /// closing) before its pong: the journal still busy with what came
    /// before it.
    func holdPings() { lock.withLock { pingsHeld = true } }

    func releasePings() {
        let waiting = lock.withLock { () -> [CheckedContinuation<Void, Error>] in
            pingsHeld = false
            defer { heldPings = [] }
            return heldPings
        }
        waiting.forEach { $0.resume() }
    }

    private func heldPing() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            lock.lock()
            _pingCount += 1
            if pingsHeld, !closed {
                heldPings.append(continuation)
                lock.unlock()
            } else {
                let closed = closed && pingsHeld
                lock.unlock()
                if closed { continuation.resume(throwing: JournalConnectionError.socketClosed) } else { continuation.resume() }
            }
        }
    }

    /// Set: every write fails as on a socket that has just died, while
    /// the engine still holds it as its live connection.
    var failsWrites: Bool {
        get { lock.withLock { _failsWrites } }
        set { lock.withLock { _failsWrites = newValue } }
    }
    private var _failsWrites = false

    func sendText(_ text: String) async throws {
        lock.lock()
        defer { lock.unlock() }
        if closed || _failsWrites { throw JournalConnectionError.socketClosed }
        _sent.append(text)
    }

    func receiveText() async throws -> String {
        // One critical section: checking `incoming` and registering the
        // waiter under separate locks lets a frame served in between sit in
        // `incoming` with nobody reading it, and the test times out.
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if !incoming.isEmpty {
                let next = incoming.removeFirst()
                lock.unlock()
                continuation.resume(returning: next)
            } else if closed {
                lock.unlock()
                continuation.resume(throwing: JournalConnectionError.socketClosed)
            } else {
                waiters.append(continuation)
                lock.unlock()
            }
        }
    }

    func ping() async throws { try await heldPing() }
    func close() { closeFromServer() }

    /// Convenience: last sent frame decoded as a JSON object.
    var lastSentObject: [String: Any]? {
        guard let last = sent.last else { return nil }
        return (try? JSONSerialization.jsonObject(with: Data(last.utf8))) as? [String: Any]
    }
}

/// Hands out pre-built fake connections in order.
private final class FakeJournalConnector: WebSocketConnecting, @unchecked Sendable {
    private let lock = NSLock()
    private var queue: [FakeJournalSocket]

    init(_ connections: [FakeJournalSocket]) { queue = connections }

    func connect(to url: URL) async throws -> any WebSocketConnection {
        lock.lock()
        defer { lock.unlock() }
        guard !queue.isEmpty else { throw JournalConnectionError.socketClosed }
        return queue.removeFirst()
    }
}

/// A sign-in state the test can flip while a timeline holds it.
private actor SignInFlag {
    private(set) var value = true
    func set(_ newValue: Bool) { value = newValue }
}

/// Records every `search.index(...)` call so `paginateBackward` tests can
/// assert on both the fed body and event id.
private actor RecordingSearchService: SearchService {
    struct Indexed { let roomID: String; let eventID: String; let sender: String; let body: String }
    private(set) var indexed: [Indexed] = []

    func index(roomID: String, eventID: String, sender: String, timestamp: Date, body: String) async throws {
        indexed.append(Indexed(roomID: roomID, eventID: eventID, sender: sender, body: body))
    }
    func remove(eventID: String) async throws {}
    func query(_ text: String, limit: Int) async throws -> [SearchHit] { [] }
    func wipe() async throws {}
    func resetBackfill() async throws {}
}

/// Minimal stub `URLProtocol` for `JournalAPI.messages(...)`, mirroring
/// `StubURLProtocol` in JournalTests (a separate test target, so not
/// importable here).
private final class PaginateStubURLProtocol: URLProtocol {
    nonisolated(unsafe) static var responses: [String: (Int, String)] = [:]
    nonisolated(unsafe) static var lastRequest: URLRequest?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lastRequest = request
        let path = request.url!.path
        let (status, body) = Self.responses[path] ?? (404, #"{"error":"not_found"}"#)
        let response = HTTPURLResponse(url: request.url!, statusCode: status,
                                       httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
