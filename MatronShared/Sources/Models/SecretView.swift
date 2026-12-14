import Foundation

/// A secret an agent shared with `share_sensitive_data`, waiting on its
/// View card for the user's Face ID or Touch ID.
///
/// The bridge files such a share as a private step-up question labelled
/// `secret-view`, with a View button, the subject
/// `{op: "view_secret", box, secret}` and the viewer's link in the item's
/// `links` under the title "View secret". The bridge reserves that label:
/// an agent cannot file or relabel an item of its own as `secret-view`. So
/// an item only counts as a View card when it carries all of these.
///
/// The app signs an ordinary tap on View with the device's key, and sends
/// that signature with the link's token to the viewer, which passes it to
/// the box. The box checks it and sends the value back to this device
/// only. The tap itself never goes to the journal.
public struct SecretViewLink: Equatable, Hashable, Sendable {
    /// The viewer's link: what the app reads the share's details from.
    public let url: URL
    /// The card, whose tap on View is signed.
    public let itemID: String

    public static let label = "secret-view"
    public static let linkTitle = "View secret"
    public static let action = "View"
    public static let op = "view_secret"

    public init(url: URL, itemID: String) { self.url = url; self.itemID = itemID }

    /// `nil` unless `item` is an open View card with a usable link.
    ///
    /// An item another person shares (`contributor`, or no origin
    /// conversation) never counts: a View card is always private to its
    /// owner. Only an https link counts, so the signature and the value
    /// never travel in the clear.
    public init?(item: TrackerItem) {
        guard item.state == .open,
              item.kind == .question,
              item.createdBy == .agent,
              item.contributor == nil,
              !item.originConvoID.isEmpty,
              item.labels.contains(Self.label),
              item.stepUp,
              item.subject?["op"] == Self.op,
              item.actions.contains(Self.action),
              let link = item.links.first(where: { $0.title == Self.linkTitle }),
              let url = URL(string: link.url),
              url.scheme?.lowercased() == "https",
              let host = url.host, !host.isEmpty
        else { return nil }
        self.url = url
        self.itemID = item.id
    }

    /// Whether `item` is a View card, open or not: its View button must
    /// never be sent to the journal as an ordinary tap.
    public static func isViewCard(_ item: TrackerItem) -> Bool {
        item.labels.contains(label) && item.subject?["op"] == op
    }

    /// The viewer the value comes from, shown in the sheet.
    public var host: String { url.host ?? url.absoluteString }

    /// Where the signed request goes: `/sensitive/reveal` beside the link's
    /// own `/sensitive` (or `/sensitive-download`), on the same viewer.
    public var revealURL: URL? {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        var path = components.path
        if let slash = path.lastIndex(of: "/") { path = String(path[..<slash]) }
        components.path = path + "/sensitive/reveal"
        components.query = nil
        components.fragment = nil
        return components.url
    }
}

/// What the viewer says about a share before anything is signed: its JSON
/// answer to the link. Nothing here is secret: whoever holds the link can
/// read it.
public struct SecretViewDetails: Equatable, Sendable {
    public let label: String
    /// Sent back with the signed tap.
    public let token: String
    /// Whether the share waits for a signed tap. A card whose link says
    /// otherwise is refused rather than opened without one.
    public let approvalRequired: Bool
    /// One look, then the box forgets it.
    public let oneTime: Bool
    public let expiresAt: Date?

    public init(label: String, token: String, approvalRequired: Bool, oneTime: Bool, expiresAt: Date?) {
        self.label = label; self.token = token; self.approvalRequired = approvalRequired
        self.oneTime = oneTime; self.expiresAt = expiresAt
    }
}

/// The shared value, as the box sent it. Lives in the sheet's model while
/// the sheet is open and nowhere else.
public struct SecretViewValue: Equatable, Sendable {
    public let label: String
    public let content: String
    /// A suggested file name, when the agent shared a file.
    public let filename: String?

    public init(label: String, content: String, filename: String?) {
        self.label = label; self.content = content; self.filename = filename
    }
}

extension SecretViewValue: CustomStringConvertible, CustomDebugStringConvertible {
    /// Never the content, so a stray print or log line can't show it.
    public var description: String { "SecretViewValue(\(label), \(content.count) characters)" }
    public var debugDescription: String { description }
}

/// Why a shared secret could not be shown. Never carries the value.
public enum SecretViewError: Error, Equatable, Sendable {
    /// The box did not accept the signed tap.
    case approvalRefused
    /// Someone already looked at it, here, on another device, or it was
    /// cleared.
    case viewed
    /// The link expired.
    case expired
    /// The viewer or the box could not be reached.
    case unreachable
    /// This device has no approval key, or the account has none.
    case noKey(String)
    /// The card's details no longer match what would be signed.
    case mismatch(String)
    /// Anything else, with the box's reason.
    case failed(String)

    public var message: String {
        switch self {
        case .approvalRefused:
            return "The box didn't accept this device's approval, so it sent nothing. Check this device's approval key in Settings ▸ Approval keys."
        case .viewed: return "This secret has already been viewed, on this or another device."
        case .expired: return "This secret has expired. Ask the agent to share it again."
        case .unreachable: return "Couldn't reach the box that shared it. Check your connection and try again."
        case .noKey(let reason), .mismatch(let reason): return reason
        case .failed(let reason): return reason.isEmpty ? "The box couldn't send the secret." : reason
        }
    }

    /// Whether trying again could work.
    public var isFinal: Bool {
        switch self {
        case .viewed, .expired: return true
        case .approvalRefused, .unreachable, .noKey, .mismatch, .failed: return false
        }
    }
}

/// Where the View secret sheet is.
public enum SecretViewPhase: Equatable, Sendable {
    /// Reading the share, then asking for Face ID or Touch ID, then
    /// fetching the value.
    case loading
    /// The value, on screen.
    case shown(SecretViewValue)
    case failed(SecretViewError)
    /// The user backed out of the approval; nothing was sent.
    case cancelled
    /// The value was wiped when the app left the screen. A one-time
    /// secret cannot be fetched again.
    case cleared(oneTime: Bool)
}
