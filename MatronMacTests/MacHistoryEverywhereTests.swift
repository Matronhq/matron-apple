#if os(macOS)
import AppKit
import SwiftUI
import XCTest
@testable import MatronMac

/// Back/Forward reach every way the user moves around a window: they are
/// always drawn (greyed out with nowhere to go), a pane's own close or
/// Back is a step back rather than a new place, and the mouse's side
/// buttons and trackpad swipes step through the same history.
@MainActor
final class MacHistoryEverywhereTests: XCTestCase {
    private let chat = MacPlace(detail: .conversation(id: "c1", pane: nil))
    private let tasks = MacPlace(detail: .conversation(id: "c1", pane: .items(path: [])))
    private let item = MacPlace(detail: .conversation(id: "c1", pane: .items(path: ["it_1"])))
    private let nested = MacPlace(detail: .conversation(id: "c1", pane: .items(path: ["it_1", "it_2"])))
    private let subChat = MacPlace(detail: .conversation(id: "c1", pane: .subChat(id: "c1-child")))
    private let other = MacPlace(detail: .conversation(id: "c2", pane: nil))
    private let mission = MacPlace(detail: .mission(id: "m1"))

    // MARK: Always drawn

    func test_header_carriesBackForward_whereverTheSidebarToolbarCannot() {
        for nav in [MacNav.coordinator, .missions, .desk("d1")] {
            XCTAssertTrue(MacChatListView.headerCarriesNavigation(nav: nav, columnVisibility: .automatic),
                          "\(nav): the 72 pt sidebar has no toolbar room")
        }
        for nav in [MacNav.conversations, .decisions, .memories] {
            XCTAssertFalse(MacChatListView.headerCarriesNavigation(nav: nav, columnVisibility: .automatic),
                           "\(nav): the sidebar toolbar draws them")
            XCTAssertTrue(MacChatListView.headerCarriesNavigation(nav: nav, columnVisibility: .detailOnly),
                          "\(nav): a collapsed sidebar takes its toolbar with it, so the header must draw them")
        }
    }

    /// For you with an item open and the sidebar collapsed: the item's ⋯
    /// used to replace the whole strip, Back/Forward included.
    func test_itemHeader_keepsTheBackForwardCapsule_whenTheHeaderCarriesThem() async throws {
        let without = try await Self.leadingCapsule(itemWithChrome: false)
        XCTAssertNil(without, "with the sidebar toolbar drawing them, the item strip adds no chevrons")
        let with = try await Self.leadingCapsule(itemWithChrome: true)
        let capsule = try XCTUnwrap(with, "Back/Forward must be drawn beside the open item")
        XCTAssertLessThan(capsule.minX, 20, "at the header's leading edge")
    }

    private static func leadingCapsule(itemWithChrome: Bool) async throws -> CGRect? {
        let model = MacChatHeaderModel()
        model.item = MacItemHeaderProps(itemID: "it_1", publisher: ObjectIdentifier(model), isOpen: true,
                                        resolutions: [], isBusy: false, canReopen: false, copyLink: nil,
                                        onClose: { _ in }, onReopen: {})
        if itemWithChrome {
            model.coordinatorPage = MacCoordinatorPageChrome(
                navigation: MacNavigationActions(canGoBack: false, canGoForward: false, goBack: {}, goForward: {}),
                newChat: {})
        }
        let regions = MacChatHeaderHitRegions()
        let host = NSHostingView(rootView: MacChatHeaderBar(model: model, hitRegions: regions))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 52),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer { window.close() }
        let end = Date().addingTimeInterval(itemWithChrome ? 5 : 1)
        while Date() < end, regions.capsules.isEmpty {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        return regions.capsules.min { $0.minX < $1.minX }
    }

    // MARK: Pane close and pane Back are steps back

    func test_closingAPane_backToThePreviousPlace_isAStepBack_keepingForward() {
        let history = MacNavigationHistory()
        MacChatListView.record(chat, in: history)
        MacChatListView.record(subChat, in: history)
        MacChatListView.record(chat, in: history)   // the sub-chat's close button
        XCTAssertEqual(history.current, chat)
        XCTAssertEqual(history.back, [])
        XCTAssertEqual(history.forward, [subChat], "Forward reopens what was closed")
    }

    func test_tasksPaneBack_popsTheItem_asAStepBack() {
        let history = MacNavigationHistory()
        MacChatListView.record(chat, in: history)
        MacChatListView.record(tasks, in: history)
        MacChatListView.record(item, in: history)
        MacChatListView.record(nested, in: history)
        MacChatListView.record(item, in: history)   // the pane's own Back chevron
        XCTAssertEqual(history.back, [chat, tasks])
        XCTAssertEqual(history.forward, [nested])
        MacChatListView.record(chat, in: history)   // the pane's close: past two places at once
        XCTAssertEqual(history.current, chat)
        XCTAssertEqual(history.back, [chat, tasks, item], "not the previous place: recorded as a move")
    }

    // MARK: A chat's remembered panel and the history

    /// c1 was seen with no panel, then later with Tasks (so c1 remembers
    /// Tasks). Back to that first place shows it as recorded: the chat
    /// reopens nothing, and Forward is kept.
    func test_backToAChatSeenWithNoPanel_reopensNothing_andKeepsForward() {
        let history = MacNavigationHistory()
        let third = MacPlace(detail: .conversation(id: "c3", pane: nil))
        for place in [chat, other, tasks, third] { MacChatListView.record(place, in: history) }
        var restored: MacPlace?
        for _ in 0..<3 { restored = history.goBack() }
        XCTAssertEqual(restored, chat)
        XCTAssertEqual(history.current, chat)
        XCTAssertTrue(MacChatListView.landedFromHistory("c1", history: history, lastRestored: restored))
        XCTAssertFalse(MacSidePanel.reopensRememberedPanel(paneCarriedIn: false, previewOpen: false,
                                                           landedFromHistory: true),
                       "a Back/Forward landing reopens no remembered panel")
        // The shell's own record of the restored place changes nothing.
        MacChatListView.record(chat, in: history)
        XCTAssertEqual(history.forward, [third, tasks, other], "Forward is kept")
        XCTAssertTrue(history.canGoForward)
    }

    /// Back onto c1 with Tasks open: closing Tasks there is the user's
    /// own choice, so it isn't a history landing that keeps the memory.
    func test_aRestoredPlaceWithAPaneOpen_isNotAnEmptyHistoryLanding() {
        let history = MacNavigationHistory()
        for place in [tasks, other] { MacChatListView.record(place, in: history) }
        let restored = history.goBack()
        XCTAssertEqual(restored, tasks)
        XCTAssertFalse(MacChatListView.landedFromHistory("c1", history: history, lastRestored: restored))
    }

    /// Once the user moves on from a restored place, a later landing on
    /// that chat is not a Back/Forward landing.
    func test_aLandingAfterMovingOn_isNotFromHistory() {
        let history = MacNavigationHistory()
        MacChatListView.record(chat, in: history)
        MacChatListView.record(other, in: history)
        let restored = history.goBack()
        var kept = MacChatListView.restoredPlace(restored, after: chat)   // the restore's own landing
        XCTAssertEqual(kept, chat)
        MacChatListView.record(other, in: history)
        kept = MacChatListView.restoredPlace(kept, after: other)
        XCTAssertFalse(MacChatListView.landedFromHistory("c2", history: history, lastRestored: kept))
        // Back to c1 by a click: the same place as the restored one, but
        // an ordinary landing that reopens c1's remembered panel.
        MacChatListView.record(chat, in: history)
        kept = MacChatListView.restoredPlace(kept, after: chat)
        XCTAssertEqual(history.current, chat)
        XCTAssertFalse(MacChatListView.landedFromHistory("c1", history: history, lastRestored: kept))
        XCTAssertTrue(MacSidePanel.reopensRememberedPanel(paneCarriedIn: false, previewOpen: false,
                                                          landedFromHistory: false))
    }

    /// Back onto a Coordinator place recorded under an older Coordinator
    /// shows today's: that chat is the one landed on from history.
    func test_backOntoAStaleCoordinatorPlace_isAHistoryLandingForTheLiveCoordinator() {
        let history = MacNavigationHistory()
        let oldCoordinator = MacPlace(detail: .coordinator(id: "coord-old", pane: nil))
        MacChatListView.record(oldCoordinator, in: history)
        MacChatListView.record(other, in: history)
        let restored = history.goBack()
        XCTAssertTrue(MacChatListView.landedFromHistory("coord-new", history: history, lastRestored: restored,
                                                        liveCoordinatorID: "coord-new"))
        XCTAssertFalse(MacChatListView.landedFromHistory("c2", history: history, lastRestored: restored,
                                                         liveCoordinatorID: "coord-new"))
    }

    /// Back onto an older Coordinator's place that had a pane open: the
    /// live Coordinator shows it without that pane, and it is still a
    /// history landing, so it reopens nothing it remembers.
    func test_backOntoAStaleCoordinatorPlaceWithAPane_isStillAHistoryLanding() {
        let history = MacNavigationHistory()
        let oldWithTasks = MacPlace(detail: .coordinator(id: "coord-old", pane: .items(path: [])))
        MacChatListView.record(oldWithTasks, in: history)
        MacChatListView.record(other, in: history)
        let restored = history.goBack()
        XCTAssertEqual(restored, oldWithTasks)
        XCTAssertTrue(MacChatListView.landedFromHistory("coord-new", history: history, lastRestored: restored,
                                                        liveCoordinatorID: "coord-new"))
        // The live Coordinator's own place with a pane is not.
        let liveWithTasks = MacPlace(detail: .coordinator(id: "coord-new", pane: .items(path: [])))
        MacChatListView.record(liveWithTasks, in: history)
        MacChatListView.record(other, in: history)
        let live = history.goBack()
        XCTAssertFalse(MacChatListView.landedFromHistory("coord-new", history: history, lastRestored: live,
                                                         liveCoordinatorID: "coord-new"))
    }

    /// A link or search landing on c1, which then reopens its remembered
    /// Tasks: one step in the history, showing Tasks.
    func test_aLinkLandingThatReopensTasks_isOneHistoryStep() {
        let history = MacNavigationHistory()
        MacChatListView.record(other, in: history)
        MacChatListView.record(chat, in: history)   // the link lands on c1
        MacChatListView.record(tasks, in: history, reopening: MacPanelReopen(convoID: "c1", panel: .tasks))
        XCTAssertEqual(history.current, tasks)
        XCTAssertEqual(history.back, [other], "the landing and its reopened panel are one step")
        XCTAssertEqual(history.goBack(), other)
    }

    /// A reopen meant for another chat, or a different panel, is an
    /// ordinary move.
    func test_aReopenThatDoesNotMatch_isStillAMove() {
        let history = MacNavigationHistory()
        MacChatListView.record(other, in: history)
        MacChatListView.record(chat, in: history)
        MacChatListView.record(subChat, in: history, reopening: MacPanelReopen(convoID: "c1", panel: .tasks))
        XCTAssertEqual(history.back, [other, chat])
        MacChatListView.record(tasks, in: history, reopening: MacPanelReopen(convoID: "c2", panel: .tasks))
        XCTAssertEqual(history.back, [other, chat, subChat])
    }

    func test_aPaneClosedThatWasOpenedElsewhere_isStillAMove() {
        let history = MacNavigationHistory()
        MacChatListView.record(other, in: history)
        MacChatListView.record(subChat, in: history)   // a link straight into c1's sub-chat
        MacChatListView.record(chat, in: history)
        XCTAssertEqual(history.back, [other, subChat])
        XCTAssertEqual(history.forward, [])
    }

    func test_goingToThePreviousPlaceSomeOtherWay_isStillAMove() {
        let history = MacNavigationHistory()
        MacChatListView.record(chat, in: history)
        MacChatListView.record(other, in: history)
        MacChatListView.record(chat, in: history)   // a sidebar click back to c1
        XCTAssertEqual(history.back, [chat, other], "Back must still return to c2")
    }

    func test_isRetreat_onlyForTheSamePageLosingItsPane() {
        XCTAssertTrue(subChat.isRetreat(to: chat))
        XCTAssertTrue(item.isRetreat(to: tasks))
        XCTAssertTrue(nested.isRetreat(to: chat))
        XCTAssertFalse(tasks.isRetreat(to: item), "opening an item goes deeper")
        XCTAssertFalse(subChat.isRetreat(to: tasks), "a different pane")
        XCTAssertFalse(subChat.isRetreat(to: other), "a different conversation")
        XCTAssertFalse(chat.isRetreat(to: chat))
        XCTAssertFalse(mission.isRetreat(to: chat))
    }

    func test_retreat_onlyWhenThePlaceIsThePreviousOne() {
        let history = MacNavigationHistory()
        history.visit(chat)
        history.visit(mission)
        XCTAssertFalse(history.retreat(to: other))
        XCTAssertEqual(history.current, mission)
        XCTAssertTrue(history.retreat(to: chat))
        XCTAssertEqual(history.current, chat)
        XCTAssertEqual(history.forward, [mission])
    }

    /// A mission page's "Back to the conversation" steps back only when that
    /// conversation is where Back would go anyway.
    func test_backToTheConversation_isAStepBack_onlyFromThatConversation() {
        let history = MacNavigationHistory()
        history.visit(MacPlace(detail: .conversation(id: "c1", pane: .items(path: []))))
        history.visit(mission)
        XCTAssertTrue(MacChatListView.previousPlaceShows("c1", in: history))
        XCTAssertFalse(MacChatListView.previousPlaceShows("c2", in: history))
        history.visit(MacPlace(detail: .decision(id: "it_1")))
        history.visit(mission)
        XCTAssertFalse(MacChatListView.previousPlaceShows("c1", in: history))
    }

    // MARK: Mouse buttons and swipes

    func test_mouseSideButtons_goBackAndForward() {
        XCTAssertEqual(MacHistoryStep.forMouseButton(3), .back)
        XCTAssertEqual(MacHistoryStep.forMouseButton(4), .forward)
        XCTAssertNil(MacHistoryStep.forMouseButton(2), "the middle button is not a history step")
    }

    func test_swipes_goTheWaySafariDoes() {
        XCTAssertEqual(MacHistoryStep.forSwipe(deltaX: 1), .back)
        XCTAssertEqual(MacHistoryStep.forSwipe(deltaX: -1), .forward)
        XCTAssertNil(MacHistoryStep.forSwipe(deltaX: 0))
        XCTAssertEqual(MacHistoryStep.forTrackedSwipe(amount: 0.8), .back)
        XCTAssertEqual(MacHistoryStep.forTrackedSwipe(amount: -0.8), .forward)
    }

    func test_pageSwipe_startsOnlyForASidewaysTrackpadGesture() {
        XCTAssertTrue(MacHistoryStep.startsPageSwipe(phase: .began, deltaX: 4, deltaY: 1,
                                                     swipeTrackingEnabled: true, overHorizontalScroller: false))
        XCTAssertFalse(MacHistoryStep.startsPageSwipe(phase: .began, deltaX: 1, deltaY: 4,
                                                      swipeTrackingEnabled: true, overHorizontalScroller: false),
                       "scrolling the transcript")
        XCTAssertFalse(MacHistoryStep.startsPageSwipe(phase: .changed, deltaX: 4, deltaY: 1,
                                                      swipeTrackingEnabled: true, overHorizontalScroller: false))
        XCTAssertFalse(MacHistoryStep.startsPageSwipe(phase: .began, deltaX: 4, deltaY: 1,
                                                      swipeTrackingEnabled: false, overHorizontalScroller: false),
                       "the user turned page swipes off")
        XCTAssertFalse(MacHistoryStep.startsPageSwipe(phase: .began, deltaX: 4, deltaY: 1,
                                                      swipeTrackingEnabled: true, overHorizontalScroller: true),
                       "a wide code block keeps its own sideways scroll")
    }
}
#endif
