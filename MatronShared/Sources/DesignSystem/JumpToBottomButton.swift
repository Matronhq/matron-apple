import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Floating "jump to latest message" affordance for the chat timeline.
/// Shown as an overlay in the bottom-trailing corner whenever the user
/// has scrolled away from the live tail; tapping invokes `action` which
/// the view binds to a scroll-to-bottom helper. iOS and Mac both render
/// the same shape — keeps the surface tiny and the affordance familiar
/// across platforms.
///
/// After the user sends while reading further up (`sentReplies` set), the
/// timeline keeps their place and the button becomes a pill centred over
/// the composer: "Sent ✓ · Jump to latest ↓", counting the replies since.
/// VoiceOver announces it when it appears and when the count changes.
public struct JumpToBottomButton: View {
    private let sentReplies: Int?
    private let action: () -> Void

    public init(sentReplies: Int? = nil, action: @escaping () -> Void) {
        self.sentReplies = sentReplies
        self.action = action
    }

    public var body: some View {
        if let sentReplies {
            pill(replies: sentReplies)
        } else {
            Button(action: action) {
                Image(systemName: "arrow.down.circle.fill")
                    .font(.system(size: 36))
                    .foregroundStyle(.primary, .regularMaterial)
                    .shadow(color: .black.opacity(0.15), radius: 4, y: 2)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Jump to latest")
            .accessibilityIdentifier("chat.jumpToBottom")
            .padding(.trailing, 16)
            .padding(.bottom, 8)
            .transition(.scale.combined(with: .opacity))
        }
    }

    private func pill(replies: Int) -> some View {
        Button(action: action) {
            Text(Self.sentLabel(replies: replies))
                .font(.footnote.weight(.medium))
                .lineLimit(1)
                .foregroundStyle(.primary)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(.regularMaterial, in: Capsule())
                .shadow(color: .black.opacity(0.15), radius: 4, y: 2)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Self.sentAccessibilityLabel(replies: replies))
        .accessibilityIdentifier("chat.jumpToBottom")
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
        // The overlay is anchored bottom-trailing; the pill sits centred.
        .frame(maxWidth: .infinity, alignment: .center)
        .transition(.opacity)
        .onAppear { Self.announce(replies: replies) }
        .onChange(of: replies) { _, count in Self.announce(replies: count) }
    }

    /// The pill's words: "Sent ✓ · 1 new reply · Jump to latest ↓".
    public static func sentLabel(replies: Int) -> String {
        replies > 0 ? "Sent ✓ · \(repliesPhrase(replies)) · Jump to latest ↓" : "Sent ✓ · Jump to latest ↓"
    }

    /// The pill's accessibility label.
    public static func sentAccessibilityLabel(replies: Int) -> String {
        replies > 0 ? "Jump to latest, \(repliesPhrase(replies))" : "Jump to latest"
    }

    /// What VoiceOver says when the pill appears and when its count changes.
    public static func sentAnnouncement(replies: Int) -> String {
        replies > 0 ? "Sent. \(repliesPhrase(replies))." : "Sent."
    }

    private static func repliesPhrase(_ count: Int) -> String {
        "\(count) new \(count == 1 ? "reply" : "replies")"
    }

    private static func announce(replies: Int) {
        let text = sentAnnouncement(replies: replies)
        #if os(macOS)
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
        #else
        UIAccessibility.post(notification: .announcement, argument: text)
        #endif
    }
}
