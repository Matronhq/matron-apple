import XCTest
import MatronChat
import MatronJournal
import MatronModels
@testable import MatronViewModels

/// The chat list's Mark as Read / Mark as Unread choice.
final class ChatReadToggleTests: XCTestCase {
    private func summary(_ id: String, unread: Int = 0, parent: String? = nil) -> ChatSummary {
        ChatSummary(id: id, title: id,
                    bot: BotIdentity(matrixID: "agent:claude", displayName: "Claude", avatarURL: nil),
                    lastActivity: nil, unreadCount: unread, parentConvoID: parent)
    }

    private actor RecordingChat: ChatService {
        var calls: [(String, [String])] = []
        nonisolated func chatSummaries() -> AsyncThrowingStream<[ChatSummary], Error> {
            AsyncThrowingStream { $0.finish() }
        }
        nonisolated func children(of parentConvoID: String) -> AsyncStream<[SubChatSummary]> {
            AsyncStream { $0.finish() }
        }
        func forceSnapshot() async throws {}
        func markUnread(_ roomIDs: [String]) async { calls.append(("unread", roomIDs)) }
        func markRead(_ roomIDs: [String]) async { calls.append(("read", roomIDs)) }
    }

    func testAPinnedEntryOffersTheToggleForItsConversation() {
        let pin = ConvoPin(convoID: "a", label: "Desk")
        XCTAssertEqual(ChatReadToggle.forPin(pin, summary: summary("a")), .markUnread(["a"]))
        XCTAssertEqual(ChatReadToggle.forPin(pin, summary: summary("a", unread: 2)), .markRead(["a"]))
    }

    func testAMissingOrUnknownPinnedEntryOffersNoToggle() {
        XCTAssertNil(ChatReadToggle.forPin(ConvoPin(convoID: "a", label: "Desk", missing: true), summary: summary("a")))
        XCTAssertNil(ChatReadToggle.forPin(ConvoPin(convoID: "a", label: "Desk"), summary: nil))
        XCTAssertNil(ChatReadToggle.forPin(ConvoPin(convoID: "s", label: "Desk"), summary: summary("s", parent: "p")),
                     "a pinned sub-chat is never marked")
    }

    func testARowWithNothingUnreadOffersMarkAsUnread() throws {
        let toggle = try XCTUnwrap(ChatReadToggle.choice(for: [summary("a")]))
        XCTAssertEqual(toggle, .markUnread(["a"]))
        XCTAssertEqual(toggle.title, "Mark as Unread")
        XCTAssertEqual(toggle.systemImage, "envelope.badge")
    }

    func testAnUnreadRowOffersMarkAsRead() throws {
        // A marked row shows 1 and is unread too.
        let toggle = try XCTUnwrap(ChatReadToggle.choice(for: [summary("a", unread: 1)]))
        XCTAssertEqual(toggle, .markRead(["a"]))
        XCTAssertEqual(toggle.title, "Mark as Read")
        XCTAssertEqual(toggle.systemImage, "envelope.open")
    }

    func testASelectionWithAnyUnreadReadsJustThoseAndOtherwiseMarksAll() {
        XCTAssertEqual(ChatReadToggle.choice(for: [summary("a"), summary("b", unread: 3), summary("c", unread: 1)]),
                       .markRead(["b", "c"]))
        XCTAssertEqual(ChatReadToggle.choice(for: [summary("a"), summary("b")]), .markUnread(["a", "b"]))
    }

    func testSubChatsAreNeverOffered() {
        XCTAssertNil(ChatReadToggle.choice(for: [summary("p:sub:x", parent: "p")]))
        XCTAssertNil(ChatReadToggle.choice(for: []))
        XCTAssertEqual(ChatReadToggle.choice(for: [summary("p"), summary("p:sub:x", unread: 2, parent: "p")]),
                       .markUnread(["p"]))
    }

    func testPerformCallsTheMatchingService() async {
        let chat = RecordingChat()
        await ChatReadToggle.markUnread(["a"]).perform(on: chat)
        await ChatReadToggle.markRead(["b"]).perform(on: chat)
        let calls = await chat.calls
        XCTAssertEqual(calls.map(\.0), ["unread", "read"])
        XCTAssertEqual(calls.map(\.1), [["a"], ["b"]])
    }
}
