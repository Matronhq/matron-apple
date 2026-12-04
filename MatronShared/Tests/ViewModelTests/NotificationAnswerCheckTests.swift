import XCTest
import MatronModels
@testable import MatronViewModels

final class NotificationAnswerCheckTests: XCTestCase {
    private func item(actions: [String] = ["Ship", "Wait"], state: ItemState = .open, chosen: String? = nil,
                      stepUp: Bool = false, multiSelect: Bool = false, consentKind: String? = nil,
                      links: [TrackerLink] = []) -> TrackerItem {
        TrackerItem(id: "it_1", num: 7, kind: .question, state: state, title: "Ship it?", links: links,
                    originConvoID: "c-1", actions: actions, chosenAction: chosen, stepUp: stepUp,
                    consentKind: consentKind, multiSelect: multiSelect)
    }

    private func verdict(_ label: String, replyTo: String? = nil, _ item: TrackerItem,
                         comments: [TrackerComment] = []) -> NotificationAnswerCheck.Verdict {
        NotificationAnswerCheck.verdict(label: label, replyTo: replyTo, item: item, comments: comments)
    }

    func test_anOrdinaryQuestion_isAnswered() {
        XCTAssertEqual(verdict("Wait", item()), .send)
    }

    func test_aButtonTheItemNoLongerOffers_isNotSent() {
        XCTAssertEqual(verdict("Wait", item(chosen: "Ship")), .stale)
        XCTAssertEqual(verdict("Later", item()), .stale)
        XCTAssertEqual(verdict("Wait", item(state: .closed)), .stale)
    }

    func test_consentAsks_openInTheApp() {
        XCTAssertEqual(verdict("Approve", item(actions: ["Approve", "Deny"], consentKind: "spawn")), .openInApp)
        let mirror = item(actions: ["Accept", "Decline"],
                          links: [TrackerLink(url: "matron://consent/contact/ct_1", title: nil)])
        XCTAssertEqual(verdict("Accept", mirror), .openInApp)
    }

    func test_signedAndMultiSelectQuestions_openInTheApp() {
        XCTAssertEqual(verdict("Ship", item(stepUp: true)), .openInApp)
        XCTAssertEqual(verdict("Ship", item(multiSelect: true)), .openInApp)
    }

    func test_aFollowUpQuestion_isJudgedByItsOwnButtons() {
        let asked = TrackerComment(id: "ic_2", itemID: "it_1", author: .agent, body: "Which one?", actions: ["A", "B"])
        XCTAssertEqual(verdict("B", replyTo: "ic_2", item(actions: []), comments: [asked]), .send)
        XCTAssertEqual(verdict("C", replyTo: "ic_2", item(actions: []), comments: [asked]), .stale)
        XCTAssertEqual(verdict("B", replyTo: "ic_9", item(actions: []), comments: [asked]), .stale)
        let signed = TrackerComment(id: "ic_3", itemID: "it_1", author: .agent, body: "Sure?", actions: ["Yes"], stepUp: true)
        XCTAssertEqual(verdict("Yes", replyTo: "ic_3", item(actions: []), comments: [signed]), .openInApp)
        let many = TrackerComment(id: "ic_4", itemID: "it_1", author: .agent, body: "Pick", actions: ["A", "B"],
                                  multiSelect: true)
        XCTAssertEqual(verdict("A", replyTo: "ic_4", item(actions: []), comments: [many]), .openInApp)
        let answered = TrackerComment(id: "ic_5", itemID: "it_1", author: .agent, body: "Which?", actions: ["A", "B"],
                                      chosenAction: "A")
        XCTAssertEqual(verdict("B", replyTo: "ic_5", item(actions: []), comments: [answered]), .stale)
    }
}
