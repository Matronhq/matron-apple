#if os(macOS)
import XCTest
import SwiftUI
import AppKit
@testable import MatronMac
import MatronChat
import MatronModels
import MatronViewModels

private final class StubTimeline: TimelineService, @unchecked Sendable {
    func items() -> AsyncThrowingStream<[TimelineItem], Error> { AsyncThrowingStream { _ in } }
    func sendText(_ body: String, inReplyTo: String?) async throws {}
    func sendButtonResponse(selectedValues: [String], inReplyTo promptEventID: String) async throws {}
    func sendImage(_ data: Data, filename: String, mimeType: String, caption: String?) async throws {}
    func sendFile(_ data: Data, filename: String, mimeType: String, caption: String?) async throws {}
    func paginateBackward(requestSize: UInt16) async throws -> Bool { false }
    func markAsRead() async throws {}
}

/// Records that a timeline VM subscribed — proof its view mounted.
private final class SubscribedTimeline: TimelineService, @unchecked Sendable {
    private(set) var subscribed = false
    func items() -> AsyncThrowingStream<[TimelineItem], Error> { subscribed = true; return AsyncThrowingStream { _ in } }
    func sendText(_ body: String, inReplyTo: String?) async throws {}
    func sendButtonResponse(selectedValues: [String], inReplyTo promptEventID: String) async throws {}
    func sendImage(_ data: Data, filename: String, mimeType: String, caption: String?) async throws {}
    func sendFile(_ data: Data, filename: String, mimeType: String, caption: String?) async throws {}
    func paginateBackward(requestSize: UInt16) async throws -> Bool { false }
    func markAsRead() async throws {}
}

private final class StubMedia: MediaService, @unchecked Sendable {
    func image(for mxc: URL) async -> Data? { nil }
}

private final class StubChat: ChatService, @unchecked Sendable {
    func children(of parentConvoID: String) -> AsyncStream<[SubChatSummary]> { AsyncStream { $0.finish() } }
    func chatSummaries() -> AsyncThrowingStream<[ChatSummary], Error> { AsyncThrowingStream { $0.finish() } }
    func forceSnapshot() async throws {}
}

/// A Mac window holds one chat, so one composer: it answers the menu bus
/// and sends on Return wherever the caret is.
@MainActor
final class MacChatWindowComposerTests: XCTestCase {
    private var window: NSWindow?
    /// Windows a test opens before its last one, closed with it.
    private var earlierWindows: [NSWindow] = []

    override func tearDown() async throws {
        window?.close()
        window = nil
        earlierWindows.forEach { $0.close() }
        earlierWindows = []
        try await super.tearDown()
    }

    private func chat(_ roomID: String) -> (MacChatView, ComposerViewModel) {
        let timeline = StubTimeline()
        let chatVM = ChatViewModel(roomID: roomID, timeline: timeline, media: StubMedia())
        let composer = ComposerViewModel(roomID: roomID, timeline: timeline, commands: [])
        let strip = SubChatStripViewModel(chat: StubChat(), parentConvoID: roomID)
        let view = MacChatView(viewModel: chatVM, composerVM: composer, stripViewModel: strip,
                               subChatProvider: { _ in (chatVM, strip) }, chatTitle: roomID)
        return (view, composer)
    }

    /// The menu bus (⌘K Slash Command) reaches the window's chat.
    func test_chat_answersMenuBusCommands() async {
        let (main, mainComposer) = chat("main")
        let window = mountKey(main.frame(width: 800, height: 500))
        let mounted = await Self.poll(seconds: 5) { Self.composerTextViews(in: window).count == 1 }
        XCTAssertTrue(mounted, "the chat's composer must be on screen")

        NotificationCenter.default.post(name: .matronCommand(.slashCommand), object: nil)
        let answered = await Self.poll(seconds: 5) { mainComposer.palettePinnedOpen }
        XCTAssertTrue(answered)
    }

    /// The composer is alone in its window, and Return sends its draft
    /// wherever the caret is.
    func test_return_sendsTheDraftWithNothingFocused() async throws {
        let (main, mainComposer) = chat("main")
        mainComposer.input = "main draft"
        let window = mountKey(main.frame(width: 800, height: 500))
        let mounted = await Self.poll(seconds: 5) { Self.composerTextViews(in: window).count == 1 }
        XCTAssertTrue(mounted)
        window.makeFirstResponder(nil)
        await Self.spin(seconds: 0.3)
        Self.pressReturn(in: window)
        let sent = await Self.poll(seconds: 3) { mainComposer.input.isEmpty }
        XCTAssertTrue(sent, "the sole composer sends on Return with nothing focused")
    }

    /// The sub-chat pane is a read-only viewer — it has NO composer
    /// (see `MacSubChatPane`), so opening one beside the chat never puts a
    /// second composer in the window and the main composer stays alone:
    /// Return still sends its draft with nothing focused, and the voice
    /// hotkey has one claimant. If a composer is ever added to the pane,
    /// this fails — Return would then have two composers to choose from.
    func test_subChatPaneOpen_leavesTheMainComposerAloneInTheWindow() async throws {
        let bus = VoiceNoteCommandBus()
        let timeline = StubTimeline()
        let childTimeline = SubscribedTimeline()
        let chatVM = ChatViewModel(roomID: "main", timeline: timeline, media: StubMedia())
        let childVM = ChatViewModel(roomID: "child", timeline: childTimeline, media: StubMedia())
        let composer = ComposerViewModel(roomID: "main", timeline: timeline, commands: [])
        composer.input = "main draft"
        let strip = SubChatStripViewModel(chat: StubChat(), parentConvoID: "main")
        let view = MacChatView(viewModel: chatVM, composerVM: composer, stripViewModel: strip,
                               subChatProvider: { _ in (childVM, strip) },
                               paneRoute: .constant(.subChat(id: "child")), chatTitle: "main")
        // Wider than `sideBySideMinWidth`: parent and child side by side.
        let window = mountKey(view.frame(width: 1000, height: 500).environment(bus))
        // Two separate checks, each timed from the mount, so a failure
        // says which half never happened.
        let mountedAt = Date()
        let childSubscribed = await Self.poll(seconds: 5) { childTimeline.subscribed }
        let subscribedAfter = Date().timeIntervalSince(mountedAt)
        let ownerPresent = await Self.poll(seconds: 5) { bus.activeComposerID != nil }
        let ownerAfter = Date().timeIntervalSince(mountedAt)
        let state = "window key: \(window.isKeyWindow), app active: \(NSApp.isActive), "
            + "composers: \(Self.composerTextViews(in: window).count)"
        print("subChatPaneOpen timing: subscribed=\(childSubscribed) after \(subscribedAfter) s; "
              + "hotkey owner=\(ownerPresent) after \(ownerAfter) s; \(state)")
        XCTAssertTrue(childSubscribed, "the sub-chat pane's timeline started (waited \(subscribedAfter) s)")
        XCTAssertTrue(ownerPresent, "a composer holds the voice hotkey (waited \(ownerAfter) s; \(state))")
        await Self.spin(seconds: 0.3)
        XCTAssertEqual(Self.composerTextViews(in: window).count, 1, "the sub-chat pane adds no composer")
        // A remount releases the hotkey a moment before the new composer
        // claims it, so wait for an owner rather than reading it once.
        let ownerAfterSettle = await Self.poll(seconds: 2) { bus.activeComposerID != nil }
        XCTAssertTrue(ownerAfterSettle, "a composer holds the voice hotkey once the pane has settled")
        let claimant = bus.activeComposerID

        window.makeFirstResponder(nil)
        await Self.spin(seconds: 0.3)
        Self.pressReturn(in: window)
        let sent = await Self.poll(seconds: 3) { composer.input.isEmpty }
        XCTAssertTrue(sent, "alone in the window, the main composer still sends on Return")
        XCTAssertEqual(bus.activeComposerID, claimant, "the voice hotkey stays with the only composer")
    }

    /// A composer can leave the screen and come back in the same window
    /// with its state intact (a split view does this). It lets go of the
    /// voice hotkey when it leaves, so it must take it back when it
    /// returns: otherwise the hotkey does nothing until the window is
    /// keyed again.
    func test_composerBackInTheSameWindow_takesTheVoiceHotkeyBack() async throws {
        let bus = VoiceNoteCommandBus()
        let (main, _) = chat("main")
        let host = NSHostingView(rootView: main.frame(width: 800, height: 500).environment(bus))
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 500))
        host.frame = container.bounds
        container.addSubview(host)
        let window = mountKey(container)
        let claimed = await Self.poll(seconds: 5) { bus.activeComposerID != nil }
        XCTAssertTrue(claimed, "the composer takes the hotkey on mount")
        let owner = try XCTUnwrap(bus.activeComposerID)

        host.removeFromSuperview()
        let released = await Self.poll(seconds: 5) { bus.activeComposerID == nil }
        XCTAssertTrue(released, "off screen, the composer lets go of the hotkey")

        container.addSubview(host)
        let back = await Self.poll(seconds: 5) { bus.activeComposerID == owner }
        XCTAssertTrue(back, "back in the same window, the same composer holds the hotkey again")
        XCTAssertTrue(window.isKeyWindow, "the window stayed key, so no re-key claimed it")
    }

    /// A composer that comes back in a window that isn't key leaves the
    /// voice hotkey with the key window's composer: a background window
    /// never takes the key window's claim.
    func test_composerBackInABackgroundWindow_leavesTheHotkeyWithTheKeyWindow() async throws {
        let bus = VoiceNoteCommandBus()
        let (first, _) = chat("first")
        let host = NSHostingView(rootView: first.frame(width: 800, height: 500).environment(bus))
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 500))
        host.frame = container.bounds
        container.addSubview(host)
        let background = mountKey(container)
        let firstClaimed = await Self.poll(seconds: 5) { bus.activeComposerID != nil }
        XCTAssertTrue(firstClaimed, "the first window's composer takes the hotkey on mount")
        let firstOwner = try XCTUnwrap(bus.activeComposerID)
        earlierWindows.append(background)

        let (second, _) = chat("second")
        let keyWindow = mountKey(second.frame(width: 800, height: 500).environment(bus))
        let moved = await Self.poll(seconds: 5) {
            keyWindow.isKeyWindow && bus.activeComposerID != nil && bus.activeComposerID != firstOwner
        }
        XCTAssertTrue(moved, "the second window is key and its composer holds the hotkey")
        let keyOwner = try XCTUnwrap(bus.activeComposerID)
        XCTAssertFalse(background.isKeyWindow)

        host.removeFromSuperview()
        let dropped = await Self.poll(seconds: 2) { bus.windowOf(firstOwner) == nil }
        XCTAssertTrue(dropped, "off screen, the first composer is no longer a claimant")
        container.addSubview(host)
        // The reappear ran: the composer is a claimant of its window again,
        // without the hotkey.
        let recorded = await Self.poll(seconds: 2) { bus.windowOf(firstOwner) != nil }
        XCTAssertTrue(recorded, "back on screen, the first composer is recorded as a claimant of its window")
        await Self.spin(seconds: 0.3)
        XCTAssertTrue(keyWindow.isKeyWindow, "the key window stayed key")
        XCTAssertEqual(bus.activeComposerID, keyOwner,
                       "the composer back in the background window leaves the hotkey with the key window")
    }

    /// A window made key, so focus and key equivalents behave as in the app.
    private func mountKey<V: View>(_ view: V) -> NSWindow {
        let window = keyWindow()
        window.contentViewController = NSHostingController(rootView: view)
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        self.window = window
        return window
    }

    /// The same, for AppKit content the test takes apart itself.
    private func mountKey(_ view: NSView) -> NSWindow {
        let window = keyWindow()
        window.contentView = view
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        self.window = window
        return window
    }

    private func keyWindow() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 500),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        return window
    }

    /// The composers' text views in the window.
    private static func composerTextViews(in window: NSWindow) -> [ComposerTextView] {
        func collect(_ view: NSView) -> [ComposerTextView] {
            (view as? ComposerTextView).map { [$0] } ?? view.subviews.flatMap(collect)
        }
        guard let root = window.contentView else { return [] }
        return collect(root)
    }

    /// A plain Return through the app's own dispatch, key equivalents first.
    private static func pressReturn(in window: NSWindow) {
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            guard let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                               windowNumber: window.windowNumber, context: nil, characters: "\r",
                                               charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36) else { continue }
            NSApp.sendEvent(event)
        }
    }

    private static func poll(seconds: TimeInterval, until done: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if done() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return done()
    }

    private static func spin(seconds: TimeInterval) async {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { try? await Task.sleep(nanoseconds: 20_000_000) }
    }
}
#endif
