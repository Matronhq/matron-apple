import Foundation
import MatronJournal
import MatronModels

/// Voice mode's sends, on the paths the app already uses for the same
/// things by hand:
///
/// - upload: `POST /media`, as `JournalTimelineService.sendMedia` and
///   `ItemDetailViewModel.submitAttachments` do;
/// - a voice note to a conversation: the `file` media send
///   `ComposerViewModel.sendVoiceNote` ends in (`voice-note.m4a`,
///   `audio/mp4`);
/// - a voice note or an action on an item: the item outbox
///   (`ItemsSync.enqueueComment`), which is what
///   `ItemDetailViewModel.sendVoiceNote` and `chooseAction` use, so both
///   survive being offline;
/// - a prompt answer: the `prompt_reply` op.
///
/// A recorded note is first offered to the queues that keep a send on the
/// device until it is delivered (`queueVoiceNote`): the conversation's
/// attachment queue (`JournalSyncEngine.sendMedia`) or the item outbox
/// (`ItemsSync.queueReply`), so a note recorded with no connection is kept
/// across relaunches and goes out in order. A prompt answer is never
/// queued: it may be a permission, which is only ever sent as it is given.
public struct JournalVoiceSender: VoiceSending {
    public static let filename = "voice-note.m4a"
    public static let mimeType = "audio/mp4"

    let uploadMedia: @Sendable (Data, String) async throws -> String
    let mediaTranscript: @Sendable (String, Int) async throws -> String?
    let sendOp: @Sendable (ClientOp) async throws -> Void
    /// Queues a comment on the item outbox and drains it. `false` when the
    /// comment was not queued (signed out, or the outbox write failed).
    let enqueueComment: @Sendable (_ itemID: String, _ body: String, _ attachments: [TrackerAttachment], _ action: String?) async -> Bool
    /// Stores a note in the queue for where it is going; `false` when it
    /// was not stored.
    let queueNote: @Sendable (_ file: URL, _ blobRef: String?, _ target: VoiceModeEngine.SendTarget) async -> Bool

    /// A voice note to an item that never reached the outbox: the caller
    /// keeps the recording rather than treating it as sent.
    public enum SendError: LocalizedError, Equatable {
        case notQueued

        public var errorDescription: String? {
            switch self {
            case .notQueued: return "The note couldn't be saved to send."
            }
        }
    }

    init(uploadMedia: @escaping @Sendable (Data, String) async throws -> String,
         mediaTranscript: @escaping @Sendable (String, Int) async throws -> String?,
         sendOp: @escaping @Sendable (ClientOp) async throws -> Void,
         enqueueComment: @escaping @Sendable (String, String, [TrackerAttachment], String?) async -> Bool,
         queueNote: @escaping @Sendable (URL, String?, VoiceModeEngine.SendTarget) async -> Bool = { _, _, _ in false }) {
        self.uploadMedia = uploadMedia
        self.mediaTranscript = mediaTranscript
        self.sendOp = sendOp
        self.enqueueComment = enqueueComment
        self.queueNote = queueNote
    }

    public init(api: JournalAPI, engine: JournalSyncEngine, items: ItemsSync) {
        self.init(
            uploadMedia: { data, type in try await api.uploadMedia(data, contentType: type) },
            mediaTranscript: { ref, wait in try await api.mediaTranscript(blobRef: ref, waitSeconds: wait) },
            sendOp: { op in try await engine.sendOp(op) },
            enqueueComment: { itemID, body, attachments, action in
                guard action == nil else {
                    await items.enqueueComment(itemID: itemID, localID: UUID().uuidString, body: body,
                                               attachments: attachments, action: action)
                    return true
                }
                // As `ItemDetailViewModel.sendVoiceNote`: a comment that
                // didn't reach the outbox is reported, so the recording is
                // kept for Retry instead of deleted as sent.
                guard await items.queueComment(itemID: itemID, localID: UUID().uuidString, body: body,
                                               attachments: attachments) else { return false }
                await items.drainOutbox()
                return true
            },
            queueNote: { file, blobRef, target in
                let note = QueuedMediaAttachment(fileURL: file, type: "file", name: Self.filename,
                                                 contentType: Self.mimeType, blobRef: blobRef)
                switch target {
                case .conversation(let convoID):
                    return (try? await engine.sendMedia(convoID: convoID, attachments: [note], caption: nil)) != nil
                case .item(let itemID):
                    // Its file stays on the device and the item outbox
                    // uploads it (again, if it was uploaded for its words:
                    // the outbox names only uploads it made itself).
                    return await items.queueReply(itemID: itemID, localID: UUID().uuidString, body: "",
                                                  attachments: [], files: [note], replaces: nil) == .queued
                }
            })
    }

    public func upload(_ audio: Data) async throws -> String {
        try await uploadMedia(audio, Self.mimeType)
    }

    public func transcript(blobRef: String, waitSeconds: Int) async -> String? {
        (try? await mediaTranscript(blobRef, waitSeconds)) ?? nil
    }

    public func sendVoiceNote(blobRef: String, size: Int, to target: VoiceModeEngine.SendTarget) async throws {
        switch target {
        case .conversation(let convoID):
            try await sendOp(.sendMedia(convoID: convoID, type: "file", blobRef: blobRef, name: Self.filename,
                                        contentType: Self.mimeType, size: size, caption: nil, batch: nil,
                                        localID: UUID().uuidString))
        case .item(let itemID):
            let note = TrackerAttachment(blobRef: blobRef, mime: Self.mimeType, name: Self.filename, size: Int64(size))
            guard await enqueueComment(itemID, "", [note], nil) else { throw SendError.notQueued }
        }
    }

    public func queueVoiceNote(fileURL: URL, blobRef: String?, to target: VoiceModeEngine.SendTarget) async -> Bool {
        await queueNote(fileURL, blobRef, target)
    }

    public func sendItemAction(itemID: String, label: String) async {
        _ = await enqueueComment(itemID, label, [], label)
    }

    public func sendPromptReply(convoID: String, seq: Int64, choice: String?, text: String?) async throws {
        try await sendOp(.promptReply(convoID: convoID, targetSeq: seq, choice: choice, text: text))
    }
}
