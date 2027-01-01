import Foundation

/// `notice` is an FYI the user should read but need not decide: filed
/// awaiting the user with a single "Seen" action, and closed by the
/// journal when that is tapped. The journal only sends `notice` to clients
/// that ask for it (`JournalAPI.itemKindsHeader`); older ones get `task`.
public enum ItemKind: String, Codable, Sendable, CaseIterable {
    case task, question, decision, notice

    /// The kinds a person can file from the create sheets. A notice is
    /// something an agent files for the user to read, never the other way
    /// round.
    public static let creatable: [ItemKind] = [.task, .question, .decision]
}
public enum ItemState: String, Codable, Sendable { case open, closed }
public enum ItemResolution: String, Codable, Sendable, CaseIterable { case done, answered, decided, reversed, cancelled }
public enum ItemAwaiting: String, Codable, Sendable { case user, agent }
public enum ItemAuthor: String, Codable, Sendable { case user, agent }

/// Which items a list/query covers: one origin conversation, or every
/// conversation. Lives in Models (not Journal, where it originated) so
/// DesignSystem views like `ItemsListView` can take a `Binding<ItemsScope>`
/// without importing MatronJournal — DesignSystem may depend on
/// Models/Events/Search but never on Journal or ViewModels.
public enum ItemsScope: Equatable, Hashable, Sendable { case convo(String), all }

public struct TrackerAttachment: Equatable, Hashable, Sendable, Codable {
    public let blobRef: String
    public let mime: String
    public let name: String
    public let size: Int64
    public var transcript: String?
    /// The journal's own transcription job for this voice note: `"pending"`
    /// while it runs, then `"done"` or `"failed"`. `nil` when the journal
    /// never took the job (the origin bridge transcribes instead) — which,
    /// like `"pending"`, still reads as "Transcribing…" until words arrive.
    public var transcriptStatus: String?
    /// An image's displayed pixel size, read by the journal from the blob's
    /// own header (EXIF/irot orientation applied) and stamped on the
    /// attachment — `nil` for non-images, older journals, and images the
    /// journal couldn't size. Lets the thread reserve the image's real box
    /// before its bytes load, so nothing below it moves when it arrives.
    public var width: Int?
    public var height: Int?
    /// The journal deleted the file to free space (its media reaper, when
    /// the user's attachments near their quota). The entry keeps its name,
    /// size and `blobRef`, but `GET /media/<ref>` answers 404 for ever.
    /// Optional only so attachments stored before the field existed still
    /// decode; read `isExpired`.
    public var expired: Bool?
    /// The journal kept the small preview of an expired image
    /// (`GET /media/<ref>/preview` still answers it): the thread shows it
    /// in place of "Expired", and there is no larger copy to open. Optional
    /// for the same reason as `expired`; read `hasKeptPreview`.
    public var previewKept: Bool?
    public init(blobRef: String, mime: String, name: String, size: Int64, transcript: String? = nil, transcriptStatus: String? = nil,
                width: Int? = nil, height: Int? = nil, expired: Bool = false, previewKept: Bool = false) {
        self.blobRef = blobRef; self.mime = mime; self.name = name; self.size = size; self.transcript = transcript
        self.transcriptStatus = transcriptStatus
        self.width = width; self.height = height
        self.expired = expired ? true : nil
        self.previewKept = previewKept ? true : nil
    }
    /// Whether the file is gone from the journal (see `expired`).
    public var isExpired: Bool { expired == true }
    /// The file is gone but its small preview is not (see `previewKept`).
    public var hasKeptPreview: Bool { isExpired && previewKept == true && isImage }
    /// `width × height` when both are known and positive.
    public var pixelSize: CGSize? {
        guard let width, let height, width > 0, height > 0 else { return nil }
        return CGSize(width: CGFloat(width), height: CGFloat(height))
    }
    /// Nobody produced words and nobody is still trying: the journal's job
    /// failed. (A bridge that then transcribes it itself flips this back to
    /// `"done"` server-side, and the next refresh shows the words.)
    public var transcriptionFailed: Bool { isAudio && (transcript ?? "").isEmpty && transcriptStatus == "failed" }
    public init?(json: [String: Any]) {
        guard let blobRef = json["blob_ref"] as? String, let mime = json["mime"] as? String else { return nil }
        self.init(blobRef: blobRef, mime: mime, name: json["name"] as? String ?? "",
                  size: (json["size"] as? NSNumber)?.int64Value ?? 0, transcript: json["transcript"] as? String,
                  transcriptStatus: json["transcript_status"] as? String,
                  width: (json["width"] as? NSNumber)?.intValue, height: (json["height"] as? NSNumber)?.intValue,
                  expired: json["expired"] as? Bool ?? false,
                  previewKept: json["preview_kept"] as? Bool ?? false)
    }
    public var isImage: Bool { mime.hasPrefix("image/") }
    public var isAudio: Bool { mime.hasPrefix("audio/") }
    public var json: [String: Any] {
        var o: [String: Any] = ["blob_ref": blobRef, "mime": mime, "name": name, "size": size]
        if let transcript { o["transcript"] = transcript }
        if let transcriptStatus { o["transcript_status"] = transcriptStatus }
        if let width { o["width"] = width }
        if let height { o["height"] = height }
        if isExpired { o["expired"] = true }
        if previewKept == true { o["preview_kept"] = true }
        return o
    }
}

public struct TrackerLink: Equatable, Hashable, Sendable, Codable {
    public let url: String
    public let title: String?
    public init(url: String, title: String? = nil) { self.url = url; self.title = title }
    public init?(json: [String: Any]) {
        guard let url = json["url"] as? String else { return nil }
        self.init(url: url, title: json["title"] as? String)
    }
}

/// Whether the session that owns an item is busy, so the item's thread can
/// show the indicator a chat shows for its own conversation. The journal
/// derives it each time the item is read; a turn starting or ending does
/// not change the item's `updatedAt`.
public struct ItemWorking: Equatable, Hashable, Sendable, Codable {
    public enum State: String, Sendable, Codable {
        /// The owning conversation is mid-turn, whether or not the turn is
        /// about this item.
        case running
        /// The user wrote something on the item that reaches the agent as
        /// a turn, and no turn has started since: the box is being
        /// started, the session resumed, or the reply is waiting behind
        /// the turn in flight (`behindTurn`).
        case queued
    }

    public let state: State
    /// When the turn started (`running`, `nil` when not recorded) or when
    /// the user wrote (`queued`).
    public let since: Date?
    /// When a `queued` state lapses if nothing else happens; `nil` while
    /// `running`, and while `behindTurn`.
    public let until: Date?
    /// `queued` only: the session is mid-turn on something that started
    /// before the user wrote, so the reply waits for that turn to end.
    /// The journal's `behind_turn`; `false` from a journal without it.
    public let behindTurn: Bool

    public init(state: State, since: Date? = nil, until: Date? = nil, behindTurn: Bool = false) {
        self.state = state; self.since = since; self.until = until
        self.behindTurn = state == .queued && behindTurn
    }

    public init?(json: [String: Any]?) {
        guard let json, let state = (json["state"] as? String).flatMap(State.init(rawValue:)) else { return nil }
        self.init(state: state, since: msDate(json["since"]), until: msDate(json["until"]),
                  behindTurn: json["behind_turn"] as? Bool ?? false)
    }

    private enum CodingKeys: String, CodingKey { case state, since, until, behindTurn }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(state: try c.decode(State.self, forKey: .state),
                  since: try c.decodeIfPresent(Date.self, forKey: .since),
                  until: try c.decodeIfPresent(Date.self, forKey: .until),
                  behindTurn: try c.decodeIfPresent(Bool.self, forKey: .behindTurn) ?? false)
    }

    /// Whether the state still stands at `now`: a `queued` state stops
    /// showing at `until` without the item being read again.
    public func isCurrent(at now: Date) -> Bool {
        guard let until else { return true }
        return now < until
    }
}

/// The indicator an item's thread draws at its foot while the agent behind
/// it is busy: the chat's dots, with a label.
public enum ItemWorkingIndicator: Equatable, Hashable, Sendable {
    /// The reply is on its way to the agent; its turn has not started.
    case starting
    /// The agent is mid-turn on something that started before the reply,
    /// which waits for that turn to end and then goes next.
    case busyElsewhere
    /// The agent is mid-turn.
    case working

    public var label: String {
        switch self {
        case .starting: return "Starting…"
        case .busyElsewhere: return "Busy with something else. Yours is next."
        case .working: return "Working…"
        }
    }
}

/// A pending offer to move an item to another conversation
/// (`item_handover`). The item keeps its current owner until the target
/// accepts; the detail shows the offer as a caption below the owner row.
public struct ItemHandover: Equatable, Hashable, Sendable, Codable {
    public enum State: String, Sendable, Codable {
        /// The offer waits for the user's OK before the target sees it.
        case awaitingUser = "awaiting_user"
        /// The target conversation has been asked and has not answered.
        case offered
    }

    public let state: State
    public let toConvoID: String
    /// The target conversation's title as the journal has it; `nil` when
    /// it is untitled.
    public let toConvoTitle: String?
    /// When the offer lapses if nobody answers it.
    public let expiresAt: Date

    public init(state: State, toConvoID: String, toConvoTitle: String? = nil, expiresAt: Date) {
        self.state = state; self.toConvoID = toConvoID; self.toConvoTitle = toConvoTitle; self.expiresAt = expiresAt
    }

    public init?(json: [String: Any]?) {
        guard let json, let state = (json["state"] as? String).flatMap(State.init(rawValue:)),
              let target = json["to_convo_id"] as? String, !target.trimmingCharacters(in: .whitespaces).isEmpty,
              let expiresAt = msDate(json["expires_at"])
        else { return nil }
        self.init(state: state, toConvoID: target, toConvoTitle: json["to_convo_title"] as? String, expiresAt: expiresAt)
    }

    /// The caption under the owner row, or `nil` once the offer has
    /// lapsed at `now`.
    public func caption(at now: Date) -> String? {
        guard now < expiresAt else { return nil }
        let title = toConvoTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let target = title.isEmpty ? ItemContext.unnamedConversation : title
        switch state {
        case .offered: return "Offered to \(target) · waiting for them to accept"
        case .awaitingUser: return "Offered to \(target) · waiting for your OK"
        }
    }
}

/// Who wrote something into another person's mission (the journal's
/// `contributor: {name, via}`): a person the owner shares the mission with
/// at `contribute` level, or one of that person's agents. Absent on
/// everything the owner's own side wrote.
public struct Contributor: Equatable, Hashable, Sendable, Codable {
    public enum Via: String, Equatable, Hashable, Sendable, Codable { case user, agent }
    public let name: String
    public let via: Via

    public init(name: String, via: Via = .user) {
        self.name = name; self.via = via
    }

    /// `nil` unless the object names someone. An unknown `via` reads as the
    /// person themselves rather than dropping the name.
    public init?(json: Any?) {
        guard let json = json as? [String: Any],
              let name = (json["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !name.isEmpty else { return nil }
        self.init(name: name, via: (json["via"] as? String).flatMap(Via.init(rawValue:)) ?? .user)
    }

    /// "bob", or "bob's agent" when one of their agents wrote it — the same
    /// words as the journal's own `attribution` string.
    public var label: String { via == .agent ? "\(name)'s agent" : name }

    /// "by bob" / "by bob's agent".
    public var byline: String { "by \(label)" }
}

public struct TrackerItem: Identifiable, Equatable, Hashable, Sendable {
    public struct StatusSnapshot: Equatable, Hashable, Sendable {
        public let state: ItemState?
        public let resolution: ItemResolution?
        public let awaiting: ItemAwaiting?
        public init(state: ItemState?, resolution: ItemResolution?, awaiting: ItemAwaiting?) {
            self.state = state; self.resolution = resolution; self.awaiting = awaiting
        }
        init?(json: [String: Any]?) {
            guard let json else { return nil }
            self.init(state: (json["state"] as? String).flatMap(ItemState.init(rawValue:)),
                      resolution: (json["resolution"] as? String).flatMap(ItemResolution.init(rawValue:)),
                      awaiting: (json["awaiting"] as? String).flatMap(ItemAwaiting.init(rawValue:)))
        }
    }

    /// The fields, in one immutable box shared by every copy: an item has
    /// about twenty-five reference-counted fields, and lists copy items
    /// in bulk (each publish, each minute's re-render), so a copy costs
    /// one retain instead of one per field.
    private let storage: Storage

    private final class Storage: Sendable {
        let fields: Fields
        init(_ fields: Fields) { self.fields = fields }
    }

    private struct Fields: Hashable, Sendable {
        let id: String
        let num: Int
        let kind: ItemKind
        let state: ItemState
        let resolution: ItemResolution?
        let awaiting: ItemAwaiting?
        let rank: Double
        let title: String
        let body: String
        let labels: [String]
        let links: [TrackerLink]
        let attachments: [TrackerAttachment]
        let supersedes: String?
        let originConvoID: String
        let createdBy: ItemAuthor
        let createdAt: Date
        let updatedAt: Date
        let closedAt: Date?
        let commentCount: Int
        let lastCommentAt: Date?
        let hasImage: Bool
        /// The mission this item belongs to, defaulted by the journal from the
        /// origin conversation and repointable by an agent (`item_move`). The
        /// apps only ever DISPLAY it. Both are `nil` for an item filed in a
        /// conversation with no mission — and `missionID` can be present while
        /// the mission itself is invisible to this caller (protocol, "Accepted
        /// exception"), so never assume a local `mission` row exists for it.
        let missionID: String?
        let missionNum: Int?
        /// The origin conversation's title as the journal has it (at most 200
        /// characters), so the item detail can name where the item came from
        /// when this device has no row for that conversation. `nil` when the
        /// conversation is untitled or gone, for a granted item (whose
        /// `originConvoID` is `""`), and from a journal that predates it.
        let originConvoTitle: String?
        /// One-tap answers an agent attached to the item (item action buttons,
        /// contract 2026-09-24) — tapping one posts it as the user's reply.
        /// `[]` from a journal that predates the field.
        let actions: [String]
        /// The label of the most recent action the user tapped, as the journal
        /// records it; `nil` when none has been, or `actions` changed since.
        let chosenAction: String?
        /// Whether `actions` is a multi-select list (multi-select answers):
        /// the user ticks any of them and sends them as one answer. False
        /// from a journal that predates the field.
        let multiSelect: Bool
        /// Every label of the latest answer, as the journal records it: the
        /// ticked labels of a multi-select answer, `[label]` after a tap,
        /// `[]` before any. Read from `chosen_action` alone on a journal
        /// that predates the field.
        let chosenActions: [String]
        /// When the user last acted on the item, as the journal derives it:
        /// their latest comment, action tap, close or reopen, else the filing
        /// time of an item they filed. `nil` when only agents have touched
        /// it, and from a journal that predates the field.
        let lastUserInputAt: Date?
        /// Whether the session that owns the item is busy, as the journal
        /// derives it when the item is read; `nil` when there is nothing to
        /// show, for an item another person shares, and from a journal that
        /// predates the field. See `ItemWorking`.
        let working: ItemWorking?
        /// A pending offer to move the item to another conversation; `nil`
        /// when none waits, and from a journal that predates handovers.
        let handover: ItemHandover?
        /// The person who filed this item into the user's mission, when it was
        /// a contributor rather than the user's own side; `nil` otherwise and
        /// from a journal that predates contributors.
        let contributor: Contributor?
        /// The box whose session filed an agent's item, as the journal names
        /// it — what the item's own post is headed with, as an agent's comment
        /// is headed with its box. `nil` on the user's own items, a
        /// contributor's, another person's, and from a journal that predates
        /// the field.
        let deviceName: String?
        /// A tap on this item's buttons, or on any button in its thread,
        /// needs a signature from one of the user's approval keys (once the
        /// account has one). False from a journal that predates step-up.
        let stepUp: Bool
        /// What the action is about, shown with the question and signed
        /// over; `nil` when none was given (the subject signed is then `{}`).
        let subject: [String: String]?
        /// What kind of consent ask the journal says this item stands for
        /// ("spawn", "chat", "transfer", …); `nil` for every other item.
        /// Set by the journal alone (an agent cannot), and read only from
        /// a fresh fetch: the local store does not keep it.
        let consentKind: String?
        /// The integration that filed the item (a CI job, a script, a
        /// monitor), from the journal's `source` tag; `nil` for every item
        /// the user, an agent or another person filed, and whenever
        /// integration identities are switched off.
        let integrationSource: IntegrationSource?
        /// The user answered an integration's question while no agent was
        /// live to take it, so the answer waits for one (`pending_owner`).
        let pendingOwner: Bool
        /// The action the agent would pick (`recommended_action`), and its
        /// one-line reason (`recommended_reason`). A hint only: every action
        /// stays a valid tap. `nil` when none is set and from a journal that
        /// predates the fields.
        let recommendedAction: String?
        let recommendedReason: String?
        /// The journal says the item is another person's (`owner`, sent only
        /// on an item they share). Read only from a fresh fetch, like
        /// `consentKind`: the local store keeps it as a mark of its own.
        let sharedByAnother: Bool
    }

    public var id: String { storage.fields.id }
    public var consentKind: String? { storage.fields.consentKind }
    public var sharedByAnother: Bool { storage.fields.sharedByAnother }
    public var stepUp: Bool { storage.fields.stepUp }
    public var subject: [String: String]? { storage.fields.subject }
    public var num: Int { storage.fields.num }
    public var kind: ItemKind { storage.fields.kind }
    public var state: ItemState { storage.fields.state }
    public var resolution: ItemResolution? { storage.fields.resolution }
    public var awaiting: ItemAwaiting? { storage.fields.awaiting }
    public var rank: Double { storage.fields.rank }
    public var title: String { storage.fields.title }
    public var body: String { storage.fields.body }
    public var labels: [String] { storage.fields.labels }
    public var links: [TrackerLink] { storage.fields.links }
    public var attachments: [TrackerAttachment] { storage.fields.attachments }
    public var supersedes: String? { storage.fields.supersedes }
    public var originConvoID: String { storage.fields.originConvoID }
    public var createdBy: ItemAuthor { storage.fields.createdBy }
    public var createdAt: Date { storage.fields.createdAt }
    public var updatedAt: Date { storage.fields.updatedAt }
    public var closedAt: Date? { storage.fields.closedAt }
    public var commentCount: Int { storage.fields.commentCount }
    public var lastCommentAt: Date? { storage.fields.lastCommentAt }
    public var hasImage: Bool { storage.fields.hasImage }
    public var missionID: String? { storage.fields.missionID }
    public var missionNum: Int? { storage.fields.missionNum }
    public var originConvoTitle: String? { storage.fields.originConvoTitle }
    public var actions: [String] { storage.fields.actions }
    public var chosenAction: String? { storage.fields.chosenAction }
    public var multiSelect: Bool { storage.fields.multiSelect }
    public var chosenActions: [String] { storage.fields.chosenActions }
    public var recommendedAction: String? { storage.fields.recommendedAction }
    public var recommendedReason: String? { storage.fields.recommendedReason }
    public var lastUserInputAt: Date? { storage.fields.lastUserInputAt }
    public var working: ItemWorking? { storage.fields.working }
    public var handover: ItemHandover? { storage.fields.handover }
    public var contributor: Contributor? { storage.fields.contributor }
    public var deviceName: String? { storage.fields.deviceName }
    /// The integration that filed the item; `nil` with the switch off.
    public var integrationSource: IntegrationSource? {
        IntegrationIdentities.isEnabled ? storage.fields.integrationSource : nil
    }
    public var pendingOwner: Bool { IntegrationIdentities.isEnabled && storage.fields.pendingOwner }
    /// What the journal sent, whatever the switch says: what the cache keeps.
    public var storedIntegrationSource: IntegrationSource? { storage.fields.integrationSource }
    public var storedPendingOwner: Bool { storage.fields.pendingOwner }

    public init(id: String, num: Int, kind: ItemKind, state: ItemState = .open, resolution: ItemResolution? = nil,
                awaiting: ItemAwaiting? = nil, rank: Double = 1024, title: String, body: String = "",
                labels: [String] = [], links: [TrackerLink] = [], attachments: [TrackerAttachment] = [],
                supersedes: String? = nil, originConvoID: String, createdBy: ItemAuthor = .agent,
                createdAt: Date = Date(), updatedAt: Date = Date(), closedAt: Date? = nil,
                commentCount: Int = 0, lastCommentAt: Date? = nil, hasImage: Bool = false,
                missionID: String? = nil, missionNum: Int? = nil, actions: [String] = [], chosenAction: String? = nil,
                originConvoTitle: String? = nil, lastUserInputAt: Date? = nil,
                working: ItemWorking? = nil, handover: ItemHandover? = nil, contributor: Contributor? = nil,
                deviceName: String? = nil, stepUp: Bool = false, subject: [String: String]? = nil,
                consentKind: String? = nil, multiSelect: Bool = false, chosenActions: [String]? = nil,
                integrationSource: IntegrationSource? = nil, pendingOwner: Bool = false,
                recommendedAction: String? = nil, recommendedReason: String? = nil,
                sharedByAnother: Bool = false) {
        storage = Storage(Fields(
            id: id, num: num, kind: kind, state: state, resolution: resolution, awaiting: awaiting, rank: rank,
            title: title, body: body, labels: labels, links: links, attachments: attachments,
            supersedes: supersedes, originConvoID: originConvoID, createdBy: createdBy, createdAt: createdAt,
            updatedAt: updatedAt, closedAt: closedAt, commentCount: commentCount, lastCommentAt: lastCommentAt,
            hasImage: hasImage, missionID: missionID, missionNum: missionNum,
            originConvoTitle: originConvoTitle, actions: actions, chosenAction: chosenAction,
            multiSelect: multiSelect, chosenActions: chosenActions ?? chosenAction.map { [$0] } ?? [],
            lastUserInputAt: lastUserInputAt, working: working, handover: handover, contributor: contributor,
            deviceName: deviceName.flatMap {
                let t = $0.trimmingCharacters(in: .whitespacesAndNewlines)
                return t.isEmpty ? nil : t
            },
            stepUp: stepUp, subject: subject, consentKind: consentKind,
            integrationSource: integrationSource, pendingOwner: pendingOwner,
            recommendedAction: Self.nonEmpty(recommendedAction), recommendedReason: Self.nonEmpty(recommendedReason),
            sharedByAnother: sharedByAnother))
    }

    /// A trimmed string, or `nil` when nothing is left.
    static func nonEmpty(_ raw: String?) -> String? {
        guard let t = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
        return t
    }

    public static func == (lhs: TrackerItem, rhs: TrackerItem) -> Bool {
        lhs.storage === rhs.storage || lhs.storage.fields == rhs.storage.fields
    }

    public func hash(into hasher: inout Hasher) { hasher.combine(storage.fields) }

    public init?(json: [String: Any]) {
        guard let id = json["id"] as? String, let num = (json["num"] as? NSNumber)?.intValue,
              let kind = (json["kind"] as? String).flatMap(ItemKind.init(rawValue:)),
              let state = (json["state"] as? String).flatMap(ItemState.init(rawValue:)),
              let title = json["title"] as? String, let origin = json["origin_convo_id"] as? String,
              let createdAt = msDate(json["created_at"]), let updatedAt = msDate(json["updated_at"])
        else { return nil }
        let hasImageRaw = json["has_image"]
        self.init(
            id: id, num: num, kind: kind, state: state,
            resolution: (json["resolution"] as? String).flatMap(ItemResolution.init(rawValue:)),
            awaiting: (json["awaiting"] as? String).flatMap(ItemAwaiting.init(rawValue:)),
            rank: (json["rank"] as? NSNumber)?.doubleValue ?? 0, title: title, body: json["body"] as? String ?? "",
            labels: json["labels"] as? [String] ?? [],
            links: (json["links"] as? [[String: Any]] ?? []).compactMap(TrackerLink.init(json:)),
            attachments: (json["attachments"] as? [[String: Any]] ?? []).compactMap(TrackerAttachment.init(json:)),
            supersedes: json["supersedes"] as? String, originConvoID: origin,
            createdBy: (json["created_by"] as? String).flatMap(ItemAuthor.init(rawValue:)) ?? .agent,
            createdAt: createdAt, updatedAt: updatedAt, closedAt: msDate(json["closed_at"]),
            commentCount: (json["comment_count"] as? NSNumber)?.intValue ?? 0,
            lastCommentAt: msDate(json["last_comment_at"]),
            hasImage: (hasImageRaw as? Bool) ?? (((hasImageRaw as? NSNumber)?.intValue ?? 0) != 0),
            missionID: json["mission_id"] as? String,
            missionNum: (json["mission_num"] as? NSNumber)?.intValue,
            actions: json["actions"] as? [String] ?? [],
            chosenAction: json["chosen_action"] as? String,
            originConvoTitle: (json["origin_convo_title"] as? String).flatMap { $0.isEmpty ? nil : $0 },
            lastUserInputAt: msDate(json["last_user_input_at"]),
            working: ItemWorking(json: json["working"] as? [String: Any]),
            handover: ItemHandover(json: json["handover"] as? [String: Any]),
            contributor: Contributor(json: json["contributor"]),
            deviceName: json["device_name"] as? String,
            stepUp: json["step_up"] as? Bool ?? false,
            subject: json["subject"] as? [String: String],
            consentKind: json["consent"] as? String,
            multiSelect: json["multi_select"] as? Bool ?? false,
            chosenActions: json["chosen_actions"] as? [String],
            integrationSource: IntegrationSource(json: json["source"]),
            pendingOwner: json["pending_owner"] as? Bool ?? false,
            recommendedAction: json["recommended_action"] as? String,
            recommendedReason: json["recommended_reason"] as? String,
            sharedByAnother: json["owner"] is [String: Any])
    }

    /// Where a closed item sorts in the For you list's Closed tab, and the
    /// time its row shows: the user's own last input when the journal
    /// reports one, else when it was closed. An agent often closes an item
    /// long after the user answered it, so the close time alone buries a
    /// decision the user has just made.
    /// The name the item's own post is headed with: the contributor who
    /// filed it into the user's mission, else "You", else the box that
    /// filed it — as an agent's comment is headed with its box — and
    /// "Agent" only when the journal names none.
    public var filerName: String {
        if let integrationSource { return integrationSource.displayName }
        if let contributor { return contributor.label }
        if createdBy == .user { return "You" }
        return deviceName ?? "Agent"
    }

    /// Whether the user wrote the post themselves: a contributor's post
    /// is theirs, whichever side of them wrote it.
    public var isMine: Bool { createdBy == .user && contributor == nil }

    public var closedSortDate: Date { lastUserInputAt ?? closedAt ?? updatedAt }

    public var needsUser: Bool { state == .open && awaiting == .user }

    /// The label that puts a task in the spare-allowance backlog (journal
    /// `BACKLOG_LABEL`).
    public static let spareAllowanceLabel = "spare-allowance"

    /// An open task in the spare-allowance backlog.
    public var isSpareAllowanceTask: Bool {
        kind == .task && state == .open && labels.contains(Self.spareAllowanceLabel)
    }

    /// Whether the item belongs on For you's Done tab: a question,
    /// decision or notice that is closed, or still open but answered —
    /// the user has acted on it and it no longer waits on them (a
    /// question they tapped Go on, until its agent closes it). Without
    /// the open ones, an item the user had just answered was on neither
    /// tab. Only an agent's item counts while open: one the user filed
    /// themselves is work they handed out, not something they answered.
    /// The journal's `state=done` view is the same rule.
    public var isDoneForUser: Bool {
        guard kind != .task else { return false }
        return state == .closed || (createdBy != .user && awaiting != .user && lastUserInputAt != nil)
    }

    /// The label of a notice's one action. Tapping it posts the ordinary
    /// action reply, and the journal closes the notice as done.
    public static let seenAction = "Seen"

    /// Whether this is an open notice that still offers its "Seen" button
    /// — the For you row's one-tap button and swipe action.
    public var offersSeen: Bool { kind == .notice && offeredActions.contains(Self.seenAction) }

    /// The label that marks a consent ask's item (the journal's
    /// `CONSENT_LABEL`).
    public static let consentLabel = "consent"

    /// The labels a consent ask answers with in one tap. A label outside
    /// these (a hand-over's "Pick a box") needs the item's own screen.
    public static let oneTapConsentAnswers: Set<String> = ["Approve", "Accept", "Decline"]

    /// Whether `label` is a consent ask's yes, drawn filled as the request
    /// card draws its Approve.
    public static func isAffirmativeAnswer(_ label: String) -> Bool { label == "Approve" || label == "Accept" }

    /// The answers a For you row carries under it: an open question
    /// awaiting the user, labelled `consent`, whose every action is a
    /// one-tap answer. Empty for everything else. A tap answers the ask
    /// exactly as its card does (the journal runs the same path).
    public var rowConsentAnswers: [String] {
        guard kind == .question, needsUser, !multiSelect, labels.contains(Self.consentLabel), !actions.isEmpty,
              actions.allSatisfy(Self.oneTapConsentAnswers.contains) else { return [] }
        return actions
    }

    /// The action buttons the detail view offers: all of them while the
    /// item is open, none once it is closed (the contract hides them — a
    /// closed item takes a reply, not a button press).
    public var offeredActions: [String] { state == .open ? actions : [] }
}

extension TrackerItem {
    /// Whether this item, as the list describes it, has replies that
    /// `stored` lacks. The count is compared as well as the time: the user's
    /// own reply is stored as it is sent, and can be newer than one from an
    /// agent that is still missing.
    public func hasReplies(missingFrom stored: [TrackerComment]) -> Bool {
        let replies = stored.filter { $0.kind == .comment }
        if replies.count < commentCount { return true }
        guard let lastCommentAt else { return false }
        return replies.allSatisfy { $0.createdAt < lastCommentAt }
    }

    /// Every image in this item's thread, in the order the thread shows
    /// them: the item's own attachments, then each comment's, oldest
    /// comment first. The fullscreen viewer steps through this list (Mac
    /// ←/→, iOS sideways swipe), so both apps page through the same images
    /// in the same order.
    public func threadImageAttachments(comments: [TrackerComment]) -> [TrackerAttachment] {
        (attachments + comments.flatMap(\.attachments)).filter(\.isImage)
    }
}

public struct TrackerComment: Identifiable, Equatable, Hashable, Sendable {
    public enum Kind: String, Sendable { case comment, status }
    public let id: String
    public let itemID: String
    public let author: ItemAuthor
    public let deviceID: Int64
    public let kind: Kind
    public let body: String
    public let attachments: [TrackerAttachment]
    public let statusFrom: TrackerItem.StatusSnapshot?
    public let statusTo: TrackerItem.StatusSnapshot?
    public let createdAt: Date
    /// The action this reply was a tap on (its `body` is the same label),
    /// or `nil` for a typed reply and on journals that predate action
    /// buttons. With `replyTo` it answered that comment's buttons; without,
    /// the item's own.
    public let action: String?
    /// One-tap answers an agent attached to this comment (comment action
    /// buttons, contract 2026-10-04) — a follow-up question in the thread.
    /// `[]` on every other comment and from a journal that predates them.
    public let actions: [String]
    /// The label of the most recent tap on `actions`, as the journal
    /// records it; `nil` when none has been tapped.
    public let chosenAction: String?
    /// Whether this comment's `actions` are a multi-select list (a
    /// follow-up question answered with any number of them). False on
    /// every other comment and from a journal that predates the field.
    public let multiSelect: Bool
    /// Every label of the latest answer to this comment's `actions`: the
    /// ticked ones of a multi-select answer, `[label]` after a tap, `[]`
    /// before any. Read from `chosen_action` alone on an older journal.
    public let chosenActions: [String]
    /// The labels this reply ticked, when it is a multi-select answer
    /// (`action` is then the first of them); `[]` for every other comment.
    public let selected: [String]
    /// The comment whose buttons this tap answered; `nil` for a tap on the
    /// item's own buttons and for every reply that is not a tap.
    public let replyTo: String?
    /// Who wrote an agent's comment, as the journal names them: the box,
    /// and the conversation its session writes from. All `nil` on the
    /// user's own comments, from a journal that predates the fields, and
    /// (the conversation) when the writing session named none.
    public let deviceName: String?
    public let convoID: String?
    public let convoTitle: String?
    /// The contributor who wrote this comment (or closed / reopened the
    /// item) in the user's mission; `nil` otherwise.
    public let contributor: Contributor?
    /// The journal's own words for who wrote it, when the comment came from
    /// another person: "bob" or "bob's agent" — set on a contributor's
    /// comments and on every comment copied over by a hand-over. `nil` on
    /// everything written in the user's own log.
    public let attribution: String?
    /// The cancelled reply this one is the edited version of: the user
    /// withdrew that reply before it reached the agent and sent this in its
    /// place. The thread shows this reply alone. `nil` on every other
    /// comment.
    public let replaces: String?
    /// A tap on this comment's buttons needs a signature (a follow-up
    /// question an agent marked step-up). False on every other comment.
    public let stepUp: Bool
    /// The subject signed with a tap on this comment's buttons, when it is
    /// step-up and carries one of its own.
    public let subject: [String: String]?
    /// Whether this tap was accepted with a signed approval, and the key
    /// that signed it (from the stored statement).
    public let signedKeyID: String?
    /// The integration that wrote this comment (its own comment, close or
    /// reopen), from the journal's `source` tag; `nil` on every comment
    /// the user, an agent or another person wrote — the user's tap on a
    /// button an integration labelled included — and whenever integration
    /// identities are switched off.
    public var integrationSource: IntegrationSource? {
        IntegrationIdentities.isEnabled ? storedIntegrationSource : nil
    }
    /// What the journal sent, whatever the switch says: what the cache keeps.
    public let storedIntegrationSource: IntegrationSource?
    /// The one of `actions` the agent would pick (`recommended_action`),
    /// and its one-line reason (`recommended_reason`). A hint only. `nil`
    /// when none is set and from a journal that predates the fields.
    public let recommendedAction: String?
    public let recommendedReason: String?

    public init(id: String, itemID: String, author: ItemAuthor, deviceID: Int64 = 0, kind: Kind = .comment,
                body: String, attachments: [TrackerAttachment] = [], statusFrom: TrackerItem.StatusSnapshot? = nil,
                statusTo: TrackerItem.StatusSnapshot? = nil, createdAt: Date = Date(), action: String? = nil,
                actions: [String] = [], chosenAction: String? = nil, replyTo: String? = nil,
                deviceName: String? = nil, convoID: String? = nil, convoTitle: String? = nil,
                contributor: Contributor? = nil, attribution: String? = nil, replaces: String? = nil,
                stepUp: Bool = false, subject: [String: String]? = nil, signedKeyID: String? = nil,
                multiSelect: Bool = false, chosenActions: [String]? = nil, selected: [String] = [],
                integrationSource: IntegrationSource? = nil,
                recommendedAction: String? = nil, recommendedReason: String? = nil) {
        self.storedIntegrationSource = integrationSource
        self.recommendedAction = TrackerItem.nonEmpty(recommendedAction)
        self.recommendedReason = TrackerItem.nonEmpty(recommendedReason)
        self.multiSelect = multiSelect
        self.chosenActions = chosenActions ?? chosenAction.map { [$0] } ?? []
        self.selected = selected
        self.replaces = replaces
        self.stepUp = stepUp
        self.subject = subject
        self.signedKeyID = signedKeyID
        self.id = id; self.itemID = itemID; self.author = author; self.deviceID = deviceID; self.kind = kind
        self.body = body; self.attachments = attachments; self.statusFrom = statusFrom; self.statusTo = statusTo
        self.createdAt = createdAt; self.action = action
        self.actions = actions; self.chosenAction = chosenAction; self.replyTo = replyTo
        self.deviceName = deviceName; self.convoID = convoID; self.convoTitle = convoTitle
        self.contributor = contributor
        self.attribution = attribution.flatMap {
            let t = $0.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? nil : t
        }
    }

    /// Another person's words for who wrote this: the journal's
    /// `attribution`, else the contributor's label. `nil` for the user's own
    /// side.
    public var personAttribution: String? { attribution ?? contributor?.label }

    /// Whether the user wrote this themselves, not another person writing
    /// into the user's mission (nor a comment a hand-over copied).
    public var isMine: Bool { author == .user && personAttribution == nil }

    /// The name a comment is headed with: "You", the box that wrote an
    /// agent's comment, or "Agent" when the journal names no box.
    public var authorName: String {
        if let integrationSource { return integrationSource.displayName }
        // Another person (or their agent) wrote it: their name, never "You"
        // nor a box of the user's — it came from neither.
        if let person = personAttribution { return person }
        if author == .user { return "You" }
        let box = deviceName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return box.isEmpty ? "Agent" : box
    }

    /// The conversation an agent's comment was written from, when the
    /// journal names it: its id, to open it, and its title, flattened to
    /// one line. `nil` for the user's comments and when none is known.
    public var authorConversation: (id: String, title: String)? {
        guard author == .agent, integrationSource == nil, let convoID, !convoID.isEmpty else { return nil }
        let title = (convoTitle ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return title.isEmpty ? nil : (convoID, title)
    }

    public init?(json: [String: Any]) {
        guard let id = json["id"] as? String, let itemID = json["item_id"] as? String,
              let author = (json["author"] as? String).flatMap(ItemAuthor.init(rawValue:)),
              let kind = (json["kind"] as? String).flatMap(Kind.init(rawValue:)),
              let createdAt = msDate(json["created_at"]) else { return nil }
        let meta = json["meta"] as? [String: Any]
        self.init(id: id, itemID: itemID, author: author, deviceID: (json["device_id"] as? NSNumber)?.int64Value ?? 0,
                  kind: kind, body: json["body"] as? String ?? "",
                  attachments: (json["attachments"] as? [[String: Any]] ?? []).compactMap(TrackerAttachment.init(json:)),
                  statusFrom: TrackerItem.StatusSnapshot(json: meta?["from"] as? [String: Any]),
                  statusTo: TrackerItem.StatusSnapshot(json: meta?["to"] as? [String: Any]), createdAt: createdAt,
                  action: json["action"] as? String ?? meta?["action"] as? String,
                  actions: json["actions"] as? [String] ?? [],
                  chosenAction: json["chosen_action"] as? String,
                  replyTo: json["reply_to"] as? String ?? meta?["reply_to"] as? String,
                  deviceName: json["device_name"] as? String, convoID: json["convo_id"] as? String,
                  convoTitle: json["convo_title"] as? String,
                  contributor: Contributor(json: json["contributor"]),
                  attribution: json["attribution"] as? String,
                  replaces: json["replaces"] as? String ?? meta?["replaces"] as? String,
                  stepUp: json["step_up"] as? Bool ?? false,
                  subject: json["subject"] as? [String: String],
                  signedKeyID: Self.signingKeyID(json["approval"]),
                  multiSelect: json["multi_select"] as? Bool ?? false,
                  chosenActions: json["chosen_actions"] as? [String],
                  selected: json["selected"] as? [String] ?? meta?["selected"] as? [String] ?? [],
                  integrationSource: Self.integrationSource(json),
                  recommendedAction: json["recommended_action"] as? String,
                  recommendedReason: json["recommended_reason"] as? String)
    }

    /// An integration's tag on its own comment. A tap comment carries the
    /// tag of the integration that wrote the label it copies, but the tap
    /// is still the user's: only an agent-authored comment is the
    /// integration's own words.
    private static func integrationSource(_ json: [String: Any]) -> IntegrationSource? {
        guard json["author"] as? String == ItemAuthor.agent.rawValue else { return nil }
        return IntegrationSource(json: json["source"])
    }

    /// The `key_id` inside a stored approval's statement.
    private static func signingKeyID(_ raw: Any?) -> String? {
        guard let approval = raw as? [String: Any], let statement = approval["statement"] as? String,
              let obj = (try? JSONSerialization.jsonObject(with: Data(statement.utf8))) as? [String: Any]
        else { return nil }
        return obj["key_id"] as? String
    }

    /// The action buttons the thread offers under this comment: its
    /// actions while the item is open, none once it is closed — the rule
    /// the item's own buttons follow (`TrackerItem.offeredActions`).
    public func offeredActions(itemIsOpen: Bool) -> [String] { itemIsOpen ? actions : [] }

    /// This comment with `label` recorded as the tap on its buttons — what
    /// the journal's `chosen_action` will say once the thread is refetched.
    public func choosing(_ label: String) -> TrackerComment { choosing([label]) }

    /// This comment with `labels` recorded as the latest answer to its
    /// buttons — a multi-select answer's ticked labels, or one tap's label.
    public func choosing(_ labels: [String]) -> TrackerComment {
        TrackerComment(id: id, itemID: itemID, author: author, deviceID: deviceID, kind: kind, body: body,
                       attachments: attachments, statusFrom: statusFrom, statusTo: statusTo, createdAt: createdAt,
                       action: action, actions: actions, chosenAction: labels.first, replyTo: replyTo,
                       deviceName: deviceName, convoID: convoID, convoTitle: convoTitle,
                       contributor: contributor, attribution: attribution, replaces: replaces,
                       stepUp: stepUp, subject: subject, signedKeyID: signedKeyID,
                       multiSelect: multiSelect, chosenActions: labels, selected: selected,
                       recommendedAction: recommendedAction, recommendedReason: recommendedReason)
    }

    /// The text a thread card draws for this comment: its body, led by
    /// every label it ticked when it is a multi-select answer whose body
    /// does not already list them (an answer sent with a note of its own).
    public var threadBody: String {
        guard !selected.isEmpty else { return body }
        let labels = selected.joined(separator: ", ")
        let note = body.trimmingCharacters(in: .whitespacesAndNewlines)
        if note.isEmpty { return labels }
        return note == labels ? body : labels + "\n\n" + body
    }
}
