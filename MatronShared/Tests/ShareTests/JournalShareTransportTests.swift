import XCTest
import MatronJournal
@testable import MatronShare

final class JournalShareTransportTests: XCTestCase {
    private let server = URL(string: "https://journal.example")!

    private func mediaOp(_ blobRef: String) -> ClientOp {
        .sendMedia(convoID: "c1", type: "file", blobRef: blobRef, name: "a.zip",
                   contentType: "application/zip", size: 4, caption: nil, batch: nil, localID: "l-\(blobRef)")
    }

    private func transport(_ socket: ShareFakeSocket, session: URLSession = ShareStubURLProtocol.session(),
                           timeout: Duration = .seconds(5)) -> JournalShareTransport {
        JournalShareTransport(serverURL: server, token: "tok", urlSession: session,
                              connector: ShareFakeConnector(socket: socket), confirmationTimeout: timeout)
    }

    /// No answer from the server is "no connection", which the sheet words
    /// as needing one; an answer that says no keeps its own words.
    func test_errorsWithNoAnswerFromTheServer_areNoConnection() {
        XCTAssertEqual(JournalShareTransport.mapped(JournalAPIError.transport("The Internet connection appears to be offline.")),
                       .noConnection)
        XCTAssertEqual(JournalShareTransport.mapped(URLError(.notConnectedToInternet)), .noConnection)
        XCTAssertEqual(JournalShareTransport.mapped(JournalConnectionError.handshakeTimeout), .noConnection)
        XCTAssertEqual(JournalShareTransport.mapped(JournalConnectionError.socketClosed), .noConnection)
        XCTAssertEqual(JournalShareTransport.mapped(JournalAPIError.unauthenticated), .signedOut)
        XCTAssertEqual(JournalShareTransport.mapped(JournalAPIError.http(status: 500, message: "boom")),
                       .failed(JournalAPIError.http(status: 500, message: "boom").localizedDescription))
        XCTAssertEqual(JournalShareTransport.mapped(ShareSendError.unconfirmed), .unconfirmed)
    }

    /// Once something has been written, a lost connection no longer means
    /// "nothing was sent": the sheet says it could not confirm instead.
    func test_aLostConnectionAfterWriting_isUnconfirmed_notNothingSent() {
        XCTAssertEqual(JournalShareTransport.afterWriting(.noConnection), .unconfirmed)
        XCTAssertEqual(JournalShareTransport.afterWriting(.signedOut), .signedOut)
        XCTAssertEqual(JournalShareTransport.afterWriting(.rejected("no")), .rejected("no"))
    }

    func test_deliver_opensALiveOnlySocket_andReturnsOnceEverySendIsEchoed() async throws {
        let socket = ShareFakeSocket()
        socket.onSend = { socket, op in socket.echo(op) }

        try await transport(socket).deliver([mediaOp("b1"), mediaOp("b2")])

        let sent = socket.sent
        XCTAssertEqual(sent.first?["op"] as? String, "hello")
        XCTAssertTrue(sent.first?["cursor"] is NSNull, "a share asks for no replay")
        XCTAssertEqual(sent.dropFirst().map { $0["blob_ref"] as? String }, ["b1", "b2"])
        XCTAssertTrue(ShareStubURLProtocol.requests.isEmpty, "the echoes were enough")
    }

    func test_deliver_ignoresOtherConversationsTraffic() async throws {
        let socket = ShareFakeSocket()
        socket.onSend = { socket, op in
            socket.serve(["kind": "journal", "seq": 11, "convo_id": "other", "ts": 1, "sender": "user:someone",
                          "type": "file", "payload": ["blob_ref": "b1"]])
            socket.serve(["kind": "journal", "seq": 12, "convo_id": "c1", "ts": 1, "sender": "agent:box",
                          "type": "text", "payload": ["body": "working"]])
            socket.echo(op, seq: 13)
        }
        try await transport(socket).deliver([mediaOp("b1")])
    }

    func test_deliver_serverRejection_isReported() async {
        let socket = ShareFakeSocket()
        socket.onSend = { socket, _ in
            socket.serve(["kind": "control", "op": "error", "code": "forbidden", "ref": "send",
                          "detail": "sub-chat is read-only"])
        }
        do {
            try await transport(socket).deliver([mediaOp("b1")])
            XCTFail("expected a throw")
        } catch {
            XCTAssertEqual(error as? ShareSendError, .rejected("sub-chat is read-only"))
        }
    }

    /// A repeat of a send that already landed is not echoed. The
    /// conversation's own tail is what says it arrived.
    func test_deliver_withNoEcho_isConfirmedFromTheConversation() async throws {
        let socket = ShareFakeSocket()
        let session = ShareStubURLProtocol.session(json: ["events": [
            ["seq": 11, "convo_id": "c1", "ts": 1, "sender": "user:someone", "type": "file",
             "payload": ["blob_ref": "b1", "name": "a.zip"]],
        ]])

        try await transport(socket, session: session, timeout: .milliseconds(50)).deliver([mediaOp("b1")])

        XCTAssertEqual(ShareStubURLProtocol.requests.first?.url?.path, "/convo/c1/messages")
    }

    func test_deliver_withNoEchoAndNoTrace_isUnconfirmed() async {
        let socket = ShareFakeSocket()
        let session = ShareStubURLProtocol.session(json: ["events": []])
        do {
            try await transport(socket, session: session, timeout: .milliseconds(50)).deliver([mediaOp("b1")])
            XCTFail("expected a throw")
        } catch {
            XCTAssertEqual(error as? ShareSendError, .unconfirmed)
        }
    }

    /// The same words already in the conversation are not this send
    /// arriving: only what landed after the socket opened counts.
    func test_deliver_withNoEcho_isNotConfirmedByAnOlderIdenticalMessage() async {
        let socket = ShareFakeSocket()
        let session = ShareStubURLProtocol.session(json: ["events": [
            ["seq": 9, "convo_id": "c1", "ts": 1, "sender": "user:someone", "type": "text",
             "payload": ["body": "https://example.com"]],
        ]])
        do {
            try await transport(socket, session: session, timeout: .milliseconds(50))
                .deliver([.send(convoID: "c1", body: "https://example.com", localID: "l1")])
            XCTFail("expected a throw")
        } catch {
            XCTAssertEqual(error as? ShareSendError, .unconfirmed)
        }
    }

    func test_deliver_textSend_isMatchedByItsBody() async throws {
        let socket = ShareFakeSocket()
        socket.onSend = { socket, op in socket.echo(op) }
        try await transport(socket).deliver([.send(convoID: "c1", body: "https://example.com", localID: "l1")])
        XCTAssertEqual(socket.sent.last?["type"] as? String, "text")
    }

    func test_upload_streamsTheFile_andReturnsTheMediaID() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).zip")
        try Data([1, 2, 3, 4]).write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let session = ShareStubURLProtocol.session(json: ["media_id": "m1"])
        let file = SharedFile(url: url, filename: "a.zip", mimeType: "application/zip", sizeBytes: 4)

        let ref = try await transport(ShareFakeSocket(), session: session).upload(file) { _ in }

        XCTAssertEqual(ref, "m1")
        let request = try XCTUnwrap(ShareStubURLProtocol.requests.first)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.path, "/media")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/zip")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer tok")
    }

    func test_upload_refusedAsTooLarge_namesTheFile() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).zip")
        try Data([1]).write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let session = ShareStubURLProtocol.session(status: 413, json: ["error": "too_large"])
        let file = SharedFile(url: url, filename: "big.zip", mimeType: "application/zip", sizeBytes: 1)
        do {
            _ = try await transport(ShareFakeSocket(), session: session).upload(file) { _ in }
            XCTFail("expected a throw")
        } catch {
            XCTAssertEqual(error as? ShareSendError, .tooLarge(name: "big.zip"))
        }
    }

    func test_upload_withARevokedToken_saysSignedOut() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).zip")
        try Data([1]).write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let session = ShareStubURLProtocol.session(status: 401, json: ["error": "unauthenticated"])
        let file = SharedFile(url: url, filename: "a.zip", mimeType: "application/zip", sizeBytes: 1)
        do {
            _ = try await transport(ShareFakeSocket(), session: session).upload(file) { _ in }
            XCTFail("expected a throw")
        } catch {
            XCTAssertEqual(error as? ShareSendError, .signedOut)
        }
    }

    // MARK: Starting a conversation

    private func startTransport(_ socket: ShareFakeSocket, startTimeout: Duration = .seconds(5)) -> JournalShareTransport {
        startTransport(ShareFakeConnector(socket: socket), startTimeout: startTimeout)
    }

    private func startTransport(_ connector: any WebSocketConnecting, startTimeout: Duration = .seconds(5),
                                wakeDeadline: Duration = .seconds(5)) -> JournalShareTransport {
        JournalShareTransport(serverURL: server, token: "tok", urlSession: ShareStubURLProtocol.session(),
                              connector: connector, startTimeout: startTimeout,
                              wakeRetryDelay: .milliseconds(10), wakeDeadline: wakeDeadline)
    }

    private static func answer(_ op: [String: Any], result: [String: Any]) -> [String: Any] {
        ["kind": "rpc", "response": ["request_id": op["request_id"] ?? "", "agent_device_id": 7,
                                     "ok": true, "result": result]]
    }

    private static func refuse(_ op: [String: Any], code: String) -> [String: Any] {
        ["kind": "control", "op": "error", "code": code, "ref": "agent_request",
         "request_id": op["request_id"] ?? ""]
    }

    func test_start_asksTheBoxWithItsOwnDefaults_andReturnsTheConversation() async throws {
        let socket = ShareFakeSocket()
        socket.onSend = { socket, op in socket.serve(Self.answer(op, result: ["convo_id": "fresh"])) }

        let convoID = try await startTransport(socket).startConversation(onBox: 7) { XCTFail("not asleep") }

        XCTAssertEqual(convoID, "fresh")
        let ask = try XCTUnwrap(socket.sent.last)
        XCTAssertEqual(ask["op"] as? String, "agent_request")
        XCTAssertEqual(ask["method"] as? String, "start")
        XCTAssertEqual((ask["agent_device_id"] as? NSNumber)?.int64Value, 7)
        XCTAssertEqual((ask["params"] as? [String: Any])?.isEmpty, true)
    }

    func test_start_aSleepingBox_isAskedAgainUntilItAnswers() async throws {
        let asks = Counter()
        let connector = ShareFreshSocketConnector { socket, op in
            socket.serve(asks.next() < 3 ? Self.refuse(op, code: "agent_unreachable")
                                         : Self.answer(op, result: ["convo_id": "fresh"]))
        }
        let wakes = Counter()

        let convoID = try await startTransport(connector).startConversation(onBox: 7) { _ = wakes.next() }

        XCTAssertEqual(convoID, "fresh")
        XCTAssertEqual(wakes.value, 2)
    }

    func test_start_aBoxThatNeverWakes_givesUp() async {
        let connector = ShareFreshSocketConnector { socket, op in
            socket.serve(Self.refuse(op, code: "agent_unreachable"))
        }
        do {
            _ = try await startTransport(connector, wakeDeadline: .milliseconds(60)).startConversation(onBox: 7) {}
            XCTFail("expected a throw")
        } catch {
            XCTAssertEqual(error as? ShareSendError, .failed("The box didn't wake. Try again in a moment."))
        }
    }

    func test_start_noAnswer_isNotAskedAgain() async {
        let socket = ShareFakeSocket()
        do {
            _ = try await startTransport(socket, startTimeout: .milliseconds(50)).startConversation(onBox: 7) {}
            XCTFail("expected a throw")
        } catch {
            XCTAssertEqual(error as? ShareSendError, .startUnanswered)
        }
        XCTAssertEqual(socket.sent.filter { $0["op"] as? String == "agent_request" }.count, 1)
    }

    func test_start_aRefusalFromTheBox_isReported() async {
        let socket = ShareFakeSocket()
        socket.onSend = { socket, op in
            socket.serve(["kind": "rpc", "response": [
                "request_id": op["request_id"] ?? "", "agent_device_id": 7, "ok": false,
                "error": ["code": "spawn_failed", "detail": "no room"]]])
        }
        do {
            _ = try await startTransport(socket).startConversation(onBox: 7) {}
            XCTFail("expected a throw")
        } catch {
            XCTAssertEqual(error as? ShareSendError, .failed("Couldn't start a conversation: no room."))
        }
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
    func next() -> Int { lock.lock(); defer { lock.unlock() }; count += 1; return count }
}
