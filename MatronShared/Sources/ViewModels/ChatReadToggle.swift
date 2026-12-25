import Foundation
import MatronChat
import MatronJournal

/// The chat list's Mark as Read / Mark as Unread item for a row, or for the
/// Mac sidebar's selection: "Mark as Read" when any of them is unread (a
/// mark counts), acting on the unread ones; else "Mark as Unread" on all
/// of them. Sub-chats are left out: they are never marked.
public enum ChatReadToggle: Equatable, Sendable {
    case markRead([String])
    case markUnread([String])

    /// `nil` when nothing in `summaries` can be marked (none, or only
    /// sub-chats).
    public static func choice(for summaries: [ChatSummary]) -> ChatReadToggle? {
        let topLevel = summaries.filter { $0.parentConvoID == nil }
        guard !topLevel.isEmpty else { return nil }
        let unread = topLevel.filter { $0.unreadCount > 0 }.map(\.id)
        return unread.isEmpty ? .markUnread(topLevel.map(\.id)) : .markRead(unread)
    }

    /// The item for a pinned desk chat's entry: its conversation's toggle,
    /// or `nil` for a pin whose conversation is gone or not in the list yet.
    public static func forPin(_ pin: ConvoPin, summary: ChatSummary?) -> ChatReadToggle? {
        guard !pin.missing, let summary, summary.id == pin.convoID else { return nil }
        return choice(for: [summary])
    }

    public var title: String {
        switch self {
        case .markRead: return "Mark as Read"
        case .markUnread: return "Mark as Unread"
        }
    }

    /// The SF Symbol for the item, as Mail draws it.
    public var systemImage: String {
        switch self {
        case .markRead: return "envelope.open"
        case .markUnread: return "envelope.badge"
        }
    }

    public var ids: [String] {
        switch self {
        case .markRead(let ids), .markUnread(let ids): return ids
        }
    }

    /// Does it.
    public func perform(on chat: ChatService) async {
        switch self {
        case .markRead(let ids): await chat.markRead(ids)
        case .markUnread(let ids): await chat.markUnread(ids)
        }
    }
}
