import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// The jump button's pill after the user sends while reading further up.
public struct SentWhileReading: Equatable, Sendable {
    /// The own message the pill is about (nil until its echo lands); a
    /// new one is a new send.
    public var sendID: String?
    /// The other side's messages since it.
    public var replies: Int
    /// The server has it: only then does the pill say "Sent ✓".
    public var delivered: Bool

    public init(sendID: String?, replies: Int, delivered: Bool) {
        self.sendID = sendID
        self.replies = replies
        self.delivered = delivered
    }

    /// The pill's words: "Sent ✓ · 1 new reply · Jump to latest ↓", without
    /// "Sent ✓" while the message is still on its way (or failed).
    public var label: String {
        ((delivered ? ["Sent ✓"] : []) + (replies > 0 ? [repliesPhrase] : []) + ["Jump to latest ↓"])
            .joined(separator: " · ")
    }

    public var accessibilityLabel: String {
        replies > 0 ? "Jump to latest, \(repliesPhrase)" : "Jump to latest"
    }

    /// What VoiceOver says when the pill appears or changes; nil when there
    /// is nothing to say yet (not delivered, no replies).
    public var announcement: String? {
        switch (delivered, replies > 0) {
        case (true, true): return "Sent. \(repliesPhrase)."
        case (true, false): return "Sent."
        case (false, true): return "\(repliesPhrase)."
        case (false, false): return nil
        }
    }

    private var repliesPhrase: String {
        "\(replies) new \(replies == 1 ? "reply" : "replies")"
    }
}

/// Floating "jump to latest message" affordance for the chat timeline.
/// Shown as an overlay in the bottom-trailing corner whenever the user
/// has scrolled away from the live tail; tapping invokes `action` which
/// the view binds to a scroll-to-bottom helper. iOS and Mac both render
/// the same shape — keeps the surface tiny and the affordance familiar
/// across platforms.
///
/// After the user sends while reading further up (`sent` set), the
/// timeline keeps their place and the button becomes a pill centred over
/// the composer: "Sent ✓ · Jump to latest ↓", counting the replies since.
/// VoiceOver announces it when it appears and whenever it changes.
public struct JumpToBottomButton: View {
    private let sent: SentWhileReading?
    private let action: () -> Void

    public init(sent: SentWhileReading? = nil, action: @escaping () -> Void) {
        self.sent = sent
        self.action = action
    }

    public var body: some View {
        if let sent {
            pill(sent)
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

    private func pill(_ sent: SentWhileReading) -> some View {
        Button(action: action) {
            Text(sent.label)
                .font(.footnote.weight(.medium))
                .lineLimit(1)
                .foregroundStyle(.primary)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(.regularMaterial, in: Capsule())
                .shadow(color: .black.opacity(0.15), radius: 4, y: 2)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(sent.accessibilityLabel)
        .accessibilityIdentifier("chat.sentPill")
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
        // The overlay is anchored bottom-trailing; the pill sits centred.
        .frame(maxWidth: .infinity, alignment: .center)
        .transition(.opacity)
        // Whenever it changes, a second send with no replies yet included.
        .onAppear { Self.announce(sent) }
        .onChange(of: sent) { _, now in Self.announce(now) }
    }

    private static func announce(_ sent: SentWhileReading) {
        guard let text = sent.announcement else { return }
        #if os(macOS)
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
        #else
        UIAccessibility.post(notification: .announcement, argument: text)
        #endif
    }
}
