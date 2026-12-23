import XCTest
import MatronModels

/// Which items get the Set Up Approval Key button: the notice a box files
/// when it had to share a secret as a plain link.
final class ApprovalKeySetupNoticeTests: XCTestCase {
    private func item(state: ItemState = .open, kind: ItemKind = .notice, createdBy: ItemAuthor = .agent,
                      labels: [String] = ["approval-key-setup"], originConvoID: String = "c1",
                      contributor: Contributor? = nil) -> TrackerItem {
        TrackerItem(id: "it_1", num: 7, kind: kind, state: state, title: "A secret reached you as a browser link",
                    labels: labels, originConvoID: originConvoID, createdBy: createdBy, contributor: contributor)
    }

    func testTheBoxesNoticeCounts() {
        XCTAssertTrue(ApprovalKeySetupNotice.matches(item()))
    }

    func testAnythingElseDoesNot() {
        XCTAssertFalse(ApprovalKeySetupNotice.matches(item(state: .closed)), "already seen")
        XCTAssertFalse(ApprovalKeySetupNotice.matches(item(kind: .question)))
        XCTAssertFalse(ApprovalKeySetupNotice.matches(item(createdBy: .user)))
        XCTAssertFalse(ApprovalKeySetupNotice.matches(item(labels: ["secret-view"])))
        XCTAssertFalse(ApprovalKeySetupNotice.matches(item(originConvoID: "")), "an item another person shares")
        XCTAssertFalse(ApprovalKeySetupNotice.matches(item(contributor: Contributor(name: "bob"))))
    }
}
