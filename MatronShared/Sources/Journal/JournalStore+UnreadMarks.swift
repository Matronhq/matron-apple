import Foundation
import GRDB

/// Marked-unread conversations (protocol "Marked unread"): the
/// `marked_unread` column and the marks feed's cursor.
///
/// `unread_count` stays the count of unread messages this mirror works out
/// itself; a mark is kept beside it, and `ConversationRecord.displayUnreadCount`
/// is what the apps show. That way a message arriving in a marked
/// conversation counts once, as the journal counts it, and a `read_marker`
/// recount is not undone by the mark.
extension JournalStore {
    /// `meta` key of the marks feed's cursor (`UnreadMarksSync`). Absent
    /// until the first hello that carried marks; `wipe()` clears it with
    /// the rest of `meta`, so a re-bootstrapped mirror asks for every mark.
    static let unreadMarksSinceKey = "unread_marks_since"

    /// `meta` key of the marks the feed reported for conversations this
    /// device has no row for yet (a JSON array of ids), given to each row
    /// when it is first stored. The feed's cursor moves past them like any
    /// other change, so this is the only place they live until then.
    static let pendingUnreadMarksKey = "unread_marks_pending"

    // MARK: Cursor

    /// The marks feed's cursor, or nil when this device has not had marks
    /// from the journal yet.
    public func unreadMarksSince() throws -> Int64? {
        try db.read { db in
            try String.fetchOne(db, sql: "SELECT value FROM meta WHERE key = ?", arguments: [Self.unreadMarksSinceKey])
                .flatMap(Int64.init)
        }
    }

    /// Stores the cursor. Only ever moves it forward.
    public func setUnreadMarksSince(_ at: Int64) throws {
        try metrics.measureWrite("setUnreadMarksSince", on: db) { db in try Self.advanceUnreadMarksSince(db, to: at) }
    }

    private static func advanceUnreadMarksSince(_ db: Database, to at: Int64) throws {
        let current = try String.fetchOne(db, sql: "SELECT value FROM meta WHERE key = ?", arguments: [unreadMarksSinceKey])
            .flatMap(Int64.init)
        guard at > (current ?? -1) else { return }
        try setMeta(db, key: unreadMarksSinceKey, value: String(at))
    }

    // MARK: Writes

    /// The user's Mark as Unread (`unread: true`), or the mark taken off.
    /// A sub-chat is never marked (it never counts as unread); taking a
    /// mark off works on any row. Returns the ids whose mark changed.
    @discardableResult
    public func setMarkedUnread(_ convoIDs: [String], unread: Bool) throws -> [String] {
        guard !convoIDs.isEmpty else { return [] }
        return try metrics.measureWrite("setMarkedUnread", on: db) { db in
            var changed: [String] = []
            for id in convoIDs {
                guard let original = try ConversationRecord.fetchOne(db, key: id),
                      original.markedUnread != unread,
                      !(unread && original.parentConvoID != nil) else { continue }
                var record = original
                record.markedUnread = unread
                try record.updateChanges(db, from: original)
                changed.append(id)
            }
            return changed
        }
    }

    /// This device sent the conversations' `read_marker`, up to
    /// `upTo[id]` (0: none, the conversation has no event). Their marks
    /// come off, and their counts are worked out again as the marker's echo
    /// will: messages stored after the marker, so one that landed since it
    /// went out stays unread.
    ///
    /// Where the row's newest seq is past both the marker and what is
    /// stored (a device that does not mirror everything), the count also
    /// keeps the unread messages this device has not got: the stored count
    /// less the unread messages it has, at most one per seq it is missing.
    /// A marked row's count of 1 with no unread message stored is taken to
    /// be the mark's own and dropped, as the journal drops it on the read.
    public func noteRead(_ convoIDs: [String], upTo: [String: Int64]) throws {
        guard !convoIDs.isEmpty else { return }
        try metrics.measureWrite("noteRead", on: db) { db in
            for id in convoIDs {
                guard let original = try ConversationRecord.fetchOne(db, key: id) else { continue }
                var record = original
                let marker = upTo[id] ?? 0
                let storedUnreadBefore = try Self.recountUnread(db, convoID: id, after: original.readUpToSeq,
                                                                ownSender: ownSender)
                record.markedUnread = false
                record.readUpToSeq = max(record.readUpToSeq, marker)
                let recount = try Self.recountUnread(db, convoID: id, after: record.readUpToSeq, ownSender: ownSender)
                let stored = try Int64.fetchOne(db, sql: "SELECT MAX(seq) FROM event WHERE convo_id = ?", arguments: [id]) ?? 0
                let covered = max(marker, stored)
                var notStored = 0
                if record.lastSeq > covered {
                    let markOnly = original.markedUnread && original.unreadCount == 1 && storedUnreadBefore == 0
                    let adopted = markOnly ? 0 : original.unreadCount
                    notStored = min(Int(record.lastSeq - covered), max(0, adopted - storedUnreadBefore))
                }
                record.unreadCount = recount + notStored
                try record.updateChanges(db, from: original)
            }
        }
    }

    /// Changes from the journal's marks feed, in order, and the cursor
    /// moved to `at` once they are saved (`nil` leaves it: a `POST` answer).
    /// A change for a conversation this device does not have yet is kept
    /// (`pendingUnreadMarksKey`) and given to the row when it arrives: the
    /// hello's marks land before the replay and the summary refresh that
    /// create rows for conversations started while this device was away,
    /// and the cursor will not ask for them again.
    ///
    /// The change's `unread_count` is the journal's count after it, the
    /// mark's synthetic 1 included. It only ever lowers the stored message
    /// count, never raises it: a hello's changes are the journal's state
    /// now while the replay of the messages that made it is still to come,
    /// and those messages count themselves as they land. Lowering clears a
    /// count left over from a snapshot that included the mark.
    public func applyUnreadMarkChanges(_ changes: [UnreadMarkChange], advancingSinceTo at: Int64?) throws {
        try metrics.measureWrite("applyUnreadMarkChanges", on: db) { db in
            var pending = try Self.readPendingUnreadMarks(db)
            let pendingBefore = pending
            for change in changes {
                guard let original = try ConversationRecord.fetchOne(db, key: change.convoID) else {
                    if change.markedUnread { pending.insert(change.convoID) } else { pending.remove(change.convoID) }
                    continue
                }
                var record = original
                record.markedUnread = change.markedUnread && original.parentConvoID == nil
                record.unreadCount = min(record.unreadCount, change.unreadCount)
                try record.updateChanges(db, from: original)
            }
            if pending != pendingBefore { try Self.writePendingUnreadMarks(db, pending) }
            if let at { try Self.advanceUnreadMarksSince(db, to: at) }
        }
    }

    /// Ids marked unread on the journal that had no row here yet.
    public func pendingUnreadMarks() throws -> Set<String> {
        try db.read { db in try Self.readPendingUnreadMarks(db) }
    }

    /// Gives a row being stored for the first time the mark the feed
    /// reported before it existed. Called wherever a conversation row is
    /// inserted. A sub-chat is never marked, but its pending entry goes.
    static func takePendingUnreadMark(_ db: Database, into record: inout ConversationRecord) throws {
        var pending = try readPendingUnreadMarks(db)
        guard pending.remove(record.id) != nil else { return }
        if record.parentConvoID == nil { record.markedUnread = true }
        try writePendingUnreadMarks(db, pending)
    }

    private static func readPendingUnreadMarks(_ db: Database) throws -> Set<String> {
        guard let raw = try String.fetchOne(db, sql: "SELECT value FROM meta WHERE key = ?", arguments: [pendingUnreadMarksKey]),
              let ids = try? JSONDecoder().decode([String].self, from: Data(raw.utf8)) else { return [] }
        return Set(ids)
    }

    private static func writePendingUnreadMarks(_ db: Database, _ ids: Set<String>) throws {
        if ids.isEmpty {
            try db.execute(sql: "DELETE FROM meta WHERE key = ?", arguments: [pendingUnreadMarksKey])
            return
        }
        let data = try JSONEncoder().encode(ids.sorted())
        try setMeta(db, key: pendingUnreadMarksKey, value: String(decoding: data, as: UTF8.self))
    }
}
