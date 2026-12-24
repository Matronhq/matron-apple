import XCTest
import MatronModels
import MatronViewModels
@testable import Matron

/// App shell (spec §3): the shell's navigation state is a plain observable
/// object so every cross-tab rule is a pure function of it.
@MainActor
final class AppShellNavigationTests: XCTestCase {
    func test_itemRoute_roundTripsThroughThePathValue() {
        let route = ItemRoute(id: "it_1")
        XCTAssertEqual(route.pathValue, "item/it_1")
        XCTAssertEqual(ItemRoute(pathValue: "item/it_1"), route)
        XCTAssertNil(ItemRoute(pathValue: "cv_1"), "a conversation id is not an item route")
        XCTAssertNil(ItemRoute(pathValue: "item/"), "an empty id is not a route")
    }

    /// A jump the app makes (a notification tap, a search hit, a new
    /// chat) pushes onto the tab the user is on, so Back always returns
    /// to what they were looking at.
    func test_jump_pushesOntoTheTabTheUserIsOn() {
        let nav = AppShellNavigation()
        nav.tab = .decisions
        nav.chatPath = ["!old:s", "!child:s"]
        nav.decisionsPath = [ItemRoute(id: "it_1").pathValue]
        nav.openChat("!new:s")
        XCTAssertEqual(nav.tab, .decisions)
        XCTAssertEqual(nav.decisionsPath, ["item/it_1", "!new:s"], "Back returns to the item")
        XCTAssertEqual(nav.chatPath, ["!old:s", "!child:s"], "the Conversations stack is left where it was")
    }

    /// Settings carries no chats: a jump from there lands on Conversations,
    /// on top of what that stack already shows.
    func test_jumpFromSettings_landsOnConversations() {
        let nav = AppShellNavigation()
        nav.tab = .settings
        nav.chatPath = ["!old:s"]
        nav.openChat("!new:s")
        XCTAssertEqual(nav.tab, .conversations)
        XCTAssertEqual(nav.chatPath, ["!old:s", "!new:s"])
    }

    func test_deepLink_isIdempotent_forTheOpenChat() {
        let nav = AppShellNavigation()
        nav.tab = .conversations
        nav.chatPath = ["!r:s"]
        nav.openChat("!r:s")
        XCTAssertEqual(nav.chatPath, ["!r:s"])
    }

    /// "Open conversation" on a Decisions item pushes onto
    /// the Decisions stack, so Back returns to the item — not a switch to
    /// Conversations, where Back went to the list.
    func test_openConversationFromDecisions_pushesOnTheDecisionsStack() {
        let nav = AppShellNavigation()
        nav.tab = .decisions
        nav.chatPath = ["!other:s"]
        nav.decisionsPath = [ItemRoute(id: "it_1").pathValue]
        nav.openConversation(fromDecisions: "!r:s")
        XCTAssertEqual(nav.tab, .decisions)
        XCTAssertEqual(nav.decisionsPath, ["item/it_1", "!r:s"], "Back pops to the item")
        XCTAssertEqual(nav.chatPath, ["!other:s"], "the Conversations stack is left where it was")
        nav.openConversation(fromDecisions: "!r:s")
        XCTAssertEqual(nav.decisionsPath, ["item/it_1", "!r:s"], "no duplicate push for the chat already on top")
    }

    /// From a Decisions row, at the root: Back returns to the list.
    func test_openConversationFromADecisionsRow_pushesAtTheRoot() {
        let nav = AppShellNavigation()
        nav.tab = .decisions
        nav.openConversation(fromDecisions: "!r:s")
        XCTAssertEqual(nav.tab, .decisions)
        XCTAssertEqual(nav.decisionsPath, ["!r:s"])
    }

    /// A jump to a chat already on the stack pops back to it rather than
    /// mounting it twice; a copy hosted on another tab's stack is cut,
    /// with what sat above it.
    func test_jump_popsBackToACopyOnTheStack_andCutsACopyHostedElsewhere() {
        let nav = AppShellNavigation()
        nav.tab = .missions
        nav.chatPath = ["!old:s"]
        nav.missionsPath = ["project/p1", "mission/m1", "!r:s", "item/it_2"]
        nav.openChat("!r:s")
        XCTAssertEqual(nav.tab, .missions)
        XCTAssertEqual(nav.missionsPath, ["project/p1", "mission/m1", "!r:s"])

        nav.chatPath = ["!old:s", "!q:s", "item/it_3"]
        nav.decisionsPath = ["item/it_1", "!other:s"]
        nav.openChat("!q:s")
        XCTAssertEqual(nav.missionsPath, ["project/p1", "mission/m1", "!r:s", "!q:s"])
        XCTAssertEqual(nav.chatPath, ["!old:s"], "the copy in Conversations is cut")
        XCTAssertEqual(nav.decisionsPath, ["item/it_1", "!other:s"], "another chat is untouched")
    }

    /// A chat is mounted on one stack at a time, whichever of the four it
    /// is opened on.
    func test_aChatHostedOnOneStack_isCutFromEveryOther() {
        let nav = AppShellNavigation()
        nav.coordinatorConvoID = "!coord:s"
        nav.chatPath = ["!a:s", "!r:s"]
        nav.coordinatorPath = ["!s", "!r:s"]
        nav.decisionsPath = ["item/it_1", "!r:s", "item/it_2"]
        nav.tab = .missions
        nav.missionsPath = ["mission/m1"]
        nav.openConversation(fromMissions: "!r:s")
        XCTAssertEqual(nav.missionsPath, ["mission/m1", "!r:s"])
        XCTAssertEqual(nav.chatPath, ["!a:s"])
        XCTAssertEqual(nav.coordinatorPath, ["!s"])
        XCTAssertEqual(nav.decisionsPath, ["item/it_1"])
        XCTAssertTrue(nav.isOpen("!r:s"))
        XCTAssertFalse(nav.isOpen("!gone:s"))
    }

    /// Back and swipe-back write the popped path through the stack
    /// binding's setter: the page underneath is what is left.
    func test_backFromAHostedChat_leavesThePageItWasOpenedFrom() {
        let nav = AppShellNavigation()
        nav.tab = .missions
        nav.missionsPath = ["project/p1", "mission/m1"]
        nav.openConversation(fromMissions: "!r:s")
        nav.setPath(Array(nav.missionsPath.dropLast()), on: .missions)
        XCTAssertEqual(nav.tab, .missions)
        XCTAssertEqual(nav.missionsPath, ["project/p1", "mission/m1"])
    }

    /// The Coordinator's conversation pushed onto the Projects or
    /// Decisions stack through its binding (a sub-chat strip, an origin
    /// link) never mounts there: the stack keeps what was beneath and the
    /// Coordinator tab is selected.
    func test_theCoordinatorNeverMountsOnAPagedStack() {
        for tab in [AppTab.missions, .decisions] {
            let nav = AppShellNavigation()
            nav.coordinatorConvoID = "!coord:s"
            nav.tab = tab
            nav.setPath(["item/it_1", "!coord:s"], on: tab)
            XCTAssertEqual(nav.path(of: tab), ["item/it_1"], "\(tab)")
            XCTAssertEqual(nav.tab, .coordinator, "\(tab)")
        }
    }

    /// Choosing a chat hosted on the Projects stack as the Coordinator
    /// moves it to the Coordinator tab, as it does from Conversations; a
    /// copy behind another tab is cut without moving the user.
    func test_assigningAHostedChatAsCoordinator_cutsItFromItsStack() {
        let nav = AppShellNavigation()
        nav.tab = .missions
        nav.missionsPath = ["mission/m1", "!r:s", "item/it_1"]
        nav.coordinatorConvoID = "!r:s"
        XCTAssertEqual(nav.missionsPath, ["mission/m1"])
        XCTAssertEqual(nav.tab, .coordinator)

        let behind = AppShellNavigation()
        behind.tab = .conversations
        behind.decisionsPath = ["item/it_1", "!r:s"]
        behind.coordinatorConvoID = "!r:s"
        XCTAssertEqual(behind.decisionsPath, ["item/it_1"])
        XCTAssertEqual(behind.tab, .conversations, "a remote assignment must not move the user")
    }

    // Swipe between the conversation list and the
    // decisions list — a horizontal swipe at a tab's ROOT moves one tab
    // in bar order; deeper in a stack the chat's own pager / swipe-back own
    // horizontal drags, so a non-empty path ignores it.
    func test_rootSwipe_left_goesToTheNextTab_andRight_comesBack() {
        let nav = AppShellNavigation()
        nav.tab = .coordinator
        XCTAssertTrue(nav.swipeRoot(translation: CGSize(width: -120, height: 10)))
        XCTAssertEqual(nav.tab, .decisions)
        XCTAssertTrue(nav.swipeRoot(translation: CGSize(width: -120, height: 10)))
        XCTAssertEqual(nav.tab, .missions, "Projects is the last tab a swipe reaches")
        XCTAssertFalse(nav.swipeRoot(translation: CGSize(width: -120, height: 10)), "Search is never swiped onto")
        XCTAssertTrue(nav.swipeRoot(translation: CGSize(width: 120, height: 10)))
        XCTAssertTrue(nav.swipeRoot(translation: CGSize(width: 120, height: 10)))
        XCTAssertEqual(nav.tab, .coordinator)
    }

    /// More, and Conversations, Boxes and Settings under it: a swipe never
    /// lands on them, and their pages never swipe off.
    func test_rootSwipe_skipsMoreAndItsPages() {
        let nav = AppShellNavigation()
        XCTAssertEqual(AppShellNavigation.swipeTabs(missionsSupported: true), [.coordinator, .decisions, .missions])
        XCTAssertEqual(AppShellNavigation.swipeTabs(missionsSupported: false), [.coordinator, .decisions, .conversations])
        for tab in [AppTab.more, .conversations, .boxes, .settings] {
            nav.tab = tab
            XCTAssertFalse(nav.swipeRoot(translation: CGSize(width: 120, height: 0)))
            XCTAssertFalse(nav.swipeRoot(translation: CGSize(width: -120, height: 0)))
            XCTAssertEqual(nav.tab, tab)
        }
    }

    /// More keeps its page while another tab shows: coming back lands on
    /// it, and only More's own Back returns to the list.
    func test_more_remembersItsPage_acrossOtherTabs() {
        let nav = AppShellNavigation()
        nav.tab = .settings
        nav.selectBarTab(.missions)
        XCTAssertEqual(nav.morePage, .settings, "the page stays mounted under More")
        nav.selectBarTab(.more)
        XCTAssertEqual(nav.tab, .settings)
        nav.tab = .more
        nav.selectBarTab(.search)
        nav.selectBarTab(.more)
        XCTAssertEqual(nav.tab, .more)
    }

    /// Projects going away moves Conversations from More to the bar: More
    /// forgets it and goes back to its list.
    func test_more_forgetsConversations_whenProjectsGoAway() {
        let nav = AppShellNavigation()
        nav.tab = .conversations
        XCTAssertEqual(nav.barTab, .more)
        nav.selectBarTab(.decisions)
        nav.missionsSupported = false
        nav.selectBarTab(.more)
        XCTAssertEqual(nav.tab, .more)
    }

    /// Projects on the bar until the journal says it has none: a user on
    /// Projects then lands on Conversations, now in the bar. A journal that
    /// gains projects puts Conversations back under More.
    func test_conversations_followsProjectsSupport() {
        let nav = AppShellNavigation()
        XCTAssertEqual(nav.tab, .missions, "the app opens on Projects")
        XCTAssertEqual(nav.barTab, .missions)
        nav.missionsSupported = false
        XCTAssertEqual(nav.tab, .conversations)
        XCTAssertEqual(nav.barTab, .conversations, "Conversations is in the bar")
        XCTAssertFalse(nav.conversationsIsUnderMore)
        nav.missionsSupported = true
        XCTAssertEqual(nav.tab, .conversations)
        XCTAssertEqual(nav.barTab, .more, "Conversations is back under More")
        XCTAssertTrue(nav.conversationsIsUnderMore)
        nav.selectBarTab(.decisions)
        nav.selectBarTab(.more)
        XCTAssertEqual(nav.tab, .conversations, "More remembers it")
    }

    /// A launch notification lands on Projects before the journal answers
    /// `/missions`; on a journal without projects the chat it opened moves
    /// to Conversations with the user.
    func test_aJumpOnProjects_followsTheUser_whenProjectsGoAway() {
        let nav = AppShellNavigation()
        nav.chatPath = ["!old:s"]
        nav.openChat("!r:s")
        XCTAssertEqual(nav.missionsPath, ["!r:s"])
        nav.missionsSupported = false
        XCTAssertEqual(nav.tab, .conversations)
        XCTAssertEqual(nav.chatPath, ["!old:s", "!r:s"], "the chat the notification opened is on screen, on top")
        XCTAssertEqual(nav.missionsPath, [])

        // Memories and timeline lists are Projects' own pages: the stack
        // stops at the first one.
        let memories = AppShellNavigation()
        memories.openMemories()
        memories.openMemory("rule")
        memories.missionsSupported = false
        XCTAssertEqual(memories.tab, .conversations)
        XCTAssertEqual(memories.chatPath, [], "no Memories page posing as a chat")

        let mixed = AppShellNavigation()
        mixed.missionsPath = [MissionRoute(id: "ms_1").pathValue, "!r:s", MemoriesRoute.list, "!s:s"]
        mixed.missionsSupported = false
        XCTAssertEqual(mixed.chatPath, [MissionRoute(id: "ms_1").pathValue, "!r:s"])

        // On the Coordinator with Projects as its way back: the chat moves
        // too, the Coordinator stays, and Back lands on it.
        let viaCoordinator = AppShellNavigation()
        viaCoordinator.coordinatorConvoID = "!coord:s"
        viaCoordinator.openChat("!r:s")
        viaCoordinator.openChat("!coord:s")
        XCTAssertEqual(viaCoordinator.tab, .coordinator)
        viaCoordinator.missionsSupported = false
        XCTAssertEqual(viaCoordinator.tab, .coordinator, "the Coordinator stays on screen")
        XCTAssertEqual(viaCoordinator.chatPath, ["!r:s"])
        viaCoordinator.returnFromCoordinator()
        XCTAssertEqual(viaCoordinator.tab, .conversations)
        XCTAssertEqual(viaCoordinator.chatPath, ["!r:s"], "Back returns to the notification's chat")

        // Projects coming back before Back: Back still goes where the chat
        // went, and a chat auto-opened meanwhile stays beneath it.
        let flapping = AppShellNavigation()
        flapping.coordinatorConvoID = "!coord:s"
        flapping.openChat("!r:s")
        flapping.openChat("!coord:s")
        flapping.autoOpenChat("!new:s")
        flapping.missionsSupported = false
        XCTAssertEqual(flapping.chatPath, ["!new:s", "!r:s"])
        flapping.missionsSupported = true
        flapping.returnFromCoordinator()
        XCTAssertEqual(flapping.tab, .conversations)
        XCTAssertEqual(flapping.chatPath, ["!new:s", "!r:s"])

        // What the jump opened ends on top even when Conversations already
        // holds it: a shared page repeats, a shared chat is popped back to.
        let item = ItemRoute(id: "it_1").pathValue
        let shared = AppShellNavigation()
        shared.chatPath = [item, "!old:s"]
        shared.missionsPath = [item]
        shared.missionsSupported = false
        XCTAssertEqual(shared.chatPath, [item, "!old:s", item])

        let sharedChat = AppShellNavigation()
        sharedChat.chatPath = ["!a:s", "!r:s", "!b:s"]
        sharedChat.missionsPath = ["!r:s", item]
        sharedChat.missionsSupported = false
        XCTAssertEqual(sharedChat.chatPath, ["!a:s", "!r:s", item])
    }

    /// The bar shows More while Conversations, Boxes or Settings is on
    /// screen; tapping More then keeps the page, and any other tab leaves it.
    func test_morePages_selectMoreInTheBar() {
        let nav = AppShellNavigation()
        XCTAssertEqual(AppShellNavigation.barTabs(missionsSupported: true), [.coordinator, .decisions, .missions, .more, .search])
        XCTAssertEqual(AppShellNavigation.moreEntries(missionsSupported: true), [.conversations, .boxes, .settings])
        XCTAssertEqual(AppShellNavigation.moreEntries(missionsSupported: false), [.boxes, .settings])
        nav.selectBarTab(.more)
        XCTAssertEqual(nav.tab, .more)
        nav.tab = .conversations
        XCTAssertEqual(nav.barTab, .more)
        nav.selectBarTab(.more)
        XCTAssertEqual(nav.tab, .conversations, "tapping More keeps the page on show")
        nav.selectBarTab(.decisions)
        XCTAssertEqual(nav.tab, .decisions)
        XCTAssertTrue(AppShellNavigation().isAtRoot)
        nav.tab = .more
        XCTAssertTrue(nav.isAtRoot, "the More list has no stack")
    }

    // A left drag that starts on a row with swipe-to-archive moves only
    // the row; a right drag from the same row still switches tabs.
    func test_rootSwipe_leavesALeftDragOnASwipeToArchiveRowToTheRow() {
        let nav = AppShellNavigation()
        nav.tab = .decisions
        XCTAssertFalse(nav.swipeRoot(translation: CGSize(width: -200, height: 0), startedOnTrailingRowSwipe: true))
        XCTAssertEqual(nav.tab, .decisions, "the row archives, the tab stays")
        XCTAssertTrue(nav.swipeRoot(translation: CGSize(width: 200, height: 0), startedOnTrailingRowSwipe: true))
        XCTAssertEqual(nav.tab, .coordinator, "a right drag on the row is not the row's")
        XCTAssertTrue(nav.swipeRoot(translation: CGSize(width: -200, height: 0), startedOnTrailingRowSwipe: false))
        XCTAssertEqual(nav.tab, .decisions, "a left drag off the rows still switches")
    }

    // A right drag that starts on a row with swipe-to-mark-read moves only
    // the row; a left drag from the same row still switches tabs.
    func test_rootSwipe_leavesARightDragOnAMarkReadRowToTheRow() {
        let nav = AppShellNavigation()
        nav.tab = .decisions
        XCTAssertFalse(nav.swipeRoot(translation: CGSize(width: 200, height: 0), startedOnLeadingRowSwipe: true))
        XCTAssertEqual(nav.tab, .decisions, "the row marks, the tab stays")
        XCTAssertTrue(nav.swipeRoot(translation: CGSize(width: -200, height: 0), startedOnLeadingRowSwipe: true))
        XCTAssertNotEqual(nav.tab, .decisions, "a left drag on the row is not its leading swipe's")
    }

    func test_rootSwipe_ignoresShortOrVerticalDrags_andNonRootStacks() {
        let nav = AppShellNavigation()
        XCTAssertFalse(nav.swipeRoot(translation: CGSize(width: -60, height: 0)), "below the threshold")
        XCTAssertFalse(nav.swipeRoot(translation: CGSize(width: -120, height: 200)), "a list scroll")
        XCTAssertEqual(nav.tab, .missions)
        nav.missionsPath = ["!r:s"]
        XCTAssertFalse(nav.swipeRoot(translation: CGSize(width: 120, height: 0)), "inside a chat the pager owns the drag")
        XCTAssertEqual(nav.tab, .missions)
        nav.missionsPath = []
        nav.tab = .decisions
        nav.decisionsPath = [ItemRoute(id: "it_1").pathValue]
        XCTAssertFalse(nav.swipeRoot(translation: CGSize(width: 120, height: 0)), "inside an item detail too")
        XCTAssertEqual(nav.tab, .decisions)
    }

    /// The Coordinator is the FIRST tab again.
    func test_tabOrder_putsTheCoordinatorFirst() {
        XCTAssertEqual(AppShellNavigation.barTabs(missionsSupported: true).first, .coordinator)
        XCTAssertEqual(AppShellNavigation().tab, .missions, "the app opens on Projects")
    }

    /// The user: "it's only a swipe or two away" — a root swipe right from
    /// Decisions lands on the Coordinator, with or without a Missions tab.
    func test_rootSwipe_reachesTheCoordinatorTab() {
        let nav = AppShellNavigation()
        nav.tab = .decisions
        XCTAssertTrue(nav.swipeRoot(translation: CGSize(width: 120, height: 0)))
        XCTAssertEqual(nav.tab, .coordinator)
        XCTAssertFalse(nav.swipeRoot(translation: CGSize(width: 120, height: 0)), "nothing left of the first tab")

        let old = AppShellNavigation()
        old.missionsSupported = false
        old.tab = .decisions
        XCTAssertTrue(old.swipeRoot(translation: CGSize(width: 120, height: 0)))
        XCTAssertEqual(old.tab, .coordinator)

        nav.coordinatorPath = ["!child:s"]
        XCTAssertFalse(nav.swipeRoot(translation: CGSize(width: -120, height: 0)), "a pushed chat owns the drag")
    }

    /// Every route into the Coordinator's conversation selects its tab at
    /// the root — it never mounts in Conversations as a second copy.
    func test_everyRouteToTheCoordinator_selectsItsTab() {
        let entries: [@MainActor (AppShellNavigation) -> Void] = [
            { $0.openChat("!coord:s") },
            { $0.openConversation(fromDecisions: "!coord:s") },
            { $0.openConversation(fromMissions: "!coord:s") },
            { $0.setChatPath(["!other:s", "!coord:s", "item/abc"]) },
        ]
        for open in entries {
            let nav = AppShellNavigation()
            nav.coordinatorConvoID = "!coord:s"
            nav.tab = .decisions
            nav.chatPath = ["!other:s"]
            nav.coordinatorPath = ["!child:s"]
            open(nav)
            XCTAssertEqual(nav.tab, .coordinator)
            XCTAssertEqual(nav.coordinatorPath, [], "lands at the Coordinator's root")
            XCTAssertEqual(nav.chatPath, ["!other:s"], "Conversations keeps what was beneath, never the Coordinator")
        }
    }

    /// Every jump to the Coordinator from another tab leaves a way back to
    /// that tab, where the page it came from is still on the stack: Back
    /// behaves as it does for every other conversation.
    func test_everyRouteToTheCoordinator_fromAnotherTab_leavesAWayBack() {
        let entries: [@MainActor (AppShellNavigation) -> Void] = [
            { $0.openChat("!coord:s") },
            { $0.openConversationLink("!coord:s") },
            { $0.openConversation(fromDecisions: "!coord:s") },
            { $0.setPath(["item/abc", "!coord:s"], on: .decisions) },
        ]
        for open in entries {
            let nav = AppShellNavigation()
            nav.coordinatorConvoID = "!coord:s"
            nav.tab = .decisions
            nav.decisionsPath = ["item/abc"]
            open(nav)
            XCTAssertEqual(nav.tab, .coordinator)
            XCTAssertEqual(nav.coordinatorReturnTab, .decisions)
            nav.returnFromCoordinator()
            XCTAssertEqual(nav.tab, .decisions)
            XCTAssertEqual(nav.decisionsPath, ["item/abc"], "back on the item the jump came from")
            XCTAssertNil(nav.coordinatorReturnTab, "leaving the tab ends the way back")
        }
    }

    /// Chosen in the tab bar, the Coordinator is a tab root: no Back.
    /// Leaving it, by any route, ends a way back it had.
    func test_theCoordinatorTabChosenByTheUser_hasNoWayBack() {
        let nav = AppShellNavigation()
        nav.coordinatorConvoID = "!coord:s"
        nav.tab = .coordinator
        XCTAssertNil(nav.coordinatorReturnTab)
        nav.returnFromCoordinator()
        XCTAssertEqual(nav.tab, .coordinator, "nothing to go back to")

        nav.tab = .conversations
        nav.openChat("!coord:s")
        XCTAssertEqual(nav.coordinatorReturnTab, .conversations)
        nav.tab = .missions
        nav.tab = .coordinator
        XCTAssertNil(nav.coordinatorReturnTab, "the tab bar, not a jump, brought it back")
    }

    /// A second jump while already on the Coordinator (a notification for
    /// it, say) keeps the way back the first one left.
    func test_aSecondJumpOnTheCoordinator_keepsTheWayBack() {
        let nav = AppShellNavigation()
        nav.coordinatorConvoID = "!coord:s"
        nav.tab = .missions
        nav.openChat("!coord:s")
        nav.openChat("!coord:s")
        XCTAssertEqual(nav.coordinatorReturnTab, .missions)
    }

    /// Back to Projects once the journal turns out to have no Missions
    /// tab lands on Conversations instead.
    func test_returnFromTheCoordinator_toAMissingProjectsTab_landsOnConversations() {
        let nav = AppShellNavigation()
        nav.coordinatorConvoID = "!coord:s"
        nav.tab = .missions
        nav.openChat("!coord:s")
        nav.missionsSupported = false
        nav.returnFromCoordinator()
        XCTAssertEqual(nav.tab, .conversations)
    }

    /// A second copy pushed onto the Coordinator tab's own stack pops it
    /// to its root.
    func test_coordinatorPathSetter_popsASecondCopyToTheRoot() {
        let nav = AppShellNavigation()
        nav.coordinatorConvoID = "!coord:s"
        nav.setCoordinatorPath(["item/abc", "!coord:s"])
        XCTAssertEqual(nav.coordinatorPath, [])
        nav.setCoordinatorPath(["!child:s"])
        XCTAssertEqual(nav.coordinatorPath, ["!child:s"])
    }

    /// Selecting the Coordinator evicts the same conversation from
    /// Conversations (a path written directly, not via the setter): two
    /// ChatViews would share one cached ChatViewModel.
    func test_selectingTheCoordinator_evictsTheSameChatFromConversations() {
        let nav = AppShellNavigation()
        nav.coordinatorConvoID = "!coord:s"
        nav.chatPath = ["!other:s", "!coord:s", "item/abc"]
        nav.selectCoordinator()
        XCTAssertEqual(nav.chatPath, ["!other:s"])
        XCTAssertEqual(nav.tab, .coordinator)
    }

    /// Final review C2: assigning a chat open in Conversations cuts it (and
    /// everything above it) from that stack. When Conversations is the tab
    /// on screen it moves to the Coordinator tab; on another tab it only
    /// cuts. A new Coordinator starts at its root; re-assigning is a no-op.
    func test_assigningTheOpenChat_movesItToTheCoordinatorTab() {
        let nav = AppShellNavigation()
        nav.tab = .conversations
        nav.chatPath = ["!a:s", "!x:s", "item/abc"]
        nav.coordinatorPath = ["!child:s"]
        nav.coordinatorConvoID = "!x:s"
        XCTAssertEqual(nav.chatPath, ["!a:s"])
        XCTAssertEqual(nav.coordinatorPath, [])
        XCTAssertEqual(nav.tab, .coordinator)

        nav.chatPath = ["!a:s", "!b:s"]
        nav.tab = .conversations
        nav.coordinatorConvoID = "!x:s"
        XCTAssertEqual(nav.chatPath, ["!a:s", "!b:s"])
        XCTAssertEqual(nav.tab, .conversations)

        let away = AppShellNavigation()
        away.tab = .decisions
        away.chatPath = ["!y:s"]
        away.coordinatorConvoID = "!y:s"
        XCTAssertEqual(away.chatPath, [], "cut from the stack the TabView keeps mounted")
        XCTAssertEqual(away.tab, .decisions, "a remote assignment never yanks the user off another tab")

        let untouched = AppShellNavigation()
        untouched.chatPath = ["!a:s"]
        untouched.coordinatorConvoID = "!z:s"
        XCTAssertEqual(untouched.chatPath, ["!a:s"])
        XCTAssertEqual(untouched.tab, .missions)
    }

    /// The TabView keeps both stacks mounted, so a chat pushed on one is cut
    /// from the other (with everything above it): one cached ChatViewModel
    /// never backs two ChatViews, whose tab-switch disappear would stop the
    /// stream the other copy shows (Bugbot, PR #197). Item routes are pages
    /// and never count.
    func test_aChatNeverMountsOnBothStacks() {
        let nav = AppShellNavigation()
        nav.tab = .conversations
        nav.coordinatorConvoID = "!coord:s"
        nav.chatPath = ["!a:s", "!b:s", "item/x"]
        nav.setCoordinatorPath(["!s", "item/y", "!b:s"])
        XCTAssertEqual(nav.chatPath, ["!a:s"], "cut at the first shared chat, with everything above it")
        nav.setCoordinatorPath(["!s", "item/y", "!b:s", "item/x"])
        XCTAssertEqual(nav.chatPath, ["!a:s"], "an item route is not a chat and evicts nothing")

        nav.setChatPath(["!a:s", "!s"])
        XCTAssertEqual(nav.coordinatorPath, [], "the Coordinator tab's copy is cut")

        nav.coordinatorPath = ["!c:s", "!t:s"]
        nav.openChat("!t:s")
        XCTAssertEqual(nav.tab, .conversations)
        XCTAssertEqual(nav.chatPath, ["!a:s", "!s", "!t:s"])
        XCTAssertEqual(nav.coordinatorPath, ["!c:s"], "a jump cuts the other tab's copy too")

        nav.coordinatorPath = ["!u:s"]
        nav.tab = .missions
        nav.openConversation(fromMissions: "!u:s")
        XCTAssertEqual(nav.missionsPath, ["!u:s"])
        XCTAssertEqual(nav.chatPath, ["!a:s", "!s", "!t:s"])
        XCTAssertEqual(nav.coordinatorPath, [], "and so does Open conversation")
    }

    /// A session the Coordinator starts auto-opens in Conversations without
    /// pulling the user off the Coordinator tab; elsewhere it pushes onto
    /// the tab the user is on, as any jump does. Already open on the Coordinator's stack, it is
    /// left where the user is looking at it.
    func test_autoOpen_staysOnTheCoordinatorTab() {
        let nav = AppShellNavigation()
        nav.coordinatorConvoID = "!coord:s"
        nav.tab = .coordinator
        nav.chatPath = ["!old:s"]
        nav.autoOpenChat("!spawned:s")
        XCTAssertEqual(nav.tab, .coordinator)
        XCTAssertEqual(nav.chatPath, ["!spawned:s"])

        nav.setCoordinatorPath(["!s", "item/y"])
        nav.autoOpenChat("!s")
        XCTAssertEqual(nav.chatPath, ["!spawned:s"], "never mounted a second time")
        XCTAssertEqual(nav.coordinatorPath, ["!s", "item/y"])

        nav.tab = .decisions
        nav.autoOpenChat("!n:s")
        XCTAssertEqual(nav.tab, .decisions)
        XCTAssertEqual(nav.decisionsPath, ["!n:s"])
    }

    /// A session an agent or a routine started used to
    /// open over whatever he was doing. It must change nothing — not the
    /// tab, not any stack — and only be marked new in the list.
    func test_sessionNotStartedHere_changesNothing_andIsMarkedNew() {
        let nav = AppShellNavigation()
        nav.coordinatorConvoID = "!coord:s"
        for tab in AppTab.allCases {
            nav.tab = tab
            nav.chatPath = ["!reading:s"]
            nav.coordinatorPath = ["!sub:s"]
            nav.decisionsPath = [ItemRoute(id: "it_1").pathValue]
            nav.missionsPath = ["mission/7"]

            let markNew = nav.conversationBorn(NewConversation(id: "!spawned:s", startedHere: false))

            XCTAssertTrue(markNew, "the list shows it arrived")
            XCTAssertEqual(nav.tab, tab, "the tab on screen stays on screen")
            XCTAssertEqual(nav.chatPath, ["!reading:s"], "the open chat stays open")
            XCTAssertEqual(nav.coordinatorPath, ["!sub:s"])
            XCTAssertEqual(nav.decisionsPath, [ItemRoute(id: "it_1").pathValue])
            XCTAssertEqual(nav.missionsPath, ["mission/7"])
        }
    }

    /// A quiet arrival already open on the Projects or Decisions stack is
    /// on screen too.
    func test_quietArrivalHostedOnAPagedStack_isNotMarkedNew() {
        let nav = AppShellNavigation()
        nav.missionsPath = ["mission/m1", "!open:s"]
        nav.decisionsPath = ["item/it_1", "!other:s"]
        XCTAssertFalse(nav.conversationBorn(NewConversation(id: "!open:s", startedHere: false)))
        XCTAssertFalse(nav.conversationBorn(NewConversation(id: "!other:s", startedHere: false)))
    }

    /// A session the user started from this device still opens, by the
    /// same rules as before, and needs no marker.
    func test_sessionStartedHere_stillOpens() {
        let nav = AppShellNavigation()
        nav.tab = .decisions
        nav.chatPath = ["!old:s"]
        let markNew = nav.conversationBorn(NewConversation(id: "!mine:s", startedHere: true))
        XCTAssertFalse(markNew)
        XCTAssertEqual(nav.tab, .decisions)
        XCTAssertEqual(nav.decisionsPath, ["!mine:s"])
    }

    /// One already on screen is not new: the user is looking at it.
    func test_quietArrivalAlreadyOnScreen_isNotMarkedNew() {
        let nav = AppShellNavigation()
        nav.chatPath = ["!open:s"]
        nav.setCoordinatorPath(["!sub:s"])
        XCTAssertFalse(nav.conversationBorn(NewConversation(id: "!open:s", startedHere: false)))
        XCTAssertFalse(nav.conversationBorn(NewConversation(id: "!sub:s", startedHere: false)))
        XCTAssertEqual(nav.chatPath, ["!open:s"])
        XCTAssertEqual(nav.coordinatorPath, ["!sub:s"])
    }

    func test_pushDecision_appendsToTheDecisionsStack() {
        let nav = AppShellNavigation()
        nav.tab = .conversations
        nav.pushDecision("it_9")
        XCTAssertEqual(nav.decisionsPath, [ItemRoute(id: "it_9").pathValue])
        XCTAssertEqual(nav.tab, .conversations, "pushing a decision never changes the tab")
    }

    // MARK: Voice-note pill

    func test_voiceNotePill_returnsToItsConversation() {
        let nav = AppShellNavigation()
        nav.tab = .missions
        nav.missionsPath = ["mission/m1"]
        nav.openVoiceNoteTarget(.conversation("!r:s"))
        XCTAssertEqual(nav.tab, .missions)
        XCTAssertEqual(nav.missionsPath, ["mission/m1", "!r:s"], "Back returns to the page Alice was browsing")
    }

    func test_voiceNotePill_returnsToItsItem_whereTheUserIs_withoutStackingIt() {
        let nav = AppShellNavigation()
        nav.tab = .conversations
        nav.openVoiceNoteTarget(.item("it_7"))
        XCTAssertEqual(nav.tab, .conversations)
        XCTAssertEqual(nav.chatPath, [ItemRoute(id: "it_7").pathValue])
        nav.openVoiceNoteTarget(.item("it_7"))
        XCTAssertEqual(nav.chatPath, [ItemRoute(id: "it_7").pathValue], "already on top: not pushed twice")
        nav.tab = .settings
        nav.openVoiceNoteTarget(.item("it_7"))
        XCTAssertEqual(nav.tab, .decisions, "Settings carries no items: For you does")
        XCTAssertEqual(nav.decisionsPath, [ItemRoute(id: "it_7").pathValue])
    }

    // MARK: - Go to number

    /// A number that names an item opens it on the tab the field was
    /// opened from, so Back returns there.
    func test_goToNumber_item_opensWhereTheUserIs() {
        let nav = AppShellNavigation()
        nav.tab = .missions
        nav.missionsPath = ["project/pj_1"]
        nav.openNumberTarget(.item(id: "it_7"))
        XCTAssertEqual(nav.tab, .missions)
        XCTAssertEqual(nav.missionsPath, ["project/pj_1", ItemRoute(id: "it_7").pathValue])
        XCTAssertEqual(nav.decisionsPath, [])
    }

    /// A mission (or a milestone's mission) pushes onto the tab the field
    /// was opened from, as its link would, and so does a project.
    func test_goToNumber_page_opensAsItsLinkWould() {
        let nav = AppShellNavigation()
        nav.tab = .decisions
        nav.openNumberTarget(.page(.mission(id: "ms_1")))
        XCTAssertEqual(nav.tab, .decisions)
        XCTAssertEqual(nav.decisionsPath, [MissionRoute(id: "ms_1").pathValue])

        nav.openNumberTarget(.page(.project(id: "pj_1")))
        XCTAssertEqual(nav.tab, .decisions)
        XCTAssertEqual(nav.decisionsPath, [MissionRoute(id: "ms_1").pathValue, ProjectStoryRoute(id: "pj_1").pathValue])
    }

    // MARK: - Search tab

    /// What a Search result opens rides the Search tab's own stack, so
    /// Back returns to the results.
    func test_searchResults_openOnTheSearchStack() {
        let nav = AppShellNavigation()
        nav.tab = .search
        nav.openNumberTarget(.item(id: "it_7"))
        XCTAssertEqual(nav.tab, .search)
        XCTAssertEqual(nav.searchPath, [ItemRoute(id: "it_7").pathValue])

        nav.openNumberTarget(.page(.mission(id: "ms_1")))
        nav.openChat("!r:s")
        XCTAssertEqual(nav.searchPath, [ItemRoute(id: "it_7").pathValue, MissionRoute(id: "ms_1").pathValue, "!r:s"])
        XCTAssertEqual(nav.chatPath, [])
        XCTAssertFalse(nav.isAtRoot)
    }

    /// A memory opens where Memories lives, on the Projects tab.
    func test_searchMemory_opensUnderProjects() {
        let nav = AppShellNavigation()
        nav.tab = .search
        nav.openMemories()
        nav.openMemory("deploy-rules")
        XCTAssertEqual(nav.tab, .missions)
        XCTAssertEqual(nav.missionsPath, [MemoriesRoute.list, MemoryRoute(id: "deploy-rules").pathValue])
    }

    /// The Search tab is reached by its button, never by a root swipe.
    func test_rootSwipe_neverLandsOnOrLeavesSearch() {
        let nav = AppShellNavigation()
        nav.tab = .conversations
        XCTAssertFalse(nav.swipeRoot(translation: CGSize(width: -120, height: 0)))
        XCTAssertEqual(nav.tab, .conversations)
        nav.tab = .search
        XCTAssertFalse(nav.swipeRoot(translation: CGSize(width: 120, height: 0)))
        XCTAssertEqual(nav.tab, .search)
    }
}
