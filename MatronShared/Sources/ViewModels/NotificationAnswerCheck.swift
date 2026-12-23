import MatronModels

/// Decides whether a button tapped on an item's notification may be sent as
/// it is, judged from the item as the journal has it now.
///
/// A notification shows only a title and a short body. Some questions must
/// be answered where the user can see all of them, so a tap on the
/// notification opens the item instead of answering:
/// - a consent card (an agent asking to start a session, a room, a contact
///   or a share), whose card shows the full request;
/// - a question whose answer is signed with Face ID or Touch ID;
/// - a question that takes several answers at once.
///
/// A button the item no longer offers (already answered, replaced, or the
/// item is closed or gone) is never sent either.
public enum NotificationAnswerCheck {
    public enum Verdict: Equatable, Sendable {
        /// Send the label as the answer.
        case send
        /// Don't answer from the notification: open the item to answer it.
        case openInApp
        /// The button no longer matches the item: open it to see where it stands.
        case stale
    }

    public static func verdict(label: String, replyTo: String?,
                               item: TrackerItem, comments: [TrackerComment]) -> Verdict {
        guard item.state == .open else { return .stale }
        if item.isConsentAsk || item.consentKind != nil { return .openInApp }
        if item.stepUp { return .openInApp }
        if let replyTo {
            guard let asked = comments.first(where: { $0.id == replyTo }) else { return .stale }
            if asked.stepUp || asked.multiSelect { return .openInApp }
            guard asked.chosenAction == nil, asked.actions.contains(label) else { return .stale }
            return .send
        }
        if item.multiSelect { return .openInApp }
        guard item.chosenAction == nil, item.actions.contains(label) else { return .stale }
        return .send
    }
}
