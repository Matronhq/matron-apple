import SwiftUI
import UIKit
import os
import MatronChat
import MatronModels
import MatronJournal
import MatronViewModels
import MatronDesignSystem

/// Un-gated (notice-level) breadcrumbs for rare view-layer anomalies —
/// same forensic role as the sync layer's lifecycle warnings.
private let chatViewLogger = Logger(subsystem: "chat.matron", category: "ios-chat-view")

/// iOS chat screen. Hosts a scrollable timeline (LazyVStack rendering each
/// `TimelineItem` via `TimelineItemView`) above a `ComposerView`. The
/// navigation toolbar shows the chat title, the tasks page button and a ⋯
/// menu whose Session info presents a `SessionStatusSheet` (context gauge,
/// usage bars, the media browser link and this chat's subagents).
///
/// `viewModel.start()` runs in `.task`; `viewModel.stop()` runs in
/// `.onDisappear` to release the AsyncStream's continuation. This mirrors
/// the `ChatListView` pattern from Phase 1.
///
/// Task 11 (journal rewire) drops the per-bot verification banner and its
/// SAS sheet — the journal stack has no per-bot identity-verification
/// concept.
struct ChatView: View {
    @State var viewModel: ChatViewModel
    @State var composerVM: ComposerViewModel
    /// Running-subagent strip source. Keyed by this chat's own convo id, so
    /// it lists the subagents this conversation spawned. Started/stopped
    /// with the view; hidden entirely when no child is running.
    @State var stripViewModel: SubChatStripViewModel
    /// App lifecycle — drives `viewModel.handleForeground()` so a
    /// background→foreground timeline re-sync doesn't flash the empty
    /// placeholder. `wasBackgrounded` filters out `.inactive`↔`.active`
    /// blips (notification centre, etc.) so only a real resume triggers it.
    @Environment(\.scenePhase) private var scenePhase
    /// Deep-link target for the "Open" affordance on a started spawn — the
    /// same stack the sub-chat links push onto.
    @Environment(\.chatNavigationPath) private var navigationPath
    @Environment(\.appDependencies) private var deps
    @Environment(\.currentSession) private var session
    /// Opens a project chip tapped from the missions sheet, on whichever
    /// stack this chat is mounted in.
    @Environment(\.openProject) private var openProject
    /// Voice mode, talking to this conversation (spec 2026-10-03 §6).
    @Environment(\.openVoiceMode) private var openVoiceMode
    /// The Coordinator tab's root chat: its header reads "Coordinator".
    @Environment(\.isCoordinatorRootChat) private var isCoordinatorRootChat
    @State private var showCoordinatorRequests = false
    /// Back to the tab the app jumped to the Coordinator from; set on the
    /// Coordinator's root chat only.
    @Environment(\.coordinatorRootBack) private var coordinatorRootBack
    /// In the iPad's split shell the tracker sits beside the chat when
    /// the column is wide enough (`ChatPagerModel.showsTrackerAlongside`).
    @Environment(\.isInSplitShell) private var isInSplitShell
    /// The width of this chat's column, for that rule.
    @State private var columnWidth: CGFloat = 0
    /// The user's choice to hide the tracker pane beside the chat, kept
    /// for every chat.
    @AppStorage("chat.trackerPaneHidden") private var trackerPaneHidden = false
    @State private var wasBackgrounded = false
    /// Local text for the in-conversation search bar's field — seeded from
    /// `viewModel.chatSearch?.query`, submitted back via `beginChatSearch`.
    @State private var chatSearchQuery = ""
    /// The UIKit timeline's follow state + commands for the SwiftUI chrome.
    @State private var timelineBridge = ChatTimelineBridge()

    /// "Open" on a started spawn — push the room the child talks in.
    private func openSpawnedRoom(_ roomID: String) {
        Task { @MainActor in
            await pushSpawnedRoom(roomID, path: navigationPath, deps: deps, session: session)
        }
    }

    /// Pushes a tracker item onto the OUTER chat stack as an `ItemRoute`
    /// (spec §4) — never a local `NavigationStack`, which pops the outer
    /// one on iOS 26 (PR #188). Static so `ChatPagerTests` can pin it
    /// against a bare binding. Idempotent for the item already on top.
    static func pushItem(_ itemID: String, onto path: Binding<[String]>?) {
        guard let path else { return }
        let value = ItemRoute(id: itemID).pathValue
        guard path.wrappedValue.last != value else { return }
        path.wrappedValue.append(value)
    }

    /// What the header's ⋯ menu offers. Everything but the tasks page
    /// lives here, so the title keeps the width of the bar.
    enum OverflowAction: Equatable {
        case sessionInfo
        case findInChat
        case voiceMode
    }

    /// The ⋯ menu's entries, in order: Session info always, Find where
    /// the journal supports chat search, voice mode where it can run and
    /// on the chat page only. Static so a test pins the rule.
    static func overflowActions(page: ChatPage, supportsChatSearch: Bool,
                                canOpenVoiceMode: Bool) -> [OverflowAction] {
        var actions: [OverflowAction] = [.sessionInfo]
        if supportsChatSearch { actions.append(.findInChat) }
        if canOpenVoiceMode, page == .chat { actions.append(.voiceMode) }
        return actions
    }

    /// The header's ⋯ menu — see `overflowActions(page:supportsChatSearch:canOpenVoiceMode:)`.
    @ToolbarContentBuilder
    private var overflowMenu: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            Menu {
                if isCoordinatorRootChat {
                    Button { showCoordinatorRequests = true } label: {
                        Label("Your requests", systemImage: "clock.arrow.circlepath")
                    }
                    .accessibilityIdentifier("chat.yourRequests")
                }
                ForEach(Self.overflowActions(page: pager.page, supportsChatSearch: viewModel.supportsChatSearch,
                                             canOpenVoiceMode: openVoiceMode != nil), id: \.self) { action in
                    overflowButton(action)
                }
            } label: {
                Image(systemName: "ellipsis")
            }
            .accessibilityLabel("More")
            .accessibilityIdentifier("chat.more")
        }
    }

    @ViewBuilder
    private func overflowButton(_ action: OverflowAction) -> some View {
        switch action {
        case .sessionInfo:
            Button { showSessionStatus = true } label: {
                Label("Session info", systemImage: "info.circle")
            }
        case .findInChat:
            Button { Self.findInChat(pager: pager) { viewModel.openChatSearch() } } label: {
                Label("Find in chat", systemImage: "magnifyingglass")
            }
        case .voiceMode:
            Button {
                openVoiceMode?(.conversation(id: viewModel.roomID, title: SessionTag.titleBesideRoomTag(headerTitle),
                                             boxName: boxName))
            } label: {
                Label("Voice mode", systemImage: "waveform")
            }
            .accessibilityIdentifier("voice-mode-chat")
        }
    }

    /// Opens the search bar from the ⋯ menu or the info sheet. The bar
    /// lives on the chat page, so the pager goes there FIRST — opened from Tasks, the field
    /// would take focus off-screen and raise the keyboard over the tasks
    /// list (Bugbot, PR #236).
    static func findInChat(pager: ChatPagerModel, open: () -> Void) {
        withAnimation { pager.go(to: .chat) }
        open()
    }

    /// Static twin of `pushItem` — a mission rides the same `[String]`
    /// stack the chat itself is mounted on. Idempotent for the mission
    /// already on top, mirroring `pushItem` (a double title tap or a
    /// second milestone-card tap for the same mission must not stack two
    /// identical pages).
    static func pushMission(_ missionID: String, onto path: Binding<[String]>?) {
        guard let path else { return }
        let value = MissionRoute(id: missionID).pathValue
        guard path.wrappedValue.last != value else { return }
        path.wrappedValue.append(value)
    }

    /// Pops the top entry of the OUTER chat stack — the full-width swipe
    /// back. Only the top entry: a subagent viewer pops
    /// to its parent, a top-level chat to the list. Static for the tests.
    static func popChat(from path: Binding<[String]>?) {
        guard let path, !path.wrappedValue.isEmpty else { return }
        path.wrappedValue.removeLast()
    }

    /// Whether the navigation bar's own back button is suppressed. The
    /// tasks page is a page OF this conversation, not a sibling of it, so
    /// its top-left must lead back to the conversation — the system
    /// button pops the whole destination and lands on the conversation
    /// list instead. A leading button that pages back
    /// takes its place below. Hiding it also hands the leading-edge
    /// swipe to the pager, which pages back for the same reason.
    static func hidesSystemBackButton(page: ChatPage) -> Bool {
        page == .tasks
    }

    /// Tapping an inline `.itemMarker` card pushes that item onto the
    /// outer stack straight away — no need to page to the tracker first.
    private func openItem(_ itemID: String) {
        Self.pushItem(itemID, onto: navigationPath)
    }

    /// A tapped milestone card opens its mission on whichever stack this
    /// chat is mounted in — the same rule `openItem` follows.
    private func openMission(_ missionID: String) {
        Self.pushMission(missionID, onto: navigationPath)
    }

    /// A tapped `matron://item/<n>` link in a message body, resolved by the
    /// shared `TrackerItemLinkResolver` (one local lookup, one
    /// `refresh(scope: .all)` retry). A known item opens exactly where an
    /// inline item card opens it. A number this device still doesn't have
    /// leaves the reader EXACTLY where they were — paging to the tracker
    /// would cost them their place in the conversation to show them a list
    /// that by definition doesn't contain the item — and says so in the
    /// tracker alert instead.
    ///
    /// Answers what the tap should do; `trackerItemLinks` decides whether
    /// it still MAY (fix round 5 — a slow resolve must not navigate over
    /// the tap that overtook it).
    @MainActor private func openTrackerItem(num: Int) async -> TrackerItemLinkOutcome {
        guard let deps, let session else { return .ignore }
        let outcome = await deps.trackerItemLinkOutcome(num: num, session: session)
        if case .explain = outcome {
            chatViewLogger.notice("item link #\(num, privacy: .public) did not resolve — staying put")
        }
        return outcome
    }

    /// Generation token from the observation THIS view instance started;
    /// `onDisappear` only stops the VM if it still matches (see there).
    @State private var startedGeneration = 0
    /// Same guard for the shared per-parent strip VM: pushing a sub-chat
    /// runs the child's `.task` (which restarts the shared strip) before
    /// this view's `onDisappear`, so an unconditional `stop()` here would
    /// kill the child's freshly-started stream.
    @State private var stripStartedGeneration = 0
    /// Backing state for the fullscreen attachment preview. `nil`
    /// hides the sheet; setting either case presents it via
    /// `.sheet(item:)`. `.image` draws the pinch-zoom viewer; `.file`
    /// drives a small share sheet around `ShareLink(item:)` so the
    /// user can save / forward the attachment without leaving the
    /// chat.
    @State private var attachmentPreview: AttachmentPreview?
    /// ⋯ menu's Session info → session-status sheet (context gauge + usage bars).
    @State private var showSessionStatus = false
    /// Media/files/links toolbar button → the per-chat browser sheet.
    @State private var showMediaBrowser = false
    /// Set by the info sheet's media link; consumed in its `onDismiss` to
    /// present the browser once the sheet slot is free.
    @State private var pendingMediaOpen = false
    /// Child convo id chosen from the info sheet's subagents list; consumed
    /// in the same `onDismiss` to push it onto the parent stack. Pushing
    /// while the sheet is still up races the dismissal animation, and the
    /// sheet has no access to this view's `navigationPath` regardless.
    @State private var pendingChildOpen: String?
    /// Set by the info sheet's "Find in chat" row; consumed in its
    /// `onDismiss` so the bar's field can take focus.
    @State private var pendingFindOpen = false
    /// Every mission this conversation touched (spec 2026-09-30 §3, §6),
    /// for the chip under the title. Empty until the store answers.
    @State private var conversationMissions = ConversationMissions()
    @State private var showMissionsSheet = false
    /// Set by a sheet row; pushed once the sheet has gone (one sheet per
    /// presenter, as with `pendingChildOpen`).
    @State private var pendingMissionOpen: String?
    /// Set by the sheet's project chip; opened once the sheet has gone, the
    /// same hand-off as `pendingMissionOpen`.
    @State private var pendingProjectOpen: String?
    @State private var missionProjectTitles: [String: String] = [:]

    /// The header's second-line layout, for the test; the view itself is
    /// `ChatHeaderSubtitle`.
    static func headerSubtitleLayout(context: String?, missions: ConversationMissions,
                                     roomCount: Int = 0) -> ChatHeaderSubtitle.Layout {
        ChatHeaderSubtitle.layout(context: context, missions: missions, roomCount: roomCount)
    }

    /// The agent-chat rooms this conversation takes part in — the header's
    /// "Rooms · n" chip and the sheet it opens. Created
    /// and started in `.task` like `itemsVM`. Internal, not private, so a
    /// test can hand in its own.
    @State var roomsVM: ConversationRoomsViewModel?
    @State private var showRoomsSheet = false
    /// What a tap inside the rooms sheet asked for that has to wait until
    /// the sheet has gone (one sheet per presenter, and the chat's stack
    /// is under it): open the room as a chat, follow an item link.
    @State private var afterRoomsSheet: (() -> Void)?

    /// Tasks page (spec §4). The items VM is created and started in `.task`
    /// regardless of which page shows — the toolbar's `NeedsYouBadge` needs
    /// a live `needsYouCount` on the chat page — and stopped in the same
    /// `onDisappear` that stops `viewModel`/`stripViewModel`.
    @State private var itemsVM: ItemsPanelViewModel?
    @State private var pager = ChatPagerModel()
    /// `[#65](matron://item/65)` taps from any message body.
    /// The relay's `action` is installed into the environment with a stable
    /// closure identity (see `TrackerItemLinkRelay`) and the navigation
    /// itself happens in `onChange` below, with current values.
    @State private var itemLinkRelay = TrackerItemLinkRelay()
    @State private var showCreateItem = false
    /// id→label for the tracker's "All" rows; one cheap store scan per
    /// scope switch (`conversationOriginLabels()`).
    @State private var originTitles: [String: String] = [:]
    /// Sheet payload for fullscreen attachment previews. Identifiable
    /// via a per-present UUID so two consecutive taps re-mount the
    /// sheet (and so `.sheet(item:)` doesn't conflate two separate
    /// images).
    fileprivate enum AttachmentPreview: Identifiable {
        case image(id: UUID = UUID(), ImageGallery)
        case file(id: UUID = UUID(), URL, filename: String)
        /// A markdown file → the in-app markdown preview.
        case markdown(id: UUID = UUID(), MarkdownPreviewRequest)

        var id: UUID {
            switch self {
            case .image(let id, _): return id
            case .file(let id, _, _): return id
            case .markdown(let id, _): return id
            }
        }
    }

    let chatTitle: String
    /// Which agent box runs this session, or nil when the user has fewer
    /// than two boxes. Threaded from the list's ChatSummary (same source as
    /// the row chip) so header and row can never disagree.
    var boxName: String? = nil
    /// The `A:bc` tag halves, threaded from the list summary like `boxName`
    /// (see ChatSummary.sessionShort / .boxShort). Composed ahead of the
    /// title in the principal item so the in-chat header matches the row.
    var sessionShort: String? = nil
    var boxShort: String? = nil
    /// Multi-agent room participants (ChatSummary.roomBoxNames /
    /// .roomBoxShorts, parallel arrays), threaded like the halves above so
    /// a room's header shows the same colored `A↔B` tag as its row.
    var roomBoxNames: [String] = []
    var roomBoxShorts: [String] = []
    /// An integration's feed (ChatSummary.isIntegrationFeed): read-only,
    /// so the composer gives way to `IntegrationFeedFooter`.
    var isIntegrationFeed: Bool = false
    /// Vends what the rooms sheet shows for a conversation id: an
    /// agent-chat room, or a subagent opened from a room's timeline.
    /// `nil` (previews, tests) leaves the chip without a sheet.
    var roomProvider: ((String) -> RoomSheetConversation)? = nil

    @Environment(\.colorScheme) private var colorScheme

    /// The Coordinator tab's root chat reads "Coordinator" — the role,
    /// not whatever its session happens to be called, and no tag beside
    /// it. Every other chat keeps its own title. Static so a test pins it.
    static func headerTitle(chatTitle: String, isCoordinatorRoot: Bool) -> String {
        isCoordinatorRoot ? "Coordinator" : chatTitle
    }

    private var headerTitle: String {
        Self.headerTitle(chatTitle: chatTitle, isCoordinatorRoot: isCoordinatorRootChat)
    }

    /// `A:bc Title` (or `A↔B:bc Title` for a multi-agent room) as one Text
    /// — same composition and fallbacks as ChatRow's titleLine. The
    /// Coordinator's root chat is just "Coordinator".
    private var titleText: Text {
        if isCoordinatorRootChat { return Text(headerTitle) }
        if let tag = SessionTagText.room(
            letters: roomBoxShorts,
            names: roomBoxNames,
            sessionShort: sessionShort,
            colorScheme: colorScheme
        ) {
            return tag + Text(" ") + Text(SessionTag.titleBesideRoomTag(chatTitle))
        }
        guard let tag = SessionTagText.run(
            boxLetter: boxShort,
            boxName: boxName,
            sessionShort: sessionShort,
            colorScheme: colorScheme
        ) else { return Text(chatTitle) }
        return tag + Text(" ") + Text(chatTitle)
    }

    /// What VoiceOver reads for the principal title: the visible tag's
    /// meaning spelled out (box names, session short), not just the clean
    /// title — sighted users see the `A:bc` tag, so the label must carry
    /// it too. Static for unit-testability (ChatViewBindingTests).
    static func accessibilityTitle(
        chatTitle: String,
        boxName: String?,
        sessionShort: String?,
        roomBoxNames: [String]
    ) -> String {
        SessionTag.accessibilityTitle(
            chatTitle: chatTitle, boxName: boxName,
            sessionShort: sessionShort, roomBoxNames: roomBoxNames)
    }

    /// "box · ~/workdir" for the small line under the nav title. Either part
    /// can be missing (single-box users get no box name; the workdir only
    /// arrives with the first session-status frame) — show what's known,
    /// nil hides the line entirely. Static so the composition is unit-testable
    /// without rendering (see ChatViewBindingTests).
    static func contextLine(boxName: String?, workdir: String?) -> String? {
        let path = workdir.map(UsageMetersFormat.homeAbbreviated)
        let parts = [boxName, path].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var chatContextLine: String? {
        Self.contextLine(boxName: boxName, workdir: viewModel.sessionStatus?.workdir)
    }

    /// The principal toolbar item's content — the title, plus "box ·
    /// ~/workdir" and this conversation's mission chip on the shared
    /// second line.
    ///
    /// The VoiceOver label sits on the title line alone, not on the stack:
    /// a label on the container would cover the mission chip too, hiding
    /// the chip's own label and hint. The "box · ~/workdir" line reads as
    /// its own element, so the title carries no value repeating it.
    private var titleStack: some View {
        VStack(spacing: 1) {
            HStack(spacing: 4) {
                titleText
                    .font(.headline)
                    .lineLimit(1)
                    .accessibilityLabel(isCoordinatorRootChat ? headerTitle : Self.accessibilityTitle(
                        chatTitle: chatTitle,
                        boxName: boxName,
                        sessionShort: sessionShort,
                        roomBoxNames: roomBoxNames
                    ))
                if notifyStore?.state(for: viewModel.roomID).isSilenced == true {
                    ConvoNotifySilencedIcon().font(.caption)
                }
            }
            // "box · ~/workdir" stays; the mission chip joins
            // it, the workdir truncating first, or drops to a third line.
            ChatHeaderSubtitle(context: chatContextLine, missions: conversationMissions,
                               onTapChip: { openMissionsSheet() },
                               roomCount: roomProvider == nil ? 0 : (roomsVM?.rooms.count ?? 0),
                               onTapRooms: { showRoomsSheet = true },
                               conversationTitle: headerTitle)
        }
    }

    /// The user's journal settings: the display mode sets where the
    /// Coordinator's root chat starts.
    private var userSettings: UserSettingsStore? {
        guard let deps, let session else { return nil }
        return deps.userSettings(for: session)
    }

    /// Whether the Coordinator's root chat starts in its quiet view: only
    /// in the Quiet display mode (and before the journal's settings answer).
    /// Read only on the Coordinator's root chat.
    private var coordinatorStartsQuiet: Bool {
        userSettings?.coordinatorStartsQuiet ?? true
    }

    /// Starts the Coordinator's root chat where the display mode says;
    /// every other chat shows everything.
    private func startQuietView() {
        guard isCoordinatorRootChat else {
            viewModel.quietView = false
            return
        }
        viewModel.startQuietView(coordinatorStartsQuiet, revision: userSettings?.displayModeRevision ?? 0)
    }

    /// This chat's bell-slash and the ⓘ sheet's Notifications menu read it.
    private var notifyStore: NotifySettingsStore? {
        guard let deps, let session else { return nil }
        return deps.notifySettings(for: session)
    }

    private func openMissionsSheet() {
        if let deps, let session {
            let projects = (try? deps.journalStore(for: session).projects()) ?? []
            missionProjectTitles = Dictionary(projects.map { ($0.id, $0.title) }, uniquingKeysWith: { first, _ in first })
        }
        showMissionsSheet = true
    }

    private var chatPage: some View {
        VStack(spacing: 0) {
            // The connection has been down for a few seconds: say so here
            // too, since the chat list's indicator is out of sight.
            ChatConnectionBanner()
            // QA finding #10: surface upstream stream failures (e.g.
            // `SyncReadyError.timeout`) in a banner above the timeline
            // so the user understands why nothing is loading instead
            // of staring at an empty scroll view.
            if let errorMessage = viewModel.error {
                Text(errorMessage)
                    .font(.callout)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    // Below the floating title, which can't be read over red.
                    .background(Color.red.opacity(0.9), ignoresSafeAreaEdges: [])
                    .accessibilityLabel("Chat error: \(errorMessage)")
            }
            // In-conversation search (armed by a grouped search-result
            // tap, or opened empty by "Find in chat"). Field text is local, seeded from the VM's query;
            // submit re-runs the room-scoped search. Same slot as the Mac.
            if let searchState = viewModel.chatSearch {
                ChatSearchBar(
                    query: $chatSearchQuery,
                    matchCount: searchState.matchSeqs.count,
                    matchIndex: searchState.index,
                    isAwaitingQuery: searchState.isAwaitingQuery,
                    wantsFieldFocus: viewModel.chatSearchWantsFieldFocus,
                    onFieldFocused: { viewModel.chatSearchFieldFocusHandled() },
                    onSubmit: { Task { await viewModel.beginChatSearch(query: chatSearchQuery) } },
                    onOlder: { Task { await viewModel.stepChatSearch(older: true) } },
                    onNewer: { Task { await viewModel.stepChatSearch(older: false) } },
                    onClose: { viewModel.endChatSearch() }
                )
                .onAppear { chatSearchQuery = searchState.query }
                .onChange(of: searchState.query) { _, newQuery in
                    chatSearchQuery = newQuery
                }
            }
            // Tap-to-compact nudge once the session's context passes the
            // absolute threshold (see CompactContextBanner.shouldShow).
            // Sits between the error banner and the subagent strip, same
            // slot as the Android client.
            if let context = viewModel.sessionStatus?.context,
               CompactContextBanner.shouldShow(context) {
                CompactContextBanner(tokens: context.tokens) {
                    Task { await viewModel.sendCommand("/compact") }
                }
            }
            // Sticky strip of running subagents pinned above the timeline.
            // Hidden when none are running (see RunningSubagentStrip). Tap a
            // pill to open that subagent's read-only sub-chat.
            RunningSubagentStrip(viewModel: stripViewModel)
            if viewModel.settledEmpty && viewModel.error == nil {
                // Settled-empty branch: gated on the debounced
                // `settledEmpty` (not raw `items.isEmpty`) so the
                // placeholder doesn't flash while the first snapshot loads
                // OR on a transient timeline reset — both produce a
                // momentary empty `items` that repopulates within a tick.
                // See `ChatViewModel.settledEmpty`.
                EmptyChatPlaceholder(botName: chatTitle)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                uikitTimeline
            }
            if isIntegrationFeed {
                IntegrationFeedFooter()
            } else {
                ComposerView(viewModel: composerVM, voiceNoteTitle: headerTitle)
            }
        }
    }

    /// The timeline (spec 2026-09-26). `ChatTimelineController` owns
    /// scrolling; the overlays are SwiftUI controls driven by
    /// `timelineBridge`.
    private var uikitTimeline: some View {
        ChatTimelineView(
            viewModel: viewModel,
            stripViewModel: stripViewModel,
            bridge: timelineBridge,
            actions: ChatTimelineActions(
                openSubChat: { id in navigationPath?.wrappedValue.append(id) },
                openSpawnRoom: openSpawnedRoom,
                openItem: openItem,
                openMission: openMission,
                previewFile: { url, filename in attachmentPreview = .file(url, filename: filename) },
                tapImage: { url, image in
                    attachmentPreview = .image(ImageGalleries.conversation(
                        tapped: url, image: image, chatViewModel: viewModel, deps: deps, session: session))
                },
                previewMarkdown: { attachmentPreview = .markdown($0) },
                // No message bar in an integration's feed: nothing to reply in.
                quote: isIntegrationFeed ? nil : { content, passage in
                    guard let quote = ChatQuote.from(content, convoID: viewModel.roomID, ownName: session?.userID,
                                                     passage: passage) else { return }
                    composerVM.addQuote(quote)
                }
            )
        )
        // Persist cross-device ask-user answers the moment a snapshot
        // shows them, so a resolved inline card stays resolved even if a
        // later transient snapshot drops the answer event (bugbot
        // "Cross-device answers not persisted").
        .onChange(of: viewModel.items) { _, _ in
            viewModel.persistVisibleAnswers()
        }
        // The consent badge's Stop session asks first; its cell cannot
        // present, so the confirmation hangs here.
        .stopSessionConfirmation(
            pendingConvoID: viewModel.pendingSessionStop,
            onConfirm: { convoID in Task { await viewModel.confirmSessionStop(convoID: convoID) } },
            onCancel: { viewModel.cancelPendingSessionStop() })
        .overlay {
            if viewModel.rows.isEmpty || timelineBridge.isLoadingFirstRows { TimelineLoadingIndicator() }
        }
        .overlay(alignment: .top) {
            MinDisplayDuration(while: viewModel.isPaginatingBackward) { visible in
                if visible {
                    PaginatingHeader()
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .animation(.easeInOut(duration: 0.18), value: viewModel.isPaginatingBackward)
        }
        .overlay(alignment: .bottomTrailing) {
            if !timelineBridge.isFollowingTail {
                JumpToBottomButton(sent: timelineBridge.sentPill) { timelineBridge.jumpToBottom() }
            }
        }
        .overlay(alignment: .topTrailing) {
            MinDisplayDuration(while: viewModel.isTurnRunning || viewModel.activityLabel != nil) { stopVisible in
                ChatTopTrailingControls(
                    showsStop: stopVisible,
                    showsJump: ChatTopTrailingControls.showsJump(
                        isFollowingTail: timelineBridge.isFollowingTail,
                        isTasksPage: pager.page == .tasks
                    ),
                    onStop: { Task { await viewModel.sendCommand("!esc") } },
                    onJump: { Task { await viewModel.jumpToLastOwnMessage() } }
                )
            }
        }
    }

    /// Page 1: this conversation's tracker (the existing `itemsVM`, scope
    /// defaulting to this chat, picker available). No `NavigationStack` of
    /// its own — item detail is pushed onto the OUTER stack as an
    /// `ItemRoute` (spec §4; PR #188).
    @ViewBuilder
    private var tasksPage: some View {
        if let itemsVM {
            ItemsListView(
                model: .init(
                    needsYou: itemsVM.sections.needsYou,
                    tasks: itemsVM.sections.tasks,
                    decisions: itemsVM.sections.decisions,
                    done: itemsVM.sections.done,
                    originTitles: originTitles,
                    isSupported: itemsVM.isSupported,
                    isRefreshing: itemsVM.isRefreshing,
                    // Fix wave part 2 (item C): surfaces a queued/offline
                    // "create" outbox row that hasn't landed on the server
                    // yet — without it a create sheet dismisses into
                    // apparent nothing until the next successful drain.
                    pending: itemsVM.pendingCreates.map {
                        // Tried and not sent (offline) is waiting, not
                        // failed; only a refusal by the journal is.
                        ItemsListView.PendingRow(id: $0.id, kind: $0.kind, title: $0.title,
                                                 isFailed: false, error: $0.lastError,
                                                 isWaiting: $0.attempts > 0 && !$0.isRefused,
                                                 refusal: $0.isRefused ? ($0.lastError ?? "The journal refused this item.") : nil)
                    }
                ),
                scope: Binding(get: { itemsVM.scope }, set: { itemsVM.scope = $0 }),
                convoID: itemsVM.convoID,
                thumbnail: { _ in nil },
                onSelect: { Self.pushItem($0.id, onto: navigationPath) },
                onMove: { id, index in Task { await itemsVM.move(itemID: id, toIndex: index) } },
                onCreate: { showCreateItem = true },
                onOpenConversation: { id in
                    // An origin link back to THIS room would push a second
                    // entry onto the chat already showing — skip it.
                    guard id != viewModel.roomID else { return }
                    navigationPath?.wrappedValue.append(id)
                },
                onRetryPending: { id in Task { await itemsVM.retryCreate(id) } },
                onDiscardPending: { id in Task { await itemsVM.discardCreate(id) } }
            )
            // `conversationOriginLabels()` — a full id→label scan, drawn
            // only by the "All" scope, so the conversation scope skips it
            // (see the matching comment in `MacItemsPane`).
            .task(id: itemsVM.scope) {
                guard let deps, let session, itemsVM.scope == .all else { return }
                let labels = (try? await deps.journalStore(for: session).conversationOriginLabels()) ?? [:]
                guard !Task.isCancelled else { return }
                originTitles = labels
            }
            .sheet(isPresented: $showCreateItem) {
                NewItemSheet { kind, title, itemBody in
                    Task { await itemsVM.create(kind: kind, title: title, body: itemBody) }
                }
            }
            // Both pages stay mounted, so gate on the tasks page being the
            // one showing — a background refresh failure must not interrupt
            // the chat page (CodeRabbit, PR #194).
            .alert("Tracker", isPresented: Binding(
                get: { (pager.page == .tasks || tasksAlongside) && itemsVM.error != nil },
                set: { if !$0 { itemsVM.error = nil } })) {
                Button("OK") { itemsVM.error = nil }
            } message: {
                Text(itemsVM.error ?? "")
            }
        } else {
            Color.clear
        }
    }

    /// Whether the tracker page exists: the VM must exist and the journal
    /// must not have said "unsupported" (a 404 on GET /items). With one
    /// page the swipe does nothing (spec §7).
    private var showsTasksPage: Bool {
        guard let itemsVM else { return false }
        return itemsVM.isSupported != false
    }

    /// Whether the tracker is drawn beside the chat rather than a page
    /// away, for the toolbar and alerts; `ChatPager` decides the layout
    /// itself from its first frame by the same rule.
    private var tasksAlongside: Bool {
        showsTasksPage && ChatPagerModel.showsTrackerAlongside(
            inSplitShell: isInSplitShell, width: columnWidth, paneHidden: trackerPaneHidden)
    }

    /// Whether the toolbar's tracker button shows or hides the pane beside
    /// the chat, rather than paging to it.
    private var trackerButtonTogglesPane: Bool {
        isInSplitShell && ChatPagerModel.showsTrackerAlongside(
            inSplitShell: true, width: columnWidth, paneHidden: false)
    }

    var body: some View {
        ChatPager(model: pager, showsTasks: showsTasksPage,
                  onSwipeBack: {
                      if let coordinatorRootBack { coordinatorRootBack() } else { Self.popChat(from: navigationPath) }
                  },
                  leadingEdgeIsFree: coordinatorRootBack != nil,
                  tasksAlongsideAllowed: isInSplitShell && !trackerPaneHidden) {
            chatPage
        } tasks: {
            tasksPage
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { columnWidth = $0 }
        // A pane put beside the chat while its page was showing: back to
        // the chat page, which the pane now sits beside.
        .onChange(of: tasksAlongside) { _, alongside in
            if alongside, pager.page == .tasks { pager.go(to: .chat) }
        }
        // The composer rides UIKit's keyboard layout guide, not SwiftUI's
        // keyboard safe area, which goes stale when this chat comes back on
        // screen.
        .chatKeyboardAvoidance()
        // Item links (`[#65](matron://item/65)`) in any message body on
        // either page — installed ONCE here, on the pager root, so the chat
        // page and the tasks page share one host (and one alert).
        .trackerItemLinks(itemLinkRelay, resolve: { await openTrackerItem(num: $0) },
                          open: { openItem($0) })
        // VoiceOver hears the page change; the announcement names the
        // page that just arrived.
        .onChange(of: pager.page) { _, page in
            UIAccessibility.post(notification: .screenChanged,
                                 argument: page == .tasks ? "Tasks and decisions" : headerTitle)
        }
        // matron-web's cream timeline gradient sits behind the whole chat
        // column — bubbles (white / cyan) and the composer material all
        // render over the same warm ground.
        .background(MatronTimelineBackground())
        // Keep `.navigationTitle` for the back-button label on the pushed
        // destination even though the visible title now lives in the
        // principal item below — dropping it blanks the "< Back" text.
        .navigationTitle(headerTitle)
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(Self.hidesSystemBackButton(page: pager.page))
        // The tasks page's own chevron has the top-left to itself.
        .withholdsTheStackExit(Self.hidesSystemBackButton(page: pager.page))
        // Every mission this conversation has touched (spec §3, §6), for
        // the chip under the title — empty until the first missions
        // refresh, which is exactly when the chip should appear.
        .task(id: viewModel.roomID) {
            // Clear the previous room's value first (MINOR-4).
            conversationMissions = ConversationMissions()
            guard let deps, let session else { return }
            let convoID = viewModel.roomID
            let projects = deps.projectsSync(for: session)
            // Watching makes a marker in this conversation refetch its
            // links; it ends with this task (room switch or disappear).
            await projects.beginWatching(convoID: convoID)
            defer { Task { await projects.endWatching(convoID: convoID) } }
            for await missions in deps.journalStore(for: session).missionsStream(convoID: convoID) {
                // Cancellation ends a pending `next()` call but does not
                // undo a value already returned — without this guard the
                // old task's write can land after the new task's clear
                // above, leaving a stale value (CodeRabbit #209).
                guard !Task.isCancelled else { return }
                conversationMissions = missions
            }
        }
        // The Coordinator's root chat starts where the display mode says:
        // quiet in Quiet, everything otherwise. A jump that needs a folded
        // row shows everything until the display mode changes. Every other
        // chat shows everything.
        .onAppear { startQuietView() }
        .onChange(of: userSettings?.displayModeRevision ?? 0) { _, _ in startQuietView() }
        .toolbar {
            // The tasks page's own way back: to the conversation it
            // belongs to, in the corner every iOS back button lives in.
            if Self.hidesSystemBackButton(page: pager.page) {
                ToolbarItem(placement: .topBarLeading) {
                    Button { withAnimation { pager.go(to: .chat) } } label: {
                        Image(systemName: "chevron.backward")
                    }
                    .accessibilityLabel("Back to the chat")
                }
            } else if let coordinatorRootBack {
                // The Coordinator's root, reached from another tab: Back
                // as every pushed conversation has, to where the user was.
                ToolbarItem(placement: .topBarLeading) {
                    Button { coordinatorRootBack() } label: {
                        Image(systemName: "chevron.backward")
                    }
                    .accessibilityLabel("Back")
                }
            }
            // The title, plus "box · ~/workdir" and the mission chip in
            // small text under it — which machine and folder this session
            // lives on, readable without opening the info sheet,
            // and every mission this conversation touched
            // (spec §6). Box comes from the list summary (same gate as the
            // row chip); the path arrives with the first session-status
            // frame, home-abbreviated like the info sheet. The title itself
            // is inert — the chip, not the title, opens the missions sheet.
            ToolbarItem(placement: .principal) {
                if pager.page == .tasks {
                    Text("Tasks & decisions").font(.headline)
                } else {
                    titleStack
                }
            }
            // Tasks page (spec §4). Hidden once the panel VM has confirmed
            // the journal doesn't support the tracker; on the tasks page the
            // same slot returns to the chat.
            if showsTasksPage, let itemsVM, pager.page != .tasks {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        if trackerButtonTogglesPane {
                            withAnimation { trackerPaneHidden.toggle() }
                        } else {
                            withAnimation { pager.go(to: .tasks) }
                        }
                    } label: {
                        Image(systemName: "checklist")
                            .overlay(alignment: .topTrailing) {
                                NeedsYouBadge(count: itemsVM.needsYouCount)
                                    .scaleEffect(0.75)
                                    .offset(x: 10, y: -8)
                            }
                    }
                    .accessibilityLabel("Tasks and decisions")
                }
            }
            // One ⋯ menu for the rest, so the title keeps the bar's width:
            // Session info, Find in chat, voice mode. Session info opens
            // `SessionStatusSheet`, which carries the media-browser link
            // AND the list of this chat's subagents. The sheet can't push
            // onto this stack itself, so it hands the child's id back
            // through `onOpenSubagent` and the `onDismiss` below appends
            // it — exactly the media-browser handoff, one surface later.
            overflowMenu
        }
        .sheet(isPresented: $showCoordinatorRequests) {
            CoordinatorRequestsSheet(viewModel: viewModel)
        }
        .sheet(isPresented: $showSessionStatus, onDismiss: {
            // Present the media browser only after the info sheet is fully
            // gone — flipping it while the sheet is still up is a silent
            // no-op (one sheet per presenter).
            if pendingMediaOpen {
                pendingMediaOpen = false
                showMediaBrowser = true
            }
            // Same deal for a subagent tap: push once the sheet slot is
            // free. Only ever one of the two is set — each row dismisses
            // the sheet as it arms its flag.
            if let id = pendingChildOpen {
                pendingChildOpen = nil
                navigationPath?.wrappedValue.append(id)
            }
            // "Find in chat": the bar's field takes focus once the sheet
            // has let go of it.
            if pendingFindOpen {
                pendingFindOpen = false
                Self.findInChat(pager: pager) { viewModel.openChatSearch() }
            }
        }) {
            SessionStatusSheet(
                viewModel: viewModel, boxName: boxName,
                onOpenMedia: { pendingMediaOpen = true },
                strip: stripViewModel,
                onOpenSubagent: { id in pendingChildOpen = id },
                onFindInChat: viewModel.supportsChatSearch ? { pendingFindOpen = true } : nil,
                notify: notifyStore
            )
        }
        .sheet(isPresented: $showMissionsSheet, onDismiss: {
            if let id = pendingMissionOpen {
                pendingMissionOpen = nil
                openMission(id)
            }
            if let id = pendingProjectOpen {
                pendingProjectOpen = nil
                openProject?(id)
            }
        }) {
            NavigationStack {
                ConversationMissionsList(missions: conversationMissions, projectTitles: missionProjectTitles,
                                         onOpenMission: { id in
                                             pendingMissionOpen = id
                                             showMissionsSheet = false
                                         },
                                         onOpenProject: { id in
                                             pendingProjectOpen = id
                                             showMissionsSheet = false
                                         })
            }
            .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $showMediaBrowser) {
            MediaBrowserSheet(chatViewModel: viewModel)
        }
        .sheet(isPresented: $showRoomsSheet, onDismiss: {
            let followUp = afterRoomsSheet
            afterRoomsSheet = nil
            followUp?()
        }) {
            if let roomProvider {
                ConversationRoomsSheet(
                    rooms: roomsVM?.rooms ?? [], provider: roomProvider,
                    onOpenAsChat: { roomID in
                        afterRoomsSheet = { openSpawnedRoom(roomID) }
                        showRoomsSheet = false
                    },
                    leaveThen: { action in
                        afterRoomsSheet = action
                        showRoomsSheet = false
                    })
            }
        }
        .task {
            // Chain `markAsRead()` *after* the timeline observation has
            // applied its first snapshot. `start()` is now `async` and
            // returns once the first snapshot has landed (or the stream
            // ends without one), so the subsequent `markAsRead()` always
            // marks the actual head of the timeline as read instead of
            // racing the empty initial state. See `ChatViewModel.start()`
            // for the underlying signal mechanism (round-3 bugbot fix #3).
            // Record the generation BEFORE awaiting: start() bumps it
            // synchronously at entry, but it doesn't RETURN until the
            // first snapshot lands — if this view disappears mid-await, a
            // post-await assignment never runs and onDisappear's guarded
            // stop no-ops against generation 0, leaking the observation
            // (bugbot "Observation leak on fast exit"). This .task is the
            // only starter between here and the call, so current+1 is
            // exactly the generation start() will use.
            startedGeneration = viewModel.observationGeneration + 1
            // Task 11: created and started here — not lazily on first
            // drawer open — so the toolbar badge's `needsYouCount` is live
            // the moment the chat appears, matching the Mac pane's
            // lifecycle. `stop()` is paired in `onDisappear` below,
            // unconditionally (this VM has no cross-view cache to race,
            // unlike `viewModel`/`stripViewModel`).
            if let deps, let session {
                let vm = deps.makeItemsPanelViewModel(for: session, convoID: viewModel.roomID)
                vm.start()
                itemsVM = vm
            }
            stripViewModel.start()
            stripStartedGeneration = stripViewModel.observationGeneration
            // The header's "Rooms · n": this view's own object like
            // `itemsVM`, unless a test handed one in.
            if roomsVM == nil, let deps, let session {
                roomsVM = deps.makeConversationRoomsViewModel(for: session, convoID: viewModel.roomID)
            }
            roomsVM?.start()
            // Small first-paint window, then settle — splits the open
            // transaction's eager-layout cost in two exactly like
            // MacChatView (2026-08-05 trace: the 0.5-1.2s switch stall
            // was one 120-row layout transaction). Mac adopted this on
            // 2026-08-05; iOS opens pay the same cost, so same cure.
            // The timeline's pending restore owns the window (Bugbot,
            // PR #243): an entry shrink now could drop its target.
            if !timelineBridge.hasPendingRestore {
                viewModel.beginEntryWindow()
            }
            await viewModel.start()
            // Grow the entry window to steady state behind the first
            // frame (no-op if a restore already widened it). BEFORE the
            // open paginate — that's an HTTP fetch that can hang for
            // seconds on a half-dead connection, and sequencing the
            // settle after it left the room at the 40-row entry window
            // (with reveal-older gated out by `isPaginatingBackward`)
            // for the fetch's whole duration (review 2026-08-21). Same
            // order as MacChatView, where this split was proven.
            try? await Task.sleep(nanoseconds: 300_000_000)
            await viewModel.settleEntryWindow()
            // Explicit paginate-on-open BEFORE markAsRead. The store seeds
            // the timeline with whatever's mirrored locally (possibly
            // nothing, e.g. right after a snapshot_required wipe), so this
            // fetches the first page over HTTP; the near-top geometry
            // trigger handles SUBSEQUENT history reveals as they scroll.
            // Ordered ahead of `markAsRead()` because that rides the live
            // socket — a half-dead socket can hang the send for its whole
            // timeout, and history loading must not wait on it.
            await viewModel.paginateBackward()
            await viewModel.markAsRead()
        }
        .onDisappear {
            chatViewLogger.breadcrumb("chat view disappear room=\(viewModel.roomID) following=\(timelineBridge.isFollowingTail)")
            // Capture the user's scroll position so the next open of
            // this room lands where they left off. A user in follow-tail
            // mode gets no entry — the default behaviour already opens
            // at the bottom, and storing a live-tail row id would reopen
            // the room pinned to a stale position.
            // The timeline decides from its own follow state and stores
            // its (top row, in-row offset); its dismantle stores too, in
            // case it is already gone here. It then parks until `onAppear`
            // (a tab switch or push keeps it alive): the window shrink
            // below must not move a viewport nobody can see.
            timelineBridge.chatDidDisappear()
            // Shrink the cached VM's window for the next open — keeping a
            // grown window here is what made switching BACK to a deep-read
            // room re-mount 600+ rows in one transaction (2026-08-21 Mac
            // trace; same cached-VM shape here). The remembered position
            // above survives independently; re-entry restores it via
            // ensureWindowContains (capped). Generation-guarded like the
            // stop below: on a same-room remount the successor may already
            // have restored a widened window, and an unguarded reset
            // landing after it would collapse the window under a reader
            // who is up in history.
            viewModel.resetHistoryWindow(ifGeneration: startedGeneration)
            // Generation-guarded: the VM is cached per room (ChatVMCache,
            // owned by ChatListView), and on a same-room remount SwiftUI can run the
            // NEW view's `.task`/start() before the OLD view's onDisappear —
            // an unconditional stop() would kill the successor's stream.
            viewModel.stop(ifGeneration: startedGeneration)
            stripViewModel.stop(ifGeneration: stripStartedGeneration)
            // Task 11: unlike `viewModel`/`stripViewModel`, `itemsVM` is
            // never cached across remounts (`.task` above always mints a
            // fresh instance) — this view's own object, so stopping it
            // unconditionally can't race a successor's stream.
            itemsVM?.stop()
            roomsVM?.stop()
        }
        // Fullscreen attachment preview. Presented from a tap on
        // either an `AttachmentImage` or `AttachmentFile` row;
        // payload selects between the pinch-zoom image viewer and
        // the file preview (QuickLook for playable/previewable types,
        // share-only fallback otherwise). Dismissed by setting
        // `attachmentPreview = nil` (swipe-down on iOS, "Done"
        // button, or successful share).
        .sheet(item: $attachmentPreview) { preview in
            switch preview {
            case .image(_, let gallery):
                AttachmentFullscreenViewer(gallery: gallery, onDismiss: { attachmentPreview = nil })
            case .file(_, let url, let filename):
                FilePreviewSheet(url: url, filename: filename,
                                 onDone: { attachmentPreview = nil })
            case .markdown(_, let request):
                MarkdownPreviewSheet(
                    request: request, media: viewModel.mediaService,
                    onDownload: {
                        Task {
                            if let url = await viewModel.writeTempFile(mxcURL: request.mediaURL, filename: request.name) {
                                attachmentPreview = .file(url, filename: request.name)
                            }
                        }
                    },
                    onClose: { attachmentPreview = nil })
            }
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .background {
                wasBackgrounded = true
            } else if newPhase == .active, wasBackgrounded {
                wasBackgrounded = false
                viewModel.handleForeground()
            }
        }
        // Forensic breadcrumbs for the blank-chat hunt: the two branch
        // swaps that replace the message area with something else
        // (placeholder / warm-up spinner) and the view's own lifecycle.
        // The 2026-07-13 traces had silent gaps exactly where these
        // events would have been — a "blank chat" report that shows a
        // placeholder flip here and no anchor activity is a state bug,
        // not a scroll bug, and vice versa.
        .onAppear {
            chatViewLogger.breadcrumb("chat view appear room=\(viewModel.roomID) rows=\(viewModel.rows.count)")
            // The timeline re-arms its remembered position on every appear
            // (no-op on a first appear — the controller reads it at mount).
            timelineBridge.chatWillAppear()
        }
        .onChange(of: viewModel.settledEmpty) { _, isEmpty in
            chatViewLogger.breadcrumb("settledEmpty → \(isEmpty) (rows=\(viewModel.rows.count), items=\(viewModel.items.count))")
        }
        .onChange(of: viewModel.rows.isEmpty) { _, isEmpty in
            chatViewLogger.breadcrumb("rows \(isEmpty ? "EMPTY — warm-up spinner over blank area" : "populated") (items=\(viewModel.items.count))")
        }
    }

}

// MARK: - Subagent sub-chats

/// Sticky horizontal strip of a parent chat's RUNNING subagents. Each pill
/// shows the child's title + a live spinner; tapping pushes the child's
/// read-only sub-chat onto the same navigation stack (a plain
/// `NavigationLink` — the child id is a valid stack value, and
/// `ChatListView.chatDestination` routes it to `SubChatView`). Renders
/// nothing when no subagent is running, so the parent timeline reclaims the
/// space (spec §3: hidden when no running children).
struct RunningSubagentStrip: View {
    let viewModel: SubChatStripViewModel

    var body: some View {
        if !viewModel.runningChildren.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(viewModel.runningChildren) { child in
                        NavigationLink(value: child.id) {
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.mini)
                                Text(child.title)
                                    .font(.caption)
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(Capsule().fill(Color.accentColor.opacity(0.12)))
                            .overlay(Capsule().stroke(Color.accentColor.opacity(0.25), lineWidth: 0.5))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Open subagent \(child.title)")
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
            }
            .background(.bar)
        }
    }
}

/// Read-only viewer for a subagent child conversation. Reuses the full chat
/// timeline (`ChatTimelineView`) with NO composer, under a mini-header
/// carrying the child's title, model, its own context gauge, running/
/// finished state, and a switcher between the parent's active children
/// (spec §4). Nesting is supported at the data/routing layer (`children(of:)`
/// recurses and `chatDestination` routes a grandchild id here too), but the
/// viewer renders no strip of its own: the bridge flattens nested agents into
/// direct children of the top-level session, so grandchildren never occur.
struct SubChatView: View {
    @State var viewModel: ChatViewModel
    /// Shared strip VM for this child's PARENT — its `children` are this
    /// child's siblings (the switcher's source, and where this child's
    /// title / running-state come from).
    @State var stripViewModel: SubChatStripViewModel
    let childID: String
    let fallbackTitle: String
    /// `true` when this views an agent-chat room in the chat's rooms sheet
    /// rather than a subagent child: `childID` is the room and
    /// `stripViewModel` the room's own. The sheet's navigation bar carries
    /// the title, so no mini-header; reading it marks the room read; and a
    /// subtask card pushes the subagent on top of the room.
    var isRoom = false

    @Environment(\.chatNavigationPath) private var navigationPath
    @Environment(\.appDependencies) private var deps
    @Environment(\.currentSession) private var session
    @State private var attachmentPreview: ChatView.AttachmentPreview?
    @State private var startedGeneration = 0
    /// Generation guard for the SHARED per-parent strip VM — switching to a
    /// sibling replaces this view, and the successor's `.task` can restart
    /// the strip before this instance's `onDisappear` fires (see ChatView).
    @State private var stripStartedGeneration = 0
    /// The timeline's follow state + commands for the jump button.
    @State private var timelineBridge = ChatTimelineBridge()

    private var currentChild: SubChatSummary? {
        stripViewModel.children.first { $0.id == childID }
    }

    var body: some View {
        VStack(spacing: 0) {
            if !isRoom {
                SubChatMiniHeader(
                    title: currentChild?.title ?? fallbackTitle,
                    model: viewModel.sessionStatus?.model,
                    context: viewModel.sessionStatus?.context,
                    // A child not yet in the (freshly-subscribed) list is
                    // assumed running — the strip only ever links running ones.
                    isRunning: currentChild?.isRunning ?? true,
                    siblings: stripViewModel.children,
                    currentID: childID,
                    onSwitch: switchTo
                )
                Divider()
            }
            // `stripViewModel` here is the PARENT's strip, whose children
            // are this child's siblings — and the bridge flattens nested
            // agents into siblings, so a nested "🔀 Subtask:" indicator in
            // this timeline resolves to the flattened sibling and links
            // correctly too.
            ChatTimelineView(
                viewModel: viewModel,
                stripViewModel: stripViewModel,
                bridge: timelineBridge,
                actions: ChatTimelineActions(
                    // A sibling's card REPLACES the open child on the stack:
                    // a plain push would make back walk through prior
                    // siblings rather than return to the parent.
                    openSubChat: switchTo,
                    openSpawnRoom: openSpawnedRoom,
                    // No items drawer or mission page inside a sub-chat
                    // pane — an `.itemMarker` card here renders inert.
                    // Same scope decision as the Mac twin's
                    // `MacSubChatPane`.
                    openItem: nil,
                    openMission: nil,
                    previewFile: { url, filename in attachmentPreview = .file(url, filename: filename) },
                    tapImage: { url, image in
                        attachmentPreview = .image(ImageGalleries.conversation(
                            tapped: url, image: image, chatViewModel: viewModel, deps: deps, session: session))
                    },
                    previewMarkdown: { attachmentPreview = .markdown($0) }
                )
            )
            .overlay {
                if viewModel.rows.isEmpty || timelineBridge.isLoadingFirstRows { TimelineLoadingIndicator() }
            }
            // Same affordance as the parent timeline: visible whenever the
            // user has left the live tail.
            .overlay(alignment: .bottomTrailing) {
                if !timelineBridge.isFollowingTail {
                    JumpToBottomButton(sent: timelineBridge.sentPill) { timelineBridge.jumpToBottom() }
                }
            }
        }
        .background(MatronTimelineBackground())
        .navigationTitle(isRoom ? fallbackTitle : (currentChild?.title ?? fallbackTitle))
        .navigationBarTitleDisplayMode(.inline)
        .task {
            startedGeneration = viewModel.observationGeneration + 1
            stripViewModel.start()
            stripStartedGeneration = stripViewModel.observationGeneration
            // The same entry window as the chat screen (see `ChatView`'s
            // `.task`): a small first paint, then the steady window behind
            // it. A pending restore owns the window instead.
            if !timelineBridge.hasPendingRestore {
                viewModel.beginEntryWindow()
            }
            await viewModel.start()
            try? await Task.sleep(nanoseconds: 300_000_000)
            await viewModel.settleEntryWindow()
            // Seed history over HTTP (the child's rows may not be mirrored
            // locally yet), same as the full chat screen. No markAsRead:
            // children carry no unread state (they're silent).
            await viewModel.paginateBackward()
            // A room is a top-level conversation with an unread count of
            // its own: reading it here is reading it.
            if isRoom { await viewModel.markAsRead() }
        }
        .onAppear { timelineBridge.chatWillAppear() }
        .onDisappear {
            // Remember where the reader was, then park the timeline: a
            // pushed spawn room keeps this viewer alive off screen.
            timelineBridge.chatDidDisappear()
            // The view model is cached per child, and the timeline grows its
            // window as the reader goes up into history: trim it for the
            // next open, as the chat screen does (Bugbot, PR #259).
            viewModel.resetHistoryWindow(ifGeneration: startedGeneration)
            viewModel.stop(ifGeneration: startedGeneration)
            stripViewModel.stop(ifGeneration: stripStartedGeneration)
        }
        .sheet(item: $attachmentPreview) { preview in
            switch preview {
            case .image(_, let gallery):
                AttachmentFullscreenViewer(gallery: gallery, onDismiss: { attachmentPreview = nil })
            case .file(_, let url, let filename):
                FilePreviewSheet(url: url, filename: filename,
                                 onDone: { attachmentPreview = nil })
            case .markdown(_, let request):
                MarkdownPreviewSheet(
                    request: request, media: viewModel.mediaService,
                    onDownload: {
                        Task {
                            if let url = await viewModel.writeTempFile(mxcURL: request.mediaURL, filename: request.name) {
                                attachmentPreview = .file(url, filename: request.name)
                            }
                        }
                    },
                    onClose: { attachmentPreview = nil })
            }
        }
    }

    /// Switch the viewer to a sibling subagent: replace the current child
    /// on the nav stack (pop-then-push, `pathReplacingCurrentChild`) so
    /// switching between subagents — via the mini-header menu or a subtask
    /// card in this timeline — doesn't grow the back stack.
    private func switchTo(_ siblingID: String) {
        guard let navigationPath,
              let newPath = Self.pathOpening(siblingID, from: childID, isRoom: isRoom, in: navigationPath.wrappedValue)
        else { return }
        navigationPath.wrappedValue = newPath
    }

    /// The path after a subtask card (or the switcher) opens `id` from the
    /// viewer on `current`; `nil` when there is nothing to do. A subagent
    /// viewer replaces itself with the sibling. A room is not a sibling of
    /// its subagents: the subagent goes on top of it, so Back returns to
    /// the room.
    static func pathOpening(_ id: String, from current: String, isRoom: Bool, in path: [String]) -> [String]? {
        guard isRoom else {
            return SubChatStripViewModel.pathReplacingCurrentChild(in: path, current: current, with: id)
        }
        return path.last == id ? nil : path + [id]
    }

    /// "Open" on a started spawn, from a sub-chat's timeline — the spawned
    /// room is a top-level conversation, so this PUSHES rather than
    /// replacing the way sibling switching does.
    private func openSpawnedRoom(_ roomID: String) {
        Task { @MainActor in
            await pushSpawnedRoom(roomID, path: navigationPath, deps: deps, session: session)
        }
    }
}

/// What the rooms sheet shows for one conversation id: the read-only
/// timeline's view models, and whether it is an agent-chat room (its own
/// strip) or a subagent opened from a room's timeline (its parent's).
struct RoomSheetConversation {
    let viewModel: ChatViewModel
    let stripViewModel: SubChatStripViewModel
    let isRoom: Bool
    /// The room's title from its own row, for a room the chat's list does
    /// not carry; `nil` for a subagent or an unknown room.
    var storedTitle: String? = nil
}

/// Pushes a spawned room onto the chat navigation stack.
///
/// `prepareConversation` first, for the same reason the New Chat sheet does
/// it before navigating to a freshly-started conversation: the room may have
/// no journal frames yet, and `chatDestination` needs a conversation row to
/// resolve — without the placeholder the push lands on nothing.
///
/// A repeat tap on a card already at the top of the stack is a no-op rather
/// than a second push of the same room.
@MainActor
private func pushSpawnedRoom(_ roomID: String, path: Binding<[String]>?,
                             deps: AppDependencies?, session: UserSession?) async {
    if let deps, let session {
        await deps.prepareConversation(for: session, id: roomID)
    }
    guard let path, path.wrappedValue.last != roomID else { return }
    path.wrappedValue.append(roomID)
}

/// The sub-chat viewer's mini-header: title + running spinner, model +
/// state line, own context gauge, and (when the parent has more than one
/// child) a switcher menu among the siblings.
private struct SubChatMiniHeader: View {
    let title: String
    let model: String?
    let context: SessionStatus.Context?
    let isRunning: Bool
    let siblings: [SubChatSummary]
    let currentID: String
    let onSwitch: (String) -> Void

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    if isRunning { ProgressView().controlSize(.mini) }
                    Text(title).font(.subheadline.weight(.semibold)).lineLimit(1)
                }
                HStack(spacing: 8) {
                    if let model, !model.isEmpty {
                        Text(model).font(.caption2).foregroundStyle(.matronSecondary).lineLimit(1)
                    }
                    Text(isRunning ? "Running" : "Finished")
                        .font(.caption2)
                        .foregroundStyle(isRunning ? Color.accentColor : Color.matronSecondaryLabel)
                }
            }
            Spacer(minLength: 8)
            if let context {
                ContextGaugeLabel(context: context)
            }
            if siblings.count > 1 {
                Menu {
                    ForEach(siblings) { sibling in
                        Button {
                            onSwitch(sibling.id)
                        } label: {
                            Label(
                                sibling.title,
                                systemImage: sibling.id == currentID ? "checkmark"
                                    : (sibling.isRunning ? "circle.fill" : "circle")
                            )
                        }
                        .disabled(sibling.id == currentID)
                    }
                } label: {
                    Image(systemName: "rectangle.stack")
                }
                .accessibilityLabel("Switch subagent")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.bar)
    }
}

