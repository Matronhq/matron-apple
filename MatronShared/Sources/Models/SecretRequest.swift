import Foundation

/// A secret request an agent filed through `request_secret`, answerable
/// in the app with a native secure field instead of the browser form.
///
/// The bridge files such a request as a private question labelled
/// `secret`, with the form's link in the item's `links` under the title
/// "Enter secret". The bridge reserves that label: an agent cannot file
/// or relabel an item of its own as `secret`. So an item only counts as a
/// secret request when it carries all of these. The app then posts the
/// typed value straight to that link, the same box that serves the
/// browser form, and never through the journal.
public struct SecretRequestLink: Equatable, Hashable, Sendable {
    /// The form's link: what the app reads the request from and posts
    /// the value back to.
    public let url: URL

    public static let label = "secret"
    public static let linkTitle = "Enter secret"

    public init(url: URL) { self.url = url }

    /// `nil` unless `item` is an open secret request with a usable link.
    ///
    /// An item another person shares (`contributor`, or no origin
    /// conversation) never counts: a secret request is always private to
    /// its owner. Only an https link counts, so the value is never sent in
    /// the clear.
    public init?(item: TrackerItem) {
        guard item.state == .open,
              item.kind == .question,
              item.createdBy == .agent,
              item.contributor == nil,
              !item.originConvoID.isEmpty,
              item.labels.contains(Self.label),
              let link = item.links.first(where: { $0.title == Self.linkTitle }),
              let url = URL(string: link.url),
              url.scheme?.lowercased() == "https",
              let host = url.host, !host.isEmpty
        else { return nil }
        self.url = url
    }

    /// The box the value goes to, shown in the sheet so the user can see
    /// where it is sent.
    public var host: String { url.host ?? url.absoluteString }
}

/// What the box says about a secret request before the user types
/// anything: the viewer's JSON answer to the link.
public struct SecretRequestDetails: Equatable, Sendable {
    public let label: String
    public let multiline: Bool
    /// The agent's explanation, which the bridge has not checked.
    public let context: String?
    public let expiresAt: Date?
    /// Posted back with the value. The browser form carries the same
    /// token in its page; it grants exactly what the link does.
    public let token: String

    public init(label: String, multiline: Bool, context: String?, expiresAt: Date?, token: String) {
        self.label = label; self.multiline = multiline; self.context = context
        self.expiresAt = expiresAt; self.token = token
    }
}

/// Why a secret could not be read or sent. Never carries the value.
public enum SecretRequestError: Error, Equatable, Sendable {
    /// Someone already answered it, here, on another device or in a browser.
    case answered
    /// The link expired, or the box no longer accepts it.
    case expired
    /// The value is bigger than the box accepts.
    case tooLarge
    /// The box could not be reached.
    case unreachable
    /// The box refused it, with its reason.
    case failed(String)

    public var message: String {
        switch self {
        case .answered: return "This secret has already been sent, on this or another device."
        case .expired: return "This request has expired. Ask the agent to request it again."
        case .tooLarge: return "That value is too big to send. Give the agent a file path instead."
        case .unreachable: return "Couldn't reach the box that asked. Check your connection and try again."
        case .failed(let reason): return reason.isEmpty ? "The box couldn't save the secret." : reason
        }
    }

    /// Whether trying again could work.
    public var isFinal: Bool {
        switch self {
        case .answered, .expired: return true
        case .tooLarge, .unreachable, .failed: return false
        }
    }
}

/// Where the secret entry sheet is.
public enum SecretEntryPhase: Equatable, Sendable {
    /// Unlocking with Face ID, then reading the request from the box.
    case loading
    /// Waiting for the value.
    case ready(SecretRequestDetails)
    case sending(SecretRequestDetails)
    case sent(label: String)
    /// `details` is `nil` when the request could not be read at all.
    case failed(SecretRequestError, details: SecretRequestDetails?)
    /// The user cancelled Face ID.
    case locked
}
