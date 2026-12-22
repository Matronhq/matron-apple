import XCTest
import MatronModels
@testable import MatronJournal

/// Recommended action: the button an agent would pick on an item or a
/// follow-up comment (`recommended_action`), and its one-line reason
/// (`recommended_reason`). Older journals send neither; both read as none.
final class RecommendedActionTests: XCTestCase {
    func testItemDecodesTheRecommendationAndItsReason() throws {
        var json = ItemsAPITests.itemJSON
        json["actions"] = ["Merge", "Wait"]
        json["recommended_action"] = "Merge"
        json["recommended_reason"] = "CI is green and the review is done."
        let item = try XCTUnwrap(TrackerItem(json: json))
        XCTAssertEqual(item.recommendedAction, "Merge")
        XCTAssertEqual(item.recommendedReason, "CI is green and the review is done.")
    }

    func testMissingNullOrBlankFieldsReadAsNone() throws {
        var json = ItemsAPITests.itemJSON
        json["actions"] = ["Merge", "Wait"]
        XCTAssertNil(try XCTUnwrap(TrackerItem(json: json)).recommendedAction)
        json["recommended_action"] = NSNull()
        json["recommended_reason"] = NSNull()
        let nulls = try XCTUnwrap(TrackerItem(json: json))
        XCTAssertNil(nulls.recommendedAction)
        XCTAssertNil(nulls.recommendedReason)
        json["recommended_action"] = "  "
        XCTAssertNil(try XCTUnwrap(TrackerItem(json: json)).recommendedAction)
    }

    func testCommentDecodesTheRecommendation() throws {
        let json: [String: Any] = [
            "id": "ic_1", "item_id": "it_1", "author": "agent", "kind": "comment", "body": "Ship it?",
            "created_at": 1_000, "actions": ["Go", "Wait"],
            "recommended_action": "Wait", "recommended_reason": "The release is tomorrow.",
        ]
        let comment = try XCTUnwrap(TrackerComment(json: json))
        XCTAssertEqual(comment.recommendedAction, "Wait")
        XCTAssertEqual(comment.recommendedReason, "The release is tomorrow.")
    }

    func testAChoiceKeepsTheCommentsRecommendation() {
        let comment = TrackerComment(id: "ic_1", itemID: "it_1", author: .agent, body: "Ship it?",
                                     actions: ["Go", "Wait"], recommendedAction: "Go", recommendedReason: "Ready.")
        let chosen = comment.choosing("Wait")
        XCTAssertEqual(chosen.recommendedAction, "Go")
        XCTAssertEqual(chosen.recommendedReason, "Ready.")
    }

    func testStoreRoundTripsItemAndCommentRecommendations() throws {
        let store = try JournalStore(databaseURL: nil, ownSender: "user:alice")
        try store.upsertItems([
            TrackerItem(id: "it_1", num: 1, kind: .question, title: "Q", originConvoID: "c1",
                        actions: ["Merge", "Wait"], recommendedAction: "Merge", recommendedReason: "All green."),
            TrackerItem(id: "it_2", num: 2, kind: .question, title: "Q2", originConvoID: "c1", actions: ["A", "B"]),
        ])
        let first = try XCTUnwrap(try store.item(id: "it_1"))
        XCTAssertEqual(first.recommendedAction, "Merge")
        XCTAssertEqual(first.recommendedReason, "All green.")
        XCTAssertNil(try XCTUnwrap(try store.item(id: "it_2")).recommendedAction)

        // A comment whose only meta is the recommendation still keeps it.
        try store.replaceComments(itemID: "it_1", [
            TrackerComment(id: "ic_1", itemID: "it_1", author: .agent, body: "Now?",
                           createdAt: Date(timeIntervalSince1970: 1), recommendedAction: "Later"),
            TrackerComment(id: "ic_2", itemID: "it_1", author: .agent, body: "Ship?",
                           createdAt: Date(timeIntervalSince1970: 2),
                           actions: ["Go", "Wait"], recommendedAction: "Go", recommendedReason: "Ready."),
        ])
        let comments = try store.comments(itemID: "it_1")
        XCTAssertEqual(comments.map(\.recommendedAction), ["Later", "Go"])
        XCTAssertEqual(comments.map(\.recommendedReason), [nil, "Ready."])
    }
}
