import XCTest

/// A picture waiting in the composer opens full size when its thumbnail
/// is tapped: closing keeps it, Remove takes it out of the message. Runs
/// against the local rig's "Selection rig" conversation (rig/README.md
/// "Timeline rig"); skips when the rig isn't running.
final class ComposerAttachmentPreviewUITests: XCTestCase {
    private var app: XCUIApplication!

    private let rigBase = "http://127.0.0.1:\(ProcessInfo.processInfo.environment["RIG_PORT"] ?? "9810")"

    override func setUpWithError() throws {
        continueAfterFailure = false
        guard let url = URL(string: rigBase + "/snapshot"), (try? Data(contentsOf: url)) != nil else {
            throw XCTSkip("timeline rig not running (\(rigBase))")
        }
        app = XCUIApplication()
        app.launch()
        let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.buttons["Allow"]
        if allow.waitForExistence(timeout: 3) { allow.tap() }
    }

    private var thumbnail: XCUIElement { app.buttons["staged-attachment-preview"].firstMatch }
    private var removeChip: XCUIElement {
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Remove ")).firstMatch
    }
    private var closeViewer: XCUIElement { app.buttons["Close image preview"] }
    private var removeInViewer: XCUIElement { app.buttons["Remove attachment"] }

    private func capture(_ name: String) {
        sleep(1)
        let shot = app.screenshot()
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        guard let dir = ProcessInfo.processInfo.environment["SCREENSHOT_DIR"] else { return }
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try? shot.pngRepresentation.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name).png"))
    }

    /// A picture with detail too fine to read at thumbnail size, as a
    /// screenshot copied elsewhere would be.
    private func putPictureOnThePasteboard() {
        let size = CGSize(width: 900, height: 1200)
        let image = UIGraphicsImageRenderer(size: size).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            UIColor.systemIndigo.setFill()
            context.fill(CGRect(x: 0, y: 0, width: size.width, height: 140))
            let title: [NSAttributedString.Key: Any] = [.font: UIFont.boldSystemFont(ofSize: 54), .foregroundColor: UIColor.white]
            ("Order summary" as NSString).draw(at: CGPoint(x: 40, y: 38), withAttributes: title)
            let line: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 34), .foregroundColor: UIColor.darkGray]
            for (i, text) in ["Cover: hardback, matt", "Pages: 120", "Copies: 85", "Delivery: week of 14 June",
                              "Proof approved by: alice"].enumerated() {
                (text as NSString).draw(at: CGPoint(x: 40, y: 200 + CGFloat(i) * 70), withAttributes: line)
            }
            UIColor.systemTeal.setFill()
            context.fill(CGRect(x: 40, y: 620, width: 820, height: 500))
        }
        UIPasteboard.general.image = image
    }

    func test_aStagedPictureOpensFullSizeAndCanBeKeptOrRemoved() {
        app.openConversations()
        let row = app.staticTexts.matching(NSPredicate(format: "label ENDSWITH %@", "Selection rig")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 20), "no Selection rig chat")
        row.tap()
        let field = app.descendants(matching: .any)["composer.field"]
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        // A picture an earlier run left staged goes first.
        while removeChip.exists { removeChip.tap() }

        putPictureOnThePasteboard()
        field.tap()
        field.press(forDuration: 1.0)
        let paste = app.menuItems["Paste"]
        XCTAssertTrue(paste.waitForExistence(timeout: 5), "no Paste in the composer's menu")
        paste.tap()
        XCTAssertTrue(thumbnail.waitForExistence(timeout: 5), "the picture didn't join the message")
        capture("1-staged-thumbnail")

        // Tap the thumbnail: the picture opens full size.
        thumbnail.tap()
        XCTAssertTrue(closeViewer.waitForExistence(timeout: 5), "the thumbnail didn't open the picture")
        XCTAssertTrue(removeInViewer.exists, "no Remove in the viewer")
        capture("2-full-size")

        // Closing keeps it.
        closeViewer.tap()
        XCTAssertTrue(thumbnail.waitForExistence(timeout: 5), "closing the viewer lost the picture")
        XCTAssertFalse(closeViewer.exists)
        capture("3-closed-still-staged")

        // Remove in the viewer takes it out of the message.
        thumbnail.tap()
        XCTAssertTrue(removeInViewer.waitForExistence(timeout: 5))
        removeInViewer.tap()
        XCTAssertTrue(closeViewer.waitForNonExistence(timeout: 5), "Remove left the viewer open")
        XCTAssertFalse(thumbnail.exists, "Remove left the picture staged")
        capture("4-removed")
    }
}
