import Foundation

/// What an integration's token may do. Deny by default: anything not
/// listed here is refused by the journal.
public enum IntegrationScope: String, CaseIterable, Identifiable, Hashable, Sendable {
    case messages
    case notices
    case questions
    case updateOwn = "update_own"

    public var id: String { rawValue }

    /// The scopes a new integration gets unless the user picks others.
    /// Questions are opt-in: they put a decision in front of the user.
    public static let defaults: [IntegrationScope] = [.messages, .notices, .updateOwn]

    public var title: String {
        switch self {
        case .messages: "Post messages"
        case .notices: "File notices"
        case .questions: "Ask questions"
        case .updateOwn: "Update its own items"
        }
    }

    public var detail: String {
        switch self {
        case .messages: "Into its own feed."
        case .notices: "Into For you, to read."
        case .questions: "Into For you, with buttons for you to answer."
        case .updateOwn: "Comment on, close and reopen items it filed."
        }
    }
}

/// Whether an integration's feed messages notify the user.
public enum IntegrationPushLevel: String, Hashable, Sendable {
    /// The usual push.
    case normal
    /// No push; the message still counts as unread.
    case quiet
}

/// An integration as Settings → Integrations shows it (`GET /integrations`).
public struct Integration: Identifiable, Hashable, Sendable {
    /// The integration's device id on the journal.
    public let id: Int64
    public let slug: String
    public let displayName: String
    public let scopes: [IntegrationScope]
    public let pushLevel: IntegrationPushLevel
    public let lastWriteAt: Date?
    public let writesToday: Int
    public let revokedAt: Date?
    /// When it was removed after its revoke: its slug is freed and its
    /// feed archived, and only its "Changes" history is left to read.
    public let removedAt: Date?
    /// When a panic lock suspended it. Its token is refused until the
    /// user re-confirms it, one integration at a time. A revoked one is
    /// never suspended.
    public let suspendedAt: Date?
    /// Its feed conversation, to open from Settings.
    public let feedConvoID: String?
    public let createdAt: Date?

    public init(id: Int64, slug: String, displayName: String, scopes: [IntegrationScope],
                pushLevel: IntegrationPushLevel = .normal, lastWriteAt: Date? = nil, writesToday: Int = 0,
                revokedAt: Date? = nil, removedAt: Date? = nil, suspendedAt: Date? = nil,
                feedConvoID: String? = nil, createdAt: Date? = nil) {
        self.id = id; self.slug = slug; self.displayName = displayName; self.scopes = scopes
        self.pushLevel = pushLevel; self.lastWriteAt = lastWriteAt; self.writesToday = writesToday
        self.revokedAt = revokedAt; self.removedAt = removedAt
        self.suspendedAt = revokedAt == nil ? suspendedAt : nil; self.feedConvoID = feedConvoID; self.createdAt = createdAt
    }

    public init?(json: [String: Any]) {
        guard let id = (json["id"] as? NSNumber)?.int64Value ?? (json["device_id"] as? NSNumber)?.int64Value,
              let name = json["display_name"] as? String else { return nil }
        let removedAt = Self.date(json["removed_at"])
            ?? ((json["removed"] as? Bool) == true ? Date(timeIntervalSince1970: 0) : nil)
        // A removed integration's slug is freed, so the journal may send none.
        guard let slug = json["slug"] as? String ?? (removedAt != nil ? "" : nil) else { return nil }
        // `revoked: true` with no time still counts as revoked.
        let revokedAt = Self.date(json["revoked_at"])
            ?? ((json["revoked"] as? Bool) == true || removedAt != nil ? Date(timeIntervalSince1970: 0) : nil)
        self.init(
            id: id, slug: slug, displayName: IntegrationSource.cleanDisplayName(name),
            scopes: (json["scopes"] as? [String] ?? []).compactMap(IntegrationScope.init(rawValue:)),
            pushLevel: (json["push_level"] as? String).flatMap(IntegrationPushLevel.init(rawValue:)) ?? .normal,
            lastWriteAt: Self.date(json["last_write_at"]),
            writesToday: (json["writes_today"] as? NSNumber)?.intValue ?? 0,
            revokedAt: revokedAt, removedAt: removedAt,
            // `suspended: true` with no time still counts as suspended.
            suspendedAt: Self.date(json["suspended_at"])
                ?? ((json["suspended"] as? Bool) == true ? Date(timeIntervalSince1970: 0) : nil),
            feedConvoID: json["feed_convo_id"] as? String,
            createdAt: Self.date(json["created_at"]))
    }

    public var isRevoked: Bool { revokedAt != nil }
    public var isRemoved: Bool { removedAt != nil }
    public var isSuspended: Bool { suspendedAt != nil }

    /// This integration as the journal lists it once removed: its slug
    /// freed, its feed archived.
    public func removed(at date: Date) -> Integration {
        Integration(id: id, slug: "", displayName: displayName, scopes: scopes, pushLevel: pushLevel,
                    lastWriteAt: lastWriteAt, writesToday: 0, revokedAt: revokedAt ?? date, removedAt: date,
                    feedConvoID: nil, createdAt: createdAt)
    }

    public var scopeSummary: String {
        let names: [IntegrationScope: String] = [.messages: "messages", .notices: "notices",
                                                 .questions: "questions", .updateOwn: "updates"]
        let list = IntegrationScope.allCases.filter(scopes.contains).compactMap { names[$0] }
        return list.isEmpty ? "No scopes" : list.joined(separator: ", ")
    }

    static func date(_ raw: Any?) -> Date? {
        (raw as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1000) }
    }
}

/// A slug the journal accepts: lowercase letters, digits and dashes,
/// starting with a letter or digit, at most 32 characters, and never
/// `journal` (reserved).
public enum IntegrationSlug {
    public static let maxLength = 32

    public static func isValid(_ slug: String) -> Bool {
        guard !slug.isEmpty, slug.count <= maxLength, slug != "journal", let first = slug.unicodeScalars.first,
              CharacterSet.lowercaseLetters.union(.decimalDigits).contains(first) else { return false }
        return slug.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "-" }
    }

    /// A slug made from a display name: "GitHub Actions" → "github-actions".
    public static func suggested(from name: String) -> String {
        var out = ""
        for scalar in name.lowercased().unicodeScalars {
            if ("a"..."z").contains(scalar) || ("0"..."9").contains(scalar) {
                out.unicodeScalars.append(scalar)
            } else if !out.isEmpty, out.last != "-" {
                out.append("-")
            }
        }
        while out.last == "-" { out.removeLast() }
        return String(out.prefix(maxLength))
    }
}

/// A token the journal shows once: on creation and on rotation.
public struct IntegrationToken: Identifiable, Hashable, Sendable {
    public var id: String { token }
    public let integration: Integration
    public let token: String
    public init(integration: Integration, token: String) {
        self.integration = integration; self.token = token
    }

    /// A curl command that posts a test message into the feed, for the
    /// user to copy into a script. The token is left as a shell variable,
    /// so the command can be pasted into a script or a CI file without
    /// the secret itself.
    public static func curlExample(serverURL: URL) -> String {
        let base = serverURL.absoluteString.hasSuffix("/")
            ? String(serverURL.absoluteString.dropLast()) : serverURL.absoluteString
        return """
        curl -X POST \(base)/integration/v1/messages \\
          -H "Authorization: Bearer $MATRON_TOKEN" \\
          -H "Content-Type: application/json" \\
          -d '{"text": "Hello from my script"}'
        """
    }
}

/// One call the integration's token made (`GET /integrations/:id/writes`).
public struct IntegrationWrite: Identifiable, Hashable, Sendable {
    public enum Result: String, Sendable {
        case ok, replay, rejected, limited, forbidden
    }
    public let id: String
    public let at: Date
    public let route: String
    public let httpStatus: Int
    public let result: Result
    /// How many calls this row stands for: refused calls are collapsed
    /// to one row a minute.
    public let count: Int
    public let itemNum: Int?
    public let itemKind: String?

    public init(id: String, at: Date, route: String, httpStatus: Int, result: Result, count: Int = 1,
                itemNum: Int? = nil, itemKind: String? = nil) {
        self.id = id; self.at = at; self.route = route; self.httpStatus = httpStatus
        self.result = result; self.count = count; self.itemNum = itemNum; self.itemKind = itemKind
    }

    public init?(json: [String: Any]) {
        guard let rawID = json["id"], let at = Integration.date(json["ts"]),
              let route = json["route"] as? String,
              let result = (json["result"] as? String).flatMap(Result.init(rawValue:)) else { return nil }
        self.init(id: "\(rawID)", at: at, route: route, httpStatus: (json["http_status"] as? NSNumber)?.intValue ?? 0,
                  result: result, count: (json["count"] as? NSNumber)?.intValue ?? 1,
                  itemNum: (json["item_num"] as? NSNumber)?.intValue, itemKind: json["item_kind"] as? String)
    }

    /// "Posted a message", "Filed question #12", "Refused (403)".
    public var summary: String {
        let what: String
        switch route {
        case let r where r.hasSuffix("/messages"): what = "Posted a message"
        case let r where r.hasSuffix("/comments"): what = "Commented" + (itemNum.map { " on #\($0)" } ?? "")
        case let r where r.hasSuffix("/close"): what = "Closed" + (itemNum.map { " #\($0)" } ?? " an item")
        case let r where r.hasSuffix("/reopen"): what = "Reopened" + (itemNum.map { " #\($0)" } ?? " an item")
        case let r where r.hasSuffix("/items"): what = "Filed " + (itemKind ?? "an item") + (itemNum.map { " #\($0)" } ?? "")
        default: what = route
        }
        let times = count > 1 ? " ×\(count)" : ""
        switch result {
        case .ok: return what
        case .replay: return "\(what) (repeat, not stored again)"
        case .rejected: return "Refused: \(what.lowercased()) (\(httpStatus))"
        case .limited: return "Over its rate limit\(times)"
        case .forbidden: return "Tried a route it may not use\(times)"
        }
    }

    public var isProblem: Bool { result != .ok && result != .replay }
}

/// One change made to the integration (`GET /integrations/:id/admin-log`).
public struct IntegrationChange: Identifiable, Hashable, Sendable {
    public let id: String
    public let at: Date
    public let action: String
    /// "This Mac", "alice's iPhone", "admin CLI".
    public let actor: String
    public let detail: String?

    public init(id: String, at: Date, action: String, actor: String, detail: String? = nil) {
        self.id = id; self.at = at; self.action = action; self.actor = actor; self.detail = detail
    }

    public init?(json: [String: Any]) {
        guard let rawID = json["id"], let at = Integration.date(json["ts"]),
              let action = json["action"] as? String else { return nil }
        let actor: String
        if json["actor"] as? String == "admin_cli" {
            actor = "admin CLI"
        } else {
            actor = (json["actor_device_name"] as? String) ?? "one of your devices"
        }
        self.init(id: "\(rawID)", at: at, action: action, actor: actor,
                  detail: json["summary"] as? String)
    }

    /// "Created", "Changed scopes", "Rotated the token".
    public var title: String {
        switch action {
        case "create": "Created"
        case "scopes": "Changed what it may do"
        case "push_level": "Changed notifications"
        case "caps": "Changed daily limits"
        case "rename": "Renamed"
        case "rotate": "Rotated the token"
        case "revoke": "Revoked"
        case "remove": "Removed"
        case "adopt": "Adopted"
        case "suspend": "Suspended"
        case "confirm": "Re-confirmed"
        default: action
        }
    }
}
