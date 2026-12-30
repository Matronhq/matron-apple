import Foundation
import GRDB
import MatronModels

/// One attachment waiting to be sent: the media twin of `OutboxRecord`.
///
/// A row is written before anything touches the network, with the file
/// moved into `MediaOutboxFiles.directory`, so a send made with no
/// connection (or a flaky one) is kept across relaunches and goes out by
/// itself when the connection returns. Each attempt uses the row's own
/// `localID`: the server folds it into the event's idempotency key, so a
/// resend of something that did land is dropped there and nothing arrives
/// twice. The row is deleted only when the own-sender journal frame
/// carrying its `blobRef` is applied.
///
/// Several attachments sent as one message are one row each, sharing
/// `createdAt` and ordered by `position`; their `batch*` fields tell the
/// receiving side to gather them back into one message.
public struct MediaOutboxRecord: Codable, FetchableRecord, PersistableRecord, Equatable, Sendable {
    public static let databaseTableName = "media_outbox"

    public typealias State = OutboxRecord.State

    public var localID: String
    public var convoID: String
    public var createdAt: Int64
    /// Order inside one message (rows that share `createdAt`).
    public var position: Int
    /// The file's name inside `MediaOutboxFiles.directory`. A name, not a
    /// path: the app's container can move between launches.
    public var file: String
    /// The wire kind: `"image"` or `"file"`.
    public var type: String
    public var name: String
    public var contentType: String
    public var size: Int
    public var caption: String?
    public var batchID: String?
    public var batchIndex: Int?
    public var batchTotal: Int?
    public var asFile: Bool
    /// Set once the bytes are uploaded, so a later attempt sends the same
    /// upload again instead of making another.
    public var blobRef: String?
    public var state: State
    public var attempts: Int
    public var lastError: String?

    public var created: Date { Date(timeIntervalSince1970: Double(createdAt) / 1000) }

    public var batch: AttachmentBatchTag? {
        guard let batchID, let batchIndex, let batchTotal else { return nil }
        return AttachmentBatchTag(id: batchID, index: batchIndex, total: batchTotal)
    }

    public var fileURL: URL { MediaOutboxFiles.url(for: file) }

    /// Which message a row belongs to. Every message queued in a
    /// conversation has a stamp of its own (`JournalStore.queueStamp`), so
    /// rows that share one were queued together. The batch tag does not say
    /// this: an attachment can carry one from an earlier send.
    public struct Message: Hashable, Sendable {
        let convoID: String
        let createdAt: Int64
    }
    public var message: Message { Message(convoID: convoID, createdAt: createdAt) }

    /// A recording the app made, as opposed to an audio file the user
    /// picked: the same test the timeline applies to a delivered row.
    public var isVoiceNote: Bool {
        type == "file" && contentType.lowercased().hasPrefix("audio/") && !asFile
    }

    public init(localID: String, convoID: String, createdAt: Int64, position: Int = 0, file: String,
                type: String, name: String, contentType: String, size: Int, caption: String? = nil,
                batch: AttachmentBatchTag? = nil, asFile: Bool = false, blobRef: String? = nil,
                state: State = .queued, attempts: Int = 0, lastError: String? = nil) {
        self.localID = localID
        self.convoID = convoID
        self.createdAt = createdAt
        self.position = position
        self.file = file
        self.type = type
        self.name = name
        self.contentType = contentType
        self.size = size
        self.caption = caption
        self.batchID = batch?.id
        self.batchIndex = batch?.index
        self.batchTotal = batch?.total
        self.asFile = asFile
        self.blobRef = blobRef
        self.state = state
        self.attempts = attempts
        self.lastError = lastError
    }

    enum CodingKeys: String, CodingKey {
        case position, file, type, name, size, caption, state, attempts
        case localID = "local_id"
        case convoID = "convo_id"
        case createdAt = "created_at"
        case contentType = "content_type"
        case batchID = "batch_id"
        case batchIndex = "batch_index"
        case batchTotal = "batch_total"
        case asFile = "as_file"
        case blobRef = "blob_ref"
        case lastError = "last_error"
    }
}

/// One attachment handed to `JournalSyncEngine.sendMedia`: a file the
/// caller owns (it is moved into the queue's folder) and how it travels.
public struct QueuedMediaAttachment: Sendable {
    public let fileURL: URL
    /// The wire kind: `"image"` or `"file"`.
    public let type: String
    public let name: String
    public let contentType: String
    public let asFile: Bool
    /// A tag carried over from an earlier, partly delivered send of the
    /// same message; `nil` lets the queue tag a multi-attachment message
    /// itself.
    public let batch: AttachmentBatchTag?
    /// The upload the caller already made of this file (voice mode
    /// uploads a note to get its words before it sends it); `nil` lets
    /// the queue upload it. The file is still moved into the queue.
    public let blobRef: String?

    public init(fileURL: URL, type: String, name: String, contentType: String,
                asFile: Bool = false, batch: AttachmentBatchTag? = nil, blobRef: String? = nil) {
        self.fileURL = fileURL
        self.type = type
        self.name = name
        self.contentType = contentType
        self.asFile = asFile
        self.batch = batch
        self.blobRef = blobRef
    }
}

/// Where queued attachments' bytes are kept until they are sent.
///
/// The apps point it at a folder in Application Support at launch
/// (`use(_:)`): tmp may be emptied by the system while the app isn't
/// running, and a queued send has to outlive that. Tests keep the tmp
/// default.
public enum MediaOutboxFiles {
    private final class Root: @unchecked Sendable {
        private let lock = NSLock()
        private var value = FileManager.default.temporaryDirectory
            .appendingPathComponent("media-outbox", isDirectory: true)
        var directory: URL {
            get { lock.lock(); defer { lock.unlock() }; return value }
            set { lock.lock(); value = newValue; lock.unlock() }
        }
    }
    private static let root = Root()

    public static var directory: URL { root.directory }

    /// Points the queue at `directory` (created if missing, and kept out of
    /// device backups). Call once, at launch, before anything is queued.
    public static func use(_ directory: URL) {
        var directory = directory
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? directory.setResourceValues(values)
        root.directory = directory
    }

    public static func url(for file: String) -> URL {
        directory.appendingPathComponent(file)
    }

    /// Moves `source` into the queue's folder under a name made from
    /// `localID`, and returns that name. Falls back to a copy when the move
    /// fails (another volume).
    public static func adopt(_ source: URL, localID: String) throws -> String {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let ext = source.pathExtension
        let file = ext.isEmpty ? localID : "\(localID).\(ext)"
        let destination = url(for: file)
        try? fm.removeItem(at: destination)
        do {
            try fm.moveItem(at: source, to: destination)
        } catch {
            try fm.copyItem(at: source, to: destination)
            try? fm.removeItem(at: source)
        }
        return file
    }

    public static func remove(_ file: String) {
        try? FileManager.default.removeItem(at: url(for: file))
    }

    /// Deletes every queued file (sign-out: nothing the old account queued
    /// may be left for the next one).
    public static func removeAll() {
        let fm = FileManager.default
        for entry in (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [] {
            try? fm.removeItem(at: entry)
        }
    }

}

extension JournalStore {
    static func createMediaOutbox(_ db: Database) throws {
        try db.create(table: "media_outbox", options: [.ifNotExists]) { t in
            t.column("local_id", .text).primaryKey()
            t.column("convo_id", .text).notNull().indexed()
            t.column("created_at", .integer).notNull()
            t.column("position", .integer).notNull().defaults(to: 0)
            t.column("file", .text).notNull()
            t.column("type", .text).notNull()
            t.column("name", .text).notNull()
            t.column("content_type", .text).notNull()
            t.column("size", .integer).notNull()
            t.column("caption", .text)
            t.column("batch_id", .text)
            t.column("batch_index", .integer)
            t.column("batch_total", .integer)
            t.column("as_file", .boolean).notNull().defaults(to: false)
            t.column("blob_ref", .text)
            t.column("state", .text).notNull().defaults(to: "queued")
            t.column("attempts", .integer).notNull().defaults(to: 0)
            t.column("last_error", .text)
        }
    }

    private static func mediaOutboxOrdered(_ request: QueryInterfaceRequest<MediaOutboxRecord>)
        -> QueryInterfaceRequest<MediaOutboxRecord> {
        request.order(Column("created_at").asc, Column("position").asc, Column("local_id").asc)
    }

    /// The time to give the next message queued in `convoID`: `now`, or
    /// just after the last one still queued there. Text and attachments
    /// share it, so they go out in the order they were queued also within
    /// one millisecond and when the clock has been set back, and no two
    /// messages of a conversation have the same one.
    static func queueStamp(_ db: Database, convoID: String, now: Date) throws -> Int64 {
        let nowMs = Int64(now.timeIntervalSince1970 * 1000)
        let last = try Int64.fetchOne(db, sql: """
            SELECT MAX(created_at) FROM (
                SELECT created_at FROM outbox WHERE convo_id = ?
                UNION ALL SELECT created_at FROM media_outbox WHERE convo_id = ?)
            """, arguments: [convoID, convoID])
        return max(nowMs, last.map { $0 + 1 } ?? nowMs)
    }

    /// Enqueues the attachments of one message, in one transaction, under
    /// one `queueStamp` in place of the `createdAt` they come with.
    public func mediaOutboxEnqueue(_ message: [MediaOutboxRecord], now: Date) throws {
        guard let convoID = message.first?.convoID else { return }
        try metrics.measureWrite("mediaOutboxEnqueue", on: db) { db in
            let createdAt = try Self.queueStamp(db, convoID: convoID, now: now)
            for var row in message {
                row.createdAt = createdAt
                try row.insert(db, onConflict: .ignore)
            }
        }
    }

    /// Stores rows as they are. Idempotent on `localID`.
    public func mediaOutboxInsert(_ rows: [MediaOutboxRecord]) throws {
        try metrics.measureWrite("mediaOutboxInsert", on: db) { db in
            for row in rows { try row.insert(db, onConflict: .ignore) }
        }
    }

    /// Every queued attachment across all conversations, oldest first: the
    /// send order. Failed rows are left out; they move again only when the
    /// user retries them.
    public func mediaOutboxPending() throws -> [MediaOutboxRecord] {
        try db.read { db in
            try Self.mediaOutboxOrdered(
                MediaOutboxRecord.filter(Column("state") == MediaOutboxRecord.State.queued.rawValue)
            ).fetchAll(db)
        }
    }

    public func mediaOutboxRow(localID: String) throws -> MediaOutboxRecord? {
        try db.read { db in try MediaOutboxRecord.fetchOne(db, key: localID) }
    }

    public func mediaOutboxSetBlobRef(localID: String, blobRef: String) throws {
        try metrics.measureWrite("mediaOutboxSetBlobRef", on: db) { db in
            try db.execute(sql: "UPDATE media_outbox SET blob_ref = ? WHERE local_id = ?",
                           arguments: [blobRef, localID])
        }
    }

    public func mediaOutboxMarkAttempt(localID: String) throws {
        try metrics.measureWrite("mediaOutboxMarkAttempt", on: db) { db in
            try db.execute(sql: "UPDATE media_outbox SET attempts = attempts + 1 WHERE local_id = ?",
                           arguments: [localID])
        }
    }

    /// Matches a row and the rows queued with it as one message
    /// (`MediaOutboxRecord.message`). Attachments sent together fail, retry
    /// and are discarded together, so a message is never split. Binds the
    /// local id.
    static let mediaOutboxSameMessage =
        "(convo_id, created_at) = (SELECT convo_id, created_at FROM media_outbox WHERE local_id = ?)"

    /// The local ids of the row and the rows queued with it as one message,
    /// in send order. Empty when there is no such row.
    public func mediaOutboxMessageIDs(localID: String) throws -> [String] {
        try db.read { db in
            try String.fetchAll(
                db, sql: "SELECT local_id FROM media_outbox WHERE \(Self.mediaOutboxSameMessage) ORDER BY position, local_id",
                arguments: [localID])
        }
    }

    public func mediaOutboxMarkFailed(localID: String, error: String?) throws {
        try metrics.measureWrite("mediaOutboxMarkFailed", on: db) { db in
            try db.execute(sql: "UPDATE media_outbox SET state = 'failed', last_error = ? WHERE \(Self.mediaOutboxSameMessage)",
                           arguments: [error, localID])
        }
    }

    /// Back to queued, for the user's retry. An upload it already has is
    /// kept and sent again.
    public func mediaOutboxRequeue(localID: String) throws {
        try metrics.measureWrite("mediaOutboxRequeue", on: db) { db in
            try db.execute(sql: "UPDATE media_outbox SET state = 'queued', last_error = NULL WHERE \(Self.mediaOutboxSameMessage)",
                           arguments: [localID])
        }
    }

    /// Removes a row and its file (the user discarded the send).
    public func mediaOutboxDelete(localID: String) throws {
        try metrics.measureWrite("mediaOutboxDelete", on: db) { db in
            // Read before the delete: the match looks the row up.
            let files = try String.fetchAll(db, sql: "SELECT file FROM media_outbox WHERE \(Self.mediaOutboxSameMessage)",
                                            arguments: [localID])
            let ids = try String.fetchAll(db, sql: "SELECT local_id FROM media_outbox WHERE \(Self.mediaOutboxSameMessage)",
                                          arguments: [localID])
            for id in ids {
                try db.execute(sql: "DELETE FROM media_outbox WHERE local_id = ?", arguments: [id])
            }
            if !files.isEmpty {
                db.afterNextTransaction(onCommit: { _ in files.forEach(MediaOutboxFiles.remove) }, onRollback: { _ in })
            }
        }
    }

    /// Delivery confirmation: the own-sender file or image event carrying
    /// `blobRef` has been stored, so the row that sent that upload is done.
    /// Runs inside the caller's transaction, so the stored event and the
    /// row's removal commit together; the file goes once that commits.
    ///
    /// Only a row that has been written to a socket qualifies. With
    /// `journaledAtMs` (an event that came back through history rather
    /// than live), only a row created at or before it: an old event can't
    /// confirm a newer send.
    @discardableResult
    static func mediaOutboxConfirm(_ db: Database, convoID: String, blobRef: String,
                                   journaledAtMs: Int64? = nil) throws -> String? {
        var request = MediaOutboxRecord
            .filter(Column("convo_id") == convoID)
            .filter(Column("blob_ref") == blobRef)
            .filter(Column("attempts") > 0)
        if let journaledAtMs { request = request.filter(Column("created_at") <= journaledAtMs) }
        guard let row = try mediaOutboxOrdered(request).fetchOne(db) else { return nil }
        try row.delete(db)
        let file = row.file
        db.afterNextTransaction(onCommit: { _ in MediaOutboxFiles.remove(file) }, onRollback: { _ in })
        return row.localID
    }

    /// `mediaOutboxConfirm` in a transaction of its own, for tests.
    @discardableResult
    func mediaOutboxConfirm(convoID: String, blobRef: String) throws -> String? {
        try metrics.measureWrite("mediaOutboxConfirm", on: db) { db in
            try Self.mediaOutboxConfirm(db, convoID: convoID, blobRef: blobRef)
        }
    }

    /// Live stream of one conversation's queued and failed attachments,
    /// oldest first. The timeline draws them as pending bubbles.
    public func mediaOutboxStream(convoID: String) -> AsyncStream<[MediaOutboxRecord]> {
        let observation = ValueObservation.measuredTrackingConstantRegion("mediaOutboxStream", in: metrics) { db in
            try Self.mediaOutboxOrdered(MediaOutboxRecord.filter(Column("convo_id") == convoID)).fetchAll(db)
        }
        return Self.stream(observation, in: db)
    }
}
