import SwiftUI
import UIKit
import XCTest
import MatronChat
import MatronDesignSystem
import MatronJournal
import MatronModels
import MatronViewModels
@testable import Matron

/// Renders the chat list with a conversation marked unread, its leading
/// swipe and its context menu, light and dark, to PNGs for pull requests.
/// Off unless `MARK_UNREAD_SHOTS` names a folder on the Mac running the
/// Simulator:
///
///     TEST_RUNNER_MARK_UNREAD_SHOTS=/tmp/mark-unread-shots scripts/ios-test.sh MatronTests/MarkUnreadRenderHarness
///
/// The rows are the list's own `ChatRow`s; the marked row's summary comes
/// from a store the mark was written to, through
/// `JournalChatService.summary(from:)`, as the app maps it. A revealed
/// swipe action and an open context menu cannot be put on screen from a
/// test, so both are drawn around the real row, with the labels
/// `ChatReadToggle` gives it.
@MainActor
final class MarkUnreadRenderHarness: XCTestCase {
    private var window: UIWindow?
    private let now = Date()
    private static let bot = BotIdentity(matrixID: "agent:claude", displayName: "Claude", avatarURL: nil)

    override func tearDown() async throws {
        window?.isHidden = true
        window = nil
        try await super.tearDown()
    }

    private func spin(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    private func summary(_ id: String, _ title: String, ago: TimeInterval, snippet: String, unread: Int = 0,
                         box: String = "box-a", letter: String = "A", short: String) -> ChatSummary {
        ChatSummary(id: id, title: title, bot: Self.bot, lastActivity: now.addingTimeInterval(-ago),
                    unreadCount: unread, snippet: snippet, boxName: box, sessionShort: short, boxShort: letter)
    }

    /// The marked row: no unread messages, marked on the journal.
    private func marked() throws -> ChatSummary {
        let store = try JournalStore(databaseURL: nil, ownSender: "user:alice")
        try store.applyColdSnapshot([ConvoSummaryDTO(id: "c2", title: "Fix the flaky login test", sessionState: "done",
                                                     lastSeq: 0, snippet: "Running the suite again", createdAt: 0)],
                                    headSeq: 0)
        try store.setMarkedUnread(["c2"], unread: true)
        let mapped = JournalChatService.summary(from: try XCTUnwrap(store.conversation(id: "c2")), boxNames: [:])
        XCTAssertEqual(mapped.unreadCount, 1)
        return summary("c2", mapped.title, ago: 720, snippet: mapped.snippet, unread: mapped.unreadCount,
                       box: "box-b", letter: "B", short: "7f")
    }

    private func rows() throws -> [ChatSummary] {
        [
            summary("c1", "Quarterly planning notes", ago: 300, snippet: "Drafted the agenda for Monday", unread: 2, short: "k3"),
            try marked(),
            summary("c3", "Release checklist", ago: 3600, snippet: "All checks passed", short: "q1"),
            summary("c4", "Onboarding docs review", ago: 7200, snippet: "Started a new session", box: "box-b",
                    letter: "B", short: "m2"),
            summary("c5", "Garden irrigation timer", ago: 10800, snippet: "Watering moved to 6am", short: "g4"),
        ]
    }

    /// Draws `screen` full-screen and writes what the window shows.
    private func write(_ screen: some View, _ name: String, to directory: URL, dark: Bool) throws {
        // A window outside a scene renders black, whatever it holds.
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        self.window?.isHidden = true
        self.window = window
        window.frame = scene.screen.bounds
        window.overrideUserInterfaceStyle = dark ? .dark : .light
        window.rootViewController = UIHostingController(rootView: screen)
        window.makeKeyAndVisible()
        spin(0.8)
        window.layoutIfNeeded()
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        try XCTUnwrap(image.pngData()).write(to: directory.appendingPathComponent("iphone-\(name)\(dark ? "-dark" : "-light").png"))
    }

    func test_writeRenders() throws {
        let path = ProcessInfo.processInfo.environment["MARK_UNREAD_SHOTS"] ?? ""
        try XCTSkipIf(path.isEmpty, "set MARK_UNREAD_SHOTS to a folder")
        let directory = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let rows = try rows()
        for dark in [false, true] {
            try write(ListScreen(rows: rows, swiped: nil), "chat-list-marked", to: directory, dark: dark)
            // A read row swiped right offers Mark as Unread; the marked one,
            // Mark as Read.
            try write(ListScreen(rows: rows, swiped: "c3"), "swipe-mark-as-unread", to: directory, dark: dark)
            try write(ListScreen(rows: rows, swiped: "c2"), "swipe-mark-as-read", to: directory, dark: dark)
            try write(MenuScreen(rows: rows, target: rows[1]), "menu-mark-as-read", to: directory, dark: dark)
            try write(MenuScreen(rows: rows, target: rows[2]), "menu-mark-as-unread", to: directory, dark: dark)
            // Pinned desk chats: the marked one offers Mark as Read, a read
            // one Mark as Unread.
            let pins = [ConvoPin(convoID: "c2", label: "Login fix", emoji: "🧪"),
                        ConvoPin(convoID: "c3", label: "Releases", emoji: "🚀", position: 1)]
            let pinned = [rows[1], rows[2]]
            let rest = [rows[0], rows[3], rows[4]]
            try write(PinMenuScreen(pins: pins, pinned: pinned, rows: rest, target: 0), "pin-menu-mark-as-read",
                      to: directory, dark: dark)
            try write(PinMenuScreen(pins: pins, pinned: pinned, rows: rest, target: 1), "pin-menu-mark-as-unread",
                      to: directory, dark: dark)
        }
    }
}

/// The Conversations list as `ChatListView` lays it out: plain list, one
/// recency section, `ChatRow`s. `swiped` shows that row pulled right to its
/// leading action.
private struct ListScreen: View {
    let rows: [ChatSummary]
    let swiped: String?

    var body: some View {
        NavigationStack {
            List {
                Section("Today") {
                    ForEach(rows) { summary in
                        if summary.id == swiped, let toggle = ChatReadToggle.choice(for: [summary]) {
                            SwipedRow(summary: summary, toggle: toggle)
                                .listRowInsets(EdgeInsets())
                                .listRowBackground(Color.matronPlainRow)
                        } else {
                            ChatRow(summary: summary).listRowBackground(Color.matronPlainRow)
                        }
                    }
                }
            }
            .listStyle(.plain)
            .navigationTitle("Conversations")
        }
    }
}

/// A row pulled right past its leading swipe action, as the list draws it:
/// the action's button, in its tint, where the row was.
private struct SwipedRow: View {
    let summary: ChatSummary
    let toggle: ChatReadToggle
    private let actionWidth: CGFloat = 92

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 4) {
                Image(systemName: toggle.systemImage).font(.system(size: 20, weight: .medium))
                Text(toggle.title).font(.caption2.weight(.semibold)).lineLimit(2).multilineTextAlignment(.center)
            }
            .foregroundStyle(.white)
            .frame(width: actionWidth)
            .frame(maxHeight: .infinity)
            .background(Color.blue)
            ChatRow(summary: summary)
                .padding(.leading, 20)
                .padding(.trailing, 20 - actionWidth)
                .frame(maxWidth: .infinity, alignment: .leading)
                .clipped()
        }
        .frame(minHeight: 72)
    }
}

/// The list dimmed behind a long-pressed row and its context menu, as
/// iOS draws it, with the items the list offers that row.
private struct MenuScreen: View {
    let rows: [ChatSummary]
    let target: ChatSummary

    var body: some View {
        ZStack {
            ListScreen(rows: rows, swiped: nil).blur(radius: 12)
            Color.black.opacity(0.15).ignoresSafeArea()
            VStack(alignment: .leading, spacing: 10) {
                ChatRow(summary: target)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(Color.matronPlainRow, in: RoundedRectangle(cornerRadius: 14))
                menu.frame(width: 250)
            }
            .padding(.horizontal, 16)
            .padding(.top, 160)
            .frame(maxHeight: .infinity, alignment: .top)
        }
    }

    private var items: [(String, String)] {
        var items = [("Notifications", "bell"), ("Pin to sidebar…", "pin")]
        if let toggle = ChatReadToggle.choice(for: [target]) { items.append((toggle.title, toggle.systemImage)) }
        items.append(("Archive", "archivebox"))
        return items
    }

    private var menu: some View {
        VStack(spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                HStack {
                    Text(item.0)
                    Spacer()
                    Image(systemName: item.1)
                }
                .font(.body)
                .padding(.horizontal, 16)
                .padding(.vertical, 11)
                if index < items.count - 1 { Divider() }
            }
        }
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
    }
}

/// The list with its Pinned section, dimmed behind a long-pressed pinned
/// row and its context menu, with the items `ChatListView` offers a pin.
private struct PinMenuScreen: View {
    let pins: [ConvoPin]
    let pinned: [ChatSummary]
    let rows: [ChatSummary]
    let target: Int

    var body: some View {
        ZStack {
            list.blur(radius: 12)
            Color.black.opacity(0.15).ignoresSafeArea()
            VStack(alignment: .leading, spacing: 10) {
                PinnedDeskRow(pin: pins[target], summary: pinned[target])
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(Color.matronPlainRow, in: RoundedRectangle(cornerRadius: 14))
                menu.frame(width: 250)
            }
            .padding(.horizontal, 16)
            .padding(.top, 160)
            .frame(maxHeight: .infinity, alignment: .top)
        }
    }

    private var list: some View {
        NavigationStack {
            List {
                Section("Pinned") {
                    ForEach(Array(pins.enumerated()), id: \.offset) { index, pin in
                        PinnedDeskRow(pin: pin, summary: pinned[index]).listRowBackground(Color.matronPlainRow)
                    }
                }
                Section("Today") {
                    ForEach(rows) { ChatRow(summary: $0).listRowBackground(Color.matronPlainRow) }
                }
            }
            .listStyle(.plain)
            .navigationTitle("Conversations")
        }
    }

    private var items: [(String, String)] {
        var items: [(String, String)] = []
        if let toggle = ChatReadToggle.forPin(pins[target], summary: pinned[target]) {
            items.append((toggle.title, toggle.systemImage))
        }
        items += [("Edit pin…", "pencil"), ("Notifications", "bell"), ("Move pin…", "arrow.left.arrow.right"),
                  ("Unpin", "pin.slash")]
        return items
    }

    private var menu: some View {
        VStack(spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                HStack {
                    Text(item.0)
                    Spacer()
                    Image(systemName: item.1)
                }
                .font(.body)
                .foregroundStyle(item.0 == "Unpin" ? Color.red : Color.primary)
                .padding(.horizontal, 16)
                .padding(.vertical, 11)
                if index < items.count - 1 { Divider() }
            }
        }
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
    }
}
