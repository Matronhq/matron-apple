import Foundation
import UIKit
import UserNotifications
import MatronJournal

/// The one local notification that says sends are still waiting after the
/// app left the screen without a connection.
///
/// At most one per stretch in the background: it is posted once, left alone
/// while the queue stays as it is, and taken away when the queue empties or
/// the app comes back to the front (where every waiting send says so
/// itself). It never asks for notification permission: without it, nothing
/// is posted.
@MainActor
final class QueuedSendsNotice {
    static let shared = QueuedSendsNotice()

    static let identifier = "chat.matron.queued-sends"
    /// Whether the notice is up, kept across launches: a background wake in
    /// a fresh process must neither post a second one nor forget to take
    /// the first away.
    static let postedKey = "chat.matron.queuedSendsNoticePosted"

    /// What the notice needs from the system, replaceable in tests.
    struct Center {
        /// The user has already allowed notifications.
        var mayNotify: () async -> Bool
        var post: (_ body: String) async -> Void
        var remove: @MainActor () -> Void
        var isInBackground: @MainActor () -> Bool
    }

    private let center: Center
    private let defaults: UserDefaults

    init(center: Center = .system, defaults: UserDefaults = .standard) {
        self.center = center
        self.defaults = defaults
    }

    static func body(count: Int) -> String {
        let tail = "Open Matron when you're back online."
        switch count {
        case 1: return "1 message is waiting to send. \(tail)"
        case let n where n > 1: return "\(n) messages are waiting to send. \(tail)"
        default: return "Messages are waiting to send. \(tail)"
        }
    }

    private var isPosted: Bool { defaults.bool(forKey: Self.postedKey) }

    /// Tells the notice where the queue stands while the app is in the
    /// background. `stuck` is true when the queue cannot go out now: there
    /// is no connection, or the time allowed to send ran out.
    func update(_ queue: QueuedSends.Snapshot, stuck: Bool) async {
        guard queue.pending else {
            clear()
            return
        }
        guard stuck, !isPosted, center.isInBackground() else { return }
        guard await center.mayNotify() else { return }
        // Again after the wait: the app may have come to the front, or
        // another caller may have posted meanwhile.
        guard !isPosted, center.isInBackground() else { return }
        defaults.set(true, forKey: Self.postedKey)
        await center.post(Self.body(count: queue.count))
    }

    /// The queue emptied, the app is in front, or the account signed out.
    func clear() {
        guard isPosted else { return }
        defaults.removeObject(forKey: Self.postedKey)
        center.remove()
    }
}

extension QueuedSendsNotice.Center {
    static let system = QueuedSendsNotice.Center(
        mayNotify: {
            let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
            return status == .authorized || status == .provisional || status == .ephemeral
        },
        post: { body in
            let content = UNMutableNotificationContent()
            content.body = body
            try? await UNUserNotificationCenter.current().add(
                UNNotificationRequest(identifier: QueuedSendsNotice.identifier, content: content, trigger: nil))
        },
        remove: {
            let center = UNUserNotificationCenter.current()
            center.removeDeliveredNotifications(withIdentifiers: [QueuedSendsNotice.identifier])
            center.removePendingNotificationRequests(withIdentifiers: [QueuedSendsNotice.identifier])
        },
        isInBackground: { UIApplication.shared.applicationState == .background }
    )
}
