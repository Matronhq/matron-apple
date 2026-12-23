import SwiftUI
import AppKit
import MatronModels

/// One rule for the panels beside a chat (Tasks, a subagent, a room, the
/// Markdown preview): one at a time, 320–520 pt wide and 380 to start, the
/// same round ✕ at the top right, Esc to close, and each chat remembers its
/// panel. The Tasks pane keeps its own wider range (`MacChatView`).
enum MacSidePanel {
    static let minWidth: CGFloat = 320
    static let maxWidth: CGFloat = 520
    static let defaultWidth: CGFloat = 380

    /// `width` held to the panel's range.
    static func clamp(_ width: CGFloat) -> CGFloat { min(max(width, minWidth), maxWidth) }

    /// Whether Esc should close the open panel: not while an editable field
    /// other than the chat's own message bar has the keyboard (it may want
    /// the key, and closing under someone typing would lose their place).
    @MainActor
    static func escapeMayClose(firstResponder: NSResponder?) -> Bool {
        guard let textView = firstResponder as? NSTextView, textView.isEditable else { return true }
        return (textView as? ComposerTextView)?.isChatComposer == true
    }

    /// Whether a chat reopens the panel it remembers as it opens: only into
    /// an empty slot (no pane carried in, no Markdown preview over it), and
    /// not on a Back/Forward landing, which shows the place exactly as
    /// history recorded it.
    /// Whether a pane closing in a chat is Back/Forward's doing, which
    /// keeps the chat's remembered panel: the restore itself closed it
    /// (the shell wrote the route) on a history landing. A close the user
    /// makes is recorded, even on a place Back restored.
    static func historyClosedThePane(route: MacChatPaneRoute?, writtenByShell: Bool, landedFromHistory: Bool) -> Bool {
        route == nil && writtenByShell && landedFromHistory
    }

    static func reopensRememberedPanel(paneCarriedIn: Bool, previewOpen: Bool, landedFromHistory: Bool) -> Bool {
        !paneCarriedIn && !previewOpen && !landedFromHistory
    }
}

/// A chat reopening its remembered panel as it opens (`MacPanelRestore`).
struct MacPanelReopen: Equatable {
    let convoID: String
    let panel: MacSidePanelMemory.Panel
}

/// How the window's shell and a chat agree on its reopened panel, through
/// the environment: the chat asks whether it was reached by Back/Forward
/// (then it reopens nothing), and says which panel it is about to reopen,
/// so the shell records that as part of the landing rather than as a
/// second step in the history.
struct MacPanelRestore {
    var landedFromHistory: @MainActor (_ convoID: String) -> Bool
    var willReopen: @MainActor (MacPanelReopen) -> Void
}

extension EnvironmentValues {
    @Entry var macPanelRestore: MacPanelRestore? = nil
}

extension MacSidePanelMemory.Panel {
    /// The remembered panel a pane route shows: Tasks or a subagent; a
    /// room, or no pane, isn't reopened.
    init?(route: MacChatPaneRoute?) {
        switch route {
        case .items: self = .tasks
        case .subChat(let id): self = .subagent(id)
        case .room, nil: return nil
        }
    }
}

/// What a chat had open beside it, and how wide, kept per account in
/// `UserDefaults` for the last `limit` chats: coming back to a chat reopens
/// its Tasks or subagent at the width it was left at.
@MainActor
final class MacSidePanelMemory {
    enum Panel: Codable, Equatable {
        case tasks
        case subagent(String)
    }

    private struct Record: Codable {
        var width: Double?
        var panel: Panel?
        /// When the record last changed, for keeping only the newest.
        var touched: Double
    }

    private struct Stored: Codable {
        var chats: [String: Record] = [:]
        /// The width last set anywhere: a chat with none of its own opens
        /// a panel at this.
        var lastWidth: Double?
    }

    static let limit = 50

    private let defaults: UserDefaults
    private let key: String
    private let now: () -> Date

    /// The key one signed-in account's memory is kept under: the whole
    /// server address (host, port and path) and the user.
    static func account(for session: UserSession) -> String {
        account(server: session.homeserverURL, userID: session.userID)
    }

    static func account(server: URL, userID: String) -> String {
        let port = server.port.map { ":\($0)" } ?? ""
        let path = server.path == "/" ? "" : server.path
        return "\(server.host ?? "")\(port)\(path)|\(userID)"
    }

    init(account: String, defaults: UserDefaults = .standard, now: @escaping () -> Date = Date.init) {
        self.defaults = defaults
        key = "macSidePanel.\(account)"
        self.now = now
    }

    private func load() -> Stored {
        guard let data = defaults.data(forKey: key),
              let stored = try? JSONDecoder().decode(Stored.self, from: data) else { return Stored() }
        return stored
    }

    /// A key for a page rather than a chat (`MacChatListView.markdownWidthKey`).
    static func isPageKey(_ key: String) -> Bool { key.hasPrefix("page:") }

    private func save(_ stored: Stored) {
        var stored = stored
        // The cap counts chats only: a page's Markdown width (`page:…`)
        // is kept apart and never pushes a chat out.
        let pages = stored.chats.filter { Self.isPageKey($0.key) }
        let chats = stored.chats.filter { !Self.isPageKey($0.key) }
        if chats.count > Self.limit {
            let keep = chats.sorted { $0.value.touched > $1.value.touched }.prefix(Self.limit)
            stored.chats = pages.merging(keep.map { ($0.key, $0.value) }) { page, _ in page }
        }
        guard let data = try? JSONEncoder().encode(stored) else { return }
        defaults.set(data, forKey: key)
    }

    /// The width a panel opens at in `chat`: its own, else the last one
    /// set, else the default; always within the panel's range.
    func width(for chat: String) -> CGFloat {
        let stored = load()
        let width = stored.chats[chat]?.width ?? stored.lastWidth
        return MacSidePanel.clamp(width.map { CGFloat($0) } ?? MacSidePanel.defaultWidth)
    }

    /// `nil` (a double-click on the divider) puts `chat` back to the
    /// default width.
    func setWidth(_ width: CGFloat?, for chat: String) {
        var stored = load()
        var record = stored.chats[chat] ?? Record(touched: 0)
        let value = width.map { Double(MacSidePanel.clamp($0)) } ?? Double(MacSidePanel.defaultWidth)
        record.width = value
        record.touched = now().timeIntervalSince1970
        stored.chats[chat] = record
        stored.lastWidth = value
        save(stored)
    }

    /// The panel `chat` had open when last seen: Tasks or a subagent; `nil`
    /// when it had none or another kind (a room, a preview), which isn't
    /// reopened.
    func panel(for chat: String) -> Panel? { load().chats[chat]?.panel }

    /// Marks `chat` as just seen, keeping the panel it remembers: a visit
    /// that doesn't settle the panel still keeps the chat among the newest.
    func touch(_ chat: String) {
        var stored = load()
        var record = stored.chats[chat] ?? Record(touched: 0)
        record.touched = now().timeIntervalSince1970
        stored.chats[chat] = record
        save(stored)
    }

    /// Also marks `chat` as just seen, so it stays among the `limit` kept.
    func setPanel(_ panel: Panel?, for chat: String) {
        var stored = load()
        var record = stored.chats[chat] ?? Record(touched: 0)
        // Saved even when unchanged: a visit keeps the chat among the newest.
        record.panel = panel
        record.touched = now().timeIntervalSince1970
        stored.chats[chat] = record
        save(stored)
    }
}

/// The round ✕ every side panel closes with, at its top right.
struct MacPanelCloseButton: View {
    var label = "Close"
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 24, height: 24)
                .background(Circle().fill(Color.secondary.opacity(0.15)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help("\(label) (Esc)")
        .accessibilityLabel(label)
        .accessibilityIdentifier("sidePanel.close")
    }
}
