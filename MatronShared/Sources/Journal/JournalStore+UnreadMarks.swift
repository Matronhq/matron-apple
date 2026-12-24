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

    /// Changes from the journal's marks feed, in order, and the cursor
    /// moved to `at` once they are saved (`nil` leaves it: a `POST` answer).
    /// Conversations this device does not have are skipped.
    ///
    /// The change's `unread_count` is the journal's count after it, the
    /// mark's synthetic 1 included. It only ever lowers the stored message
    /// count, never raises it: a hello's changes are the journal's state
    /// now while the replay of the messages that made it is still to come,
    /// and those messages count themselves as they land. Lowering clears a
    /// count left over from a snapshot that included the mark.
    public func applyUnreadMarkChanges(_ changes: [UnreadMarkChange], advancingSinceTo at: Int64?) throws {
        try metrics.measureWrite("applyUnreadMarkChanges", on: db) { db in
            for change in changes {
                guard let original = try ConversationRecord.fetchOne(db, key: change.convoID) else { continue }
                var record = original
                record.markedUnread = change.markedUnread && original.parentConvoID == nil
                record.unreadCount = min(record.unreadCount, change.unreadCount)
                try record.updateChanges(db, from: original)
            }
            if let at { try Self.advanceUnreadMarksSince(db, to: at) }
        }
    }
}
