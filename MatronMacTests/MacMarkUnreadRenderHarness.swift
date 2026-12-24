#if os(macOS)
import AppKit
import SwiftUI
import XCTest
@testable import MatronMac
import MatronChat
import MatronJournal
import MatronModels
import MatronViewModels

/// Renders the sidebar with a conversation marked unread, and its context
/// menu, light and dark, to PNGs for pull requests. Off unless
/// `MARK_UNREAD_SHOTS` names a folder:
///
///     TEST_RUNNER_MARK_UNREAD_SHOTS=/tmp/mark-unread-shots xcodebuild test \
///       -project Matron.xcodeproj -scheme MatronMac -destination 'platform=macOS' \
///       -only-testing:MatronMacTests/MacMarkUnreadRenderHarness
///
/// The marked row's summary comes from a store the mark was written to,
/// through `JournalChatService.summary(from:)`, as the app maps it. An
/// open `NSMenu` cannot be captured off-screen, so the menu is drawn
/// beside the row from the items `MacSidebarChatRows` builds for it.
@MainActor
final class MacMarkUnreadRenderHarness: XCTestCase {
    private let now = Date()

    /// The marked row: no unread messages, marked on the journal.
    private func markedSummary() throws -> ChatSummary {
        let store = try JournalStore(databaseURL: nil, ownSender: "user:alice")
        try store.applyColdSnapshot([ConvoSummaryDTO(id: "c2", title: "Fix the flaky login test", sessionState: "done",
                                                     lastSeq: 0, snippet: "Running the suite again", createdAt: 0,
                                                     lastTS: Int64(now.addingTimeInterval(-720).timeIntervalSince1970 * 1000))],
                                    headSeq: 0)
        try store.setMarkedUnread(["c2"], unread: true)
        let record = try XCTUnwrap(store.conversation(id: "c2"))
        let mapped = JournalChatService.summary(from: record, boxNames: [:])
        XCTAssertEqual(mapped.unreadCount, 1)
        return MacSidebarFixtures.summary("c2", mapped.title, ago: 720, from: now, snippet: mapped.snippet,
                                          unread: mapped.unreadCount, box: (name: "box-b", letter: "B"), short: "7f")
    }

    private func fixtures() throws -> [MacSidebarFixtures.Fixture] {
        var rows = Array(MacSidebarFixtures.rows(now: now).prefix(6))
        rows[1] = MacSidebarFixtures.Fixture(summary: try markedSummary())
        return rows
    }

    func test_writeRenders() throws {
        let path = ProcessInfo.processInfo.environment["MARK_UNREAD_SHOTS"] ?? ""
        try XCTSkipIf(path.isEmpty, "set MARK_UNREAD_SHOTS to a folder")
        let directory = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let fixtures = try fixtures()
        let rowsModel = MacSidebarChatRows()
        rowsModel.actions = .init(archive: { _ in }, toggleRead: { _ in }, pin: { _ in },
                                  notifyStore: MacChatListCellTests.notifyStore())
        let marked = MacSidebarFixtures.sidebarRow(fixtures[1], now: now)
        let read = MacSidebarFixtures.sidebarRow(fixtures[2], now: now)
        for (appearance, suffix) in [(NSAppearance.Name.aqua, "light"), (.darkAqua, "dark")] {
            try render(fixtures, selected: nil, menuFor: nil, menuTitles: [], appearance: appearance)
                .write(to: directory.appendingPathComponent("mac-sidebar-marked-\(suffix).png"))
            try render(fixtures, selected: "c2", menuFor: "c2",
                       menuTitles: rowsModel.menuItems(forRows: [marked]).map(\.title), appearance: appearance)
                .write(to: directory.appendingPathComponent("mac-menu-mark-as-read-\(suffix).png"))
            try render(fixtures, selected: "c3", menuFor: "c3",
                       menuTitles: rowsModel.menuItems(forRows: [read]).map(\.title), appearance: appearance)
                .write(to: directory.appendingPathComponent("mac-menu-mark-as-unread-\(suffix).png"))
            try renderPinMenu(fixtures, target: 0, appearance: appearance)
                .write(to: directory.appendingPathComponent("mac-pin-menu-mark-as-read-\(suffix).png"))
            try renderPinMenu(fixtures, target: 1, appearance: appearance)
                .write(to: directory.appendingPathComponent("mac-pin-menu-mark-as-unread-\(suffix).png"))
        }
    }

    /// The rows as the sidebar draws them, with the menu stand-in beside
    /// `menuFor`'s row. Drawn with the SwiftUI rows (`MacChatRow`), the
    /// reference the native cells are held to: native cells draw nothing in
    /// an off-screen capture on some machines.
    private func render(_ fixtures: [MacSidebarFixtures.Fixture], selected: String?, menuFor: String?,
                        menuTitles: [String], appearance: NSAppearance.Name) throws -> Data {
        let size = NSSize(width: 500, height: 400)
        // A first pass finds the row, so the menu can open beside it.
        var menuTop: CGFloat?
        if let menuFor {
            let plain = MacSidebarRender.swiftUI(fixtures, now: now, selected: selected, appearance: appearance, size: size)
            let order = MacSidebarFixtures.grouped(fixtures, now: now).flatMap { group -> [String?] in [nil] + group.rows.map { $0.summary.id } }
            if let index = order.firstIndex(of: menuFor), plain.rows.indices.contains(index) {
                menuTop = plain.rows[index].rect.midY
            }
        }
        let groups = MacSidebarFixtures.grouped(fixtures, now: now)
        let list = List(selection: .constant(selected)) {
            ForEach(groups, id: \.group) { group in
                Section(group.group.rawValue) {
                    ForEach(group.rows, id: \.summary.id) { fixture in
                        MacChatRow(summary: fixture.summary, isNotifySilenced: fixture.isSilenced, isNew: fixture.isNew)
                            .tag(fixture.summary.id)
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .overlay(alignment: .topLeading) {
            if let menuTop {
                MenuStandIn(titles: menuTitles).fixedSize().offset(x: 200, y: menuTop - 10)
            }
        }
        let host = NSHostingView(rootView: list)
        let window = MacSidebarRender.window(size: size, appearance: appearance, content: host)
        defer { window.close() }
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.3))
        let table = try XCTUnwrap(MacSidebarRender.findTable(in: host))
        return try XCTUnwrap(MacSidebarRender.capture(window, table: table, pixelScale: 2).png())
    }
}

extension MacMarkUnreadRenderHarness {
    /// The nav column with two pinned desk chats (the marked one first)
    /// beside the sidebar, and the menu of the `target` pin's entry, with
    /// the items `MacPinMenu` gives it.
    func renderPinMenu(_ fixtures: [MacSidebarFixtures.Fixture], target: Int,
                       appearance: NSAppearance.Name) throws -> Data {
        let pins = [ConvoPin(convoID: "c2", label: "Login fix", emoji: "🧪"),
                    ConvoPin(convoID: "c3", label: "Releases", emoji: "🚀", position: 1)]
        let summaries = [fixtures[1].summary, fixtures[2].summary]
        let toggles = Dictionary(uniqueKeysWithValues: zip(pins, summaries).compactMap { pin, summary in
            ChatReadToggle.forPin(pin, summary: summary).map { (pin.convoID, $0) }
        })
        let pin = pins[target]
        var titles = toggles[pin.convoID].map { [$0.title] } ?? []
        titles += ["Edit Pin…", "Move Pin…", "Unpin"]
        let rest = fixtures.filter { !pins.map(\.convoID).contains($0.summary.id) }
        let groups = MacSidebarFixtures.grouped(rest, now: now)
        let size = NSSize(width: 620, height: 580)
        let view = HStack(spacing: 0) {
            MacNavColumn(selection: .constant(.conversations), badges: [.desk("c2"): 1], pins: pins,
                         onPinAction: { _ in }, readToggles: toggles)
            Divider()
            List(selection: .constant(String?.none)) {
                ForEach(groups, id: \.group) { group in
                    Section(group.group.rawValue) {
                        ForEach(group.rows, id: \.summary.id) { fixture in
                            MacChatRow(summary: fixture.summary, isNotifySilenced: fixture.isSilenced, isNew: fixture.isNew)
                                .tag(fixture.summary.id)
                        }
                    }
                }
            }
            .listStyle(.sidebar)
        }
        .overlay(alignment: .topLeading) {
            // Entries are 56 high, 4 apart, under 8 of padding; the pins
            // follow the Coordinator.
            MenuStandIn(titles: titles).fixedSize()
                .offset(x: MacNavColumn.width - 14, y: 8 + CGFloat(target + 1) * 60 + 18)
        }
        let host = NSHostingView(rootView: view)
        let window = MacSidebarRender.window(size: size, appearance: appearance, content: host)
        defer { window.close() }
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.3))
        let table = try XCTUnwrap(MacSidebarRender.findTable(in: host))
        return try XCTUnwrap(MacSidebarRender.capture(window, table: table, pixelScale: 2).png())
    }
}

/// Draws a context menu as macOS does: the given item titles, a separator
/// after the Notifications submenu, in a rounded panel.
private struct MenuStandIn: View {
    let titles: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(titles.enumerated()), id: \.offset) { index, title in
                HStack {
                    Text(title).font(.system(size: 13))
                    Spacer(minLength: 24)
                    if title == "Notifications" {
                        Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 3)
                .background(title.hasPrefix("Mark as") ? Color.accentColor.opacity(0.9) : .clear,
                            in: RoundedRectangle(cornerRadius: 4))
                .foregroundStyle(title.hasPrefix("Mark as") ? Color.white : Color.primary)
                if index == 0, title == "Notifications" { Divider().padding(.vertical, 4).padding(.horizontal, 10) }
            }
        }
        .padding(5)
        .frame(minWidth: 190, alignment: .leading)
        .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 7))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color.primary.opacity(0.15)))
        .shadow(color: .black.opacity(0.25), radius: 8, y: 3)
        .padding(10)
    }
}
#endif
