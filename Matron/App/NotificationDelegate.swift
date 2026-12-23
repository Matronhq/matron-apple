import Foundation
import Combine
import UserNotifications
import MatronPush
import MatronPushContent

/// What became of an answer tapped on a notification.
enum NotificationAnswerOutcome: Sendable {
    /// The journal took it.
    case sent
    /// It may or may not have arrived.
    case unconfirmed
    /// It wasn't sent: the question has to be answered in the app (or the
    /// item couldn't be read to check it).
    case openInApp
}

/// Routes APNs notification taps to the SwiftUI host so the user lands
/// on the correct chat after tapping a notification banner. Singleton
/// because `UNUserNotificationCenter.current().delegate` is a single
/// global slot — a per-view delegate would either trample or be
/// trampled. The post-verify branch's `.onReceive(tappedRoomID)`
/// observes the subject for live taps; the same branch's
/// `.task(id: session.userID)` calls `consumePendingRoomID()` to
/// drain any tap that fired before the SwiftUI tree mounted (cold
/// launch where iOS started the process specifically because the user
/// tapped a notification on the lock screen).
///
/// Foreground delivery (`willPresent`) returns
/// `[.banner, .sound, .list]` so notifications still appear when the
/// app is open — the user expects an in-app banner for messages from
/// a room other than the one they're looking at, same shape as
/// Element X iOS.
///
/// `@MainActor` so `pendingRoomID` mutations from `didReceive` (which
/// UNUserNotificationCenterDelegate guarantees runs on main) don't
/// race the post-verify task's `consumePendingRoomID()` read.
@MainActor
final class NotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    static let shared = NotificationDelegate()

    /// Fires for live taps that arrive AFTER the SwiftUI host has
    /// mounted its `.onReceive(tappedRoomID)` subscriber. Cold-start
    /// taps (where iOS launched the app because the user tapped a
    /// notification) land in `pendingRoomID` instead — `PassthroughSubject`
    /// doesn't replay missed values, so a value sent before subscription
    /// is silently dropped.
    let tappedRoomID = PassthroughSubject<String, Never>()

    /// Buffered room ID from a cold-start tap. Cleared by
    /// `consumePendingRoomID()` once the host has had a chance to drain
    /// it. Last-write-wins: if the user taps a second notification
    /// before the host drains, the most recent tap is the one that
    /// lands them in a chat (which is the right semantic — a stack of
    /// pending taps would just queue navigations the user didn't ask
    /// for).
    private var pendingRoomID: String?

    /// The tracker item a tapped notification was about, when it was about
    /// one: the tap opens the item rather than its conversation. Same
    /// live/cold-start pair as the room above.
    let tappedItemID = PassthroughSubject<String, Never>()
    private var pendingItemID: String?

    /// Sends a notification button's answer to the journal. Installed by
    /// the app once at launch; returns what became of the answer.
    var answerItem: (@Sendable (PushNotificationActions.Answer) async -> NotificationAnswerOutcome)?

    private override init() { super.init() }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        // The relay carries the convo id as `aps.thread-id`, not a
        // top-level `room_id` — PushDeepLink resolves both shapes.
        let userInfo = response.notification.request.content.userInfo

        // A button on an item's notification: answer the item without
        // opening the app. iOS keeps the app running in the background
        // until the completion handler is called, so that waits for the
        // send. If it fails, the notification comes back saying so, and a
        // tap on it opens the item.
        if let answer = PushNotificationActions.answer(
            actionIdentifier: response.actionIdentifier,
            category: response.notification.request.content.categoryIdentifier, userInfo: userInfo) {
            let original = response.notification.request.content
            Task { @MainActor in
                let outcome = await self.answerItem?(answer) ?? .openInApp
                // Before the completion handler: iOS may suspend the app
                // the moment that is called.
                switch outcome {
                case .sent: break
                case .unconfirmed: await Self.reportUnconfirmed(answer, original: original)
                case .openInApp: await Self.askToOpen(answer, original: original)
                }
                completionHandler()
            }
            return
        }

        defer { completionHandler() }
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier,
              let roomID = PushDeepLink.roomID(fromUserInfo: userInfo) else {
            return
        }
        let seq = PushDeepLink.seq(fromUserInfo: userInfo)
        let itemID = userInfo[PushNotificationActions.Key.itemID] as? String
        // UN guarantees this delegate method runs on the main thread,
        // but the protocol declaration is nonisolated. Hop explicitly
        // so the @MainActor isolation contract on `pendingRoomID` /
        // `tappedRoomID` holds.
        Task { @MainActor in
            if let seq { NotificationSeenInbox.shared.record(convoID: roomID, seq: seq) }
            // Whichever was tapped last is the one to open.
            if let itemID, !itemID.isEmpty {
                self.pendingRoomID = nil
                self.pendingItemID = itemID
                self.tappedItemID.send(itemID)
            } else {
                self.pendingItemID = nil
                self.pendingRoomID = roomID
                self.tappedRoomID.send(roomID)
            }
        }
    }

    /// An answer the journal did not confirm must not vanish with the
    /// notification the user tapped it on. A failure does not say whether
    /// the answer arrived (the reply may be what was lost), so this says
    /// only that it is unconfirmed. The replacement carries no buttons:
    /// opening the item shows where it stands.
    private static func reportUnconfirmed(_ answer: PushNotificationActions.Answer, original: UNNotificationContent) async {
        let content = UNMutableNotificationContent()
        content.title = original.title
        content.subtitle = "Not confirmed: \(answer.label)"
        content.body = "Your answer may not have reached the journal. Open the item to check before answering again."
        content.threadIdentifier = original.threadIdentifier
        content.sound = .default
        var userInfo = original.userInfo
        userInfo[PushNotificationActions.Key.itemActions] = nil
        content.userInfo = userInfo
        try? await UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: "unconfirmed-\(answer.itemID)", content: content, trigger: nil))
    }

    /// A tap the app would not send from the notification (see
    /// `NotificationAnswerCheck`): the notification comes back, with no
    /// buttons, asking the user to answer in the app. A tap on it opens the
    /// item.
    private static func askToOpen(_ answer: PushNotificationActions.Answer, original: UNNotificationContent) async {
        let content = UNMutableNotificationContent()
        content.title = original.title
        content.subtitle = "Not sent: \(answer.label)"
        content.body = "Open this in Matron to answer it."
        content.threadIdentifier = original.threadIdentifier
        var userInfo = original.userInfo
        userInfo[PushNotificationActions.Key.itemActions] = nil
        userInfo[PushNotificationActions.Key.itemReplyTo] = nil
        content.userInfo = userInfo
        try? await UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: "open-\(answer.itemID)", content: content, trigger: nil))
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound, .list])
    }

    /// Returns and clears any buffered cold-start tap. The host's
    /// post-verify `.task(id: session.userID)` calls this once on
    /// branch mount so a tap that fired before SwiftUI subscribed to
    /// `tappedRoomID` still drives the deep-link.
    func consumePendingRoomID() -> String? {
        let pending = pendingRoomID
        pendingRoomID = nil
        return pending
    }

    /// The same, for a cold-start tap on an item's notification.
    func consumePendingItemID() -> String? {
        let pending = pendingItemID
        pendingItemID = nil
        return pending
    }

    /// Drops any buffered tap without consuming it. Called from
    /// `MatronApp.signOut()` so a tap that arrived during the prior
    /// session and was never drained doesn't surface to the next
    /// account's post-verify branch (which would then deep-link a
    /// signed-in user into a room from the previous account — at
    /// best a confusing redirect, at worst a privacy leak in the
    /// brief moment before access checks reject it).
    func clearPendingRoomID() {
        pendingRoomID = nil
        pendingItemID = nil
        NotificationSeenInbox.shared.clear()
    }
}
