import Foundation
import MatronJournal
import MatronModels

/// Per-room timeline access. One `TimelineService` per open room.
///
/// `items()` is the read side: an `AsyncStream` of full snapshots, newest
/// item last, built from the local journal mirror (see
/// `JournalTimelineService`).
///
/// The send and pagination methods are the write side; they return once
/// the request is accepted locally (a queued outbox row, a sent frame), and
/// delivery shows up later through `items()` when the journal event
/// replaces the local echo.
public protocol TimelineService: Sendable {
    /// AsyncStream of full timeline snapshots. Newest item last.
    ///
    /// `AsyncThrowingStream` so failures bubble to the consumer instead of
    /// being swallowed by `continuation.finish()` — `ChatViewModel`
    /// surfaces the message in `error` so the View can render a banner /
    /// `ContentUnavailableView` overlay.
    func items() -> AsyncThrowingStream<[TimelineItem], Error>

    /// Sends a plain text message. Body may include markdown.
    /// Returns when the send is queued (not when the server confirms it).
    ///
    /// When `inReplyTo` is non-nil (a prompt's seq) the text goes as a
    /// reply to that prompt, so the agent can correlate the answer.
    func sendText(_ body: String, inReplyTo: String?) async throws

    /// Answers a buttons prompt (see
    /// `AskUserEvent.ReplyChannel.buttonResponse`). `selectedValues`
    /// carries the chosen buttons' wire `value` fields, sent joined with
    /// ", " as the reply's choice.
    func sendButtonResponse(selectedValues: [String], inReplyTo promptEventID: String) async throws

    /// Answers a busy-queue card with an edit choice (`edit`, `edit_save`,
    /// `edit_cancel` — see `AskUserEvent.QueuedEdit`), carrying the edited
    /// text on a save. A requirement (with a default below) so a call
    /// through `any TimelineService` reaches the journal implementation.
    func sendQueuedEdit(choice: String, text: String?, inReplyTo promptEventID: String) async throws

    /// Sends an image attachment.
    ///
    /// `caption` is the composer text the attachment left with. It rides on
    /// the event itself rather than following as a separate message so the
    /// agent receives the picture and the sentence explaining it as ONE
    /// prompt — the bridge's upload annotation puts the caption above the
    /// file path (see the bridge's `lib/iv-uploads.js`).
    func sendImage(_ data: Data, filename: String, mimeType: String, caption: String?) async throws

    /// Sends a file attachment. `caption` behaves
    /// exactly as it does for `sendImage`.
    func sendFile(_ data: Data, filename: String, mimeType: String, caption: String?) async throws

    /// Progress-reporting variants: `progress` receives the uploaded
    /// fraction (0…1), off-main. Protocol requirements (not extension-only
    /// overloads) so calls through `any TimelineService` dispatch to the
    /// real implementation; the extension defaults forward to the plain
    /// versions so fakes and outbox-less implementations compile unchanged.
    func sendImage(_ data: Data, filename: String, mimeType: String, caption: String?,
                   progress: (@Sendable (Double) -> Void)?) async throws
    func sendFile(_ data: Data, filename: String, mimeType: String, caption: String?,
                  progress: (@Sendable (Double) -> Void)?) async throws

    /// Batch-tagged variants, used by the composer when one send carries
    /// several attachments. `batch` marks each upload's place in that send
    /// so the journal bridge can gather the frames back into one prompt
    /// (`AttachmentBatchTag`). Protocol requirements for the same dispatch
    /// reason as the progress pair; the extension defaults drop the tag and
    /// forward, so fakes and transports without batch delivery (where each
    /// attachment simply arrives as its own message, today's behavior)
    /// compile unchanged.
    func sendImage(_ data: Data, filename: String, mimeType: String, caption: String?,
                   batch: AttachmentBatchTag?,
                   progress: (@Sendable (Double) -> Void)?) async throws
    func sendFile(_ data: Data, filename: String, mimeType: String, caption: String?,
                  batch: AttachmentBatchTag?,
                  progress: (@Sendable (Double) -> Void)?) async throws
    /// A file the user picked, as opposed to one the app recorded:
    /// `asFile` asks the bridge to deliver an audio file as a file, not
    /// transcribe it as a voice note (`StagedAttachment.sendsAsFile`).
    func sendFile(_ data: Data, filename: String, mimeType: String, caption: String?,
                  asFile: Bool, batch: AttachmentBatchTag?,
                  progress: (@Sendable (Double) -> Void)?) async throws

    /// Loads older history. UI subscribes via `items()`.
    /// Returns `true` once the start of the conversation's
    /// history (further calls would be no-ops); `false` otherwise. The
    /// view-model uses this to short-circuit the topmost-row `.onAppear`
    /// trigger once we've back-filled the entire room.
    func paginateBackward(requestSize: UInt16) async throws -> Bool

    /// Marks the most recent visible event as read.
    func markAsRead() async throws

    /// Seq of the newest message the user themself sent in this
    /// conversation, across the whole locally-mirrored history — not just
    /// the loaded window — or nil when the transport can't say.
    /// `ChatViewModel.jumpToLastOwnMessage()` asks this before scanning
    /// loaded rows, so an hours-long agent run can't hide the answer
    /// behind pagination.
    func newestOwnMessageSeq() async throws -> Int64?

    /// The user's own messages in this conversation, newest first, at most
    /// `limit`, across the whole locally-mirrored history — the
    /// Coordinator's "Your requests" list. Empty when the
    /// transport has no mirror to ask.
    func ownMessages(limit: Int) async throws -> [OwnMessageSummary]
    /// The agent's replies to the user's message `seq`, oldest first
    /// (`JournalStore.answers`). Empty when the transport has no mirror.
    func answers(toOwnMessage seq: Int64, limit: Int) async throws -> [AskAnswer]

    /// Queues attachments as one message, kept on the device until they
    /// are sent: it shows in the timeline as waiting, goes out by itself
    /// when there is a connection (after a relaunch too), in order and
    /// once. The files are moved into the queue. `caption` rides on the
    /// first attachment.
    ///
    /// Being offline is not an error. It throws only when the message
    /// couldn't be stored, or when this transport has no queue
    /// (`queuesMedia` is false); the files then stay where they were.
    func queueMedia(_ attachments: [QueuedMediaAttachment], caption: String?) async throws

    /// Whether `queueMedia` works here. `false` for transports with no
    /// queue (test fakes), whose callers send the direct way instead.
    var queuesMedia: Bool { get }

    /// Retries a pending/failed own-message (the timeline's tap-to-retry
    /// affordance). `itemID` is the timeline item's id. Implementations
    /// without an offline outbox inherit the default no-op.
    func retrySend(itemID: String) async

    /// Discards an unsent own-message. Default no-op, same as `retrySend`.
    func discardSend(itemID: String) async

    /// Per-convo stream of session-status updates (model, context gauge,
    /// account limits) — journal `status` ephemerals. The journal replays
    /// the last cached status on `viewing`, so subscribing at convo-open
    /// is enough to populate a header immediately.
    func sessionStatus() -> AsyncStream<SessionStatusUpdate>

    /// Per-convo stream of the conversation's session state — "running"
    /// while an agent turn is in flight, "waiting"/"done" otherwise —
    /// mirroring the bridge's durable `session_status` journal events.
    /// Solid for the whole turn, unlike the ephemeral activity indicator
    /// (which the staleness sweep can clear mid-turn); drives the floating
    /// stop button.
    func sessionState() -> AsyncStream<String>

    /// The connection to the journal, as it changes. `ChatViewModel` uses
    /// it to load again what failed to load while there was no connection.
    func connectionStates() -> AsyncStream<SyncConnectionState>
}

public extension TimelineService {
    /// Services with no way to carry reply text (test fakes) answer with
    /// the choice alone.
    func sendQueuedEdit(choice: String, text: String?, inReplyTo promptEventID: String) async throws {
        try await sendButtonResponse(selectedValues: [choice], inReplyTo: promptEventID)
    }

    /// Plain send with no reply relation — the shape every pre-Phase-5
    /// call site (composer, slash commands) uses.
    func sendText(_ body: String) async throws {
        try await sendText(body, inReplyTo: nil)
    }

    /// Default: no status source — an immediately-finished stream, so
    /// implementations and test fakes without one need no changes.
    func sessionStatus() -> AsyncStream<SessionStatusUpdate> {
        AsyncStream { $0.finish() }
    }

    /// Default: no session-state source, same immediately-finished shape
    /// as `sessionStatus()`.
    func sessionState() -> AsyncStream<String> {
        AsyncStream { $0.finish() }
    }

    /// Default: no connection to report, same immediately-finished shape.
    func connectionStates() -> AsyncStream<SyncConnectionState> {
        AsyncStream { $0.finish() }
    }

    /// Default no-ops so fakes and outbox-less implementations compile
    /// unchanged; `JournalTimelineService` overrides both.
    func retrySend(itemID: String) async {}
    func discardSend(itemID: String) async {}

    /// Default: no queue. `JournalTimelineService` overrides both.
    var queuesMedia: Bool { false }
    func queueMedia(_ attachments: [QueuedMediaAttachment], caption: String?) async throws {
        throw MediaQueueUnavailable()
    }

    /// Default: no mirror to ask — the view model falls back to the rows
    /// it has loaded. `JournalTimelineService` overrides.
    func newestOwnMessageSeq() async throws -> Int64? { nil }

    /// Default: no mirror, so no list. `JournalTimelineService` overrides.
    func ownMessages(limit: Int) async throws -> [OwnMessageSummary] { [] }
    func answers(toOwnMessage seq: Int64, limit: Int) async throws -> [AskAnswer] { [] }

    /// Defaults: drop the progress handler and forward to the plain sends.
    func sendImage(_ data: Data, filename: String, mimeType: String, caption: String?,
                   progress: (@Sendable (Double) -> Void)?) async throws {
        try await sendImage(data, filename: filename, mimeType: mimeType, caption: caption)
    }

    func sendFile(_ data: Data, filename: String, mimeType: String, caption: String?,
                  progress: (@Sendable (Double) -> Void)?) async throws {
        try await sendFile(data, filename: filename, mimeType: mimeType, caption: caption)
    }

    /// Defaults: drop the batch tag and forward to the progress sends — a
    /// transport without batch delivery still sends every attachment, each
    /// as its own message.
    func sendImage(_ data: Data, filename: String, mimeType: String, caption: String?,
                   batch: AttachmentBatchTag?,
                   progress: (@Sendable (Double) -> Void)?) async throws {
        try await sendImage(data, filename: filename, mimeType: mimeType, caption: caption,
                            progress: progress)
    }

    func sendFile(_ data: Data, filename: String, mimeType: String, caption: String?,
                  batch: AttachmentBatchTag?,
                  progress: (@Sendable (Double) -> Void)?) async throws {
        try await sendFile(data, filename: filename, mimeType: mimeType, caption: caption,
                           progress: progress)
    }

    /// Default: drop the flag — a transport without it sends the file as
    /// before.
    func sendFile(_ data: Data, filename: String, mimeType: String, caption: String?,
                  asFile: Bool, batch: AttachmentBatchTag?,
                  progress: (@Sendable (Double) -> Void)?) async throws {
        try await sendFile(data, filename: filename, mimeType: mimeType, caption: caption,
                           batch: batch, progress: progress)
    }
}

/// Thrown by `TimelineService.queueMedia` on a transport that has no queue.
public struct MediaQueueUnavailable: LocalizedError {
    public init() {}
    public var errorDescription: String? { "This conversation can't keep attachments to send later." }
}
