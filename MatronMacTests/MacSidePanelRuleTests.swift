import AppKit
import XCTest
@testable import MatronMac

/// The side-panel rule: the width range, what each chat remembers, and
/// when Esc may close a panel.
@MainActor
final class MacSidePanelRuleTests: XCTestCase {
    private func memory(_ defaults: UserDefaults, at time: TimeInterval = 1_000) -> MacSidePanelMemory {
        MacSidePanelMemory(account: "alice", defaults: defaults, now: { Date(timeIntervalSince1970: time) })
    }

    private func freshDefaults() throws -> UserDefaults {
        try XCTUnwrap(UserDefaults(suiteName: "side-panel-\(UUID())"))
    }

    func testTheRange() {
        XCTAssertEqual(MacSidePanel.clamp(100), 320)
        XCTAssertEqual(MacSidePanel.clamp(400), 400)
        XCTAssertEqual(MacSidePanel.clamp(900), 520)
        XCTAssertEqual(MacSidePanel.defaultWidth, 380)
    }

    func testAChatOpensAtItsOwnWidthElseTheLastElseTheDefault() throws {
        let store = memory(try freshDefaults())
        XCTAssertEqual(store.width(for: "c1"), 380)
        store.setWidth(450, for: "c1")
        XCTAssertEqual(store.width(for: "c1"), 450)
        XCTAssertEqual(store.width(for: "c2"), 450, "a chat with none of its own takes the last width set")
        store.setWidth(330, for: "c2")
        XCTAssertEqual(store.width(for: "c1"), 450, "each chat keeps its own")
        store.setWidth(900, for: "c1")
        XCTAssertEqual(store.width(for: "c1"), 520)
    }

    func testADoubleClickResetsToTheDefault() throws {
        let store = memory(try freshDefaults())
        store.setWidth(500, for: "c1")
        store.setWidth(nil, for: "c1")
        XCTAssertEqual(store.width(for: "c1"), 380)
    }

    func testEachChatRemembersItsPanel() throws {
        let defaults = try freshDefaults()
        let store = memory(defaults)
        store.setPanel(.tasks, for: "c1")
        store.setPanel(.subagent("sub-1"), for: "c2")
        // A relaunch reads it back.
        let again = memory(defaults)
        XCTAssertEqual(again.panel(for: "c1"), .tasks)
        XCTAssertEqual(again.panel(for: "c2"), .subagent("sub-1"))
        again.setPanel(nil, for: "c1")
        XCTAssertNil(again.panel(for: "c1"))
    }

    func testTheAccountKeyKeepsTheWholeServerAddress() throws {
        let a = MacSidePanelMemory.account(server: try XCTUnwrap(URL(string: "https://example.com:8443")), userID: "alice")
        let b = MacSidePanelMemory.account(server: try XCTUnwrap(URL(string: "https://example.com:9443")), userID: "alice")
        let c = MacSidePanelMemory.account(server: try XCTUnwrap(URL(string: "https://example.com/journal")), userID: "alice")
        XCTAssertEqual(Set([a, b, c]).count, 3, "another port or path is another server")
        XCTAssertEqual(a, "example.com:8443|alice")
        XCTAssertEqual(MacSidePanelMemory.account(server: try XCTUnwrap(URL(string: "https://example.com/")), userID: "bob"),
                       "example.com|bob")
    }

    func testAccountsKeepTheirOwn() throws {
        let defaults = try freshDefaults()
        memory(defaults).setPanel(.tasks, for: "c1")
        XCTAssertNil(MacSidePanelMemory(account: "bob", defaults: defaults).panel(for: "c1"))
    }

    func testOnlyTheNewestChatsAreKept() throws {
        let defaults = try freshDefaults()
        for n in 0..<(MacSidePanelMemory.limit + 5) {
            memory(defaults, at: TimeInterval(n)).setPanel(.tasks, for: "c\(n)")
        }
        let store = memory(defaults)
        XCTAssertNil(store.panel(for: "c0"), "the oldest is dropped")
        XCTAssertEqual(store.panel(for: "c\(MacSidePanelMemory.limit + 4)"), .tasks)
    }

    /// A visit that leaves the panel unsettled (a subagent still to be
    /// listed, a preview over the slot) keeps the panel and the chat.
    func testATouchKeepsThePanelAndTheChatAmongTheNewest() throws {
        let defaults = try freshDefaults()
        memory(defaults, at: 0).setPanel(.subagent("sub-1"), for: "old")
        for n in 1..<MacSidePanelMemory.limit {
            memory(defaults, at: TimeInterval(n)).setPanel(.tasks, for: "c\(n)")
        }
        memory(defaults, at: 1_000).touch("old")
        memory(defaults, at: 1_001).setPanel(.tasks, for: "new")
        let store = memory(defaults)
        XCTAssertEqual(store.panel(for: "old"), .subagent("sub-1"), "touched: kept, with its panel")
        XCTAssertNil(store.panel(for: "c1"), "the oldest untouched chat is the one dropped")
    }

    /// Back onto an older Coordinator's place with Tasks open carries Tasks
    /// to the live Coordinator. Closing it there is the user's own choice
    /// and clears the memory; only a close the restore itself made keeps it.
    func testOnlyACloseTheRestoreMadeKeepsThePanelMemory() {
        XCTAssertFalse(MacSidePanel.historyClosedThePane(route: nil, writtenByShell: false, landedFromHistory: true),
                       "the user closed carried-over Tasks on a history landing: recorded")
        XCTAssertTrue(MacSidePanel.historyClosedThePane(route: nil, writtenByShell: true, landedFromHistory: true),
                      "Back landed with no pane: memory kept")
        XCTAssertFalse(MacSidePanel.historyClosedThePane(route: nil, writtenByShell: true, landedFromHistory: false),
                       "a link landing that closes the pane: recorded")
        XCTAssertFalse(MacSidePanel.historyClosedThePane(route: .items(path: []), writtenByShell: true,
                                                         landedFromHistory: true),
                       "a pane opening is never a close")
    }

    /// A page's Markdown width doesn't count towards the chat cap.
    func testAPageWidthPushesNoChatOut() throws {
        let defaults = try freshDefaults()
        for n in 0..<MacSidePanelMemory.limit {
            memory(defaults, at: TimeInterval(n)).setPanel(.tasks, for: "c\(n)")
        }
        memory(defaults, at: 1_000).setWidth(450, for: "page:decisions")
        let store = memory(defaults)
        XCTAssertEqual(store.panel(for: "c0"), .tasks, "the oldest chat is still remembered")
        XCTAssertEqual(store.width(for: "page:decisions"), 450)
    }

    /// A visit counts as recent even when the panel didn't change.
    func testARevisitedChatStaysAmongTheNewest() throws {
        let defaults = try freshDefaults()
        memory(defaults, at: 0).setPanel(.tasks, for: "old")
        for n in 1..<MacSidePanelMemory.limit {
            memory(defaults, at: TimeInterval(n)).setPanel(.tasks, for: "c\(n)")
        }
        memory(defaults, at: 1_000).setPanel(.tasks, for: "old")
        memory(defaults, at: 1_001).setPanel(.tasks, for: "new")
        XCTAssertEqual(memory(defaults).panel(for: "old"), .tasks)
        XCTAssertNil(memory(defaults).panel(for: "c1"), "the least recent goes instead")
    }

    /// The Markdown panel keeps the width of the chat beside it.
    func testTheMarkdownWidthFollowsTheChatBesideIt() {
        func key(_ nav: MacNav, search: Bool = false) -> String {
            MacChatListView.markdownWidthKey(nav: nav, coordinatorConvoID: "coord", selectedSummaryID: "c1",
                                             searchPageShown: search)
        }
        XCTAssertEqual(key(.conversations), "c1")
        XCTAssertEqual(key(.coordinator), "coord")
        XCTAssertEqual(key(.desk("d1")), "d1")
        XCTAssertEqual(key(.conversations, search: true), "page:search")
        XCTAssertEqual(key(.missions), "page:missions")
        XCTAssertEqual(key(.coordinator, search: true), "page:search", "Search covers any page")
    }

    func testEscapeClosesUnlessAnotherFieldHasTheKeyboard() {
        XCTAssertTrue(MacSidePanel.escapeMayClose(firstResponder: nil))
        let composer = ComposerTextView()
        composer.isChatComposer = true
        XCTAssertTrue(MacSidePanel.escapeMayClose(firstResponder: composer), "the message bar lets Esc close the panel")
        let field = NSTextView()
        field.isEditable = true
        XCTAssertFalse(MacSidePanel.escapeMayClose(firstResponder: field))
        let readOnly = NSTextView()
        readOnly.isEditable = false
        XCTAssertTrue(MacSidePanel.escapeMayClose(firstResponder: readOnly), "a selected message is not a field")
    }
}
