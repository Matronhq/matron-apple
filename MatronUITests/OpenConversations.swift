import XCTest

extension XCUIApplication {
    /// Opens the conversation list, which lives under More: More, then
    /// its Conversations row. A More page already on show is backed out of
    /// first.
    func openConversations(file: StaticString = #filePath, line: UInt = #line) {
        let more = tabBars.buttons["More"]
        XCTAssertTrue(more.waitForExistence(timeout: 20), "the app never showed its tabs", file: file, line: line)
        more.tap()
        let back = buttons["more.back"]
        if back.waitForExistence(timeout: 2) { back.tap() }
        let row = buttons["more.conversations"]
        XCTAssertTrue(row.waitForExistence(timeout: 10), "no Conversations row in More", file: file, line: line)
        row.tap()
    }
}
