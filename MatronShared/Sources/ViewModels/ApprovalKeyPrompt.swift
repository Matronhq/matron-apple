import Foundation
import Observation

/// The card at the top of For you that invites the user to set up an
/// approval key, while this device could hold one but doesn't.
///
/// Without a key, a box that protects shared secrets with Face ID or Touch
/// ID has to fall back to a plain browser link, and dangerous actions are
/// approved with an ordinary tap. Nothing else tells the user, so the card
/// does, until they set a key up or tap Not Now (which hides it on this
/// device for `snoozeInterval`).
@Observable @MainActor
public final class ApprovalKeyPromptModel {
    /// What the card says.
    public struct Card: Equatable, Sendable {
        public let title: String
        public let message: String
        /// The account has no key at all: Set Up goes straight to the
        /// password-and-code form.
        public let isFirstKey: Bool
    }

    public static let snoozeInterval: TimeInterval = 14 * 24 * 60 * 60

    public let center: ApprovalCenter
    private let snooze: ApprovalKeyPromptSnooze
    private let deviceNoun: String
    private let now: () -> Date
    /// Bumped by `notNow()`, so the card hides at once.
    private var snoozedAt: Date?

    /// - Parameter deviceNoun: "iPhone", "iPad" or "Mac".
    public init(center: ApprovalCenter, snooze: ApprovalKeyPromptSnooze, deviceNoun: String,
                now: @escaping () -> Date = { Date() }) {
        self.center = center
        self.snooze = snooze
        self.deviceNoun = deviceNoun
        self.now = now
        self.snoozedAt = snooze.snoozedAt
    }

    /// The card to show, or nil.
    public var card: Card? {
        if let snoozedAt, now().timeIntervalSince(snoozedAt) < Self.snoozeInterval { return nil }
        guard let method = center.method else { return nil }
        return Self.card(status: center.status, accountHasKey: center.accountHasKey,
                         method: method, deviceNoun: deviceNoun)
    }

    /// Reads the stored Not Now again: another window's card may have
    /// been snoozed (`ApprovalKeyPromptSnooze.didChange`).
    public func reloadSnooze() {
        snoozedAt = snooze.snoozedAt
    }

    /// Not Now: hide the card on this device for two weeks.
    public func notNow() {
        let date = now()
        snooze.snooze(at: date)
        snoozedAt = date
    }

    /// The words for a state, or nil when there is nothing to set up: the
    /// key is there, on its way, or this device can't hold one.
    public nonisolated static func card(status: ApprovalCenter.Status, accountHasKey: Bool,
                                        method: String, deviceNoun: String) -> Card? {
        switch status {
        case .noAccountKey:
            return firstKey(method: method, deviceNoun: deviceNoun)
        case .noDeviceKey, .revoked, .invalidated:
            // A removed or broken key on an account with no other key is
            // the first key again.
            guard accountHasKey else { return firstKey(method: method, deviceNoun: deviceNoun) }
            return Card(
                title: "Add this \(deviceNoun)'s approval key",
                message: "Your account has a key on another device. Add one here so this \(deviceNoun) can open secrets and approve risky actions with \(method).",
                isFirstKey: false)
        case .unknown, .disabled, .unavailable, .waitingForApproval, .needsAttach, .ready:
            return nil
        }
    }

    private nonisolated static func firstKey(method: String, deviceNoun: String) -> Card {
        Card(
            title: "Approve with \(method)",
            message: "Set up an approval key on this \(deviceNoun). Secrets your agents share will then open only after \(method), and risky approvals will need it too. A stolen password can't approve them.",
            isFirstKey: true)
    }
}

/// When the user last tapped Not Now on the card, per account, on this
/// device only.
public struct ApprovalKeyPromptSnooze: Sendable {
    private let key: String
    private let defaults: @Sendable () -> UserDefaults

    public init(user: String, host: String, defaults: @escaping @Sendable () -> UserDefaults = { .standard }) {
        self.key = "approval.setupPromptSnoozed." + host.lowercased() + "." + user
        self.defaults = defaults
    }

    public var snoozedAt: Date? { defaults().object(forKey: key) as? Date }
    public func snooze(at date: Date) {
        defaults().set(date, forKey: key)
        NotificationCenter.default.post(name: Self.didChange, object: nil)
    }

    /// Posted after any Not Now, so every card on screen can hide.
    public static let didChange = Notification.Name("ApprovalKeyPromptSnooze.didChange")
}
