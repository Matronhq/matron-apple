import Foundation

/// How much of a conversation the apps show (`/settings` `display_mode`).
/// Synced per user, so it follows them to every device. It changes only
/// what is shown, never what an agent may do.
public enum DisplayMode: String, CaseIterable, Sendable {
    /// The user's messages, the replies to them and the cards that need
    /// them. The default.
    case quiet
    /// Adds background events and system lines.
    case standard
    /// Everything, including tool activity.
    case developer

    /// Reads the wire value. `nil` when the journal leaves the key out (one
    /// predating the setting); any other value it does not know reads as
    /// quiet.
    public static func decode(_ value: Any?) -> DisplayMode? {
        guard let value, !(value is NSNull) else { return nil }
        return (value as? String).flatMap(DisplayMode.init(rawValue:)) ?? .quiet
    }

    /// Whether the Coordinator chat opens in its quiet view: only in
    /// Quiet. Standard and Developer open it on everything.
    public var coordinatorStartsQuiet: Bool { self == .quiet }

    /// The choice's name in Settings.
    public var title: String {
        switch self {
        case .quiet: return "Quiet"
        case .standard: return "Standard"
        case .developer: return "Developer"
        }
    }

    /// One line under the choice's name in Settings.
    public var summary: String {
        switch self {
        case .quiet: return "Your messages, your agent's replies, and cards that need you."
        case .standard: return "Adds background events and system lines."
        case .developer: return "Everything, including tool activity."
        }
    }
}

/// The user's own journal settings (`GET` / `PATCH /settings`), synced per
/// user and sent live as the `settings` control frame.
public struct UserSettings: Equatable, Sendable {
    /// Whether agents file things the user should read as notices (items
    /// with a Seen button in For you) instead of leaving them in chat.
    public var notices: Bool
    /// After how many idle days the journal archives a conversation
    /// (protocol "Archived conversations"); 0 = never. `nil` from a journal
    /// without archiving, where Settings shows no choice.
    public var autoArchiveDays: Int?
    /// How much the apps show (`display_mode`). `nil` from a journal
    /// predating the setting, where Settings shows no choice and the apps
    /// behave as in Quiet (`effectiveDisplayMode`).
    public var displayMode: DisplayMode?
    /// Whether the journal approves, without asking, the spawns and chat
    /// invites the Coordinator makes on the user's own word
    /// (`auto_approve_coordinator_spawns`). `nil` from a journal predating
    /// the setting, where Settings shows no switch.
    public var autoApproveCoordinatorAsks: Bool?

    public init(notices: Bool = true, autoArchiveDays: Int? = nil, displayMode: DisplayMode? = nil,
                autoApproveCoordinatorAsks: Bool? = nil) {
        self.notices = notices
        self.autoArchiveDays = autoArchiveDays
        self.displayMode = displayMode
        self.autoApproveCoordinatorAsks = autoApproveCoordinatorAsks
    }

    /// The display mode to act on: Quiet when the journal sent none.
    public var effectiveDisplayMode: DisplayMode { displayMode ?? .quiet }

    /// The journal's defaults, for anything its answer leaves out.
    public static let defaults = UserSettings()

    /// The auto-archive choices Settings offers, in days (0 = off).
    public static let autoArchiveChoices = [0, 14, 30, 90]

    /// "Off", "After 30 days"…, for any stored value, including one this
    /// build does not offer.
    public static func autoArchiveLabel(_ days: Int) -> String {
        days == 0 ? "Off" : "After \(days) day\(days == 1 ? "" : "s")"
    }

    /// Decodes a `GET`/`PATCH /settings` answer or the `settings` object of
    /// the control frame. A missing or malformed key reads as the default;
    /// a value that is not an object at all is `nil`.
    public static func decode(_ obj: Any?) -> UserSettings? {
        guard let obj = obj as? [String: Any] else { return nil }
        let days = (obj["auto_archive_days"] as? NSNumber).flatMap { number -> Int? in
            guard CFGetTypeID(number) != CFBooleanGetTypeID(), number.doubleValue >= 0,
                  number.doubleValue == number.doubleValue.rounded() else { return nil }
            return number.intValue
        }
        return UserSettings(notices: obj["notices"] as? Bool ?? defaults.notices, autoArchiveDays: days,
                            displayMode: DisplayMode.decode(obj["display_mode"]),
                            autoApproveCoordinatorAsks: obj["auto_approve_coordinator_spawns"] as? Bool)
    }
}

/// `GET` / `PATCH /settings`. A protocol so `UserSettingsStore` tests fake it.
public protocol UserSettingsProviding: Sendable {
    func userSettings() async throws -> UserSettings
    /// Returns the settings as the journal stored them.
    func updateUserSettings(notices: Bool) async throws -> UserSettings
    /// `PATCH /settings {auto_archive_days}`. Returns the settings as the
    /// journal stored them.
    func updateUserSettings(autoArchiveDays: Int) async throws -> UserSettings
    /// `PATCH /settings {display_mode}`. Returns the settings as the
    /// journal stored them.
    func updateUserSettings(displayMode: DisplayMode) async throws -> UserSettings
    /// `PATCH /settings {auto_approve_coordinator_spawns}`. Returns the
    /// settings as the journal stored them.
    func updateUserSettings(autoApproveCoordinatorAsks: Bool) async throws -> UserSettings
}

public extension UserSettingsProviding {
    /// Default for fakes predating the setting.
    func updateUserSettings(autoArchiveDays: Int) async throws -> UserSettings {
        throw JournalAPIError.notFound
    }

    /// Default for fakes predating the setting.
    func updateUserSettings(displayMode: DisplayMode) async throws -> UserSettings {
        throw JournalAPIError.notFound
    }

    /// Default for fakes predating the setting.
    func updateUserSettings(autoApproveCoordinatorAsks: Bool) async throws -> UserSettings {
        throw JournalAPIError.notFound
    }
}

extension JournalAPI: UserSettingsProviding {
    public func userSettings() async throws -> UserSettings {
        try Self.decodeUserSettings(try await request(path: "/settings"))
    }

    public func updateUserSettings(notices: Bool) async throws -> UserSettings {
        try Self.decodeUserSettings(try await request(path: "/settings", method: "PATCH",
                                                      body: Self.userSettingsBody(notices: notices)))
    }

    public func updateUserSettings(autoArchiveDays: Int) async throws -> UserSettings {
        try Self.decodeUserSettings(try await request(path: "/settings", method: "PATCH",
                                                      body: ["auto_archive_days": autoArchiveDays]))
    }

    public func updateUserSettings(displayMode: DisplayMode) async throws -> UserSettings {
        try Self.decodeUserSettings(try await request(path: "/settings", method: "PATCH",
                                                      body: ["display_mode": displayMode.rawValue]))
    }

    public func updateUserSettings(autoApproveCoordinatorAsks: Bool) async throws -> UserSettings {
        try Self.decodeUserSettings(try await request(path: "/settings", method: "PATCH",
                                                      body: ["auto_approve_coordinator_spawns": autoApproveCoordinatorAsks]))
    }

    static func userSettingsBody(notices: Bool) -> [String: Any] {
        ["notices": notices]
    }

    static func decodeUserSettings(_ obj: [String: Any]) throws -> UserSettings {
        guard let settings = UserSettings.decode(obj) else { throw JournalAPIError.transport("malformed /settings response") }
        return settings
    }
}
