import XCTest
import MatronJournal
import MatronModels
@testable import MatronVoice

final class JournalVoiceSenderTests: XCTestCase {
    final class Log: @unchecked Sendable {
        var uploads: [(Data, String)] = []
        var transcripts: [(String, Int)] = []
        var ops: [ClientOp] = []
        var comments: [(itemID: String, body: String, attachments: [TrackerAttachment], action: String?)] = []
        var queues = true
    }

    func makeSender(_ log: Log, transcript: Result<String?, Error> = .success("Merge it.")) -> JournalVoiceSender {
        JournalVoiceSender(
            uploadMedia: { data, type in log.uploads.append((data, type)); return "m-1" },
            mediaTranscript: { ref, wait in log.transcripts.append((ref, wait)); return try transcript.get() },
            sendOp: { log.ops.append($0) },
            enqueueComment: { log.comments.append(($0, $1, $2, $3)); return log.queues })
    }

    func testUploadIsAnAudioBlob() async throws {
        let log = Log()
        let ref = try await makeSender(log).upload(Data("aac".utf8))
        XCTAssertEqual(ref, "m-1")
        XCTAssertEqual(log.uploads.first?.1, "audio/mp4")
    }

    func testTranscriptPassesTheWaitAndSwallowsErrors() async {
        let log = Log()
        let words = await makeSender(log).transcript(blobRef: "m-1", waitSeconds: 8)
        XCTAssertEqual(words, "Merge it.")
        XCTAssertEqual(log.transcripts.first?.1, 8)
        struct Boom: Error {}
        let none = await makeSender(log, transcript: .failure(Boom())).transcript(blobRef: "m-1", waitSeconds: 8)
        XCTAssertNil(none)
    }

    /// A note for the queue is handed over with its file, the upload
    /// already made of it and where it is going; a sender with no queue
    /// stores nothing, so the caller sends it itself.
    func testQueueingANoteHandsOverItsFileUploadAndTarget() async {
        final class Queued: @unchecked Sendable {
            var notes: [(URL, String?, VoiceModeEngine.SendTarget)] = []
        }
        let queued = Queued()
        let sender = JournalVoiceSender(
            uploadMedia: { _, _ in "m-1" }, mediaTranscript: { _, _ in nil }, sendOp: { _ in },
            enqueueComment: { _, _, _, _ in true },
            queueNote: { file, blobRef, target in queued.notes.append((file, blobRef, target)); return true })
        let file = URL(fileURLWithPath: "/tmp/voice-note-test.m4a")
        let stored = await sender.queueVoiceNote(fileURL: file, blobRef: "m-1", to: .item("it_1"))
        XCTAssertTrue(stored)
        XCTAssertEqual(queued.notes.first?.0, file)
        XCTAssertEqual(queued.notes.first?.1, "m-1")
        XCTAssertEqual(queued.notes.first?.2, .item("it_1"))

        let log = Log()
        let none = await makeSender(log).queueVoiceNote(fileURL: file, blobRef: nil, to: .conversation("c1"))
        XCTAssertFalse(none)
        XCTAssertTrue(log.ops.isEmpty)
    }

    /// The same frame `ComposerViewModel.sendVoiceNote` produces.
    func testAVoiceNoteToAConversationIsAFileSend() async throws {
        let log = Log()
        try await makeSender(log).sendVoiceNote(blobRef: "m-1", size: 9, to: .conversation("c1"))
        guard case .sendMedia(let convoID, let type, let blobRef, let name, let contentType, let size, let caption, let batch, _, _)? = log.ops.first else {
            return XCTFail("expected a media send")
        }
        XCTAssertEqual(convoID, "c1"); XCTAssertEqual(type, "file"); XCTAssertEqual(blobRef, "m-1")
        XCTAssertEqual(name, "voice-note.m4a"); XCTAssertEqual(contentType, "audio/mp4"); XCTAssertEqual(size, 9)
        XCTAssertNil(caption); XCTAssertNil(batch)
    }

    /// The same comment `ItemDetailViewModel.sendVoiceNote` queues.
    func testAVoiceNoteToAnItemIsAnAttachmentOnlyComment() async throws {
        let log = Log()
        try await makeSender(log).sendVoiceNote(blobRef: "m-1", size: 9, to: .item("it_1"))
        XCTAssertEqual(log.comments.first?.itemID, "it_1")
        XCTAssertEqual(log.comments.first?.body, "")
        XCTAssertEqual(log.comments.first?.attachments,
                       [TrackerAttachment(blobRef: "m-1", mime: "audio/mp4", name: "voice-note.m4a", size: 9)])
        XCTAssertNil(log.comments.first?.action)
    }

    /// A note the outbox didn't take is not sent: the caller keeps the
    /// recording for Retry rather than deleting it.
    func testAVoiceNoteToAnItemThatIsNotQueuedThrows() async {
        let log = Log()
        log.queues = false
        do {
            try await makeSender(log).sendVoiceNote(blobRef: "m-1", size: 9, to: .item("it_1"))
            XCTFail("expected notQueued")
        } catch {
            XCTAssertEqual(error as? JournalVoiceSender.SendError, .notQueued)
        }
    }

    /// The same comment `ItemDetailViewModel.chooseAction` queues.
    func testAnItemActionIsTheLabelAsBodyAndAction() async {
        let log = Log()
        await makeSender(log).sendItemAction(itemID: "it_1", label: "Go")
        XCTAssertEqual(log.comments.first?.body, "Go")
        XCTAssertEqual(log.comments.first?.action, "Go")
        XCTAssertEqual(log.comments.first?.attachments, [])
    }

    func testAPromptReplyIsThePromptReplyOp() async throws {
        let log = Log()
        try await makeSender(log).sendPromptReply(convoID: "c3", seq: 30, choice: "pg", text: nil)
        try await makeSender(log).sendPromptReply(convoID: "c3", seq: 31, choice: nil, text: "Use MySQL.")
        XCTAssertEqual(log.ops, [.promptReply(convoID: "c3", targetSeq: 30, choice: "pg", text: nil),
                                 .promptReply(convoID: "c3", targetSeq: 31, choice: nil, text: "Use MySQL.")])
    }
}
