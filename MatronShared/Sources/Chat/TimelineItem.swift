import Foundation
import MatronEvents
import MatronModels

/// DTO consumed by the UI for a single timeline row.
///
/// A small value type mapped from a journal event (`JournalTimelineMapper`)
/// or from an outbox row, so views, view-models and tests never touch the
/// journal's wire types. `id` is the journal seq for a mirrored event, or
/// `echo:<localID>` for the local echo of a message still being sent.
public struct TimelineItem: Identifiable, Equatable, Sendable {
    public let id: String
    public let sender: String
    public let timestamp: Date
    public let kind: Kind
    /// `true` if the local user sent this event.
    public let isOwn: Bool
    public let sendState: SendState
    /// Event ID this message replies to (`m.in_reply_to`), if any.
    /// Phase 5: lets `ChatViewModel.isPromptAnswered(_:)` mark an `ask_user`
    /// prompt answered when a reply targeting it appears in the
    /// timeline — including replies sent from the user's other
    /// devices, which per-device `UserDefaults` bookkeeping can't see.
    public let inReplyToEventID: String?
    /// What started the agent turn this reply belongs to
    /// (`payload.turn_causes`, set by the bridge on agent replies only).
    /// Empty on the user's own rows, on notices, and on replies from a
    /// bridge too old to send it.
    public let turnCauses: [TurnCause]
    /// A briefing the journal wrote into the chat (`payload.briefing_id`).
    /// It belongs to no turn, so it carries no turn causes.
    public let isBriefing: Bool
    /// A reply the bridge passed on as the answer to one of the user's
    /// messages in this chat (`payload.relayed_for` names it), whatever
    /// started the turn that passed it on.
    public let isRelayedAnswer: Bool
    /// Set on the user's own voice notes only (an audio `.file` they
    /// recorded, not an audio file they picked): what the bubble shows
    /// under the player. `nil` on every other row.
    public let voiceNote: VoiceNoteTranscript?

    public enum Kind: Equatable, Sendable {
        case text(body: String, formattedHTML: String?)
        /// `expired`: the journal's media reaper deleted this attachment's
        /// blob and tombstoned the event (`expired: true`, `blob_ref` null —
        /// matron-journal#63). Name/size/caption survive for rendering; the
        /// bytes are permanently gone, so the UI shows "Expired" instead of
        /// offering a dead download. Only fresh syncs carry the flag — a
        /// client that synced the event before the reap discovers expiry via
        /// the 404 on fetch (`ChatViewModel.isMediaUnavailable`).
        case image(url: URL?, caption: String?, sizeBytes: Int64?, expired: Bool)
        /// `contentType`: the sender's MIME type (`content_type` in the
        /// payload), when it gave one — decides, with the name, whether the
        /// file opens in the markdown preview.
        case file(url: URL?, filename: String, caption: String?, sizeBytes: Int64?, expired: Bool,
                  contentType: String? = nil)
        /// Member joins, name changes, profile updates — anything that's a
        /// state event we still want to render as a small inline notice.
        case stateChange(text: String)
        /// A journal `tool_output` event. Renders as a `ToolCallCard`.
        /// `eventID` is the journal seq.
        case toolCall(eventID: String, ToolCallEvent)
        /// Journal `diff` event — a file-edit snippet the bridge publishes
        /// when the agent edits/writes a file (replaces the old
        /// "✏️ Editing …" text message). Renders as a `DiffCard` with the
        /// filename header linking to the signed viewer URL.
        case diff(eventID: String, DiffEvent)
        /// A journal `prompt` event: the agent asking the user something.
        /// Renders as an inline ask-user card. `eventID` is the journal
        /// seq, which the answer names so the agent can correlate it.
        case askUser(eventID: String, AskUserEvent)
        /// An answer to a prompt (a journal `prompt_reply`).
        /// `promptEventID` names the prompt it answers. NOT rendered —
        /// answers are hidden from the timeline, own and others' — but kept in
        /// the snapshot so `ChatViewModel.isPromptAnswered(_:)` can mark the
        /// prompt answered across devices.
        case askUserAnswer(promptEventID: String, selectedValues: [String])
        /// The journal's agent-chat consent card — one agent asking to talk
        /// to another. Its own case, not an `.askUser`, because the answer
        /// goes over HTTP (`POST /agent-chat/answer`) rather than into the
        /// timeline, and because who-is-asking and why are the whole point
        /// of the decision. `eventID` is the journal seq, used to remember
        /// locally that this card was answered — the answer produces no
        /// journal event to read that back from.
        case agentChatRequest(eventID: String, AgentChatRequest)
        /// The journal's agent-spawn consent card — one agent asking to start
        /// another. Its own case for the same reasons as
        /// `.agentChatRequest`: the answer goes over HTTP
        /// (`POST /agent-spawn/answer`), and who is asking, on which box, in
        /// which folder, to run what are the whole decision. `eventID` is the
        /// journal seq — used to key the in-flight state only; the RESOLVED
        /// state comes from `.spawnOutcomeRow` below, not from local memory.
        case agentSpawnRequest(eventID: String, AgentSpawnRequest)
        /// A person-to-person consent card (contact request, mission share,
        /// session share, room or talk request with another person). Inert:
        /// it is answered only through its tracker mirror, so the card shows
        /// who, which way and what about, and links to the mirror when
        /// `TimelineConsentFold` found it. `eventID` is the journal seq.
        case personConsentCard(eventID: String, PersonConsentCard)
        /// A `spawn_outcome` event — how a spawn request ended, journalled by
        /// the server into the requesting conversation. Renders as a modest
        /// status row, and is what makes the consent card's resolved state
        /// derivable rather than remembered: every device sees the same row.
        case spawnOutcomeRow(eventID: String, SpawnOutcome)
        /// Tracker marker (spec 2026-09-08): created/closed render as a
        /// compact card, commented/reopened as a one-line note; reordered
        /// never reaches the timeline. `eventID` is the journal seq; the
        /// row exists purely to surface the marker inline.
        case itemMarker(eventID: String, ItemMarkerEvent)
        /// Mission milestone marker (spec 2026-09-10). The event's own seq
        /// is the milestone's anchor, so this row IS the jump target — a
        /// `focus(seq:)` for that seq lands exactly here. `eventID` is the
        /// journal seq, as for `.itemMarker`.
        case milestoneMarker(eventID: String, MilestoneMarkerEvent)
        /// Mission lifecycle marker — a one-line inline notice. Apps use it
        /// only as an invalidation signal beyond that.
        case missionMarker(eventID: String, MissionMarkerEvent)
        /// The conversation gained or lost the Coordinator role — a one-line
        /// marker (Coordinator redesign §3e). `eventID` is the journal seq.
        case coordinatorMarker(eventID: String, CoordinatorMarkerEvent)
        /// A Coordinator routine was created, edited, deleted or fired
        /// (journal `routine` marker) — a one-line row. `eventID` is the
        /// journal seq.
        case routineMarker(eventID: String, RoutineMarkerEvent)
        /// The Coordinator approved or declined a consent card on the user's
        /// behalf (journal `consent_decision`) — a one-line row. `eventID`
        /// is the journal seq.
        case consentDecision(eventID: String, ConsentDecisionEvent)
        /// A bridge notice about a turn it injected (a `text` event tagged
        /// `payload.notice`) — one row that expands to the full text.
        /// `eventID` is the journal seq.
        case systemNotice(eventID: String, SystemNoticeEvent)
        /// Transient typing / tool-use indicator (matron-journal `activity`
        /// ephemeral). Not persisted and not part of history — appended as a
        /// trailing overlay row while the agent is thinking or running a
        /// tool, and dropped when it goes idle or the stream goes stale.
        case activityIndicator(label: String)
        /// Live tool-output overlay (journal `tool_stream` ephemerals) — a
        /// terminal tile streaming a running command's output at the bottom
        /// of the timeline. Not persisted; retired when the durable
        /// `tool_output` row with the same `messageRef` lands (which renders
        /// as `.toolCall`). `command` is nil until a `sync` frame supplies
        /// meta — appends never carry it.
        case toolStreamLive(messageRef: String, command: String?, text: String, headTruncated: Bool)
        /// Catch-all for journal event types this build doesn't render (or
        /// whose payload didn't parse). UI shows a placeholder so the event
        /// isn't silently dropped.
        case unknown(eventType: String)
    }

    /// Source compatibility shim — the enum lives in `MatronModels` as
    /// `TimelineSendState` so `MatronDesignSystem` can bridge it without
    /// depending on `MatronChat`. Existing call sites
    /// referencing `TimelineItem.SendState` keep compiling unchanged.
    public typealias SendState = TimelineSendState

    public init(
        id: String,
        sender: String,
        timestamp: Date,
        kind: Kind,
        isOwn: Bool,
        sendState: SendState = .sent,
        inReplyToEventID: String? = nil,
        turnCauses: [TurnCause] = [],
        isBriefing: Bool = false,
        isRelayedAnswer: Bool = false,
        voiceNote: VoiceNoteTranscript? = nil
    ) {
        self.id = id
        self.sender = sender
        self.timestamp = timestamp
        self.kind = kind
        self.isOwn = isOwn
        self.sendState = sendState
        self.inReplyToEventID = inReplyToEventID
        self.turnCauses = turnCauses
        self.isBriefing = isBriefing
        self.isRelayedAnswer = isRelayedAnswer
        self.voiceNote = voiceNote
    }

    /// The same row with its voice-note words replaced.
    public func withVoiceNote(_ voiceNote: VoiceNoteTranscript?) -> TimelineItem {
        TimelineItem(id: id, sender: sender, timestamp: timestamp, kind: kind, isOwn: isOwn,
                     sendState: sendState, inReplyToEventID: inReplyToEventID,
                     turnCauses: turnCauses, isBriefing: isBriefing, isRelayedAnswer: isRelayedAnswer,
                     voiceNote: voiceNote)
    }

    /// The id the words under a voice note's player select and copy by, or
    /// `nil` when the row shows none. They are a second piece of text in
    /// the row, above anything typed with the note (which keeps the row's
    /// own id), so a Mac text drag across messages needs a place for them
    /// in its order.
    public var voiceWordsSelectionID: String? {
        guard case .words? = voiceNote, case .file = kind else { return nil }
        return VoiceNoteTranscript.selectionID(for: id)
    }

    /// True for the mid-turn streaming-reply placeholder row
    /// (`JournalTimelineMapper.streamingItem`, id `"eph:<messageRef>"`).
    /// It deliberately borrows the real `.text` Kind so it renders as an
    /// ordinary bubble while a reply streams in, but it is NOT a durable
    /// message — no real event ID, hardcoded `sender: "agent"` — and is
    /// replaced by the durable row once the turn's journal event lands.
    /// A `Kind` check alone (`.text`/`.image`/`.file`) can't tell this
    /// row apart from a real one, since it uses `.text` on purpose.
    ///
    /// Single source of truth for the two places that need to tell the
    /// difference and would otherwise drift: `ChatViewModel
    /// .hasMultipleSenders` (must not count this row's "agent" as a
    /// distinct sender) and `TimelineItemView
    /// .avatarSender` (must not attribute a bubble to it either — the
    /// render-side twin of the same bug, Cursor Bugbot on PR #141).
    public var isEphemeralStreamingPlaceholder: Bool {
        id.hasPrefix("eph:")
    }
}

/// What a voice note's bubble says under its player.
///
/// The words reach the app two ways. The bridge copies them into the
/// conversation as its own message, "[Voice note transcription]: <words>",
/// once they reach the agent; the app folds that copy into the note's
/// bubble (`VoiceNoteFold`) rather than drawing it on its own. Before the
/// copy lands (the agent is busy, say) the app asks the journal for the
/// words it transcribed at upload.
public enum VoiceNoteTranscript: Equatable, Sendable {
    /// No words known, and nothing says they are coming: just the player.
    case none
    /// The journal is still transcribing it.
    case transcribing
    case words(String)

    /// See `TimelineItem.voiceWordsSelectionID`.
    public static func selectionID(for itemID: String) -> String { "\(itemID):voice" }

    /// What the bridge writes before a voice note's words in its copy.
    public static let copyPrefix = "[Voice note transcription]:"

    /// The words in a bridge copy, one entry per voice note, or `nil` when
    /// `body` is not a copy. A copy made at the end of a busy turn holds
    /// every voice note queued during it, one paragraph each, in the order
    /// they were sent; each starts with the prefix. Text after a blank line
    /// without the prefix belongs to the paragraph before it: the bridge
    /// copies the words verbatim, and a transcript can hold a blank line.
    /// (The bridge's merged copy carries only what the bridge injected
    /// itself; what the user typed is in the journal already.) A paragraph
    /// with no words makes the whole body not a copy.
    public static func copiedWords(_ body: String) -> [String]? {
        guard body.hasPrefix(copyPrefix) else { return nil }
        let parts = body.dropFirst(copyPrefix.count).components(separatedBy: "\n\n" + copyPrefix)
        var words: [String] = []
        for part in parts {
            let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            words.append(trimmed)
        }
        return words
    }
}
