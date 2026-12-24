import SwiftUI
import MatronModels
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// The item's resolve menu — an `ellipsis.circle` in the top
/// right corner (the iOS navigation bar, the Mac thread header), not a
/// button above the keyboard. It used to sit in an action bar over the
/// composer, where a "Close" read as "close this screen" and, worse,
/// offered "answered" on a question nobody had replied to. Closing is
/// the exception, not the next step after typing: a question is
/// answered by *replying*, and a task or decision is usually settled in
/// the thread too, so the control lives out of the composer's way and
/// names each outcome as the act it performs ("Mark done", "Dismiss").
/// A closed item offers no Reopen: replying to it in the thread reopens
/// it (the journal does that on any user comment), so the only way back
/// is the natural one.
/// The host decides which resolutions are honest to offer
/// (`ItemDetailViewModel.availableResolutions`).
///
/// The menu also offers Copy link: the item's shareable https link
/// (`TrackerLinkOrigin.url(for:)`), the same one agents write, so a reader
/// can paste it into a chat or a message. The ⋯ turns into a green tick for
/// a moment to say it worked.
public struct ItemResolveControl: View {
    let isOpen: Bool
    let resolutions: [ItemResolution]
    let isBusy: Bool
    /// The item's shareable link, for Copy link; `nil` leaves it out (no
    /// signed-in journal to build it from).
    let copyLink: URL?
    let onClose: (ItemResolution) -> Void

    /// Set when Copy link ran, so the ⋯ shows a tick for a moment.
    @State private var copied = false
    /// Counts the copies, so each one restarts the tick's timer.
    @State private var copies = 0

    public init(isOpen: Bool, resolutions: [ItemResolution], isBusy: Bool,
                copyLink: URL? = nil,
                onClose: @escaping (ItemResolution) -> Void) {
        self.isOpen = isOpen; self.resolutions = resolutions; self.isBusy = isBusy
        self.copyLink = copyLink
        self.onClose = onClose
    }

    /// Whether there is anything to offer: Copy link, or a close for an
    /// open item.
    public static func hasActions(isOpen: Bool, resolutions: [ItemResolution],
                                  copyLink: URL? = nil) -> Bool {
        copyLink != nil || offersCloses(isOpen: isOpen, resolutions: resolutions)
    }

    /// Whether there is a close to offer.
    static func offersCloses(isOpen: Bool, resolutions: [ItemResolution]) -> Bool {
        isOpen && !resolutions.isEmpty
    }

    /// Puts `url` on the clipboard as plain text, as a pasted link reads
    /// everywhere.
    public static func copyToPasteboard(_ url: URL) {
        #if os(macOS)
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(url.absoluteString, forType: .string)
        #else
        UIPasteboard.general.string = url.absoluteString
        #endif
    }

    /// The menu entry for a resolution — what marking the item that way
    /// *does*, not the resulting state.
    public static func actionLabel(_ resolution: ItemResolution) -> String {
        switch resolution {
        case .done: return "Mark done"
        case .answered: return "Mark answered"
        case .decided: return "Mark decided"
        case .reversed: return "Reverse"
        case .cancelled: return "Dismiss"
        }
    }

    static func symbol(_ resolution: ItemResolution) -> String {
        switch resolution {
        case .done, .answered, .decided: return "checkmark.circle"
        case .reversed: return "arrow.uturn.backward.circle"
        case .cancelled: return "xmark.circle"
        }
    }

    public var body: some View {
        if Self.hasActions(isOpen: isOpen, resolutions: resolutions, copyLink: copyLink) {
            Menu {
                if Self.offersCloses(isOpen: isOpen, resolutions: resolutions) {
                    Section {
                        ForEach(resolutions, id: \.self) { r in
                            Button(role: r == .cancelled ? .destructive : nil) { onClose(r) } label: {
                                Label(Self.actionLabel(r), systemImage: Self.symbol(r))
                            }
                            .disabled(isBusy)
                        }
                    }
                }
                if let copyLink {
                    Section {
                        Button { copy(copyLink) } label: { Label("Copy link", systemImage: "link") }
                    }
                }
            } label: {
                // The ⋯ keeps the host's own colour; only the tick is green.
                if copied {
                    Image(systemName: "checkmark.circle").foregroundStyle(.green)
                } else {
                    Image(systemName: "ellipsis.circle")
                }
            }
            .accessibilityLabel(copied ? "Link copied" : "Item actions")
            .task(id: copies) {
                guard copies > 0 else { return }
                try? await Task.sleep(for: .seconds(1.5))
                if !Task.isCancelled { copied = false }
            }
            // The Mac reuses this control for the next item: its tick
            // belongs to the item that was copied.
            .onChange(of: copyLink) { copied = false }
        }
    }

    private func copy(_ url: URL) {
        Self.copyToPasteboard(url)
        copied = true
        copies += 1
        #if os(macOS)
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: "Link copied", .priority: NSAccessibilityPriorityLevel.high.rawValue])
        #else
        UIAccessibility.post(notification: .announcement, argument: "Link copied")
        #endif
    }
}
