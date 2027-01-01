import Foundation
import GRDB
import MatronModels

// Mission cache (spec 2026-09-10 missions-milestones). Records and queries
// for the `mission` / `milestone` / `mission_conversation` tables created by
// migration v10 (JournalStore.swift). Filled from GET /missions and
// GET /missions/:id by `MissionsSync` — never from the event log.

/// Sorted keys: the same value always encodes to the same text, so a
/// record built from an unchanged mission equals its stored row and the
/// write can be skipped (`saveChanged`).
private let missionsEncoder: JSONEncoder = {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    return encoder
}()
private let missionsDecoder = JSONDecoder()

private func ms(_ d: Date) -> Int64 { Int64(d.timeIntervalSince1970 * 1000) }
private func ms(_ d: Date?) -> Int64? { d.map { Int64($0.timeIntervalSince1970 * 1000) } }
private func date(_ v: Int64) -> Date { Date(timeIntervalSince1970: Double(v) / 1000) }
private func date(_ v: Int64?) -> Date? { v.map { Date(timeIntervalSince1970: Double($0) / 1000) } }

public struct MissionRecord: Codable, FetchableRecord, PersistableRecord, Equatable, Sendable {
    public static let databaseTableName = "mission"
    public var id: String; public var num: Int; public var state: String
    public var title: String; public var body: String
    public var closeSummary: String?; public var closedBy: String?; public var closedOverOpenItems: Int
    public var originConvoId: String; public var originDeviceId: Int64; public var createdBy: String
    public var createdAt: Int64; public var updatedAt: Int64
    public var lastMilestoneAt: Int64?; public var closedAt: Int64?
    public var openItems: Int; public var needsYou: Int; public var conversationCount: Int
    public var milestoneCount: Int; public var lastMilestoneJson: String?
    public var status: String?; public var statusBy: String?; public var statusUpdatedAt: Int64?
    public var projectId: String?; public var projectNum: Int?; public var activity: String?
    /// The server's own last-activity timestamp (spec 2026-09-30 §2). See
    /// `Mission.lastActivityAt` (R3).
    public var lastActivityAt: Int64?
    /// See `Mission.name`. Nullable: rows cached before `mission_names`.
    public var name: String?
    /// See `Mission.statusContributor`. Nullable: added by the
    /// `contributors` migration.
    public var statusContributor: String?

    enum CodingKeys: String, CodingKey {
        case id, num, state, title, body, status, activity, name
        case statusContributor = "status_contributor"
        case closeSummary = "close_summary", closedBy = "closed_by", closedOverOpenItems = "closed_over_open_items"
        case originConvoId = "origin_convo_id", originDeviceId = "origin_device_id", createdBy = "created_by"
        case createdAt = "created_at", updatedAt = "updated_at", lastMilestoneAt = "last_milestone_at"
        case closedAt = "closed_at", openItems = "open_items", needsYou = "needs_you"
        case conversationCount = "conversation_count", milestoneCount = "milestone_count"
        case lastMilestoneJson = "last_milestone_json"
        case statusBy = "status_by", statusUpdatedAt = "status_updated_at"
        case projectId = "project_id", projectNum = "project_num"
        case lastActivityAt = "last_activity_at"
    }

    /// Codable mirror of `MissionLastMilestone` with wire-shaped keys, so
    /// the stored JSON reads the same as the payload it came from.
    private struct LastMilestone: Codable {
        var num: Int; var title: String; var kind: String; var createdAt: Int64
        enum CodingKeys: String, CodingKey { case num, title, kind; case createdAt = "created_at" }
    }

    public init(_ m: Mission) {
        id = m.id; num = m.num; state = m.state.rawValue; title = m.title; body = m.body
        closeSummary = m.closeSummary; closedBy = m.closedBy?.rawValue; closedOverOpenItems = m.closedOverOpenItems
        originConvoId = m.originConvoID; originDeviceId = m.originDeviceID; createdBy = m.createdBy.rawValue
        createdAt = ms(m.createdAt); updatedAt = ms(m.updatedAt)
        lastMilestoneAt = ms(m.lastMilestoneAt); closedAt = ms(m.closedAt)
        openItems = m.openItems; needsYou = m.needsYou; conversationCount = m.conversationCount
        milestoneCount = m.milestoneCount
        lastMilestoneJson = m.lastMilestone.flatMap {
            let l = LastMilestone(num: $0.num, title: $0.title, kind: $0.kind.rawValue, createdAt: ms($0.createdAt))
            return (try? String(data: missionsEncoder.encode(l), encoding: .utf8)) ?? nil
        }
        status = m.status; statusBy = m.statusBy?.rawValue; statusUpdatedAt = ms(m.statusUpdatedAt)
        projectId = m.projectID; projectNum = m.projectNum; activity = m.activity?.rawValue
        lastActivityAt = ms(m.lastActivityAt); name = m.name
        statusContributor = m.statusContributor
    }

    public var mission: Mission {
        let last = lastMilestoneJson
            .flatMap { $0.data(using: .utf8) }
            .flatMap { try? missionsDecoder.decode(LastMilestone.self, from: $0) }
            .flatMap { l -> MissionLastMilestone? in
                guard let kind = MilestoneKind(rawValue: l.kind) else { return nil }
                return MissionLastMilestone(num: l.num, title: l.title, kind: kind, createdAt: date(l.createdAt))
            }
        return Mission(id: id, num: num, state: MissionState(rawValue: state) ?? .open, title: title, body: body,
                       closeSummary: closeSummary, closedBy: closedBy.flatMap(ItemAuthor.init(rawValue:)),
                       closedOverOpenItems: closedOverOpenItems, originConvoID: originConvoId,
                       originDeviceID: originDeviceId, createdBy: ItemAuthor(rawValue: createdBy) ?? .agent,
                       createdAt: date(createdAt), updatedAt: date(updatedAt),
                       lastMilestoneAt: date(lastMilestoneAt), closedAt: date(closedAt),
                       openItems: openItems, needsYou: needsYou, conversationCount: conversationCount,
                       milestoneCount: milestoneCount, lastMilestone: last,
                       status: status, statusBy: statusBy.flatMap(ItemAuthor.init(rawValue:)),
                       statusUpdatedAt: date(statusUpdatedAt),
                       projectID: projectId, projectNum: projectNum, activity: activity.flatMap(MissionActivity.init(rawValue:)),
                       lastActivityAt: date(lastActivityAt), name: name, statusContributor: statusContributor)
    }
}

public struct MilestoneRecord: Codable, FetchableRecord, PersistableRecord, Equatable, Sendable {
    public static let databaseTableName = "milestone"
    public var id: String; public var missionId: String; public var num: Int; public var kind: String
    public var title: String; public var body: String; public var convoId: String; public var seq: Int64
    public var deviceId: Int64; public var createdBy: String; public var createdAt: Int64
    /// The milestone's contributor as JSON; `nil` for the user's own side.
    /// Nullable: added by the `contributors` migration.
    public var contributorJson: String?

    enum CodingKeys: String, CodingKey {
        case id, num, kind, title, body, seq
        case contributorJson = "contributor_json"
        case missionId = "mission_id", convoId = "convo_id", deviceId = "device_id"
        case createdBy = "created_by", createdAt = "created_at"
    }

    public init(_ m: Milestone) {
        id = m.id; missionId = m.missionID; num = m.num; kind = m.kind.rawValue; title = m.title
        body = m.body; convoId = m.convoID; seq = m.seq; deviceId = m.deviceID
        createdBy = m.createdBy.rawValue; createdAt = ms(m.createdAt)
        contributorJson = m.contributor
            .flatMap { try? missionsEncoder.encode($0) }
            .flatMap { String(data: $0, encoding: .utf8) }
    }

    public var milestone: Milestone {
        Milestone(id: id, missionID: missionId, num: num, kind: MilestoneKind(rawValue: kind) ?? .progress,
                  title: title, body: body, convoID: convoId, seq: seq, deviceID: deviceId,
                  createdBy: ItemAuthor(rawValue: createdBy) ?? .agent, createdAt: date(createdAt),
                  contributor: contributorJson
                      .flatMap { $0.data(using: .utf8) }
                      .flatMap { try? missionsDecoder.decode(Contributor.self, from: $0) })
    }
}

public struct MissionConversationRecord: Codable, FetchableRecord, PersistableRecord, Equatable, Sendable {
    public static let databaseTableName = "mission_conversation"
    public var missionId: String; public var convoId: String
    public var title: String; public var box: String?; public var state: String
    public var joinedAt: Int64?; public var endedAt: Int64?; public var how: String?
    /// Nullable: rows cached before v14 have no value (read as false).
    public var isCurrent: Bool?
    public var parentConvoId: String?; public var subchatCount: Int?
    /// `other_missions` as JSON (`[MissionOtherLink]`); nil when empty.
    public var otherMissionsJson: String?
    /// See `MissionConversation.autoTitle`. Nullable: rows cached before
    /// `mission_names`.
    public var autoTitle: String?
    enum CodingKeys: String, CodingKey {
        case title, box, state, how
        case autoTitle = "auto_title"
        case missionId = "mission_id", convoId = "convo_id"
        case joinedAt = "joined_at", endedAt = "ended_at", isCurrent = "is_current"
        case parentConvoId = "parent_convo_id", subchatCount = "subchat_count"
        case otherMissionsJson = "other_missions_json"
    }
    public init(missionID: String, _ c: MissionConversation) {
        missionId = missionID; convoId = c.id; title = c.title; box = c.box; state = c.state
        joinedAt = ms(c.joinedAt); endedAt = ms(c.endedAt); how = c.how; isCurrent = c.isCurrent
        parentConvoId = c.parentConvoID; subchatCount = c.subchatCount
        otherMissionsJson = c.otherMissions.isEmpty ? nil
            : (try? missionsEncoder.encode(c.otherMissions)).map { String(decoding: $0, as: UTF8.self) }
        autoTitle = c.autoTitle
    }
    public var conversation: MissionConversation {
        MissionConversation(id: convoId, title: title, box: box, state: state, isCurrent: isCurrent ?? false,
                            joinedAt: date(joinedAt), endedAt: date(endedAt), how: how,
                            parentConvoID: parentConvoId, subchatCount: subchatCount ?? 0,
                            otherMissions: otherMissionsJson.flatMap {
                                try? missionsDecoder.decode([MissionOtherLink].self, from: Data($0.utf8))
                            } ?? [],
                            autoTitle: autoTitle)
    }
}

extension JournalStore {
    // MARK: Missions

    /// Open missions sort newest-activity first with never-checkpointed
    /// missions last (`last_milestone_at DESC NULLS LAST, created_at DESC`,
    /// the journal's own order); closed ones sort newest-closed first.
    /// SQLite has no NULLS LAST, so the `IS NULL` term does it.
    private static func missionsRequest(_ state: MissionState?) -> SQLRequest<MissionRecord> {
        switch state {
        case .some(.closed):
            return SQLRequest<MissionRecord>(sql: "SELECT * FROM mission WHERE state = 'closed' ORDER BY closed_at DESC, num DESC")
        case .some(.open):
            return SQLRequest<MissionRecord>(sql: """
                SELECT * FROM mission WHERE state = 'open'
                ORDER BY last_milestone_at IS NULL, last_milestone_at DESC, created_at DESC
                """)
        case .none:
            // `state DESC` puts 'open' before 'closed' (SQLite: 'closed' <
            // 'open'). The sole caller (`MissionsDashboardViewModel.start()`)
            // re-sorts everything through `MissionsDashboardAssembly.assemble`,
            // but a future direct consumer of `missions(state: nil)` must not
            // silently get closed-first (MINOR-6).
            return SQLRequest<MissionRecord>(sql: """
                SELECT * FROM mission
                ORDER BY state DESC, last_milestone_at IS NULL, last_milestone_at DESC, created_at DESC
                """)
        }
    }

    /// `closed` and `recounting` name missions this device knows better
    /// than an answer that left the journal earlier: the first are stored
    /// closed, the second with needs-you counted from the stored items.
    ///
    /// A row older than the stored one is left out: a list read landed
    /// while this answer was on its way, and the next asks only for what
    /// came after that, so nothing would put the newer row back.
    public func upsertMissions(_ missions: [Mission], closed: Set<String> = [], recounting: Set<String> = []) throws {
        guard !missions.isEmpty else { return }
        try metrics.measureWrite("upsertMissions", on: db) { db in
            try Self.saveChanged(missions.map(MissionRecord.init), db: db, key: \.id, checkSuspended: self.throwIfSuspended,
                                 keep: { $0.updatedAt > $1.updatedAt })
            try Self.applyKnown(closed: closed, recounting: recounting, db: db)
        }
    }

    private static func applyKnown(closed: Set<String>, recounting: Set<String>, db: Database) throws {
        for id in closed { try markMissionClosed(id: id, db: db) }
        for id in recounting {
            if let count = try staleNeedsYou(missionID: id, db: db) { try setNeedsYou(count, missionID: id, db: db) }
        }
    }

    /// Saves the records that differ from their stored rows, and only
    /// those. The mission and project refreshes resend every row each
    /// time, mostly unchanged, and an identical `save()` is still a write:
    /// every observation of the table would re-read it (each of the
    /// dashboard's mission streams is a full-table read) only to find
    /// nothing new. Skipping them leaves a refresh that changed nothing
    /// with no write at all.
    ///
    /// With no write, nothing in here would notice a suspension either:
    /// `checkSuspended` (`throwIfSuspended`) runs on both sides of the read.
    ///
    /// `keep`, given the stored row and the one to save: whether to leave
    /// the stored one. Returns the keys it saved.
    @discardableResult
    static func saveChanged<R: FetchableRecord & PersistableRecord & Equatable>(
        _ records: [R], db: Database, key: (R) -> String, checkSuspended: () throws -> Void,
        keep: (R, R) -> Bool = { _, _ in false }
    ) throws -> Set<String> {
        guard !records.isEmpty else { return [] }
        try checkSuspended()
        let stored = try R.fetchAll(db, keys: records.map(key))
        try checkSuspended()
        let byKey = Dictionary(stored.map { (key($0), $0) }, uniquingKeysWith: { first, _ in first })
        var saved: Set<String> = []
        for record in records {
            let stored = byKey[key(record)]
            guard stored != record, stored.map({ !keep($0, record) }) ?? true else { continue }
            try record.save(db)
            saved.insert(key(record))
        }
        return saved
    }

    /// The keys of `records` that differ from their stored rows, read on a
    /// reader. A full-list refresh compares every row it was sent, and on a
    /// cold page cache those reads take seconds; done inside the write they
    /// held the writer, and every journal write queued behind them. The
    /// write then passes only these to `saveChanged`, which compares them
    /// again on the writer, so a row changed in between is still judged on
    /// what is stored. A row that matched here and was changed in between
    /// is left as the newer write made it.
    static func changedKeys<R: FetchableRecord & TableRecord & Equatable>(
        _ records: [R], in reader: any DatabaseReader, key: (R) -> String
    ) throws -> Set<String> {
        guard !records.isEmpty else { return [] }
        let stored = try reader.read { db in try R.fetchAll(db, keys: records.map(key)) }
        let byKey = Dictionary(stored.map { (key($0), $0) }, uniquingKeysWith: { first, _ in first })
        return Set(records.filter { byKey[key($0)] != $0 }.map(key))
    }

    /// The full-list refresh's write (`MissionsSync.refreshOnce`) IS
    /// authoritative — `GET /missions` always answers with the complete
    /// set — so unlike `upsertMissions` (used by the detail/marker path,
    /// which only ever touches one mission at a time) a mission cached
    /// locally but absent from `missions` no longer exists for this
    /// device and must not linger (CodeRabbit #209 MAJOR). One
    /// transaction: upsert the given rows, then delete every cached
    /// `mission` row outside that set along with its dependent cache rows
    /// — `milestone`/`mission_conversation` have no `ON DELETE CASCADE`
    /// (plain columns, no FK declared in the v10 migration), so those two
    /// tables are swept explicitly.
    ///
    /// `protectedIDs` (fix round 2, H1): a list `GET` can be in flight
    /// when a mission that didn't exist yet at request time is created
    /// and a marker-driven `refreshMission(id:)` detail fetch for it
    /// completes FIRST — without an exclusion, this call then sees that
    /// mission absent from `missions` (the list response predates it)
    /// and deletes the row the detail fetch just wrote, milestones and
    /// conversations included. `MissionsSync` passes the ids it has
    /// upserted via the detail path since this list fetch started, so
    /// they survive the stale-id sweep even though `missions` doesn't
    /// name them. A listed row that is newer than the protected one still
    /// lands: the detail answer may be the one that left the journal first.
    ///
    /// `closed` and `recounting`: as `upsertMissions`.
    /// `watermark`: see `ListWatermark`; nil leaves the stored one.
    public func replaceMissions(_ missions: [Mission], keeping protectedIDs: Set<String> = [],
                                closed: Set<String> = [], recounting: Set<String> = [],
                                watermark: Date? = nil) throws {
        let records = missions.map(MissionRecord.init)
        let changed = try Self.changedKeys(records, in: db, key: \.id)
        try metrics.measureWrite("replaceMissions", on: db) { db in
            try ListWatermark.missions.move(to: watermark, db)
            let ids = Set(missions.map(\.id)).union(protectedIDs)
            // Fix round 3, N3: `protectedIDs` keeps a protected id from
            // being DELETED, but a stale list row for it was still
            // upserted here on top of whatever a concurrent detail fetch
            // (or a user close) just wrote — reverting the row to the
            // older snapshot until the next refresh. Skip the upsert for
            // any id this call is protecting, unless the list has a later
            // version of it.
            let saved = try Self.saveChanged(records.filter { changed.contains($0.id) }, db: db, key: \.id,
                                             checkSuspended: self.throwIfSuspended,
                                             keep: { protectedIDs.contains($1.id) && $0.updatedAt >= $1.updatedAt })
            // A protected row is newer than the recount as well as the list.
            try Self.applyKnown(closed: closed, recounting: recounting.subtracting(protectedIDs.subtracting(saved)), db: db)
            let staleIDs = try String.fetchAll(
                db, MissionRecord.filter(!ids.contains(Column("id"))).select(Column("id"), as: String.self))
            guard !staleIDs.isEmpty else { return }
            try MissionRecord.filter(keys: staleIDs).deleteAll(db)
            try MilestoneRecord.filter(staleIDs.contains(Column("mission_id"))).deleteAll(db)
            try MissionConversationRecord.filter(staleIDs.contains(Column("mission_id"))).deleteAll(db)
            // Fix round 2, L2: tracker rows must stop pointing at a
            // mission that no longer exists in the cache, or a mission-
            // page item lookup (`items(missionID:)`) and the item's own
            // `missionID`/`missionNum` badge resolve a dangling id.
            try ItemRecord.filter(staleIDs.contains(Column("mission_id")))
                .updateAll(db, Column("mission_id").set(to: nil as String?), Column("mission_num").set(to: nil as Int?))
        }
    }

    /// Stores the missions that changed since `since`, which is the stored
    /// watermark they were asked with. They complete a list that was whole
    /// then, so they land only while it is still the watermark: after a
    /// wipe, on their own, they would pass for every mission there is.
    /// Returns whether they did. The rest: as `replaceMissions`.
    public func mergeMissionChanges(_ missions: [Mission], since: Date, keeping protectedIDs: Set<String> = [],
                                    closed: Set<String> = [], recounting: Set<String> = [],
                                    watermark: Date? = nil) throws -> Bool {
        let records = missions.map(MissionRecord.init)
        return try metrics.measureWrite("mergeMissionChanges", on: db) { db in
            try self.throwIfSuspended()
            guard try ListWatermark.missions.value(db) == since else { return false }
            let saved = try Self.saveChanged(records, db: db, key: \.id, checkSuspended: self.throwIfSuspended,
                                             keep: { protectedIDs.contains($1.id) && $0.updatedAt >= $1.updatedAt })
            try Self.applyKnown(closed: closed, recounting: recounting.subtracting(protectedIDs.subtracting(saved)), db: db)
            try ListWatermark.missions.move(to: watermark, db)
            return true
        }
    }

    public func listWatermark(_ list: ListWatermark) throws -> Date? {
        try db.read { try list.value($0) }
    }

    /// Whether this device holds any mission at all.
    public func hasMissions() throws -> Bool {
        try db.read { db in try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM mission)") ?? false }
    }

    /// Marks a stored mission closed; nothing else about it changes.
    public func markMissionClosed(id: String) throws {
        try metrics.measureWrite("markMissionClosed", on: db) { db in
            try self.throwIfSuspended()
            try Self.markMissionClosed(id: id, db: db)
        }
    }

    private static func markMissionClosed(id: String, db: Database) throws {
        try db.execute(sql: "UPDATE mission SET state = 'closed' WHERE id = ? AND state <> 'closed'", arguments: [id])
    }

    /// Sets a mission's needs-you count from the stored items: its open ones
    /// waiting on the user, which is what the journal counts. Writes only
    /// when the count differs.
    public func recountNeedsYou(missionID: String) throws {
        try throwIfSuspended()
        guard let count = try db.read({ db in try Self.staleNeedsYou(missionID: missionID, db: db) }) else { return }
        try metrics.measureWrite("recountNeedsYou", on: db) { db in
            try self.throwIfSuspended()
            try Self.setNeedsYou(count, missionID: missionID, db: db)
        }
    }

    /// The count from the stored items, when the stored mission has another.
    private static func staleNeedsYou(missionID: String, db: Database) throws -> Int? {
        let count = try Int.fetchOne(db, sql: """
            SELECT COUNT(*) FROM item WHERE mission_id = ? AND state = 'open' AND awaiting = 'user'
            """, arguments: [missionID]) ?? 0
        let stored = try Int.fetchOne(db, sql: "SELECT needs_you FROM mission WHERE id = ?", arguments: [missionID])
        return stored == nil || stored == count ? nil : count
    }

    private static func setNeedsYou(_ count: Int, missionID: String, db: Database) throws {
        try db.execute(sql: "UPDATE mission SET needs_you = ? WHERE id = ?", arguments: [count, missionID])
    }

    public func missions(state: MissionState?) throws -> [Mission] {
        try db.read { db in try Self.missionsRequest(state).fetchAll(db).map(\.mission) }
    }

    /// `removeDuplicates()`: the Missions dashboard fans out a detail
    /// refresh across every open mission on each distinct emission — the
    /// `mission`/`milestone`/`mission_conversation` tables share one
    /// database, so an unrelated write elsewhere in the same transaction
    /// (or a `save()` that reassigns identical values) can re-trigger this
    /// observation with a `[Mission]` equal to what it just delivered.
    /// `MissionsDashboardViewModel` only ever re-derives view state from the
    /// array's contents on each emission (never counts emissions or reacts
    /// to one arriving), so a suppressed no-op emission changes nothing
    /// there either.
    public func missionsStream(state: MissionState?) -> AsyncStream<[Mission]> {
        Self.stream(ValueObservation.measuredTrackingConstantRegion("missionsStream.state", in: metrics) { db in try Self.missionsRequest(state).fetchAll(db).map(\.mission) }
            .removeDuplicates(), in: db)
    }

    public func mission(id: String) throws -> Mission? {
        try db.read { db in try MissionRecord.fetchOne(db, key: id)?.mission }
    }

    /// Lookup by the human-facing `#N`. Numbers are unique across items,
    /// missions and milestones, so at most one row can match.
    public func mission(num: Int) throws -> Mission? {
        try db.read { db in try MissionRecord.filter(Column("num") == num).order(Column("id")).fetchOne(db)?.mission }
    }

    public func missionStream(id: String) -> AsyncStream<Mission?> {
        Self.stream(ValueObservation.measuredTrackingConstantRegion("missionStream", in: metrics) { db in try MissionRecord.fetchOne(db, key: id)?.mission }, in: db)
    }

    // MARK: Milestones

    /// Wholesale replace for one mission, mirroring `replaceComments`: the
    /// detail fetch is the authority, so a milestone the server no longer
    /// returns (sieved, or the mission repointed) must not linger.
    public func replaceMilestones(missionID: String, _ milestones: [Milestone]) throws {
        try metrics.measureWrite("replaceMilestones", on: db) { db in
            let keep = milestones.map(\.id)
            try MilestoneRecord.filter(Column("mission_id") == missionID && !keep.contains(Column("id"))).deleteAll(db)
            try Self.saveChanged(milestones.map(MilestoneRecord.init), db: db, key: \.id, checkSuspended: self.throwIfSuspended)
        }
    }

    /// Additive — the project detail's `recent_milestones` span several
    /// missions, so it cannot replace any one mission's list.
    public func upsertMilestones(_ milestones: [Milestone]) throws {
        guard !milestones.isEmpty else { return }
        try metrics.measureWrite("upsertMilestones", on: db) { db in
            try Self.saveChanged(milestones.map(MilestoneRecord.init), db: db, key: \.id, checkSuspended: self.throwIfSuspended)
        }
    }

    private static func milestonesForMission(_ missionID: String) -> QueryInterfaceRequest<MilestoneRecord> {
        MilestoneRecord.filter(Column("mission_id") == missionID)
            .order(Column("created_at").desc, Column("num").desc)
    }

    public func milestones(missionID: String) throws -> [Milestone] {
        try db.read { db in try Self.milestonesForMission(missionID).fetchAll(db).map(\.milestone) }
    }

    public func milestonesStream(missionID: String) -> AsyncStream<[Milestone]> {
        Self.stream(ValueObservation.measuredTrackingConstantRegion("milestonesStream", in: metrics) { db in try Self.milestonesForMission(missionID).fetchAll(db).map(\.milestone) }, in: db)
    }

    /// The per-conversation view (`GET /milestones?convo=`), newest first.
    /// Kept and tested even though no surface consumes it yet — same
    /// reasoning as `JournalAPI.milestones(convoID:)` (MINOR-1).
    public func milestones(convoID: String) throws -> [Milestone] {
        try db.read { db in
            try MilestoneRecord.filter(Column("convo_id") == convoID).order(Column("seq").desc).fetchAll(db).map(\.milestone)
        }
    }

    // MARK: Conversations of a mission

    /// A conversation has at most one current mission, so a row marked
    /// current here un-marks that conversation's rows under every OTHER
    /// mission. After a switch only the new mission's detail is refetched;
    /// without this the old mission's cached row would still claim to be
    /// current too, and the title tap could open it (PR 278 review).
    public func replaceMissionConversations(missionID: String, _ conversations: [MissionConversation]) throws {
        try metrics.measureWrite("replaceMissionConversations", on: db) { db in
            let keep = conversations.map(\.id)
            try MissionConversationRecord
                .filter(Column("mission_id") == missionID && !keep.contains(Column("convo_id")))
                .deleteAll(db)
            let stored = try MissionConversationRecord.filter(Column("mission_id") == missionID).fetchAll(db)
            let byConvo = Dictionary(stored.map { ($0.convoId, $0) }, uniquingKeysWith: { first, _ in first })
            for c in conversations {
                let record = MissionConversationRecord(missionID: missionID, c)
                if byConvo[c.id] != record { try record.save(db) }
            }
            let current = conversations.filter(\.isCurrent).map(\.id)
            if !current.isEmpty {
                try MissionConversationRecord
                    .filter(current.contains(Column("convo_id")) && Column("mission_id") != missionID
                            && Column("is_current") == true)
                    .updateAll(db, Column("is_current").set(to: false))
            }
        }
    }

    private static func missionConversationsRequest(_ missionID: String) -> QueryInterfaceRequest<MissionConversationRecord> {
        MissionConversationRecord.filter(Column("mission_id") == missionID).order(Column("convo_id"))
    }

    public func missionConversations(missionID: String) throws -> [MissionConversation] {
        try db.read { db in try Self.missionConversationsRequest(missionID).fetchAll(db).map(\.conversation) }
    }

    public func missionConversationsStream(missionID: String) -> AsyncStream<[MissionConversation]> {
        Self.stream(ValueObservation.measuredTrackingConstantRegion("missionConversationsStream", in: metrics) { db in
            try Self.missionConversationsRequest(missionID).fetchAll(db).map(\.conversation)
        }, in: db)
    }

    // MARK: A conversation's mission

    /// Which mission a conversation belongs to, derived locally.
    ///
    /// The snapshot now carries `mission_id` (mirrored into
    /// `conversation.mission_id`, spec 2026-09-30 §3), but this query
    /// predates that column and stays as a fallback. Three lookups, in
    /// order: origin (`missions.origin_convo_id`); `mission_conversation`,
    /// the authoritative membership list a detail fetch populates the
    /// moment a `join` marker or a server-side inheritance names this
    /// conversation — checking it here means the title-tap affordance
    /// appears as soon as membership is known, not only once a milestone
    /// has actually been posted (an active link only: the detail asks for
    /// `history=1`, so ended links are cached too); then any milestone posted in the
    /// conversation, which still matters as a fallback until the owning
    /// mission's own detail fetch has ever landed. `nil` until the first
    /// missions refresh lands, which is exactly when the title-tap
    /// affordance should appear.
    private static func missionIDQuery(_ db: Database, _ convoID: String) throws -> String? {
        if let origin = try String.fetchOne(db, sql: "SELECT id FROM mission WHERE origin_convo_id = ? ORDER BY id LIMIT 1", arguments: [convoID]) {
            return origin
        }
        if let joined = try String.fetchOne(db, sql: "SELECT mission_id FROM mission_conversation WHERE convo_id = ? AND ended_at IS NULL ORDER BY mission_id LIMIT 1", arguments: [convoID]) {
            return joined
        }
        return try String.fetchOne(db, sql: "SELECT mission_id FROM milestone WHERE convo_id = ? ORDER BY seq DESC LIMIT 1", arguments: [convoID])
    }

    public func missionID(convoID: String) throws -> String? {
        try db.read { db in try Self.missionIDQuery(db, convoID) }
    }

    // MARK: A conversation's missions (spec 2026-09-30 §3, §6)

    /// Authoritative for ONE conversation's links: rows for missions not in
    /// `links` go, the rest gain the link fields. A mission row this device
    /// has never cached is inserted from the link row; a cached one is left
    /// alone (the list/detail refresh owns it, with its counts).
    public func replaceConversationMissionLinks(convoID: String, _ links: [ConversationMissionLink]) throws {
        try metrics.measureWrite("replaceConversationMissionLinks", on: db) { db in
            for link in links { try MissionRecord(link.mission).insert(db, onConflict: .ignore) }
            let keep = Array(Set(links.map(\.id)))
            try MissionConversationRecord
                .filter(Column("convo_id") == convoID && !keep.contains(Column("mission_id")))
                .deleteAll(db)
            let title = try String.fetchOne(db, sql: "SELECT title FROM conversation WHERE id = ?", arguments: [convoID]) ?? ""
            for link in links {
                if var row = try MissionConversationRecord.fetchOne(db, key: ["mission_id": link.id, "convo_id": convoID]) {
                    row.joinedAt = ms(link.joinedAt); row.endedAt = ms(link.endedAt)
                    row.how = link.how; row.isCurrent = link.isCurrent
                    try row.update(db)
                } else {
                    try MissionConversationRecord(missionID: link.id, MissionConversation(
                        id: convoID, title: title, box: nil, state: "", isCurrent: link.isCurrent,
                        joinedAt: link.joinedAt, endedAt: link.endedAt, how: link.how)).insert(db)
                }
            }
        }
    }

    private static func conversationMissionsQuery(_ db: Database, _ convoID: String) throws -> ConversationMissions {
        let convo = try Row.fetchOne(db, sql: "SELECT mission_id, mission_count FROM conversation WHERE id = ?",
                                     arguments: [convoID])
        let pointer: String? = convo?["mission_id"]
        let snapshotCount: Int? = convo?["mission_count"]
        let rows = try MissionConversationRecord.filter(Column("convo_id") == convoID).fetchAll(db)
        let missions = try MissionRecord.filter(keys: rows.map(\.missionId)).fetchAll(db)
        let byID = Dictionary(missions.map { ($0.id, $0.mission) }, uniquingKeysWith: { first, _ in first })
        var links: [ConversationMissionLink] = rows.compactMap { row in
            guard let mission = byID[row.missionId] else { return nil }
            return ConversationMissionLink(mission: mission, isCurrent: row.isCurrent ?? false,
                                           isActive: row.endedAt == nil, joinedAt: date(row.joinedAt),
                                           endedAt: date(row.endedAt), how: row.how)
        }
        guard !links.contains(where: \.isCurrent) else { return ConversationMissions(links: links, snapshotCount: snapshotCount) }
        // A journal that knows links always sends `joined_at`; one that
        // knows the snapshot fields always sends `mission_count`. With
        // neither, this is an old journal: today's derivation.
        let linksKnown = rows.contains { $0.joinedAt != nil }
        let legacy = snapshotCount == nil && !linksKnown
        let currentID = try pointer ?? (legacy ? missionIDQuery(db, convoID) : nil)
        if let currentID {
            if let index = links.firstIndex(where: { $0.id == currentID }) {
                let l = links[index]
                links[index] = ConversationMissionLink(mission: l.mission, isCurrent: true, isActive: l.isActive,
                                                       joinedAt: l.joinedAt, endedAt: l.endedAt, how: l.how)
            } else if let mission = try MissionRecord.fetchOne(db, key: currentID)?.mission {
                links.append(ConversationMissionLink(mission: mission, isCurrent: true))
            }
        }
        return ConversationMissions(links: links, snapshotCount: snapshotCount)
    }

    public func conversationMissions(convoID: String) throws -> ConversationMissions {
        try db.read { db in try Self.conversationMissionsQuery(db, convoID) }
    }

    /// Every mission the conversation touched, for the header chip.
    /// Replaces `missionIDStream(convoID:)` (spec §6).
    ///
    /// The one store observation left on plain `tracking`: its region is
    /// not constant. It reads missions by the ids its link rows name, and
    /// only falls back to `missionIDQuery`'s tables when no link is
    /// current, so a commit can move it onto rows it never read. GRDB
    /// therefore re-fetches it on the writer, which is what keeps it from
    /// missing that commit.
    public func missionsStream(convoID: String) -> AsyncStream<ConversationMissions> {
        Self.stream(ValueObservation.measuredTracking("missionsStream.convo", in: metrics) { db in try Self.conversationMissionsQuery(db, convoID) }
            .removeDuplicates(), in: db)
    }

    // MARK: Dashboard reads (spec 2026-09-28 missions dashboard §3.7)
    //
    // One observation per kind of data across EVERY mission: the dashboard
    // shows all open missions at once, and a per-mission stream each would
    // re-run N fetches on every write to the table.

    private static func allMissionConversationsQuery(_ db: Database) throws -> [String: [MissionConversation]] {
        let rows = try MissionConversationRecord.order(Column("mission_id"), Column("convo_id")).fetchAll(db)
        return Dictionary(grouping: rows, by: \.missionId).mapValues { $0.map(\.conversation) }
    }

    public func allMissionConversationsStream() -> AsyncStream<[String: [MissionConversation]]> {
        Self.stream(ValueObservation.measuredTrackingConstantRegion("allMissionConversationsStream", in: metrics, Self.allMissionConversationsQuery).removeDuplicates(), in: db)
    }

    /// Newest milestone per mission — the card's "latest step" with its
    /// body, which `Mission.lastMilestone` (list rows) does not carry. Ties
    /// on `created_at` go to the higher number, so the pick is stable.
    /// `ROW_NUMBER() OVER (PARTITION BY …)` replaces a correlated
    /// NOT-EXISTS self-join (a full O(n²) scan of `milestone` with ~200
    /// open missions' worth of rows) with one sorted pass per partition —
    /// same tie-break, same results.
    private static func latestMilestonesQuery(_ db: Database) throws -> [String: Milestone] {
        let rows = try MilestoneRecord.fetchAll(db, sql: """
            SELECT * FROM (
                SELECT *, ROW_NUMBER() OVER (
                    PARTITION BY mission_id ORDER BY created_at DESC, num DESC
                ) AS rn
                FROM milestone
            ) WHERE rn = 1
            """)
        return Dictionary(rows.map { ($0.missionId, $0.milestone) }, uniquingKeysWith: { first, _ in first })
    }

    public func latestMilestones() throws -> [String: Milestone] { try db.read(Self.latestMilestonesQuery) }

    public func latestMilestonesStream() -> AsyncStream<[String: Milestone]> {
        Self.stream(ValueObservation.measuredTrackingConstantRegion("latestMilestonesStream", in: metrics, Self.latestMilestonesQuery).removeDuplicates(), in: db)
    }

    /// Open items awaiting the user (questions and consent asks alike), per
    /// mission, newest activity first — the card's needs-you rows.
    private static func needsYouItemsByMissionQuery(_ db: Database) throws -> [String: [TrackerItem]] {
        let rows = try ItemRecord.fetchAll(db, sql: """
            SELECT * FROM item
            WHERE mission_id IS NOT NULL AND state = 'open' AND awaiting = 'user'
            ORDER BY updated_at DESC, num DESC
            """)
        var grouped: [String: [TrackerItem]] = [:]
        for row in rows {
            guard let missionID = row.missionId else { continue }
            grouped[missionID, default: []].append(row.item)
        }
        return grouped
    }

    public func needsYouItemsByMission() throws -> [String: [TrackerItem]] {
        try db.read(Self.needsYouItemsByMissionQuery)
    }

    public func needsYouItemsByMissionStream() -> AsyncStream<[String: [TrackerItem]]> {
        itemsIndex.needsYouByMissionStream()
    }

    /// Newest TOC heading per conversation — the session summary's second
    /// source (spec §3.5), after the roster's `summary`.
    /// Newest summary pass per conversation. The latest seq per
    /// conversation comes from the `(convo_id, seq)` primary-key index
    /// alone, then one row is read for each; filtering a walk of the table
    /// would read every pass's `detail` text.
    static let latestSummaryTOCsSQL = """
        SELECT s.convo_id AS c, s.toc AS toc
        FROM (SELECT convo_id, MAX(seq) AS seq FROM summary_entry GROUP BY convo_id) m
        JOIN summary_entry s ON s.convo_id = m.convo_id AND s.seq = m.seq
        """

    private static func latestSummaryTOCsQuery(_ db: Database) throws -> [String: String] {
        let rows = try Row.fetchAll(db, sql: latestSummaryTOCsSQL)
        return Dictionary(rows.map { ($0["c"] as String, $0["toc"] as String) }, uniquingKeysWith: { first, _ in first })
    }

    public func latestSummaryTOCsStream() -> AsyncStream<[String: String]> {
        Self.stream(ValueObservation.measuredTrackingConstantRegion("latestSummaryTOCsStream", in: metrics, Self.latestSummaryTOCsQuery).removeDuplicates(), in: db)
    }

    // MARK: Wipe

    /// Sign-out clear for the mission cache alone. `wipe()` clears the same
    /// tables inline (it cannot nest another `db.write`) — both go
    /// through `wipeMissionTables`, so "the mission cache" is defined once.
    public func wipeMissions() throws {
        try metrics.measureWrite("wipeMissions", on: db) { db in try Self.wipeMissionTables(db) }
    }

    /// The mission cache's four tables, cleared inside a transaction the
    /// caller already owns. `JournalStore.wipe()` calls it from the middle
    /// of its own `db.write`; `wipeMissions()` opens one of its own.
    /// Internal (same module as `wipe()`), and `static` so neither caller
    /// needs an instance hop mid-transaction.
    static func wipeMissionTables(_ db: Database) throws {
        try db.execute(sql: "DELETE FROM mission; DELETE FROM milestone; DELETE FROM mission_conversation; DELETE FROM project;")
        for list in ListWatermark.allCases { try list.clear(db) }
    }
}

/// How far the whole mission and project lists have been read: the newest
/// `updated_at` such a read brought, or a read of the changes since. What
/// changed after it is all the next read has to ask for. Rows a detail fetch
/// stored don't count, as they say nothing about the others.
///
/// Kept in `meta`; a wipe clears it with the rows, and a replaced mirror
/// (`replaceMirror`) keeps both. A migration that adds a column the
/// stored rows need filled must clear it too, as for the item watermarks:
/// unchanged rows are never sent again.
public enum ListWatermark: String, CaseIterable, Sendable {
    case missions = "missions_watermark"
    case projects = "projects_watermark"

    /// The watermark an answer reaches: nil when this build could not read
    /// some row of it, which would otherwise never be sent again.
    static func reached(by updated: [Date], dropped: [String]) -> Date? { dropped.isEmpty ? updated.max() : nil }

    func value(_ db: Database) throws -> Date? {
        try Int64.fetchOne(db, sql: "SELECT value FROM meta WHERE key = ?", arguments: [rawValue])
            .map { Date(timeIntervalSince1970: Double($0) / 1000) }
    }

    /// Back as well as on: a journal restored from an earlier copy of itself
    /// changes rows at times already read past.
    func move(to date: Date?, _ db: Database) throws {
        guard let date else { return }
        try JournalStore.setMeta(db, key: rawValue, value: String(Int64((date.timeIntervalSince1970 * 1000).rounded())))
    }

    func clear(_ db: Database) throws {
        try db.execute(sql: "DELETE FROM meta WHERE key = ?", arguments: [rawValue])
    }
}
