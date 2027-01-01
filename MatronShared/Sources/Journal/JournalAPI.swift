import Foundation
import MatronModels

public struct LoginResponse: Equatable, Sendable {
    public let token: String
    public let deviceID: Int64
    public let userID: Int64
}

/// One of the user's agent boxes, as listed by `GET /snapshot`. Just
/// identity and label — the full device row (lag, cursor, last seen) is
/// `DeviceDTO` from `GET /devices`.
public struct AgentDTO: Equatable, Sendable {
    public let id: Int64
    public let name: String
    /// User-chosen roster tag character, journal-held so every device shows
    /// the same letter. nil = automatic (clients derive one from the name).
    public let tagChar: String?
    /// False when the server never sent the `tag_char` key at all — a
    /// journal predating tags. There nil means "unknown", not "cleared",
    /// and `JournalStore.replaceAgents` preserves the local mirror instead
    /// of wiping migration-seeded letters on every snapshot. A tag-aware
    /// server always sends the key (an explicit null = authoritative
    /// clear), so the default is true.
    public let tagCharKnown: Bool

    public init(id: Int64, name: String, tagChar: String? = nil, tagCharKnown: Bool = true) {
        self.id = id
        self.name = name
        self.tagChar = tagChar
        self.tagCharKnown = tagCharKnown
    }
}

public struct SnapshotResponse: Equatable, Sendable {
    public let conversations: [ConvoSummaryDTO]
    /// The user's agent boxes, id → name. Empty on a server predating the
    /// field, which simply means no chips.
    public let agents: [AgentDTO]
    public let seq: Int64
    /// The user's Coordinator conversation, when the server names one.
    public var coordinatorConvoID: String?
    /// What to ask with next time (`JournalAPI.snapshot(since:)`), or nil
    /// when the journal gave none: it can't say what changed.
    public var listVersion: String? = nil
    /// Whether `conversations` is only what changed since the version asked
    /// with. A conversation that is not in it is unchanged, not gone.
    public var isPartial = false
}

public enum JournalAPIError: Error, Equatable, Sendable {
    case badCredentials
    case lockedOut(retryAfterSeconds: Int)
    case rateLimited
    case unauthenticated
    case forbidden
    case notFound
    /// 409 — exactly-once semantics: `pair/approve` (already approved),
    /// `link/claim` (code already claimed), `link/approve` (nothing to
    /// approve yet, or already resolved). `message` is the journal's own
    /// sentence when it sends one (an item action tap on a consent ask that
    /// was already answered: "Already answered: this request was
    /// approved."), `nil` otherwise.
    case conflict(message: String? = nil)
    /// 403 `approval_required`: the account has an approval key and this
    /// request needed a signature it did not carry.
    case approvalRequired
    /// 400 `approval_invalid`: the journal refused the signed approval.
    /// `reason` is its own word: `mismatch`, `nonce`, `revoked_key`,
    /// `wrong_device`, `unknown_key`, `signature`, `bad_statement`.
    case approvalInvalid(reason: String)
    /// 423 `account_locked`: the whole account is locked; nothing is
    /// accepted until it is cleared.
    case accountLocked
    case http(status: Int, message: String)
    case transport(String)
}

extension JournalAPIError {
    /// The details of the `.transport`s that are an answer the client
    /// could not read, as opposed to no answer at all.
    static let unreadableDetailPrefixes = ["non-JSON", "non-HTTP", "malformed"]

    /// The journal could not be reached at all: no connection, or a
    /// network with no way out. Not a request that was called off, and not
    /// an answer that could not be read.
    public var isUnreachable: Bool {
        guard case .transport(let detail) = self, !isCancellation else { return false }
        return !Self.unreadableDetailPrefixes.contains { detail.hasPrefix($0) }
    }
}

extension JournalAPIError {
    /// The detail of the `.transport` a called-off request throws.
    static let cancelledDetail = "cancelled"

    /// The request was called off (its task cancelled) rather than failed:
    /// nothing to tell the reader about.
    public var isCancellation: Bool {
        if case .transport(let detail) = self { return detail == Self.cancelledDetail }
        return false
    }
}

/// Human-readable descriptions: these errors surface verbatim in UI banners
/// via `error.localizedDescription` (chat error overlay, composer send
/// error, sign-in form). Without this conformance Foundation renders the
/// gibberish "MatronJournal.JournalAPIError error 2." (a rate-limit on a flaky link shown as an enum dump).
extension JournalAPIError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .badCredentials:
            return "Invalid credentials."
        case .lockedOut(let retryAfterSeconds):
            return "Too many attempts — try again in \(retryAfterSeconds)s."
        case .rateLimited:
            return "The server is busy — trying again shortly."
        case .unauthenticated:
            return "Signed out by the server — please sign in again."
        case .forbidden:
            return "The server refused the request."
        case .notFound:
            return "Not found on the server."
        case .conflict(let message):
            return message.flatMap { $0.isEmpty ? nil : $0 } ?? "Already handled — possibly on another device."
        case .approvalRequired:
            return "This needs a signature from an approval key. Approve it on an iPhone or Mac that has one."
        case .approvalInvalid(let reason):
            return Self.approvalInvalidText(reason)
        case .accountLocked:
            return "This account is locked."
        case .http(let status, let message):
            return message.isEmpty ? "Server error (HTTP \(status))." : message
        case .transport(let detail):
            return detail.isEmpty ? "Couldn't reach the server." : "Couldn't reach the server — \(detail)"
        }
    }
}

extension JournalAPIError {
    /// One sentence for each reason the journal (or a box) gives for
    /// refusing a signed approval.
    public static func approvalInvalidText(_ reason: String) -> String {
        switch reason {
        case "mismatch":
            return "The request changed while you were approving it, or this device's clock is wrong. Check it and approve again."
        case "nonce", "nonce_reused":
            return "The approval took too long to send. Approve again."
        case "stale":
            return "The approval was too old when it arrived. Approve again."
        case "revoked_key":
            return "This device's approval key has been removed from the account. Set up a new key in Settings."
        case "wrong_device":
            return "This device's approval key is not attached to this sign-in. Re-attach it in Settings, then approve again."
        case "unknown_key":
            return "The account does not have this device's approval key. Set up a new key in Settings."
        case "signature", "bad_statement":
            return "The approval signature was refused."
        default:
            return reason.isEmpty ? "The approval was refused." : "The approval was refused (\(reason))."
        }
    }
}

/// What the journal says when it refuses a request because the whole
/// account is locked: since when, and whether this device can unlock it
/// (it holds an approval key old enough, so the journal froze it instead
/// of signing it out).
public struct AccountLock: Equatable, Sendable {
    /// When the lock began, epoch ms; nil when the answer left it out.
    public let since: Int64?
    /// This device was frozen, not signed out: it keeps its token and can
    /// unlock the account with a signed statement.
    public let canUnlock: Bool

    public init(since: Int64?, canUnlock: Bool) {
        self.since = since
        self.canUnlock = canUnlock
    }

    /// From an object that says `account_locked`: an HTTP answer's body or
    /// a socket's control error. `since` and `unlock` as the journal sends
    /// them.
    public static func decode(_ obj: [String: Any]) -> AccountLock {
        AccountLock(since: (obj["since"] as? NSNumber)?.int64Value, canUnlock: obj["unlock"] as? Bool ?? false)
    }

    /// From an HTTP answer: 423 with `account_locked`, or any 423.
    static func decode(status: Int, data: Data) -> AccountLock? {
        let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        guard status == 423 || obj?["error"] as? String == "account_locked" else { return nil }
        return decode(obj ?? [:])
    }
}

/// What a box that checks approvals reports about its lock, in `GET
/// /devices` and in live `device_meta` frames: `{on, until,
/// lockdown_until}`. A box that does not check approvals reports nothing.
public struct BoxLock: Equatable, Sendable {
    /// Locked: the box starts a turn from outside only once it is unlocked.
    public let on: Bool
    /// When the open unlock window ends; `nil` with no window open.
    public let until: Date?
    /// When the box's lockdown ends, after it refused several approvals;
    /// `nil` when it is not in lockdown, and from a server that does not
    /// pass the field on.
    public let lockdownUntil: Date?

    public init(on: Bool = true, until: Date? = nil, lockdownUntil: Date? = nil) {
        self.on = on
        self.until = until
        self.lockdownUntil = lockdownUntil
    }

    /// Whether an unlock window is open at `now`.
    public func isUnlocked(at now: Date = Date()) -> Bool {
        guard let until else { return false }
        return until > now
    }

    /// Whether the box is in lockdown at `now`.
    public func isInLockdown(at now: Date = Date()) -> Bool {
        guard let lockdownUntil else { return false }
        return lockdownUntil > now
    }

    /// Whether there is anything to show: the box is locked, has (or had)
    /// an unlock window, or is in lockdown. False for a box that checks
    /// approvals but is in none of those states.
    public func isShown(at now: Date = Date()) -> Bool {
        on || until != nil || isInLockdown(at: now)
    }

    /// `nil` for anything but an object: absent and `null` both mean the
    /// box reports no lock.
    public static func decode(_ raw: Any?) -> BoxLock? {
        guard let obj = raw as? [String: Any] else { return nil }
        func date(_ key: String) -> Date? {
            (obj[key] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1000) }
        }
        return BoxLock(on: obj["on"] as? Bool ?? false, until: date("until"), lockdownUntil: date("lockdown_until"))
    }
}

/// One row of `GET /devices` — a client (app) or agent (headless box)
/// enrolled on the signed-in user's account. Timestamps are epoch ms;
/// `lastSeenAt` is nil for a device that has never connected.
public struct DeviceDTO: Equatable, Sendable, Identifiable {
    public let id: Int64
    public let kind: String   // "client" | "agent"
    public let name: String
    public let createdAt: Int64
    public let cursor: Int64
    /// User's head seq minus this device's cursor — how far behind its
    /// journal sync is. 0 = up to date.
    public let lag: Int64
    public let lastSeenAt: Int64?
    public let isSelf: Bool
    /// Whether the device has a live journal connection right now (agent
    /// RPC would reach it). Defaults false when the server predates the
    /// flag.
    public let connected: Bool
    /// User-chosen roster tag character (agent boxes; journal-held). nil =
    /// automatic, and always nil from a server predating the field.
    public let tagChar: String?
    /// An agent box's last capacity report (journal PR #82) — usage,
    /// allowances and account, with when the box sent them. nil until the
    /// box has ever reported, and always nil from a journal predating it.
    public let status: BoxStatus?
    /// An agent box's defaults for new sessions (journal "Box defaults").
    /// nil for a client, and for every box from a journal predating them —
    /// which is how Settings ▸ Devices knows to hide the editor. A `var` so
    /// the Devices screen can show a pick, or a live `box_defaults` frame,
    /// without re-fetching the roster.
    public var defaults: BoxDefaults?
    /// A protected box: work aimed at it needs the user's own approval,
    /// signed once the account has an approval key. Always false for a
    /// client and from a journal predating the flag.
    public var isProtected: Bool
    /// The box's locked mode, `nil` when it is not in it.
    public var locked: BoxLock?
    /// A client whose token went unused too long and stopped working; the
    /// row stays until it is removed.
    public var idleExpired: Bool

    public init(id: Int64, kind: String, name: String, createdAt: Int64,
                cursor: Int64, lag: Int64, lastSeenAt: Int64?, isSelf: Bool,
                connected: Bool = false, tagChar: String? = nil, status: BoxStatus? = nil,
                defaults: BoxDefaults? = nil, isProtected: Bool = false, locked: BoxLock? = nil,
                idleExpired: Bool = false) {
        self.isProtected = isProtected
        self.locked = locked
        self.idleExpired = idleExpired
        self.id = id
        self.kind = kind
        self.name = name
        self.createdAt = createdAt
        self.cursor = cursor
        self.lag = lag
        self.lastSeenAt = lastSeenAt
        self.isSelf = isSelf
        self.connected = connected
        self.tagChar = tagChar
        self.status = status
        self.defaults = defaults
    }
}

/// The user's answer to an agent-chat consent card. Mirrors the `decision`
/// field of `POST /agent-chat/answer`. Lives here rather than beside
/// `AgentChatRequest` in MatronEvents because it is a wire argument, not an
/// event — and MatronJournal is a leaf that does not depend on MatronEvents.
public enum AgentChatDecision: String, Equatable, Sendable, Codable {
    case approve
    case deny
}

/// The user's answer to an agent-spawn consent card. Mirrors the `decision`
/// field of `POST /agent-spawn/answer`. Its own type rather than a shared one
/// with `AgentChatDecision`: the two cards answer different endpoints with
/// different keys, and a single enum would make it easy to hand one card's
/// decision to the other's call.
public enum AgentSpawnDecision: String, Equatable, Sendable, Codable {
    case approve
    case deny
}

/// One row of `GET /agent-chat/pending` — an agent's request to chat that is
/// parked waiting on this user. The durable form of the consent card, for
/// asks that arrived while no client was connected.
///
/// `roomID` + `targetDeviceID` are the answer key; the two names are the
/// devices', already sanitised server-side and nil when a device has since
/// been revoked.
public struct AgentChatPendingDTO: Equatable, Sendable, Identifiable {
    public let roomID: String
    public let targetDeviceID: Int64
    public let initiatorDeviceID: Int64
    public let initiatorName: String?
    public let targetName: String?
    public let topic: String?
    public let justification: String?
    public let roomTitle: String
    public let createdAt: Int64

    /// Unique per parked row: the server's own primary key for one
    /// (`convo_agents.convo_id`, `agent_device_id`).
    public var id: String { "\(roomID)/\(targetDeviceID)" }

    public init(roomID: String, targetDeviceID: Int64, initiatorDeviceID: Int64,
                initiatorName: String?, targetName: String?, topic: String?,
                justification: String?, roomTitle: String, createdAt: Int64) {
        self.roomID = roomID
        self.targetDeviceID = targetDeviceID
        self.initiatorDeviceID = initiatorDeviceID
        self.initiatorName = initiatorName
        self.targetName = targetName
        self.topic = topic
        self.justification = justification
        self.roomTitle = roomTitle
        self.createdAt = createdAt
    }

    /// Who to name on the card. Falls back to the device id rather than
    /// going blank when the requesting device has been revoked mid-ask.
    public var requesterLabel: String {
        let name = initiatorName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return name.isEmpty ? "Device \(initiatorDeviceID)" : name
    }

    /// Who is being asked. Meaningful only for an invite: a join row
    /// self-targets, so on a join this names the requester again.
    public var targetLabel: String {
        let name = targetName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return name.isEmpty ? "Device \(targetDeviceID)" : name
    }
}

/// `POST /pair/preview` — who is asking to join, shown to the user before
/// approve is offered (anti-phish requirement of the pairing design).
public struct PairPreview: Equatable, Sendable {
    public let requesterIP: String
    /// Seconds of TTL remaining on the pair code (codes live 10 minutes).
    public let expiresIn: Int

    public init(requesterIP: String, expiresIn: Int) {
        self.requesterIP = requesterIP
        self.expiresIn = expiresIn
    }
}

/// `POST /link/start` — a fresh device-link session for QR sign-in.
public struct LinkStart: Equatable, Sendable {
    /// Display form (`XXXX-XXXX`) — rendered under the QR and embedded in
    /// the payload verbatim.
    public let code: String
    public let expiresIn: Int

    public init(code: String, expiresIn: Int) {
        self.code = code
        self.expiresIn = expiresIn
    }
}

/// `POST /link/status` — what the show side's poll sees.
public enum LinkStatus: Equatable, Sendable {
    case waiting(expiresIn: Int)
    /// Someone claimed the code: show the approve card. The name is
    /// claimant-supplied; the IP is what the server saw — both go on
    /// screen before the user may approve (anti-phish, like PairPreview).
    case claimed(deviceName: String, requesterIP: String, expiresIn: Int)
}

/// `POST /link/claim` — the claimant's secret poll credential.
public struct LinkClaim: Equatable, Sendable {
    public let claimToken: String
    public let expiresIn: Int

    public init(claimToken: String, expiresIn: Int) {
        self.claimToken = claimToken
        self.expiresIn = expiresIn
    }
}

/// The identity minted at the approved `link/poll`. `username` exists
/// because the apps store the typed username as `UserSession.userID` and a
/// link claimant never types one.
public struct LinkApproval: Equatable, Sendable {
    public let token: String
    public let deviceID: Int64
    public let userID: Int64
    public let username: String

    public init(token: String, deviceID: Int64, userID: Int64, username: String) {
        self.token = token
        self.deviceID = deviceID
        self.userID = userID
        self.username = username
    }
}

/// `POST /link/poll` — pending until the starter acts; `denied` and
/// `approved` each arrive at most once (the server deletes the session).
public enum LinkPollResult: Equatable, Sendable {
    case pending
    case denied
    case approved(LinkApproval)
}

/// Thin HTTP surface of the journal server: login, snapshot, pagination,
/// push registration, plus the still-dormant media endpoint (spec'd; the
/// server lands it later in v1-completion — callers must tolerate
/// `.notFound` until then).
public actor JournalAPI {
    public nonisolated let serverURL: URL
    private let urlSession: URLSession
    /// Threads and messages before pictures and whole lists.
    private let textFirst: TextFirstGate
    private var token: String?
    /// Told the HTTP status of every answered request that carried a token,
    /// so the owner can notice the device's credentials being revoked (see
    /// `CredentialRevocationMonitor`). Unauthenticated requests and
    /// transport failures are not reported.
    private let authResponses: (@Sendable (Int) -> Void)?
    /// Told each time a token-bearing request is refused because the whole
    /// account is locked (HTTP 423 `account_locked`), with what the answer
    /// says about it.
    private let accountLocks: (@Sendable (AccountLock) -> Void)?
    /// Keeps slow, large and failed requests in the diagnostic file.
    private let requestLog: JournalRequestLog
    /// Where the last good answer to a few list requests is kept, for
    /// showing with no connection. nil keeps nothing.
    let lastGoodCache: LastGoodResponseCache?
    /// How many writes have changed each kept list (`forgetLastGood`).
    var lastGoodChanges: [LastGoodKey: Int] = [:]
    /// List requests sent so far, and per list the one whose answer was
    /// kept last (`lastGoodMark`).
    var lastGoodRequests = 0
    var lastGoodKept: [LastGoodKey: Int] = [:]

    public init(serverURL: URL, urlSession: URLSession = .shared, token: String? = nil,
                authResponses: (@Sendable (Int) -> Void)? = nil,
                accountLocks: (@Sendable (AccountLock) -> Void)? = nil,
                lastGood: LastGoodResponseCache? = nil,
                requestLog: JournalRequestLog = .shared) {
        self.textFirst = TextFirstGate()
        self.lastGoodCache = lastGood
        self.requestLog = requestLog
        self.serverURL = serverURL
        self.urlSession = urlSession
        self.token = token
        self.authResponses = authResponses
        self.accountLocks = accountLocks
    }

    /// Replaces this device's token: the journal gave it a new one (an
    /// unlock of a locked account) and the old one no longer works. A
    /// request still out with the old token is dropped when it answers,
    /// and its answer is not reported: a 401 for a token that has been
    /// replaced says nothing about the new one.
    public func replaceToken(_ newToken: String) {
        token = newToken
    }

    /// What an answer to a request sent with `sentWith` means for the
    /// owner, reported; throws when the token was replaced meanwhile.
    private func report(status: Int, data: Data, sentWith: String?) throws {
        guard let sentWith else { return }
        guard sentWith == token else { throw JournalAPIError.transport(JournalAPIError.cancelledDetail) }
        authResponses?(Self.credentialStatus(status, data: data))
        if let lock = AccountLock.decode(status: status, data: data) { accountLocks?(lock) }
    }

    public nonisolated var wsURL: URL {
        var components = URLComponents(url: serverURL, resolvingAgainstBaseURL: false)!
        components.scheme = components.scheme == "http" ? "ws" : "wss"
        components.percentEncodedPath = Self.basePath(of: components) + "/ws"
        return components.url!
    }

    /// The server URL's own path, normalized so endpoint paths can be
    /// appended: "" or "/" → "", "/prefix/" → "/prefix". Assigning an
    /// endpoint path directly used to REPLACE this prefix, so a server
    /// hosted under a subpath got every request at the host root (bugbot
    /// "Homeserver path prefix dropped").
    private nonisolated static func basePath(of components: URLComponents) -> String {
        var base = components.percentEncodedPath
        while base.hasSuffix("/") { base.removeLast() }
        return base
    }

    public func setToken(_ token: String?) {
        self.token = token
    }

    /// Who signs the requests that need an approval key. Set once by the
    /// app; without one every request goes unsigned, as before.
    private var approvalSigner: ApprovalSigner?

    public func setApprovalSigner(_ signer: ApprovalSigner?) {
        approvalSigner = signer
    }

    /// `body` with `approval` added when the account has an approval key:
    /// the signer shows the user what is being approved and signs it. It
    /// returns nil for an account with no key, and the request goes as it
    /// always did. Throws when the user cancels or this device cannot sign.
    func approved(_ body: [String: Any], _ request: ApprovalRequest) async throws -> [String: Any] {
        guard let approvalSigner, let approval = try await approvalSigner(request) else { return body }
        var signed = body
        signed["approval"] = approval.json
        return signed
    }

    /// What this app tells the journal it is signing in from, on
    /// `POST /login` and `POST /link/claim`. The journal keeps it with the
    /// device and never changes it: it is how the journal tells an app,
    /// which can hold a key in secure hardware, from a browser session.
    public static var platform: String {
        #if os(macOS)
        return "macos"
        #else
        return "ios"
        #endif
    }

    public func login(username: String, password: String, deviceName: String) async throws -> LoginResponse {
        let body = ["username": username, "password": password, "device_name": deviceName,
                    "platform": Self.platform]
        let (data, response) = try await rawRequest(path: "/login", method: "POST", body: body,
                                                    authenticated: false)
        guard response.statusCode == 200 else {
            // A right password for a user with two-factor answers 401 with
            // a ticket for the code step (see JournalAPI+TwoFactor.swift).
            if let challenge = Self.twoFactorChallenge(status: response.statusCode, data: data) {
                throw challenge
            }
            throw Self.error(status: response.statusCode, data: data)
        }
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw JournalAPIError.transport("non-JSON response for /login")
        }
        let login = try Self.loginResponse(from: obj)
        self.token = login.token
        return login
    }

    /// The chat list. `since` asks for only what changed: the `listVersion`
    /// the stored list came with, or "" for the whole list and its version.
    /// Nil asks for neither. The answer may be the whole list whatever was
    /// asked (`SnapshotResponse.isPartial`), and always is from a journal
    /// that predates this.
    public func snapshot(since: String? = nil) async throws -> SnapshotResponse {
        let obj = try await request(path: "/snapshot", query: since.map { [URLQueryItem(name: "since", value: $0)] } ?? [])
        let conversations = (obj["conversations"] as? [[String: Any]] ?? []).compactMap { c -> ConvoSummaryDTO? in
            guard let id = c["id"] as? String else { return nil }
            return ConvoSummaryDTO(
                id: id,
                title: c["title"] as? String ?? "",
                sessionState: c["session_state"] as? String ?? "running",
                lastSeq: (c["last_seq"] as? NSNumber)?.int64Value ?? 0,
                snippet: c["snippet"] as? String ?? "",
                createdAt: (c["created_at"] as? NSNumber)?.int64Value ?? 0,
                lastTS: (c["last_ts"] as? NSNumber)?.int64Value,
                // null for a normal conversation, the parent's id for a
                // subagent child. Absent on servers predating sub-chats.
                parentConvoID: c["parent_convo_id"] as? String,
                // Which box manages this conversation. Absent on older
                // servers -> nil -> no chip.
                agentDeviceID: (c["agent_device_id"] as? NSNumber)?.int64Value,
                // Multi-agent room membership (owner + joined). Absent for
                // solo conversations and on older servers -> nil.
                participants: (c["participants"] as? [NSNumber]).map { $0.map(\.int64Value) },
                // A room's participant conversation ids. Omitted for
                // non-rooms and on older servers -> nil (keep stored).
                participantConvos: c["participant_convos"] as? [String],
                // Current mission pointer and link count (spec 2026-09-30
                // §3). Key presence matters: null clears, absent keeps.
                missionID: c["mission_id"] as? String,
                missionIDKnown: c["mission_id"] != nil,
                missionCount: (c["mission_count"] as? NSNumber)?.intValue,
                // Only on archived rows, and only from a journal that
                // syncs the archive.
                archivedAt: (c["archived_at"] as? NSNumber)?.int64Value,
                unreadCount: (c["unread_count"] as? NSNumber)?.intValue,
                // An integration's feed and the journal's other own
                // conversations. Absent on older journals.
                system: (c["system"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            )
        }
        let agents = (obj["agents"] as? [[String: Any]] ?? []).compactMap { a -> AgentDTO? in
            guard let id = (a["device_id"] as? NSNumber)?.int64Value,
                  let name = a["name"] as? String else { return nil }
            // Key-presence carries meaning: absent = a server predating
            // tags (nil is "unknown"), present-but-null = an authoritative
            // "no tag". JSONSerialization surfaces a JSON null as NSNull,
            // so `a["tag_char"]` distinguishes the two.
            return AgentDTO(id: id, name: name, tagChar: a["tag_char"] as? String,
                            tagCharKnown: a["tag_char"] != nil)
        }
        return SnapshotResponse(conversations: conversations, agents: agents,
                                seq: (obj["seq"] as? NSNumber)?.int64Value ?? 0,
                                coordinatorConvoID: obj["coordinator_convo_id"] as? String,
                                listVersion: obj["list_version"] as? String,
                                isPartial: obj["partial"] as? Bool ?? false)
    }

    public func messages(convoID: String, beforeSeq: Int64?, limit: Int) async throws -> [JournalEvent] {
        var query = [URLQueryItem(name: "limit", value: String(limit))]
        if let beforeSeq {
            query.append(URLQueryItem(name: "before_seq", value: String(beforeSeq)))
        }
        let escaped = Self.pathSegment(convoID)
        let obj = try await request(path: "/convo/\(escaped)/messages", query: query)
        return (obj["events"] as? [[String: Any]] ?? []).compactMap(JournalEvent.init(frameObject:))
    }

    // MARK: Search (protocol.md "Journal search", the typed modes)

    /// `GET /search?mode=chats`: one row per conversation, exact-phrase
    /// conversations first, then every-word ones, newest first within each.
    public func searchChats(_ query: String, limit: Int, excludeSubagents: Bool) async throws -> [JournalSearchChat] {
        let obj = try await request(path: "/search", query: [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "mode", value: "chats"),
            URLQueryItem(name: "limit", value: String(limit)),
            URLQueryItem(name: "exclude_subagents", value: excludeSubagents ? "1" : "0"),
        ])
        return (obj["chats"] as? [[String: Any]] ?? []).compactMap(JournalSearchChat.init(json:))
    }

    /// `GET /search?mode=recent`: newest-first matches, optionally within
    /// one conversation (where the server allows up to 500).
    public func searchRecent(_ query: String, convoID: String?, limit: Int,
                             excludeSubagents: Bool) async throws -> [JournalSearchHit] {
        var items = [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "mode", value: "recent"),
            URLQueryItem(name: "limit", value: String(limit)),
            URLQueryItem(name: "exclude_subagents", value: excludeSubagents ? "1" : "0"),
        ]
        if let convoID { items.append(URLQueryItem(name: "convo_id", value: convoID)) }
        let obj = try await request(path: "/search", query: items)
        return (obj["hits"] as? [[String: Any]] ?? []).compactMap(JournalSearchHit.init(json:))
    }

    /// `GET /search/all`: the Search page's one query over everything —
    /// items, missions, projects and memories best match first, and the
    /// conversations whose messages match.
    public func searchAll(_ query: String, limit: Int) async throws -> GlobalSearchResults {
        Self.decodeSearchAll(try await request(path: "/search/all", query: [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "limit", value: String(limit)),
            URLQueryItem(name: "kinds", value: GlobalSearchResult.Kind.allCases.map(\.rawValue).joined(separator: ",")),
            URLQueryItem(name: "chats", value: "1"),
        ]))
    }

    /// Internal so `GlobalSearchAPITests` pins the decoding without an
    /// HTTP stub per shape. Lenient row by row: a kind this build does not
    /// know, or a row without an id or title, is dropped; a missing array
    /// is no rows.
    static func decodeSearchAll(_ obj: [String: Any]) -> GlobalSearchResults {
        let results = (obj["results"] as? [Any] ?? []).compactMap { element -> GlobalSearchResult? in
            guard let row = element as? [String: Any],
                  let kind = (row["kind"] as? String).flatMap(GlobalSearchResult.Kind.init(rawValue:)),
                  let id = row["id"] as? String, !id.isEmpty,
                  let title = row["title"] as? String else { return nil }
            func text(_ key: String) -> String? {
                guard let value = row[key] as? String, !value.isEmpty else { return nil }
                return value
            }
            return GlobalSearchResult(kind: kind, id: id, num: (row["num"] as? NSNumber)?.intValue,
                                      name: text("name"), title: title, state: text("state"),
                                      missionNum: (row["mission_num"] as? NSNumber)?.intValue,
                                      why: text("why") ?? "exact", field: text("field"), snippet: text("snippet"))
        }
        let chats = (obj["chats"] as? [Any] ?? []).compactMap { element -> GlobalSearchChat? in
            guard let row = element as? [String: Any],
                  let convoID = row["convo_id"] as? String, !convoID.isEmpty,
                  let top = row["top"] as? [String: Any],
                  let seq = (top["seq"] as? NSNumber)?.int64Value else { return nil }
            let ts = (top["ts"] as? NSNumber)?.doubleValue ?? 0
            return GlobalSearchChat(
                convoID: convoID, title: row["title"] as? String ?? "",
                count: (row["count"] as? NSNumber)?.intValue ?? 1,
                isExact: row["exact"] as? Bool ?? false, isLive: row["live"] as? Bool ?? false,
                top: GlobalSearchChat.Top(seq: seq, ts: Date(timeIntervalSince1970: ts / 1000),
                                          sender: top["sender"] as? String ?? "",
                                          excerpt: top["excerpt"] as? String ?? ""))
        }
        return GlobalSearchResults(results: results, chats: chats)
    }

    /// Dormant until the server lands `GET /media/:id` (v1-completion).
    public func mediaData(blobRef: String) async throws -> Data {
        let escaped = Self.pathSegment(blobRef)
        let (data, response) = try await rawRequest(path: "/media/\(escaped)", method: "GET", body: nil)
        guard response.statusCode == 200 else { throw Self.error(status: response.statusCode, data: data) }
        return data
    }

    /// A small copy of an image blob for drawing inline (GET
    /// /media/:id/preview): a WebP at most 1024 px on its longer side, or
    /// the file itself when the journal has no smaller copy of it — then
    /// `isOriginal` is true and the bytes are exactly `mediaData`'s. A 404
    /// is a missing blob or a journal without the route; callers fall back
    /// to `mediaData`, which tells the two apart.
    public func mediaPreviewData(blobRef: String) async throws -> (data: Data, isOriginal: Bool) {
        let escaped = Self.pathSegment(blobRef)
        let (data, response) = try await rawRequest(path: "/media/\(escaped)/preview", method: "GET", body: nil)
        guard response.statusCode == 200 else { throw Self.error(status: response.statusCode, data: data) }
        let kind = response.value(forHTTPHeaderField: "X-Matron-Preview")
        return (data, kind != "downscaled")
    }

    /// Uploads raw media bytes (POST /media, Bearer, `data` as the raw
    /// request body under `contentType`) and returns the server's
    /// `media_id`, which callers pass back as the `blob_ref` on a
    /// subsequent media `send`. Mirrors `mediaData(blobRef:)`'s request
    /// style and `error(status:data:)` mapping.
    public func uploadMedia(_ data: Data, contentType: String) async throws -> String {
        try await uploadMedia(data, contentType: contentType, progress: nil)
    }

    /// Progress-reporting variant: `progress` receives the fraction of the
    /// request body sent (0…1), delivered off the main thread. Built on a
    /// URLSessionUploadTask (rather than `rawRequest`'s `data(for:)`)
    /// because only a task exposes byte-level progress — the whole point on
    /// a slow uplink, where a multi-MB screenshot otherwise looks frozen.
    /// The timeout is raised well past the 60s default for the same
    /// reason: a legitimate slow upload must not die mid-body.
    public func uploadMedia(
        _ data: Data, contentType: String,
        progress: (@Sendable (Double) -> Void)?
    ) async throws -> String {
        try await uploadMedia(contentType: contentType, progress: progress) { session, request, completion in
            session.uploadTask(with: request, from: data, completionHandler: completion)
        }
    }

    /// Same upload, with the body streamed from a file instead of held in
    /// memory. For a process that cannot afford to load the file: a share
    /// extension is ended by the system well below the size of a large
    /// attachment.
    public func uploadMedia(
        fileAt fileURL: URL, contentType: String,
        progress: (@Sendable (Double) -> Void)?
    ) async throws -> String {
        try await uploadMedia(contentType: contentType, progress: progress) { session, request, completion in
            session.uploadTask(with: request, fromFile: fileURL, completionHandler: completion)
        }
    }

    private func uploadMedia(
        contentType: String,
        progress: (@Sendable (Double) -> Void)?,
        makeTask: (URLSession, URLRequest,
                   @escaping @Sendable (Data?, URLResponse?, Error?) -> Void) -> URLSessionUploadTask
    ) async throws -> String {
        var components = URLComponents(url: serverURL, resolvingAgainstBaseURL: false)!
        components.percentEncodedPath = Self.basePath(of: components) + "/media"
        var request = URLRequest(url: components.url!)
        request.httpMethod = "POST"
        request.timeoutInterval = 300
        let sentToken = token
        if let token {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")

        let (respData, response): (Data, HTTPURLResponse) = try await withCheckedThrowingContinuation { continuation in
            // Held in a box the completion closure can reach: the closure
            // invalidates the observation, and its capture is also what
            // keeps the observation alive for the task's lifetime.
            let observation = UploadObservation()
            let task = makeTask(urlSession, request) { body, resp, error in
                observation.invalidate()
                if let error {
                    continuation.resume(throwing: JournalAPIError.transport(error.localizedDescription))
                    return
                }
                guard let http = resp as? HTTPURLResponse else {
                    continuation.resume(throwing: JournalAPIError.transport("non-HTTP response"))
                    return
                }
                continuation.resume(returning: (body ?? Data(), http))
            }
            if let progress {
                observation.set(task.progress.observe(\.fractionCompleted, options: [.new]) { p, _ in
                    progress(p.fractionCompleted)
                })
            }
            task.resume()
        }
        try report(status: response.statusCode, data: respData, sentWith: sentToken)
        guard response.statusCode == 200 else { throw Self.error(status: response.statusCode, data: respData) }
        guard let obj = (try? JSONSerialization.jsonObject(with: respData)) as? [String: Any],
              let mediaID = obj["media_id"] as? String
        else { throw JournalAPIError.transport("malformed media upload response") }
        return mediaID
    }

    private final class UploadObservation: @unchecked Sendable {
        private let lock = NSLock()
        private var observation: NSKeyValueObservation?
        func set(_ observation: NSKeyValueObservation) {
            lock.lock(); self.observation = observation; lock.unlock()
        }
        func invalidate() {
            lock.lock(); observation?.invalidate(); observation = nil; lock.unlock()
        }
    }

    // MARK: Devices + pairing (journal PR #19 spec)

    /// The signed-in user's device roster. Order is not guaranteed by the
    /// server — callers sort. Pull-based: refresh on screen enter and after
    /// mutations; roster changes are not journal events.
    public func devices() async throws -> [DeviceDTO] {
        let mark = lastGoodMark(.devices)
        let obj = try await request(path: "/devices")
        rememberLastGood(obj, as: .devices, since: mark)
        return Self.decodeDevices(obj)
    }

    /// The device list as it was last fetched, for showing offline.
    public func lastGoodDevices() -> LastGood<[DeviceDTO]>? {
        lastGood(.devices) { Self.decodeDevices($0) }
    }

    static func decodeDevices(_ obj: [String: Any]) -> [DeviceDTO] {
        (obj["devices"] as? [[String: Any]] ?? []).compactMap { d -> DeviceDTO? in
            guard let id = (d["device_id"] as? NSNumber)?.int64Value else { return nil }
            return DeviceDTO(
                id: id,
                kind: d["kind"] as? String ?? "client",
                name: d["name"] as? String ?? "",
                createdAt: (d["created_at"] as? NSNumber)?.int64Value ?? 0,
                cursor: (d["cursor"] as? NSNumber)?.int64Value ?? 0,
                lag: (d["lag"] as? NSNumber)?.int64Value ?? 0,
                lastSeenAt: (d["last_seen_at"] as? NSNumber)?.int64Value,
                isSelf: d["is_self"] as? Bool ?? false,
                connected: d["connected"] as? Bool ?? false,
                tagChar: d["tag_char"] as? String,
                status: (d["status"] as? [String: Any]).flatMap(BoxStatus.parse),
                defaults: (d["defaults"] as? [String: Any]).flatMap(BoxDefaults.decodeRoster),
                isProtected: d["protected"] as? Bool ?? false,
                locked: BoxLock.decode(d["locked"]),
                idleExpired: d["idle_expired"] as? Bool ?? false
            )
        }
    }

    /// Immediate, permanent revocation — no undo; re-enrollment is the
    /// recovery path. Self-revocation is legal and means "sign out this
    /// device". 404 (`.notFound`) means already revoked elsewhere — callers
    /// treat it as success.
    public func revokeDevice(id: Int64) async throws {
        _ = try await request(path: "/devices/\(id)/revoke", method: "POST", body: [:])
    }

    /// Revokes ANOTHER of the user's devices: an account action, signed
    /// once the account has an approval key. Revoking a device revokes the
    /// approval key attached to it.
    public func revokeOtherDevice(id: Int64, name: String) async throws {
        let body = try await approved([:], ApprovalRequest(
            kind: .account, subject: ApprovalSubjects.revokeDevice(id: id),
            headline: "Sign out \(name)"))
        _ = try await request(path: "/devices/\(id)/revoke", method: "POST", body: body)
    }

    /// Marks or unmarks one of the user's agent boxes as protected
    /// (`POST /devices/:id/protected`): an account action.
    public func setDeviceProtected(id: Int64, name: String, on: Bool) async throws {
        let body = try await approved(["on": on], ApprovalRequest(
            kind: .account, subject: ApprovalSubjects.protectDevice(id: id, on: on),
            headline: on ? "Protect \(name)" : "Stop protecting \(name)"))
        _ = try await request(path: "/devices/\(id)/protected", method: "POST", body: body)
    }

    /// The server side of signing this device out, best effort: revoke its
    /// own token (`deviceID`, when known), which removes the device and its
    /// push registration together. Only when that is not possible or fails
    /// is the push registration dropped on its own. Revoking goes first so
    /// a slow first call under a caller's time limit can't keep the token
    /// alive. Errors are swallowed: the local sign-out goes ahead regardless.
    public func signOutThisDevice(deviceID: Int64?) async {
        if let deviceID, (try? await revokeDevice(id: deviceID)) != nil { return }
        try? await unregisterPush()
    }

    /// Renames a device. Client tokens only (the server 403s an agent), and
    /// 404 covers both "not yours" and "gone".
    public func renameDevice(id: Int64, name: String) async throws -> DeviceDTO {
        let obj = try await request(path: "/devices/\(id)/rename", method: "POST", body: ["name": name])
        guard let d = obj["device"] as? [String: Any],
              let deviceID = (d["device_id"] as? NSNumber)?.int64Value,
              let newName = d["name"] as? String
        else { throw JournalAPIError.transport("malformed rename response") }
        // Partial DTO: the rename response carries only identity and the new
        // name. Callers re-fetch the roster for the full row rather than
        // trusting these zeros — see DevicesViewModel.rename.
        return DeviceDTO(id: deviceID, kind: "", name: newName, createdAt: 0,
                         cursor: 0, lag: 0, lastSeenAt: nil, isSelf: false)
    }

    /// Sets or clears (nil) a device's roster tag character — the letter
    /// clients show beside the box. Journal-held so the choice follows the
    /// user to every device. Client tokens only; 404 covers "not yours"
    /// and "gone", like rename. The server keeps only the first grapheme
    /// of what it's sent; callers re-fetch the roster rather than trusting
    /// the echo, same as rename.
    public func setDeviceTag(id: Int64, tagChar: String?) async throws {
        _ = try await request(path: "/devices/\(id)/tag", method: "POST",
                              body: ["tag_char": tagChar ?? NSNull()])
    }

    /// Sets (or clears, nil) some of an agent box's defaults for new
    /// sessions — `PUT /devices/:id/defaults` with just the picked keys —
    /// and returns all three as the journal stored them (trimmed,
    /// lowercased; a new agent sent without a model clears the model). 400
    /// `bad_agent` / `bad_model` / `bad_effort` arrive as `.http(400,
    /// code)`; 404 is a box that is gone or a journal predating box
    /// defaults.
    public func setBoxDefaults(deviceID: Int64, _ picks: [BoxDefaults.Pick]) async throws -> BoxDefaults {
        var body: [String: Any] = [:]
        for pick in picks { body[pick.key.rawValue] = pick.value ?? NSNull() }
        let obj = try await request(path: "/devices/\(deviceID)/defaults", method: "PUT", body: body)
        guard let defaults = BoxDefaults.decodeState(obj) else {
            throw JournalAPIError.transport("malformed box defaults response")
        }
        return defaults
    }

    /// Previews a pairing code before approval. 404 = unknown, expired, or
    /// already approved (deliberately indistinguishable server-side).
    public func pairPreview(code: String) async throws -> PairPreview {
        let obj = try await request(path: "/pair/preview", method: "POST", body: ["pair_code": code])
        guard let ip = obj["requester_ip"] as? String,
              let expiresIn = (obj["expires_in"] as? NSNumber)?.intValue
        else { throw JournalAPIError.transport("malformed pair preview response") }
        return PairPreview(requesterIP: ip, expiresIn: expiresIn)
    }

    /// Approves a pairing code, binding the (future) agent to this user
    /// under `agentName`, optionally carrying its roster tag character so
    /// the box is born with the right letter (colleagues' dev-a/dev-b →
    /// a/b from day one). Exactly-once: `.conflict` = already approved.
    /// Approval does NOT create the device — it appears in the roster only
    /// once the box claims its token.
    public func pairApprove(code: String, agentName: String, tagChar: String? = nil) async throws {
        var body: [String: Any] = ["pair_code": code, "agent_name": agentName]
        if let tagChar { body["tag_char"] = tagChar }
        body = try await approved(body, ApprovalRequest(
            kind: .account, subject: ApprovalSubjects.pairBridge(code: code, name: agentName),
            headline: "Add the agent box \(agentName)"))
        _ = try await request(path: "/pair/approve", method: "POST", body: body)
    }

    // MARK: Agent chat consent

    /// Asks parked waiting on this user, across every room. The durable
    /// counterpart to the live consent card — an ask minted while no client
    /// was connected is only ever visible here.
    public func agentChatPending() async throws -> [AgentChatPendingDTO] {
        let obj = try await request(path: "/agent-chat/pending")
        return (obj["pending"] as? [[String: Any]] ?? []).compactMap { p in
            guard let roomID = p["convo_id"] as? String,
                  let target = (p["agent_device_id"] as? NSNumber)?.int64Value,
                  let initiator = (p["initiator_device_id"] as? NSNumber)?.int64Value
            else { return nil }
            return AgentChatPendingDTO(
                roomID: roomID,
                targetDeviceID: target,
                initiatorDeviceID: initiator,
                initiatorName: p["initiator_name"] as? String,
                targetName: p["agent_name"] as? String,
                topic: Self.nonEmpty(p["topic"]),
                justification: Self.nonEmpty(p["justification"]),
                roomTitle: p["title"] as? String ?? "",
                createdAt: (p["created_at"] as? NSNumber)?.int64Value ?? 0
            )
        }
    }

    /// Answers one parked ask. The ONLY path that resolves a consent card —
    /// a `prompt_reply` into the room never touches the parked row.
    ///
    /// One answer, one request: there is no standing consent to grant, so
    /// approving here says nothing about the next ask from the same pair.
    ///
    /// Returns the server's `delivered` flag: whether the approved invite
    /// reached the target's socket right now, or is still owed to it. Throws
    /// `.conflict` if the row is no longer awaiting an answer (already
    /// answered here or elsewhere, or expired) and `.notFound` if the room
    /// isn't this user's.
    @discardableResult
    public func answerAgentChat(
        roomID: String, targetDeviceID: Int64, decision: AgentChatDecision
    ) async throws -> Bool {
        try await answerAgentChat(roomID: roomID, targetDeviceID: targetDeviceID, decision: decision, approval: nil)
    }

    /// `answerAgentChat` with the user's signed approval, for an invite
    /// aimed at a protected box. A decline never carries one.
    @discardableResult
    public func answerAgentChat(
        roomID: String, targetDeviceID: Int64, decision: AgentChatDecision, approval: SignedApproval?
    ) async throws -> Bool {
        var body: [String: Any] = [
            "room_id": roomID, "target_device_id": targetDeviceID,
            "decision": decision.rawValue,
        ]
        if decision == .approve, let approval { body["approval"] = approval.json }
        let obj = try await request(path: "/agent-chat/answer", method: "POST", body: body)
        return obj["delivered"] as? Bool ?? false
    }

    /// Answers one parked agent-spawn ask. The ONLY path that resolves a
    /// spawn consent card — and it takes just the request id, because the
    /// server keys the parked row on nothing else.
    ///
    /// The body is EXACTLY `{request_id, decision}`. There is no standing
    /// consent to grant and never has been: the server rejects an
    /// `always_allow` key with a 400 rather than ignoring it, so sending one
    /// would break the card's primary action outright.
    ///
    /// Throws `.conflict` (409) if the row is no longer awaiting an answer
    /// (already answered here or elsewhere, or 24h expired) and `.notFound`
    /// (404) if the request isn't this user's. The resolution itself arrives
    /// separately, as a `spawn_outcome` event in the journal.
    public func answerAgentSpawn(requestID: String, decision: AgentSpawnDecision) async throws {
        try await answerAgentSpawn(requestID: requestID, decision: decision, approval: nil)
    }

    /// `answerAgentSpawn` with the user's signed approval, for a spawn
    /// onto a protected box. A decline never carries one.
    public func answerAgentSpawn(requestID: String, decision: AgentSpawnDecision,
                                 approval: SignedApproval?) async throws {
        var body: [String: Any] = ["request_id": requestID, "decision": decision.rawValue]
        if decision == .approve, let approval { body["approval"] = approval.json }
        _ = try await request(path: "/agent-spawn/answer", method: "POST", body: body)
    }

    /// Answers a person-to-person grant from this client device — the
    /// hand-over cards: the owner approving (optionally leaving files
    /// behind) or declining, the recipient accepting (`approve`) or
    /// declining. Agents are refused (403); only a client answers.
    ///
    /// The body is `{decision}`, plus `exclude_media` only when there is
    /// something to leave behind: the journal accepts it from the owner
    /// alone, so the recipient's answer never carries the key. The owner's
    /// approve also says what they keep on the copy (`keep_level`, `read`
    /// or `contribute`); `nil` leaves the key out, keeping the ask's.
    ///
    /// Throws `.conflict` (409) when the grant stopped waiting for this
    /// answer, or the subject can no longer be handed over, and
    /// `.notFound` (404) when it is not this user's to answer.
    public func answerGrant(grantID: String, approve: Bool, excludeMedia: [String] = [],
                            keepLevel: String? = nil) async throws {
        _ = try await request(
            path: "/grants/\(Self.pathSegment(grantID))/answer", method: "POST",
            body: Self.grantAnswerBody(approve: approve, excludeMedia: excludeMedia, keepLevel: keepLevel))
    }

    /// The exact `POST /grants/:id/answer` body (tested on its own).
    public static func grantAnswerBody(approve: Bool, excludeMedia: [String],
                                       keepLevel: String? = nil) -> [String: Any] {
        var body: [String: Any] = ["decision": approve ? "approve" : "decline"]
        if approve, !excludeMedia.isEmpty { body["exclude_media"] = excludeMedia }
        if approve, let keepLevel { body["keep_level"] = keepLevel }
        return body
    }

    /// The journal defaults an absent topic/justification to `""` rather than
    /// omitting the key, so "absent" and "empty" arrive identically.
    private static func nonEmpty(_ raw: Any?) -> String? {
        guard let s = raw as? String else { return nil }
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    // MARK: Device link (QR sign-in)

    /// Starts (or replaces) this device's link session. `.notFound` means
    /// the server predates /link/* — callers surface "doesn't support
    /// device linking yet".
    public func linkStart() async throws -> LinkStart {
        let obj = try await request(path: "/link/start", method: "POST", body: [:])
        guard let code = obj["link_code"] as? String,
              let expiresIn = (obj["expires_in"] as? NSNumber)?.intValue
        else { throw JournalAPIError.transport("malformed link start response") }
        return LinkStart(code: code, expiresIn: expiresIn)
    }

    /// This device's active session state. `.notFound` = no active session
    /// (expired or resolved) — the show side regenerates on it.
    public func linkStatus() async throws -> LinkStatus {
        let obj = try await request(path: "/link/status", method: "POST", body: [:])
        let expiresIn = (obj["expires_in"] as? NSNumber)?.intValue ?? 0
        switch obj["status"] as? String {
        case "waiting":
            return .waiting(expiresIn: expiresIn)
        case "claimed":
            guard let name = obj["device_name"] as? String,
                  let ip = obj["requester_ip"] as? String
            else { throw JournalAPIError.transport("malformed link status response") }
            return .claimed(deviceName: name, requesterIP: ip, expiresIn: expiresIn)
        default:
            throw JournalAPIError.transport("malformed link status response")
        }
    }

    /// Approves this device's claimed session. `.conflict` = nothing
    /// claimed yet or already resolved; `.notFound` = expired/gone.
    public func linkApprove(code: String) async throws {
        let body = try await approved(["link_code": code], ApprovalRequest(
            kind: .account, subject: ApprovalSubjects.linkDevice(code: code),
            headline: "Sign in a new device"))
        _ = try await request(path: "/link/approve", method: "POST", body: body)
    }

    public func linkDeny(code: String) async throws {
        _ = try await request(path: "/link/deny", method: "POST", body: ["link_code": code])
    }

    /// Claimant side: claims a scanned/typed code. Unauthenticated — this
    /// API instance belongs to the *target* server and has no token yet.
    /// `.conflict` = code already used; `.notFound` = unknown/expired.
    public func linkClaim(code: String, deviceName: String) async throws -> LinkClaim {
        let obj = try await request(path: "/link/claim", method: "POST",
                                    body: ["link_code": code, "device_name": deviceName,
                                           "platform": Self.platform],
                                    authenticated: false)
        guard let token = obj["claim_token"] as? String,
              let expiresIn = (obj["expires_in"] as? NSNumber)?.intValue
        else { throw JournalAPIError.transport("malformed link claim response") }
        return LinkClaim(claimToken: token, expiresIn: expiresIn)
    }

    /// Claimant poll loop body. `.notFound` after a successful claim means
    /// the session expired (or was replaced) — surface "Sign-in expired".
    public func linkPoll(claimToken: String) async throws -> LinkPollResult {
        let obj = try await request(path: "/link/poll", method: "POST",
                                    body: ["claim_token": claimToken], authenticated: false)
        switch obj["status"] as? String {
        case "pending": return .pending
        case "denied": return .denied
        case "approved":
            guard let token = obj["token"] as? String,
                  let deviceID = (obj["device_id"] as? NSNumber)?.int64Value,
                  let userID = (obj["user_id"] as? NSNumber)?.int64Value,
                  let username = obj["username"] as? String
            else { throw JournalAPIError.transport("malformed link poll response") }
            return .approved(LinkApproval(token: token, deviceID: deviceID, userID: userID, username: username))
        default:
            throw JournalAPIError.transport("malformed link poll response")
        }
    }

    public enum PushEnvironment: String, Sendable {
        case sandbox
        case prod
    }

    /// Registers this device for APNs pushes. Server: POST /push/register
    /// (client devices only). Xcode debug builds register sandbox tokens;
    /// TestFlight/App Store builds are prod.
    ///
    /// `pushKey` is this device's public key for sealed notification
    /// content (unpadded base64url of 32 raw X25519 bytes). With one, the
    /// journal seals what each notification says to it; without, pushes
    /// carry no content the device can open. A journal that predates the
    /// field ignores it.
    public func registerPush(tokenHex: String, environment: PushEnvironment, pushKey: String? = nil) async throws {
        var body: [String: Any] = ["apns_token": tokenHex, "environment": environment.rawValue]
        if let pushKey { body["push_key"] = pushKey }
        _ = try await request(path: "/push/register", method: "POST", body: body)
    }

    /// Clears this device's push registration (apns_token: null per protocol).
    public func unregisterPush() async throws {
        _ = try await request(path: "/push/register", method: "POST",
                              body: ["apns_token": NSNull()])
    }

    // MARK: Internals

    /// Escapes one path segment: everything but unreserved characters is
    /// percent-encoded, including "/" (which .urlPathAllowed would let through)
    /// and "#" (item ids like "#12" would otherwise be parsed as a URL
    /// fragment). Internal (not private) so `JournalAPI+Items.swift` can
    /// build `/items/<id>` paths too.
    static func pathSegment(_ raw: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return raw.addingPercentEncoding(withAllowedCharacters: allowed) ?? raw
    }

    /// Not `private`: `JournalAPI+Items.swift` (a separate file, same
    /// module) calls this too.
    func request(
        path: String, method: String = "GET", body: [String: Any]? = nil,
        query: [URLQueryItem] = [], authenticated: Bool = true,
        accept: Set<Int> = [200], headers: [String: String] = [:]
    ) async throws -> [String: Any] {
        let (data, response) = try await rawRequest(path: path, method: method, body: body,
                                                    query: query, authenticated: authenticated, headers: headers)
        guard accept.contains(response.statusCode) else { throw Self.error(status: response.statusCode, data: data) }
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw JournalAPIError.transport("non-JSON response for \(path)")
        }
        return obj
    }

    /// The item kinds beyond the original three that this app can draw.
    /// The journal only returns `kind: "notice"` to a client that names it
    /// here (older apps get `"task"` instead), so it rides EVERY request —
    /// `/items`, and the missions, projects and snapshot fetches that carry
    /// items too — rather than a hand-picked list of routes that could
    /// miss the next one to start returning items.
    static let itemKindsHeader = (name: "X-Matron-Item-Kinds", value: "notice")

    /// This app draws inline attachment refs (`![caption](attachment:ref)`,
    /// `splitInlineAttachments`) in item and comment bodies. Without it the
    /// journal rewrites each ref to its caption text so older apps never
    /// show a stray `!`; with it, bodies arrive raw. Rides every request,
    /// beside `itemKindsHeader`, for the same reason.
    static let itemInlineHeader = (name: "X-Matron-Item-Inline", value: "attachments")

    /// Not `private`: `JournalAPI+TTS.swift` reads raw audio bytes and
    /// its own status codes through this.
    func rawRequest(
        path: String, method: String, body: [String: Any]?,
        query: [URLQueryItem] = [], authenticated: Bool = true,
        rawBody: Data? = nil, rawContentType: String? = nil, headers: [String: String] = [:]
    ) async throws -> (Data, HTTPURLResponse) {
        var components = URLComponents(url: serverURL, resolvingAgainstBaseURL: false)!
        components.percentEncodedPath = Self.basePath(of: components) + path
        if !query.isEmpty { components.queryItems = query }
        var request = URLRequest(url: components.url!)
        request.httpMethod = method
        let sentToken = authenticated ? token : nil
        if authenticated, let token {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        request.setValue(Self.itemKindsHeader.value, forHTTPHeaderField: Self.itemKindsHeader.name)
        request.setValue(Self.itemInlineHeader.value, forHTTPHeaderField: Self.itemInlineHeader.name)
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        // A raw body (media upload) sends `data` verbatim under its own
        // content type; the JSON `body` path is mutually exclusive with it.
        if let rawBody {
            request.setValue(rawContentType ?? "application/octet-stream", forHTTPHeaderField: "Content-Type")
            request.httpBody = rawBody
        } else if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        do {
            let (data, response) = try await textFirst.run(TextFirstGate.kind(method: method, path: path)) {
                try await logged(request, path: path)
            }
            guard let http = response as? HTTPURLResponse else {
                throw JournalAPIError.transport("non-HTTP response")
            }
            try report(status: http.statusCode, data: data, sentWith: sentToken)
            // A write that went through changed the list. So did a removal
            // that answers 404: what it named is already gone.
            let removedAlready = http.statusCode == 404 && Self.isRemoval(method: method, path: path)
            if method != "GET", (200..<300).contains(http.statusCode) || removedAlready {
                forgetLastGood(changedBy: path)
            }
            return (data, http)
        } catch let error as JournalAPIError {
            throw error
        } catch let error as URLError where error.code == .cancelled {
            // Said the same in every language, so callers can tell it apart.
            throw JournalAPIError.transport(JournalAPIError.cancelledDetail)
        } catch is CancellationError {
            // Cancelled while it waited its turn (`textFirst`).
            throw JournalAPIError.transport(JournalAPIError.cancelledDetail)
        } catch {
            throw JournalAPIError.transport(error.localizedDescription)
        }
    }

    private func logged(_ request: URLRequest, path: String) async throws -> (Data, URLResponse) {
        let sent = requestLog.begin(method: request.httpMethod ?? "GET", path: path)
        do {
            let (data, response) = try await urlSession.data(for: request, delegate: sent)
            requestLog.end(sent, status: (response as? HTTPURLResponse)?.statusCode ?? 0, unpacked: data.count)
            return (data, response)
        } catch {
            requestLog.end(sent, failure: error)
            throw error
        }
    }

    /// The status `authResponses` hears for an answered token-bearing
    /// request. A 401 `bad_password` is the journal refusing a password the
    /// user typed (changing their password) after it accepted the token, so
    /// it is reported as the 403 it means for the credentials: a valid
    /// device refused, never a step towards signing this device out.
    static func credentialStatus(_ status: Int, data: Data) -> Int {
        guard status == 401,
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              obj["error"] as? String == "bad_password"
        else { return status }
        return 403
    }

    /// Not `private`: the extensions that read some statuses themselves
    /// (projects, passwords, account unlock) map the rest through this.
    static func error(status: Int, data: Data) -> JournalAPIError {
        let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let code = obj?["error"] as? String
        switch (status, code) {
        case (423, _), (_, "account_locked"): return .accountLocked
        case (403, "approval_required"): return .approvalRequired
        case (400, "approval_invalid"): return .approvalInvalid(reason: obj?["reason"] as? String ?? "")
        case (403, "bad_credentials"): return .badCredentials
        case (429, "locked_out"):
            return .lockedOut(retryAfterSeconds: (obj?["retry_after"] as? NSNumber)?.intValue ?? 60)
        case (429, _): return .rateLimited
        case (401, _): return .unauthenticated
        case (403, _): return .forbidden
        case (404, _): return .notFound
        case (409, _): return .conflict(message: obj?["message"] as? String)
        default: return .http(status: status, message: obj?["message"] as? String ?? code ?? "")
        }
    }
}
