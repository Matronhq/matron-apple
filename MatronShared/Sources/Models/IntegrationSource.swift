import Foundation

/// The switch for integration identities: send-only senders such as a CI
/// job, a script or a monitor, which post into their own feed and file
/// notices and questions under their own name.
///
/// Off by default. The journal side (its integrations routes and the
/// `source` tag on items, comments and events) is not deployed yet, so with
/// the switch off the apps ignore every `source` tag and every
/// `integration:` sender, hide Settings → Integrations, and look exactly as
/// before. Turn it on with the `MatronIntegrationIdentities` user default,
/// or, in a Debug build, with `MATRON_DEBUG_INTEGRATIONS_DEMO`, which also
/// fills Settings → Integrations with made-up integrations.
///
/// Read once per launch: every item and comment decode asks, and a list
/// decodes hundreds at a time.
public enum IntegrationIdentities {
    public static let defaultsKey = "MatronIntegrationIdentities"
    public static let demoEnvironmentKey = "MATRON_DEBUG_INTEGRATIONS_DEMO"

    /// Whether the apps show integration identities. Tests set it.
    nonisolated(unsafe) public static var isEnabled: Bool = launchValue

    /// Whether Settings → Integrations shows made-up integrations instead
    /// of asking the journal (Debug builds only).
    public static var isDemo: Bool {
        #if DEBUG
        ProcessInfo.processInfo.environment[demoEnvironmentKey] != nil
        #else
        false
        #endif
    }

    private static var launchValue: Bool {
        isDemo || UserDefaults.standard.bool(forKey: defaultsKey)
    }

    /// The prefix of an integration's sender string on feed messages:
    /// `integration:<display name>`.
    public static let senderPrefix = "integration:"

    /// Whether `sender` is an integration's, and the switch is on.
    public static func isIntegrationSender(_ sender: String) -> Bool {
        isEnabled && sender.hasPrefix(senderPrefix)
    }

    /// The display name in an `integration:` sender, cleaned; `nil` for
    /// any other sender or with the switch off.
    public static func displayName(fromSender sender: String) -> String? {
        guard isIntegrationSender(sender) else { return nil }
        let name = IntegrationSource.cleanDisplayName(String(sender.dropFirst(senderPrefix.count)))
        return name.isEmpty ? nil : name
    }

    /// The `system` value the journal gives an integration's feed
    /// conversation: `integration:<device id>`.
    public static func isFeed(system: String?) -> Bool {
        guard isEnabled, let system else { return false }
        return system.hasPrefix(senderPrefix)
    }

    /// The SF Symbol drawn wherever an integration stands in for a box or
    /// a person: a plug.
    public static let symbol = "powerplug"
}

/// Who wrote a piece of text, when an integration did: the journal's
/// `source: {type: "integration", slug, display_name}` tag on an item, a
/// comment or a search hit. Text without the tag, or with a tag of any
/// other type (an Inbound event carries a `source` with no type), was
/// written by the user or an agent.
public struct IntegrationSource: Codable, Hashable, Sendable {
    /// The integration's stable id within the user's account; `nil` once
    /// it has been removed (its old items keep the name).
    public let slug: String?
    /// The name shown with its text, cleaned to the same alphabet and
    /// length the bridge uses for its quote frames.
    public let displayName: String

    public init(slug: String?, displayName: String) {
        self.slug = slug
        self.displayName = Self.cleanDisplayName(displayName)
    }

    enum CodingKeys: String, CodingKey { case slug, displayName = "display_name" }

    /// The tag in `json`, when it is an integration's. Decoded and cached
    /// whatever the switch says, so turning it on later shows labels on
    /// items fetched while it was off; the models' getters apply the switch.
    public init?(json: Any?) {
        guard let obj = json as? [String: Any], obj["type"] as? String == "integration",
              let raw = obj["display_name"] as? String else { return nil }
        let name = Self.cleanDisplayName(raw)
        guard !name.isEmpty else { return nil }
        self.slug = (obj["slug"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        self.displayName = name
    }

    /// "from GitHub": what an item's origin line says.
    public var fromLabel: String { "from \(displayName)" }

    /// The longest name the journal accepts and the bridge frames.
    public static let maxNameLength = 80

    /// The name as the journal stores it and the bridge frames it: letters,
    /// marks, digits, space and `._-+&:'@#/` only, runs of whitespace
    /// collapsed to one space, trimmed, at most 80 characters.
    public static func cleanDisplayName(_ raw: String) -> String {
        var out = ""
        var pendingSpace = false
        for scalar in raw.unicodeScalars {
            if scalar.properties.isWhitespace {
                pendingSpace = !out.isEmpty
                continue
            }
            guard isAllowed(scalar) else { continue }
            if pendingSpace { out.unicodeScalars.append(" "); pendingSpace = false }
            out.unicodeScalars.append(scalar)
        }
        return String(out.prefix(maxNameLength)).trimmingCharacters(in: .whitespaces)
    }

    private static let allowedPunctuation = Set("._-+&:'@#/".unicodeScalars)

    private static func isAllowed(_ scalar: Unicode.Scalar) -> Bool {
        if allowedPunctuation.contains(scalar) { return true }
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
             .nonspacingMark, .spacingMark, .enclosingMark,
             .decimalNumber, .letterNumber, .otherNumber:
            return true
        default:
            return false
        }
    }
}
