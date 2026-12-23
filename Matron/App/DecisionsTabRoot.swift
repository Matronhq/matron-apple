import SwiftUI
import MatronDesignSystem
import MatronJournal
import MatronModels
import MatronViewModels

/// The For you list at the root of its tab. Its own view, as
/// `MacDecisionsColumn` is on the Mac, so that the items it draws, their
/// origin labels and the once-a-minute tick re-evaluate this view alone:
/// read in `AppShellView`'s tab content, each item emission and each tick
/// re-ran the whole shell, every tab included.
struct DecisionsTabRoot: View {
    let vm: ItemsPanelViewModel
    /// For the approval key set-up card above the Needs you list.
    let session: UserSession
    let loadOriginLabels: () async -> ItemOriginLabels
    let onSelect: (String) -> Void
    let onOpenConversation: (String) -> Void

    @State private var originTitles = ItemOriginLabels()
    /// Ticks every 60s (via `PeriodicNow`) so the Closed tab's
    /// "Answered · 2h ago" captions stay fresh across a long-open
    /// Decisions tab (review, 2026-09-29) — NOT a `TimelineView` inside
    /// `DecisionsListView` itself: `TimelineView(.periodic(from:by:))`
    /// doesn't freeze at a past `from:`, so that approach silently broke
    /// snapshot-test determinism (see that view's own `now` doc comment).
    /// `PeriodicNow.ticks()` yields immediately, so this is never stale by
    /// up to a whole interval the way a hand-rolled "sleep, then write"
    /// loop was (Bugbot, PR #273) — the very first write lands as soon as
    /// the `.task` below starts, not 60s later.
    @State private var now = Date()

    /// Origins whose labels the rows draw — a typed property, not an
    /// inline expression, for CI's Xcode 16.4 type-checker. A `Set`, not an
    /// array (review, 2026-09-29): `decided` is unbounded (every closed
    /// item ever), but `decidedOriginConvoIDs` is already the
    /// distinct-origins Set the VM maintains, so folding it in here costs
    /// nothing extra — and `Set`'s content-based `Equatable` (unlike an
    /// array's, which also cares about order) is what makes this a safe
    /// `.task(id:)` key: two builds of the same distinct origins never look
    /// like a change just because of iteration order.
    private var originConvoIDs: Set<String> {
        vm.awaitingOriginConvoIDs.union(vm.decidedOriginConvoIDs)
            .union(vm.spareAllowance.map(\.originConvoID))
    }

    var body: some View {
        VStack(spacing: 0) {
            if vm.forYouTab == .open { ApprovalKeySetupBanner(session: session) }
            list
        }
        // Same ground as the list under it.
        .background(MatronTimelineBackground())
    }

    private var list: some View {
        DecisionsListView(
            model: .forYou(
                awaiting: vm.awaitingYou, decided: vm.decided, decidedVisibleCount: vm.decidedVisibleCount,
                hasMoreDecided: vm.hasMoreDecided, spare: vm.spareAllowance, tab: vm.forYouTab, isSupported: vm.isSupported,
                isRefreshing: vm.isRefreshing, query: vm.forYouQuery,
                origin: { originTitles.label(for: $0) }),
            onSelect: onSelect,
            onOpenConversation: onOpenConversation,
            onRefresh: { await vm.refresh() },
            onSelectTab: { vm.forYouTab = $0 },
            onShowMoreClosed: { vm.showMoreDecided() },
            now: now,
            onSeen: { id in Task { await vm.markSeen(id) } },
            onAnswer: { id, label in Task { await vm.answer(id, label: label) } }
        )
        // Filters whichever tab is on show.
        .modifier(ForYouSearch(vm: vm))
        .task(id: originConvoIDs) {
            let labels = await loadOriginLabels()
            // See the Mac twin in `MacOriginLabelsFeed`: a cancelled task's
            // read still completes and must not overwrite its successor.
            guard !Task.isCancelled else { return }
            originTitles = labels
        }
        // Refresh failures surface through the VM's `error` — the same
        // alert the tracker uses (spec §7).
        .alert("Tracker", isPresented: Binding(get: { vm.error != nil }, set: { if !$0 { vm.error = nil } })) {
            Button("OK") { vm.error = nil }
        } message: {
            Text(vm.error ?? "")
        }
        .task {
            for await date in PeriodicNow().ticks() { now = date }
        }
    }
}

/// The For you search field. It keeps its own text, so a keystroke redraws
/// the field alone; the list is filtered once typing pauses (clearing the
/// field shows everything at once). Rebuilding the list on every key made
/// the typed characters lag on a long For you.
///
/// On iOS 26 it starts as a magnifier among the header's buttons and
/// opens into the field on a tap, as the Conversations list's search
/// button does. Other systems keep the field under the large title.
///
/// iOS 27 gets the field under the title too, as the Search tab does there.
/// Its magnifier's close button folds the field away without telling the
/// app: the search stayed open underneath with what was typed, the list
/// stayed filtered with no field on show, and the magnifier then opened an
/// empty bar with no working field in it, so the search could not be closed.
///
/// Closing the search (Cancel) empties it and puts the keyboard away.
///
/// Dragging the list puts the keyboard away, as in the Search tab: the
/// keyboard covers the tab bar, so without it the only way off the page
/// was the keyboard's own Search key.
private struct ForYouSearch: ViewModifier {
    let vm: ItemsPanelViewModel
    @State private var text: String
    /// Whether the field is open: set by the system as the user opens and
    /// closes it.
    @State private var isPresented = false

    /// How long typing must pause before the list is filtered.
    static let pause: Duration = .milliseconds(150)

    init(vm: ItemsPanelViewModel) {
        self.vm = vm
        _text = State(initialValue: vm.forYouQuery)
    }

    func body(content: Content) -> some View {
        field(content)
            .scrollDismissesKeyboard(.immediately)
            .task(id: text) {
                if !text.isEmpty {
                    // Cancelled by the next keystroke.
                    guard (try? await Task.sleep(for: Self.pause)) != nil else { return }
                }
                if vm.forYouQuery != text { vm.forYouQuery = text }
            }
            .onChange(of: isPresented) { _, open in
                guard !open else { return }
                text = ""
                KeyboardDismiss.resign()
            }
    }

    @ViewBuilder private func field(_ content: Content) -> some View {
        if #available(iOS 27, *) {
            underTitle(content)
        } else if #available(iOS 26, *) {
            content
                .searchable(text: $text, isPresented: $isPresented, placement: .toolbar,
                            prompt: DecisionsListView.searchPrompt)
                .searchToolbarBehavior(.minimize)
        } else {
            underTitle(content)
        }
    }

    private func underTitle(_ content: Content) -> some View {
        content.searchable(text: $text, isPresented: $isPresented,
                           placement: .navigationBarDrawer(displayMode: .always),
                           prompt: DecisionsListView.searchPrompt)
    }
}
