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

    /// `meta` key of the unmarks `UnreadMarksSync` still owes the journal
    /// (a JSON array of ids): ones that follow a read while a mark was
    /// going out, kept until the journal takes them so a relaunch sends
    /// them again. The feed's cursor may already be past the mark, so
    /// nothing else would bring it back.
    static let unmarkRetriesKey = "unread_marks_unmark_retry"

    /// `meta` key of the owed unmarks whose mark from this device landed
    /// and has not come back on the feed yet (a JSON array of ids), so a
    /// hello after a relaunch knows that mark for this device's own.
    static let unmarkRetryEchoesKey = "unread_marks_unmark_retry_echo"

    /// `meta` key of the reads made with no connection whose `read_marker`
    /// is still to be sent (a JSON object, conversation id to the seq read
    /// up to), so they are sent after a relaunch too.
    static let queuedReadsKey = "queued_read_markers"

    /// The reads whose `read_marker` is still to be sent.
    public func queuedReads() throws -> [String: Int64] {
        try db.read { db in
            guard let raw = try String.fetchOne(db, sql: "SELECT value FROM meta WHERE key = ?", arguments: [Self.queuedReadsKey]),
                  let reads = try? JSONDecoder().decode([String: Int64].self, from: Data(raw.utf8)) else { return [:] }
            return reads
        }
    }

    public func setQueuedReads(_ reads: [String: Int64]) throws {
        try metrics.measureWrite("setQueuedReads", on: db) { db in
            if reads.isEmpty {
                try db.execute(sql: "DELETE FROM meta WHERE key = ?", arguments: [Self.queuedReadsKey])
                return
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(reads)
            try Self.setMeta(db, key: Self.queuedReadsKey, value: String(decoding: data, as: UTF8.self))
        }
    }

    /// `meta` key of the queued reads that may be behind another device's (a
    /// JSON array of conversation ids). A rebuilt mirror gives every row
    /// "read to the end", which says nothing about how far another device
    /// had read, and the journal moves its marker back when it is sent an
    /// older one.
    static let unprovenReadsKey = "queued_read_markers_unproven"

    /// The queued reads to compare with the journal's history before their
    /// markers go out.
    func unprovenReads() throws -> Set<String> {
        try db.read { db in
            guard let raw = try String.fetchOne(db, sql: "SELECT value FROM meta WHERE key = ?", arguments: [Self.unprovenReadsKey]),
                  let ids = try? JSONDecoder().decode([String].self, from: Data(raw.utf8)) else { return [] }
            return Set(ids)
        }
    }

    func setUnprovenReads(_ ids: Set<String>) throws {
        try metrics.measureWrite("setUnprovenReads", on: db) { db in try Self.setUnprovenReads(db, ids) }
    }

    private static func setUnprovenReads(_ db: Database, _ ids: Set<String>) throws {
        guard !ids.isEmpty else {
            try db.execute(sql: "DELETE FROM meta WHERE key = ?", arguments: [unprovenReadsKey])
            return
        }
        try setMeta(db, key: unprovenReadsKey, value: String(decoding: JSONEncoder().encode(ids.sorted()), as: UTF8.self))
    }

    /// Notes which queued reads the new mirror can't vouch for, in the
    /// transaction that builds it. A chat with nothing unread on the
    /// journal, or nothing newer than the read, needs no look: its row's
    /// "read to the end" is right.
    static func noteUnprovenReads(_ db: Database, snapshot: [ConvoSummaryDTO]) throws {
        guard let raw = try String.fetchOne(db, sql: "SELECT value FROM meta WHERE key = ?", arguments: [queuedReadsKey]),
              let queued = try? JSONDecoder().decode([String: Int64].self, from: Data(raw.utf8)) else { return }
        try setUnprovenReads(db, Set(snapshot.filter { summary in
            queued[summary.id].map { summary.unreadCount != 0 && summary.lastSeq > $0 } ?? false
        }.map(\.id)))
    }

    /// Puts `convoID`'s row, "read to the end" since the rebuild, back to
    /// where this device read. The count is left for the marker's echo.
    func setReadPosition(convoID: String, upTo: Int64) throws {
        try metrics.measureWrite("setReadPosition", on: db) { db in
            try db.execute(sql: "UPDATE conversation SET read_up_to_seq = ? WHERE id = ?", arguments: [upTo, convoID])
        }
    }

    /// Moves `convoID`'s row on to `seq`, or to its newest event when `seq`
    /// is past that. Never moves it back.
    func advanceReadPosition(convoID: String, to seq: Int64) throws {
        try metrics.measureWrite("advanceReadPosition", on: db) { db in
            try db.execute(sql: "UPDATE conversation SET read_up_to_seq = MAX(read_up_to_seq, MIN(?, last_seq)) WHERE id = ?",
                           arguments: [seq, convoID])
        }
    }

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
    /// A marked row's 1 is kept here too: an event exists past the marker,
    /// and this device cannot tell a real message there from the mark's 1.
    /// It goes once a marker reaches the newest seq, or with the journal's
    /// next count.
    ///
    /// `keepingMarkOn` names conversations the user marked unread again
    /// while the marker was on its way: their counts are worked out the
    /// same way, but the newer mark stays.
    public func noteRead(_ convoIDs: [String], upTo: [String: Int64], keepingMarkOn: Set<String> = []) throws {
        guard !convoIDs.isEmpty else { return }
        try metrics.measureWrite("noteRead", on: db) { db in
            for id in convoIDs {
                try self.throwIfSuspended()
                guard let original = try ConversationRecord.fetchOne(db, key: id) else { continue }
                var record = original
                let marker = upTo[id] ?? 0
                let storedUnreadBefore = try Self.recountUnread(db, convoID: id, after: original.readUpToSeq,
                                                                ownSender: ownSender)
                record.markedUnread = keepingMarkOn.contains(id) && original.markedUnread
                record.readUpToSeq = max(record.readUpToSeq, marker)
                let recount = try Self.recountUnread(db, convoID: id, after: record.readUpToSeq, ownSender: ownSender)
                let stored = try Int64.fetchOne(db, sql: "SELECT MAX(seq) FROM event WHERE convo_id = ?", arguments: [id]) ?? 0
                let covered = max(marker, stored)
                var notStored = 0
                if record.lastSeq > covered {
                    notStored = min(Int(record.lastSeq - covered), max(0, original.unreadCount - storedUnreadBefore))
                }
                record.unreadCount = recount + notStored
                try record.updateChanges(db, from: original)
            }
        }
    }

    /// Changes from the journal's marks feed, in order, and the cursor
    /// moved to `at` once they are saved (`nil` leaves it).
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
    ///
    /// `unmarkRetries` and `unmarkRetryEchoes`, when given, replace the
    /// unmarks owed to the journal and the marks whose change is still to
    /// come, in the same transaction: the cursor never moves past a change
    /// without the state that change settled.
    public func applyUnreadMarkChanges(_ changes: [UnreadMarkChange], advancingSinceTo at: Int64?,
                                       unmarkRetries: Set<String>? = nil,
                                       unmarkRetryEchoes: Set<String>? = nil) throws {
        try metrics.measureWrite("applyUnreadMarkChanges", on: db) { db in
            var pending = try Self.readPendingUnreadMarks(db)
            let pendingBefore = pending
            for change in changes {
                try self.throwIfSuspended()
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
            if let unmarkRetries { try Self.writeIDSet(db, key: Self.unmarkRetriesKey, unmarkRetries) }
            if let unmarkRetryEchoes { try Self.writeIDSet(db, key: Self.unmarkRetryEchoesKey, unmarkRetryEchoes) }
            if let at { try Self.advanceUnreadMarksSince(db, to: at) }
        }
    }

    /// Ids marked unread on the journal that had no row here yet.
    public func pendingUnreadMarks() throws -> Set<String> {
        try db.read { db in try Self.readPendingUnreadMarks(db) }
    }

    /// The unmarks still owed to the journal (`unmarkRetriesKey`).
    public func unmarkRetries() throws -> Set<String> {
        try db.read { db in try Self.readIDSet(db, key: Self.unmarkRetriesKey) }
    }

    /// Replaces the unmarks still owed to the journal.
    public func setUnmarkRetries(_ ids: Set<String>) throws {
        try metrics.measureWrite("setUnmarkRetries", on: db) { db in try Self.writeIDSet(db, key: Self.unmarkRetriesKey, ids) }
    }

    /// The owed unmarks whose mark's change is still to come
    /// (`unmarkRetryEchoesKey`).
    public func unmarkRetryEchoes() throws -> Set<String> {
        try db.read { db in try Self.readIDSet(db, key: Self.unmarkRetryEchoesKey) }
    }

    public func setUnmarkRetryEchoes(_ ids: Set<String>) throws {
        try metrics.measureWrite("setUnmarkRetryEchoes", on: db) { db in
            try Self.writeIDSet(db, key: Self.unmarkRetryEchoesKey, ids)
        }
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
        try readIDSet(db, key: pendingUnreadMarksKey)
    }

    private static func writePendingUnreadMarks(_ db: Database, _ ids: Set<String>) throws {
        try writeIDSet(db, key: pendingUnreadMarksKey, ids)
    }

    private static func readIDSet(_ db: Database, key: String) throws -> Set<String> {
        guard let raw = try String.fetchOne(db, sql: "SELECT value FROM meta WHERE key = ?", arguments: [key]),
              let ids = try? JSONDecoder().decode([String].self, from: Data(raw.utf8)) else { return [] }
        return Set(ids)
    }

    private static func writeIDSet(_ db: Database, key: String, _ ids: Set<String>) throws {
        if ids.isEmpty {
            try db.execute(sql: "DELETE FROM meta WHERE key = ?", arguments: [key])
            return
        }
        let data = try JSONEncoder().encode(ids.sorted())
        try setMeta(db, key: key, value: String(decoding: data, as: UTF8.self))
    }
}
