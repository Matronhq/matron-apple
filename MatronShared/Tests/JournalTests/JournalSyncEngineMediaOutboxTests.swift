import XCTest
import Foundation
import MatronModels
@testable import MatronJournal

/// The media queue: an attachment sent with no connection is kept (file and
/// row), uploaded and sent when a connection is there, with the same
/// `local_id` on every attempt, in the order it was queued among text, and
/// removed only by its own journal frame. A refusal fails the row for the
/// user's retry; a connection that didn't carry it leaves it queued.
final class JournalSyncEngineMediaOutboxTests: XCTestCase {
    /// Scripted uploads: each call takes the next result, or uploads as
    /// `blob-<n>` when the script has run out. Like a real one, it fails at
    /// once in a cancelled task.
    private final class Uploader: @unchecked Sendable {
        private let lock = NSLock()
        private var script: [Result<String, Error>]
        private var _calls: [URL] = []
        private var _unreachable: Set<String> = []
        var calls: [URL] { lock.withLock { _calls } }
        /// Files (by name) whose upload never gets through.
        var unreachable: Set<String> {
            get { lock.withLock { _unreachable } }
            set { lock.withLock { _unreachable = newValue } }
        }

        init(_ script: [Result<String, Error>] = []) { self.script = script }

        func upload(_ file: URL, _ contentType: String) async throws -> String {
            try Task.checkCancellation()
            let result: Result<String, Error> = lock.withLock {
                _calls.append(file)
                if _unreachable.contains(file.lastPathComponent) { return .failure(URLError(.networkConnectionLost)) }
                return script.isEmpty ? .success("blob-\(_calls.count)") : script.removeFirst()
            }
            return try result.get()
        }
    }

    private func helloOK(_ head: Int64) -> String {
        #"{"kind":"control","op":"hello_ok","seq":\#(head)}"#
    }

    private func ownFileLine(_ seq: Int64, blobRef: String) -> String {
        #"{"kind":"journal","seq":\#(seq),"convo_id":"c1","ts":\#(seq * 1000),"sender":"user:alice","type":"file","payload":{"blob_ref":"\#(blobRef)","name":"voice-note.m4a","content_type":"audio/mp4"}}"#
    }

    private func otherTextLine(_ seq: Int64, body: String) -> String {
        #"{"kind":"journal","seq":\#(seq),"convo_id":"c1","ts":\#(seq * 1000),"sender":"agent:a","type":"text","payload":{"body":"\#(body)"}}"#
    }

    private func errorLine(_ detail: String = "nope") -> String {
        #"{"kind":"control","op":"error","code":"bad_request","ref":"send","detail":"\#(detail)"}"#
    }

    private func makeEngine(store: JournalStore, connector: any WebSocketConnecting,
                            uploader: Uploader,
                            confirmationTimeout: Duration = .seconds(60)) -> JournalSyncEngine {
        JournalSyncEngine(api: JournalAPI(serverURL: URL(string: "https://example.com")!),
                          store: store, connector: connector,
                          token: "t", ownSender: "user:alice", search: nil,
                          backoffBaseSeconds: 0.01,
                          sendConfirmationTimeout: confirmationTimeout,
                          mediaUploader: { try await uploader.upload($0, $1) },
                          mediaUploadRetryBase: .milliseconds(20))
    }

    private func seededStore() throws -> JournalStore {
        let store = try JournalStore(databaseURL: nil, ownSender: "user:alice")
        try store.applyColdSnapshot([
            ConvoSummaryDTO(id: "c1", title: "", sessionState: "running", lastSeq: 0, snippet: "", createdAt: 0),
            ConvoSummaryDTO(id: "c2", title: "", sessionState: "running", lastSeq: 0, snippet: "", createdAt: 0),
        ], headSeq: 0)
        return store
    }

    /// A recording on disk, as the recorder leaves one.
    private func recording(_ bytes: String = "audio") throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("media-outbox-tests-\(UUID().uuidString).m4a")
        try Data(bytes.utf8).write(to: url)
        return url
    }

    private func voiceNote(_ url: URL) -> QueuedMediaAttachment {
        QueuedMediaAttachment(fileURL: url, type: "file", name: "voice-note.m4a", contentType: "audio/mp4")
    }

    private func sentSendOps(_ socket: FakeWebSocketConnection) -> [[String: Any]] {
        socket.sent.compactMap {
            (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any]
        }.filter { $0["op"] as? String == "send" }
    }

    private func waitFor(_ condition: @autoclosure () -> Bool) async {
        for _ in 0..<300 where !condition() {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    func testSendMediaOfflineKeepsTheFileAndQueuesWithoutThrowing() async throws {
        let store = try seededStore()
        let uploader = Uploader()
        let engine = makeEngine(store: store, connector: FakeConnector([]), uploader: uploader)
        let source = try recording()
        // The engine never started: no connection at all.
        let ids = try await engine.sendMedia(convoID: "c1", attachments: [voiceNote(source)], caption: "listen")
        let rows = try store.mediaOutboxPending()
        XCTAssertEqual(rows.map(\.localID), ids)
        XCTAssertEqual(rows.first?.caption, "listen")
        XCTAssertEqual(rows.first?.size, 5)
        XCTAssertEqual(rows.first?.attempts, 0)
        XCTAssertNil(rows.first?.blobRef)
        XCTAssertTrue(rows.first?.isVoiceNote == true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path), "the file moved into the queue")
        XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(rows.first).fileURL.path))
        XCTAssertTrue(uploader.calls.isEmpty)
        let pending = await engine.hasPendingOutbox
        XCTAssertTrue(pending)
    }

    func testConnectUploadsThenSendsWithTheRowsLocalID() async throws {
        let store = try seededStore()
        let uploader = Uploader()
        let socket = FakeWebSocketConnection()
        socket.serve(helloOK(0))
        let engine = makeEngine(store: store, connector: FakeConnector([socket]), uploader: uploader)
        let ids = try await engine.sendMedia(convoID: "c1", attachments: [voiceNote(try recording())],
                                             caption: nil)
        await engine.beginSync()
        try await engine.waitUntilReady()
        await waitFor(!self.sentSendOps(socket).isEmpty)
        let sends = sentSendOps(socket)
        XCTAssertEqual(sends.count, 1)
        XCTAssertEqual(sends.first?["local_id"] as? String, ids.first)
        XCTAssertEqual(sends.first?["type"] as? String, "file")
        XCTAssertEqual(sends.first?["blob_ref"] as? String, "blob-1")
        let payload = sends.first?["payload"] as? [String: Any]
        XCTAssertEqual(payload?["content_type"] as? String, "audio/mp4")
        XCTAssertNil(payload?["batch_id"], "a lone attachment carries no batch tag")
        // The row stays until the journal frame confirms it.
        let row = try XCTUnwrap(try store.mediaOutboxPending().first)
        XCTAssertEqual(row.blobRef, "blob-1")
        XCTAssertEqual(row.attempts, 1)
        await engine.endSync()
    }

    /// A note that was uploaded before it was queued (voice mode uploads
    /// one to get its words) is sent with that upload, on a connection
    /// that is already up, without being uploaded again.
    func testAnAttachmentQueuedAlreadyUploadedIsSentWithoutAnotherUpload() async throws {
        let store = try seededStore()
        let uploader = Uploader()
        let socket = FakeWebSocketConnection()
        socket.serve(helloOK(0))
        let engine = makeEngine(store: store, connector: FakeConnector([socket]), uploader: uploader)
        await engine.beginSync()
        try await engine.waitUntilReady()
        let note = QueuedMediaAttachment(fileURL: try recording(), type: "file", name: "voice-note.m4a",
                                         contentType: "audio/mp4", blobRef: "already-up")
        let ids = try await engine.sendMedia(convoID: "c1", attachments: [note], caption: nil)
        await waitFor(!self.sentSendOps(socket).isEmpty)
        let sends = sentSendOps(socket)
        XCTAssertEqual(sends.count, 1)
        XCTAssertEqual(sends.first?["local_id"] as? String, ids.first)
        XCTAssertEqual(sends.first?["blob_ref"] as? String, "already-up")
        XCTAssertTrue(uploader.calls.isEmpty)
        let row = try XCTUnwrap(try store.mediaOutboxPending().first)
        XCTAssertEqual(row.blobRef, "already-up")
        XCTAssertTrue(FileManager.default.fileExists(atPath: row.fileURL.path), "kept until its own frame confirms it")
        await engine.endSync()
    }

    func testOwnFrameConfirmsAndRemovesRowAndFile() async throws {
        let store = try seededStore()
        let socket = FakeWebSocketConnection()
        socket.serve(helloOK(0))
        let engine = makeEngine(store: store, connector: FakeConnector([socket]), uploader: Uploader())
        try await engine.sendMedia(convoID: "c1", attachments: [voiceNote(try recording())], caption: nil)
        let file = try XCTUnwrap(try store.mediaOutboxPending().first).fileURL
        await engine.beginSync()
        try await engine.waitUntilReady()
        await waitFor(!self.sentSendOps(socket).isEmpty)
        socket.serve(ownFileLine(1, blobRef: "blob-1"))
        await waitFor((try? store.mediaOutboxPending().isEmpty) == true)
        XCTAssertTrue(try store.mediaOutboxPending().isEmpty)
        await waitFor(!FileManager.default.fileExists(atPath: file.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        let pending = await engine.hasPendingOutbox
        XCTAssertFalse(pending)
        await engine.endSync()
    }

    func testReconnectResendsSameLocalIDWithoutUploadingAgain() async throws {
        let store = try seededStore()
        let uploader = Uploader()
        let first = FakeWebSocketConnection()
        first.serve(helloOK(0))
        let second = FakeWebSocketConnection()
        second.serve(helloOK(0))
        let engine = makeEngine(store: store, connector: FakeConnector([first, second]), uploader: uploader)
        let ids = try await engine.sendMedia(convoID: "c1", attachments: [voiceNote(try recording())],
                                             caption: nil)
        await engine.beginSync()
        try await engine.waitUntilReady()
        await waitFor(!self.sentSendOps(first).isEmpty)
        // No confirmation arrives; the socket dies.
        first.closeFromServer()
        await waitFor(!self.sentSendOps(second).isEmpty)
        XCTAssertEqual(sentSendOps(second).first?["local_id"] as? String, ids.first)
        XCTAssertEqual(sentSendOps(second).first?["blob_ref"] as? String, "blob-1")
        XCTAssertEqual(uploader.calls.count, 1, "the upload it already has is sent again, not made again")
        await engine.endSync()
    }

    func testUploadThatDidNotGetThroughStaysQueuedAndIsTriedAgain() async throws {
        let store = try seededStore()
        let uploader = Uploader([.failure(JournalAPIError.transport("The network connection was lost.")),
                                 .failure(JournalAPIError.http(status: 502, message: "")),
                                 .success("blob-ok")])
        let socket = FakeWebSocketConnection()
        socket.serve(helloOK(0))
        let engine = makeEngine(store: store, connector: FakeConnector([socket]), uploader: uploader)
        try await engine.sendMedia(convoID: "c1", attachments: [voiceNote(try recording())], caption: nil)
        await engine.beginSync()
        try await engine.waitUntilReady()
        await waitFor(!self.sentSendOps(socket).isEmpty)
        XCTAssertEqual(uploader.calls.count, 3)
        XCTAssertEqual(sentSendOps(socket).first?["blob_ref"] as? String, "blob-ok")
        XCTAssertEqual(try store.mediaOutboxPending().first?.state, .queued)
        await engine.endSync()
    }

    func testRefusedUploadFailsTheRowAndRetrySendsIt() async throws {
        let store = try seededStore()
        let uploader = Uploader([.failure(JournalAPIError.http(status: 413, message: "too_large"))])
        let socket = FakeWebSocketConnection()
        socket.serve(helloOK(0))
        let engine = makeEngine(store: store, connector: FakeConnector([socket]), uploader: uploader)
        let ids = try await engine.sendMedia(convoID: "c1", attachments: [voiceNote(try recording())],
                                             caption: nil)
        await engine.beginSync()
        try await engine.waitUntilReady()
        await waitFor((try? store.mediaOutboxRow(localID: ids[0])?.state) == .failed)
        let failed = try XCTUnwrap(try store.mediaOutboxRow(localID: ids[0]))
        XCTAssertEqual(failed.state, .failed)
        XCTAssertNotNil(failed.lastError)
        XCTAssertTrue(FileManager.default.fileExists(atPath: failed.fileURL.path), "kept for Retry")
        XCTAssertTrue(sentSendOps(socket).isEmpty)
        // A failed row is not picked up again by itself.
        try? await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(uploader.calls.count, 1)
        await engine.retryOutboxItem(localID: ids[0])
        await waitFor(!self.sentSendOps(socket).isEmpty)
        XCTAssertEqual(sentSendOps(socket).first?["local_id"] as? String, ids[0])
        await engine.endSync()
    }

    func testServerRejectionOfTheSendFailsTheMediaRow() async throws {
        let store = try seededStore()
        let socket = FakeWebSocketConnection()
        socket.serve(helloOK(0))
        let engine = makeEngine(store: store, connector: FakeConnector([socket]), uploader: Uploader())
        await engine.beginSync()
        try await engine.waitUntilReady()
        let ids = try await engine.sendMedia(convoID: "c1", attachments: [voiceNote(try recording())],
                                             caption: nil)
        try await engine.sendMessage(convoID: "c1", body: "after the note", localID: "T1")
        await waitFor(self.sentSendOps(socket).count >= 2)
        socket.serve(errorLine("files are not passed on from this conversation"))
        await waitFor((try? store.mediaOutboxRow(localID: ids[0])?.state) == .failed)
        XCTAssertEqual(try store.mediaOutboxRow(localID: ids[0])?.lastError,
                       "files are not passed on from this conversation")
        // The text queued after it is not the one that was refused.
        socket.serve(otherTextLine(1, body: "x")) // processing barrier
        await waitFor((try? store.events(convoID: "c1").count) == 1)
        XCTAssertEqual(try store.outboxRows(convoID: "c1").map(\.state), [.queued])
        await engine.endSync()
    }

    func testTextQueuedAfterAVoiceNoteWaitsForItInThatConversationOnly() async throws {
        let store = try seededStore()
        // The first upload fails once, so the note is still waiting when
        // the text rows are first eligible.
        let uploader = Uploader([.failure(JournalAPIError.transport("offline")), .success("blob-ok")])
        let socket = FakeWebSocketConnection()
        socket.serve(helloOK(0))
        let engine = makeEngine(store: store, connector: FakeConnector([socket]), uploader: uploader)
        let ids = try await engine.sendMedia(convoID: "c1", attachments: [voiceNote(try recording())],
                                             caption: nil, now: Date(timeIntervalSince1970: 10))
        try store.outboxInsert(localID: "after", convoID: "c1", body: "second",
                               now: Date(timeIntervalSince1970: 20))
        try store.outboxInsert(localID: "elsewhere", convoID: "c2", body: "other chat",
                               now: Date(timeIntervalSince1970: 30))
        await engine.beginSync()
        try await engine.waitUntilReady()
        await waitFor(self.sentSendOps(socket).count >= 3)
        let order = sentSendOps(socket).compactMap { $0["local_id"] as? String }
        XCTAssertEqual(order, ["elsewhere", ids[0], "after"],
                       "the other conversation isn't held; this one keeps its order")
        await engine.endSync()
    }

    /// One upload that never gets through (a file the network keeps cutting
    /// off) must not hold back the attachments of every other conversation.
    func testAnUploadThatKeepsFailingHoldsBackOnlyItsOwnConversation() async throws {
        let store = try seededStore()
        let uploader = Uploader()
        let socket = FakeWebSocketConnection()
        socket.serve(helloOK(0))
        let engine = makeEngine(store: store, connector: FakeConnector([socket]), uploader: uploader)
        let start = Date()
        let stuck = try await engine.sendMedia(convoID: "c1", attachments: [voiceNote(try recording())], caption: nil, now: start)
        let behindIt = try await engine.sendMedia(convoID: "c1", attachments: [voiceNote(try recording())], caption: nil,
                                                  now: start.addingTimeInterval(1))
        let elsewhere = try await engine.sendMedia(convoID: "c2", attachments: [voiceNote(try recording())], caption: nil,
                                                   now: start.addingTimeInterval(2))
        uploader.unreachable = [try XCTUnwrap(try store.mediaOutboxRow(localID: stuck[0])).fileURL.lastPathComponent]

        await engine.beginSync()
        await waitFor(!self.sentSendOps(socket).isEmpty)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(sentSendOps(socket).map { $0["local_id"] as? String }, elsewhere)
        XCTAssertEqual(try store.mediaOutboxRow(localID: stuck[0])?.state, .queued, "still waiting")

        uploader.unreachable = []
        await waitFor(self.sentSendOps(socket).count >= 3)
        XCTAssertEqual(sentSendOps(socket).map { $0["local_id"] as? String }, elsewhere + stuck + behindIt)
        await engine.endSync()
    }

    /// With half the queue unreadable nothing is sent, and nothing else asks
    /// for another flush: the engine has to come back to it by itself.
    func testAQueueThatCannotBeReadIsReadAgainAndSent() async throws {
        let store = try seededStore()
        let socket = FakeWebSocketConnection()
        socket.serve(helloOK(0))
        let engine = makeEngine(store: store, connector: FakeConnector([socket]), uploader: Uploader())
        try store.outboxInsert(localID: "T1", convoID: "c1", body: "typed offline")
        try await store.db.write { try $0.execute(sql: "ALTER TABLE media_outbox RENAME TO media_outbox_away") }

        await engine.beginSync()
        try await engine.waitUntilReady()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(sentSendOps(socket).isEmpty, "half a queue is not sent")

        try await store.db.write { try $0.execute(sql: "ALTER TABLE media_outbox_away RENAME TO media_outbox") }
        await waitFor(!self.sentSendOps(socket).isEmpty)
        XCTAssertEqual(sentSendOps(socket).map { $0["local_id"] as? String }, ["T1"])
        await engine.endSync()
    }

    func testTextQueuedBeforeAVoiceNoteGoesFirst() async throws {
        let store = try seededStore()
        let socket = FakeWebSocketConnection()
        socket.serve(helloOK(0))
        let engine = makeEngine(store: store, connector: FakeConnector([socket]), uploader: Uploader())
        try store.outboxInsert(localID: "before", convoID: "c1", body: "first",
                               now: Date(timeIntervalSince1970: 10))
        let ids = try await engine.sendMedia(convoID: "c1", attachments: [voiceNote(try recording())],
                                             caption: nil, now: Date(timeIntervalSince1970: 20))
        await engine.beginSync()
        try await engine.waitUntilReady()
        await waitFor(self.sentSendOps(socket).count >= 2)
        XCTAssertEqual(sentSendOps(socket).compactMap { $0["local_id"] as? String }, ["before", ids[0]])
        await engine.endSync()
    }

    func testSeveralAttachmentsGoAsOneBatchWithTheCaptionOnTheFirst() async throws {
        let store = try seededStore()
        let socket = FakeWebSocketConnection()
        socket.serve(helloOK(0))
        let engine = makeEngine(store: store, connector: FakeConnector([socket]), uploader: Uploader())
        let photo = QueuedMediaAttachment(fileURL: try recording("png"), type: "image", name: "x.png",
                                          contentType: "image/png")
        let ids = try await engine.sendMedia(convoID: "c1", attachments: [voiceNote(try recording()), photo],
                                             caption: "both")
        await engine.beginSync()
        try await engine.waitUntilReady()
        await waitFor(self.sentSendOps(socket).count >= 2)
        let sends = sentSendOps(socket)
        XCTAssertEqual(sends.compactMap { $0["local_id"] as? String }, ids)
        XCTAssertEqual(sends.map { $0["type"] as? String }, ["file", "image"])
        let payloads = sends.compactMap { $0["payload"] as? [String: Any] }
        XCTAssertEqual(payloads.first?["caption"] as? String, "both")
        XCTAssertNil(payloads.last?["caption"])
        XCTAssertNotNil(payloads.first?["batch_id"] as? String)
        XCTAssertEqual(payloads.first?["batch_id"] as? String, payloads.last?["batch_id"] as? String)
        XCTAssertEqual(payloads.map { ($0["batch_index"] as? NSNumber)?.intValue }, [1, 2])
        XCTAssertEqual(payloads.map { ($0["batch_total"] as? NSNumber)?.intValue }, [2, 2])
        await engine.endSync()
    }

    func testARefusedAttachmentFailsTheWholeMessageAndSendsNoneOfIt() async throws {
        let store = try seededStore()
        let uploader = Uploader([.failure(JournalAPIError.http(status: 413, message: "too_large"))])
        let socket = FakeWebSocketConnection()
        socket.serve(helloOK(0))
        let engine = makeEngine(store: store, connector: FakeConnector([socket]), uploader: uploader)
        let photo = QueuedMediaAttachment(fileURL: try recording("png"), type: "image", name: "x.png",
                                          contentType: "image/png")
        let ids = try await engine.sendMedia(convoID: "c1", attachments: [voiceNote(try recording()), photo],
                                             caption: "both")
        await engine.beginSync()
        try await engine.waitUntilReady()
        await waitFor((try? store.mediaOutboxRow(localID: ids[1])?.state) == .failed)
        XCTAssertEqual(try store.mediaOutboxRow(localID: ids[0])?.state, .failed)
        XCTAssertEqual(try store.mediaOutboxRow(localID: ids[1])?.state, .failed)
        try? await Task.sleep(for: .milliseconds(80))
        XCTAssertTrue(sentSendOps(socket).isEmpty, "the photo must not go without the note and its caption")
        // Retry on either bubble sends the whole message, in order.
        await engine.retryOutboxItem(localID: ids[1])
        await waitFor(self.sentSendOps(socket).count >= 2)
        XCTAssertEqual(sentSendOps(socket).compactMap { $0["local_id"] as? String }, ids)
        await engine.endSync()
    }

    func testAttachmentsSentTogetherWaitUntilAllHaveUploaded() async throws {
        let store = try seededStore()
        let uploader = Uploader()
        let socket = FakeWebSocketConnection()
        socket.serve(helloOK(0))
        let engine = makeEngine(store: store, connector: FakeConnector([socket]), uploader: uploader)
        let photo = QueuedMediaAttachment(fileURL: try recording("png"), type: "image", name: "x.png",
                                          contentType: "image/png")
        let ids = try await engine.sendMedia(convoID: "c1", attachments: [voiceNote(try recording()), photo],
                                             caption: nil)
        // The note uploads; the photo's upload doesn't get through yet.
        uploader.unreachable = [try XCTUnwrap(try store.mediaOutboxRow(localID: ids[1])).fileURL.lastPathComponent]
        await engine.beginSync()
        try await engine.waitUntilReady()
        await waitFor(uploader.calls.count >= 2)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(sentSendOps(socket).isEmpty, "the note waits for the photo")
        uploader.unreachable = []
        await waitFor(self.sentSendOps(socket).count >= 2)
        XCTAssertEqual(sentSendOps(socket).compactMap { $0["local_id"] as? String }, ids)
        await engine.endSync()
    }

    /// An attachment left over from an earlier, partly delivered send keeps
    /// that send's tag. Queued with a new note it is still one message with
    /// it: refused, they fail together.
    func testAnAttachmentWithAnOlderTagIsStillPartOfTheMessageItIsQueuedWith() async throws {
        let store = try seededStore()
        let uploader = Uploader([.failure(JournalAPIError.http(status: 413, message: "This file is too large"))])
        let socket = FakeWebSocketConnection()
        socket.serve(helloOK(0))
        let engine = makeEngine(store: store, connector: FakeConnector([socket]), uploader: uploader)
        let tag = AttachmentBatchTag(id: "earlier", index: 2, total: 2)
        let photo = QueuedMediaAttachment(fileURL: try recording("png"), type: "image", name: "x.png",
                                          contentType: "image/png", batch: tag)
        let ids = try await engine.sendMedia(convoID: "c1", attachments: [voiceNote(try recording()), photo], caption: "both")
        await engine.beginSync()
        await waitFor((try? store.mediaOutboxRow(localID: ids[1])?.state) == .failed)
        XCTAssertEqual(try store.mediaOutboxRow(localID: ids[0])?.state, .failed)
        XCTAssertEqual(try store.mediaOutboxRow(localID: ids[1])?.state, .failed)
        try? await Task.sleep(for: .milliseconds(80))
        XCTAssertTrue(sentSendOps(socket).isEmpty, "the photo must not go without the note and its caption")
        await engine.retryOutboxItem(localID: ids[1])
        await waitFor(self.sentSendOps(socket).count >= 2)
        XCTAssertEqual(sentSendOps(socket).compactMap { $0["local_id"] as? String }, ids)
        XCTAssertEqual(try store.mediaOutboxRow(localID: ids[1])?.batch, tag, "on the wire it keeps the tag it had")
        await engine.endSync()
    }

    /// Text and attachments go in the order they were queued, also within
    /// one millisecond and when the clock is set back in between.
    func testMessagesGoInTheOrderTheyWereQueuedWhateverTheClockSays() async throws {
        let store = try seededStore()
        let socket = FakeWebSocketConnection()
        socket.serve(helloOK(0))
        let engine = makeEngine(store: store, connector: FakeConnector([socket]), uploader: Uploader())
        let now = Date(timeIntervalSince1970: 100)
        try store.outboxInsert(localID: "first", convoID: "c1", body: "1", now: now)
        let second = try await engine.sendMedia(convoID: "c1", attachments: [voiceNote(try recording())], caption: nil, now: now)
        try store.outboxInsert(localID: "third", convoID: "c1", body: "3", now: now)
        let fourth = try await engine.sendMedia(convoID: "c1", attachments: [voiceNote(try recording())], caption: nil,
                                                now: now.addingTimeInterval(-60))
        try store.outboxInsert(localID: "fifth", convoID: "c1", body: "5", now: now.addingTimeInterval(-60))
        await engine.beginSync()
        await waitFor(self.sentSendOps(socket).count >= 5)
        XCTAssertEqual(sentSendOps(socket).compactMap { $0["local_id"] as? String },
                       ["first"] + second + ["third"] + fourth + ["fifth"])
        await engine.endSync()
    }

    func testDiscardingOneAttachmentDiscardsTheMessageItCameWith() async throws {
        let store = try seededStore()
        let engine = makeEngine(store: store, connector: FakeConnector([]), uploader: Uploader())
        let photo = QueuedMediaAttachment(fileURL: try recording("png"), type: "image", name: "x.png",
                                          contentType: "image/png")
        let ids = try await engine.sendMedia(convoID: "c1", attachments: [voiceNote(try recording()), photo],
                                             caption: nil)
        let files = try store.mediaOutboxPending().map(\.fileURL)
        await engine.discardOutboxItem(localID: ids[0])
        XCTAssertTrue(try store.mediaOutboxPending().isEmpty)
        await waitFor(!files.contains { FileManager.default.fileExists(atPath: $0.path) })
        XCTAssertFalse(files.contains { FileManager.default.fileExists(atPath: $0.path) })
    }

    func testRetryAfterARejectionSendsEveryPartOfTheMessageAgain() async throws {
        let store = try seededStore()
        let socket = FakeWebSocketConnection()
        socket.serve(helloOK(0))
        let engine = makeEngine(store: store, connector: FakeConnector([socket]), uploader: Uploader())
        let photo = QueuedMediaAttachment(fileURL: try recording("png"), type: "image", name: "x.png",
                                          contentType: "image/png")
        let ids = try await engine.sendMedia(convoID: "c1", attachments: [voiceNote(try recording()), photo],
                                             caption: nil)
        await engine.beginSync()
        try await engine.waitUntilReady()
        await waitFor(self.sentSendOps(socket).count >= 2)
        // Both parts are written; the server refuses the first.
        socket.serve(errorLine())
        await waitFor((try? store.mediaOutboxRow(localID: ids[1])?.state) == .failed)
        XCTAssertEqual(try store.mediaOutboxRow(localID: ids[0])?.state, .failed)
        // The second part was written on this connection too, and still has
        // to go again with the first.
        await engine.retryOutboxItem(localID: ids[0])
        await waitFor(self.sentSendOps(socket).count >= 4)
        XCTAssertEqual(sentSendOps(socket).compactMap { $0["local_id"] as? String }, ids + ids)
        await engine.endSync()
    }

    func testDiscardingANoteLetsTheTextBehindItGo() async throws {
        let store = try seededStore()
        // The note never uploads, so it holds the text back.
        let uploader = Uploader(Array(repeating: .failure(JournalAPIError.transport("offline")), count: 500))
        let socket = FakeWebSocketConnection()
        socket.serve(helloOK(0))
        let engine = makeEngine(store: store, connector: FakeConnector([socket]), uploader: uploader)
        let ids = try await engine.sendMedia(convoID: "c1", attachments: [voiceNote(try recording())],
                                             caption: nil, now: Date(timeIntervalSince1970: 10))
        try store.outboxInsert(localID: "after", convoID: "c1", body: "second",
                               now: Date(timeIntervalSince1970: 20))
        await engine.beginSync()
        try await engine.waitUntilReady()
        await waitFor(uploader.calls.count >= 2)
        XCTAssertTrue(sentSendOps(socket).isEmpty)
        await engine.discardOutboxItem(localID: ids[0])
        await waitFor(!self.sentSendOps(socket).isEmpty)
        XCTAssertEqual(sentSendOps(socket).compactMap { $0["local_id"] as? String }, ["after"])
        await engine.endSync()
    }

    func testAnAttachmentTheServerNeverConfirmsFailsInsteadOfSendingForever() async throws {
        let store = try seededStore()
        let socket = FakeWebSocketConnection()
        socket.serve(helloOK(0))
        let engine = makeEngine(store: store, connector: FakeConnector([socket]), uploader: Uploader(),
                                confirmationTimeout: .milliseconds(50))
        await engine.beginSync()
        try await engine.waitUntilReady()
        let ids = try await engine.sendMedia(convoID: "c1", attachments: [voiceNote(try recording())],
                                             caption: nil)
        await waitFor((try? store.mediaOutboxRow(localID: ids[0])?.state) == .failed)
        let row = try XCTUnwrap(try store.mediaOutboxRow(localID: ids[0]))
        XCTAssertEqual(row.state, .failed)
        XCTAssertEqual(row.lastError, "No delivery confirmation")
        XCTAssertEqual(sentSendOps(socket).count, 1)
        // Its frame turning up late still clears it.
        socket.serve(ownFileLine(1, blobRef: try XCTUnwrap(row.blobRef)))
        await waitFor(((try? store.mediaOutboxRow(localID: ids[0])) ?? nil) == nil)
        XCTAssertNil(try store.mediaOutboxRow(localID: ids[0]))
        await engine.endSync()
    }

    func testAnAttachmentQueuedInTheSameMillisecondAsATextGoesAfterIt() async throws {
        let store = try seededStore()
        let socket = FakeWebSocketConnection()
        let engine = makeEngine(store: store, connector: FakeConnector([socket]), uploader: Uploader())
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        try store.outboxInsert(localID: "T1", convoID: "c1", body: "first", now: now)
        let ids = try await engine.sendMedia(convoID: "c1", attachments: [voiceNote(try recording())],
                                             caption: nil, now: now)
        socket.serve(helloOK(0))
        await engine.beginSync()
        try await engine.waitUntilReady()
        await waitFor(self.sentSendOps(socket).count >= 2)
        let sends = sentSendOps(socket)
        XCTAssertEqual((sends.first?["payload"] as? [String: Any])?["body"] as? String, "first")
        XCTAssertEqual(sends.last?["local_id"] as? String, ids[0])
        await engine.endSync()
    }

    func testDiscardRemovesRowAndFile() async throws {
        let store = try seededStore()
        let engine = makeEngine(store: store, connector: FakeConnector([]), uploader: Uploader())
        let ids = try await engine.sendMedia(convoID: "c1", attachments: [voiceNote(try recording())],
                                             caption: nil)
        let file = try XCTUnwrap(try store.mediaOutboxRow(localID: ids[0])).fileURL
        await engine.discardOutboxItem(localID: ids[0])
        XCTAssertNil(try store.mediaOutboxRow(localID: ids[0]))
        await waitFor(!FileManager.default.fileExists(atPath: file.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testAFileThatCannotBeMovedThrowsAndQueuesNothing() async throws {
        let store = try seededStore()
        let engine = makeEngine(store: store, connector: FakeConnector([]), uploader: Uploader())
        let kept = try recording()
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("gone-\(UUID().uuidString).m4a")
        do {
            try await engine.sendMedia(convoID: "c1", attachments: [voiceNote(kept), voiceNote(missing)],
                                       caption: nil)
            XCTFail("expected a throw")
        } catch {}
        XCTAssertTrue(try store.mediaOutboxPending().isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: kept.path), "put back where the caller had it")
    }

    func testUploadErrorsThatAreRefusals() {
        XCTAssertTrue(JournalSyncEngine.isRefusedUpload(JournalAPIError.http(status: 413, message: "")))
        XCTAssertTrue(JournalSyncEngine.isRefusedUpload(JournalAPIError.forbidden))
        XCTAssertFalse(JournalSyncEngine.isRefusedUpload(JournalAPIError.transport("offline")))
        XCTAssertFalse(JournalSyncEngine.isRefusedUpload(JournalAPIError.http(status: 503, message: "")))
        XCTAssertFalse(JournalSyncEngine.isRefusedUpload(JournalAPIError.rateLimited))
        XCTAssertFalse(JournalSyncEngine.isRefusedUpload(JournalAPIError.unauthenticated))
        XCTAssertFalse(JournalSyncEngine.isRefusedUpload(URLError(.notConnectedToInternet)))
        XCTAssertFalse(JournalSyncEngine.isRefusedUpload(JournalAPIError.accountLocked), "that says nothing about the file")
    }

    func testSignOutWipeRemovesQueuedMediaAndItsFiles() async throws {
        let store = try seededStore()
        let engine = makeEngine(store: store, connector: FakeConnector([]), uploader: Uploader())
        try await engine.sendMedia(convoID: "c1", attachments: [voiceNote(try recording())], caption: nil)
        let file = try XCTUnwrap(try store.mediaOutboxPending().first).fileURL
        try store.wipeOutbox()
        XCTAssertTrue(try store.mediaOutboxPending().isEmpty)
        await waitFor(!FileManager.default.fileExists(atPath: file.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testMirrorWipeKeepsQueuedMedia() async throws {
        let store = try seededStore()
        let engine = makeEngine(store: store, connector: FakeConnector([]), uploader: Uploader())
        let ids = try await engine.sendMedia(convoID: "c1", attachments: [voiceNote(try recording())],
                                             caption: nil)
        try store.wipe()
        XCTAssertEqual(try store.mediaOutboxPending().map(\.localID), ids)
    }

    func testHistoryPageConfirmsAQueuedAttachmentTheLiveFrameMissed() throws {
        let store = try seededStore()
        try store.mediaOutboxInsert([MediaOutboxRecord(
            localID: "M1", convoID: "c1", createdAt: 1_000, file: "M1.m4a", type: "file",
            name: "voice-note.m4a", contentType: "audio/mp4", size: 5, blobRef: "b1", attempts: 1)])
        // An older event naming the same upload confirms nothing.
        try store.insertHistory([JournalEvent(
            seq: 4, convoID: "c1", ts: Date(timeIntervalSince1970: 0.5), sender: "user:alice",
            type: JournalEventType.file, payloadData: Data(#"{"blob_ref":"b1","name":"voice-note.m4a"}"#.utf8))])
        XCTAssertEqual(try store.mediaOutboxPending().map(\.localID), ["M1"])
        try store.insertHistory([JournalEvent(
            seq: 5, convoID: "c1", ts: Date(timeIntervalSince1970: 2), sender: "user:alice",
            type: JournalEventType.file, payloadData: Data(#"{"blob_ref":"b1","name":"voice-note.m4a"}"#.utf8))])
        XCTAssertTrue(try store.mediaOutboxPending().isEmpty)
    }

    func testARowNeverWrittenIsNotConfirmed() throws {
        let store = try seededStore()
        try store.mediaOutboxInsert([MediaOutboxRecord(
            localID: "M1", convoID: "c1", createdAt: 1_000, file: "M1.m4a", type: "file",
            name: "voice-note.m4a", contentType: "audio/mp4", size: 5, blobRef: "b1")])
        XCTAssertNil(try store.mediaOutboxConfirm(convoID: "c1", blobRef: "b1"))
        try store.mediaOutboxMarkAttempt(localID: "M1")
        XCTAssertNil(try store.mediaOutboxConfirm(convoID: "c2", blobRef: "b1"), "another conversation's upload")
        XCTAssertEqual(try store.mediaOutboxConfirm(convoID: "c1", blobRef: "b1"), "M1")
    }
}
