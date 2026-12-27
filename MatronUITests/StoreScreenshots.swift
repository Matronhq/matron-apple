import XCTest

/// App Store screenshot harness — NOT a correctness test.
///
/// Drives the real app against the store rig (`MatronUITests/rig/store`: a
/// throwaway local matron-journal seeded with invented work for a demo user)
/// and writes full-resolution PNGs to `SCREENSHOT_DIR` (default
/// /tmp/shots-out), one per screen, plus a `.txt` of the visible
/// accessibility labels next to each so selector drift can be read instead
/// of guessed. Skips itself when the rig isn't running, so a normal
/// full-scheme test run is unaffected. `RIG_PORT` (as `TEST_RUNNER_RIG_PORT`)
/// points it at a rig on another port. Runs only with `STORE_SHOTS=1`
/// (as `TEST_RUNNER_STORE_SHOTS`). See `rig/store/README.md`.
///
///   TEST_RUNNER_STORE_SHOTS=1 xcodebuild test-without-building -project Matron.xcodeproj -scheme Matron \
///     -destination "id=$RIG_UDID" -derivedDataPath /tmp/matron-shots-dd \
///     -only-testing:MatronUITests/StoreScreenshots
final class StoreScreenshots: XCTestCase {
    var app: XCUIApplication!
    let env = ProcessInfo.processInfo.environment
    var out: String { env["SCREENSHOT_DIR"] ?? "/tmp/shots-out" }
    var port: String { env["RIG_PORT"] ?? "9810" }

    override func setUpWithError() throws {
        // Opt-in: other rigs answer on the same port, and these captures
        // expect the store rig's screens.
        guard env["STORE_SHOTS"] == "1" else {
            throw XCTSkip("store captures run only with STORE_SHOTS=1 (TEST_RUNNER_STORE_SHOTS=1)")
        }
        guard let url = URL(string: "http://127.0.0.1:\(port)/snapshot"),
              (try? Data(contentsOf: url)) != nil else {
            throw XCTSkip("store rig not running (127.0.0.1:\(port))")
        }
        continueAfterFailure = true
        try? FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
        app = XCUIApplication(); app.launch()
        let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.buttons["Allow"]
        if allow.waitForExistence(timeout: 3) { allow.tap() }
        XCTAssertTrue(app.tabBars.buttons["More"].waitForExistence(timeout: 20))
        wait(2)
        // Only ever photograph the seeded demo: a simulator still signed in
        // to a real journal must not end up in the listing pictures.
        continueAfterFailure = false
        app.tabBars.buttons["Projects"].tap()
        for title in ["Release 2.4", "Docs site refresh"] {
            XCTAssertTrue(app.staticTexts[title].firstMatch.waitForExistence(timeout: 15),
                          "not the store rig's demo journal (no \"\(title)\" project); run rig.sh on this simulator first")
        }
        continueAfterFailure = true
    }

    func wait(_ s: Double) { RunLoop.current.run(until: Date().addingTimeInterval(s)) }

    func shot(_ name: String) {
        wait(1.2)
        do {
            try XCUIScreen.main.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: "\(out)/\(name).png"))
        } catch {
            XCTFail("couldn't write \(name).png: \(error)")
        }
        let labels = app.descendants(matching: .any).matching(NSPredicate(format: "label != ''"))
            .allElementsBoundByIndex.prefix(60).map { "\($0.elementType.rawValue):\($0.label.prefix(40))" }
        try? labels.joined(separator: "\n").write(toFile: "\(out)/\(name).txt", atomically: true, encoding: .utf8)
    }

    func tab(_ n: String) { app.tabBars.buttons[n].tap(); wait(1.5) }

    /// Chat-list rows prefix the title with the box tag letter, so match by
    /// suffix. The list lives under More.
    func openChat(_ title: String) {
        app.openConversations(); wait(1.5)
        let row = app.staticTexts.matching(NSPredicate(format: "label ENDSWITH %@", title)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15), "no chat \(title)"); row.tap(); wait(2.5)
    }

    func text(_ s: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", s, s)).firstMatch
    }

    func test01Coordinator() { tab("Coordinator"); wait(2); shot("01-coordinator") }
    func test02LongChat() { openChat("Release checklist for 2.4"); shot("02-chat-pills-table") }
    func test03Projects() { tab("Projects"); wait(1.5); shot("03-projects") }
    func test04ProjectPage() {
        tab("Projects")
        // The first seeded project's card, found by its title.
        let card = app.staticTexts["Release 2.4"].firstMatch; XCTAssertTrue(card.waitForExistence(timeout: 8)); card.tap(); wait(2.5)
        shot("04-project-page"); app.swipeUp(); wait(1); shot("04b-project-page-lower")
        // The missions section sits below the roll-up; the row opens the mission page.
        let m = text("Ship release 2.4")
        if m.waitForExistence(timeout: 5) { m.tap(); wait(2.5); shot("04c-mission-page") }
    }
    func test05ItemThread() {
        tab("For you"); wait(1.5); shot("05a-for-you")
        let q = text("Which retry policy"); XCTAssertTrue(q.waitForExistence(timeout: 8)); q.tap(); wait(2.5)
        shot("05-item-thread")
    }
    func test06More() { tab("More"); wait(1.5); shot("06-more") }
    func test09SubChat() {
        openChat("Tidy up the sign-in code"); shot("09a-parent-with-strip")
        let b = app.buttons["Open subagent Find every sign-in call"]; XCTAssertTrue(b.waitForExistence(timeout: 8)); b.tap(); wait(2.5)
        shot("09-sub-chat")
    }
    func test10Conversations() { app.openConversations(); wait(2); shot("10a-conversations") }

    /// Debug helper — dumps the element tree. Not part of the capture set.
    func testDumpHierarchy() throws {
        wait(5)
        try app.debugDescription.write(toFile: "\(out)/hierarchy.txt", atomically: true, encoding: .utf8)
    }
}
