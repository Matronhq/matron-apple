import Foundation
import GRDB
import os
import MatronModels

/// Server-side conversation summary (shape of /snapshot rows). Also the
/// input to store upserts, so it lives here rather than in JournalAPI.
public struct ConvoSummaryDTO: Equatable, Sendable {
    public let id: String
    public let title: String
    public let sessionState: String
    public let lastSeq: Int64
    public let snippet: String
    public let createdAt: Int64
    /// Timestamp (ms) of the conversation's newest event, when the server
    /// includes it (`last_ts`, added after v1). `nil` on older servers —
    /// upserts then leave the stored `lastActivityTS` alone rather than
    /// regress it.
    public let lastTS: Int64?
    /// Parent conversation id for a subagent child, else `nil` (a normal
    /// conversation). Immutable server-side — a snapshot row that omits it
    /// (older server) must not clear a linkage learned live via convo_meta.
    public let parentConvoID: String?
    /// Which agent box (journal device id) currently manages this
    /// conversation, or `nil` when the server has never recorded one (a row
    /// predating the column, or a server predating this field). Unlike
    /// `parentConvoID` this is mutable — resuming a session on another box
    /// legitimately repoints it.
    public let agentDeviceID: Int64?
    /// Every agent box in a multi-agent room (the journal's recorded owner
    /// plus joined participants), or `nil` when the server omits the key —
    /// a solo conversation, a dissolved room, or a server predating the
    /// field. Absent never clears a stored set (same discipline as
    /// `agentDeviceID`); present replaces it wholesale.
    public let participants: [Int64]?
    /// The conversation ids taking part in a multi-agent room (each
    /// participant agent's own session), or `nil` when the server omits the
    /// key — a non-room, or a server predating the field. Same discipline
    /// as `participants`: absent never clears, present replaces wholesale.
    /// Drives which missions a room shows under (a room belongs to every
    /// mission any participant conversation is actively on).
    public let participantConvos: [String]?
    /// The conversation's current mission (spec 2026-09-30 §3). Only
    /// meaningful when `missionIDKnown` — the key was on the wire; a JSON
    /// null there means "no current mission" and clears the stored one.
    public let missionID: String?
    public let missionIDKnown: Bool
    /// How many missions the conversation has touched; nil when absent.
    public let missionCount: Int?
    /// When the conversation was archived (ms), from a journal that syncs
    /// the archive; nil when it is not archived or the journal says
    /// nothing. Read only when the row is first created (see
    /// `upsertSummary`): after that the archive feed keeps it current.
    public let archivedAt: Int64?
    /// The journal's unread count for the user (`unread_count`). Shown only
    /// after a refresh that adopts it (see `refreshSummaries`): a device
    /// that mirrors everything counts unread itself.
    public let unreadCount: Int?
    /// The journal's mark on a conversation it keeps for itself, such as
    /// `integration:<device id>` on an integration's feed; `nil` for every
    /// ordinary conversation and from a journal that predates the field.
    /// Absent never clears a stored value: the journal never unmarks one.
    public let system: String?

    public init(id: String, title: String, sessionState: String, lastSeq: Int64, snippet: String, createdAt: Int64, lastTS: Int64? = nil, parentConvoID: String? = nil, agentDeviceID: Int64? = nil, participants: [Int64]? = nil, participantConvos: [String]? = nil, missionID: String? = nil, missionIDKnown: Bool = false, missionCount: Int? = nil, archivedAt: Int64? = nil, unreadCount: Int? = nil, system: String? = nil) {
        self.system = system
        self.archivedAt = archivedAt
        self.unreadCount = unreadCount
        self.id = id
        self.title = title
        self.sessionState = sessionState
        self.lastSeq = lastSeq
        self.snippet = snippet
        self.createdAt = createdAt
        self.lastTS = lastTS
        self.parentConvoID = parentConvoID
        self.agentDeviceID = agentDeviceID
        self.participants = participants
        self.participantConvos = participantConvos
        self.missionID = missionID
        self.missionIDKnown = missionIDKnown
        self.missionCount = missionCount
    }
}

public struct ConversationRecord: Codable, FetchableRecord, PersistableRecord, Equatable, Sendable {
    public static let databaseTableName = "conversation"

    public var id: String
    public var title: String
    public var sessionState: String
    public var lastSeq: Int64
    public var snippet: String
    public var createdAt: Int64
    public var lastActivityTS: Int64?
    public var muted: Bool
    /// The old one-way, local-only "Leave". Superseded by `archivedAt`: the
    /// `archive` migration moved every hidden row to archived, and nothing
    /// sets it any more. The column stays so older rows still decode.
    public var hidden: Bool
    public var readUpToSeq: Int64
    public var unreadCount: Int
    /// Parent conversation id for a subagent child, else `nil`. Set at row
    /// creation from convo_meta / snapshot and never repointed (server-side
    /// immutable). Drives the chat-list filter (`parent_convo_id IS NULL`)
    /// and `children(of:)`.
    public var parentConvoID: String?
    /// The agent box that manages this conversation. Drives the box chip in
    /// the chat list and header. Mutable (see `ConvoSummaryDTO`).
    public var agentDeviceID: Int64?
    /// JSON-encoded `[Int64]` of every box in a multi-agent room (owner +
    /// joined participants, journal-ordered), else `nil`. Stored as text so
    /// the column stays a plain additive migration; read through
    /// `participantIDs`. Replaced wholesale when the wire sends the key,
    /// untouched when it doesn't (see `ConvoSummaryDTO.participants`).
    public var participants: String?

    /// The `type` of the newest message-type event in this conversation
    /// (`JournalEventType.messageTypes`), or `nil` when none has landed.
    /// Maintained on write (`applyOne`, `insertHistory`) so the chat list's
    /// read-time tool-output TTL is pure column logic — before v11 it ran a
    /// `MAX(seq)` sub-query on `event` per stale conversation, which is what
    /// made the whole list observation track the `event` table.
    public var lastMessageType: String?
    /// What the list must show instead of `snippet` once that newest
    /// message-type event's 24 h tool-log TTL has passed: `"$ <command>"`,
    /// capped at 120 characters like every other snippet. `nil` whenever
    /// substitution does not apply (not a tool_output, no command, or a
    /// legacy payload that was never a live log and is not tombstoned).
    public var expiredSnippet: String?

    /// The conversation's current mission from the snapshot (spec
    /// 2026-09-30 §3, "Snapshot conversation rows"), or nil. Written only
    /// when the snapshot carries the key — see `ConvoSummaryDTO.missionIDKnown`.
    public var missionID: String? = nil
    /// How many missions the conversation has touched, per the snapshot.
    public var missionCount: Int? = nil
    /// JSON-encoded `[String]` of a room's participant conversation ids
    /// (journal-ordered, starter first), else `nil`. Same storage and merge
    /// rules as `participants`; read through `participantConvoIDs`.
    public var participantConvos: String? = nil
    /// When the user (or the journal's idle sweep) archived the
    /// conversation, in ms, or nil. An archived conversation is left out of
    /// the chat list and shown in Archived instead (protocol "Archived
    /// conversations"); nothing about it is deleted.
    public var archivedAt: Int64? = nil
    /// When `JournalMaintenance` dropped this conversation's stored events
    /// because it had been archived for `archivedHistoryRetention`, or nil.
    /// Its row stays; opening it pages the history back from the journal.
    /// Cleared by an unarchive, so a later archive purges again.
    public var historyPurgedAt: Int64? = nil
    /// The journal's `system` mark (see `ConvoSummaryDTO.system`), or nil.
    public var system: String? = nil
    /// The user marked the conversation unread (protocol "Marked unread"),
    /// on this device or another. Kept apart from `unreadCount`, the
    /// messages this mirror counts; `displayUnreadCount` joins the two.
    public var markedUnread: Bool = false
    /// The journal's own unread count, as it last reported it; nil for a
    /// conversation made here that no chat list has named yet.
    /// Kept beside `unreadCount`, which this device also changes, so a
    /// refresh that brings only the changed conversations can put the others
    /// back to the journal's count (see `refreshSummaries`).
    public var journalUnread: Int? = nil

    /// Whether this is an integration's feed: the journal's own read-only
    /// conversation an integration posts into. False with integration
    /// identities switched off.
    public var isIntegrationFeed: Bool { IntegrationIdentities.isFeed(system: system) }

    /// Whether the conversation is archived.
    public var isArchived: Bool { archivedAt != nil }

    /// The unread count the apps show, as the journal counts it: a marked
    /// top-level conversation with no unread messages counts as 1, and one
    /// with unread messages counts them as usual. A sub-chat's mark never
    /// counts.
    public var displayUnreadCount: Int {
        markedUnread && parentConvoID == nil ? max(unreadCount, 1) : unreadCount
    }

    /// Decoded `participants`. Empty for anything that is not a known
    /// multi-agent room (nil column, or a value that fails to decode).
    public var participantIDs: [Int64] {
        guard let participants,
              let ids = try? JSONDecoder().decode([Int64].self, from: Data(participants.utf8))
        else { return [] }
        return ids
    }

    static func encodeParticipants(_ ids: [Int64]) -> String? {
        guard let data = try? JSONEncoder().encode(ids) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// Decoded `participantConvos`. Empty for anything that is not a room
    /// with known participant conversations (nil column, or a value that
    /// fails to decode).
    public var participantConvoIDs: [String] {
        guard let participantConvos,
              let ids = try? JSONDecoder().decode([String].self, from: Data(participantConvos.utf8))
        else { return [] }
        return ids
    }

    static func encodeParticipantConvos(_ ids: [String]) -> String? {
        guard let data = try? JSONEncoder().encode(ids) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    enum CodingKeys: String, CodingKey {
        case id, title, snippet, muted, hidden, participants
        case sessionState = "session_state"
        case lastSeq = "last_seq"
        case createdAt = "created_at"
        case lastActivityTS = "last_activity_ts"
        case readUpToSeq = "read_up_to_seq"
        case unreadCount = "unread_count"
        case parentConvoID = "parent_convo_id"
        case agentDeviceID = "agent_device_id"
        case lastMessageType = "last_message_type"
        case expiredSnippet = "expired_snippet"
        case missionID = "mission_id"
        case missionCount = "mission_count"
        case participantConvos = "participant_convos"
        case archivedAt = "archived_at"
        case historyPurgedAt = "history_purged_at"
        case system
        case markedUnread = "marked_unread"
        case journalUnread = "journal_unread"
    }
}

struct EventRecord: Codable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "event"
    var seq: Int64
    var convoID: String
    var ts: Int64
    var sender: String
    var type: String
    var payload: Data

    enum CodingKeys: String, CodingKey {
        case seq, ts, sender, type, payload
        case convoID = "convo_id"
    }

    var journalEvent: JournalEvent {
        JournalEvent(seq: seq, convoID: convoID, ts: Date(timeIntervalSince1970: Double(ts) / 1000),
                     sender: sender, type: type, payloadData: payload)
    }

    init(_ e: JournalEvent) {
        seq = e.seq
        convoID = e.convoID
        ts = Int64(e.ts.timeIntervalSince1970 * 1000)
        sender = e.sender
        type = e.type
        payload = e.payloadData
    }
}

/// Test-only error thrown by `JournalStore.failApplyForTesting`'s injection
/// hook. Not meant to be pattern-matched by production code.
enum JournalStoreTestError: Error {
    case simulatedWriteFailure
}

/// One unsent text message in the offline send queue. Rows are created by
/// `JournalSyncEngine.sendMessage`, flushed FIFO on (re)connect with the
/// same `local_id` every attempt (the server folds it into the row's
/// idem_key, so at-least-once resends are dedup-safe — protocol.md
/// "Publishes and sends are at-least-once"), and deleted only when the
/// own-text journal frame confirming delivery is applied.
public struct OutboxRecord: Codable, FetchableRecord, PersistableRecord, Equatable, Sendable {
    public static let databaseTableName = "outbox"

    /// Whether a body read back from a journal row is this row's text. The
    /// bodies can legitimately differ in leading U+FEFF: pasted text can
    /// start with one, and `JSONSerialization` drops it when it parses a
    /// string, while the row keeps the bytes that were typed.
    public func matches(journalBody: String) -> Bool {
        let withoutByteOrderMark = { (text: String) in
            String(String.UnicodeScalarView(text.unicodeScalars.drop { $0 == "\u{FEFF}" }))
        }
        return withoutByteOrderMark(body) == withoutByteOrderMark(journalBody)
    }

    public enum State: String, Codable, Sendable {
        /// Waiting for a connection (or for the next flush pass).
        case queued
        /// Rejected or given up — resent only via an explicit user retry.
        case failed
    }

    public var localID: String
    public var convoID: String
    public var body: String
    public var createdAt: Int64
    public var state: State
    public var attempts: Int
    public var lastError: String?

    public var created: Date { Date(timeIntervalSince1970: Double(createdAt) / 1000) }

    public init(localID: String, convoID: String, body: String, createdAt: Int64,
                state: State, attempts: Int, lastError: String?) {
        self.localID = localID
        self.convoID = convoID
        self.body = body
        self.createdAt = createdAt
        self.state = state
        self.attempts = attempts
        self.lastError = lastError
    }

    enum CodingKeys: String, CodingKey {
        case body, state, attempts
        case localID = "local_id"
        case convoID = "convo_id"
        case createdAt = "created_at"
        case lastError = "last_error"
    }
}

/// One TOC entry per bridge summary pass. Derived from `summary` journal
/// events; the event's own seq is the transcript anchor.
public struct SummaryEntryRecord: Codable, FetchableRecord, PersistableRecord, Equatable, Sendable {
    public static let databaseTableName = "summary_entry"
    public var convoID: String
    public var seq: Int64
    public var toc: String
    public var detail: String
    /// Milliseconds since epoch, like every other Int64 timestamp column in this store.
    public var createdAt: Int64
    /// What voice mode says when the turn ends (spec 2026-10-03 §1): at
    /// most 400 characters. `nil` from an old bridge, a box with no summary
    /// key, or a row stored before the `summary_spoken` migration.
    public var spoken: String?
    /// What "more" says, at most 1,200 characters; `nil` when the bridge
    /// had nothing to add.
    public var spokenMore: String?
    /// The `message_ref` of the turn's last assistant `text` event: which
    /// reply `spoken` belongs to.
    public var spokenRef: String?

    public static let spokenLimit = 400
    public static let spokenMoreLimit = 1_200

    enum CodingKeys: String, CodingKey {
        case convoID = "convo_id", seq, toc, detail, createdAt = "created_at"
        case spoken, spokenMore = "spoken_more", spokenRef = "spoken_ref"
    }

    public init?(event: JournalEvent) {
        guard event.type == JournalEventType.summary,
              let obj = try? JSONSerialization.jsonObject(with: event.payloadData) as? [String: Any],
              let toc = obj["toc"] as? String, !toc.isEmpty
        else { return nil }
        self.convoID = event.convoID
        self.seq = event.seq
        self.toc = toc
        self.detail = obj["detail"] as? String ?? ""
        self.createdAt = Int64(event.ts.timeIntervalSince1970 * 1000)
        self.spoken = Self.spokenText(obj["spoken"], limit: Self.spokenLimit)
        self.spokenMore = Self.spokenText(obj["spoken_more"], limit: Self.spokenMoreLimit)
        self.spokenRef = (obj["spoken_ref"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// A spoken line off the wire: trimmed, cut to the contract's cap, and
    /// `nil` for anything that is not words (absent, null, a non-string,
    /// blank, or the summary pass's literal `NONE`).
    static func spokenText(_ raw: Any?, limit: Int) -> String? {
        guard let text = (raw as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty, text != "NONE" else { return nil }
        return String(text.prefix(limit))
    }
}

/// Local mirror of the user's journal. The UI reads ONLY this store; the
/// sync engine is the only writer. `cursor` advances inside the same
/// transaction as the event insert — the wedge-proof property.
public final class JournalStore: @unchecked Sendable {
    private static let logger = os.Logger(subsystem: "chat.matron", category: "journal-store")
    // Module-internal (not private): JournalStore+Items.swift extends this
    // type from a different file for the tracker cache (spec
    // 2026-09-08-items-tracker-apps task 4) and needs direct access.
    // A `DatabasePool` for a file-backed store opened with `usesPool`,
    // otherwise a `DatabaseQueue`.
    let db: any DatabaseWriter
    // Module-internal (not private): JournalStore+Voice.swift tells the
    // user's own events from an agent's.
    let ownSender: String
    /// This device's id in the journal, nil when unknown.
    private let ownDeviceID: Int64?
    /// Seqs of the user's own rows that arrived live from another of their
    /// devices. In memory only: the sending device is on live frames alone.
    private let otherDeviceSeqs = OSAllocatedUnfairLock<Set<Int64>>(initialState: [])
    /// Own messages stored as history ahead of the replay that confirmed a
    /// queued send there. The replay brings each again, and must not take a
    /// second queued send with the same words for it. One that confirmed
    /// nothing as history (its send was queued after the journal's stamp, by
    /// this device's clock) is still confirmed by the replay.
    private let historyConfirmedSeqs = OSAllocatedUnfairLock<Set<Int64>>(initialState: [])

    /// Row-level change sets for `conversation`, `item`, `item_comment`
    /// and `event`, from one transaction observer installed on the writer
    /// at open (see `StoreChangeFeed`).
    /// Held strongly here because GRDB holds its observers weakly.
    let changeFeed: StoreChangeFeed

    /// The `UserDefaults` key of `init`'s `usesPool`. A launch argument
    /// `-store.pool YES` sets it for one run.
    public static let poolFlagKey = "store.pool"

    /// The `store.pool` setting, or `defaultValue` when it was never set.
    /// The iPhone passes `true`; the Mac keeps its Advanced switch, off
    /// until turned on. Read with `bool(forKey:)` once present: a launch
    /// argument (`-store.pool NO`) arrives as the string "NO", not a Bool.
    public static func usesPool(_ defaults: UserDefaults, default defaultValue: Bool) -> Bool {
        defaults.object(forKey: poolFlagKey) == nil ? defaultValue : defaults.bool(forKey: poolFlagKey)
    }

    /// Reader connections a pooled store may open; see `init`.
    static let maximumReaderCount = 12

    // `conversationsStream()`, `sessionStatesStream()`,
    // `missionRoomsStream()` and `childrenStream(of:)` are served from one
    // shared `ConversationIndex` fed by the change feed, instead of each
    // re-reading the `conversation` table after every commit; and the item
    // streams (`needsUserCountsStream()`, `needsYouItemsByMissionStream()`,
    // the mission and project item streams) from one shared `ItemsIndex`,
    // which also serves `itemSectionsStream(scope:)` to the items panels.

    private let conversationIndexHolder = OSAllocatedUnfairLock<ConversationIndex?>(initialState: nil)
    private let itemsIndexHolder = OSAllocatedUnfairLock<ItemsIndex?>(initialState: nil)

    /// The store's one `ItemsIndex`, created on first use. It starts
    /// reading the feed when its first projection is subscribed.
    var itemsIndex: ItemsIndex {
        itemsIndexHolder.withLock { held in
            if let held { return held }
            let index = ItemsIndex(store: self)
            held = index
            return index
        }
    }

    /// The items index if anything has created it; for tests.
    var startedItemsIndex: ItemsIndex? {
        itemsIndexHolder.withLock { $0 }
    }

    /// The store's one `ConversationIndex`, created on first use. It starts
    /// reading the feed when its first projection is subscribed.
    var conversationIndex: ConversationIndex {
        conversationIndexHolder.withLock { held in
            if let held { return held }
            let index = ConversationIndex(store: self)
            held = index
            return index
        }
    }

    /// The index if anything has created it; for tests.
    var startedConversationIndex: ConversationIndex? {
        conversationIndexHolder.withLock { $0 }
    }

    /// Times every observation fetch and hot write (`StoreMetrics`).
    /// Tests pass their own; the apps use `.shared`, which
    /// `StoreMetricsReporter.shared` logs once a minute.
    public let metrics: StoreMetrics

    /// How long the schema migration took during this store's open, or `nil`
    /// when every migration was already applied. Published rather than
    /// reported: `AppDependencies` turns it into the launch timeline's
    /// nested `migration` interval, so this module keeps no dependency on
    /// the timeline and writes no `UserDefaults` (see the plan's R7).
    public private(set) var lastMigrationDuration: Duration?

    /// Where this mirror lives, or `nil` for an in-memory store. Read by
    /// `StoreDiagnostics` for the Settings › Storage size row.
    public let databaseURL: URL?

    /// Whether this store's database is suspended right now — a mirror of
    /// GRDB's own flag, which it keeps to itself. See `throwIfSuspended()`.
    private let suspended = OSAllocatedUnfairLock(initialState: false)
    private var suspensionObservers: [NSObjectProtocol] = []

    /// Test seam: runs after each row `refreshSummaries` merges, inside the
    /// write transaction — where a suspension has to be able to land.
    /// Production code never sets this.
    var afterSummaryRowForTesting: (() -> Void)?

    /// Test seam: runs at the start of every `throwIfSuspended()`, so a test
    /// can suspend the database at the first check a write makes. Production
    /// code never sets this.
    var onSuspensionCheckForTesting: (() -> Void)?

    /// Whether file-backed stores observe GRDB's suspension notifications
    /// by default: on iOS only. iOS terminates an app that is suspended
    /// while holding a lock on a file in the shared App Group container
    /// (`0xdead10cc`), which is where this mirror lives; the Mac is never
    /// suspended that way, so it keeps GRDB's default. See
    /// `DatabaseSuspensionController` for who posts the notifications.
    #if os(iOS)
    public static let observesSuspensionByDefault = true
    #else
    public static let observesSuspensionByDefault = false
    #endif

    /// - Parameter ownDeviceID: this device's id in the journal. An own row
    ///   that arrives live from another device then confirms no send of
    ///   this one; with nil, every own row is matched by its text.
    /// - Parameter observesSuspension: opt the file-backed database into
    ///   `Database.suspendNotification` / `resumeNotification`. Defaults to
    ///   the platform rule above; tests pass `true` to exercise suspension
    ///   on the macOS test host.
    /// - Parameter usesPool: open a file-backed store as a `DatabasePool`,
    ///   whose reads run on reader connections beside the writer instead of
    ///   waiting for it, rather than a `DatabaseQueue`. An in-memory store
    ///   is always a queue: a pool's readers are separate connections to a
    ///   file. The apps pass the `store.pool` user default.
    public init(databaseURL: URL?, ownSender: String, ownDeviceID: Int64? = nil,
                observesSuspension: Bool = JournalStore.observesSuspensionByDefault,
                metrics: StoreMetrics = .shared,
                usesPool: Bool = false) throws {
        self.metrics = metrics
        self.ownSender = ownSender
        self.ownDeviceID = ownDeviceID
        self.databaseURL = databaseURL
        self.changeFeed = StoreChangeFeed(metrics: metrics)
        if let url = databaseURL {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            var config = Configuration()
            // While suspended, every write throws SQLITE_ABORT/INTERRUPT and
            // rolls back — safe here because the cursor only advances inside
            // the same transaction as the event insert, so a refused frame
            // is replayed on the next reconnect. WAL reads keep working, so
            // the UI can still render from the mirror. On a pool GRDB
            // suspends only the writer: its readers are never interrupted.
            config.observesSuspensionNotifications = observesSuspension
            config.prepareDatabase { db in
                // WAL, not the default rollback journal. The live sync path
                // commits one transaction per journal frame (several per
                // second during a streaming turn); in rollback mode each of
                // those creates, fsyncs, and deletes a `-journal` file.
                // synchronous=NORMAL is the documented-safe WAL pairing: a
                // power cut can lose the tail transactions but never
                // corrupts, and the cursor/insert invariant makes that loss
                // benign — the server replays everything past the cursor.
                //
                // A queue has to be told; a pool opens in WAL itself, and
                // its read-only connections cannot set the journal mode.
                // synchronous only matters where commits happen: the writer.
                if !usesPool {
                    _ = try String.fetchOne(db, sql: "PRAGMA journal_mode = WAL")
                }
                if !db.configuration.readonly {
                    try db.execute(sql: "PRAGMA synchronous = NORMAL")
                }
            }
            // File protection (iOS): the mirror and its WAL sidecars all
            // carry the OS default, CompleteUntilFirstUserAuthentication —
            // deliberately NOT upgraded to NSFileProtectionComplete like
            // the search index's, because background sync and BGAppRefresh
            // write here while the device is locked and Complete would fail
            // those writes. The sidecars match the main file's class, so
            // WAL introduces no protection downgrade.
            // Every commit hands each changed constant-region observation to
            // a reader, and the writer waits until that reader holds its
            // snapshot. With GRDB's default of 5 readers all busy on slow
            // fetches (a 17 s missions fetch with memory short), the next
            // write waited for one to come free: a 13 s applyJournal was
            // 13 s of that wait and under 2 s of work. 41 observations share
            // the readers; each idle reader costs only its page cache.
            config.maximumReaderCount = Self.maximumReaderCount
            if usesPool {
                db = try DatabasePool(path: url.path, configuration: config)
            } else {
                db = try DatabaseQueue(path: url.path, configuration: config)
            }
            if observesSuspension {
                // Delivered synchronously on the posting thread, so the flag
                // is set by the time the post returns — the same guarantee
                // GRDB's own observer gives.
                let suspended = self.suspended
                suspensionObservers = [
                    (Database.suspendNotification, true), (Database.resumeNotification, false),
                ].map { name, value in
                    NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { _ in
                        suspended.withLock { $0 = value }
                    }
                }
            }
        } else {
            db = try DatabaseQueue()
        }
        // Migrations run synchronously here, before any caller can read the
        // store, so the one launch that runs v11 pays its index build and
        // backfill up front. `ContinuousClock` (not `Date`) because this is
        // an elapsed-time measurement: it cannot be skewed by an NTP step
        // landing mid-migration.
        let migrator = Self.migrator()
        let applied = (try? db.read { try migrator.appliedIdentifiers($0) }) ?? []
        let hasPending = migrator.migrations.contains { !applied.contains($0) }
        let clock = ContinuousClock()
        let began = clock.now
        try migrator.migrate(db)
        lastMigrationDuration = hasPending ? clock.now - began : nil
        // After the migrations, so nothing they rewrite is published: no
        // one can have subscribed yet, and every subscriber starts from a
        // snapshot of the migrated database anyway.
        let changeFeed = self.changeFeed
        db.writeWithoutTransaction { db in
            db.add(transactionObserver: changeFeed, extent: .observerLifetime)
        }
    }

    deinit {
        for observer in suspensionObservers { NotificationCenter.default.removeObserver(observer) }
    }

    /// Ends the current write if the database has been suspended, by
    /// throwing the same `SQLITE_ABORT` GRDB throws; the transaction rolls
    /// back and its lock goes with it.
    ///
    /// Call it once per row in any write that can run many rows without
    /// writing. A suspended GRDB database only refuses statements that
    /// WRITE: in WAL mode it lets reads through, and it interrupts only the
    /// statement running at the instant of the suspension. So a transaction
    /// already holding the write lock keeps it for as long as it only reads
    /// — and since unchanged rows stopped being rewritten, merging a
    /// snapshot of a few thousand conversations is exactly that: one lookup
    /// per row and no write. iOS suspended the process inside that loop and
    /// killed it for the lock (`0xdead10cc`, builds 2005 and 2021).
    func throwIfSuspended() throws {
        onSuspensionCheckForTesting?()
        guard suspended.withLock({ $0 }) else { return }
        throw DatabaseError(resultCode: .SQLITE_ABORT, message: "Database is suspended")
    }

    /// Returns once the write in progress, if any, has ended and its lock is
    /// gone. Runs no statement, which a suspended database would refuse.
    /// See `DatabaseSuspensionController`.
    public func waitForWriter() {
        db.writeWithoutTransaction { _ in }
    }

    /// Adds `column` to `table` unless it is already there. GRDB records
    /// applied migrations by NAME, not by inspecting the schema — a device
    /// that reached the same column under a different migration history
    /// (renamed/renumbered migration, or a hand-patched DB) has the column
    /// on disk but no matching entry in `grdb_migrations`, so the plain
    /// `t.add(column:)` this replaces would re-run and fail with "duplicate
    /// column", turning the `try!` store open into a launch crash loop.
    /// Every additive migration below must call this
    /// instead of adding a column directly.
    static func addColumnIfMissing(_ db: Database, table: String, column: String, _ type: Database.ColumnType) throws {
        guard try !db.columns(in: table).contains(where: { $0.name == column }) else { return }
        try db.alter(table: table) { t in
            t.add(column: column, type)
        }
    }

    /// The full schema migration chain. Static (rather than inline in
    /// `init`) so tests can freeze a database at an intermediate version
    /// with `migrate(_:upTo:)` and prove a later migration's work against
    /// real pre-upgrade state.
    static func migrator() -> DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1") { db in
            try db.create(table: "conversation", options: [.ifNotExists]) { t in
                t.column("id", .text).primaryKey()
                t.column("title", .text).notNull().defaults(to: "")
                t.column("session_state", .text).notNull().defaults(to: "running")
                t.column("last_seq", .integer).notNull().defaults(to: 0)
                t.column("snippet", .text).notNull().defaults(to: "")
                t.column("created_at", .integer).notNull().defaults(to: 0)
                t.column("last_activity_ts", .integer)
                t.column("muted", .boolean).notNull().defaults(to: false)
                t.column("hidden", .boolean).notNull().defaults(to: false)
                t.column("read_up_to_seq", .integer).notNull().defaults(to: 0)
                t.column("unread_count", .integer).notNull().defaults(to: 0)
            }
            try db.create(table: "event", options: [.ifNotExists]) { t in
                t.column("seq", .integer).primaryKey()
                t.column("convo_id", .text).notNull().indexed()
                t.column("ts", .integer).notNull()
                t.column("sender", .text).notNull()
                t.column("type", .text).notNull()
                t.column("payload", .blob).notNull()
            }
            try db.create(table: "meta", options: [.ifNotExists]) { t in
                t.column("key", .text).primaryKey()
                t.column("value", .text).notNull()
            }
        }
        // v2: subagent sub-chats. A conversation gains a nullable, indexed
        // `parent_convo_id` — null for normal conversations, the parent's
        // convo id for a subagent child. Additive column: existing rows
        // survive with a NULL default, so a device that already synced its
        // journal keeps every conversation and simply treats them all as
        // top-level until the bridge starts publishing children.
        migrator.registerMigration("v2") { db in
            try Self.addColumnIfMissing(db, table: "conversation", column: "parent_convo_id", .text)
            try db.create(indexOn: "conversation", columns: ["parent_convo_id"], options: .ifNotExists)
        }
        // v3: offline send queue. Text sends that can't reach the server
        // yet persist here (surviving relaunch and the snapshot_required
        // mirror wipe — see `wipe()`) and flush FIFO on reconnect.
        migrator.registerMigration("v3") { db in
            try db.create(table: "outbox", options: [.ifNotExists]) { t in
                t.column("local_id", .text).primaryKey()
                t.column("convo_id", .text).notNull().indexed()
                t.column("body", .text).notNull()
                t.column("created_at", .integer).notNull()
                t.column("state", .text).notNull().defaults(to: "queued")
                t.column("attempts", .integer).notNull().defaults(to: 0)
                t.column("last_error", .text)
            }
        }
        // v4: TOC summary entries — one row per bridge summary pass, derived
        // from `summary` journal events. seq doubles as the transcript anchor.
        migrator.registerMigration("v4") { db in
            try db.create(table: "summary_entry", options: [.ifNotExists]) { t in
                t.column("convo_id", .text).notNull().indexed()
                t.column("seq", .integer).notNull()
                t.column("toc", .text).notNull()
                t.column("detail", .text).notNull()
                t.column("created_at", .integer).notNull()
                t.primaryKey(["convo_id", "seq"])
            }
        }
        // v5: agent-box attribution (spec: agent box rename). `agent` is the
        // id -> name mirror of the server's `agents` snapshot list; the
        // conversation column names which of those boxes owns the row.
        // Additive: existing rows keep NULL and simply render no chip until
        // the next snapshot fills them in.
        migrator.registerMigration("v5") { db in
            try Self.addColumnIfMissing(db, table: "conversation", column: "agent_device_id", .integer)
            try db.create(table: "agent", options: [.ifNotExists]) { t in
                t.column("id", .integer).primaryKey()
                t.column("name", .text).notNull()
            }
        }
        // v6: multi-agent room membership (spec: multi-agent room tags).
        // JSON `[Int64]` of the journal's owner + joined participant device
        // ids, NULL for everything that is not a room. Additive like v5:
        // existing rows keep NULL and chip as before until the next
        // snapshot / membership convo_meta fills them in.
        migrator.registerMigration("v6") { db in
            try Self.addColumnIfMissing(db, table: "conversation", column: "participants", .text)
        }
        // v7: backfill summary_entry from `summary` events already in the
        // local mirror. v4 created the table but only the live apply path
        // ever filled it, so a device that had synced history before
        // upgrading showed an empty TOC for every existing conversation
        // until a from-scratch re-sync. Runs as its own version (not folded
        // into v4) so installs that already ran v4 get backfilled too.
        //
        // The conversion is the live path's (`SummaryEntryRecord(event:)`),
        // so payloads that don't decode to a TOC entry are skipped exactly
        // as live ingest skips them. The insert is NOT the live path's: it
        // is written out by hand and names the five columns `summary_entry`
        // had at v4 (convo_id, seq, toc, detail, created_at). It is
        // insert-or-ignore, so rows the live path already wrote win.
        // Columns added to the table later (`summary_spoken`'s three) are
        // left NULL: the spoken lines are not backfilled.
        //
        // Why by hand: `PersistableRecord.insert` names every column the
        // record type encodes TODAY, and a migration runs against the
        // schema as it was at ITS version. When `SummaryEntryRecord` gained
        // the spoken columns, `entry.insert` here named columns that do not
        // exist until `summary_spoken` runs, v7 threw, and a cache coming
        // up from v6 or below could not open. So an old migration never
        // inserts or updates through a record type: it spells out its own
        // columns. (Reading `event` through `EventRecord` is still fine:
        // the table has had the same six columns since v1. A column added
        // to `EventRecord` would need the same care here.)
        migrator.registerMigration("v7") { db in
            let rows = try EventRecord
                .filter(Column("type") == JournalEventType.summary)
                .fetchAll(db)
            for row in rows {
                guard let entry = SummaryEntryRecord(event: row.journalEvent) else { continue }
                // See the note above: never `entry.insert` in a migration.
                try db.execute(sql: """
                    INSERT OR IGNORE INTO summary_entry(convo_id, seq, toc, detail, created_at)
                    VALUES(?, ?, ?, ?, ?)
                    """, arguments: [entry.convoID, entry.seq, entry.toc, entry.detail, entry.createdAt])
            }
        }
        // v8: journal-held roster tag characters (spec: box tag characters).
        // Mirrors the server's `tag_char` per agent box; NULL = automatic.
        // Additive like v5 — rows fill in from the next snapshot. Numbered v8
        // because main landed its own "v7" (the summary_entry backfill) first:
        // a duplicate identifier is a registration precondition failure, and
        // re-using the name on an installed device would silently skip this
        // column (GRDB records the identifier, not the body).
        migrator.registerMigration("v8") { db in
            try Self.addColumnIfMissing(db, table: "agent", column: "tag_char", .text)
        }
        // v9: tracker cache (spec 2026-09-08 task-decision-tracker). Filled
        // from GET /items, never from the event log; the `item` marker
        // event is only an invalidation signal (ItemsSync).
        migrator.registerMigration("v9") { db in
            try db.create(table: "item", options: [.ifNotExists]) { t in
                t.column("id", .text).primaryKey()
                t.column("num", .integer).notNull()
                t.column("kind", .text).notNull()
                t.column("state", .text).notNull()
                t.column("resolution", .text)
                t.column("awaiting", .text)
                t.column("rank", .double).notNull()
                t.column("title", .text).notNull()
                t.column("body", .text).notNull().defaults(to: "")
                t.column("labels_json", .text).notNull().defaults(to: "[]")
                t.column("links_json", .text).notNull().defaults(to: "[]")
                t.column("attachments_json", .text).notNull().defaults(to: "[]")
                t.column("supersedes", .text)
                t.column("origin_convo_id", .text).notNull()
                t.column("created_by", .text).notNull()
                t.column("created_at", .integer).notNull()
                t.column("updated_at", .integer).notNull()
                t.column("closed_at", .integer)
                t.column("comment_count", .integer).notNull().defaults(to: 0)
                t.column("last_comment_at", .integer)
                t.column("has_image", .boolean).notNull().defaults(to: false)
            }
            try db.create(index: "item_convo_state", on: "item", columns: ["origin_convo_id", "state"], options: .ifNotExists)
            try db.create(index: "item_state_rank", on: "item", columns: ["state", "rank"], options: .ifNotExists)
            try db.create(table: "item_comment", options: [.ifNotExists]) { t in
                t.column("id", .text).primaryKey()
                t.column("item_id", .text).notNull().indexed()
                t.column("author", .text).notNull()
                t.column("device_id", .integer).notNull().defaults(to: 0)
                t.column("kind", .text).notNull()
                t.column("body", .text).notNull().defaults(to: "")
                t.column("attachments_json", .text).notNull().defaults(to: "[]")
                t.column("meta_json", .text)
                t.column("created_at", .integer).notNull()
            }
            try db.create(table: "item_outbox", options: [.ifNotExists]) { t in
                t.column("local_id", .text).primaryKey()
                t.column("item_id", .text).indexed()
                t.column("op", .text).notNull()
                t.column("payload_json", .text).notNull()
                t.column("created_at", .integer).notNull()
                t.column("attempts", .integer).notNull().defaults(to: 0)
                t.column("last_error", .text)
            }
        }
        // v10: mission cache (spec 2026-09-10 missions-milestones). Purely
        // ADDITIVE — three new tables plus two nullable columns on `item`.
        // Filled from GET /missions and GET /missions/:id, never from the
        // event log: the `mission`/`milestone` markers are invalidation
        // signals, and the journal omits their titles when they cross the
        // privacy boundary, so a marker is never a source of truth for a
        // name (MissionsSync).
        migrator.registerMigration("v10") { db in
            try db.create(table: "mission", options: [.ifNotExists]) { t in
                t.column("id", .text).primaryKey()
                t.column("num", .integer).notNull()
                t.column("state", .text).notNull()
                t.column("title", .text).notNull()
                t.column("body", .text).notNull().defaults(to: "")
                t.column("close_summary", .text)
                t.column("closed_by", .text)
                t.column("closed_over_open_items", .integer).notNull().defaults(to: 0)
                t.column("origin_convo_id", .text).notNull()
                t.column("origin_device_id", .integer).notNull().defaults(to: 0)
                t.column("created_by", .text).notNull()
                t.column("created_at", .integer).notNull()
                t.column("updated_at", .integer).notNull()
                t.column("last_milestone_at", .integer)
                t.column("closed_at", .integer)
                t.column("open_items", .integer).notNull().defaults(to: 0)
                t.column("needs_you", .integer).notNull().defaults(to: 0)
                t.column("conversation_count", .integer).notNull().defaults(to: 0)
                t.column("milestone_count", .integer).notNull().defaults(to: 0)
                t.column("last_milestone_json", .text)
            }
            try db.create(index: "mission_state_activity", on: "mission", columns: ["state", "last_milestone_at"], options: .ifNotExists)
            try db.create(index: "mission_origin", on: "mission", columns: ["origin_convo_id"], options: .ifNotExists)
            try db.create(table: "milestone", options: [.ifNotExists]) { t in
                t.column("id", .text).primaryKey()
                t.column("mission_id", .text).notNull()
                t.column("num", .integer).notNull()
                t.column("kind", .text).notNull()
                t.column("title", .text).notNull()
                t.column("body", .text).notNull().defaults(to: "")
                t.column("convo_id", .text).notNull()
                t.column("seq", .integer).notNull()
                t.column("device_id", .integer).notNull().defaults(to: 0)
                t.column("created_by", .text).notNull()
                t.column("created_at", .integer).notNull()
            }
            try db.create(index: "milestone_mission", on: "milestone", columns: ["mission_id", "created_at"], options: .ifNotExists)
            try db.create(index: "milestone_convo", on: "milestone", columns: ["convo_id", "seq"], options: .ifNotExists)
            try db.create(table: "mission_conversation", options: [.ifNotExists]) { t in
                t.column("mission_id", .text).notNull()
                t.column("convo_id", .text).notNull()
                t.column("title", .text).notNull().defaults(to: "")
                t.column("box", .text)
                t.column("state", .text).notNull().defaults(to: "")
                t.primaryKey(["mission_id", "convo_id"])
            }
            try Self.addColumnIfMissing(db, table: "item", column: "mission_id", .text)
            try Self.addColumnIfMissing(db, table: "item", column: "mission_num", .integer)
            try db.create(index: "item_mission", on: "item", columns: ["mission_id", "state", "awaiting"], options: .ifNotExists)
            // The two new columns above land as NULL on every item row
            // already cached — `ItemsSync.refreshOnce` fetches `?since=`
            // its persisted watermark, which skips rows the server hasn't
            // touched since, so those items would never gain a mission
            // until each one changes again (Bugbot). Clearing the
            // watermark keys (same statement `wipeItems()` runs) forces
            // the very next refresh, for every scope, to be a full
            // `GET /items` fetch that re-fills `mission_id`/`mission_num`
            // from the server's current values.
            try db.execute(sql: "DELETE FROM meta WHERE key = 'items_watermark_all' OR key LIKE 'items_watermark_convo_%'")
        }
        // v11: launch performance (spec 2026-09-10). Purely ADDITIVE — one
        // index plus two nullable columns on `conversation`, then a
        // one-conversation-at-a-time backfill over the existing `convo_id`
        // index.
        //
        // `event_type_ts` is what makes the tool-output sweep incremental:
        // before it, every sweep was a full `event` scan (1.5 s and 75,791
        // row decodes on the Mac copy, on every store open).
        //
        // `last_message_type` / `expired_snippet` are what let the chat
        // list's TTL be pure column logic, which in turn stops the list
        // observation from tracking the `event` table at all.
        //
        // The backfill is the one-off cost of this migration — an index
        // build over ~457k rows plus one indexed point lookup per
        // conversation (~6k), estimated 2-4 s on the Mac copy, once.
        // `LaunchTimeline` records it as a nested `migration` interval so
        // the number on the phone is known rather than guessed.
        migrator.registerMigration("v11") { db in
            try db.create(index: "event_type_ts", on: "event", columns: ["type", "ts"], options: .ifNotExists)
            try Self.addColumnIfMissing(db, table: "conversation", column: "last_message_type", .text)
            try Self.addColumnIfMissing(db, table: "conversation", column: "expired_snippet", .text)
            let placeholders = JournalEventType.messageTypes.map { _ in "?" }.joined(separator: ",")
            let messageTypes = Array(JournalEventType.messageTypes)
            for id in try String.fetchAll(db, sql: "SELECT id FROM conversation") {
                var arguments: [DatabaseValueConvertible] = [id]
                arguments.append(contentsOf: messageTypes)
                guard let row = try Row.fetchOne(db, sql: """
                    SELECT type, payload FROM event
                    WHERE convo_id = ? AND type IN (\(placeholders))
                    ORDER BY seq DESC LIMIT 1
                    """, arguments: StatementArguments(arguments))
                else { continue }
                let type: String = row["type"]
                let payloadData: Data = row["payload"]
                try db.execute(
                    sql: "UPDATE conversation SET last_message_type = ?, expired_snippet = ? WHERE id = ?",
                    arguments: [type, Self.expiredSnippet(type: type, payloadData: payloadData), id])
            }
        }
        // v12: item action buttons (contract 2026-09-24) — the labels an
        // agent attached to an item and the one the user last tapped.
        // Cached rows land with NULL (read as "no actions"), and the
        // `?since=` refresh would never refetch an item the server hasn't
        // touched since, so — as in v10 — the watermarks are cleared to
        // make the next refresh of every scope a full fetch.
        migrator.registerMigration("v12") { db in
            try Self.addColumnIfMissing(db, table: "item", column: "actions_json", .text)
            try Self.addColumnIfMissing(db, table: "item", column: "chosen_action", .text)
            try db.execute(sql: "DELETE FROM meta WHERE key = 'items_watermark_all' OR key LIKE 'items_watermark_convo_%'")
        }
        // v13: mission status (spec 2026-09-28 missions dashboard §1). Three
        // nullable columns, no backfill and no watermark to clear: the
        // mission list refresh is a full `GET /missions` on every connect
        // (`MissionsSync.refreshOnce`), so the first one after the upgrade
        // fills them.
        migrator.registerMigration("v13") { db in
            try Self.addColumnIfMissing(db, table: "mission", column: "status", .text)
            try Self.addColumnIfMissing(db, table: "mission", column: "status_by", .text)
            try Self.addColumnIfMissing(db, table: "mission", column: "status_updated_at", .integer)
        }
        // v14: projects and conversation↔mission links (spec 2026-09-30
        // §3, §4, §6). Additive. No backfill and no watermark to clear:
        // `GET /missions` and `GET /projects` are full refreshes on every
        // connect, a mission page's detail GET refills its link columns,
        // and the next snapshot fills `conversation.mission_id`.
        migrator.registerMigration("v14") { db in
            try db.create(table: "project", options: [.ifNotExists]) { t in
                t.column("id", .text).primaryKey()
                t.column("num", .integer).notNull()
                t.column("state", .text).notNull()
                t.column("title", .text).notNull()
                t.column("body", .text).notNull().defaults(to: "")
                t.column("status", .text)
                t.column("status_by", .text)
                t.column("status_updated_at", .integer)
                t.column("close_summary", .text)
                t.column("closed_at", .integer)
                t.column("merged_into", .text)
                t.column("origin_convo_id", .text)
                t.column("created_by", .text).notNull()
                t.column("created_at", .integer).notNull()
                t.column("updated_at", .integer).notNull()
                t.column("missions_running", .integer).notNull().defaults(to: 0)
                t.column("missions_waiting", .integer).notNull().defaults(to: 0)
                t.column("missions_idle", .integer).notNull().defaults(to: 0)
                t.column("missions_quiet", .integer).notNull().defaults(to: 0)
                t.column("missions_closed", .integer).notNull().defaults(to: 0)
                t.column("needs_you", .integer).notNull().defaults(to: 0)
                t.column("open_items", .integer).notNull().defaults(to: 0)
                t.column("last_activity_at", .integer)
                t.column("sessions_by_box_json", .text)
            }
            try Self.addColumnIfMissing(db, table: "mission", column: "project_id", .text)
            try Self.addColumnIfMissing(db, table: "mission", column: "project_num", .integer)
            try Self.addColumnIfMissing(db, table: "mission", column: "activity", .text)
            // R3: the server's own last-activity timestamp — includes
            // active links' joins and their conversations' newest
            // messages, which the local derivation cannot see. Added here
            // (not a later migration) because v14 is the next free one.
            try Self.addColumnIfMissing(db, table: "mission", column: "last_activity_at", .integer)
            try db.create(index: "mission_project", on: "mission", columns: ["project_id", "state"], options: .ifNotExists)
            try Self.addColumnIfMissing(db, table: "mission_conversation", column: "joined_at", .integer)
            try Self.addColumnIfMissing(db, table: "mission_conversation", column: "ended_at", .integer)
            try Self.addColumnIfMissing(db, table: "mission_conversation", column: "how", .text)
            try Self.addColumnIfMissing(db, table: "mission_conversation", column: "is_current", .boolean)
            try Self.addColumnIfMissing(db, table: "mission_conversation", column: "parent_convo_id", .text)
            try Self.addColumnIfMissing(db, table: "mission_conversation", column: "subchat_count", .integer)
            try Self.addColumnIfMissing(db, table: "mission_conversation", column: "other_missions_json", .text)
            try db.create(index: "mission_conversation_convo", on: "mission_conversation",
                          columns: ["convo_id", "ended_at"], options: .ifNotExists)
            try Self.addColumnIfMissing(db, table: "conversation", column: "mission_id", .text)
            try Self.addColumnIfMissing(db, table: "conversation", column: "mission_count", .integer)
        }
        // v15: a room's participant conversation ids (JSON text, like v6's
        // `participants`), so a room can nest under the missions its
        // participant sessions are on. Existing rows keep NULL — off every
        // mission view — until the next snapshot or membership convo_meta
        // fills them in.
        migrator.registerMigration("v15") { db in
            try Self.addColumnIfMissing(db, table: "conversation", column: "participant_convos", .text)
        }
        // v16: Projects view v2 (journal PR 112). `card_json` holds a list
        // row's three card fields (waiting_on, latest, sessions_now);
        // `feed_json` the detail's first pages of decisions, files and
        // milestones. Both JSON, both NULL until the next list / detail
        // refresh — and forever on a journal without the roll-up.
        migrator.registerMigration("v16") { db in
            try Self.addColumnIfMissing(db, table: "project", column: "card_json", .text)
            try Self.addColumnIfMissing(db, table: "project", column: "feed_json", .text)
        }
        // An open item follows its origin conversation's queue cards
        // (`queuedReleaseEventsStream`), re-run on every event write while
        // frames stream in; without this it walks the conversation's every
        // row to find its few prompts. Named, not numbered: open branches
        // already claim "v16", and an index is order-independent.
        migrator.registerMigration("event_convo_type") { db in
            try db.create(index: "event_convo_type", on: "event", columns: ["convo_id", "type"], options: .ifNotExists)
        }
        // Voice mode (spec 2026-10-03 §1): the spoken lines the bridge's
        // summary pass writes. Additive and nullable: rows stored before
        // this read nil and voice mode falls back to the cleaner for those
        // turns. No backfill: only the newest turn is ever spoken. Named,
        // not numbered, for the same reason as `event_convo_type`.
        migrator.registerMigration("summary_spoken") { db in
            try Self.addColumnIfMissing(db, table: "summary_entry", column: "spoken", .text)
            try Self.addColumnIfMissing(db, table: "summary_entry", column: "spoken_more", .text)
            try Self.addColumnIfMissing(db, table: "summary_entry", column: "spoken_ref", .text)
        }
        // Mission-named conversations (journal PR 136): a mission's
        // optional short `name` and a mission conversation row's
        // `auto_title`, the bridge's own title. Additive and nullable, no
        // backfill and no watermark to clear: the mission list had none yet
        // (`ListWatermark`), and a mission page's detail GET refills its
        // rows. Named, not numbered, like `event_convo_type`.
        migrator.registerMigration("mission_names") { db in
            try Self.addColumnIfMissing(db, table: "mission", column: "name", .text)
            try Self.addColumnIfMissing(db, table: "mission_conversation", column: "auto_title", .text)
        }
        // The item's origin conversation title (`origin_convo_title`), the
        // item detail's fallback label for a conversation this device has
        // no row for. Additive and nullable, and no
        // watermark to clear: opening an item refetches it, which is the
        // only place the title is read. Named, not numbered, like
        // `event_convo_type`.
        migrator.registerMigration("item_origin_title") { db in
            try Self.addColumnIfMissing(db, table: "item", column: "origin_convo_title", .text)
        }
        // When the user last acted on an item (`last_user_input_at`), the
        // order of the For you list's Closed tab. Additive and nullable.
        // No watermark is cleared here: a journal that predates the field
        // would answer the full refetch without it, so `ItemsSync` fills
        // recently closed items in once it sees a journal that sends it.
        migrator.registerMigration("item_last_user_input") { db in
            try Self.addColumnIfMissing(db, table: "item", column: "last_user_input_at", .integer)
        }
        // Whether the session that owns an item is busy (`working`), the
        // indicator at the foot of the item's thread. Additive and
        // nullable, and nothing to backfill: opening an item refetches it,
        // and the state is only current for as long as that fetch is.
        migrator.registerMigration("item_working") { db in
            try Self.addColumnIfMissing(db, table: "item", column: "working_json", .text)
        }
        // A pending offer to move an item to another conversation
        // (`handover`), the caption below the item detail's owner row.
        // Additive and nullable, nothing to backfill: opening an item
        // refetches it.
        migrator.registerMigration("item_handover") { db in
            try Self.addColumnIfMissing(db, table: "item", column: "handover_json", .text)
        }
        // When the journal refused a queued tracker write outright (a 4xx
        // that retrying cannot fix), `rejected_at`. The row stays in the
        // outbox, out of the drain, so the reply is still on screen with
        // its reason until the person sends it again or cancels it —
        // rather than being deleted unseen. Additive and nullable.
        migrator.registerMigration("item_outbox_rejected") { db in
            try Self.addColumnIfMissing(db, table: "item_outbox", column: "rejected_at", .integer)
        }
        // The synced archive (`archived_at`) replaces the local, one-way
        // "Leave" (`hidden`): every hidden row becomes archived, as of now,
        // so it shows in Archived and can be brought back. `ArchiveSync`
        // carries these over to the journal on its first sync. Archived
        // rows' stored history is dropped after a while
        // (`history_purged_at`, see `purgeArchivedHistory`).
        migrator.registerMigration("archive") { db in
            try Self.addColumnIfMissing(db, table: "conversation", column: "archived_at", .integer)
            try Self.addColumnIfMissing(db, table: "conversation", column: "history_purged_at", .integer)
            let now = Int64(Date().timeIntervalSince1970 * 1000)
            try db.execute(sql: "UPDATE conversation SET archived_at = ?, hidden = 0 WHERE hidden = 1", arguments: [now])
        }
        // Writes by another person in the user's mission (contributors):
        // who filed an item, wrote a milestone or last set the status.
        // Additive and nullable. An item cached before this has no
        // contributor, and a `since` refresh skips it until it changes, so
        // — as in v10 — the item watermarks are cleared and the next
        // refresh refetches every item. Milestones and missions are
        // refetched whole.
        migrator.registerMigration("contributors") { db in
            try Self.addColumnIfMissing(db, table: "item", column: "contributor_json", .text)
            try db.execute(sql: "DELETE FROM meta WHERE key = 'items_watermark_all' OR key LIKE 'items_watermark_convo_%'")
            try Self.addColumnIfMissing(db, table: "milestone", column: "contributor_json", .text)
            try Self.addColumnIfMissing(db, table: "mission", column: "status_contributor", .text)
        }
        // The box that filed an agent's item (`device_name`), what the item's
        // own post is headed with. Additive and nullable. A cached item has
        // none and a `since` refresh skips it until it changes, so — as for
        // contributors — the item watermarks are cleared and the next
        // refresh refetches every item.
        migrator.registerMigration("item_device_name") { db in
            try Self.addColumnIfMissing(db, table: "item", column: "device_name", .text)
            try db.execute(sql: "DELETE FROM meta WHERE key = 'items_watermark_all' OR key LIKE 'items_watermark_convo_%'")
        }
        // Step-up items (approval keys): whether a tap needs a signature,
        // and the subject signed with it. Additive and nullable. A cached
        // item has neither and a `since` refresh skips it until it changes,
        // so the item watermarks are cleared and the next refresh refetches
        // every item: a step-up item must never be tapped unsigned because
        // its cached copy predates the mark.
        migrator.registerMigration("item_step_up") { db in
            try Self.addColumnIfMissing(db, table: "item", column: "step_up", .boolean)
            try Self.addColumnIfMissing(db, table: "item", column: "subject_json", .text)
            try db.execute(sql: "DELETE FROM meta WHERE key = 'items_watermark_all' OR key LIKE 'items_watermark_convo_%'")
        }
        // Multi-select answers: whether an item's actions are a multi-select
        // list, and every label of its latest answer. Cached rows read as
        // one-tap lists; the watermarks are cleared so the next refresh
        // refetches every item and picks the fields up.
        migrator.registerMigration("item_multi_select") { db in
            try Self.addColumnIfMissing(db, table: "item", column: "multi_select", .boolean)
            try Self.addColumnIfMissing(db, table: "item", column: "chosen_actions_json", .text)
            try db.execute(sql: "DELETE FROM meta WHERE key = 'items_watermark_all' OR key LIKE 'items_watermark_convo_%'")
        }
        // Integration identities: the integration that filed an item (its
        // `source` tag) and whether a user's answer on it waits for an
        // agent. Additive and nullable. No journal sends either yet, so no
        // cached row can be missing them and the watermarks stay.
        // The journal's `system` mark on a conversation (an integration's
        // feed). Additive and nullable; no journal sends it yet.
        migrator.registerMigration("conversation_system") { db in
            try Self.addColumnIfMissing(db, table: "conversation", column: "system", .text)
        }
        migrator.registerMigration("item_integration_source") { db in
            try Self.addColumnIfMissing(db, table: "item", column: "source_json", .text)
            try Self.addColumnIfMissing(db, table: "item", column: "pending_owner", .boolean)
        }
        // Recommended action: the button an agent would pick, and its
        // reason. The watermarks are cleared so items cached before this
        // build (which dropped the fields) are fetched again.
        migrator.registerMigration("item_recommended_action") { db in
            try Self.addColumnIfMissing(db, table: "item", column: "recommended_action", .text)
            try Self.addColumnIfMissing(db, table: "item", column: "recommended_reason", .text)
            try db.execute(sql: "DELETE FROM meta WHERE key = 'items_watermark_all' OR key LIKE 'items_watermark_convo_%'")
        }
        // Marked unread (protocol "Marked unread"): the user's mark, synced
        // through the journal's marks feed. Never null, so every row
        // decodes without a mark.
        migrator.registerMigration("conversation_marked_unread") { db in
            guard try !db.columns(in: "conversation").contains(where: { $0.name == "marked_unread" }) else { return }
            try db.alter(table: "conversation") { t in
                t.add(column: "marked_unread", .boolean).notNull().defaults(to: false)
            }
        }
        // Attachments waiting to be sent (`MediaOutboxRecord`): the media
        // twin of `outbox`, so a voice note sent with no connection is
        // kept and goes out when the connection returns.
        migrator.registerMigration("media_outbox") { db in
            try Self.createMediaOutbox(db)
        }
        // Whose item a cached one is (`noteOwner`), so a reconcile checks
        // only those that can go away. Another person's item names no origin
        // conversation, or one this device does not have. The latter can
        // also be the user's own, so it is marked 2, not known, until a read
        // says. The item watermarks stay: clearing them would download the
        // whole tracker again.
        migrator.registerMigration("item_shared") { db in
            try Self.addColumnIfMissing(db, table: "item", column: "shared", .integer)
            try db.execute(sql: """
                UPDATE item SET shared = CASE WHEN origin_convo_id = '' THEN 1 ELSE 2 END
                WHERE origin_convo_id = '' OR origin_convo_id NOT IN (SELECT id FROM conversation)
                """)
            try db.execute(sql: "CREATE INDEX IF NOT EXISTS item_shared ON item(shared) WHERE shared IS NOT NULL")
        }
        // See `ConversationRecord.journalUnread`. The stored rows start at 0
        // (a default, so none is rewritten) and get their counts from the
        // next chat list: no list version is stored yet, so it is whole.
        migrator.registerMigration("conversation_journal_unread") { db in
            guard try !db.columns(in: "conversation").contains(where: { $0.name == "journal_unread" }) else { return }
            try db.alter(table: "conversation") { t in
                t.add(column: "journal_unread", .integer).defaults(to: 0)
            }
        }
        return migrator
    }

    // MARK: Background maintenance sweeps

    /// `meta` keys written by the sweeps. None is written by a migration;
    /// `wipe()`'s `DELETE FROM meta` resets all four, which is exactly
    /// right — a re-bootstrapped mirror must re-sweep from scratch.
    static let snippetTTLWatermarkKey = "snippet_ttl_ts"
    static let retentionWatermarkKey = "retention_ts"
    static let maintenanceLastRunKey = "maintenance_last_run"
    /// Separate from `retentionWatermarkKey`: the tombstone sweep runs
    /// whether or not a search index is attached (a locked background
    /// launch on iOS opens it late via `adoptSearch`, and `applyRetention`'s
    /// returned seqs were being silently dropped whenever that happened —
    /// Bugbot High "search removal is never retried" on PR #212). Search
    /// retirement is its own pass over the same `event_type_ts` range,
    /// gated on this independent watermark, so a maintenance run with no
    /// search attached leaves this watermark untouched and a later run
    /// (once search IS attached) re-discovers the same rows instead of
    /// having lost them.
    static let searchRetentionWatermarkKey = "search_retention_ts"

    /// Rows per write transaction. On a single-connection `DatabaseQueue`
    /// (the store's default) a sweep that took one transaction for the
    /// whole range would block every UI read for its duration, and on
    /// either writer it would block every other write; 500 keeps each
    /// transaction short enough to interleave.
    static let sweepChunkSize = 500

    /// Rewrites aged-out `tool_output` payloads to the tombstone shape,
    /// incrementally: everything at or below `meta.snippet_ttl_ts` was
    /// covered by an earlier sweep and is skipped, and the range scan uses
    /// the `event_type_ts` index rather than reading the whole table.
    ///
    /// Same name and signature as the boot-time sweep it replaces — the
    /// difference is that nothing calls it from `JournalStore.init` any
    /// more (`JournalMaintenance` owns it, off the launch path).
    ///
    /// First run after the update has no watermark and therefore scans every
    /// tool-output row older than 24 h once, in the background.
    public func purgeExpiredToolOutputSnippets(now: Date = Date()) throws {
        let cutoff = Int64(now.timeIntervalSince1970 * 1000) - Int64(EventTombstone.toolLogTTL * 1000)
        _ = try sweepTombstones(types: [JournalEventType.toolOutput],
                                watermarkKey: Self.snippetTTLWatermarkKey,
                                cutoffMs: cutoff, now: now)
    }

    /// Local retention (spec §3.4 / §4 decision 1): tool-output and diff
    /// BODIES older than 30 days are tombstoned on this device. The server
    /// still has them; recovering them locally means a wipe + re-sync, which
    /// is the existing `snapshot_required` path.
    ///
    /// Returns every `tool_output`/`diff` seq this pass VISITED inside the
    /// retention range — not just the ones it rewrote. A row the 24h sweep
    /// already tombstoned (snippet gone, `expired: true`) is typically a
    /// no-op for the 30-day rule (its command is already short), so it
    /// would never appear in a rewrite-only list — but its search row was
    /// indexed while the row was still fresh, and nothing else ever visits
    /// this seq again (the watermark guarantees exactly one visit).
    ///
    /// `JournalMaintenance` no longer consumes this return value for search
    /// removal (Bugbot High, PR #212: a nil-or-not-yet-attached `search`
    /// made that removal silently permanent, since this watermark had
    /// already advanced past the rows by the time search was attached).
    /// Search retirement now runs off its own independent watermark via
    /// `pendingSearchRetirements(now:)` / `recordSearchRetirement(upTo:)`,
    /// scanning the same range on its own schedule. This method's signature
    /// and return value are unchanged — Task 4's tests pin them — the seqs
    /// are just no longer anyone's only path to the search index.
    @discardableResult
    public func applyRetention(now: Date = Date()) throws -> [Int64] {
        let cutoff = Int64(now.timeIntervalSince1970 * 1000) - Int64(EventTombstone.retentionWindow * 1000)
        return try sweepTombstones(types: [JournalEventType.toolOutput, JournalEventType.diff],
                                   watermarkKey: Self.retentionWatermarkKey,
                                   cutoffMs: cutoff, now: now, returnAllVisited: true)
    }

    /// The shared sweep engine: walk `(type, ts)` forward from the watermark
    /// to `cutoffMs` in chunks, rewrite what `EventTombstone` changes, then
    /// move the watermark to the cutoff.
    ///
    /// Paging is keyset-based on `(ts, seq)` rather than OFFSET: rows sharing
    /// a millisecond are common (a batch apply stamps many at once), and an
    /// offset walk over a table being written underneath would skip them.
    ///
    /// - Parameter returnAllVisited: `false` (the TTL sweep) returns only
    ///   the seqs actually rewritten; `true` (retention) returns every seq
    ///   the scan visited in range, rewritten or not — see `applyRetention`.
    ///   Either way the actual payload writes are rewrite-only: this only
    ///   changes what the function reports, never what it touches on disk.
    private func sweepTombstones(types: [String], watermarkKey: String,
                                 cutoffMs: Int64, now: Date,
                                 returnAllVisited: Bool = false) throws -> [Int64] {
        var tombstoned: [Int64] = []
        var visited: [Int64] = []
        let placeholders = types.map { _ in "?" }.joined(separator: ",")
        var afterTS = try db.read { db in
            try Int64.fetchOne(db, sql: "SELECT value FROM meta WHERE key = ?", arguments: [watermarkKey]) ?? 0
        }
        // A persisted watermark can sit ABOVE this call's own cutoff. There
        // is no boot-time sweep any more (that call was deleted from
        // `JournalStore.init`) — this fallback now exists for injected or
        // stepped clocks: every test that drives the store with a `now:`
        // smaller than a previous real pass, and any caller that steps
        // `now:` backwards between calls, would otherwise have the
        // watermark from that later pass blind this scan to rows genuinely
        // inside this call's own `(0, cutoffMs]` range. Treat "watermark
        // past our own cutoff" as "nothing verified for OUR range yet"
        // rather than as coverage — it is never coverage for a smaller
        // cutoff, since a watermark only certifies the range it was
        // actually computed against.
        if afterTS > cutoffMs {
            afterTS = 0
        }
        // `Int64.max` on the first page makes the seed behave as `ts >
        // watermark`, so a row exactly at the watermark is not re-swept.
        var afterSeq = Int64.max
        while true {
            // `Task.isCancelled` reads the calling `Task`'s cancellation
            // flag: `JournalMaintenance` runs each pass as its own
            // unstructured `Task` (`runIfDue`'s `pass`), and `stop()`
            // cancels that task directly (`inFlight?.cancel()`) before
            // awaiting it, so this synchronous function — called from
            // inside that task — observes the cancellation here, at the
            // next chunk boundary. Bailing at a chunk boundary rather than
            // mid-transaction, and skipping the watermark write below on
            // exit, means the chunks already committed stay exactly as
            // durable and idempotent as a normal interrupted sweep (app
            // killed mid-pass): the next call simply resumes from the same
            // watermark and re-covers the rest.
            if Task.isCancelled {
                return returnAllVisited ? visited : tombstoned
            }
            let chunk: [EventRecord] = try metrics.measureWrite("sweepTombstones", on: db) { db in
                var arguments: [DatabaseValueConvertible] = types
                arguments.append(contentsOf: [cutoffMs, afterTS, afterTS, afterSeq])
                let rows = try EventRecord.fetchAll(db, sql: """
                    SELECT * FROM event
                    WHERE type IN (\(placeholders)) AND ts <= ?
                      AND (ts > ? OR (ts = ? AND seq > ?))
                    ORDER BY ts, seq
                    LIMIT \(Self.sweepChunkSize)
                    """, arguments: StatementArguments(arguments))
                var touched = Set<String>()
                for var row in rows {
                    try self.throwIfSuspended()
                    visited.append(row.seq)
                    guard let payload = (try? JSONSerialization.jsonObject(with: row.payload)) as? [String: Any],
                          let rewritten = EventTombstone.apply(
                            to: payload, type: row.type,
                            ts: Date(timeIntervalSince1970: Double(row.ts) / 1000), now: now)
                    else { continue }
                    row.payload = try JSONSerialization.data(withJSONObject: rewritten)
                    try row.update(db)
                    tombstoned.append(row.seq)
                    touched.insert(row.convoID)
                }
                // A tombstoned row can be its conversation's newest message —
                // and a payload that was never a live log had no
                // `expired_snippet` at insert time, so the list would keep
                // showing a body that is no longer on disk. One indexed
                // lookup per touched conversation, and no write at all when
                // the columns already agree (so the chat-list observation
                // does not re-fire for a sweep that changed nothing it shows).
                for convoID in touched {
                    try self.throwIfSuspended()
                    try Self.refreshLastMessageColumns(db, convoID: convoID)
                }
                return rows
            }
            guard let last = chunk.last else { break }
            afterTS = last.ts
            afterSeq = last.seq
        }
        try metrics.measureWrite("sweepTombstones", on: db) { db in
            try Self.setMeta(db, key: watermarkKey, value: String(cutoffMs))
        }
        return returnAllVisited ? visited : tombstoned
    }

    /// Recomputes `last_message_type` / `expired_snippet` for one
    /// conversation, writing only when a value actually changed.
    static func refreshLastMessageColumns(_ db: Database, convoID: String) throws {
        guard let original = try ConversationRecord.fetchOne(db, key: convoID) else { return }
        let columns = try newestMessageColumns(db, convoID: convoID)
        var convo = original
        convo.lastMessageType = columns.type
        convo.expiredSnippet = columns.expiredSnippet
        try convo.updateChanges(db, from: original)
    }

    /// When the maintenance sweeps last completed a full pass — the Settings
    /// › Storage "Last maintenance" row, and the foreground scheduler's
    /// due-check. Stored as epoch milliseconds in `meta`, like the cursor.
    public func maintenanceLastRun() throws -> Date? {
        try db.read { db in
            guard let ms = try Int64.fetchOne(
                db, sql: "SELECT value FROM meta WHERE key = ?",
                arguments: [Self.maintenanceLastRunKey]) else { return nil }
            return Date(timeIntervalSince1970: Double(ms) / 1000)
        }
    }

    public func recordMaintenanceRun(at date: Date) throws {
        try metrics.measureWrite("recordMaintenanceRun", on: db) { db in
            try Self.setMeta(db, key: Self.maintenanceLastRunKey,
                             value: String(Int64(date.timeIntervalSince1970 * 1000)))
        }
    }

    /// `tool_output`/`diff` seqs whose bodies have aged past the retention
    /// window and have not yet been retired from the search index, plus the
    /// timestamp this call actually finished scanning up to.
    ///
    /// A read-only sibling of `sweepTombstones`, over the same
    /// `event_type_ts` range and the same 30-day cutoff as `applyRetention`,
    /// but gated on its own `searchRetentionWatermarkKey` rather than
    /// `retentionWatermarkKey` — see that key's doc comment for why the two
    /// must not share a watermark. Paged the same way (keyset on `(ts,
    /// seq)`, `sweepChunkSize` rows per chunk) so a large backlog doesn't
    /// hold one long read transaction.
    ///
    /// `cutoff` is the full `now − retentionWindow` instant — the same
    /// value `applyRetention(now:)` would tombstone up to — but ONLY when
    /// the scan actually ran to completion.
    ///
    /// On `Task.isCancelled`, this records NOTHING: `cutoff` falls back to
    /// the watermark the scan started from, so a caller that persists it
    /// via `recordSearchRetirement` writes back exactly what was already
    /// there — a pure no-op — and the next call re-scans this same,
    /// still-fully-outstanding range from scratch. The `seqs` collected
    /// before cancellation are still returned (harmless to remove from the
    /// search index; idempotent, and they get re-reported and re-removed
    /// next pass regardless).
    ///
    /// A cutoff derived from the last row actually seen was tried and
    /// reverted (re-review of PR #212, round 2A): a chunk fetch that
    /// returned a FULL `sweepChunkSize` never proves every row sharing that
    /// row's `ts` was fetched — same-millisecond ties are routine (a batch
    /// apply stamps many rows at once) — so persisting that `ts` as the new
    /// watermark could permanently orphan un-fetched siblings past it, since
    /// a resumed scan seeds `afterSeq = Int64.max` and so never revisits
    /// ties AT the watermark. `sweepTombstones` already treats cancellation
    /// this same way — persist nothing, let the next call redo the work —
    /// and there is no cost to matching it here: `pendingSearchRetirements`
    /// is read-only, so "redo the work" is just a re-scan, not a re-write.
    public func pendingSearchRetirements(now: Date = Date()) throws -> (seqs: [Int64], cutoff: Date) {
        let cutoffMs = Int64(now.timeIntervalSince1970 * 1000) - Int64(EventTombstone.retentionWindow * 1000)
        let types = [JournalEventType.toolOutput, JournalEventType.diff]
        let placeholders = types.map { _ in "?" }.joined(separator: ",")
        var afterTS = try db.read { db in
            try Int64.fetchOne(db, sql: "SELECT value FROM meta WHERE key = ?",
                               arguments: [Self.searchRetentionWatermarkKey]) ?? 0
        }
        // Same "watermark past our own cutoff means no coverage for THIS
        // call's range" rule as `sweepTombstones` — see its comment.
        if afterTS > cutoffMs { afterTS = 0 }
        // The value the scan STARTED from — what a cancelled scan reports
        // back as `cutoff`, below.
        let startTS = afterTS
        var afterSeq = Int64.max
        var seqs: [Int64] = []
        while true {
            if Task.isCancelled {
                return (seqs, Date(timeIntervalSince1970: Double(startTS) / 1000))
            }
            let chunk: [(seq: Int64, ts: Int64)] = try db.read { db in
                var arguments: [DatabaseValueConvertible] = types
                arguments.append(contentsOf: [cutoffMs, afterTS, afterTS, afterSeq])
                return try Row.fetchAll(db, sql: """
                    SELECT seq, ts FROM event
                    WHERE type IN (\(placeholders)) AND ts <= ?
                      AND (ts > ? OR (ts = ? AND seq > ?))
                    ORDER BY ts, seq
                    LIMIT \(Self.sweepChunkSize)
                    """, arguments: StatementArguments(arguments))
                    .map { (seq: $0["seq"] as Int64, ts: $0["ts"] as Int64) }
            }
            guard let last = chunk.last else { break }
            seqs.append(contentsOf: chunk.map { $0.seq })
            afterTS = last.ts
            afterSeq = last.seq
        }
        return (seqs, Date(timeIntervalSince1970: Double(cutoffMs) / 1000))
    }

    /// Advances the search-retention watermark. Callers must only invoke
    /// this after `SearchService.removeAll(eventIDs:)` has actually
    /// succeeded for the `seqs` that came with this `cutoff` from
    /// `pendingSearchRetirements` — see `JournalMaintenance.run`.
    public func recordSearchRetirement(upTo cutoff: Date) throws {
        try metrics.measureWrite("recordSearchRetirement", on: db) { db in
            try Self.setMeta(db, key: Self.searchRetentionWatermarkKey,
                             value: String(Int64(cutoff.timeIntervalSince1970 * 1000)))
        }
    }

    static func setMeta(_ db: Database, key: String, value: String) throws {
        try db.execute(
            sql: "INSERT INTO meta(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
            arguments: [key, value])
    }

    // MARK: Cursor

    public var cursor: Int64 {
        (try? db.read { db in
            try Int64.fetchOne(db, sql: "SELECT value FROM meta WHERE key = 'cursor'")
        }) ?? 0
    }

    static func setCursor(_ db: Database, _ value: Int64) throws {
        try db.execute(
            sql: "INSERT INTO meta(key, value) VALUES('cursor', ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
            arguments: [value])
    }

    // MARK: Snapshot

    private static let listVersionKey = "chat_list_version"

    /// The version of the chat list stored here, to ask the journal for
    /// only what changed since (`JournalAPI.snapshot(since:)`); nil when the
    /// next list must be whole. Written in the same transaction as the rows
    /// it describes: a version ahead of them would leave conversations out
    /// for good.
    public var listVersion: String? {
        try? db.read { try Self.listVersion($0) }
    }

    private static func listVersion(_ db: Database) throws -> String? {
        try String.fetchOne(db, sql: "SELECT value FROM meta WHERE key = ?", arguments: [listVersionKey])
    }

    private static func setListVersion(_ db: Database, _ version: String?) throws {
        if let version {
            try setMeta(db, key: listVersionKey, value: version)
        } else {
            try db.execute(sql: "DELETE FROM meta WHERE key = ?", arguments: [listVersionKey])
        }
    }

    public func applyColdSnapshot(_ convos: [ConvoSummaryDTO], headSeq: Int64, listVersion: String? = nil) throws {
        try metrics.measureWrite("applyColdSnapshot", on: db) { db in
            var stored = try Self.storedConversations(db, checkSuspended: self.throwIfSuspended)
            for c in convos {
                try self.throwIfSuspended()
                stored[c.id] = try Self.upsertSummary(db, c, original: stored[c.id], resetLocalState: true)
            }
            try Self.setListVersion(db, listVersion)
            try Self.setCursor(db, headSeq)
        }
    }

    /// Replaces the mirror with a snapshot that is already in hand, in one
    /// transaction: the old conversations and events stay readable until
    /// the new ones are stored, and a failure part-way leaves the old
    /// mirror exactly as it was. This is the re-sync path
    /// (`snapshot_required`, or the switch back to the `everything` sync
    /// scope); the caller fetches the snapshot first, so a failed fetch
    /// never leaves an empty app.
    ///
    /// Clears what `wipe()` clears of the journal mirror (events,
    /// conversations, summary entries, the cursor and every other `meta`
    /// row but the unmarks still owed, and the reads and archive choices
    /// made with no connection that are still to be sent, which `wipe()`
    /// drops). The outboxes stay, as with
    /// `wipe()`. The tracker and mission caches stay too: they are not
    /// part of the snapshot, and their own list reads refill them. The
    /// items' watermarks live in `meta` and go, so the next read of each is
    /// a full one that overwrites every stored row. Those of the mission and
    /// project lists (`ListWatermark`) stay with their rows: what changed
    /// since is all those need, and a full read is megabytes.
    public func replaceMirror(with convos: [ConvoSummaryDTO], headSeq: Int64, listVersion: String? = nil) throws {
        try metrics.measureWrite("replaceMirror", on: db) { db in
            // One reset for the change feed: every subscriber drops its
            // rows and reloads once the transaction commits.
            self.changeFeed.markReset(.all)
            try db.execute(sql: "DELETE FROM event; DELETE FROM conversation; DELETE FROM meta WHERE key NOT IN (?, ?, ?, ?, ?, ?); DELETE FROM summary_entry;",
                           arguments: [Self.unmarkRetriesKey, Self.unmarkRetryEchoesKey,
                                       Self.queuedReadsKey, Self.archivePendingWritesKey,
                                       ListWatermark.missions.rawValue, ListWatermark.projects.rawValue])
            var stored: [String: ConversationRecord] = [:]
            for c in convos {
                try self.throwIfSuspended()
                stored[c.id] = try Self.upsertSummary(db, c, original: stored[c.id], resetLocalState: true)
            }
            try Self.noteUnprovenReads(db, snapshot: convos)
            try Self.setListVersion(db, listVersion)
            try Self.setCursor(db, headSeq)
        }
    }

    /// `adoptUnread`: take the journal's unread counts. A device on the
    /// `forYou` sync scope never sees most messages arrive, so its own
    /// count would stay at zero for every conversation it has not opened.
    ///
    /// `changesSince`: `convos` is only what changed since that version of
    /// the list (`SnapshotResponse.isPartial`), and every other conversation
    /// stands as the journal last reported it. It lands only on that very
    /// version: on a mirror replaced meanwhile, the conversations it leaves
    /// out would be missing for good. `listVersion` is the version stored
    /// with the rows.
    ///
    /// Returns whether the rows were stored.
    @discardableResult
    public func refreshSummaries(_ convos: [ConvoSummaryDTO], adoptUnread: Bool = false,
                                 listVersion: String? = nil, changesSince: String? = nil) throws -> Bool {
        try metrics.measureWrite("refreshSummaries", on: db) { db in
            if let changesSince, try Self.listVersion(db) != changesSince { return false }
            // A few changed rows are looked up on their own; reading every
            // conversation is for a list that holds them all.
            var stored = changesSince != nil && convos.count <= 200
                ? Dictionary(uniqueKeysWithValues: try ConversationRecord.fetchAll(db, keys: Set(convos.map(\.id))).map { ($0.id, $0) })
                : try Self.storedConversations(db, checkSuspended: self.throwIfSuspended)
            for c in convos {
                try self.throwIfSuspended()
                stored[c.id] = try Self.upsertSummary(db, c, original: stored[c.id], resetLocalState: false,
                                                      adoptUnread: adoptUnread,
                                                      countingStoredFor: adoptUnread ? nil : self.ownSender)
                afterSummaryRowForTesting?()
            }
            if changesSince != nil, adoptUnread { try self.adoptJournalUnread(db) }
            try Self.setListVersion(db, listVersion)
            return true
        }
    }

    /// Puts every unread count this device changed back to the journal's, as
    /// a whole list does. On `forYou` this device counts from the few
    /// messages it holds, so its count drifts, and a list of changes does not
    /// name a conversation that changed only here. One the journal has not
    /// listed yet keeps its count: the next list names it.
    private func adoptJournalUnread(_ db: Database) throws {
        let drifted = try ConversationRecord.fetchAll(
            db, sql: "SELECT * FROM conversation WHERE unread_count <> journal_unread")
        for original in drifted {
            try throwIfSuspended()
            guard let journalUnread = original.journalUnread else { continue }
            var record = original
            record.unreadCount = journalUnread
            try record.updateChanges(db, from: original)
        }
    }

    /// Every stored conversation by id, read in one query. A snapshot holds
    /// every conversation the account has (tens of thousands with
    /// sub-chats), and looking each up on its own took seconds.
    ///
    /// `checkSuspended` runs every few hundred rows: the scan holds the
    /// write transaction, which must end promptly once the databases are
    /// suspended (`throwIfSuspended`).
    private static func storedConversations(_ db: Database,
                                            checkSuspended: () throws -> Void) throws -> [String: ConversationRecord] {
        var byID: [String: ConversationRecord] = [:]
        let cursor = try ConversationRecord.fetchCursor(db)
        while let record = try cursor.next() {
            if byID.count % 500 == 0 { try checkSuspended() }
            byID[record.id] = record
        }
        return byID
    }

    /// `original`: the stored row for `c.id`, if there is one, from
    /// `storedConversations` read in the same transaction.
    ///
    /// `countingStoredFor` (the own sender) makes a new row count the events
    /// already stored for it: an open chat's newest events can be stored
    /// ahead of the replay before the conversation has a row, and the replay
    /// does not count an event that is already stored.
    private static func upsertSummary(_ db: Database, _ c: ConvoSummaryDTO, original: ConversationRecord?,
                                      resetLocalState: Bool, adoptUnread: Bool = false,
                                      countingStoredFor ownSender: String? = nil) throws -> ConversationRecord {
        if let original {
            var existing = original
            existing.title = c.title
            existing.sessionState = c.sessionState
            // parent_convo_id is immutable once known: set it only when this
            // row doesn't have one yet (a live convo_meta may have taught us
            // the linkage before /snapshot; an older server omitting the
            // field must not clear it). Never repointed.
            if existing.parentConvoID == nil, let parent = c.parentConvoID {
                existing.parentConvoID = parent
            }
            // Absent means "this server/row doesn't say", never "clear it" —
            // same discipline as parent_convo_id. Unlike parent, a PRESENT
            // value always wins: ownership legitimately moves between boxes.
            if let box = c.agentDeviceID {
                existing.agentDeviceID = box
            }
            // Same absent-never-clears rule: only a present membership array
            // replaces the stored one (a dissolved room's snapshot omits the
            // key, and the last-known chips are still the right tags).
            if let parts = c.participants {
                existing.participants = ConversationRecord.encodeParticipants(parts)
            }
            if let convos = c.participantConvos {
                existing.participantConvos = ConversationRecord.encodeParticipantConvos(convos)
            }
            if c.lastSeq > existing.lastSeq {
                existing.lastSeq = c.lastSeq
                existing.snippet = c.snippet
                // Deliberately NOT touched here: `lastMessageType` /
                // `expiredSnippet` are refreshed only when the events they
                // derive from replay through `applyOne` (M5). A `/snapshot`
                // refresh can therefore advance `snippet` to newer wire
                // content while these two columns still describe whichever
                // local event was applied last, until catch-up replays the
                // rest — a window where a conversation whose newest
                // activity is >24 h old can show a stale `"$ command"` stub
                // over the fresher snippet. This matches pre-v11 behaviour
                // exactly (the old `newestMessageSeq` also read only local
                // events), so it's not a regression, just an existing
                // exception to "the derived columns are maintained on
                // write" worth having on the record.
            }
            // Without this a snapshot refresh could advance the snippet but
            // leave the displayed "last activity" time frozen at whatever
            // journal frame was applied last (the "20h ago" row hiding
            // 4-minute-old messages). Monotonic max so a stale snapshot
            // can't roll a fresher live-frame timestamp backwards.
            if let ts = c.lastTS, ts > (existing.lastActivityTS ?? 0) {
                existing.lastActivityTS = ts
            }
            // Key presence matters (same discipline as parent/agent/participants
            // above, but the opposite polarity): a PRESENT key — even `null` —
            // is authoritative and can clear the pointer; an absent key means
            // an old journal that says nothing, so the stored pointer stands.
            if c.missionIDKnown { existing.missionID = c.missionID }
            if let count = c.missionCount { existing.missionCount = count }
            if let unread = c.unreadCount {
                existing.journalUnread = unread
                if adoptUnread { existing.unreadCount = unread }
            }
            if let system = c.system { existing.system = system }
            try existing.updateChanges(db, from: original)
            return existing
        } else {
            let record = ConversationRecord(
                id: c.id, title: c.title, sessionState: c.sessionState,
                lastSeq: c.lastSeq, snippet: c.snippet, createdAt: c.createdAt,
                lastActivityTS: c.lastTS, muted: false, hidden: false,
                readUpToSeq: resetLocalState ? c.lastSeq : 0,
                unreadCount: adoptUnread ? (c.unreadCount ?? 0) : 0, parentConvoID: c.parentConvoID,
                agentDeviceID: c.agentDeviceID,
                participants: c.participants.flatMap(ConversationRecord.encodeParticipants),
                missionID: c.missionID, missionCount: c.missionCount,
                participantConvos: c.participantConvos.flatMap(ConversationRecord.encodeParticipantConvos),
                // A new row takes the snapshot's word, so a fresh device
                // never flashes an archived conversation in the list. An
                // existing row's archive state is the archive feed's alone
                // (`ArchiveSync`): a snapshot fetched before an Archive the
                // user just tapped would otherwise put the row back.
                archivedAt: c.archivedAt,
                system: c.system,
                journalUnread: c.unreadCount
            )
            var marked = record
            if let ownSender {
                marked.unreadCount = try Self.recountUnread(db, convoID: c.id, after: marked.readUpToSeq,
                                                           ownSender: ownSender)
            }
            try Self.takePendingUnreadMark(db, into: &marked)
            try marked.insert(db)
            return marked
        }
    }

    // MARK: Journal apply

    /// Test-only failure injection: when set and it returns `true` for a
    /// given seq, `applyJournal` throws instead of writing, simulating a
    /// disk-full / SQLite I/O error without needing a real failing backend.
    /// Checked at the very top of `applyJournal`, before the transaction
    /// opens, so nothing is written and the cursor is left untouched — the
    /// same shape a real write failure takes. Internal (not public):
    /// production code never sets this; only `@testable import` test targets
    /// can reach it.
    var failApplyForTesting: ((Int64) -> Bool)?

    @discardableResult
    public func applyJournal(_ event: JournalEvent, now: Date = Date()) throws -> Bool {
        if failApplyForTesting?(event.seq) == true {
            throw JournalStoreTestError.simulatedWriteFailure
        }
        return try metrics.measureWrite("applyJournal", on: db) { db in
            try self.applyOne(db, event, now: now)
        }
    }

    /// Catch-up replay fast path: applies a whole run of frames in ONE
    /// transaction. `applyJournal` per frame means one fsync'd commit per
    /// frame — and, worse, one `ValueObservation` re-fire per frame, so
    /// every subscriber (the full chat-list query, the open conversation's
    /// entire event list) re-fetches per replayed row: O(backlog × history)
    /// during catch-up, which is why loading history after an offline
    /// stretch visibly crawled. Batching collapses that to one commit and one
    /// observation fire per batch.
    ///
    /// All-or-nothing: any thrown write rolls back the whole batch, leaving
    /// the cursor at its pre-batch value — the same "cursor never advances
    /// past a failed write" shape as the single-frame path, coarser by at
    /// most one batch (the engine salvages the prefix one-by-one on
    /// failure; see `applyReplayBatch`). Returns the events actually
    /// applied (duplicates with seq <= cursor are skipped, exactly as in
    /// `applyJournal`), in order, so the caller can run per-event side
    /// effects (search indexing, media-send confirmation) for real writes
    /// only.
    public func applyJournalBatch(_ events: [JournalEvent], now: Date = Date()) throws -> [JournalEvent] {
        guard !events.isEmpty else { return [] }
        if let fail = failApplyForTesting, events.contains(where: { fail($0.seq) }) {
            throw JournalStoreTestError.simulatedWriteFailure
        }
        return try metrics.measureWrite("applyJournalBatch", on: db) { db in
            var applied: [JournalEvent] = []
            applied.reserveCapacity(events.count)
            for event in events {
                try self.throwIfSuspended()
                if try self.applyOne(db, event, now: now) { applied.append(event) }
            }
            return applied
        }
    }

    /// Whether `seq` is an own row known to come from another of the user's
    /// devices, so it confirms no send of this one. False for a row that
    /// named no device, which is matched by its text.
    public func isOwnRowFromAnotherDevice(seq: Int64) -> Bool {
        otherDeviceSeqs.withLock { $0.contains(seq) }
    }

    /// Remembers `event` if it is an own row from another device. Called
    /// before the row is written, so a reader that sees the row finds it
    /// noted.
    private func noteSenderDevice(of event: JournalEvent) {
        guard event.sender == ownSender, event.type == JournalEventType.text,
              let ownDeviceID, let device = event.senderDeviceID, device != ownDeviceID else { return }
        _ = otherDeviceSeqs.withLock { $0.insert(event.seq) }
    }

    /// Shared per-event apply body, called inside a `db.write`
    /// transaction by both `applyJournal` (own transaction per event) and
    /// `applyJournalBatch` (one transaction for the run). Returns `false`
    /// for a duplicate (seq <= cursor) without writing anything.
    private func applyOne(_ db: Database, _ event: JournalEvent, now: Date) throws -> Bool {
            let current = try Int64.fetchOne(db, sql: "SELECT value FROM meta WHERE key = 'cursor'") ?? 0
            guard event.seq > current else { return false }
            noteSenderDevice(of: event)
            // Stored tombstoned when it is already past a cutoff — see
            // `tombstonedForStorage`. Everything below reads `stored`, so the
            // conversation's snippet and columns describe what is on disk.
            let stored = Self.tombstonedForStorage(event, now: now)
            // Already stored when an open chat's newest events were fetched
            // ahead of the replay (`insertHistory`), which counted it as
            // unread then: it must not be counted twice.
            let alreadyStored = try Bool.fetchOne(
                db.cachedStatement(sql: "SELECT EXISTS(SELECT 1 FROM event WHERE seq = ?)"),
                arguments: [event.seq]) ?? false
            try EventRecord(stored).save(db)
            if let entry = SummaryEntryRecord(event: event) {
                try entry.insert(db, onConflict: .ignore)
            }

            // Written back with `updateChanges`, not `save`: a full-row
            // UPDATE marks every column changed, so observations of columns
            // this event never touched (the session-state map reads the
            // whole table) would re-fetch on every frame.
            let original = try ConversationRecord.fetchOne(db, key: event.convoID)
            var convo = original ?? ConversationRecord(
                id: event.convoID, title: "", sessionState: "running", lastSeq: 0,
                snippet: "", createdAt: Int64(event.ts.timeIntervalSince1970 * 1000),
                lastActivityTS: nil, muted: false, hidden: false, readUpToSeq: 0,
                unreadCount: 0, parentConvoID: nil)

            convo.lastSeq = max(convo.lastSeq, event.seq)
            // Only real message traffic counts as "activity" for the chat
            // list's timestamp. Bumping it for every frame meant merely
            // OPENING a conversation stamped it "now": markAsRead sends a
            // read_marker op, the server echoes it as a journal row with a
            // fresh ts, and the list showed phantom aliveness. (lastSeq
            // still tracks every frame — it mirrors the server's last_seq,
            // which drives snapshot ordering.)
            if JournalEventType.messageTypes.contains(event.type) {
                convo.lastActivityTS = Int64(event.ts.timeIntervalSince1970 * 1000)
            }

            let payload = stored.payload
            if event.type == JournalEventType.convoMeta {
                // Live title updates (and the title of a conversation that
                // first appears over the socket, e.g. one the bridge just
                // created). Without this branch, titles only ever came from
                // /snapshot, so newly-created convos rendered blank until a
                // reconnect. Empty titles are ignored so a stray meta frame
                // can't wipe a good title.
                if let title = payload["title"] as? String, !title.isEmpty {
                    convo.title = title
                }
                // Learn the parent linkage the moment a child is created —
                // the bridge always fans out a convo_meta (even titleless)
                // carrying parent_convo_id, so live clients link the child
                // to its parent without waiting for /snapshot. Immutable:
                // set once, never repointed, never cleared by a later meta
                // that omits the field.
                if convo.parentConvoID == nil,
                   let parent = payload["parent_convo_id"] as? String, !parent.isEmpty {
                    convo.parentConvoID = parent
                }
                // Which box owns this conversation, learned live so a
                // brand-new convo chips immediately. Re-pointed freely: a
                // session resumed on another box changes owner.
                if let box = (payload["agent_device_id"] as? NSNumber)?.int64Value {
                    convo.agentDeviceID = box
                }
                // Room membership, learned live so a room re-chips the
                // moment an agent joins or leaves (the journal fans a
                // membership-only convo_meta). Present replaces wholesale;
                // absent (a plain rename meta) leaves the stored set alone.
                if let parts = payload["participants"] as? [NSNumber] {
                    convo.participants = ConversationRecord.encodeParticipants(parts.map(\.int64Value))
                }
                // The room's participant conversations ride on the same
                // membership metas. Present replaces; absent leaves it.
                if let convos = payload["participant_convos"] as? [String] {
                    convo.participantConvos = ConversationRecord.encodeParticipantConvos(convos)
                }
            } else if event.type == JournalEventType.sessionStatus {
                if let state = payload["state"] as? String { convo.sessionState = state }
            } else if event.type == JournalEventType.readMarker {
                // All read_markers are the user's own (other devices included).
                let upTo = (payload["up_to_seq"] as? NSNumber)?.int64Value ?? 0
                convo.readUpToSeq = max(convo.readUpToSeq, upTo)
                convo.unreadCount = try Self.recountUnread(db, convoID: convo.id,
                                                           after: convo.readUpToSeq, ownSender: ownSender)
            } else if JournalEventType.messageTypes.contains(event.type) {
                // `convo.snippet` is computed from the ORIGINAL wire payload,
                // never the stored (possibly tombstoned) one: a message that
                // expires later keeps its `conversation.snippet` exactly as
                // written — the purge no longer rewrites it (Step 6) — and
                // relies on `applyReadTimeSnippetTTL` to hide it at read
                // time for the one type that TTL covers (`tool_output`). A
                // message that arrives ALREADY past its cutoff must behave
                // identically (in-place-expiry parity), not freeze whatever
                // placeholder shape `Self.snippet`'s default case produces
                // for a type it has no case for — round 1 fixed this for
                // `tool_output` only; Bugbot (PR #212) found the same bug
                // for `diff`, which has no read-time override at all, so an
                // old diff read the literal `"[diff]"` forever.
                convo.snippet = Self.snippet(type: event.type, payload: event.payload)
                // These two columns DO come from the stored payload — they
                // describe what's actually on disk, which is what the
                // tool-output read-time TTL (`applyReadTimeSnippetTTL`)
                // needs to reproduce the tombstone shape at read time.
                convo.lastMessageType = event.type
                convo.expiredSnippet = Self.expiredSnippet(type: event.type, payload: payload)
                // A silent event is shown and never counted (protocol
                // "Silent events"); `recountUnread` leaves it out too.
                if !alreadyStored, event.sender != ownSender, event.seq > convo.readUpToSeq,
                   !JournalEventType.isSilent(payload: event.payload) {
                    convo.unreadCount += 1
                }
                // A message brings an archived conversation back, as the
                // journal does in the same transaction (protocol "Archived
                // conversations"), so a missed `archive` frame loses
                // nothing. Only one newer than the archive: a replayed
                // older message must not undo it. Sub-chats are left as
                // they are.
                if convo.parentConvoID == nil, let archivedAt = convo.archivedAt,
                   Int64(event.ts.timeIntervalSince1970 * 1000) > archivedAt {
                    convo.archivedAt = nil
                    convo.historyPurgedAt = nil
                }
            }
            if let original {
                try convo.updateChanges(db, from: original)
            } else {
                // Events stored ahead of the replay before this row existed
                // were never counted (`insertHistory` counts only for a row
                // that is there), and are not counted as the replay brings
                // them: count what is stored, this event included.
                convo.unreadCount = try Self.recountUnread(db, convoID: convo.id,
                                                           after: convo.readUpToSeq, ownSender: ownSender)
                try Self.takePendingUnreadMark(db, into: &convo)
                try convo.insert(db)
            }
            try Self.setCursor(db, event.seq)
            // Delivery confirmation for the offline outbox, in the SAME
            // transaction as the row insert: an own-text frame is a queued
            // send landing (body-match is the only signal — the server
            // strips idem_key from broadcast rows). Doing it here rather
            // than as a follow-up write means the confirming row and its
            // outbox delete commit or fail together, so a relaunch can
            // never show a durable duplicate echo beside the delivered
            // message.
            // Skip the journal's flagged fallback mirror of an item marker
            // (spec 2026-09-08, "Old-client fallback"): it is a synthetic
            // echo of a card the user never typed into the composer, so a
            // coincidental body match must not confirm an unrelated queued
            // outbox row. Skip a row another of the user's devices sent too:
            // the same words from there say nothing about this send.
            // Not when the same event already confirmed one as history.
            let confirmedAsHistory = alreadyStored && historyConfirmedSeqs.withLock { $0.contains(event.seq) }
            if !confirmedAsHistory, event.sender == ownSender, event.type == JournalEventType.text,
               payload["fallback_for"] == nil,
               !isOwnRowFromAnotherDevice(seq: event.seq),
               let body = payload["body"] as? String {
                try Self.outboxDeleteFirstMatching(db, convoID: event.convoID, body: body)
            }
            // The same for a queued attachment: its own file or image event
            // names the upload it sent, which is an exact match.
            if event.sender == ownSender,
               event.type == JournalEventType.file || event.type == JournalEventType.image,
               let blobRef = payload["blob_ref"] as? String {
                try Self.mediaOutboxConfirm(db, convoID: event.convoID, blobRef: blobRef)
            }
            return true
    }

    /// Unread = message rows from someone else above the read marker, less
    /// the silent ones (`JournalEventType.isSilent`). The payload column is
    /// a blob, which SQLite's JSON functions cannot read as text, so the
    /// few rows that mention the flag at all are decoded and checked here.
    static func recountUnread(_ db: Database, convoID: String, after seq: Int64, ownSender: String) throws -> Int {
        let placeholders = JournalEventType.messageTypes.map { _ in "?" }.joined(separator: ",")
        var arguments: [DatabaseValueConvertible] = [convoID, seq]
        arguments.append(contentsOf: Array(JournalEventType.messageTypes))
        arguments.append(ownSender)
        let filter = "convo_id = ? AND seq > ? AND type IN (\(placeholders)) AND sender != ?"
        let total = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM event WHERE \(filter)",
                                     arguments: StatementArguments(arguments)) ?? 0
        let flagged = try EventRecord.fetchAll(db, sql: """
            SELECT * FROM event WHERE \(filter) AND instr(CAST(payload AS TEXT), '"silent"') > 0
            """, arguments: StatementArguments(arguments))
        let silent = flagged.filter { JournalEventType.isSilent(payload: $0.journalEvent.payload) }.count
        return max(0, total - silent)
    }

    /// Mirrors the server's snippetOf (src/journal.js).
    static func snippet(type: String, payload: [String: Any]) -> String {
        switch type {
        case JournalEventType.text:
            return String((payload["body"] as? String ?? "").prefix(120))
        case JournalEventType.prompt:
            return "? " + String((payload["question"] as? String ?? "").prefix(110))
        case JournalEventType.permissionRequest:
            // The agent-chat consent card carries no `description`, so the
            // generic branch produced a bare "permission: " in the chat list
            // — and disagreed with the server, whose snippetOf returns this
            // string for the same event. A snapshot and a live frame must
            // not render the same row two different ways.
            if payload["kind"] as? String == "agent_chat" { return "🤝 Agent chat request" }
            // The agent-spawn card is the same shape from the other side —
            // no `description` either, and the server gives it its own line.
            if payload["kind"] as? String == "agent_spawn" { return "🤝 Agent spawn request" }
            // The person-to-person cards, byte-exact with the server too.
            switch payload["kind"] as? String {
            case "contact_request": return "🤝 Contact request"
            case "mission_share": return "🤝 Mission share request"
            case "person_room": return "🤝 Room with another person"
            case "session_share": return "🤝 Session share request"
            default: break
            }
            return "permission: " + String((payload["description"] as? String ?? "").prefix(100))
        case JournalEventType.spawnOutcome:
            // A resolution retires the card's snippet, so the chat list stops
            // advertising a settled ask. These are byte-exact mirrors of the
            // server's snippetOf strings — bare, no error-code suffix — so a
            // locally-derived snippet never disagrees with a server-minted
            // snapshot one. Deliberately NOT `SpawnOutcome.displayLine`
            // (MatronEvents), whose richer copy (" — errorCode" on failures)
            // is for the timeline row only; MatronJournal is a leaf module
            // and could not import it anyway. Pinned to the server by test.
            switch payload["outcome"] as? String ?? "" {
            case "started": return "🚀 Spawned session started"
            case "declined": return "🚫 Spawn declined"
            case "expired": return "⌛ Spawn request expired"
            case "failed": return "❌ Spawn failed"
            default: return "[\(type)]"
            }
        default:
            if let s = payload["snippet"] as? String { return String(s.prefix(120)) }
            return "[\(type)]"
        }
    }

    /// The chat-list preview a tool_output falls back to once its output is
    /// gone — the server's own `"$ <command>"` shape, capped at the same 120
    /// characters as `snippet(type:payload:)`.
    ///
    /// Returns `nil` unless the payload is a tool_output that is either a
    /// live log (the only shape the 24 h TTL applies to — see
    /// `EventTombstone`) or already tombstoned (`expired: true`, server-side
    /// or by the retention sweep). A legacy/offloaded tool_output with a
    /// durable snippet and no `live_log` keeps showing that snippet forever,
    /// which is the behaviour `testPurgeLeavesYoungAndNonLiveLogRows` pins.
    static func expiredSnippet(type: String, payload: [String: Any]) -> String? {
        guard type == JournalEventType.toolOutput,
              payload["live_log"] as? Bool == true || payload["expired"] as? Bool == true,
              let command = payload["command"] as? String, !command.isEmpty
        else { return nil }
        return String("$ \(command)".prefix(120))
    }

    /// `expiredSnippet(type:payload:)` over raw stored bytes — the form the
    /// migration and the per-conversation refresh use, where the payload
    /// comes back from SQLite as a BLOB.
    static func expiredSnippet(type: String, payloadData: Data) -> String? {
        guard let payload = (try? JSONSerialization.jsonObject(with: payloadData)) as? [String: Any]
        else { return nil }
        return expiredSnippet(type: type, payload: payload)
    }

    /// The form of `event` that actually goes to disk: a `tool_output` or
    /// `diff` that is ALREADY past one of `EventTombstone`'s cutoffs when it
    /// arrives is stored tombstoned, never in full.
    ///
    /// This is what makes the sweeps' watermarks complete. A sweep skips
    /// everything at or below its watermark, so a row older than that can
    /// only be correct if the two insert paths applied the identical rule on
    /// the way in — which is why both of them, and both sweeps, call
    /// `EventTombstone.apply` and nothing else.
    static func tombstonedForStorage(_ event: JournalEvent, now: Date) -> JournalEvent {
        guard let rewritten = EventTombstone.apply(to: event.payload, type: event.type,
                                                   ts: event.ts, now: now),
              let data = try? JSONSerialization.data(withJSONObject: rewritten)
        else { return event }
        return JournalEvent(seq: event.seq, convoID: event.convoID, ts: event.ts,
                            sender: event.sender, type: event.type, payloadData: data)
    }

    /// The newest message-type event's derived facts for `convoID`, or
    /// `(nil, nil)` when the conversation has no message-type event. One
    /// indexed lookup on `convo_id`; called only from write paths, never
    /// from a read.
    static func newestMessageColumns(_ db: Database, convoID: String) throws
        -> (type: String?, expiredSnippet: String?) {
        let placeholders = JournalEventType.messageTypes.map { _ in "?" }.joined(separator: ",")
        var arguments: [DatabaseValueConvertible] = [convoID]
        arguments.append(contentsOf: Array(JournalEventType.messageTypes))
        guard let row = try Row.fetchOne(db, sql: """
            SELECT type, payload FROM event
            WHERE convo_id = ? AND type IN (\(placeholders))
            ORDER BY seq DESC LIMIT 1
            """, arguments: StatementArguments(arguments))
        else { return (nil, nil) }
        let type: String = row["type"]
        let payloadData: Data = row["payload"]
        return (type, expiredSnippet(type: type, payloadData: payloadData))
    }

    // MARK: History

    public func insertHistory(_ events: [JournalEvent], now: Date = Date()) throws {
        try metrics.measureWrite("insertHistory", on: db) { db in
            try self.insertHistoryRows(db, events, now: now)
        }
    }

    /// `insertHistory`'s writes, for a caller already inside a transaction.
    func insertHistoryRows(_ db: Database, _ events: [JournalEvent], now: Date) throws {
        for e in events {
            try EventRecord(Self.tombstonedForStorage(e, now: now)).insert(db, onConflict: .ignore)
            if let entry = SummaryEntryRecord(event: e) {
                try entry.insert(db, onConflict: .ignore)
            }
        }
        // Delivery confirmation for the post-snapshot_required gap:
        // `applyColdSnapshot` jumps the cursor past the frames that
        // would have confirmed sends delivered just before the wipe,
        // so those frames only ever come back through history refills.
        // Without this pass the rows stayed queued forever, re-flushing
        // (idem-deduped, but ghost-echoing) on every reconnect. The
        // `journaledAtMs` guard keeps old replayed history from eating
        // a fresh queued send with the same body. The `fallback_for`
        // guard mirrors the live path above: the journal's old-client
        // mirror of an item marker is a synthetic own-sender text the
        // user never typed, so it must not confirm a queued send either
        // (Bugbot PR #185, "History path still confirms fallback texts").
        // A page names no sending device, but a row whose live frame named
        // another one is still known here, and confirms nothing.
        // The set is not part of the transaction: a rollback, here or in the
        // caller's later writes, undoes the outbox deletes, so it must take
        // back the ones this call added (and only those).
        let confirmedSeqs = historyConfirmedSeqs
        for e in events where e.sender == ownSender && e.type == JournalEventType.text
            && e.payload["fallback_for"] == nil && !isOwnRowFromAnotherDevice(seq: e.seq) {
            guard let body = e.payload["body"] as? String else { continue }
            // Fetched again (a chat opened twice): it confirmed its send the
            // first time, and must not take a second one with the same words.
            if confirmedSeqs.withLock({ $0.contains(e.seq) }) { continue }
            let confirmed = try Self.outboxDeleteFirstMatching(
                db, convoID: e.convoID, body: body,
                journaledAtMs: Int64(e.ts.timeIntervalSince1970 * 1000))
            if confirmed != nil, confirmedSeqs.withLock({ $0.insert(e.seq).inserted }) {
                let seq = e.seq
                db.afterNextTransaction(onCommit: { _ in }, onRollback: { _ in
                    _ = confirmedSeqs.withLock { $0.remove(seq) }
                })
            }
        }
        // Queued attachments are confirmed the same way, by the upload the
        // event names.
        for e in events where e.sender == ownSender
            && (e.type == JournalEventType.file || e.type == JournalEventType.image) {
            guard let blobRef = e.payload["blob_ref"] as? String else { continue }
            try Self.mediaOutboxConfirm(db, convoID: e.convoID, blobRef: blobRef,
                                        journaledAtMs: Int64(e.ts.timeIntervalSince1970 * 1000))
        }
        // Paginated rows can include unread messages (e.g. the refill
        // after a snapshot_required wipe re-fetches the newest page).
        // Live `applyJournal` counts unread incrementally; without a
        // recount here the chat list under-reports until the next
        // read_marker frame lands (bugbot "History insert skips unread").
        //
        // Backfilled rows can also become a conversation's newest
        // message-type event without moving `last_seq`, so the two TTL
        // columns are recomputed in the same pass — one indexed lookup
        // per touched conversation, exactly like the recount.
        for convoID in Set(events.map(\.convoID)) {
            try self.throwIfSuspended()
            guard let original = try ConversationRecord.fetchOne(db, key: convoID) else { continue }
            var convo = original
            convo.unreadCount = try Self.recountUnread(db, convoID: convoID,
                                                       after: convo.readUpToSeq, ownSender: ownSender)
            let columns = try Self.newestMessageColumns(db, convoID: convoID)
            convo.lastMessageType = columns.type
            convo.expiredSnippet = columns.expiredSnippet
            try convo.updateChanges(db, from: original)
        }
    }

    // MARK: Reads

    /// `now` is injectable for tests only; production callers take the
    /// default so every read reflects the wall clock at call time.
    public func conversations(now: Date = Date()) throws -> [ConversationRecord] {
        try db.read { db in try Self.chatList(db, now: now) }
    }

    /// The chat list as stored: every visible top-level conversation, most
    /// recently active first. The one query behind `conversations(now:)`,
    /// `conversationsStream()` and the equivalence tests that hold
    /// `ConversationIndex` to it.
    static func chatListRecords(_ db: Database) throws -> [ConversationRecord] {
        try ConversationRecord
            .filter(Column("archived_at") == nil)
            // Subagent children never appear in the main chat list — they
            // are reachable only through their parent's running-subagent
            // strip (spec §2). `IS NULL` also matches a device that hasn't
            // yet learned the linkage (parent_convo_id still NULL), which
            // is correct: an unlinked row is treated as top-level.
            .filter(Column("parent_convo_id") == nil)
            // Ordered by `last_activity_ts` (bumped only for message
            // traffic, see `applyJournal`) rather than `last_seq` alone
            // (bumped for every frame incl. read_marker/session_status)
            // so a bookkeeping frame from another device can't float a
            // stale chat to the top. `last_seq` is only a tiebreak
            // (e.g. rows sharing a null `last_activity_ts`); SQLite
            // sorts NULL last under DESC, so rows that never got an
            // activity timestamp fall to the bottom on their own. Rows
            // equal on both come out in rowid order (the scan order, kept
            // by SQLite's sorter), which `ConversationIndex` reproduces.
            .order(Column("last_activity_ts").desc, Column("last_seq").desc)
            .fetchAll(db)
    }

    /// `chatListRecords` with the read-time tool-output TTL applied at
    /// `now`: the value the chat list shows.
    static func chatList(_ db: Database, now: Date) throws -> [ConversationRecord] {
        try chatListRecords(db).map { applyReadTimeSnippetTTL($0, now: now) }
    }

    /// A synchronous `db.read` hopped off the caller's actor, for the
    /// `async` reads main-actor callers await.
    ///
    /// Deliberately NOT GRDB's own `async read` / `asyncRead`: in GRDB 6.29
    /// that path runs `endReadOnly()` from a `defer` even when
    /// `beginReadOnly()` threw, so an unreadable database (the CI test hosts
    /// hit "disk I/O error in PRAGMA query_only = 1" once the test run has
    /// torn the store's directory down under the app) trips GRDB's
    /// "unbalanced endReadOnly()" assertion and kills the process instead of
    /// throwing. The synchronous read propagates that error like every other
    /// store call. The hop costs one cooperative-pool thread for the length
    /// of the read, which waits behind any write on a `DatabaseQueue` and
    /// runs beside it on a `DatabasePool`'s reader: the wait these callers
    /// are keeping off the main thread.
    func readOffCaller<T: Sendable>(_ body: @escaping @Sendable (Database) throws -> T) async throws -> T {
        let reader: any DatabaseReader = db
        return try await Task.detached(priority: .utility) {
            try reader.read(body)
        }.value
    }

    /// Row counts for the Settings › Storage section.
    ///
    /// Two `COUNT(*)`s in a single `db.read`. SQLite counts over the
    /// smallest available covering index — after v11 that's `event_type_ts`
    /// for `event` — so this is a single fast index-only scan, not a table
    /// scan: measured at 3.4 ms warm on a 400k-row mirror with this index
    /// set, not a connection held for any real duration. Still on-demand
    /// only, never on the launch path — the two counts are a spec
    /// requirement (§3.6) with no reason to pay them before Settings is
    /// opened — and the section shows a spinner until it returns.
    public func rowCounts() throws -> (events: Int, conversations: Int) {
        try db.read { db in
            (try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM event") ?? 0,
             try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM conversation") ?? 0)
        }
    }

    /// A parent's subagent children, in creation order. Includes both
    /// running and finished children (`sessionState`) so callers filter —
    /// the running-subagent strip shows only `running`, the switcher menu
    /// lists all active ones. Nesting recurses naturally: a child's own
    /// children are just rows whose `parent_convo_id` is that child's id,
    /// so this works at any depth with no special casing.
    public func children(of parentConvoID: String) throws -> [ConversationRecord] {
        try db.read { db in try Self.childRecords(db, of: parentConvoID) }
    }

    /// The query behind `children(of:)` and `childrenStream(of:)`.
    static func childRecords(_ db: Database, of parentConvoID: String) throws -> [ConversationRecord] {
        try ConversationRecord
            .filter(Column("parent_convo_id") == parentConvoID)
            .order(Column("created_at").asc, Column("id").asc)
            .fetchAll(db)
    }

    /// The parent conversation id of `convoID`, or `nil` for a top-level
    /// conversation (or one whose linkage isn't known yet). Lets the sync
    /// engine keep subagent children out of live auto-navigation and any
    /// unread/notification surface without the caller reaching into the
    /// record shape.
    public func parentConvoID(of convoID: String) throws -> String? {
        try db.read { db in
            try String.fetchOne(db, sql: "SELECT parent_convo_id FROM conversation WHERE id = ?",
                                arguments: [convoID])
        }
    }

    /// Read-time mirror of the tool-output tombstone, applied WITHOUT a
    /// write and WITHOUT reading `event`.
    ///
    /// An app left running past the 24 h tool-output TTL (docs/protocol.md
    /// Retention) must stop surfacing an expired `live_log` snippet in the
    /// conversation list the next time it is read, exactly as
    /// `JournalTimelineMapper` already hides it in the open thread. Before
    /// v11 that answer came from a `MAX(seq)` sub-query plus an event fetch
    /// per stale conversation — ~0.4 s for 526 stale conversations on the
    /// Mac copy, and, worse, it made the whole chat-list observation track
    /// the `event` table, so every applied frame re-ran the entire list
    /// fetch. Both facts now live on the conversation row, maintained on
    /// write (`applyOne`, `insertHistory`, and the sweeps).
    static func applyReadTimeSnippetTTL(_ record: ConversationRecord,
                                        now: Date) -> ConversationRecord {
        guard record.lastMessageType == JournalEventType.toolOutput,
              let expiredSnippet = record.expiredSnippet,
              let activityTS = record.lastActivityTS
        else { return record }
        let cutoff = Int64(now.timeIntervalSince1970 * 1000) - Int64(EventTombstone.toolLogTTL * 1000)
        guard activityTS <= cutoff else { return record }
        var expired = record
        expired.snippet = expiredSnippet
        return expired
    }

    public func events(convoID: String) throws -> [JournalEvent] {
        try db.read { db in
            try EventRecord
                .filter(Column("convo_id") == convoID)
                .order(Column("seq"))
                .fetchAll(db)
                .map(\.journalEvent)
        }
    }

    /// The consent cards (`permission_request`) and spawn outcomes
    /// (`spawn_outcome`) of one conversation, oldest first — what item
    /// detail needs to draw a consent item's card and settle its state.
    /// Reads the full local history, like `attachmentEvents`:
    /// a card can be much older than the timeline's window. Live, so a card
    /// that syncs after the item was opened still reaches it. Served from
    /// the change feed (`convoEventsFeedStream`): a commit in another
    /// conversation reads nothing.
    public func consentEventsStream(convoID: String) -> AsyncStream<[JournalEvent]> {
        convoEventsFeedStream(convoID: convoID, query: Self.consentEventsQuery)
    }

    /// `queued_release` cards (`prompt`) and their releases
    /// (`prompt_reply`) for one conversation, oldest first, live — the item
    /// thread's queued-reply state (`ItemQueuedReplies`). The LIKE is a cheap
    /// prefilter over the JSON blob (CAST first: SQLite's LIKE isn't defined
    /// over blobs); the payload's `kind` is checked properly in Swift.
    /// Sorted here rather than by SQL: an ORDER BY seq makes SQLite prefer
    /// the convo_id-only index (rowid order, no sort) and walk the whole
    /// conversation, where `event_convo_type` seeks straight to its few
    /// prompts — and this re-runs on every event write.
    ///
    /// Served from the change feed (`convoEventsFeedStream`): a commit in
    /// another conversation reads nothing, and one in this conversation
    /// reads only the seqs it wrote.
    public func queuedReleaseEventsStream(convoID: String) -> AsyncStream<[JournalEvent]> {
        convoEventsFeedStream(convoID: convoID, query: Self.queuedReleaseEventsQuery)
    }

    static let queuedReleaseEventsQuery = ConvoEventsQuery(
        condition: "type IN ('prompt', 'prompt_reply') AND CAST(payload AS TEXT) LIKE '%queued_release%'",
        name: "queuedReleaseEventsStream")

    static let consentEventsQuery = ConvoEventsQuery(
        condition: "type IN ('\(JournalEventType.permissionRequest)', '\(JournalEventType.spawnOutcome)')",
        name: "consentEventsStream")

    /// `image`/`file` events for one conversation, newest first — the
    /// media & links browser's Media and Files tabs. Reads the full local
    /// history: the timeline's 120-row window cannot see older attachments.
    public func attachmentEvents(convoID: String) throws -> [JournalEvent] {
        try db.read { db in
            try EventRecord
                .filter(Column("convo_id") == convoID)
                .filter([JournalEventType.image, JournalEventType.file].contains(Column("type")))
                .order(Column("seq").desc)
                .fetchAll(db)
                .map(\.journalEvent)
        }
    }

    /// `text` events that plausibly contain a URL, newest first — a cheap
    /// SQL prefilter; precise extraction happens in Swift (`LinkExtractor`).
    /// `payload` is a JSON BLOB, so CAST to TEXT before LIKE (SQLite's LIKE
    /// is not defined over blobs).
    public func linkCandidateEvents(convoID: String) throws -> [JournalEvent] {
        try db.read { db in
            try EventRecord
                .fetchAll(db, sql: """
                    SELECT * FROM event
                    WHERE convo_id = ? AND type = 'text'
                      AND CAST(payload AS TEXT) LIKE '%http%'
                    ORDER BY seq DESC
                    """, arguments: [convoID])
                .map(\.journalEvent)
        }
    }

    /// TOC entries for one conversation, newest first — the summary rail's
    /// one-shot read.
    public func summaryEntries(convoID: String) throws -> [SummaryEntryRecord] {
        try db.read { db in
            try SummaryEntryRecord
                .filter(Column("convo_id") == convoID)
                .order(Column("seq").desc)
                .fetchAll(db)
        }
    }

    /// Whether a conversation row already exists. Used by the sync engine to
    /// tell a brand-new conversation (its first-ever frame) apart from a
    /// later frame on an existing one, so it can surface only the former.
    /// Creates a placeholder conversation row if none exists. The New Chat
    /// flow navigates by the convo_id a `start` RPC returned, which can
    /// land before the conversation's first journal frame — the target row
    /// must exist for list selection to hold. The real convo_meta /
    /// snapshot refresh overwrites the placeholder; an existing row is
    /// never touched.
    public func ensureConversation(id: String, title: String, now: Date = Date()) throws {
        try metrics.measureWrite("ensureConversation", on: db) { db in
            guard try ConversationRecord.fetchOne(db, key: id) == nil else { return }
            let ms = Int64(now.timeIntervalSince1970 * 1000)
            var record = ConversationRecord(
                id: id, title: title, sessionState: "running",
                lastSeq: 0, snippet: "", createdAt: ms,
                lastActivityTS: ms, muted: false, hidden: false,
                readUpToSeq: 0, unreadCount: 0, parentConvoID: nil
            )
            try Self.takePendingUnreadMark(db, into: &record)
            try record.insert(db)
        }
    }

    // MARK: Agent roster

    /// Mirrors `GET /snapshot`'s `agents` list. Wholesale replace so a box
    /// revoked server-side stops resolving here too. An EMPTY list is
    /// ignored: a server predating the field sends nothing, and wiping the
    /// roster would silently drop every chip.
    public func replaceAgents(_ agents: [AgentDTO]) throws {
        guard !agents.isEmpty else { return }
        try metrics.measureWrite("replaceAgents", on: db) { db in
            // A server predating tags never sends `tag_char` at all
            // (`tagCharKnown == false`) — its nil means "unknown", not
            // "cleared", so the standing local tag survives the replace.
            // Without this, every snapshot from a pre-tag journal would
            // wipe the letters `seedAgentTagChars` carried over from the
            // legacy UserDefaults migration. A tag-aware server's explicit
            // null is authoritative and clears, as before.
            let standing = try Self.agentTagCharMap(db)
            try db.execute(sql: "DELETE FROM agent")
            for a in agents {
                let tag = a.tagCharKnown ? a.tagChar : standing[a.id]
                try db.execute(sql: "INSERT INTO agent(id, name, tag_char) VALUES(?, ?, ?)",
                               arguments: [a.id, a.name, tag])
            }
        }
    }

    /// Migration aid for pre-sync letter overrides: writes `letters` into
    /// UNTAGGED roster rows only. A journal-held tag always wins (it is
    /// newer by construction — the legacy store stopped taking writes when
    /// tags moved to the journal), and ids the mirror doesn't know are
    /// skipped rather than becoming phantom rows without names.
    public func seedAgentTagChars(_ letters: [Int64: String]) throws {
        guard !letters.isEmpty else { return }
        try metrics.measureWrite("seedAgentTagChars", on: db) { db in
            for (id, letter) in letters {
                try db.execute(sql: "UPDATE agent SET tag_char = ? WHERE id = ? AND tag_char IS NULL",
                               arguments: [letter, id])
            }
        }
    }

    /// Applies one live `device_meta` frame. Upsert, not update: the frame
    /// may name a box this device has not snapshotted yet. The name half
    /// always applies. The tag half follows the same key-presence rule as
    /// `replaceAgents`: a tag-aware server sends the device's full current
    /// meta, so its `tag_char` — value OR explicit null — is authoritative,
    /// but a server predating tags sends no key at all (`tagCharKnown ==
    /// false`) and its nil means "unknown", not "cleared". Overwriting on
    /// that frame let a plain rename wipe a letter `seedAgentTagChars`
    /// carried over from the legacy UserDefaults migration — a local tag
    /// the snapshot path already protects.
    public func applyDeviceMeta(id: Int64, name: String, tagChar: String?,
                                tagCharKnown: Bool = true) throws {
        try metrics.measureWrite("applyDeviceMeta", on: db) { db in
            try db.execute(
                sql: """
                    INSERT INTO agent(id, name, tag_char) VALUES(?, ?, ?)
                    ON CONFLICT(id) DO UPDATE SET
                        name = excluded.name,
                        tag_char = CASE WHEN ? THEN excluded.tag_char ELSE agent.tag_char END
                    """,
                arguments: [id, name, tagChar, tagCharKnown])
        }
    }

    /// id → name for every known box. The chat list joins against this to
    /// label rows, and its COUNT is the "does this user have ≥2 boxes" gate.
    public func agentNames() throws -> [Int64: String] {
        try db.read(Self.agentNameMap)
    }

    private static func agentNameMap(_ db: Database) throws -> [Int64: String] {
        let rows = try Row.fetchAll(db, sql: "SELECT id, name FROM agent")
        return Dictionary(uniqueKeysWithValues: rows.map { ($0["id"] as Int64, $0["name"] as String) })
    }

    /// id → tag character for every box that has one. The journal-held
    /// override map `SessionTag.boxLetters` applies after derivation —
    /// boxes without a row here get the automatic letter.
    public func agentTagChars() throws -> [Int64: String] {
        try db.read(Self.agentTagCharMap)
    }

    private static func agentTagCharMap(_ db: Database) throws -> [Int64: String] {
        let rows = try Row.fetchAll(db, sql: "SELECT id, tag_char FROM agent WHERE tag_char IS NOT NULL")
        return Dictionary(uniqueKeysWithValues: rows.map { ($0["id"] as Int64, $0["tag_char"] as String) })
    }

    /// One conversation by id, or nil when this device has never seen it.
    /// The store has `conversations()` (whole list, list-filtered) and
    /// `conversationExists(_:)` (a bare bool) but nothing that hands back a
    /// single row — which the box-name resolver needs.
    public func conversation(id: String) throws -> ConversationRecord? {
        try db.read { db in
            try ConversationRecord.fetchOne(db, key: id)
        }
    }

    public func conversationExists(_ convoID: String) throws -> Bool {
        try db.read { db in
            try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM conversation WHERE id = ?)",
                              arguments: [convoID]) ?? false
        }
    }

    public func minSeq(convoID: String) throws -> Int64? {
        try db.read { db in
            try Int64.fetchOne(db, sql: "SELECT MIN(seq) FROM event WHERE convo_id = ?", arguments: [convoID])
        }
    }

    public func maxSeq(convoID: String) throws -> Int64? {
        try db.read { db in
            try Int64.fetchOne(db, sql: "SELECT MAX(seq) FROM event WHERE convo_id = ?", arguments: [convoID])
        }
    }

    /// Seq of the newest message the user themself sent in `convoID` — a
    /// `text`, `image` or `file` row from `ownSender` — or nil when they
    /// never wrote there. The chat view's "jump to my last message"
    /// control lands on it. Skips the journal's `fallback_for`
    /// text mirrors of item markers: those carry the user's sender but
    /// were never typed, and `JournalTimelineMapper` drops them, so
    /// landing on one would target a row the transcript does not render.
    /// The mirror check reads the payload in Swift rather than via
    /// `json_extract` — the column is a blob, and SQLite's JSON functions
    /// treat a blob argument as JSONB, not text — so the scan walks own
    /// rows newest-first in batches until it finds a real message or
    /// runs out (CodeRabbit, PR #202: a fixed cut-off could be exhausted
    /// by mirrors alone).
    public func newestOwnMessageSeq(convoID: String) throws -> Int64? {
        try db.read { db in
            var before: Int64?
            while true {
                var query = EventRecord
                    .filter(Column("convo_id") == convoID
                            && Column("sender") == ownSender
                            && Self.ownMessageTypes.contains(Column("type")))
                if let before { query = query.filter(Column("seq") < before) }
                let batch = try query
                    .order(Column("seq").desc)
                    .limit(Self.ownMessageScanBatch)
                    .fetchAll(db)
                if let hit = batch.first(where: { $0.journalEvent.payload["fallback_for"] == nil }) {
                    return hit.seq
                }
                guard batch.count == Self.ownMessageScanBatch, let last = batch.last else { return nil }
                before = last.seq
            }
        }
    }

    /// The user's own messages in `convoID`, newest first, at most `limit`
    /// — the Coordinator's "Your requests" list. Same
    /// row rule as `newestOwnMessageSeq`: `text`/`image`/`file` from
    /// `ownSender`, skipping `fallback_for` item mirrors (and, here, rows
    /// with nothing to show). A voice note shows its transcription (see
    /// `voiceNoteWords`). Scans newest-first in batches so skipped rows
    /// never eat the limit.
    public func ownMessages(convoID: String, limit: Int) throws -> [OwnMessageSummary] {
        guard limit > 0 else { return [] }
        return try db.read { db in
            var found: [OwnMessageSummary] = []
            var before: Int64?
            while found.count < limit {
                var query = EventRecord
                    .filter(Column("convo_id") == convoID
                            && Column("sender") == ownSender
                            && Self.ownMessageTypes.contains(Column("type")))
                if let before { query = query.filter(Column("seq") < before) }
                let batch = try query
                    .order(Column("seq").desc)
                    .limit(Self.ownMessageScanBatch)
                    .fetchAll(db)
                for record in batch {
                    guard let summary = try ownMessageSummary(record.journalEvent, db: db) else { continue }
                    found.append(summary)
                    if found.count == limit { break }
                }
                guard batch.count == Self.ownMessageScanBatch, let last = batch.last else { break }
                before = last.seq
            }
            return found
        }
    }

    /// A list row for one own event, or nil for an item mirror or a row
    /// with no text: a text's body, else an attachment's caption, else a
    /// voice note's words, else its file name.
    private func ownMessageSummary(_ event: JournalEvent, db: Database) throws -> OwnMessageSummary? {
        let payload = event.payload
        guard payload["fallback_for"] == nil else { return nil }
        func firstNonBlank(_ candidates: [String?]) -> String? {
            candidates.lazy
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty }
        }
        let text: String?
        if event.type == JournalEventType.text {
            text = firstNonBlank([payload["body"] as? String])
        } else if let caption = firstNonBlank([payload["caption"] as? String]) {
            text = caption
        } else if (payload["content_type"] as? String)?.hasPrefix("audio/") == true {
            text = try voiceNoteWords(after: event, db: db) ?? "Voice note"
        } else {
            text = firstNonBlank([payload["name"] as? String])
        }
        guard let text else { return nil }
        return OwnMessageSummary(seq: event.seq, date: event.ts, text: text)
    }

    /// The agent's replies to the user's message `seq`, oldest first: a
    /// reply whose `turn_causes` names that message, a reply relayed for it
    /// (`relayed_for` names it: an answer another session sent back to a
    /// room, which a room message's turn passed on), or an untagged reply
    /// (from an older bridge) that follows it before any bridge notice or
    /// the user's next message. Looks at the next `answerScanLimit` events.
    public func answers(convoID: String, toSeq seq: Int64, limit: Int) throws -> [AskAnswer] {
        guard limit > 0 else { return [] }
        let ref = "\(convoID):\(seq)"
        return try db.read { db in
            var found: [AskAnswer] = []
            var contiguous = true
            var after = seq
            var scanned = 0
            while scanned < Self.answerScanLimit, found.count < limit {
                let batch = try EventRecord
                    .filter(Column("convo_id") == convoID && Column("seq") > after)
                    .order(Column("seq"))
                    .limit(Self.answerScanBatch)
                    .fetchAll(db)
                for record in batch {
                    guard record.type == JournalEventType.text || Self.ownMessageTypes.contains(record.type) else { continue }
                    let event = record.journalEvent
                    let payload = event.payload
                    // An item card's text mirror is never shown or typed.
                    if payload["fallback_for"] != nil { continue }
                    if record.sender == ownSender {
                        contiguous = false
                        continue
                    }
                    guard record.type == JournalEventType.text else { continue }
                    if let notice = payload["notice"] as? [String: Any] {
                        // A queue notice only says the user's message is
                        // waiting; the reply after it is still to them.
                        if notice["kind"] as? String != "queue" { contiguous = false }
                        continue
                    }
                    if payload["notice"] != nil {
                        contiguous = false
                        continue
                    }
                    guard let body = payload["body"] as? String,
                          !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                          !body.hasPrefix(Self.voiceNoteMirrorPrefix)
                    else { continue }
                    let answers: Bool
                    if (payload["relayed_for"] as? [Any])?.contains(where: { $0 as? String == ref }) == true {
                        answers = true
                    } else if let causes = payload["turn_causes"] as? [[String: Any]], !causes.isEmpty {
                        answers = causes.contains { $0["kind"] as? String == "user_message" && $0["ref"] as? String == ref }
                    } else {
                        answers = contiguous
                    }
                    guard answers else { continue }
                    found.append(AskAnswer(seq: event.seq, date: event.ts, text: body))
                    if found.count == limit { break }
                }
                scanned += batch.count
                guard batch.count == Self.answerScanBatch, let last = batch.last else { break }
                after = last.seq
            }
            return found
        }
    }

    /// How far `answers(convoID:toSeq:limit:)` looks past the message, and
    /// how many events it reads at a time.
    static let answerScanLimit = 4000
    static let answerScanBatch = 400

    /// What the bridge mirrors a voice note's words as, from its own device:
    /// "[Voice note transcription]: <words>".
    static let voiceNoteMirrorPrefix = "[Voice note transcription]:"

    /// A voice note's words: the first transcription mirror after it, looked
    /// for among the next few events and only up to the user's next message
    /// — a later mirror belongs to that message, or to nothing.
    private func voiceNoteWords(after event: JournalEvent, db: Database) throws -> String? {
        let following = try EventRecord
            .filter(Column("convo_id") == event.convoID && Column("seq") > event.seq)
            .order(Column("seq"))
            .limit(Self.ownMessageScanBatch)
            .fetchAll(db)
        for record in following {
            if record.sender == ownSender, Self.ownMessageTypes.contains(record.type) { return nil }
            guard record.type == JournalEventType.text,
                  let body = record.journalEvent.payload["body"] as? String,
                  body.hasPrefix(Self.voiceNoteMirrorPrefix) else { continue }
            let words = body.dropFirst(Self.voiceNoteMirrorPrefix.count)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return words.isEmpty ? nil : words
        }
        return nil
    }

    /// The event types a person produces from the composer.
    private static let ownMessageTypes = [JournalEventType.text, JournalEventType.image, JournalEventType.file]
    /// Rows per batch in `newestOwnMessageSeq`'s scan. Mirrors are rare —
    /// one per item marker at most — so the first batch almost always
    /// answers; the loop exists for correctness, not throughput.
    static let ownMessageScanBatch = 50

    public func setMuted(_ muted: Bool, convoID: String) throws {
        try metrics.measureWrite("setMuted", on: db) { db in
            try db.execute(sql: "UPDATE conversation SET muted = ? WHERE id = ?", arguments: [muted, convoID])
        }
    }


    /// Clears the journal mirror (events, conversations, cursor) and the
    /// tracker cache (item, item_comment) but NOT the outbox tables
    /// (outbox, item_outbox): this runs on `snapshot_required` (replay gap
    /// too large), and a mirror wipe must not eat the user's unsent
    /// messages OR unsent tracker comments/creates — both are refetched or
    /// replayed independently of the mirror, but the outbox rows are the
    /// only record of what hasn't gone out yet. The unmarks owed to the
    /// journal (`unmarkRetriesKey`) stay for the same reason. Sign-out calls
    /// `wipeOutbox()` separately for those.
    public func wipe() throws {
        try metrics.measureWrite("wipe", on: db) { db in
            // One reset for the change feed, rather than a deletion per
            // conversation, item, comment and event: every subscriber drops
            // its rows and reloads.
            self.changeFeed.markReset(.all)
            // The unmarks owed to the journal are unsent choices, like the
            // outbox: they stay (`wipeOutbox()` clears them at sign-out).
            try db.execute(sql: "DELETE FROM event; DELETE FROM conversation; DELETE FROM meta WHERE key NOT IN (?, ?); DELETE FROM summary_entry;",
                           arguments: [Self.unmarkRetriesKey, Self.unmarkRetryEchoesKey])
            // Tracker cache (item/item_comment only — NOT item_outbox, see
            // the doc comment above): cleared inline, in the same
            // transaction, rather than via `wipeItems()` — that helper
            // opens its own `db.write`, which would deadlock nested
            // inside this one, and also clears item_outbox which this path
            // must not touch.
            try db.execute(sql: "DELETE FROM item; DELETE FROM item_comment;")
            // Mission cache — same rule as the tracker cache above: cleared
            // inline, because this method is already inside `db.write`
            // and cannot nest another. One bootstrap later, `GET /missions`
            // refills it.
            try Self.wipeMissionTables(db)
        }
    }

    // MARK: Outbox

    /// Enqueues one unsent text message, after anything already queued in
    /// its conversation (`queueStamp`). Idempotent on `localID` so a retry
    /// racing the original insert can't duplicate the row.
    public func outboxInsert(localID: String, convoID: String, body: String, now: Date = Date()) throws {
        try metrics.measureWrite("outboxInsert", on: db) { db in
            try OutboxRecord(
                localID: localID, convoID: convoID, body: body,
                createdAt: Self.queueStamp(db, convoID: convoID, now: now),
                state: .queued, attempts: 0, lastError: nil
            ).insert(db, onConflict: .ignore)
        }
    }

    /// Every queued row across all conversations, oldest first — the flush
    /// order. Failed rows are excluded: they only move again via an
    /// explicit user retry (`outboxRequeue`).
    public func outboxPending() throws -> [OutboxRecord] {
        try db.read { db in
            try OutboxRecord
                .filter(Column("state") == OutboxRecord.State.queued.rawValue)
                .order(Column("created_at").asc, Column("local_id").asc)
                .fetchAll(db)
        }
    }

    /// All outbox rows for one conversation (queued AND failed), oldest
    /// first — what the timeline renders as pending/failed echoes.
    public func outboxRows(convoID: String) throws -> [OutboxRecord] {
        try db.read { db in
            try OutboxRecord
                .filter(Column("convo_id") == convoID)
                .order(Column("created_at").asc, Column("local_id").asc)
                .fetchAll(db)
        }
    }

    /// One outbox row by primary key, or nil when it no longer exists
    /// (confirmed-deleted or discarded). The engine's rejection handler
    /// dispatches on the row's actual state — see
    /// `JournalSyncEngine.handleSendRejected`.
    public func outboxRow(localID: String) throws -> OutboxRecord? {
        try db.read { db in
            try OutboxRecord.fetchOne(db, key: localID)
        }
    }

    public func outboxMarkAttempt(localID: String) throws {
        try metrics.measureWrite("outboxMarkAttempt", on: db) { db in
            try db.execute(sql: "UPDATE outbox SET attempts = attempts + 1 WHERE local_id = ?",
                           arguments: [localID])
        }
    }

    public func outboxMarkFailed(localID: String, error: String?) throws {
        try metrics.measureWrite("outboxMarkFailed", on: db) { db in
            try db.execute(sql: "UPDATE outbox SET state = 'failed', last_error = ? WHERE local_id = ?",
                           arguments: [error, localID])
        }
    }

    /// Puts a failed row back in the flush set (tap-to-retry).
    public func outboxRequeue(localID: String) throws {
        try metrics.measureWrite("outboxRequeue", on: db) { db in
            try db.execute(sql: "UPDATE outbox SET state = 'queued', last_error = NULL WHERE local_id = ?",
                           arguments: [localID])
        }
    }

    public func outboxDelete(localID: String) throws {
        try metrics.measureWrite("outboxDelete", on: db) { db in
            try db.execute(sql: "DELETE FROM outbox WHERE local_id = ?", arguments: [localID])
        }
    }

    /// Delivery confirmation: an own-text journal frame with `body` landed
    /// for `convoID` — delete the OLDEST attempted row with that body and
    /// return its `localID` (nil when nothing matches). The server strips
    /// the idem_key from broadcast rows, so body-match is the only signal
    /// (mirrors the echo-retirement heuristic in
    /// `JournalTimelineService.OverlayState.reconcile`). Only rows with
    /// `attempts > 0` qualify: a never-sent row can't be the one the frame
    /// confirms — deleting it would silently eat a message that never went
    /// out (e.g. the same text sent from another device).
    /// Queued rows are preferred over failed ones (mirroring the old echo
    /// retirement: "prefer a pending echo so a delivered copy's ack can't
    /// retire an undelivered one — but when only a failed copy matches,
    /// this own-row IS its successful retry landing").
    ///
    /// `applyJournal` runs the same deletion INSIDE its own transaction
    /// (via the static helper) so a confirming row and its outbox delete
    /// commit atomically — a delete failing after the row persisted would
    /// leave a durable duplicate echo after relaunch (bugbot "Outbox
    /// delete failure leaves duplicate"). This public wrapper remains for
    /// tests and non-transactional callers.
    @discardableResult
    public func outboxDeleteFirstMatching(convoID: String, body: String) throws -> String? {
        try metrics.measureWrite("outboxDeleteFirstMatching", on: db) { db in
            try Self.outboxDeleteFirstMatching(db, convoID: convoID, body: body)
        }
    }

    /// `journaledAtMs` — when set, only rows created at or before that
    /// timestamp qualify: a confirming event can't predate its own row, so
    /// an OLD own-text replayed by history pagination must not retire a
    /// FRESH queued send with the same body (see `insertHistory`). Live
    /// `applyJournal` passes nil — its seq > cursor guard already excludes
    /// replays.
    @discardableResult
    private static func outboxDeleteFirstMatching(
        _ db: Database, convoID: String, body: String, journaledAtMs: Int64? = nil
    ) throws -> String? {
        let candidates = try OutboxRecord
            .filter(Column("convo_id") == convoID)
            .filter(Column("attempts") > 0)
            .order(Column("created_at").asc, Column("local_id").asc)
            .fetchAll(db)
            .filter { $0.matches(journalBody: body) && (journaledAtMs == nil || $0.createdAt <= journaledAtMs!) }
        guard let row = candidates.first(where: { $0.state == .queued }) ?? candidates.first
        else { return nil }
        try row.delete(db)
        return row.localID
    }

    /// Sign-out hygiene: the next account on this database file must not
    /// inherit (or send) the previous user's queued messages or queued
    /// tracker comments/creates — clears both `outbox` and `item_outbox`.
    public func wipeOutbox() throws {
        try metrics.measureWrite("wipeOutbox", on: db) { db in
            // Queued attachments go with their files.
            let queuedFiles = try String.fetchAll(db, sql: "SELECT file FROM media_outbox")
            // And the files queued replies on items still hold.
            try Self.dropQueuedReplyFiles(db)
            try db.execute(sql: "DELETE FROM outbox; DELETE FROM item_outbox; DELETE FROM media_outbox;")
            db.afterNextTransaction(onCommit: { _ in queuedFiles.forEach(MediaOutboxFiles.remove) }, onRollback: { _ in })
            try db.execute(sql: "DELETE FROM meta WHERE key IN (?, ?)",
                           arguments: [Self.unmarkRetriesKey, Self.unmarkRetryEchoesKey])
        }
    }

    // MARK: Observation

    /// The chat list as `ListUpdate`s, each with the rows of its new
    /// state, served by the store's `ConversationIndex`: a reset when
    /// first subscribed, then one update per change of the list, delivered
    /// on the main queue. Applied in order, the updates reproduce the
    /// order `conversationsStream()` delivers, and each one's `rows` are
    /// the records it delivers. For a list host that edits only the rows
    /// that changed.
    public func chatListUpdatesStream() -> AsyncStream<ListPublication<ConversationRecord, String>> {
        conversationIndex.chatListUpdatesStream()
    }

    /// The chat list, served by the store's `ConversationIndex`.
    public func conversationsStream() -> AsyncStream<[ConversationRecord]> {
        conversationIndex.chatListStream()
    }

    /// Live id → name map of the user's agent boxes. Deliberately separate
    /// from `conversationsStream()`: a GRDB observation only re-fires for
    /// the tables its fetch actually reads, and the conversations fetch
    /// never touches `agent` — so a `device_meta` rename landing mid-session
    /// would otherwise leave every open chip on the old label until some
    /// unrelated conversation write happened to re-fire the list.
    public func agentNamesStream() -> AsyncStream<[Int64: String]> {
        Self.stream(ValueObservation.measuredTrackingConstantRegion("agentNamesStream", in: metrics, Self.agentNameMap), in: db)
    }

    /// Live (names, tagChars) of the user's agent boxes — one observation,
    /// one re-fire, because the chat list needs the two maps in lockstep:
    /// letters are derived from the whole name set and then overridden by
    /// the tags, so delivering them separately could paint one update with
    /// a name set and tag map from different instants.
    public func agentRosterStream() -> AsyncStream<(names: [Int64: String], tagChars: [Int64: String])> {
        Self.stream(ValueObservation.measuredTrackingConstantRegion("agentRosterStream", in: metrics) { db in
            (names: try Self.agentNameMap(db), tagChars: try Self.agentTagCharMap(db))
        }, in: db)
    }

    /// Live stream of a parent's subagent children (in creation order,
    /// running + finished). Re-fires whenever a child is created, renamed,
    /// or transitions running→done, so the running-subagent strip and the
    /// switcher menu stay current without polling.
    public func childrenStream(of parentConvoID: String) -> AsyncStream<[ConversationRecord]> {
        conversationIndex.childrenStream(of: parentConvoID)
    }

    /// Live stream of one conversation's `session_state` — "running" while
    /// an agent turn is in flight, "waiting"/"done" otherwise, flipped by
    /// the bridge's durable `session_status` journal events at turn
    /// start/end. The floating stop button keys off this rather than the
    /// ephemeral activity indicator, which legitimately clears mid-turn
    /// (bridge dedups activity frames; the overlay staleness sweep drops a
    /// quiet indicator after 30s).
    public func sessionStateStream(convoID: String) -> AsyncStream<String> {
        let observation = ValueObservation.measuredTrackingConstantRegion("sessionStateStream", in: metrics) { db in
            try ConversationRecord.fetchOne(db, key: convoID)?.sessionState ?? "waiting"
        }
        return Self.stream(observation, in: db)
    }

    /// `sessionStateStream(convoID:)` for a consumer that must see every
    /// state a commit leaves, not the latest of several: voice mode speaks
    /// a turn's reply at its quiet edge, and on a pool the constant-region
    /// stream can fold a turn's end and the next turn's start into one
    /// `running` value. Kept `tracking`, so on a pool GRDB re-fetches it on
    /// the writer inside each commit. Voice watches one conversation at a
    /// time, so the writer cost stays small.
    public func sessionStateChangesStream(convoID: String) -> AsyncStream<String> {
        let observation = ValueObservation.measuredTracking("sessionStateChangesStream", in: metrics) { db in
            try ConversationRecord.fetchOne(db, key: convoID)?.sessionState ?? "waiting"
        }
        return Self.stream(observation, in: db)
    }

    /// One-shot id → `session_state` map for every conversation, same
    /// fallback as `sessionStateStream(convoID:)` for a null state. What a
    /// caller needing many conversations' states in one read reaches for
    /// (the Missions dashboard's per-session state dots) instead of opening
    /// N single-conversation subscriptions.
    public func sessionStates() throws -> [String: String] {
        try db.read(Self.sessionStateMap)
    }

    /// One agent-chat room as `missionRoomsStream` reads it: raw columns,
    /// `participantConvos` still the stored JSON text. Decoding (and title
    /// cleaning) happens in the consumer, off the database connection and only
    /// for an emission `removeDuplicates` let through.
    public struct RoomRow: Equatable, Sendable {
        public let id: String
        /// The stored title, session short and room marker still on it.
        public let title: String
        public let sessionState: String
        /// `last_activity_ts`, else `created_at` when set, in ms.
        public let lastActivityMS: Int64?
        /// JSON `[String]` of the participant conversation ids.
        public let participantConvos: String

        public init(id: String, title: String, sessionState: String, lastActivityMS: Int64?, participantConvos: String) {
            self.id = id; self.title = title; self.sessionState = sessionState
            self.lastActivityMS = lastActivityMS; self.participantConvos = participantConvos
        }
    }

    /// Live list of every visible top-level room whose participant
    /// conversations are known (`participant_convos` set and not `[]`) —
    /// the mission page's Rooms group candidates. Reads only the columns a
    /// room row draws, so a snippet-only write does not re-emit, and does
    /// no JSON work on the database connection (see `RoomRow`).
    public func missionRoomsStream() -> AsyncStream<[RoomRow]> {
        conversationIndex.roomsStream()
    }

    /// The query behind `missionRoomsStream()`. No `ORDER BY`: rows come
    /// in rowid order, the order of both plans SQLite picks for it (the
    /// `parent_convo_id` index, or the table scan), which
    /// `ConversationIndex` reproduces.
    static func missionRoomRows(_ db: Database) throws -> [RoomRow] {
        try Row.fetchAll(db, sql: """
            SELECT id, title, session_state, created_at, last_activity_ts, participant_convos
            FROM conversation
            WHERE archived_at IS NULL AND parent_convo_id IS NULL
              AND participant_convos IS NOT NULL AND participant_convos != '[]'
            """).map { row -> RoomRow in
            let createdAt: Int64 = row["created_at"]
            return RoomRow(id: row["id"], title: row["title"], sessionState: row["session_state"],
                           lastActivityMS: (row["last_activity_ts"] as Int64?) ?? (createdAt > 0 ? createdAt : nil),
                           participantConvos: row["participant_convos"])
        }
    }

    /// Live id → `session_state` map for every conversation, deduplicated
    /// on the whole map so a commit that doesn't flip anyone's state (a
    /// `lastSeq` bump, a snippet, an unrelated `convo_meta`) is silent.
    /// Deliberately its own observation rather than piggy-backing on
    /// `conversationsStream()`: that stream is keyed to the visible chat
    /// list (hidden + child rows filtered out, `removeDuplicates()` keyed
    /// to what it renders), while a session-state consumer like the
    /// dashboard needs every conversation, including ones the list hides.
    public func sessionStatesStream() -> AsyncStream<[String: String]> {
        conversationIndex.sessionStatesStream()
    }

    static func sessionStateMap(_ db: Database) throws -> [String: String] {
        let rows = try Row.fetchAll(db, sql: "SELECT id, session_state FROM conversation")
        return Dictionary(uniqueKeysWithValues: rows.map {
            ($0["id"] as String, ($0["session_state"] as String?) ?? "waiting")
        })
    }

    /// Live stream of one conversation's outbox rows (queued + failed,
    /// oldest first). The timeline renders these as pending/failed echoes;
    /// re-fires on enqueue, state change, and delivery-confirmed delete.
    public func outboxStream(convoID: String) -> AsyncStream<[OutboxRecord]> {
        let observation = ValueObservation.measuredTrackingConstantRegion("outboxStream", in: metrics) { db in
            try OutboxRecord
                .filter(Column("convo_id") == convoID)
                .order(Column("created_at").asc, Column("local_id").asc)
                .fetchAll(db)
        }
        return Self.stream(observation, in: db)
    }

    /// The anchor for `eventTailStream(convoID:sinceSeq:)`: the lowest seq
    /// within the newest `limit` events. A conversation with fewer rows
    /// than `limit` anchors at its oldest row, and one with no rows at all
    /// anchors at 0 — both mean "observe everything it has"; new live rows
    /// always land above the anchor, and only backward pagination goes
    /// below it.
    public func tailWindowStart(convoID: String, limit: Int) throws -> Int64 {
        try db.read { db in
            try Int64.fetchOne(db, sql: """
                SELECT MIN(seq) FROM (
                    SELECT seq FROM event WHERE convo_id = ? ORDER BY seq DESC LIMIT ?
                )
                """, arguments: [convoID, limit]) ?? 0
        }
    }

    /// One page of events strictly older than `beforeSeq`, ascending — the
    /// local-mirror side of backward pagination. Rows below the events
    /// stream's anchor are fetched once here (they're immutable) instead of
    /// riding the live observation.
    public func events(convoID: String, beforeSeq: Int64, limit: Int) throws -> [JournalEvent] {
        try db.read { db in
            try EventRecord
                .filter(Column("convo_id") == convoID && Column("seq") < beforeSeq)
                .order(Column("seq").desc)
                .limit(limit)
                .fetchAll(db)
                .reversed()
                .map(\.journalEvent)
        }
    }

    /// Live stream of one conversation's TOC entries, newest first.
    public func summaryEntriesStream(convoID: String) -> AsyncStream<[SummaryEntryRecord]> {
        let observation = ValueObservation.measuredTrackingConstantRegion("summaryEntriesStream", in: metrics) { db in
            try SummaryEntryRecord
                .filter(Column("convo_id") == convoID)
                .order(Column("seq").desc)
                .fetchAll(db)
        }
        return Self.stream(observation, in: db)
    }

    // Module-internal (not private): JournalStore+Items.swift's item
    // streams (spec 2026-09-08-items-tracker-apps task 4) reuse this from
    // a different file.
    static func stream<Reducer: ValueReducer>(
        _ observation: ValueObservation<Reducer>,
        in reader: any DatabaseReader
    ) -> AsyncStream<Reducer.Value> where Reducer.Value: Sendable {
        AsyncStream { continuation in
            // Box so the restart closure below can swap the live cancellable
            // without capturing itself recursively.
            let holder = ObservationHolder()
            // .async(onQueue:) may be started from any thread (unlike .immediate,
            // which asserts off-main); the initial value is fetched and delivered
            // on the next main-queue hop, which is "immediate" from an
            // AsyncStream consumer's point of view. Crucially the cancellable is
            // assigned synchronously, so onTermination can never miss it.
            //
            // On observation error: GRDB permanently ends the observation, and
            // finishing the stream here silently killed every UI surface fed by
            // it — the chat list / open timeline froze on their last snapshot
            // with no log and no recovery (bugbot "Observation errors end UI
            // streams"). A transient SQLite error (I/O pressure, interrupt)
            // shouldn't be terminal: log it loudly and re-subscribe after a
            // short pause. The fresh observation re-delivers the current value
            // on start, so consumers self-heal. Cancellation (onTermination)
            // stops any pending restart via the holder's `cancelled` latch.
            func subscribe() {
                holder.cancellable = observation.start(
                    in: reader, scheduling: .async(onQueue: .main)
                ) { error in
                    Self.logger.error("value observation failed — restarting in 1s: \(error.localizedDescription, privacy: .public)")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                        guard !holder.cancelled else { return }
                        subscribe()
                    }
                } onChange: { value in
                    continuation.yield(value)
                }
            }
            subscribe()
            continuation.onTermination = { _ in
                // Hop to main so the latch write serializes with the
                // restart closure (also main-queue) — onTermination itself
                // can fire from any thread.
                DispatchQueue.main.async {
                    holder.cancelled = true
                    holder.cancellable?.cancel()
                }
            }
        }
    }

    /// Mutable box for the live observation cancellable + a cancellation
    /// latch, shared between `subscribe()` restarts and `onTermination`.
    /// All mutation happens on the main queue (observation scheduling, the
    /// restart dispatch, and the termination hop above), so plain vars are
    /// safe.
    private final class ObservationHolder: @unchecked Sendable {
        var cancellable: (any DatabaseCancellable)?
        var cancelled = false
    }
}
