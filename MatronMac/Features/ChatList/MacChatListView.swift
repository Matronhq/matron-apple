import SwiftUI
import AppKit
import os
import MatronChat
import MatronDesignSystem
import MatronJournal
import MatronModels
import MatronPush
import MatronSearch
import MatronViewModels

/// Un-gated breadcrumbs for detail-column lifecycle anomalies. The
/// 2026-07-13 19:12 incident showed three fresh ChatViewModel boots in
/// 20 seconds (chat panel blanking while a 2000-item room re-mapped from
/// scratch) with nothing recording WHY the detail column remounted —
/// selection churn, the search-branch swap, and auto-open were all
/// indistinguishable after the fact.
private let listLogger = Logger(subsystem: "chat.matron", category: "mac-chat-list")

/// Mac chat-list screen — the sidebar column of a `NavigationSplitView`
/// hosting a placeholder detail column until Task 14c lands `MacChatView`.
///
/// Selection is held as a `ChatSummary.ID` (a `String`) so the binding
/// survives snapshot updates. Phase 1 used the id; Phase 2 / Task 13c
/// briefly switched to the full `ChatSummary` struct, but `ChatSummary`
/// auto-synthesises `Hashable` from *all* stored properties — including
/// `lastActivity` and `unreadCount` — so any new snapshot with updated
/// values for those fields produced a `ChatSummary` whose hash didn't
/// match the stored selection, silently breaking the binding (round-3
/// bugbot finding #6). The id is a stable `String`, so re-selecting the
/// same room across snapshots works as long as the row exists. The
/// detail column looks up the full `ChatSummary` from `viewModel.groups`
/// when it needs the bot identity / title.
///
/// The sidebar draws `MacChatSidebarList`, the AppKit list
/// (`MacSidebarAppKitList`) with its own right-click menu.
struct MacChatListView: View {
    @State var viewModel: ChatListViewModel
    /// Per-room chat/composer view models, cached for the life of this
    /// screen. `chatDetail(for:)` used to construct fresh instances on
    /// every mount, so ANY detail-column remount (selection churn during
    /// a sidebar rebuild, the search branch swap) rebooted the timeline
    /// from zero — the panel sat blank for seconds while a large room
    /// re-mapped (2026-07-13 19:12 incident: three boots in 20s, one
    /// with 2106 items). A remount now rebinds to the live VM: `items`
    /// survive `stop()`, so the previous content paints on the first
    /// frame and the restarted stream just refreshes it.
    @State private var vmCache = ChatVMCache()
    @Environment(\.appDependencies) private var deps
    @Environment(\.currentSession) private var session
    #if DEBUG
    @Environment(\.openSettings) private var openSettings
    #endif
    @State private var selectedSummaryID: ChatSummary.ID?
    @State private var showingNewChat = false
    /// The Archived sheet, opened from the button under the sidebar.
    @State private var showingArchived = false
    /// The chat detail's pane route — the tasks-and-decisions pane with
    /// its push stack, or an open sub-chat — per WINDOW (spec 2026-09-23
    /// §3). Lives HERE, not in `MacChatView` (which is `.id(id)`-keyed per
    /// selection and torn down on every conversation switch), so it
    /// survives a switch and is part of the place the Back/Forward
    /// history records. Tagged with its owning conversation: each chat
    /// reads it through `paneRouteBinding(for:)`, which shows a non-owner
    /// the switch reset. `MacChatView` keeps its local states in step
    /// through that binding. (Replaces the I5-era `itemsPaneOpen` Bool.)
    @State private var paneRoute = MacOwnedPaneRoute()
    /// The window's Back/Forward history (spec 2026-09-23 §2, §4). Fed by
    /// `recordPlace` from the `onChange` on `currentPlace`; read from the
    /// body only through `canGoBack` / `canGoForward` (the two buttons).
    @State private var history = MacNavigationHistory()
    /// The place Back/Forward last restored: while it is still the current
    /// place, a chat landing there reopens no remembered panel.
    @State private var lastRestoredPlace: MacPlace?
    /// A panel the chat on screen is reopening as it opens: recorded as
    /// part of the landing, not as a new step (`record(_:in:reopening:)`).
    @State private var panelReopen: MacPanelReopen?
    /// Conversation links in message bodies and their pills, per window: titles from the journal store, and a tap on one
    /// shows that conversation through `showConversation` — the path search
    /// hits and notification taps take — so the history records it.
    @State private var conversationLinkHost = ConversationLinkHost()
    /// Mission and project links (`matron://mission/<n>`,
    /// `matron://project/<n>`), per window: a tap shows that page through
    /// `showMission` / `showProject`, so the history records it.
    @State private var pageLinkRelay = MatronPageLinkRelay()
    /// The host for shareable tracker links; set per session.
    @State private var trackerNumberLinks: TrackerNumberLinks?
    /// Another person's shareable link, open read-only in a sheet.
    @State private var sharedLink: SharedTrackerLinkViewModel?
    @State private var incomingLinks = IncomingTrackerLinks.shared
    /// A conversation Back/Forward restored after it left the list (see
    /// `restore`). Shown as "Select a chat" while it's selected and still
    /// absent; a rejoin brings its summary back and it opens again.
    @State private var staleRestoredID: String?
    /// A Coordinator place Back/Forward restored after the Coordinator
    /// changed: the page can only show the live one, so the window keeps
    /// presenting this place until the user acts — see `presentedPlace`.
    @State private var staleCoordinatorPlace: MacPlace?
    /// App shell (spec §5): which top-level surface the sidebar's nav
    /// column has selected. Internal (not private) so tests can read the
    /// default. Also driven by ⌘1…⌘4 via the command bus.
    @State var nav: MacNav = .conversations
    /// The app's one voice-note recording, for the window's pill.
    @Environment(VoiceNoteSession.self) private var voiceNotes: VoiceNoteSession?
    /// The per-session Decisions view model (`ItemsPanelViewModel(convoID:
    /// nil)`): created and started once the session resolves, kept
    /// running whichever entry is selected so the badge is live, stopped
    /// in `onDisappear` (sign-out tears this view down).
    @State private var decisionsVM: ItemsPanelViewModel?
    @State private var decisionsPaneState = MacItemsPaneState(surfaceName: "decisions")
    @State private var selectedDecisionID: String?
    /// The Decisions rows' origin labels, kept warm for the session by
    /// `MacOriginLabelsFeed` (mounted with the lifecycle wiring).
    @State private var decisionsOriginLabels = MacOriginLabels()
    /// The per-session Missions dashboard view model, started/stopped the
    /// same way as `decisionsVM` so the nav badge stays live across
    /// entries; its roster poll and detail refresh run only while the
    /// dashboard is on screen (`MacMissionsDashboard`).
    @State private var missionsVM: MissionsDashboardViewModel?
    /// Mirrors `missionsVM?.isSupported`, treating `nil` (VM absent, or
    /// its own `isSupported` not yet known) the same way `isSupported ==
    /// nil` is treated everywhere else — as supported, not hidden — so
    /// this defaults `true` (CodeRabbit #209 fix round 2, H2: a `false`
    /// default only ever deferred showing the entry by the one tick
    /// between VM creation and `supportedStream()`'s first, optimistic
    /// yield, and diverged from how `DecisionsListView.Model.isSupported`
    /// treats its own `nil`). Wired by
    /// `.onChange(of: missionsVM?.isSupported)`; kept as its own `@State`
    /// (rather than read inline) because `setMissionsSupported` is the
    /// one place, mirroring iOS `AppShellNavigation.missionsSupported`'s
    /// `didSet`, that walks a selected `.missions` `nav` back to
    /// `.conversations` the instant support is PROVEN false.
    @State private var missionsSupported = true
    @State private var selectedMissionID: String?
    /// The project page's view model, kept across the page's unmounts
    /// (a mission page replaces it) so Back reuses it and its detail-pass
    /// throttle applies (PR4 review M1). Reset with the session.
    @State private var projectPageSlot = MacProjectPageSlot<ProjectDetailViewModel>()
    /// The Projects timeline: built on the first visit to Projects, which
    /// shows its loading state until the journal answers
    /// (`MacTimelineHost.swift`).
    @State private var timeline = MacTimelineState()
    /// The Memories entry's view model (spec 2026-09-27 memories). Built
    /// with the session but loads nothing until the Memories column
    /// appears, so an older journal's 404 stays on that entry.
    @State private var memoriesVM: MemoriesViewModel?
    /// The Memories entry's "On your boxes" section. Built with the
    /// session; asks no box until the Memories column appears.
    @State private var localMemoriesVM: LocalMemoriesViewModel?
    @State private var selectedMemory: MacMemorySelection?
    /// Set when a mission page was opened from a conversation title, so the
    /// page can offer a way back to it.
    @State private var missionBackConvoID: String?
    /// Phase 6 (Search): the shared search VM, built once the session + index
    /// resolve and the chat list has loaded (so chat-title hits have a snapshot).
    /// A non-empty `searchModel.query` swaps the detail column for
    /// `MacSearchResultsView`. `focusSearch` is flipped by ⌘F ("Find in Chat").
    @State private var searchModel: SearchViewModel?
    @State private var focusSearch = false
    /// The Search page (Go ▸ Search…, ⌘K or ⌘J, and the nav column's
    /// Search entry): built once per session, so leaving the page and
    /// coming back shows the text and its results again.
    @State private var globalSearch: GlobalSearchViewModel?
    /// The Search page is over the detail column, whichever entry is
    /// selected. Any move to another place takes it down.
    @State private var searchPageShown = false
    /// The coordinator conversation (spec §5b). `session` arrives through
    /// the environment, so this can't be an `@AppStorage` with a per-user
    /// key; it mirrors the defaults key instead and refreshes on every
    /// `UserDefaults` change (Settings' Change/Clear). Read only through
    /// `coordinatorConvoID`.
    @State private var coordinatorSettingID: String?
    /// Whether the setting has been read from the cache yet — see
    /// `resolvedCoordinatorID` (Bugbot B2, PR #234).
    @State private var coordinatorResolved = false
    @State private var showingCoordinatorChooser = false
    @State private var coordinatorError: String?
    /// The Coordinator page's own view models: in the detail's LRU, eight
    /// other rooms would evict (and stop) the Coordinator's.
    @State private var coordinatorVMCache = ChatVMCache()
    /// The pinned desk chats' pages' view models (journal "Pinned desk
    /// chats"), kept apart from the detail's LRU for the Coordinator's
    /// reason: at most five desks, each keeps its transcript and draft.
    @State private var deskVMCache = ChatVMCache()
    /// "Pin to Sidebar…" / "Edit Pin…" sheet.
    @State private var pinEditTarget: MacPinEditTarget?
    /// The pin "Move Pin…" is choosing a new conversation for.
    @State private var movingPinID: String?
    @State private var pinError: String?
    /// Whether the detail's chat column is on screen, for ⌘F (review I3) —
    /// see `MacChatColumnPresence`.
    @State private var mainColumnPresence = MacChatColumnPresence()
    /// The window's markdown attachment preview: a side panel beside the
    /// detail column, opened from a `.md` file in any chat or item.
    @State private var markdownPreview = MarkdownPreviewModel()
    /// Sidebar visibility toggle — wired to `.matronCommand(.toggleSidebar)`
    /// so the menu-bar item / toolbar button / ⌘⇧S keyboard shortcut all
    /// flip the same state. `.automatic` is the system default (sidebar
    /// shown); `.detailOnly` collapses it.
    @State private var columnVisibility: NavigationSplitViewVisibility = .automatic
    /// Sign-out callback owned by `MatronMacApp`. Invoked by the
    /// `.onReceive(.signOut)` listener (this view is the active branch
    /// any time the user is signed in, so anchoring the listener here
    /// is reliable — the prior WindowGroup-root anchor silently dropped
    /// notifications when the `Group { … }`'s active branch changed
    /// type, which is what made File → Sign Out a no-op on macOS —
    /// Wave 6 / live-test #1).
    var onSignOut: (() -> Void)? = nil
    /// Latest user-facing connection state, fed by the host's
    /// `JournalSyncEngine.stateStream()`. `.running` hides the banner;
    /// `.connecting` / `.offline` render it. Drives
    /// `ConnectionStatusBanner` directly — no async glue inside the
    /// View, just a `@State` mirror of the upstream stream.
    @State private var connectionState: SyncBannerState = .connecting
    /// Tracks whether sync has ever been observed `.running` in
    /// this session, so the banner can pick "Connecting…" vs
    /// "Reconnecting…" copy. Sticky once true.
    @State private var hasEverConnected: Bool = false
    /// Planned stops and reconnects (the socket closes while nothing is
    /// visible) keep the banner away for a moment: see `QuietReconnect`.
    private let quietReconnect = QuietReconnect.shared
    @State private var quietDelayPassed = false

    /// Every chat-list summary, the Coordinator's included (it is left out
    /// of the list, not out of search or stale-restore checks). Used to
    /// seed the command palette's search. Hoisted into a typed property so the
    /// large `body` doesn't infer it inline — that tipped the Xcode 16.4
    /// type-checker over its time budget once the search-refresh
    /// `.onChange` was added.
    private var allChatSummaries: [ChatSummary] {
        viewModel.allSummaries
    }

    private func isStaleRestore(_ id: String) -> Bool {
        id == staleRestoredID && !allChatSummaries.contains { $0.id == id }
    }

    /// Hoisted for the same type-checker-budget reason as
    /// `allChatSummaries`: `searchModel?.query.isEmpty ?? true` inline in
    /// an `.onChange` broke Xcode 16.4's `body` type-check on CI.
    private var searchQueryIsEmpty: Bool {
        searchModel?.query.isEmpty ?? true
    }

    private func handleSelectionChange(_ old: ChatSummary.ID?, _ new: ChatSummary.ID?) {
        listLogger.notice("sidebar selection: \(old ?? "nil", privacy: .public) → \(new ?? "nil", privacy: .public)")
        // Navigating to a conversation — sidebar click, notification tap,
        // auto-open — means "show me that chat". While search results occupy
        // the detail column only a *result* click cleared the query, so a
        // sidebar click changed the selection underneath but left the results
        // panel covering the chat ("stuck on the search
        // results"). Clearing here swaps the detail back for every selection
        // source; the search-hit handlers' own clear becomes a no-op.
        // Every path that selects a conversation — sidebar click, deep link,
        // auto-open, search hit, "Open conversation" from Decisions — means
        // "show me that chat": bring the Conversations entry forward first.
        if new != nil { nav = .conversations }
        if new != nil { searchPageShown = false }
        if new != nil, searchQueryIsEmpty == false {
            searchModel?.query = ""
        }
        // Opening a conversation, by any route, ends its "New" marker.
        if let new { viewModel.markOpened(new) }
    }

    enum NewConversationArrival: Equatable {
        case open, markNew, ignore
    }

    /// What a conversation born live does to this window. One this device
    /// asked for opens. Any other never touches the selection: it is
    /// marked new in the sidebar, unless it is already the one on screen.
    static func arrival(of born: NewConversation, selected: String?) -> NewConversationArrival {
        if born.startedHere { return .open }
        return born.id == selected ? .ignore : .markNew
    }

    private func logDetailSwap(_ wasEmpty: Bool, _ isEmpty: Bool) {
        listLogger.notice("detail column swapped: \(isEmpty ? "search → chat" : "chat → search", privacy: .public)")
    }

    /// The sidebar column's content: the fixed nav column plus whichever
    /// list the selected entry shows. Hoisted out of `body` — with the
    /// width triple below it tipped Xcode 16.4's type-checker budget on
    /// CI ("unable to type-check this expression in reasonable time").
    @ViewBuilder
    private var sidebarStack: some View {
        HStack(spacing: 0) {
            // The badge counts are read inside the host, not here: they
            // move with live updates, and a read in this body would lay
            // the whole window out again each time one does.
            MacNavColumnHost(chats: viewModel, decisions: decisionsVM, missions: missionsVM,
                             selection: navEntrySelection,
                             missionsSupported: missionsSupported,
                             pins: pins,
                             successorHints: successorHints,
                             onPinAction: performPinAction,
                             onSearch: showSearchAction,
                             searchShown: searchPageShown)
            Divider()
            switch nav {
            case .conversations:
                sidebarColumn
            case .decisions:
                decisionsColumn
            case .memories:
                memoriesColumn
            case .missions where timelineShown:
                MacTimelineColumn(state: timeline, onSelect: selectTimelinePlace)
            case .coordinator, .missions, .desk, .boxes:
                // Full-width detail: the list column collapses to the nav
                // column alone (the width modifier below shrinks it, for
                // the entries `showsNavColumnOnly` names).
                Spacer(minLength: 0)
            }
        }
    }

    /// The detail column's narrowest. The window's 800 pt minimum still
    /// fits it beside the widest sidebar minimum (the list's 260 plus the
    /// nav column), so the window never lays out wider than itself; past
    /// that the sidebar shrinks instead of the detail spilling off the
    /// window's edge.
    static let detailMinWidth: CGFloat = 360

    /// Sidebar column min/ideal/max for a nav selection: the list keeps
    /// its 260/400/600 and the nav column adds its fixed 72 (spec §5); on
    /// the full-width entries (`showsNavColumnOnly`) only the nav column
    /// remains. A plain function rather than three inline ternaries so
    /// `body` stays inside the type-checker's budget (see `sidebarStack`).
    static func sidebarWidths(for nav: MacNav, timelineShown: Bool = false) -> (min: CGFloat, ideal: CGFloat, max: CGFloat) {
        let column = MacNavColumn.width
        if showsNavColumnOnly(nav, timelineShown: timelineShown) { return (column, column, column) }
        return (260 + column, 400 + column, 600 + column)
    }

    /// Whether the chat header, not the sidebar toolbar, draws the
    /// window's Back/Forward: on the full-width entries, whose sidebar has
    /// no toolbar room, and whenever the sidebar is collapsed, which takes
    /// its toolbar items with it. Back/Forward are never hidden: one of
    /// the two always draws them, greyed out with nowhere to go.
    static func headerCarriesNavigation(nav: MacNav, timelineShown: Bool = false,
                                        columnVisibility: NavigationSplitViewVisibility) -> Bool {
        showsNavColumnOnly(nav, timelineShown: timelineShown) || columnVisibility == .detailOnly
    }

    /// Entries whose detail takes the full width: the sidebar is the 72 pt
    /// nav column alone. The Coordinator page and
    /// Missions — the dashboard and the mission pages it opens (spec
    /// 2026-09-28 §3.1) — and Boxes, whose table needs the width and has
    /// no list to put beside it. With the timeline shown, Projects has a
    /// list column like For you. Must agree with `sidebarStack`: an entry
    /// that draws no list there and is missing here keeps an empty column.
    static func showsNavColumnOnly(_ nav: MacNav, timelineShown: Bool = false) -> Bool {
        nav.isChatPage || nav == .boxes || (nav == .missions && !timelineShown)
    }

    /// The place the shell's state describes (spec §1), normalised: only
    /// the fields the selected nav entry shows are carried, so a change
    /// to something off-screen (an auto-open moving the Conversations
    /// selection while a mission is read) is not a new place. "Select a
    /// chat" (`nil` selection) shows no pane, so it carries no route.
    /// The Coordinator page carries the Coordinator it shows, so a new
    /// Coordinator is a new place; with none set (the chooser) no pane.
    static func place(nav: MacNav, selectedSummaryID: String?, selectedMissionID: String?,
                      selectedDecisionID: String?, paneRoute: MacChatPaneRoute?,
                      coordinatorConvoID: String?, selectedMemory: MacMemorySelection? = nil,
                      timeline: MacTimelineNav.PlaceInput? = nil) -> MacPlace {
        switch nav {
        case .coordinator:
            let id = coordinatorConvoID.flatMap { $0.isEmpty ? nil : $0 }
            return MacPlace(detail: .coordinator(id: id, pane: id == nil ? nil : paneRoute))
        case .desk(let id):
            return MacPlace(detail: .desk(id: id, pane: paneRoute))
        case .conversations:
            return MacPlace(detail: .conversation(id: selectedSummaryID, pane: selectedSummaryID == nil ? nil : paneRoute))
        case .missions:
            return MacPlace(detail: MacTimelineNav.projectsDetail(selectedMissionID: selectedMissionID, timeline: timeline))
        case .decisions:
            return MacPlace(detail: .decision(id: selectedDecisionID))
        case .memories:
            return MacPlace(detail: .memory(selectedMemory))
        case .boxes:
            return MacPlace(detail: .boxes)
        }
    }

    /// The owned route after the window lands on `place` (spec §3).
    /// Landing on a chat that doesn't own the route (a click, ⌘1, a
    /// notification) claims the switch reset for it, so the old owner's
    /// pushed item or sub-chat can't resurface on a later click back
    /// (CodeRabbit, PR #233). A restore already set the owner to the
    /// place's chat, so it's kept as restored. A place that shows no chat
    /// drops the owner but keeps the route, so coming back to a chat by
    /// any means but Back resets like a click, and an open pane stays open
    /// on its list. The place itself never changes here: it reads the
    /// same `route(for:)` value either way.
    static func paneRoute(_ owned: MacOwnedPaneRoute, landingOn place: MacPlace) -> MacOwnedPaneRoute {
        guard let shown = place.displayedConversationID else {
            return owned.owner == nil ? owned : MacOwnedPaneRoute(owner: nil, route: owned.route)
        }
        guard shown != owned.owner else { return owned }
        return MacOwnedPaneRoute(owner: shown, route: owned.route(for: shown))
    }

    /// The route binding handed to the chat `id` shows. Reads resolve
    /// through `MacOwnedPaneRoute.route(for:)`, and writes claim the route
    /// for `id`.
    private func paneRouteBinding(for id: String) -> Binding<MacChatPaneRoute?> {
        Binding(
            get: { paneRoute.route(for: id) },
            set: { route in
                let next = MacOwnedPaneRoute(owner: id, route: route)
                if paneRoute != next { paneRoute = next }
            }
        )
    }

    private var currentPlace: MacPlace {
        let live = Self.place(nav: nav, selectedSummaryID: selectedSummaryID, selectedMissionID: selectedMissionID,
                              selectedDecisionID: selectedDecisionID,
                              paneRoute: paneRoute.route(for: Self.routeConvoID(nav: nav, coordinatorConvoID: coordinatorConvoID,
                                                                                selectedSummaryID: selectedSummaryID)),
                              coordinatorConvoID: coordinatorConvoID, selectedMemory: selectedMemory,
                              timeline: timelineShown ? timeline.placeInput : nil)
        return Self.presentedPlace(live: live, staleCoordinatorPlace: staleCoordinatorPlace, routeOwner: paneRoute.owner)
    }

    /// Whose width the Markdown panel keeps (the side-panel rule): the chat
    /// beside it (the Coordinator's, a desk's, the selected conversation),
    /// else one shared entry per page.
    static func markdownWidthKey(nav: MacNav, coordinatorConvoID: String?, selectedSummaryID: String?,
                                 searchPageShown: Bool) -> String {
        // The Search page covers the column from any entry.
        if searchPageShown { return "page:search" }
        switch nav {
        case .coordinator: return coordinatorConvoID.flatMap { $0.isEmpty ? nil : $0 } ?? "page:coordinator"
        case .desk(let id): return id
        case .conversations: return selectedSummaryID ?? "page:conversations"
        default: return "page:\(nav)"
        }
    }

    /// The conversation whose pane route the place carries: the page's own
    /// on the Coordinator's and a desk's, else the Conversations selection.
    static func routeConvoID(nav: MacNav, coordinatorConvoID: String?, selectedSummaryID: String?) -> String? {
        if nav == .coordinator { return coordinatorConvoID }
        return nav.deskID ?? selectedSummaryID
    }

    /// The place the window reports: the live one, except just after Back /
    /// Forward restored a Coordinator place whose Coordinator has since
    /// changed. The page shows the live Coordinator (with the switch reset,
    /// as the restored route is owned by the old one), but reporting the
    /// live place would record a new branch and cut Forward off (Bugbot,
    /// PR #239) — the same reason a stale Conversations restore keeps its
    /// selection. It ends once the user acts on the page (a pane opened on
    /// the live Coordinator claims the route) or leaves it.
    static func presentedPlace(live: MacPlace, staleCoordinatorPlace: MacPlace?, routeOwner: String?) -> MacPlace {
        guard let stale = staleCoordinatorPlace, live.nav == .coordinator,
              routeOwner == stale.displayedConversationID else { return live }
        return stale
    }

    /// The restored place, when it is a Coordinator place the page can no
    /// longer show as recorded (its Coordinator is not the live one).
    static func staleCoordinatorPlace(restoring place: MacPlace, coordinatorConvoID: String?) -> MacPlace? {
        guard case .coordinator(let id, _) = place.detail else { return nil }
        let live = coordinatorConvoID.flatMap { $0.isEmpty ? nil : $0 }
        return id == live ? nil : place
    }

    /// The owned route a restore writes back: the place's pane, owned by
    /// the conversation the place showed. A chat that isn't that owner (a
    /// Coordinator changed since) sees the switch reset through
    /// `MacOwnedPaneRoute.route(for:)`, never another chat's sub-chat.
    static func restoredPaneRoute(for place: MacPlace) -> MacOwnedPaneRoute {
        MacOwnedPaneRoute(owner: place.displayedConversationID, route: place.pane)
    }

    /// The detail column for the selected nav entry. Hoisted out of
    /// `body` for the same type-checker-budget reason as `sidebarStack`.
    @ViewBuilder
    private var detailContent: some View {
        if searchPageShown, let globalSearch {
            MacGlobalSearchPage(viewModel: globalSearch, onOpen: openSearchResult)
        } else {
            navDetailContent
        }
    }

    /// The selected nav entry's own detail, under the Search page.
    @ViewBuilder
    private var navDetailContent: some View {
        switch nav {
        case .conversations:
            if let searchModel, !searchModel.query.isEmpty {
                // Phase 6 (Search): a non-empty query replaces the chat detail
                // with the results panel. Selecting a result clears the query
                // (restoring the chat detail) and points the sidebar selection
                // at the chosen room.
                MacSearchResultsView(
                    viewModel: searchModel,
                    onSelectChat: { chat in
                        listLogger.notice("selection set by search-chat-hit: \(chat.id, privacy: .public)")
                        showConversation(chat.id)
                    },
                    onSelectMessage: { group in
                        listLogger.notice("selection set by search-message-hit: \(group.roomID, privacy: .public)")
                        openMessageHit(group, query: searchModel.handoverQuery)
                    },
                    onSelectNumber: { openNumber($0.num) }
                )
            } else {
                detail
            }
        case .missions:
            missionDetail
        case .decisions:
            decisionsDetail
        case .memories:
            memoryDetail
        case .boxes:
            boxesDetail
        case .coordinator:
            coordinatorPageDetail
        case .desk(let id):
            deskPageDetail(id)
        }
    }

    /// A pinned desk chat's page (journal "Pinned desk chats"): its chat
    /// across the full width like the Coordinator's, on the desks' own view
    /// models, under the successor hint when the pin offers one. A missing
    /// pin, or a restored page whose pin has gone, shows what is left to do.
    @ViewBuilder
    private func deskPageDetail(_ id: String) -> some View {
        let pin = pins.first { $0.convoID == id }
        if let pin, !pin.missing {
            VStack(spacing: 0) {
                if let hint = successorHints[id], let successor = pin.successor {
                    MacPinSuccessorBanner(
                        text: hint,
                        onMove: { performPinAction(.moveToSuccessor(convoID: id, successorID: successor.convoID)) },
                        onDismiss: { performPinAction(.dismissSuccessor(convoID: id)) })
                    Divider()
                }
                chatDetail(for: id)
            }
        } else {
            MacPinGonePage(pin: pin, onAction: performPinAction)
        }
    }

    /// The Coordinator page: the Coordinator's chat in the
    /// detail like any chat — header, find, sub-chats, Tasks — or the
    /// chooser prompt when none is set. Mounted on the Coordinator's own
    /// view models (`chatCache(for:)`), so leaving the page and coming
    /// back keeps the transcript and the draft.
    @ViewBuilder
    private var coordinatorPageDetail: some View {
        if let id = Self.detailChatID(nav: .coordinator, selectedSummaryID: nil,
                                      coordinatorConvoID: coordinatorConvoID, isStaleRestore: false) {
            chatDetail(for: id)
        } else {
            MacCoordinatorChooserPrompt(onChoose: { showingCoordinatorChooser = true })
        }
    }

    /// The split view itself — sidebar (nav column + list) and detail —
    /// kept apart from the two modifier stacks below so each expression
    /// stays inside Xcode 16.4's type-checker budget on CI (it timed out
    /// twice on `body` once the nav column landed).
    private var splitView: some View {
        let widths = Self.sidebarWidths(for: nav, timelineShown: timelineShown)
        return NavigationSplitView(columnVisibility: $columnVisibility) {
            sidebarStack
                // Drop the system sidebar-collapse toolbar button. The
                // ⌘⇧S menu item / `.toggleSidebar` notification handler
                // still collapses the sidebar; only the redundant toolbar
                // chevron is removed.
                .toolbar(removing: .sidebarToggle)
                // MUST come after `.toolbar(removing: .sidebarToggle)`:
                // on macOS 26 that modifier masks an inner column-width
                // preference (probe-bisected 2026-07-20). Widths per nav
                // selection come from `sidebarWidths(for:)`.
                .navigationSplitViewColumnWidth(min: widths.min, ideal: widths.ideal, max: widths.max)
                .toolbar { sidebarToolbar }
        } detail: {
            // The chat header rides in the window's title bar, fed by
            // whichever chat column is mounted in here — `MacChatHeaderHost`.
            MacChatHeaderHost(coordinatorPage: coordinatorPageChrome) {
                // Through the environment, not a `MacChatView` argument:
                // the chat sits inside `MacChatDetailGate`, whose key
                // would otherwise have to carry it.
                detailContent
                    .environment(\.macChatColumnPresence, mainColumnPresence)
                    .environment(\.macPanelRestore, panelRestore)
            }
            .modifier(MacVoiceNoteIndicatorBar(session: voiceNotes, onOpen: openVoiceNoteTarget))
            .modifier(MacMarkdownPreviewInspector(
                model: markdownPreview,
                // The open chat's own panel width (the side-panel rule);
                // the Coordinator page and other pages share one entry.
                widthMemory: session.map { MacSidePanelMemory(account: MacSidePanelMemory.account(for: $0)) },
                widthKey: Self.markdownWidthKey(nav: nav, coordinatorConvoID: coordinatorConvoID,
                                                selectedSummaryID: selectedSummaryID,
                                                searchPageShown: searchPageShown)))
            .modifier(MacDetailColumnDiagnostics(voiceNotes: voiceNotes, markdownPreview: markdownPreview))
            // Below this the sidebar gives way first; see
            // `MacMarkdownPanelLayout` for the panel's share of it.
            .navigationSplitViewColumnWidth(min: Self.detailMinWidth, ideal: Self.detailMinWidth)
        }
        .environment(markdownPreview)
    }

    /// The voice-note pill's tap: back to the conversation
    /// or item the note is for, in this window.
    private func openVoiceNoteTarget(_ kind: VoiceNoteSession.Target.Kind) {
        switch kind {
        case .conversation(let id):
            listLogger.notice("selection set by voice-note pill: \(id, privacy: .public)")
            showConversation(id)
        case .item(let id):
            showDecisionsItem(id, switchingNav: true)
        }
    }

    /// The sidebar column's toolbar. On the Coordinator page and
    /// Missions the sidebar is the 72 pt nav column alone: no room
    /// for any item, which AppKit then drew BEHIND the chat header, visible
    /// but dead. There the header carries Back/Forward and New Chat
    /// instead (`coordinatorPageChrome`); ⌘N stays on the menu.
    @ToolbarContentBuilder
    private var sidebarToolbar: some ToolbarContent {
        if Self.showsNavColumnOnly(nav, timelineShown: timelineShown) {
            // Keeps the 52 pt title bar the header needs.
            MacCoordinatorToolbarPlaceholder()
        } else {
            // Spec 2026-09-23 §5: the window's Back/Forward,
            // top-left in the SIDEBAR section — see
            // `MacHistoryToolbarItems`.
            MacHistoryToolbarItems(history: history, goBack: goBack, goForward: goForward)
            // With the sidebar toggle removed the new-chat button
            // is the only item in the sidebar section and packs
            // to its leading edge; the flexible spacer pushes it
            // to the sidebar's trailing edge.
            if #available(macOS 26.0, *) {
                ToolbarSpacer(.flexible, placement: .primaryAction)
            }
            ToolbarItem(placement: .primaryAction) {
                Button { showingNewChat = true } label: {
                    Image(systemName: "square.and.pencil")
                }
                .help("New chat")
                .keyboardShortcut("n", modifiers: .command)
            }
        }
    }

    /// The nav column's count badges. The Coordinator is hidden from
    /// Conversations, so its unread count rides on its own nav entry — the
    /// only way to the Coordinator (the side panel was removed, with and its
    /// toolbar toggle, which carried the count as a dot).
    static func navBadges(decisions: Int, missions: Int, coordinator: ChatSummary?,
                          desks: [String: ChatSummary] = [:]) -> [MacNav: Int] {
        navBadges(decisions: decisions, missions: missions,
                  coordinator: coordinator.map(ChatCounts.init) ?? ChatCounts(unread: 0, needsYou: 0),
                  desks: desks.mapValues(ChatCounts.init))
    }

    static func navBadges(decisions: Int, missions: Int, coordinator: ChatCounts,
                          desks: [String: ChatCounts]) -> [MacNav: Int] {
        var badges: [MacNav: Int] = [.decisions: decisions, .missions: missions, .coordinator: coordinator.unread]
        for (id, counts) in desks { badges[.desk(id)] = counts.unread }
        return badges
    }

    /// The nav column's needs-you counts: items the Coordinator or a desk
    /// raised that await the user (the orange count the list rows carry).
    static func navNeedsYou(coordinator: ChatSummary?, desks: [String: ChatSummary]) -> [MacNav: Int] {
        navNeedsYou(coordinator: coordinator.map(ChatCounts.init) ?? ChatCounts(unread: 0, needsYou: 0),
                    desks: desks.mapValues(ChatCounts.init))
    }

    static func navNeedsYou(coordinator: ChatCounts, desks: [String: ChatCounts]) -> [MacNav: Int] {
        var counts: [MacNav: Int] = [.coordinator: coordinator.needsYou]
        for (id, desk) in desks { counts[.desk(id)] = desk.needsYou }
        return counts
    }

    /// The header extras wherever the sidebar toolbar can't carry
    /// Back/Forward (`headerCarriesNavigation`): Back/Forward and New Chat;
    /// Your requests on the Coordinator page only. `nil` on every other
    /// entry, where the sidebar toolbar draws them.
    private var coordinatorPageChrome: MacCoordinatorPageChrome? {
        guard Self.headerCarriesNavigation(nav: nav, timelineShown: timelineShown,
                                           columnVisibility: columnVisibility) else { return nil }
        let onCoordinator = nav == .coordinator
        return MacCoordinatorPageChrome(navigation: navigationActions,
                                        newChat: { showingNewChat = true },
                                        requestsChatVM: onCoordinator ? coordinatorPageRequestsVM() : nil,
                                        userSettings: onCoordinator ? coordinatorPageUserSettings() : nil)
    }

    /// The page's Coordinator chat for Your requests, while its column is
    /// on screen (same gate as ⌘F).
    private func coordinatorPageRequestsVM() -> ChatViewModel? {
        guard let id = mainChatOnScreen(), let deps, let session else { return nil }
        return chatCache(for: id).viewModels(for: id, deps: deps, session: session).0
    }

    /// The user's journal settings, for where the page's chat starts.
    private func coordinatorPageUserSettings() -> UserSettingsStore? {
        guard let deps, let session else { return nil }
        return deps.userSettings(for: session)
    }

    /// The Coordinator id in this user's cached setting (nil signed out).
    private func cachedCoordinatorConvoID() -> String? {
        guard let session else { return nil }
        return CoordinatorSetting(userID: session.userID).convoID
    }

    /// Runs on every `UserDefaults` change in the process, most of which
    /// are not this setting: writes only what moved, so an unrelated
    /// defaults write never re-evaluates the window.
    private func readCoordinatorSetting() {
        let id = cachedCoordinatorConvoID()
        if coordinatorSettingID != id { coordinatorSettingID = id }
        if session != nil, !coordinatorResolved { coordinatorResolved = true }
    }

    /// The Coordinator id for EVERY consumer — `showConversation`,
    /// `chatCache`, the detail, restores and the list filter — so they can
    /// never disagree (Bugbot, PR #238: a cold-start notification tap routed
    /// on the unread state while the cached id was already on screen, and
    /// the Coordinator mounted twice on different view-model caches).
    private var coordinatorConvoID: String? {
        Self.resolvedCoordinatorID(state: coordinatorSettingID, resolved: coordinatorResolved,
                                   cached: cachedCoordinatorConvoID)
    }

    /// Until the `.task` has read the cache, the cache is read directly —
    /// otherwise the Coordinator flashes "Choose a conversation…" (Bugbot
    /// B2, PR #234) and routing sees no Coordinator.
    static func resolvedCoordinatorID(state: String?, resolved: Bool, cached: () -> String?) -> String? {
        resolved ? state : cached()
    }

    /// Hides the new Coordinator from the list and, when it is the chat
    /// open under Conversations, moves it to the Coordinator page.
    private func coordinatorChanged(to id: String?) {
        missionsVM?.coordinatorConvoID = id
        viewModel.hiddenConversationID = id
        // A new Coordinator is a real move, not the tail of a restore.
        staleCoordinatorPlace = nil
        let landing = Self.landingAfterCoordinatorChange(selected: selectedSummaryID, coordinatorConvoID: id, nav: nav)
        if landing.selection != selectedSummaryID { selectedSummaryID = landing.selection }
        if landing.showsPage { nav = .coordinator }
    }

    /// The view-model cache that owns `convoID`'s chat: the Coordinator
    /// page's for the Coordinator, the detail's for everything else.
    private func chatCache(for convoID: String) -> ChatVMCache {
        switch Self.conversationTarget(convoID, coordinatorConvoID: coordinatorConvoID, pinnedIDs: pinnedIDs) {
        case .coordinator: return coordinatorVMCache
        case .desk: return deskVMCache
        case .detail: return vmCache
        }
    }

    /// Which surfaces may show a conversation: the Coordinator's belongs to
    /// the Coordinator page, never the Conversations detail. A
    /// pure helper so `MacMissionsNavTests` pins it.
    enum ConversationTarget: Equatable { case coordinator, desk, detail }

    /// Where "show me that conversation" lands — a notification tap, search
    /// hit, milestone jump, "Open conversation", a mission page's way back:
    /// the Coordinator's own conversation on the Coordinator page (a place,
    /// so Back returns), anything else under Conversations.
    static func navForShowingConversation(_ convoID: String, coordinatorConvoID: String?,
                                          pinnedIDs: Set<String> = []) -> MacNav {
        switch conversationTarget(convoID, coordinatorConvoID: coordinatorConvoID, pinnedIDs: pinnedIDs) {
        case .coordinator: return .coordinator
        case .desk: return .desk(convoID)
        case .detail: return .conversations
        }
    }

    /// The conversation the detail column mounts a chat for, if any: the
    /// Coordinator on its page (none set: the chooser), the selection under
    /// Conversations unless it is a stale restore or the Coordinator (which
    /// only its page shows), nothing on Missions / Decisions. This is what
    /// keeps the Coordinator to one mount.
    static func detailChatID(nav: MacNav, selectedSummaryID: String?, coordinatorConvoID: String?,
                             isStaleRestore: Bool, pinnedIDs: Set<String> = []) -> String? {
        switch nav {
        case .coordinator:
            guard let coordinatorConvoID, !coordinatorConvoID.isEmpty else { return nil }
            return coordinatorConvoID
        case .desk(let id):
            return pinnedIDs.contains(id) ? id : nil
        case .conversations:
            return detailShowsChat(selectedSummaryID, coordinatorConvoID: coordinatorConvoID,
                                   isStaleRestore: isStaleRestore, pinnedIDs: pinnedIDs) ? selectedSummaryID : nil
        case .missions, .decisions, .memories, .boxes:
            return nil
        }
    }

    /// Whether the Conversations detail builds a chat for the selection:
    /// never for a stale restore, and never for the Coordinator — it lives
    /// on its page, and two mounts of one conversation would share a
    /// composer. Back/Forward onto a Conversations place recorded before
    /// that conversation became the Coordinator keeps the place's id
    /// (rewriting it would record a new place and cut Forward off) and
    /// shows "Select a chat".
    static func detailShowsChat(_ id: String?, coordinatorConvoID: String?, isStaleRestore: Bool,
                                pinnedIDs: Set<String> = []) -> Bool {
        guard let id, !isStaleRestore else { return false }
        return conversationTarget(id, coordinatorConvoID: coordinatorConvoID, pinnedIDs: pinnedIDs) == .detail
    }

    struct ConversationLanding: Equatable { var selection: String?; var showsPage: Bool }

    /// The selected conversation just became the Coordinator (Settings, the
    /// chooser, another device): the selection clears, and when it was on
    /// screen under Conversations the window follows it to the Coordinator
    /// page. Elsewhere the selection was not on screen, so the window stays.
    static func landingAfterCoordinatorChange(selected: String?, coordinatorConvoID: String?,
                                              nav: MacNav) -> ConversationLanding {
        guard let selected, conversationTarget(selected, coordinatorConvoID: coordinatorConvoID) == .coordinator else {
            return .init(selection: selected, showsPage: false)
        }
        return .init(selection: nil, showsPage: nav == .conversations)
    }

    static func conversationTarget(_ convoID: String, coordinatorConvoID: String?,
                                   pinnedIDs: Set<String> = []) -> ConversationTarget {
        if let coordinatorConvoID, !coordinatorConvoID.isEmpty, convoID == coordinatorConvoID { return .coordinator }
        if pinnedIDs.contains(convoID) { return .desk }
        return .detail
    }

    /// A conversation pinned while it was selected under Conversations: the
    /// selection clears and, when it was on screen, the window follows it to
    /// its desk page — the Coordinator's rule. A desk page whose pin went
    /// away (unpinned here or elsewhere) hands its chat back to
    /// Conversations.
    static func landingAfterPinsChange(selected: String?, nav: MacNav, from old: [ConvoPin], to new: [ConvoPin],
                                       coordinatorConvoID: String?) -> ConversationShowLanding? {
        let pinnedIDs = Set(new.filter { !$0.missing }.map(\.convoID))
        let wasPinned = Set(old.filter { !$0.missing }.map(\.convoID))
        // Only a conversation that just became a desk: a later frame (a
        // reorder, a rename, a successor hint) must not pull a pre-pin
        // Conversations place, reached by Back, onto the desk page.
        if let selected, !wasPinned.contains(selected),
           conversationTarget(selected, coordinatorConvoID: coordinatorConvoID, pinnedIDs: pinnedIDs) == .desk {
            return .init(nav: nav == .conversations ? .desk(selected) : nav, selection: nil)
        }
        if let desk = nav.deskID, !new.contains(where: { $0.convoID == desk }) {
            // Moved (here, elsewhere, or by the "move pin here?" hint): the
            // page follows the pin to its new conversation.
            if let moved = movedPin(desk, from: old, to: new) { return .init(nav: .desk(moved), selection: selected) }
            return .init(nav: .conversations, selection: desk)
        }
        return nil
    }

    /// Where the pin on `convoID` went, when it was moved rather than
    /// removed: the one new pin with its name and emoji. A move keeps both
    /// (journal `POST /pins/:id/move`); an unpin leaves no such pin.
    static func movedPin(_ convoID: String, from old: [ConvoPin], to new: [ConvoPin]) -> String? {
        guard let before = old.first(where: { $0.convoID == convoID }) else { return nil }
        let oldIDs = Set(old.map(\.convoID))
        let candidates = new.filter { !oldIDs.contains($0.convoID) && $0.label == before.label && $0.emoji == before.emoji }
        return candidates.count == 1 ? candidates[0].convoID : nil
    }

    // MARK: - Pinned desk chats

    /// The session's pins store (journal "Pinned desk chats").
    private var pinsStore: PinsStore? {
        guard let deps, let session else { return nil }
        return deps.pinsStore(for: session)
    }

    /// The pins the nav column draws: none on a journal without pins.
    private var pins: [ConvoPin] {
        guard let pinsStore, pinsStore.isSupported != false else { return [] }
        return pinsStore.pins
    }

    /// The pinned conversations that have a page — every pin but a missing
    /// one, whose conversation has no chat to mount.
    private var pinnedIDs: Set<String> {
        Set(pins.filter { !$0.missing }.map(\.convoID))
    }

    private var successorHints: [String: String] {
        guard let pinsStore else { return [:] }
        var hints: [String: String] = [:]
        for pin in pins { if let hint = pinsStore.successorHint(for: pin) { hints[pin.convoID] = hint } }
        return hints
    }

    /// What the Move pin… chooser leaves out: the pins and the Coordinator.
    private var pinChooserExclusions: Set<String> {
        Set(pins.map(\.convoID)).union(coordinatorConvoID.map { [$0] } ?? [])
    }

    /// A pin menu's action: the sheets open here, the rest goes to the
    /// journal.
    private func performPinAction(_ action: MacPinAction) {
        switch action {
        case .edit(let pin): pinEditTarget = .edit(pin)
        case .move(let convoID): movingPinID = convoID
        case .toggleRead(let toggle): runChatAction { await toggle.perform(on: $0) }
        default:
            guard let pinsStore else { return }
            Task { @MainActor in
                if let message = await pinsStore.perform(action) { pinError = message }
            }
        }
    }

    /// "Pin to Sidebar…" on a conversation.
    private func beginPinning(_ convoID: String) {
        guard pinsStore?.canPin(convoID) == true else { return }
        let title = viewModel.allSummaries.first { $0.id == convoID }?.title ?? ""
        pinEditTarget = .new(convoID: convoID, suggestedLabel: PinsStore.suggestedLabel(fromTitle: title))
    }

    /// The pins changed: the list leaves the desks out, a selection that
    /// became a desk moves to its page, a desk page follows its pin when it
    /// moves, and one whose pin went away hands its chat back to
    /// Conversations.
    private func pinsChanged(from old: [ConvoPin], to new: [ConvoPin]) {
        viewModel.pinnedConversationIDs = Set(new.filter { !$0.missing }.map(\.convoID))
        if let landing = Self.landingAfterPinsChange(selected: selectedSummaryID, nav: nav, from: old, to: new,
                                                     coordinatorConvoID: coordinatorConvoID) {
            if selectedSummaryID != landing.selection { selectedSummaryID = landing.selection }
            nav = landing.nav
        }
    }

    /// Menu-bar / command-bus listeners and the search wiring.
    private func withCommandListeners(_ content: some View) -> some View {
        content
            // Build the shared search VM once the chat list has loaded (so chat-title
            // hits have a snapshot). Keyed on `groups.isEmpty` so it fires when the
            // first snapshot lands; the `searchModel == nil` guard keeps it a
            // one-shot build. Task 12 drops the backfill-progress wiring —
            // `SearchViewModel` no longer has `observeBackfill(_:)` (Task 11
            // dropped it on the iOS side of this same journal-stack rewire; the
            // journal server has no backfill concept to observe).
            .task(id: viewModel.hasChats) {
                guard searchModel == nil, viewModel.hasChats,
                      let deps, let session else { return }
                searchModel = SearchViewModel(
                    search: deps.searchService(for: session), allChats: [],
                    ownSender: "user:\(session.userID)",
                    lookupConversation: SearchViewModel.conversationLookup(store: deps.journalStore(for: session)),
                    lookupNumber: SearchViewModel.numberLookup(resolver: deps.goToNumberResolver(for: session)),
                    // Read when search draws or resolves a hit, not pushed in
                    // on every chat-list snapshot.
                    liveChats: { [viewModel] in viewModel.allSummaries })
            }
            // Breadcrumb every selection flip — user click, auto-open,
            // notification tap, or (the pathological case) the List clearing
            // its own selection during a snapshot rebuild. Rare + un-gated.
            // Log bodies live in helper funcs: inline interpolations here
            // helped tip Xcode 16.4's type-checker budget for this `body`
            // (CI "unable to type-check in reasonable time" — same class as
            // the `allChatSummaries` hoist above).
            .onChange(of: selectedSummaryID, handleSelectionChange)
            // The search branch swap destroys/remounts the chat detail — log
            // the flips so a detail remount can be attributed to it.
            .onChange(of: searchQueryIsEmpty, logDetailSwap)
            // Toggle Sidebar — menu-bar item (`Commands.swift`), ⌘⇧S, and the
            // sidebar-toggle toolbar button in `MacChatToolbar` all post the
            // same notification. Listener flips between `.automatic` (shown)
            // and `.detailOnly` (collapsed). QA finding #2 — previously the
            // notification was posted but had no listener, so toggle was a
            // silent no-op.
            .onReceive(NotificationCenter.default.publisher(for: .matronCommand(.toggleSidebar))) { _ in
                columnVisibility = (columnVisibility == .detailOnly) ? .automatic : .detailOnly
            }
            // Sign Out — Wave 6 / live-test #1 fix. Previously this listener
            // lived on `MatronMacApp`'s `WindowGroup`-root `Group { … }`
            // content. macOS SwiftUI did not reliably re-install the
            // subscription when the Group's active branch changed type
            // (sign-in → chat-list), so File → Sign Out silently posted into
            // the void. Anchoring on this view (the active branch any time a
            // signed-in user is reachable) is reliable — same shape as
            // `.toggleSidebar` above, which has always worked. The host owns
            // the actual side-effect (clear session) via the `onSignOut`
            // closure so the host's `@State` mutators stay co-located with
            // the host. The sign-in screen is intentionally not covered: a
            // user without a session has nothing to sign out of.
            // File → New Chat (⌘N from the menu bar). The toolbar `+` button
            // has its own .keyboardShortcut("n", modifiers: .command), but on
            // macOS the menu-bar's ⌘N takes priority and posts via the
            // command bus — so without a listener here the menu-bar shortcut
            // and the menu item itself were silent no-ops (PR #1 cursor[bot]
            // findings — both Commands.swift and MacChatListView).
            .onReceive(NotificationCenter.default.publisher(for: .matronCommand(.newChat))) { _ in
                showingNewChat = true
            }
            .onReceive(NotificationCenter.default.publisher(for: .matronCommand(.signOut))) { _ in
                onSignOut?()
            }
            // Phase 4 Task 10 — notification-tap deep link. The Mac notification
            // handler posts `.matronOpenRoom` with `room_id` in userInfo when
            // the user taps a notification banner / Notification Center entry;
            // we route that into the existing sidebar selection state so the
            // `NavigationSplitView` detail column flips to the matching chat.
            // `selectedSummaryID` ↔ `selection: $selectedSummaryID` on the
            // sidebar `List` (line ~374) handles the actual UI flip; this
            // listener just feeds it the right ID.
            .onReceive(NotificationCenter.default.publisher(for: .matronOpenRoom)) { note in
                reportTappedNotificationsSeen()
                if let roomID = note.userInfo?[MacNotificationHandler.roomIDKey] as? String {
                    listLogger.notice("selection set by notification-tap: \(roomID, privacy: .public)")
                    showConversation(roomID)
                }
            }
    }

    /// Nav-entry commands, coordinator wiring and the Back/Forward history
    /// observers. Split from `withCommandListeners` so neither chain blows
    /// CI Xcode 16.4's type-checker budget (PR #233).
    private func withNavigationListeners(_ content: some View) -> some View {
        content
            // ⌘1…⌘4 (Commands.swift) — same bus shape as `.toggleSidebar`.
            .onReceive(NotificationCenter.default.publisher(for: .matronCommand(.showCoordinator))) { _ in nav = .coordinator }
            .onReceive(NotificationCenter.default.publisher(for: .matronCommand(.showMissions))) { _ in
                // An old journal has no Missions entry to select.
                if missionsSupported { selectNavEntry(.missions) }
            }
            .onReceive(NotificationCenter.default.publisher(for: .matronCommand(.showConversations))) { _ in nav = .conversations }
            .onReceive(NotificationCenter.default.publisher(for: .matronCommand(.showDecisions))) { _ in nav = .decisions }
            .onReceive(NotificationCenter.default.publisher(for: .matronCommand(.showMemories))) { _ in nav = .memories }
            .onReceive(NotificationCenter.default.publisher(for: .matronCommand(.showBoxes))) { _ in nav = .boxes }
            // Go ▸ Back / Forward, ⌘[ / ⌘] (spec 2026-09-23 §5): published
            // to the menu bar for THIS window only, unlike the bus above;
            // history is per window (PR #233 review I1).
            .focusedSceneValue(\.macNavigation, navigationActions)
            // Back in the app with the timeline on screen: what moved
            // meanwhile shows without a click.
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                if refreshesTimeline { refreshTimeline() }
            }
            // The same Back/Forward on the mouse's side buttons and on
            // trackpad page swipes, for this window only.
            .modifier(MacHistoryGestures(history: history, goBack: { goBack() }, goForward: { goForward() }))
            // Every chat surface in this window — the detail, the
            // Coordinator page, sub-chat panes — sits under here.
            .conversationLinks(conversationLinkHost) { convoID in
                listLogger.notice("selection set by conversation-link: \(convoID, privacy: .public)")
                showConversation(convoID)
            }
            .pageLinks(pageLinkRelay, resolve: { link in
                guard let deps, let session else { return .ignore }
                return await deps.pageLinkOutcome(link, session: session)
            }, open: openPageLink)
            // The user's own shareable links open in-app through the item
            // and page hosts above; other people's in the read-only sheet.
            // Held in state so every rendered body reads the same value.
            .environment(\.trackerNumberLinks, trackerNumberLinks)
            // Invite links opened from outside, and links minted by Approve
            // on an agent's invite ask.
            .modifier(MacPeopleLinkPresenter(api: session.flatMap { s in deps?.contactsService(for: s) }))
            // A shareable link opened from outside the app waits in
            // `IncomingTrackerLinks` until a signed-in window takes it.
            .onChange(of: incomingLinks.pending, initial: true) { _, url in
                guard url != nil, deps != nil, session != nil, let url = incomingLinks.take() else { return }
                openIncomingLink(url)
            }
            .background(ConversationLinkTitleFeed(host: conversationLinkHost) { [viewModel] in
                viewModel.allTitles.map { .init(id: $0.id, title: $0.title) }
            })
            .task(id: session?.userID) {
                trackerNumberLinks = nil
                guard let deps, let session else { return }
                trackerNumberLinks = deps.trackerNumberLinks(for: session, showOthers: { link, url in
                    showSharedLink(link, url: url)
                })
                // A link that arrived before this window had a session.
                if incomingLinks.pending != nil, let url = incomingLinks.take() { openIncomingLink(url) }
                let store = deps.journalStore(for: session)
                conversationLinkHost.reset(titleLookup: { try await store.conversationTitle(id: $0) })
            }
            // Leaving Decisions through the nav column (Bugbot, PR #195): the
            // detail host has no teardown of its own (I6 — a same-item rebuild
            // must keep the draft), so stop its VM and any recording here and
            // clear the pane's item id so re-entering rebuilds the detail.
            .task(id: session?.userID) { readCoordinatorSetting() }
            .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)) { _ in
                readCoordinatorSetting()
            }
            .onChange(of: nav, navChanged)
            // Spec 2026-09-23 §4: every way of moving between places ends in
            // one of the states `currentPlace` derives from, so this single
            // observer records them all — clicks, ⌘1…4, notification taps,
            // search hits, item links, milestone jumps, pane pushes and pops.
            // `initial: true` seeds the history with the first place so the
            // first move away has somewhere to go back to.
            .onChange(of: currentPlace, initial: true) { _, place in recordPlace(place) }
            // A later selection of anything else ends a stale restore, so a
            // notification tap or auto-open of that id opens it normally
            // (Bugbot, #233).
            .onChange(of: selectedSummaryID) { _, id in
                if id != staleRestoredID { staleRestoredID = nil }
            }
            // Optional chaining through `missionsVM?` already flattens to
            // a plain `Bool?` (fix round 3, N4: the earlier `?? nil` was
            // a no-op) — nil either way means "not proven false," never
            // coerced with `??` into a premature answer, so it reaches
            // `setMissionsSupported`'s `!= false` comparison untouched.
            .onChange(of: missionsVM?.isSupported) { _, supported in setMissionsSupported(supported != false) }
    }

    /// Coordinator wiring: the list filter, the chooser (opened from the
    /// page's empty state) and its save error. Its own helper for CI's
    /// Xcode 16.4 type-checker budget (PR #233).
    private func withCoordinatorWiring(_ content: some View) -> some View {
        content
            // The Coordinator's conversation lives on its page, not the
            // Conversations list.
            .onChange(of: coordinatorConvoID, initial: true) { _, id in
                coordinatorChanged(to: id)
                pinsStore?.coordinatorConvoID = id
            }
            // Pinned desk chats live on their pages, not the list.
            .onChange(of: pins, initial: true) { old, new in pinsChanged(from: old, to: new) }
            // The chat header's pin menu: answered by the window whose
            // chat it is.
            .onReceive(NotificationCenter.default.publisher(for: MacPinRequest.name)) { note in
                guard let id = MacPinRequest.convoID(of: note), id == mainChatOnScreen() else { return }
                if let action = note.userInfo?[MacPinRequest.actionKey] as? MacPinAction {
                    performPinAction(action)
                } else {
                    beginPinning(id)
                }
            }
            .modifier(MacPinSheets(store: pinsStore, editTarget: $pinEditTarget, movingPinID: $movingPinID,
                                   error: $pinError, excluding: pinChooserExclusions, deps: deps, session: session))
            .sheet(isPresented: $showingCoordinatorChooser) {
                if let deps, let session {
                    MacCoordinatorChooserSheet(deps: deps, session: session) { id in
                        showingCoordinatorChooser = false
                        // The cache (and so `coordinatorConvoID`, via the
                        // UserDefaults observer) follows the journal.
                        Task { @MainActor in coordinatorError = await deps.setCoordinator(id, for: session) }
                    }
                }
            }
            .alert("Coordinator", isPresented: Binding(get: { coordinatorError != nil },
                                                       set: { if !$0 { coordinatorError = nil } })) {
                Button("OK") { coordinatorError = nil }
            } message: {
                Text(coordinatorError ?? "")
            }
    }

    /// Lifecycle: view-model start/stop, decisions VM, sync-state and
    /// auto-open streams, the New Chat sheet, and the dock badge.
    private func withLifecycle(_ content: some View) -> some View {
        content
            // The Decisions VM lives for the session (spec §5b): one instance,
            // started here, feeding both the list and the nav badge.
            .task(id: session?.userID) {
                guard let deps, let session else { return }
                decisionsVM?.stop()
                let vm = deps.makeDecisionsViewModel(for: session)
                decisionsVM = vm
                vm.start()
            }
            // The Missions VM lives for the session too, same reasoning as
            // decisionsVM above — one instance, feeding both the dashboard
            // and the nav badge.
            .task(id: session?.userID) {
                guard let deps, let session else { return }
                missionsVM?.stop()
                projectPageSlot.reset()
                timeline.reset()
                let vm = deps.makeMissionsDashboardViewModel(for: session)
                vm.coordinatorConvoID = coordinatorConvoID
                missionsVM = vm
                vm.start()
                // Already on Projects (a session switch keeps the entry).
                if nav == .missions { projectsShown() }
            }
            // Built, not started: the Memories column starts it.
            .task(id: session?.userID) {
                guard let deps, let session else { return }
                memoriesVM?.stop()
                localMemoriesVM?.stop()
                selectedMemory = nil
                // The Search page's text and results belong to the session.
                globalSearch = nil
                searchPageShown = false
                memoriesVM = deps.makeMemoriesViewModel(for: session)
                localMemoriesVM = deps.makeLocalMemoriesViewModel(for: session)
            }
            // Cold-start tap drain (cursor PR #5 third-pass finding): a
            // notification tap that launched the app — `didReceive` fired
            // before this view mounted — would otherwise be lost because
            // `NotificationCenter` doesn't replay missed posts. The
            // handler buffers it; this `.task` drains on first
            // appearance. Mirrors iOS's `NotificationDelegate.consumePendingRoomID()`
            // call at `Matron/App/MatronApp.swift:177`.
            .task {
                reportTappedNotificationsSeen()
                if let pending = MacNotificationHandler.shared.consumePendingRoomID() {
                    listLogger.notice("selection set by cold-start-tap-drain: \(pending, privacy: .public)")
                    showConversation(pending)
                }
            }
            // Wave 6 / live-test #4: dropped `.navigationTitle("Matron")`.
            // The detail column's `MacChatToolbar` (Task 14d) carries the
            // chat title in its `.principal` slot, and on macOS the
            // `NavigationSplitView`'s detail column was rendering "Matron"
            // as a window-bar label next to the sidebar toggle — visual
            // duplication next to the bot-room title in the toolbar's
            // principal slot. Sidebar column's existing `ContentUnavailable`
            // / list content already conveys "this is the chat list" without
            // needing a navigation title there either.
            .sheet(isPresented: $showingNewChat) {
                // Mac `AppDependencies` is a per-target type, so the sheet
                // wires off the Mac variant. The placeholder fallback keeps
                // previews / tests rendering when the environment isn't
                // populated.
                if let deps, let session {
                    MacNewChatSheet(deps: deps, session: session,
                                    windowSize: NSApp.keyWindow?.contentLayoutRect.size) { convoID in
                        showingNewChat = false
                        // Select the new chat; the newConversations auto-open
                        // of a session started here (below) may deliver the
                        // same id when the convo_meta lands — setting an
                        // identical selection is a no-op.
                        listLogger.notice("selection set by new-chat-sheet: \(convoID, privacy: .public)")
                        showConversation(convoID)
                    }
                } else {
                    MacNewChatPlaceholder(onDismiss: { showingNewChat = false })
                }
            }
            .task { viewModel.start() }
            #if DEBUG
            // Screenshot-rig hooks (see DebugSnapshot.swift and
            // MatronUITests/rig/README.md), so an unattended capture can
            // show any pane without injected clicks:
            //   MATRON_DEBUG_OPEN_CONVO=<id>  selects that conversation once
            //     it syncs in (a child chat goes through showConversation);
            //   MATRON_DEBUG_OPEN_NAV=coordinator|missions|decisions|memories
            //     picks that nav entry two seconds after sync, with
            //     MATRON_DEBUG_OPEN_MISSION=<mission id> landing on that
            //     mission's page, MATRON_DEBUG_OPEN_PROJECT=<project id> on that
            //     project's page and MATRON_DEBUG_OPEN_ITEM=<item id> on that
            //     item's thread.
            // Screenshot-rig hook: MATRON_DEBUG_OPEN_CONVO=<id> selects that
            // conversation once it syncs in, so an unattended capture can show
            // a chat without injected clicks. See DebugSnapshot.swift.
            // MATRON_DEBUG_SETTINGS_TAB=<pane> opens Settings on that pane.
            .task {
                guard BoxesDemoData.isRequested else { return }
                nav = .boxes
            }
            .task {
                guard DebugSnapshot.settingsTab != nil else { return }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                openSettings()
            }
            .task {
                let env = ProcessInfo.processInfo.environment
                if let target = env["MATRON_DEBUG_OPEN_CONVO"] {
                    for _ in 0..<100 {
                        if viewModel.groups.contains(where: { $0.summaries.contains(where: { $0.id == target }) }) {
                            selectedSummaryID = target
                            break
                        }
                        try? await Task.sleep(nanoseconds: 200_000_000)
                    }
                    if selectedSummaryID != target { showConversation(target) }
                }
                guard let entry = env["MATRON_DEBUG_OPEN_NAV"] else { return }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                switch entry {
                case "coordinator": selectNavEntry(.coordinator)
                case "memories": selectNavEntry(.memories)
                case "missions":
                    selectNavEntry(.missions)
                    if let id = env["MATRON_DEBUG_OPEN_PROJECT"] { showProject(id) }
                    if let id = env["MATRON_DEBUG_OPEN_MISSION"] { pickMission(id) }
                case "decisions":
                    selectNavEntry(.decisions)
                    if let id = env["MATRON_DEBUG_OPEN_ITEM"] { showDecisionsItem(id) }
                default: break
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .matronPerfOpenConversation)) { note in
                if let id = note.object as? String { selectedSummaryID = id }
            }
            .onReceive(NotificationCenter.default.publisher(for: .matronPerfOpenItem)) { note in
                if let id = note.object as? String { showDecisionsItem(id, switchingNav: true) }
            }
            .onReceive(NotificationCenter.default.publisher(for: .matronPerfOpenMarkdown)) { note in
                guard let text = note.object as? String else { return }
                markdownPreview.open(MarkdownPreviewRequest(mediaURL: URL(string: "https://example.com/notes.md")!,
                                                            name: "notes.md", size: Int64(text.utf8.count)),
                                     fetch: { _ in .data(Data(text.utf8)) })
            }
            // [convoID, itemID...]: that chat with its tasks pane open on
            // the given push stack (the list when no item is named).
            .onReceive(NotificationCenter.default.publisher(for: .matronPerfOpenChatPane)) { note in
                guard let ids = note.object as? [String], let convoID = ids.first else { return }
                selectedSummaryID = convoID
                paneRoute = MacOwnedPaneRoute(owner: convoID, route: .items(path: Array(ids.dropFirst())))
            }
            #endif
            .onDisappear {
                viewModel.cancel()
                decisionsVM?.stop()
                missionsVM?.stop()
                memoriesVM?.stop()
                localMemoriesVM?.stop()
                decisionsPaneState.releaseAllSlots()
            }
            // Sync connection-state banner. Subscribes to the host's
            // long-lived `stateStream()` and mirrors yields into the local
            // `connectionState` so the banner reacts without bouncing
            // through the ViewModel. Keying on `session?.userID` so a
            // user-switch (sign out + sign back in) recycles the iterator
            // against the new session's sync service. Mirrors the iOS
            // ChatListView wiring.
            .task(id: session?.userID) {
                guard let deps, let session else { return }
                let sync = deps.syncEngine(for: session)
                for await state in sync.stateStream() {
                    connectionState = .from(state)
                    // Catch-up counts: the socket IS established there, so a
                    // drop mid-replay should come back as "Reconnecting…".
                    if state == .running || state == .catchingUp { hasEverConnected = true }
                    // This view's own state is what the banner falls back to,
                    // so it ends the quiet period itself, after the state
                    // above is set. Coming back: while hidden the Dock badge
                    // followed pushes, so end on the app's own count even
                    // when it has not changed since (no `onChange` fires). The
                    // count can still be catching up with the replay: if it is
                    // then different, its own `onChange` writes it, so the tile
                    // always ends on the app's count.
                    if state == .running, quietReconnect.runningReached() {
                        NSApp.dockTile.badgeLabel = PushBadge.label(for: viewModel.totalUnread)
                    }
                }
            }
            // The delay a planned reconnect gets before the banner appears.
            // Restarts with each planned reconnect (`episode`); episode 0 is
            // a planned stop, which stays quiet for as long as it lasts.
            .task(id: quietReconnect.episode) {
                quietDelayPassed = false
                guard quietReconnect.episode != 0 else { return }
                try? await Task.sleep(for: QuietReconnect.delay)
                guard !Task.isCancelled else { return }
                quietDelayPassed = true
            }
            // A conversation born while we're live. Only one this device
            // asked for (the user sent /start here) is selected, through the
            // same `selectedSummaryID` the notification-tap deep link uses.
            // A session an agent, the Coordinator or a routine started gets a
            // "New" marker in the sidebar and the selection stays where it
            // is. The engine only emits convos born while running, so the
            // cold-start / reconnect backlog does neither. Mirrors the iOS
            // host.
            .task(id: session?.userID) {
                guard let deps, let session else { return }
                for await born in deps.syncEngine(for: session).newConversations() {
                    switch Self.arrival(of: born, selected: selectedSummaryID) {
                    case .open:
                        listLogger.notice("selection set by auto-open: \(born.id, privacy: .public)")
                        showConversation(born.id)
                    case .markNew:
                        listLogger.notice("new conversation left in the list: \(born.id, privacy: .public)")
                        viewModel.markNew(born.id)
                    case .ignore:
                        break
                    }
                }
            }
            // Dock-tile badge mirrors the chat list's running unread total.
            // `NSApp.dockTile.badgeLabel` accepts a String; `nil` removes
            // the badge so a zero count produces no overlay. AppKit handles
            // the rendering — capsule, white text, accent fill — so we
            // don't need to reproduce the iOS pill visual on the dock side.
            // No `initial: true` for the same reason as iOS — see
            // `ChatListView` for the rationale: firing on first appear
            // with a still-zero `totalUnread` actively clears any badge a
            // push notification set while the app was backgrounded.
            .background(MacDockBadgeFeed(viewModel: viewModel))
            .background {
                if let decisionsVM {
                    MacOriginLabelsFeed(vm: decisionsVM, labels: decisionsOriginLabels) { [deps, session] in
                        guard let deps, let session else { return ItemOriginLabels() }
                        return (try? await deps.journalStore(for: session).itemOriginLabels()) ?? ItemOriginLabels()
                    }
                }
            }
    }

    /// Read state: a tapped notification's message was on screen in the
    /// banner. Drained wherever a tap is handled.
    private func reportTappedNotificationsSeen() {
        guard let deps, let session else { return }
        let seen = deps.seenTracker(for: session)
        for tap in NotificationSeenInbox.shared.drain() { seen.markSeen(convoID: tap.convoID, seq: tap.seq) }
    }

    var body: some View {
        StallCauseRecorder.shared.note("Window.body")
        return withLifecycle(withCoordinatorWiring(withSharedLinks(withNavigationListeners(withCommandListeners(splitView)))))
    }

    /// What the banner shows. A planned stop or reconnect shows nothing until
    /// it has taken `QuietReconnect.delay` (whatever its outcome) or this
    /// view's own state is `.running`; a real drop is shown at once.
    private var bannerState: SyncBannerState {
        quietReconnect.isQuiet && !quietDelayPassed ? .running : connectionState
    }

    /// Sidebar column wrapper: connection banner (when not `.running`)
    /// stacked over the search field stacked over the chat list. The
    /// search field lives at the top of the conversation list — it used
    /// to sit in the window toolbar's `.principal` slot, which floated
    /// it over the detail column instead of with the list it filters.
    private var sidebarColumn: some View {
        VStack(spacing: 0) {
            if bannerState != .running {
                // Connection-state banner sits at the very top so the
                // user's first read of the sidebar is "what's the
                // current sync status?" before anything else competes
                // for attention.
                ConnectionStatusBanner(
                    state: bannerState,
                    hasEverConnected: hasEverConnected
                )
                .animation(.easeInOut(duration: 0.2), value: bannerState)
            }
            if let searchModel {
                // Top padding is tighter than bottom so the field sits a
                // few px higher, closer to the toolbar.
                MacSearchView(viewModel: searchModel, focusRequest: $focusSearch)
                    .padding(.horizontal, 10)
                    .padding(.top, 4)
                    .padding(.bottom, 8)
            }
            sidebar
        }
        .onAppear { LaunchTimeline.shared.mark(.firstListPaint) }
    }

    private var sidebar: some View {
        MacChatSidebarList(
            viewModel: viewModel, selection: $selectedSummaryID,
            runChatAction: runChatAction,
            notifyStore: deps.flatMap { deps in session.map { deps.notifySettings(for: $0) } },
            onPin: pinsStore.flatMap { $0.isSupported == true && !$0.isFull ? { beginPinning($0) } : nil },
            onShowArchived: deps == nil || session == nil ? nil : { showingArchived = true },
            journalStore: deps.flatMap { deps in session.map { deps.journalStore(for: $0) } }
        )
        .sheet(isPresented: $showingArchived) {
            if let deps, let session {
                MacArchivedChatsSheet(chat: deps.chatService(for: session),
                                      notifyStore: deps.notifySettings(for: session)) { summary in
                    showingArchived = false
                    viewModel.keepSummary(summary)
                    listLogger.notice("selection set by archived: \(summary.id, privacy: .public)")
                    showConversation(summary.id)
                }
            }
        }
    }


    /// Decisions selected (spec §5): the list column is the shared
    /// `DecisionsListView`; a row selects the detail on the right. Its own
    /// view, so the lists' live updates re-evaluate the column alone.
    @ViewBuilder
    private var decisionsColumn: some View {
        if let decisionsVM {
            MacDecisionsColumn(
                vm: decisionsVM,
                originLabels: decisionsOriginLabels,
                selectedID: selectedDecisionID,
                // Ends any in-flight recording that belongs to a
                // DIFFERENT item before the re-select commits — a row
                // click is a navigation like any other (#115, fix round
                // 8).
                onSelect: { id in showDecisionsItem(id) },
                onOpenConversation: openConversationFromDecisions)
        } else {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder
    private var decisionsDetail: some View {
        if let id = selectedDecisionID, let session {
            // The `\.openTrackerItem` host for this surface is
            // `MacItemDetailHost` itself — one install, on the
            // container that owns the navigation, rather than a wrapper
            // here re-applying it around every child.
            MacItemDetailHost(itemID: id, session: session, currentConvoID: nil,
                              state: decisionsPaneState, onOpenConversation: openConversationFromDecisions,
                              // Decisions is a two-column list+detail with
                              // NO navigation stack of its own, so an item
                              // link genuinely can only re-select — the same
                              // thing a row tap does. Everywhere there IS a
                              // stack (the Mac items pane, both iOS
                              // surfaces) the link pushes instead.
                              onOpenItem: { id in showDecisionsItem(id) },
                              // No navigation stack here — `decisionsPaneState.path`
                              // stays empty, so this host owns its own slot
                              // release and is on screen whenever it exists.
                              surface: .stackless)
        } else {
            ContentUnavailableView(
                "Select an item",
                systemImage: "checkmark.circle",
                description: Text("Pick something that needs you from the list."))
        }
    }

    /// "Open conversation" from a Decisions row or its detail: switch the
    /// nav entry, then select that chat (spec §5).
    private func openConversationFromDecisions(_ convoID: String) {
        listLogger.notice("selection set by decisions: \(convoID, privacy: .public)")
        showConversation(convoID)
    }

    /// Open a Decisions item — the three-way "select a row / re-select from
    /// its own detail / arrive from another nav entry" triplet, in one
    /// place so they cannot diverge (MINOR-9; the mission page's own site
    /// used to be the one that added `nav = .decisions` and the other two
    /// didn't).
    private func showDecisionsItem(_ id: String, switchingNav: Bool = false) {
        if switchingNav { nav = .decisions }
        selectedDecisionID = id
    }

    /// Every place change lands here (the `onChange` on `currentPlace`).
    /// A restore's own landing is a no-op inside `visit`. Leaving every
    /// chat drops the route's owner (`paneRoute(_:landingOn:)`); that
    /// doesn't change the place, so it can't record twice.
    private func recordPlace(_ place: MacPlace) {
        let owned = Self.paneRoute(paneRoute, landingOn: place)
        if owned != paneRoute { paneRoute = owned }
        lastRestoredPlace = Self.restoredPlace(lastRestoredPlace, after: place)
        let reopen = panelReopen
        // Spent once its panel shows, or once the window is elsewhere.
        if let reopen, place.displayedConversationID != reopen.convoID
            || MacSidePanelMemory.Panel(route: place.pane) == reopen.panel { panelReopen = nil }
        guard Self.isRecordable(place, historyIsEmpty: history.current == nil) else { return }
        Self.record(place, in: history, reopening: reopen)
    }

    /// What chats read through `\.macPanelRestore`.
    private var panelRestore: MacPanelRestore {
        // Read when asked, not when the body ran: a chat asks on its first
        // route apply, in the same update a restore set these.
        MacPanelRestore(
            landedFromHistory: {
                Self.landedFromHistory($0, history: history, lastRestored: lastRestoredPlace,
                                       liveCoordinatorID: coordinatorConvoID)
            },
            willReopen: { panelReopen = $0 })
    }

    /// The restored place still in force after the window lands on
    /// `place`: any other place ends it, so coming back to that place
    /// later by a click or a link is an ordinary landing.
    static func restoredPlace(_ restored: MacPlace?, after place: MacPlace) -> MacPlace? {
        restored == place ? restored : nil
    }

    /// Whether `convoID` is on screen with no pane because Back/Forward
    /// restored the current place that way (not a link, a search or a
    /// click since). A restored place with a pane open isn't one: closing
    /// that pane is the user's own choice.
    /// A restored Coordinator place shows the Coordinator there is now,
    /// even when the place recorded an older one (`staleCoordinatorPlace`).
    static func landedFromHistory(_ convoID: String, history: MacNavigationHistory, lastRestored: MacPlace?,
                                  liveCoordinatorID: String? = nil) -> Bool {
        guard let lastRestored, history.current == lastRestored else { return false }
        if case .coordinator = lastRestored.detail, convoID == liveCoordinatorID {
            // A place recorded for an older Coordinator: the live one
            // shows it without the old pane, so it's a landing whatever
            // pane the place recorded.
            if lastRestored.displayedConversationID != convoID { return true }
            return lastRestored.pane == nil
        }
        return lastRestored.pane == nil && lastRestored.displayedConversationID == convoID
    }

    /// A pane closed or popped back, or a project page's section closed,
    /// to exactly the previous place is a step back (Forward reopens it);
    /// a chat's remembered panel reopening as it lands (`reopening`)
    /// replaces the landing place; anything else is a new visit.
    static func record(_ place: MacPlace, in history: MacNavigationHistory, reopening: MacPanelReopen? = nil) {
        if let reopening, let current = history.current, current.pane == nil,
           current.displayedConversationID == reopening.convoID,
           place.displayedConversationID == reopening.convoID,
           MacSidePanelMemory.Panel(route: place.pane) == reopening.panel {
            return history.replaceCurrent(place)
        }
        if MacTimelineNav.fillsIn(from: history.current, to: place) { return history.replaceCurrent(place) }
        if let current = history.current, MacTimelineNav.closesSection(from: current, to: place),
           history.retreat(to: place) { return }
        if let current = history.current, current.isRetreat(to: place), history.retreat(to: place) { return }
        history.visit(place)
    }

    /// A mission page's "Back to the conversation": a real step back when
    /// that conversation is the previous place, so Forward still returns
    /// to the mission; otherwise it opens the conversation as a move.
    private func backToConversation(_ convoID: String) {
        if Self.previousPlaceShows(convoID, in: history) {
            goBack()
        } else {
            showConversation(convoID)
        }
    }

    /// Whether the place Back would restore is `convoID` in Conversations.
    static func previousPlaceShows(_ convoID: String, in history: MacNavigationHistory) -> Bool {
        guard let previous = history.back.last, case .conversation(let id, _) = previous.detail else { return false }
        return id == convoID
    }

    /// The empty launch state ("Select a chat" before anything is picked)
    /// isn't a place to go back to. A cold-start notification tap or a
    /// new-chat auto-open selects a chat a beat after the first frame, and
    /// recording that first frame made the first Back land on an empty
    /// detail (PR #233 review M3). Once history has a place, "Select a
    /// chat" records like any other place.
    static func isRecordable(_ place: MacPlace, historyIsEmpty: Bool) -> Bool {
        !(historyIsEmpty && place == MacPlace(detail: .conversation(id: nil, pane: nil)))
    }

    /// Writes a popped place back into the shell's state (spec §4). Direct
    /// assignments, not `showConversation` — the place already says which
    /// entry it was under — keeping the two side effects that protect other
    /// state: a decision's recording guard, and the search-query clear so
    /// the results panel cannot stay over a restored chat. The Search page
    /// goes down too: a place under the same nav entry never changes `nav`,
    /// so `navChanged` would leave it on top.
    private func restore(_ place: MacPlace) {
        listLogger.log("history restore \(String(describing: place.detail), privacy: .public)")
        searchPageShown = false
        staleCoordinatorPlace = Self.staleCoordinatorPlace(restoring: place, coordinatorConvoID: coordinatorConvoID)
        switch place.detail {
        case .coordinator:
            nav = .coordinator
            paneRoute = Self.restoredPaneRoute(for: place)
        case .desk(let id, _):
            // A pin gone since shows `MacPinGonePage`, keeping the place.
            nav = .desk(id)
            paneRoute = Self.restoredPaneRoute(for: place)
        case .conversation(let id, _):
            nav = .conversations
            if searchQueryIsEmpty == false { searchModel?.query = "" }
            // A conversation left since this place was recorded: keep the
            // selection (so the place, and Forward past it, stay intact)
            // but show "Select a chat" instead of building a dead chat.
            // Only restores do this; a fresh room selected before its
            // summary lands still opens (see `detail`).
            staleRestoredID = id.flatMap { id in allChatSummaries.contains { $0.id == id } ? nil : id }
            selectedSummaryID = id
            paneRoute = Self.restoredPaneRoute(for: place)
        case .mission(let id):
            // A restored page offers no "back to the conversation": the
            // global Back covers that now (spec §4).
            missionBackConvoID = nil
            selectedMissionID = id
            // The home: no project left open over the timeline.
            if id == nil { timeline.openStory(nil) }
            nav = .missions
        case .timeline(let place, let story, let section):
            missionBackConvoID = nil
            selectedMissionID = nil
            timeline.select(place)
            timeline.openStory(story, section: section)
            nav = .missions
        case .decision(let id):
            if id == nil {
                // Back onto an empty Decisions selection: no host stays on
                // screen, and `navChanged` won't run if the window is
                // already on Decisions (CodeRabbit, PR #233).
                decisionsPaneState.releaseAllSlots()
            }
            selectedDecisionID = id
            nav = .decisions
        case .memory(let selection):
            selectedMemory = selection
            nav = .memories
        case .boxes:
            nav = .boxes
        }
    }

    /// The window's Back/Forward for the Go menu (and the Coordinator
    /// page's header).
    private var navigationActions: MacNavigationActions {
        MacNavigationActions(canGoBack: history.canGoBack, canGoForward: history.canGoForward,
                             goBack: { goBack() }, goForward: { goForward() },
                             findInChat: Self.canFindInChat(onConversations: nav == .conversations,
                                                            mainHasChat: nav.isChatPage && mainChatOnScreen() != nil)
                                 ? { findInChat() } : nil,
                             searchAllChats: Self.canSearchAllChats(onConversations: nav == .conversations)
                                 ? { searchAllChats() } : nil,
                             pinnedDesks: pins.filter { !$0.missing }.map { ($0.convoID, $0.label) },
                             showPinnedDesk: { id in nav = .desk(id) },
                             goToNumber: showSearchAction,
                             searchEverything: showSearchAction,
                             refresh: refreshesTimeline ? { refreshTimeline() } : nil)
    }

    /// The Projects timeline is on screen: ⌘R and coming back to the app
    /// read it again, and the page of a project open over it.
    private var refreshesTimeline: Bool {
        MacTimelineNav.refreshesTimeline(nav: nav, timelineShown: timelineShown, selectedMissionID: selectedMissionID)
    }

    private func refreshTimeline() {
        Task { await timeline.refresh() }
    }

    /// Go ▸ Search… (⌘K), Go ▸ Go to Number… (⌘J) and the nav column's
    /// Search entry: this window's Search page. `nil` with no session to
    /// search.
    private var showSearchAction: (() -> Void)? {
        guard deps != nil, session != nil else { return nil }
        return { showSearch() }
    }

    /// Shows the Search page; `text`, when given, replaces what its field
    /// held.
    private func showSearch(text: String? = nil) {
        if globalSearch == nil { globalSearch = makeGlobalSearch() }
        if let text { globalSearch?.query = text }
        searchPageShown = true
    }

    private func makeGlobalSearch() -> GlobalSearchViewModel? {
        guard let deps, let session else { return nil }
        return GlobalSearchViewModel(searcher: deps.globalSearcher(for: session),
                                     chats: { [viewModel] in viewModel.allSummaries },
                                     resolver: deps.goToNumberResolver(for: session),
                                     openNumber: { target in
                                         lastRestoredPlace = nil
                                         searchPageShown = false
                                         openNumberTarget(target)
                                     })
    }

    /// A Search row, opened where the same thing opens anywhere else. The
    /// page steps aside for it.
    private func openSearchResult(_ target: GlobalSearchTarget) {
        // Whatever is picked from Search is a move of its own, even the
        // chat Back restored. Closing Search with nothing picked is not:
        // the chat it covered comes back as Back left it. A number counts
        // once it opens (`openNumber`).
        if case .number = target {} else { lastRestoredPlace = nil }
        switch target {
        case .number(let num):
            openNumber(num)
        case .memory(let name):
            searchPageShown = false
            selectedMemory = .memory(name)
            nav = .memories
        case .conversation(let id):
            searchPageShown = false
            showConversation(id)
        case .message(let convoID, let seq):
            searchPageShown = false
            openMessage(convoID: convoID, seq: seq, query: globalSearch?.query ?? "")
        }
    }

    /// A link opened from outside the app: the user's own number on this
    /// journal opens like Go to Number does; anything else, and a number
    /// that does not open here, goes to the browser.
    private func openIncomingLink(_ url: URL) {
        guard let deps, let session,
              let origin = TrackerLinkOrigin(serverURL: session.homeserverURL, user: session.userID)
        else {
            TrackerNumberLinks.openInBrowser(url)
            return
        }
        let num: Int
        switch origin.route(incoming: url) {
        case .number(let own): num = own
        case .othersLink(let link):
            showSharedLink(link, url: url)
            return
        case .browser(let url):
            TrackerNumberLinks.openInBrowser(url)
            return
        }
        let resolver = deps.goToNumberResolver(for: session)
        Task { @MainActor in
            if case .open(let target, _) = await resolver.resolve(num: num) {
                openNumberTarget(target)
            } else {
                TrackerNumberLinks.openInBrowser(url)
            }
        }
    }

    /// Another person's shareable link, read-only in a sheet on this window.
    private func showSharedLink(_ link: TrackerLinkPath, url: URL) {
        guard let deps, let session else {
            TrackerNumberLinks.openInBrowser(url)
            return
        }
        sharedLink = SharedTrackerLinkViewModel(link: link, url: url, loader: deps.sharedTrackerLinkLoader(for: session))
    }

    /// Where a resolved number lands in this window: an item under For
    /// you, a mission or project on its page (a milestone on its
    /// mission's).
    private func openNumberTarget(_ target: GoToNumberTarget) {
        switch target {
        case .item(let id): showDecisionsItem(id, switchingNav: true)
        case .page(let page): openPageLink(page)
        }
    }

    /// A search row for a number: opened outright, as Go does. One that
    /// leads nowhere after all brings the Search page up on the number,
    /// whose "Go to" row says why, rather than an alert.
    private func openNumber(_ num: Int) {
        guard let deps, let session else { return }
        let resolver = deps.goToNumberResolver(for: session)
        Task { @MainActor in
            if case .open(let target, _) = await resolver.resolve(num: num) {
                lastRestoredPlace = nil
                searchPageShown = false
                openNumberTarget(target)
            } else {
                showSearch(text: "#\(num)")
            }
        }
    }

    /// A message row: opens the chat with its in-conversation search
    /// armed — the bar comes up, and the timeline jumps to the newest
    /// match (paging history back as needed, same machinery as a TOC
    /// jump). The Coordinator's hits open its page.
    private func openMessageHit(_ group: SearchChatHit, query: String) {
        openMessage(convoID: group.roomID, seq: Int64(group.topHit.id), query: query)
    }

    /// Opens a conversation on a matching message, its in-conversation
    /// search armed with `query`.
    private func openMessage(convoID: String, seq: Int64?, query: String) {
        showConversation(convoID)
        // Only top-level chats get the bar: a hit in a subagent child
        // (indexed like any convo, but absent from the list snapshot)
        // opens in MacSubChatPane, which renders no ChatSearchBar —
        // arming there would run an invisible, undismissable search.
        if let deps, let session, !query.isEmpty,
           allChatSummaries.contains(where: { $0.id == convoID }) {
            let (chat, _) = chatCache(for: convoID).viewModels(for: convoID, deps: deps, session: session)
            Task { await chat.beginChatSearch(query: query, startingAt: seq.map { String($0) }) }
        }
    }

    /// Another person's shareable link, in a sheet. Its own helper for
    /// CI's Xcode 16.4 type-checker budget, like the listener chains above.
    private func withSharedLinks(_ content: some View) -> some View {
        content.sheet(item: $sharedLink) { model in
            MacSharedTrackerLinkSheet(viewModel: model, onDone: { sharedLink = nil }, openOwnLink: { url in
                // This window, not whichever takes `IncomingTrackerLinks` first.
                sharedLink = nil
                openIncomingLink(url)
            })
        }
    }

    /// Edit ▸ Find in Chat: opens the search bar, empty
    /// and focused, on THIS window's chat. With no chat on screen it falls
    /// back to the sidebar field, ⌘F's job before.
    private func findInChat() {
        let mainChatID = mainChatOnScreen()
        let target = MacFindInChatRouting.target(mainHasChat: mainChatID != nil,
                                                 globalSearchAvailable: nav == .conversations)
        switch target {
        case .main: openChatSearch(mainChatID, in: mainChatID.map { chatCache(for: $0) } ?? vmCache)
        case .globalSearch: searchAllChats()
        case nil: break
        }
    }

    /// The chat the detail column shows — see `mainChatForFind`.
    private func mainChatOnScreen() -> String? {
        let detailID = Self.detailChatID(nav: nav, selectedSummaryID: selectedSummaryID,
                                         coordinatorConvoID: coordinatorConvoID,
                                         isStaleRestore: selectedSummaryID.map(isStaleRestore) ?? false,
                                         pinnedIDs: pinnedIDs)
        return Self.mainChatForFind(nav: nav, searchResultsShown: !searchQueryIsEmpty,
                                    detailChatID: detailID, columnShown: mainColumnPresence.isShown)
    }

    /// ⌘F's main-chat target: the chat the detail mounts (`detailChatID`)
    /// with its column actually on screen — not replaced by a sub-chat or
    /// the items pane in a narrow detail, where the bar would open
    /// invisibly (review I3) — and, on Conversations, no search results
    /// over it. The Coordinator page never shows search results.
    static func mainChatForFind(nav: MacNav, searchResultsShown: Bool,
                                detailChatID: String?, columnShown: Bool) -> String? {
        guard columnShown else { return nil }
        switch nav {
        case .conversations: return searchResultsShown ? nil : detailChatID
        case .coordinator, .desk: return detailChatID
        case .missions, .decisions, .memories, .boxes: return nil
        }
    }

    /// Whether Edit ▸ Find in Chat is enabled (review M2): Conversations,
    /// whose sidebar field is the fallback when no chat is on screen, or
    /// the Coordinator page with its chat on screen.
    static func canFindInChat(onConversations: Bool, mainHasChat: Bool) -> Bool {
        onConversations || mainHasChat
    }

    private func openChatSearch(_ convoID: String?, in cache: ChatVMCache) {
        guard let convoID, let deps, let session else { return }
        cache.viewModels(for: convoID, deps: deps, session: session).0.openChatSearch()
    }

    /// Whether Edit ▸ Search All Chats is enabled: its field lives in the
    /// Conversations sidebar (Bugbot, PR #236).
    static func canSearchAllChats(onConversations: Bool) -> Bool {
        onConversations
    }

    /// Edit ▸ Search All Chats (⇧⌘F). Only while the field is mounted
    /// (Conversations): the field consumes the flag in `onChange` and
    /// clears it, so a `true` set while it is absent would stick and turn
    /// every later request into a no-op (Bugbot, PR #195). `navChanged`
    /// clears it on the way out for the same reason.
    private func searchAllChats() {
        guard nav == .conversations else { return }
        focusSearch = true
    }

    private func goBack() {
        guard let place = history.goBack() else { return }
        lastRestoredPlace = place
        restore(place)
    }

    private func goForward() {
        guard let place = history.goForward() else { return }
        lastRestoredPlace = place
        restore(place)
    }

    /// The Memories list in the sidebar column. Its appearance starts the
    /// view model (load + live refetch); leaving the entry stops it.
    @ViewBuilder
    private var memoriesColumn: some View {
        if let memoriesVM, let localMemoriesVM {
            MacMemoriesColumn(viewModel: memoriesVM, localViewModel: localMemoriesVM, selection: $selectedMemory)
                // A new session's view model remounts the column, so its
                // `onAppear` starts that one.
                .id(ObjectIdentifier(memoriesVM))
        } else {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder
    private var boxesDetail: some View {
        if let deps, let session {
            MacBoxesPage(deps: deps, session: session, onOpenConversation: openConversationFromDecisions)
        } else {
            Color.clear
        }
    }

    @ViewBuilder
    private var memoryDetail: some View {
        if let memoriesVM, let localMemoriesVM {
            MacMemoryDetail(viewModel: memoriesVM, localViewModel: localMemoriesVM, selection: $selectedMemory)
        } else {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    /// A dashboard card pick, as opposed to `showMission(_:from:)`'s
    /// title-tap open: no originating conversation, so any "back to the
    /// conversation" affordance a PREVIOUS title-tap open left behind must
    /// clear here too — `navChanged` only clears it on leaving the
    /// Missions entry entirely, not on picking a different mission while
    /// already in it (Bugbot).
    private func pickMission(_ missionID: String) {
        missionBackConvoID = Self.missionBackConvoID(for: .sidebarPick)
        selectedMissionID = missionID
    }

    /// How a mission page was opened — a sidebar row carries no
    /// originating conversation; a title tap remembers the one it came
    /// from. Backs `missionBackConvoID(for:)`, a pure helper so
    /// `MacMissionsNavTests` can pin the rule without needing live view
    /// state (`missionBackConvoID` itself is private `@State`).
    enum MissionOpenSource { case sidebarPick; case titleTap(fromConvoID: String?) }

    /// The back-button conversation id to store for a mission opened via
    /// `source`.
    static func missionBackConvoID(for source: MissionOpenSource) -> String? {
        switch source {
        case .sidebarPick: return nil
        case .titleTap(let convoID): return convoID
        }
    }

    @ViewBuilder
    private var missionDetail: some View {
        if let id = selectedMissionID, let session {
            missionPage(id, session: session)
        } else if timelineShown, let missionsVM, let session {
            MacTimelineDetail(state: timeline, session: session, missionsViewModel: missionsVM, slot: $projectPageSlot,
                              actions: projectPageActions,
                              onOpenStory: openStory, onOpenSection: { timeline.storySection = $0 },
                              onRedirectStory: redirectStory)
                .id(ObjectIdentifier(missionsVM))
        } else if let missionsVM {
            projectsDetail(missionsVM)
        } else {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func missionPage(_ id: String, session: UserSession) -> some View {
        MacMissionPage(missionID: id, session: session, backConvoID: missionBackConvoID,
                       onBack: backToConversation,
                       onOpenMilestone: openMilestone,
                       onOpenItem: { id in
                           // Missions has no stack of its own on the
                           // Mac; an item opens where every item opens.
                           showDecisionsItem(id, switchingNav: true)
                       },
                       onOpenConversation: showConversation,
                       onShowDashboard: showMissionsDashboard,
                       onShowProject: showProject, onOpenMission: pickMission,
                       missionsViewModel: missionsVM)
    }

    /// The Projects entry with no mission open while the timeline is not
    /// shown: the missions dashboard on a journal too old for the timeline
    /// (no `/projects`, or a 404 on its weeks), else the wait for the
    /// timeline's view model.
    @ViewBuilder
    private func projectsDetail(_ vm: MissionsDashboardViewModel) -> some View {
        if vm.projectsSupported == false || timeline.viewModel?.isSupported == false {
            MacMissionsDashboard(viewModel: vm, onAction: handleDashboardAction)
                // A new session's view model is a new dashboard: its
                // `onAppear` must start that model's page work.
                .id(ObjectIdentifier(vm))
        } else {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var projectPageActions: MacProjectPageActions {
        MacProjectPageActions(onOpenMission: pickMission,
                              onOpenItem: { showDecisionsItem($0, switchingNav: true) },
                              onOpenMilestone: { openMilestone(convoID: $0.convoID, seq: $0.seq) },
                              onOpenConversationAt: { openMilestone(convoID: $0, seq: $1) })
    }

    /// Every dashboard tap (spec 2026-09-28 §3.1). A card is a sidebar-style
    /// pick (no "back to the conversation"); a session goes through
    /// `showConversation` like every "show me that chat"; an item opens
    /// where every item opens.
    private func handleDashboardAction(_ action: MissionsDashboardAction) {
        switch action {
        case .openMission(let id): pickMission(id)
        case .openSession(let id): showConversation(id)
        case .openItem(let id): showDecisionsItem(id, switchingNav: true)
        }
    }

    /// The nav column's binding: every click goes through
    /// `selectNavEntry`, including a click on the entry already selected.
    private var navEntrySelection: Binding<MacNav> {
        Binding(get: { nav }, set: { selectNavEntry($0) })
    }

    /// A nav-column click or ⌘2 on `entry` (review I1). Restores, title
    /// taps and "show me that chat" set `nav` directly and keep their page.
    private func selectNavEntry(_ entry: MacNav) {
        searchPageShown = false
        let landing = Self.selectingNavEntry(entry, selectedMissionID: selectedMissionID,
                                             missionBackConvoID: missionBackConvoID)
        missionBackConvoID = landing.missionBackConvoID
        selectedMissionID = landing.selectedMissionID
        if entry == .missions { timeline.openStory(nil) }
        nav = landing.nav
    }

    struct NavEntryLanding: Equatable {
        var nav: MacNav
        var selectedMissionID: String?
        var missionBackConvoID: String?
    }

    /// What choosing a nav entry does (review I1): Missions — a fresh
    /// entry from elsewhere, or a re-click while a mission or project page
    /// shows — always lands on the dashboard, so it is never unreachable
    /// from a page. The window's Back/Forward still restores a mission or
    /// project page (that path is `restore(_:)`, not this). Any other entry
    /// leaves the off-screen Missions state as it was.
    static func selectingNavEntry(_ entry: MacNav, selectedMissionID: String?,
                                  missionBackConvoID: String?) -> NavEntryLanding {
        guard entry == .missions else {
            return NavEntryLanding(nav: entry, selectedMissionID: selectedMissionID, missionBackConvoID: missionBackConvoID)
        }
        return NavEntryLanding(nav: .missions, selectedMissionID: nil, missionBackConvoID: nil)
    }

    /// The page's "All missions": the dashboard is the Missions place with
    /// no mission, so this records a history entry like any move.
    private func showMissionsDashboard() {
        missionBackConvoID = nil
        selectedMissionID = nil
        timeline.openStory(nil)
    }

    /// A pick in the timeline's list column: that week or list, with no
    /// project open over it.
    private func selectTimelinePlace(_ place: TimelinePlace) {
        searchPageShown = false
        showMissionsDashboard()
        timeline.select(place)
    }

    /// A week card or list row: the project's page over the timeline.
    private func openStory(_ projectID: String) {
        missionBackConvoID = nil
        selectedMissionID = nil
        timeline.openStory(projectID)
    }

    /// A merge redirect: the project open over the timeline turns out to
    /// have moved to `projectID`. The merged-into project's page takes the
    /// place in history rather than adding one, so Back lands on whatever
    /// came before instead of bouncing onto the merged project again.
    private func redirectStory(_ projectID: String) {
        history.replaceCurrent(MacPlace(detail: .timeline(place: timeline.place, story: projectID, section: nil)))
        timeline.openStory(projectID)
    }

    /// Whether Projects is the timeline: once its view model is built,
    /// unless the journal is too old for it (no `/projects`, or a 404 on
    /// the weeks), which keeps the missions dashboard.
    private var timelineShown: Bool {
        timeline.isShown && missionsVM?.projectsSupported != false
    }

    /// Projects came on screen: the timeline's first read, or a re-read.
    private func projectsShown() {
        guard let deps, let session else { return }
        let missions = missionsVM
        timeline.projectsShown {
            deps.makeTimelineViewModel(for: session, coordinatorConvoID: { [weak missions] in missions?.coordinatorConvoID })
        }
    }

    /// A project page — from a mission page's chip or breadcrumb, the
    /// header menu's "Open project", a link or search: the project's page
    /// over the timeline, which a first visit builds.
    private func showProject(_ projectID: String) {
        if timeline.viewModel == nil { projectsShown() }
        openStory(projectID)
        nav = .missions
    }

    /// The mission page for `missionID`, remembering the conversation it was
    /// opened from so the page can offer a way back.
    private func showMission(_ missionID: String, from convoID: String?) {
        missionBackConvoID = Self.missionBackConvoID(for: .titleTap(fromConvoID: convoID))
        selectedMissionID = missionID
        nav = .missions
    }

    /// A tapped `matron://mission/<n>` or `matron://project/<n>` link,
    /// resolved to its page. A mission opened from a conversation remembers
    /// it, as a title tap does, so the page offers the way back.
    private func openPageLink(_ target: MatronPageTarget) {
        switch target {
        case .mission(let id): showMission(id, from: nav == .conversations ? selectedSummaryID : nil)
        case .project(let id): showProject(id)
        }
    }

    /// A milestone tap: show its conversation, then park the jump on that
    /// room's cached view model — `focusOrPark` fires it once the stream is
    /// live, and a seq that no longer exists lands on the nearest earlier row.
    private func openMilestone(convoID: String, seq: Int64) {
        showConversation(convoID)
        guard let deps, let session else { return }
        let (chat, _) = chatCache(for: convoID).viewModels(for: convoID, deps: deps, session: session)
        Task { await chat.jumpToMilestone(seq: seq) }
    }

    /// Every "show me that chat" path — notification tap, cold-start drain,
    /// new-chat sheet, auto-open, Decisions origin link — goes through
    /// here so the Conversations entry comes forward even when the target
    /// is ALREADY selected (Bugbot, PR #195: the `selectedSummaryID`
    /// `onChange` alone never fires for a same-id assignment).
    /// Just the wire: the clamp that walks a selected `.missions` nav
    /// entry back to `.conversations` on the false edge lives here, in
    /// the setter, not in an `onChange` on `nav` — mirrors iOS
    /// `AppShellNavigation.missionsSupported`'s `didSet`, so a selection
    /// that already landed on `.missions` before the 404 answers is
    /// walked back the instant the flag flips false (CodeRabbit #209).
    private func setMissionsSupported(_ supported: Bool) {
        missionsSupported = supported
        guard !supported, nav == .missions else { return }
        nav = .conversations
    }

    private func navChanged(from old: MacNav, to new: MacNav) {
        // Any move to another place takes the Search page down.
        searchPageShown = false
        listLogger.log("nav \(String(describing: old), privacy: .public) → \(String(describing: new), privacy: .public) decision=\(selectedDecisionID ?? "nil", privacy: .public)")
        // The search field unmounts with Conversations; an unconsumed ⌘F
        // request must not outlive it (Bugbot, PR #195).
        if old == .conversations { focusSearch = false }
        // A stale Coordinator restore ends with the page (`presentedPlace`).
        if old == .coordinator { staleCoordinatorPlace = nil }
        // Clear the back affordance on the way out, so a later visit from
        // the nav column does not offer a stale "back to the conversation".
        if old == .missions, new != .missions { missionBackConvoID = nil }
        if new == .missions { projectsShown() }
        guard old == .decisions, new != .decisions else { return }
        decisionsPaneState.releaseAllSlots()
    }

    private func showConversation(_ convoID: String) {
        // A move of its own, even onto the place Back/Forward restored.
        // The chat is what was asked for, so the Search page steps aside
        // even when the chat is already selected (no selection change).
        lastRestoredPlace = nil
        searchPageShown = false
        let landing = Self.landingForShowingConversation(convoID, selected: selectedSummaryID,
                                                         coordinatorConvoID: coordinatorConvoID, pinnedIDs: pinnedIDs)
        nav = landing.nav
        // A same-id assignment never runs `handleSelectionChange`, so the
        // search results panel would stay over the chat (Bugbot, PR #195).
        if searchQueryIsEmpty == false { searchModel?.query = "" }
        if selectedSummaryID != landing.selection { selectedSummaryID = landing.selection }
        let route = Self.paneRoute(showingConversation: convoID)
        if paneRoute != route { paneRoute = route }
    }

    /// The route a conversation opened from somewhere else (a link, a
    /// search hit, a notification, an item's "Open conversation") gets:
    /// its chat on its own. An open tasks pane, sub-chat or room is closed
    /// rather than carried over from the chat the jump started in; in a
    /// narrow window the carried-over pane filled the detail area and
    /// hid the chat that was asked for. Clicking a row in the sidebar
    /// doesn't come through here and keeps an open pane open.
    static func paneRoute(showingConversation convoID: String) -> MacOwnedPaneRoute {
        MacOwnedPaneRoute(owner: convoID, route: nil)
    }

    struct ConversationShowLanding: Equatable {
        var nav: MacNav
        var selection: String?
    }

    /// Where `showConversation` leaves the window: the Coordinator's own
    /// conversation opens on its page with the
    /// Conversations selection untouched — never pointed at the
    /// Coordinator too — and anything else is selected under
    /// Conversations. The history observer then records the new place, so
    /// Back returns (conversation links, pin this).
    static func landingForShowingConversation(_ convoID: String, selected: String?,
                                              coordinatorConvoID: String?,
                                              pinnedIDs: Set<String> = []) -> ConversationShowLanding {
        let nav = navForShowingConversation(convoID, coordinatorConvoID: coordinatorConvoID, pinnedIDs: pinnedIDs)
        if nav != .conversations { return .init(nav: nav, selection: selected) }
        return .init(nav: .conversations, selection: convoID)
    }

    /// Detail column. Looks up the full `ChatSummary` from
    /// `viewModel.groups` by id, then routes it into `MacChatView`,
    /// which constructs its per-room `ChatViewModel` + `ComposerViewModel`
    /// from the cached `TimelineService` + `MediaService`. The
    /// "select a chat" content-unavailable view is the empty state for a
    /// `nil` selection. A non-nil selection always opens the detail column,
    /// even if `currentSummary` is momentarily `nil` — a conversation the
    /// bridge just created (`/start`) selects the instant its first frame
    /// hits the store, but the sidebar snapshot lands a GRDB
    /// `ValueObservation` main-hop later. `chatDetail(for:)` builds from the
    /// id with a title that fills in live once the snapshot arrives.
    @ViewBuilder
    private var detail: some View {
        if let id = selectedSummaryID,
           Self.detailShowsChat(id, coordinatorConvoID: coordinatorConvoID, isStaleRestore: isStaleRestore(id),
                                pinnedIDs: pinnedIDs) {
            chatDetail(for: id)
        } else {
            ContentUnavailableView(
                "Select a chat",
                systemImage: "bubble.left.and.bubble.right",
                description: Text("Pick a conversation from the sidebar.")
            )
        }
    }

    /// Builds the `MacChatView` for the selected id. Wrapped in a helper so
    /// the missing-environment branch (no deps / session) stays out of the
    /// main `body` flow. The `id(id)` modifier forces a fresh instance per
    /// row selection — so `@State` view models reset rather than holding
    /// stale data from the previous room. `currentSummary` may be `nil` for
    /// a just-created room whose sidebar snapshot hasn't landed yet; the
    /// title falls back to empty and fills in live once it does.
    @ViewBuilder
    private func chatDetail(for id: ChatSummary.ID) -> some View {
        if let deps, let session {
            MacChatSummaryReader(viewModel: viewModel, id: id) { summary in
            MacChatDetailGate(key: .init(
                id: id, title: summary?.title, boxName: summary?.boxName,
                sessionShort: summary?.sessionShort, boxShort: summary?.boxShort,
                roomBoxNames: summary?.roomBoxNames ?? [], roomBoxShorts: summary?.roomBoxShorts ?? [],
                paneRoute: paneRoute.route(for: id)
            )) {
            // The Coordinator's page mounts on its own cache
            // (`chatCache(for:)`).
            let cache = chatCache(for: id)
            let (chatVM, composerVM) = cache.viewModels(for: id, deps: deps, session: session)
            MacChatView(
                viewModel: chatVM,
                composerVM: composerVM,
                stripViewModel: cache.stripViewModel(forParent: id, deps: deps, session: session),
                // Given a child id, vend its cached (read-only timeline VM,
                // switcher strip VM). Used when the user opens a subagent
                // from the strip — the detail area splits to show the child
                // pane beside this parent timeline. `parentConvoID` from the
                // store keeps the id opaque.
                subChatProvider: { childID in
                    let parent = deps.parentConvoID(of: childID, for: session) ?? id
                    return cache.subChatViewModels(
                        for: childID, parentConvoID: parent, deps: deps, session: session)
                },
                // An agent-chat room this chat is in, opened from the
                // header's "Rooms · n": its cached timeline VM (the pane
                // has no composer) and the room's own strip.
                roomProvider: { roomID in
                    (cache.viewModels(for: roomID, deps: deps, session: session).0,
                     cache.stripViewModel(forParent: roomID, deps: deps, session: session))
                },
                // Spec 2026-09-23 §3: hoisted here so the pane's route
                // survives a conversation switch and the history can
                // restore it — see `paneRoute`'s declaration above.
                paneRoute: paneRouteBinding(for: id),
                chatTitle: summary?.title ?? "",
                boxName: summary?.boxName,
                sessionShort: summary?.sessionShort,
                boxShort: summary?.boxShort,
                roomBoxNames: summary?.roomBoxNames ?? [],
                roomBoxShorts: summary?.roomBoxShorts ?? [],
                isIntegrationFeed: summary?.isIntegrationFeed ?? false,
                // "Open" on a started spawn: select the spawned room in the
                // sidebar. `prepareConversation` first, exactly as the New
                // Chat sheet does before navigating to a freshly-started
                // conversation — the room may have no journal frames yet,
                // and the detail column needs a row to render.
                onOpenConversation: { roomID in
                    // `@MainActor in` explicitly: `chatDetail(for:)` is not
                    // an isolated context, so an unannotated Task would
                    // resume off the main thread after the await and write
                    // `selectedSummaryID` from there.
                    Task { @MainActor in
                        await deps.prepareConversation(for: session, id: roomID)
                        showConversation(roomID)
                    }
                },
                // Transcript milestone cards and the toolbar title both
                // open this conversation's mission, remembering where the
                // reader came from so `MacMissionPage` can offer a way
                // back.
                onOpenMission: { showMission($0, from: id) },
                onOpenProject: { showProject($0) }
            )
            }
            .equatable()
            }
            .id(id)
        } else {
            ContentUnavailableView(
                "Session unavailable",
                systemImage: "exclamationmark.triangle",
                description: Text("Sign in again to open this chat.")
            )
        }
    }

    private func runChatAction(_ action: @escaping (ChatService) async throws -> Void) {
        guard let deps, let session else { return }
        let chat = deps.chatService(for: session)
        Task { try? await action(chat) }
    }
}

/// The sidebar's conversation list, as its own view so that it — and only
/// it — re-evaluates when a chat-list snapshot lands. While agents are live
/// that is up to four times a second; read from `MacChatListView.body` the
/// same snapshot also rebuilt the open chat, the toolbar and every modifier
/// on the split view, which is what made a conversation switch stall while
/// online and not in an offline run.
struct MacChatSidebarList: View {
    let viewModel: ChatListViewModel
    @Binding var selection: ChatSummary.ID?
    let runChatAction: (@escaping (ChatService) async throws -> Void) -> Void
    /// Each row's bell-slash and its Notifications submenu read this. `nil`
    /// (previews, tests) draws neither.
    var notifyStore: NotifySettingsStore? = nil
    /// "Pin to Sidebar…" on one conversation; `nil` (no room, an old
    /// journal, previews) draws no item.
    var onPin: ((String) -> Void)? = nil
    /// Opens Archived; `nil` (previews, tests) draws no Archived button.
    var onShowArchived: (() -> Void)? = nil
    /// The session's journal store, which the list reads the chat list
    /// from; `nil` (previews) draws no list.
    var journalStore: JournalStore? = nil

    var body: some View {
        let _ = StallCauseRecorder.shared.note("Sidebar.body")
        if let journalStore {
            MacSidebarAppKitList(
                viewModel: viewModel, selection: $selection, runChatAction: runChatAction,
                notifyStore: notifyStore, onPin: onPin, onShowArchived: onShowArchived,
                source: MacSidebarChatSource(viewModel: viewModel, notifyStore: notifyStore, store: journalStore))
        }
    }
}

/// The Archived button pinned under the sidebar list, so it is in reach
/// however long the list is.
struct MacArchivedButtonRow: View {
    let action: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            Button(action: action) {
                Label("Archived", systemImage: "archivebox")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.matronSecondary)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .accessibilityIdentifier("sidebar.archived")
        }
        .background(.bar)
    }
}

/// Reads the selected chat's summary out of the list snapshot, so the
/// snapshot dependency lives here rather than in `MacChatListView.body`.
/// The Coordinator is left out of `groups`, so its page reads the hidden
/// summary.
struct MacChatSummaryReader<Content: View>: View {
    let viewModel: ChatListViewModel
    let id: ChatSummary.ID
    @ViewBuilder let content: (ChatSummary?) -> Content

    var body: some View {
        content(Self.summary(id, groups: viewModel.groups, hidden: viewModel.hiddenSummary,
                             pinned: viewModel.pinnedSummaries, openedOutsideList: viewModel.openedOutsideList))
    }

    static func summary(_ id: ChatSummary.ID, groups: [ChatListViewModel.GroupedSummaries], hidden: ChatSummary?,
                        pinned: [String: ChatSummary] = [:],
                        openedOutsideList: [String: ChatSummary] = [:]) -> ChatSummary? {
        if let desk = pinned[id] { return desk }
        if let listed = groups.lazy.flatMap(\.summaries).first(where: { $0.id == id }) { return listed }
        if hidden?.id == id { return hidden }
        // Opened from Archived.
        return openedOutsideList[id]
    }

}

/// Stops a re-evaluation at the chat detail unless something the detail
/// draws has changed. `MacChatView` takes closures, which SwiftUI cannot
/// compare, so without this gate every snapshot that reaches the reader
/// above re-runs the whole chat column's body.
struct MacChatDetailGate<Content: View>: View, Equatable {
    struct Key: Equatable {
        let id: ChatSummary.ID
        let title: String?
        let boxName: String?
        let sessionShort: String?
        let boxShort: String?
        let roomBoxNames: [String]
        let roomBoxShorts: [String]
        /// The pane route reaches `MacChatView` as a `Binding`, which
        /// tracks its source on its own; carried here as well so the gate
        /// never depends on that.
        let paneRoute: MacChatPaneRoute?
    }

    let key: Key
    @ViewBuilder let content: () -> Content

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.key == rhs.key }

    var body: some View { content() }
}

/// Row view with hover-tint state held locally so it doesn't muddy the
/// view-model. Keeps the same column composition as the iOS row but with
/// Mac-appropriate sizing (28pt avatar vs 36pt on iPhone).
struct MacChatRow: View {
    let summary: ChatSummary
    /// Level None or a running mute: the bell-slash beside the badges.
    var isNotifySilenced = false
    /// A session that arrived without the user starting it here and has not
    /// been opened since (`ChatListViewModel.newConversationIDs`).
    var isNew = false
    @State private var isHovered = false

    @Environment(\.colorScheme) private var colorScheme

    /// `A:bc Title` as ONE Text — colored box letter + session short at
    /// the START of the eye scan, replacing the trailing BoxChip capsule
    /// (same composition as the iOS ChatRow; halves gated upstream in
    /// JournalChatService).
    private var titleLine: Text {
        // Multi-agent rooms lead with every participating box as a colored
        // letter (`A↔B`, `A,B,C`); the tag already says "room", so the
        // bridge's 🔗 title marker is dropped beside it (same composition
        // as the iOS ChatRow).
        if let tag = SessionTagText.room(
            letters: summary.roomBoxShorts,
            names: summary.roomBoxNames,
            sessionShort: summary.sessionShort,
            colorScheme: colorScheme
        ) {
            return tag + Text(" ") + Text(SessionTag.titleBesideRoomTag(summary.title))
        }
        guard let tag = SessionTagText.run(
            boxLetter: summary.boxShort,
            boxName: summary.boxName,
            sessionShort: summary.sessionShort,
            colorScheme: colorScheme
        ) else { return Text(summary.title) }
        return tag + Text(" ") + Text(summary.title)
    }

    var body: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                titleLine.font(.system(size: 14)).lineLimit(1)
                HStack(spacing: 4) {
                    // Snippet renders unconditionally with reserved space
                    // so row height stays fixed while messages stream in
                    // (an appearing/disappearing snippet line made the
                    // whole list jiggle as chats updated). An EMPTY
                    // snippet must render a space, not "" — SwiftUI only
                    // reserves the line when there's a character to lay
                    // out, so a snippet-less row collapsed shorter (same
                    // fix as the iOS ChatRow).
                    Text(summary.snippet.isEmpty ? " " : summary.snippet)
                        .font(.system(size: 12))
                        .foregroundStyle(.matronSecondary)
                        .lineLimit(1, reservesSpace: true)
                    if let lastActivity = summary.lastActivity {
                        if !summary.snippet.isEmpty {
                            Text("·").foregroundStyle(.matronSecondary)
                        }
                        RelativeMinuteTimeView(lastActivity)
                            .font(.system(size: 12))
                            .foregroundStyle(.matronSecondary)
                            .layoutPriority(1)
                    }
                }
            }
            Spacer(minLength: 0)
            HStack(spacing: 4) {
                if isNotifySilenced {
                    MacConvoNotifySilencedIcon().font(.system(size: 11))
                }
                if isNew { NewSessionBadge() }
                NeedsYouBadge(count: summary.needsUserCount)
                UnreadBadge(count: summary.unreadCount)
            }
        }
        .padding(.vertical, 4)
        .padding(.horizontal, 4)
        .background(isHovered ? Color.gray.opacity(0.08) : Color.clear)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .onHover { hovering in
            isHovered = hovering
        }
    }
}

/// Phase 2 placeholder for the `+` toolbar button's sheet. Task 14 lands
/// the real `NewChatSheet`. Replacing the body in Task 14 is a one-line
/// swap once the iOS sheet is shared cross-platform.
private struct MacNewChatPlaceholder: View {
    let onDismiss: () -> Void
    var body: some View {
        VStack(spacing: 12) {
            Text("New chat — Task 14").font(.headline)
            Text("Bot picker lands in Task 14.")
                .font(.caption)
                .foregroundStyle(.matronSecondary)
            Button("Dismiss", action: onDismiss)
        }
        .padding(40)
        .frame(width: 320)
    }
}
