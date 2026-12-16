import XCTest

/// Marketing/App Store screenshot harness — NOT a correctness test.
///
/// Drives the real app against a seeded local matron-journal (see the
/// screenshot rig in /tmp/matron-demo: local server on 127.0.0.1:9810, demo
/// account, scripted conversations) and writes full-resolution PNGs to
/// `SCREENSHOT_DIR` (falls back to /tmp/matron-screenshots). Skips itself
/// when the rig isn't running so a normal full-scheme test run is unaffected.
final class MarketingScreenshots: XCTestCase {
    private var outputDir: URL {
        let path = ProcessInfo.processInfo.environment["SCREENSHOT_DIR"]
            ?? "/tmp/matron-screenshots"
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    private func save(_ name: String) throws {
        let png = XCUIScreen.main.screenshot().pngRepresentation
        try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
        try png.write(to: outputDir.appendingPathComponent("\(name).png"))
    }

    private func dismissNotificationAlert() {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let allow = springboard.alerts.buttons["Allow"]
        if allow.waitForExistence(timeout: 4) { allow.tap() }
    }

    func testCaptureScreenshots() throws {
        guard let url = URL(string: "http://127.0.0.1:9810/snapshot"),
              (try? Data(contentsOf: url)) != nil else {
            throw XCTSkip("screenshot rig not running (127.0.0.1:9810)")
        }

        let app = XCUIApplication()
        app.launch()
        dismissNotificationAlert()

        // Chat list — wait for the seeded conversations to sync in.
        let hero = row(app, "Fix the flaky upload test")
        XCTAssertTrue(hero.waitForExistence(timeout: 20), "chat list never showed seeded convo")
        sleep(2) // let the rest of the list + unread badges settle
        try save("ios-01-chat-list")

        // Hero chat — tool cards, diff, and the ask-user prompt.
        hero.tap()
        let prompt = app.staticTexts["Push the fix and open a PR?"]
        XCTAssertTrue(prompt.waitForExistence(timeout: 10), "hero chat never rendered prompt card")
        sleep(2) // scroll settle + session header populate
        try save("ios-02-agent-chat")

        // Back to the list, open the dark-mode convo for a diff-card shot.
        // The back control's identifier drifts across iOS releases; the
        // leading nav-bar button is stable.
        let back = app.navigationBars.buttons.firstMatch
        XCTAssertTrue(back.waitForExistence(timeout: 5), "no nav bar button to go back with")
        back.tap()
        let darkMode = row(app, "Dark mode for settings screen")
        XCTAssertTrue(darkMode.waitForExistence(timeout: 10))
        darkMode.tap()
        let diff = app.staticTexts["SettingsView.swift"]
        XCTAssertTrue(diff.waitForExistence(timeout: 10), "dark-mode chat never rendered diff card")
        sleep(2)
        try save("ios-03-diff-chat")
    }

    /// New Chat flow — needs the rig's responder.mjs running (two connected
    /// agents answering `recent_folders`).
    func testCaptureNewChatFlow() throws {
        let app = try launchAgainstRig()

        XCTAssertTrue(row(app, "Fix the flaky upload test").waitForExistence(timeout: 20))
        app.buttons["New chat"].tap()
        let agentRow = app.staticTexts["homelab"]
        XCTAssertTrue(agentRow.waitForExistence(timeout: 10), "agent picker never listed homelab")
        sleep(1)
        try save("ios-04-new-chat-agents")

        app.staticTexts["mac-studio"].tap()
        let folder = app.staticTexts["~/dev/api-server"]
        XCTAssertTrue(folder.waitForExistence(timeout: 10), "recent_folders answer never rendered")
        sleep(1)
        try save("ios-05-new-chat-folders")
    }

    /// Session-status sheet — model, context gauge, usage bars.
    func testCaptureSessionStatus() throws {
        let app = try launchAgainstRig()

        let hero = row(app, "Fix the flaky upload test")
        XCTAssertTrue(hero.waitForExistence(timeout: 20))
        hero.tap()
        let more = app.buttons["chat.more"]
        XCTAssertTrue(more.waitForExistence(timeout: 10))
        sleep(2) // let the status frame replay on viewing
        more.tap()
        let info = app.buttons["Session info"]
        XCTAssertTrue(info.waitForExistence(timeout: 5))
        info.tap()
        let model = app.staticTexts["claude-fable-5"]
        XCTAssertTrue(model.waitForExistence(timeout: 10), "status sheet never showed model")
        sleep(1)
        try save("ios-06-session-status")
    }

    /// Parent chat with a running subagent — the sub-chat strip.
    func testCaptureSubChat() throws {
        let app = try launchAgainstRig()

        let parent = row(app, "Refactor auth middleware")
        XCTAssertTrue(parent.waitForExistence(timeout: 20))
        parent.tap()
        let child = app.staticTexts["Explore: auth call sites"]
        XCTAssertTrue(child.waitForExistence(timeout: 10), "sub-chat strip never appeared")
        sleep(2)
        try save("ios-07-subchat")
    }

    /// Agent-to-agent pairing — the consent card the invite parks in the
    /// room conversation (rig: seed.mjs sends a real `agent_invite`).
    func testCaptureAgentPairing() throws {
        let app = try launchAgainstRig()

        let room = row(app, "homelab")
        XCTAssertTrue(room.waitForExistence(timeout: 20), "pairing room never listed")
        room.tap()
        let headline = app.staticTexts.matching(
            NSPredicate(format: "label BEGINSWITH %@", "mac-studio wants to start a chat")
        ).firstMatch
        XCTAssertTrue(headline.waitForExistence(timeout: 10), "consent card never rendered")
        sleep(2)
        try save("ios-08-agent-pairing")
    }

    /// Fleet shots for the site's fleet section — needs the rig rebuilt
    /// with RIG_FLEET=1 (seed-fleet.mjs: projects, a mission, a For you
    /// question, the Coordinator's routines, memories).
    func testCaptureFleet() throws {
        let app = try launchAgainstRig()
        try requireFleetSeed(app)

        // Projects — this week's page, the Coordinator's card for each project.
        tab(app, "Projects")
        let checkout = app.staticTexts["New checkout"].firstMatch
        XCTAssertTrue(checkout.waitForExistence(timeout: 15), "projects never listed")
        sleep(3)
        try save("fleet-projects")

        // Mission page — status and milestones: the project's page, then its missions.
        checkout.tap()
        let missions = app.buttons["projects.summary.missions"]
        XCTAssertTrue(missions.waitForExistence(timeout: 10), "project page never opened")
        missions.tap()
        let mission = app.buttons.matching(
            NSPredicate(format: "label CONTAINS[c] %@", "one-page checkout")).firstMatch
        XCTAssertTrue(mission.waitForExistence(timeout: 10), "the project's missions never listed the mission")
        mission.tap()
        let status = app.staticTexts.matching(
            NSPredicate(format: "label BEGINSWITH %@", "Address form is finished")).firstMatch
        XCTAssertTrue(status.waitForExistence(timeout: 10), "mission page never showed its status")
        sleep(3)
        try save("fleet-mission")

        // For you — the question, its buttons and the two boxes' replies.
        tab(app, "For you")
        // The row's title starts with the kind's icon, so match on the words.
        let question = app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", "Address form is ready: merge it to staging?")).firstMatch
        XCTAssertTrue(question.waitForExistence(timeout: 10), "question never listed in For you")
        question.tap()
        sleep(3)
        try save("fleet-for-you")

        // Settings → Routines.
        tab(app, "Settings")
        let routines = app.buttons["settings.routines"]
        // The row sits below the fold on a phone.
        for _ in 0..<5 where !(routines.exists && routines.isHittable) { app.swipeUp() }
        XCTAssertTrue(routines.waitForExistence(timeout: 10), "no Routines row in Settings")
        routines.tap()
        XCTAssertTrue(app.staticTexts["Daily sweep"].waitForExistence(timeout: 10), "routines never loaded")
        sleep(2)
        try save("fleet-routines")

        // Projects → Memories.
        tab(app, "Projects")
        let memories = app.buttons["missions.memories"]
        XCTAssertTrue(memories.waitForExistence(timeout: 10), "no Memories button on Projects")
        memories.tap()
        XCTAssertTrue(app.staticTexts["tests-before-merge"].waitForExistence(timeout: 10), "memories never loaded")
        sleep(2)
        try save("fleet-memories")

        // Coordinator — the overnight round in its own conversation.
        tab(app, "Coordinator")
        // Timeline bubbles are text views: match their value.
        let approval = app.textViews.matching(
            NSPredicate(format: "value CONTAINS %@", "follows your box rules")).firstMatch
        XCTAssertTrue(approval.waitForExistence(timeout: 10), "Coordinator chat never showed the round")
        sleep(3)
        try save("fleet-coordinator")
    }

    /// The Coordinator handing work to a session — needs the rig rebuilt
    /// with RIG_FLEET=1 RIG_FLEET_COORDINATOR=dispatch.
    func testCaptureFleetDispatch() throws {
        let app = try launchAgainstRig()
        try requireFleetSeed(app)
        tab(app, "Coordinator")
        let running = app.textViews.matching(
            NSPredicate(format: "value CONTAINS %@", "wiring up the payment sheet")).firstMatch
        guard running.waitForExistence(timeout: 10) else {
            throw XCTSkip("no hand-off in the Coordinator chat: rebuild the rig with RIG_FLEET_COORDINATOR=dispatch")
        }
        sleep(3)
        try save("fleet-dispatch")
    }

    /// The fleet tests need the rig rebuilt with RIG_FLEET=1; against the
    /// default seed they skip rather than fail. The fleet's checkout chat is
    /// the sign it ran.
    private func requireFleetSeed(_ app: XCUIApplication) throws {
        XCTAssertTrue(app.tabBars.buttons["More"].waitForExistence(timeout: 20), "the app never showed its tabs")
        tab(app, "Conversations")
        guard row(app, "Ship the one-page checkout").waitForExistence(timeout: 10) else {
            throw XCTSkip("fleet seed not loaded: rebuild the rig with RIG_FLEET=1")
        }
    }

    /// Opens a tab, or a page of the More tab (Conversations, Settings).
    /// Pushed pages hide the tab bar, so it pops back until the bar shows.
    private func tab(_ app: XCUIApplication, _ name: String) {
        let morePage = ["Conversations": "more.conversations", "Settings": "more.settings"][name]
        let barButton = app.tabBars.buttons[morePage == nil ? name : "More"]
        for _ in 0..<4 where !barButton.exists {
            app.navigationBars.buttons.firstMatch.tap()
            sleep(1)
        }
        barButton.tap()
        guard let morePage else { return }
        // A More page shows in the list's place, with its own way back.
        let back = app.buttons["more.back"]
        if back.waitForExistence(timeout: 2) { back.tap() }
        let row = app.buttons[morePage]
        XCTAssertTrue(row.waitForExistence(timeout: 10), "no \(name) row in More")
        row.tap()
    }

    /// Debug helper — dumps the element tree so selector drift can be read
    /// instead of guessed. Not part of the capture set.
    func testDumpHierarchy() throws {
        let app = try launchAgainstRig()
        sleep(8)
        let dump = app.debugDescription
        // Unlike the capture path, save() isn't involved here, so nothing
        // has created outputDir yet — and String.write does not create
        // parent directories. Without this the dump fails on a fresh boot,
        // which is exactly when you need it.
        try FileManager.default.createDirectory(
            at: outputDir, withIntermediateDirectories: true)
        try dump.write(
            to: outputDir.appendingPathComponent("hierarchy.txt"),
            atomically: true, encoding: .utf8)
    }

    /// Chat-list rows prefix the title with the box tag letter ('M Fix the
    /// flaky upload test'), so title lookups match by suffix.
    private func row(_ app: XCUIApplication, _ title: String) -> XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "label ENDSWITH %@", title)).firstMatch
    }

    private func launchAgainstRig() throws -> XCUIApplication {
        guard let url = URL(string: "http://127.0.0.1:9810/snapshot"),
              (try? Data(contentsOf: url)) != nil else {
            throw XCTSkip("screenshot rig not running (127.0.0.1:9810)")
        }
        let app = XCUIApplication()
        app.launch()
        dismissNotificationAlert()
        return app
    }
}
