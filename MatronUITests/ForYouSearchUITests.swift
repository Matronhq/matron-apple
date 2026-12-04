import XCTest

/// The For you search on iPhone: closing it closes it and shows the whole
/// list again, it opens again afterwards, and dragging the list puts the
/// keyboard away for good. Runs against the local rig seeded with
/// `seed-foryou.mjs` (see rig/README.md); skips when the rig isn't running.
///
/// On iOS 26 the search starts as a magnifier in the header with a close
/// button once open; on other systems the field sits under the title with
/// a Cancel button.
final class ForYouSearchUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        guard let url = URL(string: "http://127.0.0.1:9810/snapshot"), (try? Data(contentsOf: url)) != nil else {
            throw XCTSkip("rig not running (127.0.0.1:9810)")
        }
        app = XCUIApplication()
        app.launch()
        let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.buttons["Allow"]
        if allow.waitForExistence(timeout: 3) { allow.tap() }
        let tab = app.tabBars.buttons["For you"]
        XCTAssertTrue(tab.waitForExistence(timeout: 15))
        tab.tap()
        XCTAssertTrue(rows.firstMatch.waitForExistence(timeout: 30), "no seeded For you items")
    }

    private var keyboard: XCUIElement { app.keyboards.firstMatch }
    private var field: XCUIElement { app.searchFields["Search For you"] }
    private var navBar: XCUIElement { app.navigationBars["For you"] }
    private var rows: XCUIElementQuery {
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Question'"))
    }
    /// The iOS 26 close button ("Close") or the field's Cancel.
    private var closeButton: XCUIElement {
        navBar.buttons.matching(NSPredicate(format: "label ==[c] 'close' OR label == 'Cancel'")).firstMatch
    }

    private func shot(_ name: String) {
        let s = XCTAttachment(screenshot: app.screenshot())
        s.name = name
        s.lifetime = .keepAlways
        add(s)
    }

    private func openSearch(file: StaticString = #filePath, line: UInt = #line) {
        if !field.exists {
            let magnifier = navBar.buttons["Search"]
            XCTAssertTrue(magnifier.waitForExistence(timeout: 5), "no search button", file: file, line: line)
            magnifier.tap()
        }
        XCTAssertTrue(field.waitForExistence(timeout: 5), "the search field did not open", file: file, line: line)
        if !keyboard.exists { field.tap() }
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5), "no keyboard", file: file, line: line)
    }

    private func expectNoKeyboard(_ step: String, file: StaticString = #filePath, line: UInt = #line) {
        let gone = expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: keyboard)
        wait(for: [gone], timeout: 5)
        // And it stays away.
        sleep(2)
        XCTAssertFalse(keyboard.exists, "the keyboard came back \(step)", file: file, line: line)
    }

    func test_closingTheSearchShowsTheWholeListAndItOpensAgain() {
        openSearch()
        field.typeText("zzzz-nothing")
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'No Results'")).firstMatch
                        .waitForExistence(timeout: 5))
        shot("searching")
        closeButton.tap()
        expectNoKeyboard("after closing the search")
        XCTAssertTrue(rows.firstMatch.waitForExistence(timeout: 5), "the list is still filtered after closing")
        shot("closed")

        // It opens again, as a working field.
        openSearch()
        shot("opened again")
        closeButton.tap()
        expectNoKeyboard("after closing the search again")

        // Away and back: nothing opens by itself.
        app.tabBars.buttons["Conversations"].tap()
        app.tabBars.buttons["For you"].tap()
        XCTAssertTrue(rows.firstMatch.waitForExistence(timeout: 5))
        expectNoKeyboard("on coming back to For you")
        shot("back")
    }

    func test_draggingTheListPutsTheKeyboardAway() {
        openSearch()
        field.typeText("Decide")
        XCTAssertTrue(rows.firstMatch.waitForExistence(timeout: 5))
        // The simulator's keyboard now and then drops and comes back just
        // after typing; start from a settled, visible keyboard.
        sleep(2)
        if !keyboard.exists { field.tap() }
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
        // Drag the list up from its top rows, clear of the keyboard.
        let start = app.collectionViews.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -150)))
        expectNoKeyboard("after dragging the list")
        shot("dragged")

        // The tab bar is reachable again; away and back keeps it away.
        app.tabBars.buttons["Conversations"].tap()
        XCTAssertTrue(app.tabBars.buttons["Conversations"].isSelected)
        app.tabBars.buttons["For you"].tap()
        expectNoKeyboard("on coming back to For you")
    }
}
