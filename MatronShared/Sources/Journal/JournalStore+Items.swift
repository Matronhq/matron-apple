import Foundation
import GRDB
import MatronModels

// Tracker cache (spec 2026-09-08-items-tracker-apps, task 4). Records and
// queries for the `item` / `item_comment` / `item_outbox` tables created by
// migration v9 (JournalStore.swift). This cache is filled from GET /items
// responses (ItemsSync, a later task), never from the event log — the
// `item` marker event is only an invalidation signal.

/// Sorted keys, so one value always encodes to the same text: without it
/// the key order of an encoded object (an attachment, a link, a handover)
/// can differ from one encoding to the next, and `upsertItems` then saw a
/// changed column in an unchanged item and rewrote the row, so every
/// refresh page rewrote every item with one, and every item observation
/// and the change feed fired for it.
private let itemsEncoder: JSONEncoder = {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    return encoder
}()
private let itemsDecoder = JSONDecoder()

/// `TrackerItem.createdAt`/`updatedAt` and `TrackerComment.createdAt` are
/// non-optional `Date`, so a non-optional overload avoids force-unwrapping
/// at every call site (there is a separate optional overload below for the
/// genuinely-optional fields like `closedAt`).
private func ms(_ d: Date) -> Int64 { Int64(d.timeIntervalSince1970 * 1000) }
private func ms(_ d: Date?) -> Int64? { d.map { Int64($0.timeIntervalSince1970 * 1000) } }
private func date(_ v: Int64) -> Date { Date(timeIntervalSince1970: Double(v) / 1000) }
private func date(_ v: Int64?) -> Date? { v.map { Date(timeIntervalSince1970: Double($0) / 1000) } }
private func enc<T: Encodable>(_ v: T) -> String { (try? String(data: itemsEncoder.encode(v), encoding: .utf8)) ?? "[]" }
private func dec<T: Decodable>(_ s: String, _ t: T.Type) -> T? { s.data(using: .utf8).flatMap { try? itemsDecoder.decode(t, from: $0) } }

/// An item's `working` state as the `item.working_json` column holds it:
/// stamped with the launch that fetched it. A turn starting or ending does
/// not touch the item, so a copy left by an earlier launch says nothing
/// about now and reads back as no state at all.
private struct StoredItemWorking: Codable {
    static let launch = UUID().uuidString
    var launch: String
    var working: ItemWorking
}

/// `meta` keys for the per-scope refresh watermark (fix round 1: a shared
/// GLOBAL `MAX(updated_at)` watermark was wrong on two counts — a `.convo`
/// refresh using it could skip older items of a convo that had never been
/// fetched before, and a mid-pagination failure would still leave whatever
/// partial rows DID land in the `item` table, so a naive "read MAX from the
/// table" watermark silently believed it was caught up past a gap it never
/// actually fetched. Each scope gets its own persisted key, and callers
/// only advance it after a full, successful pagination run — see
/// `ItemsSync.refresh`.
private func itemsWatermarkKey(_ scope: ItemsScope) -> String {
    switch scope {
    case .all: return "items_watermark_all"
    case .convo(let id): return "items_watermark_convo_\(id)"
    }
}

/// `meta` keys for where a full list read stopped before its end: the
/// journal's cursor for the next, older page. It only means something next
/// to a watermark: a scope with none starts its list again, so whatever
/// clears the watermarks (a migration, a wipe) need not know of this key.
private func itemsListCursorKey(_ scope: ItemsScope) -> String {
    switch scope {
    case .all: return "items_list_cursor_all"
    case .convo(let id): return "items_list_cursor_convo_\(id)"
    }
}

public struct ItemRecord: Codable, FetchableRecord, PersistableRecord, Equatable, Sendable {
    public static let databaseTableName = "item"
    public var id: String; public var num: Int; public var kind: String; public var state: String
    public var resolution: String?; public var awaiting: String?; public var rank: Double
    public var title: String; public var body: String
    public var labelsJson: String; public var linksJson: String; public var attachmentsJson: String
    public var supersedes: String?; public var originConvoId: String; public var createdBy: String
    public var createdAt: Int64; public var updatedAt: Int64; public var closedAt: Int64?
    public var commentCount: Int; public var lastCommentAt: Int64?; public var hasImage: Bool
    public var missionId: String?; public var missionNum: Int?
    /// JSON array of labels; nullable because v12 adds it with
    /// `addColumnIfMissing` (no default) — `nil` reads as `[]`.
    public var actionsJson: String?; public var chosenAction: String?
    /// Nullable: added by the `item_origin_title` migration with no
    /// backfill — an item cached before it reads `nil` until its next
    /// fetch (opening the item refetches it).
    public var originConvoTitle: String?
    /// Nullable: added by the `item_last_user_input` migration; an item
    /// cached before it reads `nil` until `ItemsSync` backfills it.
    public var lastUserInputAt: Int64?
    /// The item's `working` state as JSON, with the launch that fetched
    /// it; `nil` when it has none. Nullable: added by the `item_working`
    /// migration.
    public var workingJson: String?
    /// The item's pending handover offer as JSON; `nil` when none waits.
    /// Nullable: added by the `item_handover` migration — an item cached
    /// before it shows no offer until its next fetch.
    public var handoverJson: String?
    /// The contributor who filed the item, as JSON; `nil` for the user's
    /// own items. Nullable: added by the `item_contributor` migration.
    public var contributorJson: String?
    /// The box that filed the item. Nullable: added by the
    /// `item_device_name` migration.
    public var deviceName: String?
    /// Step-up mark and subject. Nullable: added by the `item_step_up`
    /// migration; `nil` reads as not step-up.
    public var stepUp: Bool?
    public var subjectJson: String?
    /// Multi-select mark and every label of the latest answer. Nullable:
    /// added by the `item_multi_select` migration; `nil` reads as a
    /// one-tap list whose answer is `chosen_action` alone.
    public var multiSelect: Bool?
    public var chosenActionsJson: String?
    /// The integration that filed the item, as JSON, and whether a user's
    /// answer on it waits for an agent. Nullable: added by the
    /// `item_integration_source` migration.
    public var sourceJson: String?
    public var pendingOwner: Bool?
    /// The action the agent would pick and its reason. Nullable: added by
    /// the `item_recommended_action` migration.
    public var recommendedAction: String?
    public var recommendedReason: String?

    enum CodingKeys: String, CodingKey {
        case id, num, kind, state, resolution, awaiting, rank, title, body, supersedes
        case labelsJson = "labels_json", linksJson = "links_json", attachmentsJson = "attachments_json"
        case originConvoId = "origin_convo_id", createdBy = "created_by", createdAt = "created_at"
        case updatedAt = "updated_at", closedAt = "closed_at", commentCount = "comment_count"
        case lastCommentAt = "last_comment_at", hasImage = "has_image"
        case missionId = "mission_id", missionNum = "mission_num"
        case actionsJson = "actions_json", chosenAction = "chosen_action"
        case originConvoTitle = "origin_convo_title"
        case lastUserInputAt = "last_user_input_at"
        case workingJson = "working_json"
        case handoverJson = "handover_json"
        case contributorJson = "contributor_json"
        case deviceName = "device_name"
        case stepUp = "step_up"
        case subjectJson = "subject_json"
        case multiSelect = "multi_select"
        case chosenActionsJson = "chosen_actions_json"
        case sourceJson = "source_json"
        case pendingOwner = "pending_owner"
        case recommendedAction = "recommended_action"
        case recommendedReason = "recommended_reason"
    }

    public init(_ i: TrackerItem) {
        id = i.id; num = i.num; kind = i.kind.rawValue; state = i.state.rawValue; resolution = i.resolution?.rawValue
        awaiting = i.awaiting?.rawValue; rank = i.rank; title = i.title; body = i.body
        labelsJson = enc(i.labels); linksJson = enc(i.links); attachmentsJson = enc(i.attachments)
        supersedes = i.supersedes; originConvoId = i.originConvoID; createdBy = i.createdBy.rawValue
        createdAt = ms(i.createdAt); updatedAt = ms(i.updatedAt); closedAt = ms(i.closedAt)
        commentCount = i.commentCount; lastCommentAt = ms(i.lastCommentAt); hasImage = i.hasImage
        missionId = i.missionID; missionNum = i.missionNum
        actionsJson = enc(i.actions); chosenAction = i.chosenAction
        originConvoTitle = i.originConvoTitle
        lastUserInputAt = ms(i.lastUserInputAt)
        workingJson = i.working.map { enc(StoredItemWorking(launch: StoredItemWorking.launch, working: $0)) }
        handoverJson = i.handover.map { enc($0) }
        contributorJson = i.contributor.map { enc($0) }
        deviceName = i.deviceName
        stepUp = i.stepUp ? true : nil
        subjectJson = i.subject.map { enc($0) }
        multiSelect = i.multiSelect ? true : nil
        chosenActionsJson = i.chosenActions.count > 1 || i.chosenActions.first != i.chosenAction ? enc(i.chosenActions) : nil
        sourceJson = i.storedIntegrationSource.map { enc($0) }
        pendingOwner = i.storedPendingOwner ? true : nil
        recommendedAction = i.recommendedAction
        recommendedReason = i.recommendedReason
    }

    public var item: TrackerItem {
        TrackerItem(id: id, num: num, kind: ItemKind(rawValue: kind) ?? .task, state: ItemState(rawValue: state) ?? .open,
                    resolution: resolution.flatMap(ItemResolution.init(rawValue:)), awaiting: awaiting.flatMap(ItemAwaiting.init(rawValue:)),
                    rank: rank, title: title, body: body, labels: dec(labelsJson, [String].self) ?? [],
                    links: dec(linksJson, [TrackerLink].self) ?? [], attachments: dec(attachmentsJson, [TrackerAttachment].self) ?? [],
                    supersedes: supersedes, originConvoID: originConvoId, createdBy: ItemAuthor(rawValue: createdBy) ?? .agent,
                    createdAt: date(createdAt), updatedAt: date(updatedAt), closedAt: date(closedAt),
                    commentCount: commentCount, lastCommentAt: date(lastCommentAt), hasImage: hasImage,
                    missionID: missionId, missionNum: missionNum,
                    actions: actionsJson.flatMap { dec($0, [String].self) } ?? [], chosenAction: chosenAction,
                    originConvoTitle: originConvoTitle, lastUserInputAt: date(lastUserInputAt),
                    working: workingJson.flatMap { dec($0, StoredItemWorking.self) }
                        .flatMap { $0.launch == StoredItemWorking.launch ? $0.working : nil },
                    handover: handoverJson.flatMap { dec($0, ItemHandover.self) },
                    contributor: contributorJson.flatMap { dec($0, Contributor.self) },
                    deviceName: deviceName,
                    stepUp: stepUp ?? false, subject: subjectJson.flatMap { dec($0, [String: String].self) },
                    multiSelect: multiSelect ?? false, chosenActions: chosenActionsJson.flatMap { dec($0, [String].self) },
                    integrationSource: sourceJson.flatMap { dec($0, IntegrationSource.self) },
                    pendingOwner: pendingOwner ?? false,
                    recommendedAction: recommendedAction, recommendedReason: recommendedReason)
    }
}

public struct ItemCommentRecord: Codable, FetchableRecord, PersistableRecord, Equatable, Sendable {
    public static let databaseTableName = "item_comment"
    public var id: String; public var itemId: String; public var author: String; public var deviceId: Int64
    public var kind: String; public var body: String; public var attachmentsJson: String; public var metaJson: String?
    public var createdAt: Int64
    enum CodingKeys: String, CodingKey {
        case id, author, kind, body
        case itemId = "item_id", deviceId = "device_id", attachmentsJson = "attachments_json", metaJson = "meta_json", createdAt = "created_at"
    }
    /// `actions` / `chosenAction` / `replyTo` (comment action buttons,
    /// contract 2026-10-04) ride in the same JSON column, so rows cached
    /// by an earlier build decode with none and no migration is needed.
    /// The comment's author (`deviceName` / `convoID` / `convoTitle`) rides
    /// there too, for the same reason.
    private struct Meta: Codable {
        var from: Snap?; var to: Snap?; var action: String?
        var actions: [String]?; var chosenAction: String?; var replyTo: String?
        var deviceName: String?; var convoID: String?; var convoTitle: String?
        var contributor: Contributor?; var attribution: String?; var replaces: String?
        var stepUp: Bool?; var subject: [String: String]?; var signedKeyID: String?
        var multiSelect: Bool?; var chosenActions: [String]?; var selected: [String]?
        var source: IntegrationSource?
        var recommendedAction: String?; var recommendedReason: String?
    }
    private struct Snap: Codable { var state: String?; var resolution: String?; var awaiting: String? }

    public init(_ c: TrackerComment) {
        id = c.id; itemId = c.itemID; author = c.author.rawValue; deviceId = c.deviceID; kind = c.kind.rawValue
        body = c.body; attachmentsJson = enc(c.attachments); createdAt = ms(c.createdAt)
        if c.statusFrom != nil || c.statusTo != nil || c.action != nil || !c.actions.isEmpty || c.chosenAction != nil || c.replyTo != nil
            || c.deviceName != nil || c.convoID != nil || c.convoTitle != nil
            || c.contributor != nil || c.attribution != nil || c.replaces != nil
            || c.stepUp || c.subject != nil || c.signedKeyID != nil
            || c.multiSelect || !c.selected.isEmpty || c.storedIntegrationSource != nil
            || c.recommendedAction != nil || c.recommendedReason != nil || c.chosenActions != (c.chosenAction.map { [$0] } ?? []) {
            let snap = { (s: TrackerItem.StatusSnapshot?) in s.map { Snap(state: $0.state?.rawValue, resolution: $0.resolution?.rawValue, awaiting: $0.awaiting?.rawValue) } }
            metaJson = enc(Meta(from: snap(c.statusFrom), to: snap(c.statusTo), action: c.action,
                                actions: c.actions.isEmpty ? nil : c.actions, chosenAction: c.chosenAction, replyTo: c.replyTo,
                                deviceName: c.deviceName, convoID: c.convoID, convoTitle: c.convoTitle,
                                contributor: c.contributor, attribution: c.attribution, replaces: c.replaces,
                                stepUp: c.stepUp ? true : nil, subject: c.subject, signedKeyID: c.signedKeyID,
                                multiSelect: c.multiSelect ? true : nil,
                                chosenActions: c.chosenActions == (c.chosenAction.map { [$0] } ?? []) ? nil : c.chosenActions,
                                selected: c.selected.isEmpty ? nil : c.selected,
                                source: c.storedIntegrationSource,
                                recommendedAction: c.recommendedAction, recommendedReason: c.recommendedReason))
        } else { metaJson = nil }
    }

    public var comment: TrackerComment {
        let meta = metaJson.flatMap { dec($0, Meta.self) }
        let snap = { (s: Snap?) -> TrackerItem.StatusSnapshot? in
            s.map { .init(state: $0.state.flatMap(ItemState.init(rawValue:)), resolution: $0.resolution.flatMap(ItemResolution.init(rawValue:)), awaiting: $0.awaiting.flatMap(ItemAwaiting.init(rawValue:))) }
        }
        return TrackerComment(id: id, itemID: itemId, author: ItemAuthor(rawValue: author) ?? .agent, deviceID: deviceId,
                              kind: TrackerComment.Kind(rawValue: kind) ?? .comment, body: body,
                              attachments: dec(attachmentsJson, [TrackerAttachment].self) ?? [],
                              statusFrom: snap(meta?.from), statusTo: snap(meta?.to), createdAt: date(createdAt),
                              action: meta?.action, actions: meta?.actions ?? [], chosenAction: meta?.chosenAction,
                              replyTo: meta?.replyTo,
                              deviceName: meta?.deviceName, convoID: meta?.convoID, convoTitle: meta?.convoTitle,
                              contributor: meta?.contributor, attribution: meta?.attribution, replaces: meta?.replaces,
                              stepUp: meta?.stepUp ?? false, subject: meta?.subject, signedKeyID: meta?.signedKeyID,
                              multiSelect: meta?.multiSelect ?? false, chosenActions: meta?.chosenActions,
                              selected: meta?.selected ?? [],
                              integrationSource: meta?.source,
                              recommendedAction: meta?.recommendedAction, recommendedReason: meta?.recommendedReason)
    }
}

/// One file of a queued reply that is still on this device: a reply sent
/// with attachments is queued before anything is uploaded, so it is kept
/// with no connection and across relaunches. `file` is its name inside
/// `MediaOutboxFiles.directory`.
public struct QueuedReplyFile: Codable, Equatable, Sendable {
    public var file: String
    public var mime: String
    public var name: String
    public var size: Int64

    public init(file: String, mime: String, name: String, size: Int64) {
        self.file = file; self.mime = mime; self.name = name; self.size = size
    }

    public var fileURL: URL { MediaOutboxFiles.url(for: file) }
}

public struct ItemOutboxRecord: Codable, FetchableRecord, PersistableRecord, Equatable, Sendable {
    public static let databaseTableName = "item_outbox"
    public var localID: String; public var itemID: String?; public var op: String; public var payloadJSON: String
    public var createdAt: Int64; public var attempts: Int; public var lastError: String?
    /// When the journal refused this row outright (a 4xx retrying cannot
    /// fix), or `nil` while it is still being delivered. A refused row is
    /// kept, out of the drain, with the reason in `lastError`: it stays on
    /// screen until the person sends it again or cancels it.
    public var rejectedAt: Int64?
    enum CodingKeys: String, CodingKey {
        case op, attempts
        case localID = "local_id", itemID = "item_id", payloadJSON = "payload_json", createdAt = "created_at", lastError = "last_error"
        case rejectedAt = "rejected_at"
    }
    public init(localID: String, itemID: String?, op: String, payloadJSON: String, createdAt: Int64, attempts: Int, lastError: String?,
                rejectedAt: Int64? = nil) {
        self.localID = localID; self.itemID = itemID; self.op = op; self.payloadJSON = payloadJSON
        self.createdAt = createdAt; self.attempts = attempts; self.lastError = lastError; self.rejectedAt = rejectedAt
    }

    public var isRejected: Bool { rejectedAt != nil }

    /// A reply split into several comments (`ItemsSync.commentBatches`) is
    /// queued as `<id>`, `<id>-002`, `<id>-003`, …: which reply this row is
    /// part of, and its place in it (1 for the first).
    public var replyPart: (replyID: String, index: Int) { Self.replyPart(of: localID) }

    public static func replyPart(of localID: String) -> (replyID: String, index: Int) {
        let digits = localID.suffix(3)
        guard localID.count > 4, localID.dropLast(3).hasSuffix("-"), digits.allSatisfy { $0.isASCII && $0.isNumber }, let n = Int(digits), n >= 2
        else { return (localID, 1) }
        return (String(localID.dropLast(4)), n)
    }

    /// The local id of part `index` (1-based) of a split reply.
    public static func replyPartID(_ replyID: String, index: Int) -> String {
        index == 1 ? replyID : replyID + "-" + String(format: "%03d", index)
    }

    /// The action a queued `comment` row is a tap on (its payload's
    /// `action`), or `nil` for a typed reply, any other op, or a payload
    /// that doesn't decode — lets the detail view show a tap as chosen
    /// while it is still waiting to send.
    public var commentAction: String? { commentPayload?["action"] as? String }

    /// The labels a queued `comment` row ticks when it is a multi-select
    /// answer (its payload's `selected`), or `nil` for every other row —
    /// lets the detail view show the answer as chosen while it waits.
    public var commentSelected: [String]? { commentPayload?["selected"] as? [String] }

    /// A queued `comment` row's text (its payload's `body`); `nil` for any
    /// other op or a payload that doesn't decode.
    public var commentBody: String? { commentPayload?["body"] as? String }

    /// The file names a queued `comment` row carries, in order: the ones
    /// already uploaded, then the ones still on this device
    /// (`commentQueuedFiles`). Empty for any other op or a payload that
    /// doesn't decode.
    public var commentAttachmentNames: [String] {
        ((commentPayload?["attachments"] as? [[String: Any]])?.map { $0["name"] as? String ?? "" } ?? [])
            + commentQueuedFiles.map(\.name)
    }

    /// The files of a queued reply that are not uploaded yet (its payload's
    /// `files`), in order. The drain uploads each, moving it to the
    /// payload's `attachments`, before it posts the comment.
    public var commentQueuedFiles: [QueuedReplyFile] {
        guard let raw = commentPayload?["files"] as? [[String: Any]] else { return [] }
        return raw.compactMap { entry -> QueuedReplyFile? in
            guard let file = entry["file"] as? String else { return nil }
            return QueuedReplyFile(file: file, mime: entry["mime"] as? String ?? "application/octet-stream",
                                   name: entry["name"] as? String ?? "", size: (entry["size"] as? NSNumber)?.int64Value ?? 0)
        }
    }

    /// The comment whose buttons a queued tap answers (its payload's
    /// `replyTo`); `nil` for a tap on the item's own buttons and for
    /// every row that is not a tap.
    public var commentReplyTo: String? { commentPayload?["replyTo"] as? String }

    /// The cancelled reply a queued reply is the edited version of (its
    /// payload's `replaces`); `nil` for every other row.
    public var commentReplaces: String? { commentPayload?["replaces"] as? String }

    private var commentPayload: [String: Any]? {
        guard op == "comment", let data = payloadJSON.data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }
}

extension JournalStore {
    /// `"<box name> · <title>"` when a conversation has a known, non-empty
    /// agent box name, else the title alone. The one place this formatting
    /// happens — `conversationOriginLabels()` and `conversationOriginStream(id:)`
    /// both call it, so the list rows and the item-detail origin button can
    /// never drift apart on separator or fallback rule.
    private static func originLabel(title: String, agentName: String?) -> String {
        guard let agentName, !agentName.isEmpty else { return title }
        return "\(agentName) \u{00B7} \(title)"
    }

    /// Every conversation's origin label, keyed by id: feeds
    /// the "All" scope's `originTitles` in `ItemsListView.Model` on the Mac
    /// and iOS items panes. A `LEFT JOIN` against `agent`, re-run on every
    /// scope switch with no caching — but `async`, so the scan happens off
    /// the caller's actor (`readOffCaller`), which is free meanwhile: the
    /// callers are all main-actor `.task`s, and on a store with thousands
    /// of conversations the synchronous form held the main thread for
    /// ~0.4 s on every Mac items-pane mount, i.e. every conversation switch
    /// with the pane open. Rows with an empty (not yet set) title are
    /// omitted so a miss in the returned dictionary reads the same whether
    /// the conversation is unknown or just untitled — `ItemsListView`'s
    /// "Another chat" fallback covers both.
    public func conversationOriginLabels() async throws -> [String: String] {
        try await readOffCaller { db in
            try Row.fetchAll(db, sql: """
                SELECT conversation.id AS id, conversation.title AS title, agent.name AS agent_name
                FROM conversation LEFT JOIN agent ON agent.id = conversation.agent_device_id
                """)
                .reduce(into: [String: String]()) { result, row in
                    let title: String = row["title"]
                    guard !title.isEmpty else { return }
                    result[row["id"]] = Self.originLabel(title: title, agentName: row["agent_name"])
                }
        }
    }

    /// The For you rows' origin labels. Like `conversationOriginLabels()`,
    /// plus a shorter label for each conversation titled after its current
    /// mission ("[ab] Launch plan" on mission "Launch plan"): an item on
    /// that same mission already shows the mission's chip, so its origin
    /// reads "dev-mac · [ab]" rather than saying the mission's name again.
    public func itemOriginLabels() async throws -> ItemOriginLabels {
        try await readOffCaller { db in
            var result = ItemOriginLabels()
            for row in try Row.fetchAll(db, sql: """
                SELECT conversation.id AS id, conversation.title AS title, conversation.mission_id AS mission_id,
                       agent.name AS agent_name, mission.title AS mission_title, mission.name AS mission_name
                FROM conversation
                LEFT JOIN agent ON agent.id = conversation.agent_device_id
                LEFT JOIN mission ON mission.id = conversation.mission_id
                """) {
                let title: String = row["title"]
                guard !title.isEmpty else { continue }
                let id: String = row["id"]
                let agentName: String? = row["agent_name"]
                result.labels[id] = Self.originLabel(title: title, agentName: agentName)
                let missionID: String? = row["mission_id"]
                let missionName: String? = row["mission_name"]
                let missionTitle: String? = row["mission_title"]
                guard let missionID,
                      SessionTitle.names([missionName, missionTitle], conversationTitle: title),
                      let short = Self.originLabelWithoutTitle(title: title, agentName: agentName)
                else { continue }
                result.onCurrentMission[id] = .init(missionID: missionID, label: short)
            }
            return result
        }
    }

    /// The origin label with the conversation's title left out: the box and
    /// the `[xx]` short, whichever are known. `nil` when neither is, since
    /// nothing would be left to name the conversation by.
    static func originLabelWithoutTitle(title: String, agentName: String?) -> String? {
        let box = agentName.flatMap { $0.isEmpty ? nil : $0 }
        let short = SessionTitle.split(title).sessionShort.map { "[\($0)]" }
        let parts = [box, short].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " \u{00B7} ")
    }

    /// One conversation as the item detail's owner row reads it: whether
    /// this device has its row, its origin label, and its stored title.
    public struct ConversationOrigin: Equatable, Sendable {
        public let exists: Bool
        /// Same label as `conversationOriginLabels()`: `nil` when unknown or
        /// untitled.
        public let label: String?
        /// The conversation's title as stored, session short and all
        /// (`[bc] Title`): the owner pill restyles the short as a tag and
        /// shows the rest. `nil` when unknown or untitled.
        public let title: String?
        /// The room's participant boxes as stored (`participants`), so the
        /// stream re-emits when a box joins or leaves a room and the owner
        /// pill's room tag follows. `nil` for anything that is not a room.
        public let participants: String?
        public init(exists: Bool, label: String?, title: String? = nil, participants: String? = nil) {
            self.exists = exists; self.label = label; self.title = title; self.participants = participants
        }
        public static let unknown = ConversationOrigin(exists: false, label: nil)
    }

    /// Live `ConversationOrigin` for one conversation, so the owner row
    /// turns into a link with its real label when the conversation syncs to
    /// this device after the item has opened.
    public func conversationOriginStream(id: String) -> AsyncStream<ConversationOrigin> {
        let observation = ValueObservation.measuredTrackingConstantRegion("conversationOriginStream", in: metrics) { db in try Self.conversationOrigin(db, id: id) }
            .removeDuplicates()
        return Self.stream(observation, in: db)
    }

    /// Which of `ids` this device has a conversation row for, live — so a
    /// comment's caption offers its conversation as a tap only when there
    /// is a chat here to land on, and gains the tap when one syncs later.
    public func knownConversationIDsStream(among ids: Set<String>) -> AsyncStream<Set<String>> {
        let wanted = Array(ids)
        let observation = ValueObservation.measuredTrackingConstantRegion("knownConversationIDsStream", in: metrics) { db -> Set<String> in
            guard !wanted.isEmpty else { return [] }
            let marks = Array(repeating: "?", count: wanted.count).joined(separator: ",")
            return Set(try String.fetchAll(db, sql: "SELECT id FROM conversation WHERE id IN (\(marks))",
                                           arguments: StatementArguments(wanted)))
        }
        .removeDuplicates()
        return Self.stream(observation, in: db)
    }

    private static func conversationOrigin(_ db: Database, id: String) throws -> ConversationOrigin {
        guard let row = try Row.fetchOne(db, sql: """
            SELECT conversation.title AS title, conversation.participants AS participants, agent.name AS agent_name
            FROM conversation LEFT JOIN agent ON agent.id = conversation.agent_device_id
            WHERE conversation.id = ?
            """, arguments: [id]) else { return .unknown }
        let title: String = row["title"]
        return ConversationOrigin(exists: true,
                                  label: title.isEmpty ? nil : originLabel(title: title, agentName: row["agent_name"]),
                                  title: title.isEmpty ? nil : title,
                                  participants: row["participants"])
    }

    /// A conversation's own title, for the conversation-link pills under a
    /// message: `nil` when this device has never seen the
    /// conversation, `""` when it is known but not yet titled — the pill
    /// opens the second and disables the first. Plain title, no box prefix:
    /// a pill names the conversation, it does not place it.
    ///
    /// `async` and off the caller: pills resolve on the main actor as rows
    /// appear, and on a `DatabaseQueue` a read waits behind any sync write.
    public func conversationTitle(id: String) async throws -> String? {
        try await readOffCaller { db in
            try String.fetchOne(db, sql: "SELECT title FROM conversation WHERE id = ?", arguments: [id])
        }
    }

    /// Never lets an older copy of an item overwrite a newer one: a GET
    /// that left before a write (an opening `refreshItem` racing an action
    /// tap's POST) can land after the write's result, and saving it would
    /// roll the item back — `chosen_action` included (Bugbot, PR #242).
    /// The journal bumps `updated_at` on every item write, so it orders
    /// copies of one item; an equal stamp still saves.
    ///
    /// Returns the ids of the items that are new here or newer than the
    /// stored copy: the ones whose threads this device has not read.
    ///
    /// `ownerKnown` is for a read whose answer says whose items these are
    /// (the user's own list, or one item on its own): `sharedByAnother` is
    /// then the truth. Any other copy can mark an item as another person's,
    /// but one that says nothing does not clear the mark.
    @discardableResult
    public func upsertItems(_ items: [TrackerItem], ownerKnown: Bool = false) throws -> Set<String> {
        guard !items.isEmpty else { return [] }
        return try metrics.measureWrite("upsertItems", on: db) { db in
            var newer: Set<String> = []
            for i in items {
                try self.throwIfSuspended()
                let record = ItemRecord(i)
                // The poll re-sends every item: an unchanged one writes
                // nothing (its JSON columns encode with sorted keys, so
                // equal values are equal text), and a changed one
                // writes only its changed columns, so the item
                // observations and the change feed hear only of real
                // changes.
                //
                // The lookup is compiled once, not once per item: that was
                // more than half the time a page of unchanged items took.
                let row = try Row.fetchOne(db, SQLRequest<Row>(sql: "SELECT * FROM item WHERE id = ?", arguments: [record.id],
                                                               cached: true))
                if let row {
                    let stored = try ItemRecord(row: row)
                    if stored.updatedAt < record.updatedAt { newer.insert(record.id) }
                    if stored.updatedAt <= record.updatedAt { try record.updateChanges(db, from: stored) }
                } else {
                    newer.insert(record.id)
                    try record.insert(db)
                }
                try Self.noteOwner(db, of: i, known: ownerKnown, noted: row?["shared"])
            }
            return newer
        }
    }

    /// Whose item it is, in the `shared` column: NULL is the user's own, 1
    /// another person's, 2 not known (see the `item_shared` migration). Kept
    /// beside `ItemRecord`, since not every copy says. `noted` is what the
    /// row says now: nearly every item of a page says the same again, and
    /// then no statement runs.
    private static func noteOwner(_ db: Database, of i: TrackerItem, known: Bool, noted: Int64?) throws {
        let owner: Int64?
        if i.sharedByAnother || (!known && i.originConvoID.isEmpty) {
            owner = 1
        } else if known {
            owner = nil
        } else {
            return
        }
        guard owner != noted else { return }
        try db.execute(sql: "UPDATE item SET shared = ? WHERE id = ?", arguments: [owner, i.id])
    }

    public func replaceComments(itemID: String, _ comments: [TrackerComment]) throws {
        try metrics.measureWrite("replaceComments", on: db) { db in
            try ItemCommentRecord.filter(Column("item_id") == itemID).deleteAll(db)
            for c in comments { try ItemCommentRecord(c).insert(db) }
        }
    }

    /// Idempotent upsert (`save`, not `insert`) for one or more comments —
    /// unlike `replaceComments`, this does NOT delete existing rows for the
    /// affected item(s) first. Used by `ItemsSync`'s outbox drain to keep a
    /// just-posted reply visible locally the instant the server accepts it,
    /// without waiting on (or being erased by) the coalesced `refreshItem`
    /// GET that follows — see the fix-round doc comment on `ItemsSync`'s
    /// `drainOnce` comment case.
    public func insertComments(_ comments: [TrackerComment]) throws {
        guard !comments.isEmpty else { return }
        try metrics.measureWrite("insertComments", on: db) { db in for c in comments { try ItemCommentRecord(c).save(db) } }
    }

    public func item(id: String) throws -> TrackerItem? {
        try db.read { db in try ItemRecord.fetchOne(db, key: id)?.item }
    }

    /// Lookup by the human-facing item NUMBER (`#65`) rather than its id —
    /// what a tapped `[#65](matron://item/65)` link in a message body has to
    /// resolve. `nil` when this device has never synced that
    /// item — `TrackerItemLinkResolver` turns that into one refresh and then
    /// a "not on this device yet" alert, never a navigation change.
    ///
    /// Numbers are unique per journal, so at most one row can match; the
    /// `id` ordering only makes a theoretical duplicate (two journals'
    /// items in one store) resolve to the same row every time instead of
    /// whichever SQLite happened to reach first.
    public func item(num: Int) throws -> TrackerItem? {
        try db.read { db in
            try ItemRecord.filter(Column("num") == num).order(Column("id")).fetchOne(db)?.item
        }
    }

    private static func itemsRequest(_ scope: ItemsScope) -> QueryInterfaceRequest<ItemRecord> {
        switch scope {
        case .all: return ItemRecord.order(Column("rank"), Column("num"))
        case .convo(let id): return ItemRecord.filter(Column("origin_convo_id") == id).order(Column("rank"), Column("num"))
        }
    }

    public func items(scope: ItemsScope) throws -> [TrackerItem] {
        try db.read { db in try Self.itemsRequest(scope).fetchAll(db).map(\.item) }
    }

    /// The open items awaiting the user, newest update first — the top of
    /// the For you list. Served by the `item_state_rank` index, so it reads
    /// the open rows only: at launch it returns long before a read of
    /// every item would.
    public func needsUserItems() throws -> [TrackerItem]? {
        try db.read { db in
            try ItemRecord
                .filter(Column("state") == ItemState.open.rawValue && Column("awaiting") == ItemAwaiting.user.rawValue)
                .order(Column("updated_at").desc)
                .fetchAll(db).map(\.item)
        }
    }

    /// The items panel's sections (`ItemsIndexSections`) over every item
    /// (`.all`: the For you list) or over one conversation's (`.convo`: a
    /// chat's pane), served by the store's `ItemsIndex`: delivered on the
    /// main queue when first subscribed, then again each time an item
    /// write changes one of them. A write in another conversation does not
    /// re-deliver a conversation's sections.
    public func itemSectionsStream(scope: ItemsScope) -> AsyncStream<ItemsIndexSections> {
        switch scope {
        case .all: return itemsIndex.sectionsStream()
        case .convo(let id): return itemsIndex.sectionsStream(origin: id)
        }
    }

    /// The For you list (the app-wide `needsYou` and `decided` sections,
    /// in that order) as `ListUpdate`s, each with the items of its new
    /// state, served by the store's `ItemsIndex`: a reset when first
    /// subscribed, then one update per change of either section, on the
    /// main queue. Applied in order, the updates reproduce those sections
    /// of `itemSectionsStream(scope: .all)`. For a list host that edits
    /// only the rows that changed.
    public func forYouUpdatesStream() -> AsyncStream<ListPublication<TrackerItem, String>> {
        itemsIndex.forYouUpdatesStream()
    }

    public func itemStream(id: String) -> AsyncStream<TrackerItem?> {
        let observation = ValueObservation.measuredTrackingConstantRegion("itemStream", in: metrics) { db in try ItemRecord.fetchOne(db, key: id)?.item }
        return Self.stream(observation, in: db)
    }

    /// One-shot read of an item's thread, in the same order as
    /// `commentsStream`. Lets a caller that has just awaited a refetch
    /// pick up the result synchronously instead of racing the stream's
    /// asynchronous delivery (Bugbot, PR #198).
    public func comments(itemID: String) throws -> [TrackerComment] {
        try db.read { db in
            try ItemCommentRecord.filter(Column("item_id") == itemID).order(Column("created_at"), Column("id")).fetchAll(db).map(\.comment)
        }
    }

    /// Live thread of one item, in `comments(itemID:)`'s order, served
    /// from the change feed: the item's comments are read once, on
    /// subscribing (and again after a reset), and every later commit's
    /// comment rows are applied without a read, so a comment on another
    /// item costs this thread nothing.
    public func commentsStream(itemID: String) -> AsyncStream<[TrackerComment]> {
        feedCommentsStream(itemID: itemID)
    }

    /// `commentsStream(itemID:)` from the change feed. The snapshot (the
    /// thread's rows by rowid) is read on the writer in the registration
    /// turn, timed as `commentsFeed`; each later change set's rows are
    /// applied in commit order: an upserted rowid joins the thread when
    /// its row is this item's and leaves it otherwise (a reused rowid), a
    /// deleted one leaves it. Delivers the first thread, then only a
    /// thread that differs from the last one delivered.
    func feedCommentsStream(itemID: String) -> AsyncStream<[TrackerComment]> {
        let metrics = self.metrics
        let feed = changes(tables: .comment) { db in
            try metrics.measureFetch("commentsFeed") { try StoreChangeFeed.commentRows(db, itemID: itemID) }
        }
        return AsyncStream(bufferingPolicy: .unbounded) { continuation in
            let task = Task {
                var rows: [Int64: ItemCommentRecord] = [:]
                var last: [TrackerComment]?
                for await event in feed {
                    switch event {
                    case .snapshot(let snapshot):
                        rows = Dictionary(snapshot, uniquingKeysWith: { _, new in new })
                    case .changes(let set):
                        var touched = false
                        for rowid in set.comments.deleted where rows.removeValue(forKey: rowid) != nil {
                            touched = true
                        }
                        for (rowid, row) in set.comments.upserted {
                            if row.itemId == itemID {
                                touched = true
                                rows[rowid] = row
                            } else if rows.removeValue(forKey: rowid) != nil {
                                touched = true
                            }
                        }
                        guard touched else { continue }
                    }
                    let thread = rows.values.sorted(by: Self.threadOrder).map(\.comment)
                    guard thread != last else { continue }
                    last = thread
                    continuation.yield(thread)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// `ORDER BY created_at, id`, the id in SQLite's binary collation.
    private static func threadOrder(_ a: ItemCommentRecord, _ b: ItemCommentRecord) -> Bool {
        if a.createdAt != b.createdAt { return a.createdAt < b.createdAt }
        return a.id.utf8.lexicographicallyPrecedes(b.id.utf8)
    }

    /// The persisted refresh watermark for this scope, or `nil` when its
    /// list has never been read (⇒ the next refresh starts it from the
    /// newest item). Everything that changed since is one `since` read
    /// away; older items may still be missing while `itemsListCursor` names
    /// a page. See the doc comment on `itemsWatermarkKey` for why this is
    /// per-scope rather than a single global value.
    public func itemsWatermark(scope: ItemsScope) throws -> Date? {
        try db.read { db in try Self.itemsWatermark(db, scope: scope) }
    }

    private static func itemsWatermark(_ db: Database, scope: ItemsScope) throws -> Date? {
        date(try Int64.fetchOne(db, sql: "SELECT value FROM meta WHERE key = ?", arguments: [itemsWatermarkKey(scope)]))
    }

    /// Where `ItemsSync`'s one-off refetch of recently closed items for
    /// their `last_user_input_at` stands on this device: `nil` until a
    /// journal has sent the field, `false` once one has (the refetch is
    /// owed, and stays owed across failed attempts and relaunches), `true`
    /// once it has completed.
    public func itemsLastUserInputBackfilled() throws -> Bool? {
        try db.read { db in
            try Int64.fetchOne(db, sql: "SELECT value FROM meta WHERE key = 'items_last_user_input_backfilled'").map { $0 != 0 }
        }
    }

    public func setItemsLastUserInputBackfilled(_ done: Bool) throws {
        try metrics.measureWrite("setItemsLastUserInputBackfilled", on: db) { db in
            try db.execute(sql: "INSERT INTO meta(key, value) VALUES('items_last_user_input_backfilled', ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                           arguments: [done ? 1 : 0])
        }
    }

    /// With `old`, the watermark a read started from, only while that is
    /// still the stored one: when the list was started again meanwhile
    /// (`clearItemsListProgress`), a watermark on its own would skip the
    /// older items for good. Returns whether it was written.
    @discardableResult
    public func setItemsWatermark(_ value: Date, scope: ItemsScope, replacing old: Date? = nil) throws -> Bool {
        try metrics.measureWrite("setItemsWatermark", on: db) { db in
            if let old, try Self.itemsWatermark(db, scope: scope) != old { return false }
            let msValue: Int64 = ms(value)
            try db.execute(
                sql: "INSERT INTO meta(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                arguments: [itemsWatermarkKey(scope), msValue])
            return true
        }
    }

    /// The cursor of the next older page of a full list read that has not
    /// reached its end, or `nil` when nothing is left to read.
    public func itemsListCursor(scope: ItemsScope) throws -> String? {
        try db.read { db in
            try String.fetchOne(db, sql: """
                SELECT value FROM meta WHERE key = ? AND EXISTS (SELECT 1 FROM meta WHERE key = ?)
                """, arguments: [itemsListCursorKey(scope), itemsWatermarkKey(scope)])
        }
    }

    /// Records how far a list read got: every item changed up to `newest`
    /// is here down to the page before `nextCursor`, which is `nil` when the
    /// read reached the end of the list. One transaction: a watermark
    /// without its cursor would skip the older items for good.
    public func setItemsListProgress(newest: Date, nextCursor: String?, scope: ItemsScope) throws {
        try metrics.measureWrite("setItemsListProgress", on: db) { db in
            try Self.setMeta(db, itemsWatermarkKey(scope), String(ms(newest)))
            try Self.setMeta(db, itemsListCursorKey(scope), nextCursor)
        }
    }

    /// The page at `cursor` is stored: the next one is `next`, or there is
    /// none. Does nothing when the list has been started again meanwhile.
    public func advanceItemsListCursor(from cursor: String, to next: String?, scope: ItemsScope) throws {
        try metrics.measureWrite("advanceItemsListCursor", on: db) { db in
            let stored = try String.fetchOne(db, sql: "SELECT value FROM meta WHERE key = ?", arguments: [itemsListCursorKey(scope)])
            guard stored == cursor else { return }
            try Self.setMeta(db, itemsListCursorKey(scope), next)
        }
    }

    /// Forgets how far the list was read: the next refresh starts it again.
    public func clearItemsListProgress(scope: ItemsScope) throws {
        try metrics.measureWrite("clearItemsListProgress", on: db) { db in
            try Self.setMeta(db, itemsWatermarkKey(scope), nil)
            try Self.setMeta(db, itemsListCursorKey(scope), nil)
        }
    }

    private static func setMeta(_ db: Database, _ key: String, _ value: String?) throws {
        guard let value else {
            try db.execute(sql: "DELETE FROM meta WHERE key = ?", arguments: [key])
            return
        }
        try db.execute(sql: "INSERT INTO meta(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                       arguments: [key, value])
    }

    private static func needsUserCountsQuery(_ db: Database) throws -> [String: Int] {
        let rows = try Row.fetchAll(db, sql: "SELECT origin_convo_id AS c, COUNT(*) AS n FROM item WHERE state='open' AND awaiting='user' GROUP BY origin_convo_id")
        return Dictionary(uniqueKeysWithValues: rows.map { ($0["c"] as String, $0["n"] as Int) })
    }

    /// App-local: counts open items awaiting the user, grouped by origin
    /// conversation. The journal has no equivalent endpoint — this is a
    /// derived read over the local cache only.
    public func needsUserCounts() throws -> [String: Int] { try db.read(Self.needsUserCountsQuery) }

    public func needsUserCountsStream() -> AsyncStream<[String: Int]> {
        itemsIndex.needsUserCountsStream()
    }

    /// `onConflict: .ignore` mirrors the text-message outbox
    /// (`JournalStore.outboxInsert`) — a duplicate insert of an
    /// already-queued local id (e.g. a retried UI action) is a silent
    /// no-op rather than a thrown unique-constraint error.
    public func itemOutboxInsert(_ rec: ItemOutboxRecord) throws { try itemOutboxInsert([rec]) }
    /// Several rows in one transaction — one reply split into batches is
    /// queued whole or not at all.
    public func itemOutboxInsert(_ recs: [ItemOutboxRecord]) throws {
        try metrics.measureWrite("itemOutboxInsert", on: db) { db in for rec in recs { try rec.insert(db, onConflict: .ignore) } }
    }
    /// The rows the drain should try, oldest first: everything not refused.
    public func itemOutboxPending() throws -> [ItemOutboxRecord] {
        try db.read { db in try ItemOutboxRecord.filter(Column("rejected_at") == nil).order(Column("created_at"), Column("local_id")).fetchAll(db) }
    }
    public func itemOutboxRows(itemID: String) throws -> [ItemOutboxRecord] {
        try db.read { db in try ItemOutboxRecord.filter(Column("item_id") == itemID).order(Column("created_at"), Column("local_id")).fetchAll(db) }
    }
    public func itemOutboxStream(itemID: String) -> AsyncStream<[ItemOutboxRecord]> {
        Self.stream(ValueObservation.measuredTrackingConstantRegion("itemOutboxStream", in: metrics) { db in
            try ItemOutboxRecord.filter(Column("item_id") == itemID).order(Column("created_at"), Column("local_id")).fetchAll(db)
        }, in: db)
    }

    /// Every queued "create" outbox row (i.e. an item that only exists
    /// locally, still waiting on the drain), ordered oldest-first. Feeds
    /// `ItemsPanelViewModel.pendingCreates` (fix wave, item C) — the panel
    /// decodes each row's payload JSON itself and filters by scope, since
    /// this store-level stream has no notion of `ItemsScope`.
    public func itemOutboxCreatesStream() -> AsyncStream<[ItemOutboxRecord]> {
        Self.stream(ValueObservation.measuredTrackingConstantRegion("itemOutboxCreatesStream", in: metrics) { db in
            try ItemOutboxRecord.filter(Column("op") == "create").order(Column("created_at"), Column("local_id")).fetchAll(db)
        }, in: db)
    }
    public func itemOutboxMarkAttempt(localID: String, error: String?) throws {
        try metrics.measureWrite("itemOutboxMarkAttempt", on: db) { db in
            try db.execute(sql: "UPDATE item_outbox SET attempts = attempts + 1, last_error = ? WHERE local_id = ?", arguments: [error, localID])
        }
    }
    /// The journal could not take one row, so the rows behind it were not
    /// tried (every one, or `itemID`'s): they wait for the retry as it
    /// does, and say so rather than "Sending…". Refused rows keep their
    /// reason.
    public func itemOutboxMarkUntriedWaiting(itemID: String? = nil, error: String?) throws {
        try metrics.measureWrite("itemOutboxMarkUntriedWaiting", on: db) { db in
            try db.execute(sql: """
                UPDATE item_outbox SET attempts = 1, last_error = ?
                WHERE attempts = 0 AND rejected_at IS NULL AND (? IS NULL OR item_id = ?)
                """, arguments: [error, itemID, itemID])
        }
    }
    /// Takes a refused row out of the drain and keeps it, with `reason`,
    /// and holds back the later parts of its reply with `heldReason` — in
    /// one transaction, so a later part can never be left to post on its
    /// own (its files must not arrive without the text, or out of order).
    public func itemOutboxReject(localID: String, reason: String, holdingLaterPartsWith heldReason: String, at: Int64) throws {
        try metrics.measureWrite("itemOutboxReject", on: db) { db in
            guard let row = try ItemOutboxRecord.fetchOne(db, key: localID) else { return }
            try db.execute(sql: "UPDATE item_outbox SET rejected_at = ?, last_error = ? WHERE local_id = ?", arguments: [at, reason, localID])
            guard let itemID = row.itemID else { return }
            let part = row.replyPart
            let later = try ItemOutboxRecord.filter(Column("item_id") == itemID && Column("rejected_at") == nil).fetchAll(db)
                .filter { $0.replyPart.replyID == part.replyID && $0.replyPart.index > part.index }
            for held in later {
                try db.execute(sql: "UPDATE item_outbox SET rejected_at = ?, last_error = ? WHERE local_id = ?", arguments: [at, heldReason, held.localID])
            }
        }
    }
    /// Puts an item's refused rows back in the drain (the person chose
    /// Send now). Returns how many it released.
    @discardableResult
    public func itemOutboxReleaseRejected(itemID: String) throws -> Int {
        try metrics.measureWrite("itemOutboxReleaseRejected", on: db) { db in
            try db.execute(sql: "UPDATE item_outbox SET rejected_at = NULL, last_error = NULL WHERE item_id = ? AND rejected_at IS NOT NULL",
                           arguments: [itemID])
            return db.changesCount
        }
    }
    /// Puts one refused row back in the drain (Retry on a refused create).
    public func itemOutboxRelease(localID: String) throws {
        try metrics.measureWrite("itemOutboxRelease", on: db) { db in
            try db.execute(sql: "UPDATE item_outbox SET rejected_at = NULL, last_error = NULL WHERE local_id = ? AND rejected_at IS NOT NULL",
                           arguments: [localID])
        }
    }
    /// The items with an answer tap on their own buttons waiting in the
    /// outbox (a `comment` row with an `action`, no `replyTo`, not
    /// refused), as the outbox changes. The For you list hides those rows:
    /// the tap is the user's answer, on its way, including after the app
    /// was closed and opened again.
    public func itemOutboxQueuedTapItemIDsStream() -> AsyncStream<Set<String>> {
        Self.stream(ValueObservation.measuredTrackingConstantRegion("itemOutboxQueuedTapItemIDsStream", in: metrics) { db -> Set<String> in
            let rows = try ItemOutboxRecord.filter(Column("op") == "comment" && Column("rejected_at") == nil && Column("item_id") != nil)
                .fetchAll(db)
            return Set(rows.filter { $0.commentAction != nil && $0.commentReplyTo == nil }.compactMap(\.itemID))
        }, in: db)
    }
    public func itemOutboxRecord(localID: String) throws -> ItemOutboxRecord? {
        try db.read { db in try ItemOutboxRecord.fetchOne(db, key: localID) }
    }
    public func itemOutboxContains(localID: String) throws -> Bool {
        try db.read { db in try ItemOutboxRecord.exists(db, key: localID) }
    }
    public func itemOutboxDelete(localID: String) throws { try itemOutboxDelete(localIDs: [localID]) }
    /// Several rows in one transaction: all go, or none do. Files they
    /// still held on this device go with them.
    public func itemOutboxDelete(localIDs: [String]) throws {
        try metrics.measureWrite("itemOutboxDelete", on: db) { db in
            try Self.dropQueuedReplyFiles(db, localIDs: localIDs)
            _ = try ItemOutboxRecord.deleteAll(db, keys: localIDs)
        }
    }

    /// Removes, once the transaction commits, the files that outbox rows
    /// about to be deleted still hold on this device (every row's, with no
    /// `localIDs`). Call before deleting the rows.
    static func dropQueuedReplyFiles(_ db: Database, localIDs: [String]? = nil) throws {
        var request = ItemOutboxRecord.filter(Column("payload_json").like("%\"files\"%"))
        if let localIDs { request = request.filter(localIDs.contains(Column("local_id"))) }
        let files = try request.fetchAll(db).flatMap { $0.commentQueuedFiles.map(\.file) }
        guard !files.isEmpty else { return }
        db.afterNextTransaction(onCommit: { _ in files.forEach(MediaOutboxFiles.remove) }, onRollback: { _ in })
    }

    /// Rewrites a queued reply's payload after one of its files has been
    /// uploaded (the file now named in the payload's `attachments`), and
    /// removes that file once the write commits. Returns false, changing
    /// nothing, when the row has gone (cancelled meanwhile).
    @discardableResult
    public func itemOutboxSetPayload(localID: String, payloadJSON: String, uploadedFile: String) throws -> Bool {
        try metrics.measureWrite("itemOutboxSetPayload", on: db) { db in
            try db.execute(sql: "UPDATE item_outbox SET payload_json = ? WHERE local_id = ?", arguments: [payloadJSON, localID])
            guard db.changesCount > 0 else { return false }
            db.afterNextTransaction(onCommit: { _ in MediaOutboxFiles.remove(uploadedFile) }, onRollback: { _ in })
            return true
        }
    }

    /// One transaction for a drained outbox row: the server's item (and
    /// comment, for replies) lands in the same write that removes the
    /// pending row, so the streams never show the item in the "Pending"
    /// section and its real section for one tick.
    ///
    /// A posted tap on a comment's buttons also marks its label as chosen
    /// on the asking comment, here rather than on the refetch that follows:
    /// the response carries only the tap, and the button must not drop to
    /// unselected between the outbox row going and that refetch landing.
    public func commitOutboxResult(item: TrackerItem, comment: TrackerComment? = nil, deletingLocalID localID: String) throws {
        try metrics.measureWrite("commitOutboxResult", on: db) { db in
            try ItemRecord(item).save(db)
            if let comment {
                try ItemCommentRecord(comment).save(db)
                if !comment.selected.isEmpty, let asking = comment.replyTo {
                    try Self.markChosen(db, itemID: comment.itemID, commentID: asking, labels: comment.selected)
                } else if let label = comment.action, let asking = comment.replyTo {
                    try Self.markChosen(db, itemID: comment.itemID, commentID: asking, label: label)
                }
            }
            // Posted: any file it still names on this device is done with.
            try Self.dropQueuedReplyFiles(db, localIDs: [localID])
            _ = try ItemOutboxRecord.deleteOne(db, key: localID)
        }
    }

    /// Records `label` as the tap on a cached comment's buttons — what a
    /// `commented` marker for a tap says happened (`comment.action` +
    /// `comment.reply_to`), applied without refetching the thread. A
    /// comment that isn't cached, belongs to another item, or doesn't
    /// offer the label is left alone: the next refetch is the truth.
    public func markCommentActionChosen(itemID: String, commentID: String, label: String) throws {
        try metrics.measureWrite("markCommentActionChosen", on: db) { db in try Self.markChosen(db, itemID: itemID, commentID: commentID, label: label) }
    }

    private static func markChosen(_ db: Database, itemID: String, commentID: String, label: String) throws {
        try markChosen(db, itemID: itemID, commentID: commentID, labels: [label])
    }

    /// Records `labels` as a multi-select answer on a cached asking comment
    /// (`comment.selected` + `comment.reply_to` on a `commented` marker),
    /// under the same rule as a tap: only a cached comment of that item
    /// that offers every label.
    public func markCommentSelectionChosen(itemID: String, commentID: String, labels: [String]) throws {
        try metrics.measureWrite("markCommentSelectionChosen", on: db) { db in
            try Self.markChosen(db, itemID: itemID, commentID: commentID, labels: labels)
        }
    }

    private static func markChosen(_ db: Database, itemID: String, commentID: String, labels: [String]) throws {
        guard !labels.isEmpty, let asking = try ItemCommentRecord.fetchOne(db, key: commentID)?.comment,
              asking.itemID == itemID, labels.allSatisfy(asking.actions.contains), asking.chosenActions != labels else { return }
        try ItemCommentRecord(asking.choosing(labels)).save(db)
    }

    /// Also invoked inline (not via this method — see its doc comment) from
    /// `wipe()`, the full sign-out wipe. Kept as a standalone public entry
    /// point too so callers that only need the tracker cache cleared
    /// (without touching the event mirror) can call it directly.
    public func wipeItems() throws {
        try metrics.measureWrite("wipeItems", on: db) { db in
            // One reset of the items and their comments for the change
            // feed, rather than a deletion per row: every reader of either
            // reloads, and a reader of the conversations hears nothing.
            self.changeFeed.markReset([.item, .comment])
            try Self.dropQueuedReplyFiles(db)
            try ItemCommentRecord.deleteAll(db); try ItemRecord.deleteAll(db); try ItemOutboxRecord.deleteAll(db)
            // The cache is gone, so any persisted refresh watermark (fix
            // round 1) is stale too — clearing it forces the next refresh
            // to be a full fetch rather than a since-watermark one that
            // would believe it's already caught up on data that no longer
            // exists locally. `wipe()` (the replay-gap path) doesn't need
            // an equivalent line: it already does a blanket `DELETE FROM
            // meta`, which clears these keys along with everything else.
            try db.execute(sql: "DELETE FROM meta WHERE key = 'items_watermark_all' OR key LIKE 'items_watermark_convo_%'")
        }
    }

    /// The cached items `ItemsSync.reconcile()` looks after, each with its
    /// `updated_at`: other people's, and those not known to be the user's.
    /// The user's own never leave the journal, so they are not checked.
    public func itemsToReconcile() throws -> (shared: [String: Date], unknown: [String: Date]) {
        try db.read { db in
            var out: (shared: [String: Date], unknown: [String: Date]) = ([:], [:])
            let rows = try Row.fetchCursor(db, sql: "SELECT id, updated_at, shared FROM item WHERE shared IS NOT NULL")
            while let row = try rows.next() {
                let id: String = row["id"]
                let stamp: Int64 = row["updated_at"]
                let mark: Int = row["shared"]
                let updated = Date(timeIntervalSince1970: Double(stamp) / 1000)
                if mark == 1 { out.shared[id] = updated } else { out.unknown[id] = updated }
            }
            return out
        }
    }

    /// The items that still have a row waiting in the outbox. Such an item
    /// is never removed by a reconcile: the row is the user's own unsent
    /// work, and its drain reports its own outcome.
    public func itemOutboxItemIDs() throws -> Set<String> {
        try db.read { db in
            Set(try String.fetchAll(db, sql: "SELECT DISTINCT item_id FROM item_outbox WHERE item_id IS NOT NULL"))
        }
    }

    /// Removes items this user can no longer read (another person's shared
    /// mission whose share ended, for one) together with their comment
    /// threads. Row by row rather than a reset, so the change feed reports
    /// exactly these rows as gone. An item that still has an outbox row is
    /// skipped, checked inside the same transaction so an enqueue that
    /// lands between the caller's read and this write is never orphaned.
    /// Returns the ids actually removed.
    @discardableResult
    public func deleteItems(ids: [String]) throws -> [String] {
        guard !ids.isEmpty else { return [] }
        return try metrics.measureWrite("deleteItems", on: db) { db in
            try self.throwIfSuspended()
            let pending = Set(try String.fetchAll(
                db, ItemOutboxRecord.filter(ids.contains(Column("item_id"))).select(Column("item_id"), as: String.self)))
            let doomed = ids.filter { !pending.contains($0) }
            guard !doomed.isEmpty else { return [] }
            try ItemCommentRecord.filter(doomed.contains(Column("item_id"))).deleteAll(db)
            let present = try String.fetchAll(
                db, ItemRecord.filter(keys: doomed).select(Column("id"), as: String.self))
            try ItemRecord.filter(keys: doomed).deleteAll(db)
            return present
        }
    }

    /// The mission page's open items: awaiting-you first (that is the
    /// section the page leads with), then newest activity. Closed items are
    /// excluded — the page shows what is still outstanding.
    static func missionItemsRequest(_ missionID: String) -> SQLRequest<ItemRecord> {
        SQLRequest<ItemRecord>(sql: """
            SELECT * FROM item
            WHERE mission_id = ? AND state = 'open'
            ORDER BY (awaiting = 'user') DESC, updated_at DESC, num DESC
            """, arguments: [missionID])
    }

    public func items(missionID: String) throws -> [TrackerItem] {
        try db.read { db in try Self.missionItemsRequest(missionID).fetchAll(db).map(\.item) }
    }

    public func itemsStream(missionID: String) -> AsyncStream<[TrackerItem]> {
        itemsIndex.openItemsStream(missionID: missionID)
    }

    /// A mission's closed items, most recently closed first, at most
    /// `limit` — the Mac mission board's Done column. The mission detail
    /// fetch carries open items only, so closed ones reach this cache
    /// through the tracker's own list refresh (every state, `scope: .all`,
    /// incremental from its watermark) and the item markers' refetch.
    /// NOT every change sends a marker: a conversation joining a mission
    /// re-points its items server-side with only an `updated_at` bump, so a
    /// page that needs them current must run that list refresh itself
    /// (`MissionDetailViewModel.start()` does, when given one).
    static func missionClosedItemsRequest(_ missionID: String, limit: Int) -> SQLRequest<ItemRecord> {
        SQLRequest<ItemRecord>(sql: """
            SELECT * FROM item
            WHERE mission_id = ? AND state = 'closed'
            ORDER BY COALESCE(closed_at, updated_at) DESC, num DESC
            LIMIT ?
            """, arguments: [missionID, limit])
    }

    /// How many closed items the mission has in this cache — the Done
    /// column's honest total, whatever `closedItemsStream`'s limit.
    public func closedItemsCountStream(missionID: String) -> AsyncStream<Int> {
        itemsIndex.closedItemsCountStream(missionID: missionID)
    }

    static func missionClosedItemsCount(_ db: Database, _ missionID: String) throws -> Int {
        try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM item WHERE mission_id = ? AND state = 'closed'",
                         arguments: [missionID]) ?? 0
    }

    public func closedItemsStream(missionID: String, limit: Int) -> AsyncStream<[TrackerItem]> {
        itemsIndex.closedItemsStream(missionID: missionID, limit: limit)
    }
}

/// `JournalStore.itemOriginLabels()`: each conversation's origin label, and
/// the shorter one an item on the conversation's current mission gets.
public struct ItemOriginLabels: Equatable, Sendable {
    public struct CurrentMissionLabel: Equatable, Sendable {
        public var missionID: String
        public var label: String
        public init(missionID: String, label: String) { self.missionID = missionID; self.label = label }
    }

    /// Every titled conversation's full label, keyed by conversation id.
    public var labels: [String: String]
    /// For a conversation titled after its current mission: that mission's
    /// id and the label without the title.
    public var onCurrentMission: [String: CurrentMissionLabel]

    public init(labels: [String: String] = [:], onCurrentMission: [String: CurrentMissionLabel] = [:]) {
        self.labels = labels
        self.onCurrentMission = onCurrentMission
    }

    /// The label for `item`'s origin: the short one when the item is on the
    /// mission its origin conversation is titled after, else the full one.
    /// `nil` for an unknown or untitled conversation.
    public func label(for item: TrackerItem) -> String? {
        if let missionID = item.missionID, let short = onCurrentMission[item.originConvoID], short.missionID == missionID {
            return short.label
        }
        return labels[item.originConvoID]
    }
}
