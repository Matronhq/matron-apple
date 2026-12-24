import Foundation
import os

/// One change in the journal's marked-unread feed (protocol "Marked
/// unread"): the conversation is now marked unread or not, and
/// `unreadCount` is its unread count after the change.
public struct UnreadMarkChange: Equatable, Sendable {
    public var convoID: String
    public var markedUnread: Bool
    public var unreadCount: Int

    public init(convoID: String, markedUnread: Bool, unreadCount: Int) {
        self.convoID = convoID
        self.markedUnread = markedUnread
        self.unreadCount = unreadCount
    }

    /// One `{convo_id, marked_unread, unread_count}` object, or `nil` when
    /// it lacks an id or a boolean `marked_unread`. A missing or bad
    /// `unread_count` reads as 0.
    static func decode(_ raw: Any) -> UnreadMarkChange? {
        guard let obj = raw as? [String: Any], let id = obj["convo_id"] as? String, !id.isEmpty,
              let number = obj["marked_unread"] as? NSNumber,
              number === kCFBooleanTrue || number === kCFBooleanFalse else { return nil }
        var count = 0
        if let n = obj["unread_count"] as? NSNumber, !(n === kCFBooleanTrue || n === kCFBooleanFalse) {
            count = max(0, n.intValue)
        }
        return UnreadMarkChange(convoID: id, markedUnread: number.boolValue, unreadCount: count)
    }
}

/// `{changes, at}`: what `hello_ok.unread_marks`, an `unread_marks` frame
/// and `GET /unread-marks` carry. `at` is the value to send as
/// `unread_marks_since` next time.
public struct UnreadMarksDelta: Equatable, Sendable {
    public var changes: [UnreadMarkChange]
    public var at: Int64

    public init(changes: [UnreadMarkChange], at: Int64) {
        self.changes = changes
        self.at = at
    }

    /// `nil` when `raw` is not an object with a `changes` array: a journal
    /// without marks sends no `unread_marks` key at all. Malformed changes
    /// are dropped; a missing or bad `at` reads as 0.
    public static func decode(_ raw: Any?) -> UnreadMarksDelta? {
        guard let obj = raw as? [String: Any], let changes = obj["changes"] as? [Any] else { return nil }
        let at = (obj["at"] as? NSNumber).map(\.int64Value).flatMap { $0 >= 0 ? $0 : nil } ?? 0
        return UnreadMarksDelta(changes: changes.compactMap(UnreadMarkChange.decode), at: at)
    }

    /// The `changes` array of a `POST /unread-marks` answer, which has no
    /// `at`.
    static func decodeChanges(_ raw: Any?) -> [UnreadMarkChange] {
        guard let obj = raw as? [String: Any], let changes = obj["changes"] as? [Any] else { return [] }
        return changes.compactMap(UnreadMarkChange.decode)
    }
}

/// `POST /unread-marks`. A protocol so `UnreadMarksSync` tests fake the
/// journal.
public protocol UnreadMarksWriting: Sendable {
    /// Marks (or unmarks) up to `UnreadMarksSync.batchLimit` ids at once,
    /// and returns what changed.
    func setMarkedUnread(_ convoIDs: [String], unread: Bool) async throws -> [UnreadMarkChange]
}

extension JournalAPI: UnreadMarksWriting {
    public func setMarkedUnread(_ convoIDs: [String], unread: Bool) async throws -> [UnreadMarkChange] {
        let answer = try await request(path: "/unread-marks", method: "POST",
                                       body: ["convo_ids": convoIDs, "unread": unread])
        return UnreadMarksDelta.decodeChanges(answer)
    }
}

/// The user's marked-unread conversations, kept in step with the journal.
///
/// The local mirror's `marked_unread` column is a cache of the journal's
/// marks, kept current by `hello_ok.unread_marks` and live `unread_marks`
/// frames; every Mark as Unread is also sent with `POST /unread-marks`. A
/// row that is marked counts as unread (`ConversationRecord.displayUnreadCount`),
/// so the list shows it unread and the badge counts it at once.
///
/// The cursor is the store's `unread_marks_since` meta value, moved only by
/// the hello and live frames (never by a `POST` answer). Without one the
/// hello asks for every mark.
///
/// Mark as Read is not sent here: it is the conversation's `read_marker`,
/// after which the journal clears the mark itself. `noteRead` drops the
/// local mark as soon as that marker is on its way.
///
/// Writes go out one `POST` at a time, always with the latest choice for
/// each conversation. A refused write puts the row back, but only while it
/// is still the user's latest choice. A journal that does not answer
/// `unread_marks_since` keeps the marks on this device.
public actor UnreadMarksSync {
    /// The journal takes at most this many ids per `POST /unread-marks`.
    public static let batchLimit = 500

    private let store: JournalStore
    private let writer: any UnreadMarksWriting
    /// Whether this journal syncs marks: learnt from each `hello_ok`, and
    /// assumed from a stored cursor until the first one.
    public private(set) var syncsWithJournal: Bool
    /// The state the user last chose for each conversation whose write has
    /// not landed yet.
    private var wanted: [String: Bool] = [:]
    /// The one task that sends, so no two `POST`s for a conversation race.
    private var worker: Task<Void, Never>?
    private static let logger = Logger(subsystem: "chat.matron", category: "unread-marks-sync")

    public init(store: JournalStore, writer: any UnreadMarksWriting) {
        self.store = store
        self.writer = writer
        syncsWithJournal = (try? store.unreadMarksSince()) != nil
    }

    /// The `unread_marks_since` to send in `hello`: the stored cursor, or 0
    /// for every mark.
    public nonisolated func helloUnreadMarksSince() -> Int64 {
        (try? store.unreadMarksSince()) ?? 0
    }

    /// Mark as Unread (`unread: true`) or take the mark off, from the user.
    /// Shown at once; sent to the journal when it syncs marks. Sub-chats
    /// are never marked.
    public func setMarkedUnread(_ convoIDs: [String], unread: Bool) {
        guard !convoIDs.isEmpty else { return }
        let changed: [String]
        do {
            changed = try store.setMarkedUnread(convoIDs, unread: unread)
        } catch {
            Self.logger.error("unread mark write failed: \(error.localizedDescription, privacy: .public)")
            return
        }
        guard syncsWithJournal, !changed.isEmpty else { return }
        for id in changed { wanted[id] = unread }
        startWorker()
    }

    /// The conversations' `read_marker` was sent: the journal clears their
    /// marks, so the rows stop showing as unread now rather than when its
    /// frame arrives. A mark still going out is dropped with them.
    public func noteRead(_ convoIDs: [String]) {
        guard !convoIDs.isEmpty else { return }
        for id in convoIDs where wanted[id] == true { wanted[id] = nil }
        do {
            _ = try store.setMarkedUnread(convoIDs, unread: false)
        } catch {
            Self.logger.error("unread mark clear failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// `hello_ok`'s `unread_marks`, or `nil` when the journal sent none (it
    /// does not sync marks: they stay on this device).
    public func applyHello(_ delta: UnreadMarksDelta?) {
        guard let delta else {
            syncsWithJournal = false
            return
        }
        apply(delta)
    }

    /// An `unread_marks` frame, or `hello_ok`'s changes since the cursor.
    /// A conversation with a write of the user's still going out keeps the
    /// user's choice: that write is what the journal will end on.
    public func apply(_ delta: UnreadMarksDelta) {
        syncsWithJournal = true
        do {
            try store.applyUnreadMarkChanges(delta.changes.filter { wanted[$0.convoID] == nil },
                                             advancingSinceTo: delta.at)
        } catch {
            Self.logger.error("unread marks not applied: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func startWorker() {
        if worker == nil { worker = Task { await self.drain() } }
    }

    /// Sends the pending choices, one batch of conversations wanting the
    /// same state at a time, until none is left.
    private func drain() async {
        defer { worker = nil }
        while let first = wanted.first {
            await send(state: first.value)
        }
    }

    private func send(state: Bool) async {
        let batch = Array(wanted.filter { $0.value == state }.keys.sorted().prefix(Self.batchLimit))
        do {
            let changes = try await writer.setMarkedUnread(batch, unread: state)
            for id in batch where wanted[id] == state { wanted[id] = nil }
            // The answer's counts, for rows no newer choice is waiting on.
            // No cursor: only the hello and frames move it.
            try? store.applyUnreadMarkChanges(changes.filter { wanted[$0.convoID] == nil }, advancingSinceTo: nil)
        } catch {
            Self.logger.warning("POST /unread-marks failed: \(error.localizedDescription, privacy: .public)")
            let refused = batch.filter { wanted[$0] == state }
            for id in refused { wanted[id] = nil }
            _ = try? store.setMarkedUnread(refused, unread: !state)
        }
    }

    /// Returns once every write already chosen has been sent or refused.
    /// For tests.
    func waitUntilIdle() async {
        while let task = worker { await task.value }
    }
}
