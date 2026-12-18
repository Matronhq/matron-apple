#if os(macOS) && DEBUG
import XCTest
import AppKit
import SwiftUI
import MatronDesignSystem
import MatronJournal
import MatronModels
import MatronStorage
@testable import MatronViewModels
@testable import MatronMac

/// The tasks pane beside a chat in a large window, with an item open, after
/// its divider is dragged as far towards the chat as it goes. The pane is
/// outlined in red. For a pull request's screenshots; skipped unless
/// `TASKS_PANE_SHOTS` names a folder (`TEST_RUNNER_TASKS_PANE_SHOTS` under
/// `xcodebuild test`). Made-up content only.
@MainActor
final class MacTasksPaneWidthRenderHarness: XCTestCase {
    static let windowSize = NSSize(width: 1680, height: 1000)
    static let shareKey = "macTasksPaneWidthShare"

    func test_writeRenders() async throws {
        let path = ProcessInfo.processInfo.environment["TASKS_PANE_SHOTS"] ?? ""
        try XCTSkipIf(path.isEmpty, "set TASKS_PANE_SHOTS to a folder")
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        let saved = UserDefaults.standard.object(forKey: Self.shareKey)
        defer { UserDefaults.standard.set(saved, forKey: Self.shareKey) }
        UserDefaults.standard.removeObject(forKey: Self.shareKey)

        var dragged: CGFloat = 0
        try await withWindow { window in
            for split in MacNarrowWindowLayoutTests.allSubviews(of: window.contentView!).compactMap({ $0 as? NSSplitView }) {
                print("TASKSPANE split \(split.bounds.size) vertical \(split.isVertical) \(split.arrangedSubviews.map(\.frame.width))")
            }
            let split = try XCTUnwrap(Self.paneSplit(in: window), "the chat and tasks pane split")
            // A real drag, as mouse events through the app: down on the
            // divider, two drags to the left, up.
            let opened = split.arrangedSubviews[1].frame.width
            let dividerX = split.arrangedSubviews[0].frame.maxX + split.dividerThickness / 2
            let y = split.bounds.midY
            let start = split.convert(CGPoint(x: dividerX, y: y), to: nil)
            let end = split.convert(CGPoint(x: 0, y: y), to: nil)
            let middle = CGPoint(x: (start.x + end.x) / 2, y: start.y)
            func post(_ steps: [(NSEvent.EventType, CGPoint)]) throws {
                for (type, point) in steps {
                    let event = try XCTUnwrap(NSEvent.mouseEvent(
                        with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                        windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                        pressure: type == .leftMouseUp ? 0 : 1))
                    NSApp.postEvent(event, atStart: false)
                }
            }
            // A click on the divider that moves nothing remembers nothing.
            try post([(.leftMouseDown, start), (.leftMouseUp, start)])
            await MacNarrowWindowLayoutTests.spin(1)
            XCTAssertNil(UserDefaults.standard.object(forKey: Self.shareKey), "a click is not a drag")
            // Nor does a drag that comes back to where it started.
            try post([(.leftMouseDown, start), (.leftMouseDragged, middle), (.leftMouseDragged, start), (.leftMouseUp, start)])
            await MacNarrowWindowLayoutTests.spin(1)
            XCTAssertNil(UserDefaults.standard.object(forKey: Self.shareKey), "a drag back to the start moves nothing")
            try post([(.leftMouseDown, start), (.leftMouseDragged, middle), (.leftMouseDragged, end), (.leftMouseUp, end)])
            await MacNarrowWindowLayoutTests.spin(1.5)
            dragged = split.arrangedSubviews[1].frame.width
            print("TASKSPANE opened at \(opened), mouse drag gave \(dragged), share \(String(describing: UserDefaults.standard.object(forKey: Self.shareKey)))")
            XCTAssertGreaterThan(dragged, opened + 100, "the mouse drag moved the divider")
            XCTAssertNotNil(UserDefaults.standard.object(forKey: Self.shareKey), "the drag was remembered")
            print("TASKSPANE dragged pane width \(dragged) of \(split.bounds.width)")
            try XCTUnwrap(Self.capture(window, outlining: split.arrangedSubviews[1]))
                .write(to: URL(fileURLWithPath: "\(path)/dragged.png"))
            // A window resize is not a drag: what is remembered stays put.
            let remembered = UserDefaults.standard.object(forKey: Self.shareKey) as? Double
            window.setContentSize(NSSize(width: 1300, height: Self.windowSize.height))
            await MacNarrowWindowLayoutTests.spin(1)
            window.setContentSize(Self.windowSize)
            await MacNarrowWindowLayoutTests.spin(1)
            XCTAssertEqual(UserDefaults.standard.object(forKey: Self.shareKey) as? Double, remembered)
            print("TASKSPANE after window resize \(split.arrangedSubviews[1].frame.width)")
            XCTAssertEqual(split.arrangedSubviews[1].frame.width, dragged, accuracy: 2)
        }
        // A new window, as after a relaunch: the pane opens where it was left.
        try await withWindow { window in
            let split = try XCTUnwrap(Self.paneSplit(in: window))
            let reopened = split.arrangedSubviews[1].frame.width
            print("TASKSPANE reopened pane width \(reopened)")
            XCTAssertEqual(reopened, dragged, accuracy: 2, "the pane reopens at the width it was dragged to")
            try XCTUnwrap(Self.capture(window, outlining: split.arrangedSubviews[1]))
                .write(to: URL(fileURLWithPath: "\(path)/reopened.png"))
        }
    }

    // MARK: Capture

    /// The pane split: the innermost split view, whose second child is
    /// the tasks pane.
    private static func paneSplit(in window: NSWindow) -> NSSplitView? {
        MacNarrowWindowLayoutTests.allSubviews(of: window.contentView!)
            .compactMap { $0 as? NSSplitView }
            .last { $0.isVertical && $0.arrangedSubviews.count == 2 }
    }

    private static func capture(_ window: NSWindow, outlining pane: NSView) -> Data? {
        guard let data = MacNarrowWindowLayoutTests.capture(window), let page = NSImage(data: data),
              let frameView = window.contentView?.superview else { return nil }
        var rect = pane.convert(pane.bounds, to: frameView)
        if frameView.isFlipped { rect.origin.y = frameView.bounds.height - rect.maxY }
        let out = NSImage(size: page.size)
        out.lockFocus()
        page.draw(in: NSRect(origin: .zero, size: page.size))
        NSColor.systemRed.setStroke()
        let outline = NSBezierPath(rect: rect.insetBy(dx: 3, dy: 3))
        outline.lineWidth = 6
        outline.stroke()
        out.unlockFocus()
        guard let tiff = out.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) else { return nil }
        return rep.representation(using: .png, properties: [:])
    }

    // MARK: Window

    /// A window AppKit never fits to its screen, so a CI runner's small
    /// screen still gets a full-screen-sized window.
    private final class UnconstrainedWindow: NSWindow {
        override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
    }

    private func withWindow(_ body: (NSWindow) async throws -> Void) async throws {
        let userID = "taskspane-\(UUID().uuidString.prefix(8))"
        let session = UserSession(userID: userID, deviceID: "taskspane-device",
                                  homeserverURL: URL(string: "https://journal.invalid")!, accessToken: "taskspane")
        let deps = AppDependencies()
        let store = deps.journalStore(for: session)
        let wasVisible = MacDrawnCellView.isWindowVisible
        MacDrawnCellView.isWindowVisible = { _ in true }
        defer {
            MacDrawnCellView.isWindowVisible = wasVisible
            let file = deps.journalStoreURL(for: session)
            for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: file.path + suffix) }
        }
        try Self.seed(store, ownSender: "user:\(userID)")
        let window = UnconstrainedWindow(contentRect: NSRect(origin: CGPoint(x: 20, y: 20), size: Self.windowSize),
                              styleMask: [.titled, .resizable, .closable, .miniaturizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        let root = MacChatListView(viewModel: ChatListViewModel(chat: deps.chatService(for: session), gate: .shared))
            .frame(minWidth: 800, minHeight: 600)
            .environment(\.appDependencies, deps)
            .environment(\.currentSession, session)
        window.contentViewController = NSHostingController(rootView: root)
        window.makeKeyAndOrderFront(nil)
        // Set after ordering front, which fits a window to its screen: a CI
        // runner's screen is smaller than the full-screen window drawn here.
        window.setFrame(window.frameRect(forContentRect: NSRect(origin: CGPoint(x: 0, y: 0), size: Self.windowSize)),
                        display: true)
        defer { window.close() }
        await MacNarrowWindowLayoutTests.spin(2)
        NotificationCenter.default.post(name: .matronPerfOpenChatPane, object: ["c-1", "it-0"])
        await MacNarrowWindowLayoutTests.spin(3)
        print("TASKSPANE window \(window.frame.size)")
        // As a capture of a window that is not key, and with the sidebar's
        // selected row drawn plain: its selection material renders black
        // off screen.
        window.makeFirstResponder(nil)
        for table in MacNarrowWindowLayoutTests.allSubviews(of: window.contentView!).compactMap({ $0 as? NSTableView }) {
            table.enumerateAvailableRowViews { rowView, _ in
                rowView.isEmphasized = false
                rowView.isSelected = false
                for cell in rowView.subviews.compactMap({ $0 as? NSTableCellView }) {
                    cell.backgroundStyle = .normal
                    cell.needsDisplay = true
                }
            }
        }
        await MacNarrowWindowLayoutTests.spin(0.5)
        try await body(window)
    }

    private static func seed(_ store: JournalStore, ownSender: String) throws {
        let now = Date()
        let ts = Int64(now.timeIntervalSince1970 * 1000)
        try store.applyColdSnapshot([
            ConvoSummaryDTO(id: "c-1", title: "Release checklist", sessionState: "idle",
                            lastSeq: 0, snippet: "", createdAt: ts - 86_400_000, lastTS: ts),
            ConvoSummaryDTO(id: "c-2", title: "Help centre articles", sessionState: "idle",
                            lastSeq: 0, snippet: "", createdAt: ts - 86_400_000, lastTS: ts - 3_600_000),
            ConvoSummaryDTO(id: "c-3", title: "Settings icon", sessionState: "idle",
                            lastSeq: 0, snippet: "", createdAt: ts - 86_400_000, lastTS: ts - 7_200_000),
        ], headSeq: 0)
        let lines = [
            (false, "I've gone through the release checklist. Two things need you before the build goes out."),
            (true, "Thanks. What are they?"),
            (false, "First, the onboarding copy: I've filed it as a question with the two versions side by side."),
            (false, "Second, the settings icon colour. I picked the brand blue and recorded it as a decision; say if you'd rather have grey."),
            (true, "Blue is fine. I'll read the copy question now."),
        ]
        var seq: Int64 = 0
        let events = lines.enumerated().map { n, line -> JournalEvent in
            seq += 1
            let payload = ["body": line.1]
            return JournalEvent(seq: seq, convoID: "c-1", ts: now.addingTimeInterval(Double(n - lines.count) * 60),
                                sender: line.0 ? ownSender : "agent:box-a", type: JournalEventType.text,
                                payloadData: (try? JSONSerialization.data(withJSONObject: payload)) ?? Data())
        }
        _ = try store.applyJournalBatch(events)
        try store.upsertItems([
            TrackerItem(id: "it-0", num: 4_200, kind: .question, awaiting: .user, rank: 0,
                        title: "Onboarding copy: which welcome text ships?",
                        body: """
                            The welcome screen needs one of these two texts before the release.

                            **Version A (current):** "Welcome! Sign in to see your chats, tasks and decisions in one place. \
                            Everything you start on one device carries on from another."

                            **Version B (shorter):** "Your chats, tasks and decisions, on every device."

                            Version B fits on one line on the smallest phone screen and reads faster; version A explains \
                            more for someone who has never used the app. I recommend **B**, with A's second sentence moved \
                            to the help article.
                            """,
                        originConvoID: "c-1", createdAt: now.addingTimeInterval(-3_600), updatedAt: now.addingTimeInterval(-60),
                        actions: ["Version A", "Version B"]),
            TrackerItem(id: "it-1", num: 4_201, kind: .decision, rank: 1024,
                        title: "Settings icon uses the brand blue", originConvoID: "c-1",
                        createdAt: now.addingTimeInterval(-1_800), updatedAt: now.addingTimeInterval(-1_800)),
        ])
        try store.replaceComments(itemID: "it-0", [
            TrackerComment(id: "cm-1", itemID: "it-0", author: .agent,
                           body: "Both versions are checked against the style guide: plain words, no jargon, under 120 characters for B.",
                           createdAt: now.addingTimeInterval(-600)),
        ])
    }
}
#endif
