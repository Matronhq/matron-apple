import XCTest
import MatronEvents
import MatronModels
@testable import MatronDesignSystem

/// The thread's row list: what `ItemDetailView` draws, top to bottom, and
/// what a host that lays the rows out itself is given.
final class ItemThreadRowTests: XCTestCase {
    private func model(item: TrackerItem, comments: [TrackerComment] = [], pending: [ItemDetailView.PendingComment] = [],
                       consent: ItemSpawnConsent? = nil, actions: [String] = []) -> ItemDetailView.Model {
        .init(item: item, comments: comments, pending: pending, availableResolutions: [.done], isBusy: false,
              spawnConsent: consent, actions: actions)
    }

    private func item(body: String = "", labels: [String] = [], attachments: [TrackerAttachment] = [],
                      state: ItemState = .open) -> TrackerItem {
        TrackerItem(id: "it_1", num: 1, kind: .question, state: state, title: "A question", body: body, labels: labels,
                    attachments: attachments, originConvoID: "c1")
    }

    func test_aBareItem_isItsHeaderAndTheRule() {
        XCTAssertEqual(ItemDetailView.rows(for: model(item: item()), offersActions: true), [.header, .divider])
    }

    func test_rowsComeInReadingOrder() {
        let comments = [TrackerComment(id: "a", itemID: "it_1", author: .agent, body: "One"),
                        TrackerComment(id: "b", itemID: "it_1", author: .user, body: "Two")]
        let pending = [ItemDetailView.PendingComment(id: "p", body: "Three", attachmentCount: 0, attempts: 0, lastError: nil)]
        let rows = ItemDetailView.rows(for: model(item: item(body: "Body", labels: ["x"]), comments: comments,
                                                  pending: pending, actions: ["Go"]),
                                       offersActions: true)
        XCTAssertEqual(rows, [.header, .meta, .body, .actions, .divider, .comment("a"), .comment("b"), .pending("p")])
    }

    /// A secret request gets its Enter secret card above the body, only
    /// while it is open and only when the host can open the sheet.
    func test_aSecretRequest_getsItsCardUnderTheBody() {
        let secret = TrackerItem(id: "it_1", num: 1, kind: .question, title: "Secret needed: Deploy key",
                                 body: "An agent needs Deploy key.", labels: ["secret"],
                                 links: [TrackerLink(url: "https://viewer.example.com/l/AbCdEfGh1234", title: "Enter secret")],
                                 originConvoID: "c1")
        #if os(macOS)
        let meta: [ItemThreadRow] = [.meta]
        #else
        let meta: [ItemThreadRow] = []
        #endif
        XCTAssertEqual(ItemDetailView.rows(for: model(item: secret), offersActions: true, offersSecret: true),
                       [.header] + meta + [.secret, .body, .divider])
        XCTAssertFalse(ItemDetailView.rows(for: model(item: secret), offersActions: true).contains(.secret),
                       "no sheet to open: the link still opens the browser form")
        let answered = TrackerItem(id: "it_1", num: 1, kind: .question, state: .closed, title: "Secret needed: Deploy key",
                                   labels: ["secret"], links: secret.links, originConvoID: "c1")
        XCTAssertFalse(ItemDetailView.rows(for: model(item: answered), offersActions: true, offersSecret: true).contains(.secret))
        XCTAssertFalse(ItemDetailView.rows(for: model(item: item(body: "Body")), offersActions: true, offersSecret: true).contains(.secret))
    }

    /// A shared secret's View card gets its View secret card, and never
    /// its ordinary View button: that tap would go to the journal.
    func test_aViewCard_getsItsCardAndNoActionButtons() {
        let card = TrackerItem(id: "it_1", num: 1, kind: .question, title: "🔐 View secret: Deploy key",
                               body: "An agent shared it.", labels: ["secret-view"],
                               links: [TrackerLink(url: "https://viewer.example.com/sensitive?token=x", title: "View secret")],
                               originConvoID: "c1", actions: ["View"], stepUp: true,
                               subject: ["op": "view_secret", "box": "box-a", "secret": "s1"])
        #if os(macOS)
        let meta: [ItemThreadRow] = [.meta]
        #else
        let meta: [ItemThreadRow] = []
        #endif
        XCTAssertEqual(ItemDetailView.rows(for: model(item: card, actions: ["View"]), offersActions: true, offersSecretView: true),
                       [.header] + meta + [.secret, .body, .divider])
        XCTAssertEqual(ItemDetailView.rows(for: model(item: card, actions: ["View"]), offersActions: true),
                       [.header] + meta + [.body, .divider], "no sheet to open, and still no View button")
    }

    /// A box's "secret reached you as a browser link" notice gets the Set Up
    /// Approval Key button above its body, when the host can open the keys
    /// screen; its Seen button stays.
    func testTheApprovalKeyNoticeGetsItsButton() {
        let notice = TrackerItem(id: "it_1", num: 1, kind: .notice, title: "A secret reached you as a browser link",
                                 body: "box-a shared it as a plain link.", labels: ["approval-key-setup"],
                                 originConvoID: "c1", actions: ["Seen"])
        #if os(macOS)
        let meta: [ItemThreadRow] = [.meta]
        #else
        let meta: [ItemThreadRow] = []
        #endif
        let offered = ItemDetailView.rows(for: model(item: notice, actions: ["Seen"]), offersActions: true,
                                          offersApprovalKeySetup: true)
        XCTAssertEqual(Array(offered.prefix(meta.count + 3)), [.header] + meta + [.secret, .body])
        XCTAssertFalse(ItemDetailView.rows(for: model(item: notice, actions: ["Seen"]), offersActions: true).contains(.secret))
    }

    /// The working indicator is the last row, under replies still sending.
    func test_theWorkingRow_closesTheThread_whileTheAgentIsBusy() {
        let pending = [ItemDetailView.PendingComment(id: "p", body: "Three", attachmentCount: 0, attempts: 0, lastError: nil)]
        var busy = model(item: item(), pending: pending)
        XCTAssertFalse(ItemDetailView.rows(for: busy, offersActions: true).contains(.working))
        busy.working = .starting
        XCTAssertEqual(ItemDetailView.rows(for: busy, offersActions: true), [.header, .divider, .pending("p"), .working])
        XCTAssertEqual(ItemWorkingIndicator.starting.label, "Starting…")
        XCTAssertEqual(ItemWorkingIndicator.working.label, "Working…")
    }

    /// The indicator appearing keeps a reader at the tail there, and never
    /// moves anyone else: not a reader who scrolled up, and not an unread
    /// thread whose opening load brings the indicator with it.
    func test_theWorkingRowAppearing_followsOnlyAReaderSettledAtTheTail() {
        func follows(appeared: Bool = true, startsAtBottom: Bool = false, placed: Bool = true, atBottom: Bool = true,
                     wasLoaded: Bool = true) -> Bool {
            ItemDetailView.shouldFollowWorking(appeared: appeared, startsAtBottom: startsAtBottom, placed: placed,
                                               atBottom: atBottom, wasLoaded: wasLoaded)
        }
        XCTAssertTrue(follows())
        XCTAssertFalse(follows(appeared: false))
        XCTAssertFalse(follows(placed: false))
        XCTAssertFalse(follows(atBottom: false))
        XCTAssertFalse(follows(wasLoaded: false), "it arrived with the opening load")
        XCTAssertTrue(follows(startsAtBottom: true, wasLoaded: false), "a reader who asked for the tail follows it through the load")
    }

    func test_theBodyRow_isThereForAttachmentsAlone() {
        let attachment = TrackerAttachment(blobRef: "b", mime: "image/png", name: "shot.png", size: 1)
        XCTAssertTrue(ItemDetailView.rows(for: model(item: item(attachments: [attachment])), offersActions: false)
            .contains(.body))
    }

    /// Buttons wired to nothing are not drawn, and a closed item offers none.
    func test_theActionsRow_needsAHandlerAndAnOpenItem() {
        XCTAssertFalse(ItemDetailView.rows(for: model(item: item(), actions: ["Go"]), offersActions: false).contains(.actions))
        XCTAssertFalse(ItemDetailView.rows(for: model(item: item(state: .closed), actions: ["Go"]), offersActions: true)
            .contains(.actions))
        XCTAssertFalse(ItemDetailView.rows(for: model(item: item()), offersActions: true).contains(.actions))
    }

    func test_rowIDs_areUnique_evenWhenACommentIsNamedLikeAFixedRow() {
        let comments = [TrackerComment(id: "header", itemID: "it_1", author: .agent, body: "One"),
                        TrackerComment(id: "p", itemID: "it_1", author: .agent, body: "Two")]
        let pending = [ItemDetailView.PendingComment(id: "p", body: "Three", attachmentCount: 0, attempts: 0, lastError: nil)]
        let ids = ItemDetailView.rows(for: model(item: item(), comments: comments, pending: pending), offersActions: false).map(\.id)
        XCTAssertEqual(Set(ids).count, ids.count)
    }
}
