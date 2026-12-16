#if os(macOS)
import XCTest
import AppKit
import SwiftUI
@testable import MatronMac
import MatronJournal
import MatronModels
import MatronStorage
@testable import MatronViewModels

@MainActor @Observable
private final class SelectionBox {
    var itemID: String?
    init(_ itemID: String?) { self.itemID = itemID }
}

/// An item's detail view model lives while its item is shown, and no
/// longer. Moving through items on the stackless surface (Decisions, For
/// you) must release each one: a view model left behind keeps its item,
/// comments and closures for the life of the app.
@MainActor
final class MacItemDetailLifetimeTests: XCTestCase {
    private final class FakeRecording: AudioRecording {
        func record() -> Bool { true }
        func stop() {}
    }

    private var window: NSWindow?
    private var deps: AppDependencies?
    private var storeFile: URL?

    override func tearDown() async throws {
        window?.close()
        window = nil
        await deps?.stopMaintenanceForTests()
        deps = nil
        if let storeFile {
            for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: storeFile.path + suffix) }
        }
        try await super.tearDown()
    }

    func test_movingThroughItems_releasesEachViewModel() async throws {
        let ids = (0..<5).map { "it-\($0)" }
        let (box, state, _) = try await mount(ids: ids)
        var released: [String: WeakBox] = [:]
        for id in ids {
            box.itemID = id
            try await waitUntil { state.slots[id]?.viewModel?.item != nil }
            await Self.spin(seconds: 0.5)
            released[id] = WeakBox(state.slots[id]?.viewModel)
        }
        box.itemID = nil
        await Self.spin(seconds: 0.5)
        state.releaseAllSlots()
        await Self.spin(seconds: 1)
        let alive = ids.filter { released[$0]?.value != nil }
        XCTAssertEqual(alive, [], "view models still alive after their item left")
    }

    func test_recordingControlsRemainWhenItemDropsOut() async throws {
        let itemID = "it-recording"
        let recorder = VoiceRecorder(requestPermission: { true }, makeRecorder: { _ in FakeRecording() })
        let voiceNotes = VoiceNoteSession(recorder: recorder)
        let (box, state, store) = try await mount(ids: [itemID], voiceNotes: voiceNotes)
        defer {
            voiceNotes.cancel()
            state.releaseAllSlots()
        }

        let window = try XCTUnwrap(self.window)
        let contentView = try XCTUnwrap(window.contentView)
        box.itemID = itemID
        try await waitUntil {
            state.slots[itemID]?.viewModel?.item?.id == itemID && Self.containsThread(in: contentView)
        }
        let viewModel = try XCTUnwrap(state.slots[itemID]?.viewModel)
        let item = try XCTUnwrap(viewModel.item)

        let target = VoiceNoteSession.Target(kind: .item(itemID), title: item.title)
        try await voiceNotes.press(target) { _, _ in nil }
        try await waitUntil { voiceNotes.isRecording(for: target.kind) }

        let removed = try store.deleteItems(ids: [itemID])
        XCTAssertEqual(removed, [itemID])
        try await waitUntil { viewModel.item == nil && !Self.containsThread(in: contentView) }
        XCTAssertTrue(state.slots[itemID]?.viewModel === viewModel)
        XCTAssertTrue(voiceNotes.isRecording(for: target.kind))
        XCTAssertFalse(voiceNotes.showsIndicator)
        // With no item left the pane holds only its progress view, unless
        // the recording bar's buttons and microphone menu are still there.
        // SwiftUI builds no accessibility tree without a client, so count
        // the focus-ring hosts its AppKit-backed controls bring.
        await waitUntilOrDump(contentView) { Self.controlCount(in: contentView) >= 2 }
        XCTAssertGreaterThanOrEqual(Self.controlCount(in: contentView), 2,
                                    Self.viewClasses(in: contentView).joined(separator: ", "))
    }

    private func waitUntilOrDump(_ view: NSView, _ condition: () -> Bool) async {
        for _ in 0..<150 where !condition() {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    private static func controlCount(in view: NSView) -> Int {
        viewClasses(in: view).filter { $0 == "_FocusRingView" }.count
    }

    private static func viewClasses(in view: NSView) -> [String] {
        [String(describing: type(of: view))] + view.subviews.flatMap { viewClasses(in: $0) }
    }

    private static func containsThread(in view: NSView) -> Bool {
        view is TimelineTableView || view.subviews.contains { containsThread(in: $0) }
    }

    private static func hasAccessibilityLabel(_ label: String, in element: NSObject) -> Bool {
        let accessibility = element as? NSAccessibilityProtocol
        if accessibility?.accessibilityLabel() == label { return true }
        if element.accessibilityAttributeValue(.description) as? String == label { return true }
        if element.accessibilityAttributeValue(.title) as? String == label { return true }
        let children = accessibility?.accessibilityChildren()
            ?? (element.accessibilityAttributeValue(.children) as? [Any] ?? [])
        return children.contains { child in
            guard let child = child as? NSObject else { return false }
            return hasAccessibilityLabel(label, in: child)
        }
    }

    private func mount(ids: [String], voiceNotes: VoiceNoteSession? = nil) async throws
        -> (SelectionBox, MacItemsPaneState, JournalStore) {
        let userID = "lifetime-\(UUID().uuidString.prefix(8))"
        let session = UserSession(userID: userID, deviceID: "lifetime-device",
                                  homeserverURL: URL(string: "https://journal.invalid")!, accessToken: "lifetime")
        let deps = AppDependencies()
        self.deps = deps
        storeFile = deps.journalStoreURL(for: session)
        let store = deps.journalStore(for: session)
        try Self.seed(store, ids: ids)

        let box = SelectionBox(nil)
        let state = MacItemsPaneState(surfaceName: "decisions")
        let root = LifetimeHost(box: box, session: session, state: state)
            .environment(\.appDependencies, deps)
            .environment(\.currentSession, session)
            .environment(voiceNotes)
        let window = NSWindow(contentRect: NSRect(x: 40, y: 40, width: 900, height: 700),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = NSHostingController(rootView: root)
        window.setContentSize(NSSize(width: 900, height: 700))
        window.orderFront(nil)
        self.window = window
        await Self.spin(seconds: 1)
        return (box, state, store)
    }

    /// Made-up items, each with a body, actions and a couple of comments.
    private static func seed(_ store: JournalStore, ids: [String]) throws {
        let now = Date()
        let ts = Int64(now.timeIntervalSince1970 * 1000)
        try store.applyColdSnapshot([ConvoSummaryDTO(id: "c-1", title: "Desktop app polish", sessionState: "idle",
                                                     lastSeq: 0, snippet: "", createdAt: ts - 86_400_000, lastTS: ts)],
                                    headSeq: 0)
        try store.upsertItems(ids.enumerated().map { i, id in
            TrackerItem(id: id, num: 4_300 + i, kind: i.isMultiple(of: 2) ? .question : .task, awaiting: .user,
                        rank: Double(i) * 1024, title: "Pick a colour for icon \(i)",
                        body: "Two options: blue or green. I recommend blue.",
                        originConvoID: "c-1", createdAt: now.addingTimeInterval(-Double(i) * 3_600),
                        updatedAt: now.addingTimeInterval(-Double(i) * 60),
                        actions: i.isMultiple(of: 2) ? ["Blue", "Green"] : [])
        })
        for id in ids {
            try store.replaceComments(itemID: id, (0..<2).map { c in
                TrackerComment(id: "\(id)-cm-\(c)", itemID: id, author: c == 0 ? .agent : .user,
                               body: "Comment \(c) on \(id).", createdAt: now.addingTimeInterval(-Double(600 - c)))
            })
        }
    }

    private static func spin(seconds: Double) async {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { try? await Task.sleep(nanoseconds: 20_000_000) }
    }
}

/// The Decisions detail column: one stackless host for the selected item.
private struct LifetimeHost: View {
    let box: SelectionBox
    let session: UserSession
    let state: MacItemsPaneState

    var body: some View {
        if let id = box.itemID {
            MacItemDetailHost(itemID: id, session: session, currentConvoID: nil, state: state,
                              onOpenConversation: { _ in }, onOpenItem: { box.itemID = $0 }, surface: .stackless)
        } else {
            Text("Select an item")
        }
    }
}

private final class WeakBox {
    weak var value: ItemDetailViewModel?
    init(_ value: ItemDetailViewModel?) { self.value = value }
}
#endif
