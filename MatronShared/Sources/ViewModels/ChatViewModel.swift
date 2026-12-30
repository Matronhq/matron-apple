import Foundation
import SwiftUI
import os
import MatronChat
import MatronEvents
import MatronJournal
import MatronModels
import MatronSearch
import MatronStorage

/// Rendering unit for the chat timeline. The view-model walks `items`
/// once and interleaves `.separator` rows whenever two adjacent messages
/// straddle a calendar-day boundary; views render the resulting
/// `[TimelineRow]` directly instead of duplicating the bucketing logic
/// across iOS and Mac.
///
/// `.separator` carries only the boundary `Date` — the human-readable
/// label ("Today" / "Yesterday" / "Tuesday" / "5 Mar 2026") is resolved
/// at render time by the View through `DateSeparatorLabel.format` so
/// `MatronViewModels` doesn't need a `MatronDesignSystem` dependency
/// (which would pull SwiftUI / MarkdownUI into a non-View module).
///
/// `id` is `Hashable` so SwiftUI's `ForEach` can diff the row stream
/// without manual `id:` parameters. Separator ids key on the start-of-
/// day epoch so two snapshots on the same day re-use the same SwiftUI
/// identity slot — a row remount on every snapshot would burn the
/// `.transition` animation budget for no behavioural gain.
public enum TimelineRow: Identifiable, Equatable, Sendable {
    case message(TimelineItem)
    case separator(date: Date)

    public var id: String {
        switch self {
        case .message(let item): return "msg:\(item.id)"
        case .separator(let date):
            // Bucket by calendar day so every separator for one day
            // collides on one identity whatever `Date` it carries.
            let day = Self.startOfSeparatorDay(date)
            return "sep:\(Int(day.timeIntervalSince1970))"
        }
    }

    /// The separator for the day containing `date`. It carries the start
    /// of that day, not `date` itself: a separator dated by the first
    /// item's exact timestamp changed value on every streaming commit
    /// when the streaming placeholder (whose timestamp is "now") opened
    /// the day, so the row compared unequal and every renderer
    /// reconfigured it once per commit. Same bucketing as `id` and as
    /// `DateSeparatorLabel.format` (`Calendar.current`), so the id and the
    /// label are unchanged.
    public static func daySeparator(for date: Date) -> TimelineRow {
        .separator(date: startOfSeparatorDay(date))
    }

    private static func startOfSeparatorDay(_ date: Date) -> Date {
        Calendar.current.startOfDay(for: date)
    }
}

/// Drives a single chat screen. Subscribes to a room's `TimelineService.items()`
/// stream, exposes the current snapshot as `items`, and forwards
/// pagination + mark-as-read calls to the underlying service.
///
/// `start()` returns the observation `Task` so callers (especially tests) can
/// `await task.value` to know when the stream has drained — the live impl
/// keeps the stream open across diff updates, but the in-memory fake finishes
/// after yielding all queued snapshots, which makes tests deterministic
/// without sleeps.
///
/// A `MediaService` dependency and a `resolvedImages` cache let
/// `TimelineItemView` hand a real `Image?` to `AttachmentImage` for image
/// attachments. The cache is populated lazily on first
/// `image(for:)` call; subsequent calls hit the in-memory dictionary.
///
/// Note: there is no `deinit { observationTask?.cancel() }`. Swift 6 / Xcode 26
/// strict concurrency forbids accessing `@MainActor`-isolated properties from
/// a nonisolated `deinit`. SwiftUI views must call `stop()` explicitly from
/// `View.onDisappear` (mirroring `ChatListViewModel.cancel()` from Phase 1).
@Observable
@MainActor
public final class ChatViewModel {
    /// Cap for both `resolvedImages` and `failedRequests`. A long session
    /// in a media-heavy room previously held a SwiftUI `Image` reference
    /// per attachment URL it had ever rendered, so the in-process retain
    /// set grew unbounded for the lifetime of the room push. 100 entries is enough
    /// to cover the visible window plus a generous lookahead while
    /// keeping the upper bound predictable. Static so tests can pin the
    /// exact eviction boundary.
    public static let mediaCacheLimit: Int = 100

    /// Subsystem-tagged logger for view-model diagnostics. Same
    /// "chat.matron" subsystem the rest of the package uses so output
    /// streams together in `os_log` consumers.
    private static let logger = os.Logger(subsystem: "chat.matron", category: "chat-view-model")


    public let roomID: String
    /// The raw timeline snapshot from `TimelineService`. Setter is private so
    /// every mutation flows through `applySnapshot(_:)` which keeps
    /// the memoised derived state (`rows`, `firstRenderableItemID`,
    /// `lastRenderableItemID`) in sync. Reading `items` directly is
    /// still cheap; what we needed to avoid was the derived state
    /// recomputing on every body re-eval (see the doc-comment on
    /// `rows`).
    public private(set) var items: [TimelineItem] = []
    public private(set) var error: String?

    /// Last-known session status for this conversation (context gauge +
    /// usage limits), merged across partial frames — absent parts keep
    /// their previous value. Rendered by the Mac chat header and the iOS
    /// session-status sheet. Nil until the first status frame (the journal
    /// replays the cached one on convo-open, so this populates promptly).
    public private(set) var sessionStatus: SessionStatus?

    /// True while the conversation's session state is "running" — the
    /// bridge flips it via durable `session_status` journal events at
    /// turn start and turn end. Drives the floating `StopTurnButton`,
    /// which must hold solid for the whole turn: the ephemeral
    /// `activityLabel` legitimately clears mid-turn (the bridge dedups
    /// activity frames and the overlay staleness sweep drops a quiet
    /// indicator after 30s), so it can't carry that job alone.
    public private(set) var isTurnRunning = false

    /// Calendar used for date-separator bucketing. Injectable so tests
    /// can pin a deterministic timezone without poking the host
    /// runtime. Default is `Calendar.current` so production callers
    /// don't have to thread anything through.
    public var calendar: Calendar = .current {
        didSet {
            // Bucket boundaries depend on calendar; recompute so a
            // late timezone change in tests doesn't desync the row
            // list from items.
            applyDerivedRecompute()
        }
    }

    /// Render-ready row list: `items` interleaved with `.separator`
    /// rows whenever two adjacent messages straddle a calendar-day
    /// boundary (and one separator at the head of the timeline so the
    /// first cluster also has a header).
    ///
    /// Memoised — recomputed once per `applySnapshot(_:)` rather than
    /// on every read. The previous computed-property version did an
    /// O(N) filter + O(N) bucket pass on every access; SwiftUI calls
    /// `viewModel.rows` from the ForEach binding AND from
    /// `.onChange(of: scrolledItemID)`, the latter firing on every
    /// scroll-position tick, so a 1000-item room re-bucketed ~60K
    /// items/second during scroll. Caching once per snapshot drops
    /// that to ~zero on the hot path. Stale-cache risk is bounded
    /// because the only `items` mutation site is the snapshot
    /// listener, and it routes through `applySnapshot(_:)`.
    public private(set) var rows: [TimelineRow] = []

    /// The tail slice of `rows` the views actually render. Rendering the
    /// full timeline is what made the scroll layer unstable: hundreds of
    /// wildly heterogeneous rows in a lazy stack swung the content-height
    /// estimate 5x on every container resize (2026-07-14 06:51 device
    /// trace: keyboard up → contentH 115K→497K→90K, viewport stranded
    /// 2,000pt off the tail). The window bounds the row count so the
    /// views can afford to lay every row out EAGERLY (plain `VStack`) —
    /// exact heights, no estimates, nothing to churn — the standard
    /// chat-app approach. Older rows reveal via `extendHistoryWindow()`.
    public private(set) var windowedRows: [TimelineRow] = []

    /// Current render-window size in rows. Grows via
    /// `extendHistoryWindow()` / `ensureWindowContains(_:)` while the
    /// user reads history — but only up to `maxWindowSize`; beyond
    /// that the window SLIDES through history (see
    /// `windowTailAnchorID`) so the mounted row count stays bounded.
    /// It snaps back to `defaultWindowSize` via `resetHistoryWindow()`
    /// on the jump-to-bottom tap and whenever the room's view
    /// disappears (scroll-position memory survives independently and
    /// re-mounts a capped window on return).
    public private(set) var visibleWindowSize = ChatViewModel.defaultWindowSize

    /// Steady-state render-window size, sized so the eager stack's
    /// layout cost stays negligible.
    private static let defaultWindowSize = 120

    /// How many rows each `extendHistoryWindow()` reveals.
    private static let windowGrowthStep = 120

    /// Hard ceiling on the mounted row count. Above this the window
    /// SLIDES through history (identity-anchored) instead of growing —
    /// the eager stack's per-mouse-event costs (hover hit-testing,
    /// tracking areas, layout) scale linearly with mounted rows, and
    /// the 2026-08-21 spike samples showed 600+ rows saturating the
    /// main thread during scroll.
    static let maxWindowSize = 360

    /// `TimelineRow.id` of the window's LAST (newest) row while the
    /// window is detached from the live tail, or nil while the window
    /// is the tail suffix. Identity — not an index — so the window
    /// stays put across both stream appends (indices grow at the end)
    /// and backward paginates (prepends shift every index). Never a
    /// transient row (`echo:`/`eph:` items), which retire mid-stream
    /// and would snap a deep reader back to the tail.
    public private(set) var windowTailAnchorID: String?

    /// True when the window's last row is the timeline's last row —
    /// the only state in which follow-tail may engage and the jump
    /// button may scroll directly (the tail row isn't even mounted
    /// otherwise).
    public var windowContainsTail: Bool { windowTailAnchorID == nil }

    /// `true` while a window extension's prepend is being laid out —
    /// the views anchor `.sizeChanges` to `.bottom` while this is up,
    /// same contract as `isPaginatingBackward`.
    public private(set) var isExtendingWindow = false

    /// ID of the first item the timeline view actually renders — i.e.
    /// the first non-`.stateChange` item in `items`. Used by the
    /// scroll-up `.onAppear` paginate trigger. Memoised alongside
    /// `rows` for the same reason — every body re-eval was running
    /// an O(N) `first(where:)` scan; now it's a stored property
    /// updated once per snapshot. See `applyDerivedRecompute()` for
    /// the in-sync update.
    public private(set) var firstRenderableItemID: TimelineItem.ID?

    /// Tail mirror of `firstRenderableItemID`. Same memoisation
    /// rationale — auto-follow / jump-to-bottom / scroll-memory all
    /// read this on every scroll-tick body re-eval. Stays in
    /// lockstep with `firstRenderableItemID` and the `rows` filter
    /// (all three derive from the same `.stateChange`-skip
    /// predicate); any future hidden Kind needs the same treatment
    /// in `applyDerivedRecompute()`.
    public private(set) var lastRenderableItemID: TimelineItem.ID?

    /// Whether the current tail row is the user's own message.
    public private(set) var lastRenderableItemIsOwn = false

    /// The user's latest tap on Send in this chat's composer, with the
    /// message rows there were at that moment: the timeline tells the
    /// send's own rows (its echo, then the journal row) and the replies
    /// after it from everything that was already there.
    public struct OwnSend: Sendable {
        public let generation: Int
        public let rowIDsBefore: Set<String>
    }

    public private(set) var lastOwnSend: OwnSend?

    /// The composer's Send, at the tap (`ComposerViewModel.onSend`).
    public func noteOwnSend() {
        var ids = Set<String>()
        for case .message(let item) in rows { ids.insert(item.id) }
        lastOwnSend = OwnSend(generation: (lastOwnSend?.generation ?? 0) + 1, rowIDsBefore: ids)
    }

    /// Every scroll-target id in the current snapshot: `item.id` for
    /// message rows (the views tag rows with the ITEM id, not
    /// `TimelineRow.id`'s `msg:`-prefixed form) plus the separator row
    /// ids. The views validate remembered scroll positions against this
    /// before restoring — a remembered id the room no longer contains
    /// would scroll to nothing (bugbot "Scroll anchor ID mismatch" for
    /// the namespace subtlety).
    ///
    /// Computed on demand with a per-snapshot memo rather than rebuilt
    /// eagerly: restores read it a handful of times per room open, but
    /// the eager build hashed every row id on EVERY snapshot commit —
    /// measurable at 3,000-item rooms × several commits/sec while
    /// streaming (2026-08-05 sample: `Hasher._combine` in the hot
    /// stacks).
    public var rowAnchorIDs: Set<String> {
        if let cached = rowAnchorIDsCache { return cached }
        let built = Set(rows.map { row in
            if case .message(let item) = row { return item.id }
            return row.id
        })
        rowAnchorIDsCache = built
        return built
    }

    /// Label of the bot's trailing activity indicator (typing / tool-use),
    /// or `nil` when idle. Extracted from the snapshot's `activityIndicator`
    /// item during `applyDerivedRecompute` — the views render it as a fixed
    /// footer between the timeline and the composer (see the row-filter
    /// comment there for why it must not be a scrollable row).
    public private(set) var activityLabel: String?

    /// True when the loaded timeline carries messages from ≥2 distinct
    /// NON-own senders — the agent-chat room signature ("box-a" and
    /// "box-b" both replying), as opposed to an ordinary 1:1 chat with
    /// one bot. The two platform timeline views read this to decide
    /// whether to pass `sender:` into `MessageBubble` at all — 1:1 chats
    /// must render exactly as before (no avatar noise for "the bot").
    /// Own messages never count, even toward a single-sender total,
    /// because the flag is specifically about attributing NON-own
    /// bubbles.
    ///
    /// Restricted to the durable message kinds that ever render a
    /// `MessageBubble` — `.text` / `.image` / `.file` — NOT a raw scan of
    /// `items`. The synthetic rows the mapper synthesises mid-turn
    /// (`streamingItem` / `activityItem` / `toolStreamItem`) hardcode
    /// `sender: "agent"`, `isOwn: false`; counting them made an ordinary
    /// 1:1 chat (bot "matron" + its own ephemeral "agent" row) register
    /// as multi-sender for the whole turn, sprouting avatars that vanish
    /// again once the turn settles. `.activityIndicator`, `.toolStreamLive`,
    /// `.stateChange`, tool cards etc. are structurally excluded by the
    /// kind check.
    ///
    /// Memoised in `applyDerivedRecompute()` (not a computed property) —
    /// the platform timelines read it once per row (the Mac from
    /// `MacTimelineRowView`'s `body`), and an O(N) scan
    /// there is exactly the pattern that caused the 2026-08-05 scroll
    /// regression documented above `rows`. Early-exits on the second
    /// distinct sender within the single existing per-snapshot pass —
    /// cheap even for a long room since most rooms settle this in the
    /// first couple of messages.
    public private(set) var hasMultipleSenders = false

    /// Single mutation entry point for `items`. Updates the raw
    /// snapshot and the three derived caches atomically so a body
    /// re-eval that reads any combination of `items` / `rows` /
    /// `firstRenderableItemID` / `lastRenderableItemID` always sees
    /// a consistent view.
    private func applySnapshot(_ snapshot: [TimelineItem]) {
        StallCauseRecorder.shared.note("Chat.items")
        self.items = snapshot
        applyDerivedRecompute()
        pruneAskViewModels()
    }

    /// Minimum spacing between snapshot commits while a stream is live.
    /// During an agent turn the journal delivers full-timeline snapshots
    /// several times a second; each commit reassigns the `@Observable`
    /// arrays and re-renders the whole visible window, which kept the
    /// main thread ~40% busy on a 2026-08-05 sample and made chat
    /// switches queue behind render passes. Commits outside a turn are
    /// unaffected — the first snapshot after 250ms of quiet applies
    /// immediately. `var` so tests can widen it to make coalescing
    /// deterministic.
    var snapshotCoalesceInterval: Duration = .milliseconds(250)
    /// Latest stream snapshot received inside the coalesce window,
    /// waiting for `coalesceTask` (or a flush) to commit it. Newer
    /// arrivals overwrite it — only the freshest snapshot matters.
    private var pendingSnapshot: [TimelineItem]?
    private var coalesceTask: Task<Void, Never>?
    private var lastCommitInstant: ContinuousClock.Instant?
    /// Count of snapshots actually applied (not skipped as no-ops, not
    /// superseded in the coalescer). Diagnostic; tests use it to pin the
    /// skip/coalesce behaviour.
    private(set) var appliedSnapshotCount = 0

    /// Entry point for every snapshot the live stream yields. Commits
    /// immediately when the commit is load-bearing for a caller's
    /// contract — the first snapshot (`start()` returns after it), a
    /// paginate in flight (`isPaginatingBackward` holds the views'
    /// bottom anchor until the prepend lands), or a window extension —
    /// and otherwise coalesces bursts so streaming turns commit at most
    /// once per `snapshotCoalesceInterval`.
    private func receiveSnapshot(_ snapshot: [TimelineItem]) {
        // A parked search jump forces an immediate commit AND fires here —
        // not in `commitSnapshot`, which `stop()`'s teardown flush also
        // reaches: firing there launched the jump against the very dead
        // stream the parking exists to avoid. This method only runs from
        // the live stream's loop, so a delivery here means the focus
        // loop's growth sampling is meaningful again (warm restarts
        // included — the first snapshot ever is not the only re-arm).
        let parkedSeq = pendingChatSearchFocusSeq
        if !hasReceivedFirstSnapshot || isPaginatingBackward || isExtendingWindow || parkedSeq != nil {
            commitSnapshot(snapshot)
        } else {
            let now = ContinuousClock.now
            if let last = lastCommitInstant, now - last < snapshotCoalesceInterval {
                pendingSnapshot = snapshot
                scheduleCoalescedCommit(after: snapshotCoalesceInterval - (now - last))
                return
            }
            commitSnapshot(snapshot)
        }
        if let seq = parkedSeq {
            pendingChatSearchFocusSeq = nil
            // The quiet view may have been turned on after the jump was
            // parked (the Coordinator starting quiet): check the fold again.
            if let owner = focusOwner { revealIfFolded(seq: seq, owner: owner, landing: true) }
            Task { @MainActor [weak self] in await self?.focus(seq: seq) }
        }
    }

    /// The single commit path for stream snapshots. Identical snapshots
    /// are skipped without touching the `@Observable` arrays — the
    /// journal re-yields the full timeline on events that change nothing
    /// visible (the log showed long runs of unchanged item counts),
    /// and every no-op reassignment forced SwiftUI to re-walk the whole
    /// rendered window. The Equatable compare is O(N) worst case but
    /// costs far less than the render it prevents.
    private func commitSnapshot(_ snapshot: [TimelineItem]) {
        pendingSnapshot = nil
        coalesceTask?.cancel()
        coalesceTask = nil
        lastCommitInstant = .now
        let before = items.count
        if !hasReceivedFirstSnapshot || snapshot != items {
            appliedSnapshotCount += 1
            applySnapshot(snapshot)
            Self.logger.diag("snapshot: items \(before)→\(snapshot.count) firstRenderable=\(self.firstRenderableItemID ?? "nil")")
        } else {
            Self.logger.diag("snapshot: unchanged (items=\(before)) — commit skipped")
        }
        // Clear any prior error once a fresh snapshot lands. Guarded:
        // `@Observable` notifies on every write, same value or not, and
        // a view reading `error` would re-evaluate on every commit.
        if self.error != nil { self.error = nil }
        // Flip on the first processed snapshot so the empty-state
        // placeholder gates correctly even when the snapshot itself
        // is empty. (A parked search jump fires from `receiveSnapshot`,
        // not here — this path is also reached by `stop()`'s flush.)
        self.hasReceivedFirstSnapshot = true
        // Debounce the empty-state so a transient timeline clear
        // doesn't flash the "no messages yet"
        // placeholder.
        self.updateSettledEmpty(isEmpty: snapshot.isEmpty)
        // Content → empty is the signature of the local mirror being
        // wiped underneath an open view (snapshot_required: the server
        // declined to replay a too-large gap and the engine wiped the
        // store). Nothing else refetches an already-open chat —
        // paginate only fires on open and on scroll-up — so without
        // this the visible messages vanish and the view stays blank
        // forever.
        if before > 0 && snapshot.isEmpty {
            self.scheduleHistoryRefill()
        }
    }

    private func scheduleCoalescedCommit(after delay: Duration) {
        guard coalesceTask == nil else { return }
        coalesceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled else { return }
            self.coalesceTask = nil
            if let pending = self.pendingSnapshot {
                self.commitSnapshot(pending)
            }
        }
    }

    /// Commits whatever the coalescer is still holding, immediately.
    /// Called on stream end / stream error (so the last delivered state
    /// is never lost) and on `stop()` (so a cached VM's items are
    /// current when the room is next opened).
    func flushPendingSnapshot() {
        coalesceTask?.cancel()
        coalesceTask = nil
        if let pending = pendingSnapshot {
            commitSnapshot(pending)
        }
    }

    /// Rebuilds `rows` + `firstRenderableItemID` + `lastRenderableItemID`
    /// from the current `items`. Pulled out so a calendar change can
    /// also re-bucket without going through `applySnapshot`. Single
    /// pass — filter + bucket + first/last extraction in one walk so
    /// we don't traverse `items` four times.
    /// The quiet view (where the Coordinator starts in the Quiet display
    /// mode): the user's messages, the agent's real answers and the cards
    /// that need them, with every run of other rows folded into one row
    /// (`QuietTimeline`). The view sets it from
    /// `UserSettingsStore.coordinatorStartsQuiet`; a change rebuilds the rows.
    public var quietView: Bool = false {
        didSet {
            guard quietView != oldValue else { return }
            watchQuietRooms()
            applyDerivedRecompute()
        }
    }

    /// The room list as the quiet view reads it, to tell this chat's helper
    /// rooms apart (`QuietTimeline.Rooms`). Read only while the quiet view
    /// is on; without one, only the rooms this chat's session starts opened
    /// count as helper rooms.
    @ObservationIgnored public var quietRoomsSource: (@Sendable () -> AsyncStream<QuietTimeline.Rooms>)?
    @ObservationIgnored private var quietRoomsTask: Task<Void, Never>?
    public private(set) var quietRooms: QuietTimeline.Rooms? {
        didSet {
            guard quietRooms != oldValue, quietView else { return }
            applyDerivedRecompute()
        }
    }

    /// Follows the room list while the quiet view is on, and not otherwise.
    private func watchQuietRooms() {
        guard quietView, let source = quietRoomsSource else {
            quietRoomsTask?.cancel()
            quietRoomsTask = nil
            return
        }
        guard quietRoomsTask == nil else { return }
        quietRoomsTask = Task { [weak self] in
            for await rooms in source() {
                guard !Task.isCancelled, let self else { return }
                self.quietRooms = rooms
            }
        }
    }

    /// Rows the quiet view hid in the last pass: a jump to one of them
    /// switches to Everything first (`focusOrPark`).
    @ObservationIgnored private var quietHiddenIDs: Set<String> = []

    /// Leaves the quiet view for a jump that needs a folded or unloaded
    /// row, and remembers it (`leftQuietForJump`), so the chat coming back
    /// (from the milestone it opened, say) does not fold that row again.
    /// Nothing is saved: a new display mode, or a new launch, starts from
    /// the mode again.
    private func showEverything(marking: Bool = true) {
        quietView = false
        // Unmarked (a parked jump), the background events stay shown until
        // the Coordinator next starts its quiet view; folding them under
        // someone reading search results would be the bigger surprise.
        if marking { markQuietJump() }
    }

    /// Whether a jump left the quiet view, or landed while it was off and
    /// must not be folded by it coming on: `startQuietView` then keeps
    /// everything shown until the display mode changes.
    public private(set) var leftQuietForJump = false
    /// The display mode revision (`UserSettingsStore.displayModeRevision`)
    /// the jump happened under, and the one the view last started from.
    private var quietJumpRevision: Int?
    private var quietStartRevision = 0

    /// Before the Coordinator has started its quiet view the revision isn't
    /// known: the jump then belongs to whichever mode it next starts in.
    private func markQuietJump() {
        leftQuietForJump = true
        quietJumpRevision = hasStartedQuietView ? quietStartRevision : nil
    }
    private var hasStartedQuietView = false

    /// Where the Coordinator chat starts: the quiet view when the display
    /// mode says so (`startsQuiet`), unless a jump showed everything under
    /// this same mode (`revision`); a new mode, here or from another
    /// device, starts from the mode again.
    public func startQuietView(_ startsQuiet: Bool, revision: Int) {
        quietStartRevision = revision
        hasStartedQuietView = true
        if leftQuietForJump, quietJumpRevision == nil || quietJumpRevision == revision {
            quietJumpRevision = revision
            quietView = false
            return
        }
        leftQuietForJump = false
        quietJumpRevision = nil
        quietView = startsQuiet
        // `stop()` ends the watch; the chat coming back starts it again.
        watchQuietRooms()
    }

    private func applyDerivedRecompute() {
        // Single pass over items so a 1000-item room doesn't walk
        // four arrays. Filter hidden items inline and capture the
        // first / last visible IDs as we go.
        var nextRows: [TimelineRow] = []
        nextRows.reserveCapacity(items.count + 4)
        var first: TimelineItem.ID?
        var last: TimelineItem.ID?
        var lastIsOwn = false
        var nextActivityLabel: String?
        var nextSpawnOutcomes: [String: SpawnOutcome] = [:]
        // Scratch for the queued-release memo: hidden "qr:" answer rows'
        // values, and each card's own release key. Joined after the loop —
        // a release can precede or follow its card in `items`.
        var qrReleaseValues: [String: [String]] = [:]
        var cardReleaseKey: [String: String] = [:]
        var nonOwnSenders = Set<String>()
        var nextHasMultipleSenders = false
        currentDayInterval = nil
        // Consent-card resolutions and the one-card-per-item fold need the
        // whole snapshot (a decision follows its card), so they are read in
        // a walk of their own before the rows are built.
        let fold = TimelineConsentFold.read(items)
        // A voice note's words show in its own bubble; the bridge's copy of
        // them is not drawn on its own.
        let voiceFold = VoiceNoteFold.read(items, journalWords: journalVoiceWords(items))
        voiceNoteForCopy = voiceFold.noteForCopy
        var voiceLookupsWanted: [URL] = []
        // Planned without the tracker rows the consent fold drops (or the
        // voice-note copies), so a row that is not on screen does not split
        // a run of background rows.
        let quiet = quietView
            ? QuietTimeline.plan(fold.hiddenItemRows.isEmpty && voiceFold.hiddenCopyRows.isEmpty
                ? items
                : items.filter { !fold.hiddenItemRows.contains($0.id) && !voiceFold.hiddenCopyRows.contains($0.id) },
                                 rooms: quietRooms)
            : nil
        quietHiddenIDs = quiet?.hidden ?? []
        for var item in items {
            if voiceFold.hiddenCopyRows.contains(item.id) { continue }
            if let note = item.voiceNote, case .file(let url, _, _, _, let expired, _) = item.kind {
                let shown = voiceNoteTranscript(
                    note, copied: voiceFold.words[item.id], url: expired ? nil : url, sentAt: item.timestamp,
                    wanted: &voiceLookupsWanted)
                if shown != note { item = item.withVoiceNote(shown) }
            }
            // An item shows once, at its latest card, in its latest state —
            // never a stale "Needs you" card above the "Done" one.
            if case .itemMarker(let eventID, _) = item.kind {
                if fold.hiddenItemRows.contains(item.id) { continue }
                if let restated = fold.restatedItemMarkers[item.id] {
                    item = TimelineItem(
                        id: item.id, sender: item.sender, timestamp: item.timestamp,
                        kind: .itemMarker(eventID: eventID, restated), isOwn: item.isOwn,
                        sendState: item.sendState, inReplyToEventID: item.inReplyToEventID)
                }
            }
            // A people card points at its tracker mirror once the fold has
            // found it, and says when the ask is settled.
            if case .personConsentCard(let eventID, _) = item.kind,
               let restated = fold.restatedPeopleCards[item.id] {
                item = TimelineItem(
                    id: item.id, sender: item.sender, timestamp: item.timestamp,
                    kind: .personConsentCard(eventID: eventID, restated), isOwn: item.isOwn,
                    sendState: item.sendState, inReplyToEventID: item.inReplyToEventID)
            }
            // Spawn resolutions are collected in this same pass — they are
            // ordinary visible rows, so this is a capture, never a `continue`.
            // Later rows win: a request resolves exactly once, but a replayed
            // duplicate must not resurrect an earlier state.
            if case .spawnOutcomeRow(_, let outcome) = item.kind {
                nextSpawnOutcomes[outcome.requestID] = outcome
            }
            // Queue cards remember their bridge prompt id; captured here so
            // the release memo can key by the card's event id.
            if case .askUser(let id, let evt) = item.kind,
               let releasePromptID = evt.queuedReleasePromptID {
                cardReleaseKey[id] = "qr:\(releasePromptID)"
            }
            // The trailing activity indicator renders as a fixed footer
            // (below the scrollable timeline, above the composer), NOT a
            // row: as a row it became the scroll anchor during every bot
            // turn and vanished on completion — the most routine
            // dead-anchor source in the 2026-07-13 device traces. Kept
            // out of rows / first / last / day bucketing so it can never
            // be an anchor target or a stored scroll position.
            if case .activityIndicator(let label) = item.kind {
                nextActivityLabel = label
                continue
            }
            // `.stateChange` is the only hidden Kind today; both the
            // view-side `shouldRender` and the date-bucket logic
            // skip it. The "1 Jan 1970" separator bug came from
            // virtual stateChange items (timestamp = epoch zero)
            // participating in day bucketing — the filter here is
            // what kept that fix in place.
            if case .stateChange = item.kind { continue }
            // `.askUserAnswer` is answered-prompt bookkeeping (button
            // responses are hidden, matching Matron X) — keep it out
            // of the rows AND out of day bucketing, same reasoning as
            // the virtual stateChange filter above. Bridge release rows
            // ("qr:" keys) are captured for the memo first: earliest wins
            // (`items` is seq-ascending), so a committed `send` followed
            // by boot reconcile's terminal `expired` keeps reporting the
            // send that actually happened.
            if case .askUserAnswer(let promptID, let values) = item.kind {
                if promptID.hasPrefix("qr:"), qrReleaseValues[promptID] == nil {
                    qrReleaseValues[promptID] = values
                }
                continue
            }
            // The quiet view: a hidden row is replaced by its run's fold row
            // (at the run's first row) or dropped. Everything above has
            // already read it.
            if let quiet, quiet.hidden.contains(item.id) {
                guard let foldRow = quiet.folds[item.id] else { continue }
                item = foldRow
            }
            // `hasMultipleSenders` only counts the durable message kinds
            // that ever render an avatar (`.text` / `.image` / `.file`) —
            // NOT `.toolStreamLive`, `.stateChange`, tool cards, etc.
            // (already excluded above or below by kind). That alone still
            // isn't enough: the mid-turn streaming placeholder row
            // (`JournalTimelineMapper.streamingItem`) is ALSO a `.text`
            // kind — it borrows the real message kind so it renders as a
            // normal bubble while the reply streams in — but it hardcodes
            // `sender: "agent"`, which is not the bot's real
            // (displayName-resolved) sender. Left uncounted, a plain 1:1
            // chat (bot "matron" + its own streaming echo "agent") would
            // spuriously register as multi-sender for the whole turn.
            // `TimelineItem.isEphemeralStreamingPlaceholder` is the single
            // source of truth for this exclusion — `avatarSender(for:
            // hasMultipleSenders:)` on both platform views needs the same
            // check on the render side (Bugbot, PR #141) and must not
            // drift from this one.
            if !item.isOwn, !item.isEphemeralStreamingPlaceholder {
                switch item.kind {
                case .text, .image, .file:
                    nonOwnSenders.insert(item.sender)
                    if nonOwnSenders.count >= 2 { nextHasMultipleSenders = true }
                default:
                    break
                }
            }
            if first == nil { first = item.id }
            last = item.id
            lastIsOwn = item.isOwn
            // Day bucketing via a cached day interval, not
            // `startOfDay(for:)` per item — this recompute runs on every
            // committed snapshot, and in a 3,000-item room the per-item
            // calendar call dominated the pass (2026-08-05 sample:
            // multiple commits/sec while streaming). Consecutive items
            // almost always share a day, so the common case is two Date
            // compares. Deliberately half-open (`< end`): DateInterval's
            // own `contains` includes the end instant, which would
            // misfile an exactly-midnight timestamp into the previous day.
            let ts = item.timestamp
            let sameDay = currentDayInterval.map { ts >= $0.start && ts < $0.end } ?? false
            // Rows run in delivery order, so one dated before the current
            // day is a pending send typed earlier, shown where it will land.
            // It takes no divider: the timeline never steps back a day.
            let earlierDay = currentDayInterval.map { ts < $0.start } ?? false
            if !sameDay, !earlierDay {
                currentDayInterval = calendar.dateInterval(of: .day, for: ts)
                nextRows.append(.daySeparator(for: ts))
            }
            nextRows.append(.message(item))
        }
        // Assign only on a real change: every committed snapshot runs this
        // pass, and an unconditional write would invalidate every spawn card
        // on screen through `@Observable` several times a second during a
        // streaming turn.
        if nextSpawnOutcomes != spawnOutcomes { self.spawnOutcomes = nextSpawnOutcomes }
        if fold.chatResolutions != agentChatResolutions { self.agentChatResolutions = fold.chatResolutions }
        if fold.coordinatorDecisions != coordinatorDecisions { self.coordinatorDecisions = fold.coordinatorDecisions }
        var nextReleaseResolved: [String: [String]] = [:]
        for (cardID, key) in cardReleaseKey {
            if let values = qrReleaseValues[key] { nextReleaseResolved[cardID] = values }
        }
        if nextReleaseResolved != releaseResolvedAnswers {
            self.releaseResolvedAnswers = nextReleaseResolved
        }
        self.rows = nextRows
        self.firstRenderableItemID = first
        self.lastRenderableItemID = last
        self.lastRenderableItemIsOwn = lastIsOwn
        self.activityLabel = nextActivityLabel
        self.hasMultipleSenders = nextHasMultipleSenders
        self.rowAnchorIDsCache = nil
        recomputeWindow()
        for url in voiceLookupsWanted { lookUpVoiceTranscript(url) }
    }

    // MARK: Voice-note words

    /// What the app learnt from the journal about a voice note's words,
    /// keyed by the note's media URL. Asked for while the bridge's
    /// copy of the words is not in the timeline yet (`VoiceNoteFold`).
    enum VoiceLookup: Equatable {
        case asking
        case transcribing
        case words(String)
        case none
        /// Still transcribing after every round. Says nothing, like
        /// `none`, but a fresh note whose copy lands later is asked once
        /// more: by then the journal has its words (`VoiceNoteFold`).
        case timedOut
    }

    @ObservationIgnored private var voiceLookups: [URL: VoiceLookup] = [:]
    /// The voice-note row each hidden bridge copy shows in, by the copy's
    /// row id: a search hit or jump to the copy lands on its note.
    @ObservationIgnored private var voiceNoteForCopy: [String: String] = [:]
    /// The running lookups, so leaving the chat stops them.
    @ObservationIgnored private var voiceLookupTasks: [URL: Task<Void, Never>] = [:]
    /// How many times each note's lookup got no answer. After
    /// `maxUnansweredVoiceLookups` the note is given up on, until the chat
    /// is next opened: a journal that stays out of reach is not asked
    /// every 30 seconds for ever.
    @ObservationIgnored private var voiceLookupsUnanswered: [URL: Int] = [:]
    static let maxUnansweredVoiceLookups = 3
    /// Set when `stop()` cut lookups short, so the next `start()` asks again.
    @ObservationIgnored private var voiceLookupsCut = false
    /// Notes being asked about now. A handful at a time: opening an old
    /// conversation full of voice notes must not fire a request for each.
    @ObservationIgnored private var voiceLookupsInFlight = 0
    static let maxVoiceLookupsInFlight = 3
    /// How long after sending a note it reads "Transcribing…" while the
    /// app is still asking the journal. An older note waits for the answer
    /// silently: its words are almost always there already.
    static let freshVoiceNoteWindow: TimeInterval = 10 * 60
    /// How many times a note the journal is still transcribing is asked
    /// about again, each a long poll of `voiceLookupWait` seconds.
    static let maxVoiceLookupRounds = 6
    static let voiceLookupWait = 20
    /// How long a lookup that got no answer waits before it may be asked
    /// again.
    static let voiceLookupRetryDelay: UInt64 = 30_000_000_000

    /// The clock `voiceNoteTranscript` judges a note's age by; tests pin it.
    @ObservationIgnored var now: () -> Date = Date.init

    /// The words a voice note's bubble shows: the bridge's copy when it is
    /// in the timeline, else the words the note carries (an expired note
    /// keeps the journal's), else what the journal said. A note that has
    /// none of these is added to `wanted`, to ask the journal.
    private func voiceNoteTranscript(_ note: VoiceNoteTranscript, copied: String?, url: URL?, sentAt: Date,
                                     wanted: inout [URL]) -> VoiceNoteTranscript {
        let fresh = now().timeIntervalSince(sentAt) < Self.freshVoiceNoteWindow
        if let copied {
            // A fresh note is asked about even with a copy: the journal's
            // words confirm which copy is whose when two notes were sent
            // close together (`VoiceNoteFold`).
            if fresh, let url, voiceLookups[url] == nil || voiceLookups[url] == .timedOut { wanted.append(url) }
            return .words(copied)
        }
        if case .words = note { return note }
        guard let url else { return .none }
        switch voiceLookups[url] {
        case .words(let words): return .words(words)
        case .transcribing: return .transcribing
        case .none?, .timedOut: return .none
        case .asking: break
        case nil: wanted.append(url)
        }
        return fresh ? .transcribing : .none
    }

    /// The journal's words for each voice note the app has asked about,
    /// by row id.
    private func journalVoiceWords(_ items: [TimelineItem]) -> [String: String] {
        guard !voiceLookups.isEmpty else { return [:] }
        var words: [String: String] = [:]
        for item in items where item.voiceNote != nil {
            if case .file(let url?, _, _, _, _, _) = item.kind, case .words(let w)? = voiceLookups[url] {
                words[item.id] = w
            }
        }
        return words
    }

    /// Asks the journal for a voice note's words, waiting while it is
    /// still transcribing, and redraws the rows when the answer changes
    /// what the bubble says.
    private func lookUpVoiceTranscript(_ url: URL) {
        let before = voiceLookups[url]
        guard before == nil || before == .timedOut,
              voiceLookupsInFlight < Self.maxVoiceLookupsInFlight else { return }
        voiceLookups[url] = .asking
        voiceLookupsInFlight += 1
        let media = media
        voiceLookupTasks[url] = Task { [weak self] in
            var answer: VoiceLookup? = VoiceLookup.none
            var wait = 0
            for _ in 0..<Self.maxVoiceLookupRounds {
                let reply = await media.voiceTranscript(mxcURL: url, waitSeconds: wait)
                // `stop()` has already reset this lookup.
                guard !Task.isCancelled, let self else { return }
                switch reply {
                case .words(let words):
                    answer = .words(words)
                case .none:
                    answer = VoiceLookup.none
                case .unanswered:
                    // Not an answer: forget the lookup after a pause, so it
                    // is asked again rather than never.
                    answer = nil
                case .transcribing:
                    answer = .transcribing
                    if self.voiceLookups[url] != .transcribing {
                        self.voiceLookups[url] = .transcribing
                        self.applyDerivedRecompute()
                    }
                    wait = Self.voiceLookupWait
                    continue
                }
                break
            }
            guard !Task.isCancelled, let self else { return }
            self.voiceLookupsInFlight -= 1
            if let answer {
                // Still transcribing after every round: say nothing rather
                // than "Transcribing…" for ever. The bridge's copy still
                // lands. A second time out is final.
                self.voiceLookups[url] = answer == .transcribing
                    ? (before == .timedOut ? VoiceLookup.none : .timedOut) : answer
                self.voiceLookupTasks[url] = nil
                // Redraws the bubble, and asks about any note that waited
                // for a free slot.
                self.applyDerivedRecompute()
                return
            }
            let misses = self.voiceLookupsUnanswered[url, default: 0] + 1
            self.voiceLookupsUnanswered[url] = misses
            guard misses < Self.maxUnansweredVoiceLookups else {
                self.voiceLookups[url] = VoiceLookup.none
                self.voiceLookupTasks[url] = nil
                self.applyDerivedRecompute()
                return
            }
            // A free slot goes to any note that waited for one.
            self.applyDerivedRecompute()
            try? await Task.sleep(nanoseconds: Self.voiceLookupRetryDelay)
            guard !Task.isCancelled else { return }
            self.voiceLookups[url] = nil
            self.voiceLookupTasks[url] = nil
            self.applyDerivedRecompute()
        }
    }

    /// Stops every running lookup and forgets the ones it cut short, so
    /// the next `start()` asks about them again.
    private func cancelVoiceLookups() {
        // Notes given up on as unanswered are asked again on the next open.
        for (url, misses) in voiceLookupsUnanswered where misses >= Self.maxUnansweredVoiceLookups {
            voiceLookups[url] = nil
            voiceLookupsCut = true
        }
        voiceLookupsUnanswered = [:]
        guard !voiceLookupTasks.isEmpty else { return }
        for (url, task) in voiceLookupTasks {
            task.cancel()
            if voiceLookups[url] == .asking || voiceLookups[url] == .transcribing {
                voiceLookups[url] = nil
            }
        }
        voiceLookupTasks = [:]
        voiceLookupsInFlight = 0
        voiceLookupsCut = true
    }

    /// Backing memo for `rowAnchorIDs`. `@ObservationIgnored` — the set
    /// is consulted imperatively at scroll-restore moments, never from a
    /// `body`, so observation tracking would only add overhead.
    @ObservationIgnored private var rowAnchorIDsCache: Set<String>?

    /// Scratch state for `applyDerivedRecompute`'s day bucketing —
    /// reset at the top of every pass; a property only so the loop
    /// body reads clearly.
    @ObservationIgnored private var currentDayInterval: DateInterval?

    /// Rebuilds `windowedRows` from `rows` and the current window size.
    /// If the window cut lands mid-day, a leading date separator for the
    /// first visible message is re-synthesized so the window never opens
    /// on a context-free bubble (separator ids are deterministic
    /// per-day, so this is stable across recomputes).
    private func recomputeWindow() {
        var window: [TimelineRow]
        var anchorIdx: Int?
        if let anchorID = windowTailAnchorID {
            anchorIdx = rows.lastIndex(where: { $0.id == anchorID })
            if anchorIdx == nil {
                // Anchor row vanished (redaction, `snapshot_required`
                // mirror wipe, id rewrite). Re-anchor on the nearest
                // surviving row of the OLD window instead of silently
                // teleporting a deep reader to the tail — the tail
                // fallback below re-arms follow-tail on the next settle,
                // so it must be the last resort, and logged.
                if let rescue = rescueAnchor() {
                    windowTailAnchorID = rescue.id
                    anchorIdx = rescue.index
                    Self.logger.diag("window anchor vanished → rescued \(rescue.id)")
                } else {
                    Self.logger.diag("window anchor vanished → tail fallback (\(self.rows.count) rows)")
                }
            }
        }
        if let anchorIdx {
            let upper = anchorIdx + 1
            let lower = max(0, upper - visibleWindowSize)
            window = Array(rows[lower..<upper])
        } else {
            // Tail mode. Guarded write: recompute runs on every committed
            // snapshot (several per second mid-turn), and `@Observable`
            // treats an unconditional same-value assignment as a change —
            // same convention as `spawnOutcomes` above.
            if windowTailAnchorID != nil { windowTailAnchorID = nil }
            window = Array(rows.suffix(visibleWindowSize))
        }
        if case .message(let firstItem)? = window.first {
            window.insert(.daySeparator(for: firstItem.timestamp), at: 0)
        }
        self.windowedRows = window
    }

    /// Replacement anchor when the anchored row itself has left `rows`:
    /// the newest still-present, still-anchorable row of the previous
    /// window — i.e. the closest surviving neighbour of the old anchor.
    /// Only called on the (rare) anchor-miss path, so the O(rows) index
    /// build doesn't run per snapshot.
    private func rescueAnchor() -> (id: String, index: Int)? {
        guard !windowedRows.isEmpty, !rows.isEmpty else { return nil }
        // ROW-id space throughout — `windowTailAnchorID` stores row ids
        // (`msg:`-prefixed), matching `anchorID(atOrBelow:)`'s return;
        // the transient checks are on the ITEM id, also matching it.
        var indexByID = [String: Int](minimumCapacity: rows.count)
        for (i, row) in rows.enumerated() { indexByID[row.id] = i }
        for row in windowedRows.reversed() {
            guard case .message(let item) = row,
                  !item.id.hasPrefix("echo:"), !item.id.hasPrefix("eph:"),
                  let i = indexByID[row.id] else { continue }
            return (row.id, i)
        }
        return nil
    }

    /// Nearest non-transient message row at or below `index`, as an
    /// anchor candidate. Separators relocate when the window head moves
    /// and echo/ephemeral rows retire mid-stream — neither can anchor a
    /// window.
    private func anchorID(atOrBelow index: Int, notBelow floor: Int = 0) -> String? {
        var i = index
        while i >= floor {
            if case .message(let item) = rows[i],
               !item.id.hasPrefix("echo:"), !item.id.hasPrefix("eph:") {
                return rows[i].id
            }
            i -= 1
        }
        return nil
    }

    /// Grows the window upward if below the cap, else slides it up one
    /// step (revealing `windowGrowthStep` older rows, dropping the same
    /// count off the bottom). Returns false when there is nothing more
    /// local to reveal — the caller paginates and retries.
    private func extendWindowUpLocally() -> Bool {
        let upper: Int
        if let anchorID = windowTailAnchorID,
           let anchorIdx = rows.lastIndex(where: { $0.id == anchorID }) {
            upper = anchorIdx + 1
        } else {
            upper = rows.count
        }
        let lower = max(0, upper - visibleWindowSize)
        guard lower > 0 else { return false }
        if visibleWindowSize < Self.maxWindowSize {
            visibleWindowSize = min(Self.maxWindowSize,
                                    min(upper, visibleWindowSize + Self.windowGrowthStep))
            Self.logger.diag("window extend → \(self.visibleWindowSize) rows (of \(self.rows.count) local)")
        } else {
            let newUpper = max(visibleWindowSize, upper - Self.windowGrowthStep)
            guard let anchor = anchorID(atOrBelow: newUpper - 1) else {
                // Nothing anchorable at or below the slide target —
                // 120+ consecutive transient rows. Report handled: a
                // `false` here sends the caller to the network even
                // though the window already holds hundreds of local
                // rows, and an anchor found among freshly paginated
                // rows would teleport the window far above the reader.
                Self.logger.diag("window slide ↑ found no anchor — holding")
                return true
            }
            windowTailAnchorID = anchor
            Self.logger.diag("window slide ↑ → tail anchor \(anchor) (of \(self.rows.count) local)")
        }
        recomputeWindow()
        return true
    }

    /// Paginate-on-open, skipped when the local timeline already fills the
    /// render window. An unconditional paginate loaded one more page on
    /// EVERY open, so a conversation the user keeps coming back to grew by a
    /// page per visit (354 → 495 → 626 items over three opens) and every
    /// per-item pass on the main actor grew with it — the switch stall on
    /// such a room climbed from 0.3 s to 1 s. Older history is still one
    /// scroll-up away: `extendHistoryWindow()` fetches when the window has
    /// shown everything local.
    public func paginateOnOpenIfNeeded() async {
        guard items.count < Self.defaultWindowSize else { return }
        await paginateBackward()
    }

    /// Reveals older content when the user nears the visual top: grows
    /// the render window over already-loaded rows first (local,
    /// instant); only when the window already shows everything local
    /// does it fetch another page from the server. `isExtendingWindow`
    /// is held through the reveal's layout pass (the views anchor
    /// `.sizeChanges` to `.bottom` while it's up, which is what keeps
    /// the same rows on screen as content prepends above the viewport).
    public func extendHistoryWindow() async {
        if isExtendingWindow || isPaginatingBackward { return }
        // Flag up BEFORE the mutation so the views' `.sizeChanges`
        // bottom anchor covers the prepend's layout pass, then held
        // 150ms past it (same contract as before the cap landed).
        isExtendingWindow = true
        if extendWindowUpLocally() {
            try? await Task.sleep(nanoseconds: 150_000_000)
            isExtendingWindow = false
            return
        }
        isExtendingWindow = false
        await paginateBackward()
        isExtendingWindow = true
        if extendWindowUpLocally() {
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
        isExtendingWindow = false
    }

    /// Slides a detached window one step back toward the live tail —
    /// revealing `windowGrowthStep` newer rows below, dropping the same
    /// count of oldest rows above. Reattaches (anchor nil) when the
    /// step reaches the timeline's end; follow-tail may engage again
    /// only then (views gate on `windowContainsTail`). Synchronous:
    /// callers pin the viewport to the topmost visible row right
    /// after, exactly like a reveal-older (`historyPinTarget`).
    public func revealNewerHistory() {
        // Mutually exclusive with reveal-older, same contract as
        // `extendHistoryWindow`'s self-dedup: an older-reveal can sit
        // suspended in `paginateBackward()` for seconds, and an anchor
        // slide landing mid-flight would be silently undone when it
        // resumes. Also the dedup for the view triggers themselves —
        // geometry re-fires while the user rides the bottom edge, and
        // without the hold each re-fire skipped another 120 rows.
        if isExtendingWindow || isPaginatingBackward { return }
        guard let currentAnchor = windowTailAnchorID,
              let anchorIdx = rows.lastIndex(where: { $0.id == currentAnchor }) else { return }
        isExtendingWindow = true
        let newUpper = anchorIdx + 1 + Self.windowGrowthStep
        if newUpper >= rows.count {
            windowTailAnchorID = nil
            Self.logger.diag("window slide ↓ reattached at tail (\(self.rows.count) local)")
        } else if let anchor = anchorID(atOrBelow: newUpper - 1), anchor != currentAnchor {
            windowTailAnchorID = anchor
            Self.logger.diag("window slide ↓ → tail anchor \(anchor)")
        } else {
            // Nothing anchorable strictly newer than the current anchor —
            // 120+ consecutive transient rows (echo/ephemeral) below it,
            // possible during an active turn. Hold rather than reattach:
            // clearing the anchor here would teleport a deep reader to
            // the tail and silently re-arm follow (CodeRabbit, PR #166).
            // Same policy as the slide-up's no-anchor case.
            Self.logger.diag("window slide ↓ found no anchor — holding")
        }
        recomputeWindow()
        // Held past the slide's layout pass, released off-stack — the
        // same 150ms cover `ensureWindowContains` uses.
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 150_000_000)
            isExtendingWindow = false
        }
    }

    /// Scroll-target id the views pin the viewport to across a
    /// history-window extension (non-animated `proxy.scrollTo`, anchor
    /// `.top`). The declarative `.sizeChanges` bottom anchor only covers
    /// the prepend while `isExtendingWindow` is up — at a few hundred
    /// rows the eager stack's layout pass outlives that hold, the
    /// viewport parks at the NEW head, and the "first row visible"
    /// trigger re-fires in a loop (2026-07-15 Mac trace: 240→1920 rows
    /// in 14s, contentH 180Kpt). Pinning an actual row makes the
    /// post-extend position — and therefore the trigger re-arm —
    /// deterministic instead of timing-based.
    ///
    /// Prefers the topmost VISIBLE row (zero visual jump); separator ids
    /// are skipped because they are day-keyed and relocate when the
    /// window head moves (the same-day separator synthesized at the old
    /// cut point re-materializes at the new head). Falls back to the
    /// pre-extend window's first message row, then nil (nothing safe to
    /// pin — callers skip the scrollTo and the anchor hold is the only
    /// cover, i.e. today's behaviour).
    nonisolated public static func historyPinTarget(visibleIDs: [String],
                                                    preExtendRows: [TimelineRow]) -> String? {
        if let id = visibleIDs.first(where: { !$0.hasPrefix("sep:") }) { return id }
        for row in preExtendRows {
            if case .message(let item) = row { return item.id }
        }
        return nil
    }

    /// Reveal-newer twin of `historyPinTarget`: same topmost-visible
    /// preference, but the fallback must be the NEWEST pre-slide message
    /// row — a slide toward the tail drops the window's OLDEST rows, so
    /// the older-reveal fallback (first message row) is precisely the
    /// row guaranteed to have just unmounted, and pinning it no-ops.
    /// Callers skip the slide entirely on nil: with nothing to pin,
    /// dropping rows above the viewport is an uncompensated yank.
    nonisolated public static func newerRevealPinTarget(visibleIDs: [String],
                                                        preSlideRows: [TimelineRow]) -> String? {
        if let id = visibleIDs.first(where: { !$0.hasPrefix("sep:") }) { return id }
        for row in preSlideRows.reversed() {
            if case .message(let item) = row { return item.id }
        }
        return nil
    }

    /// First-paint window size on room entry. Switching rooms rebuilds
    /// the whole detail pane (`.id(id)`-keyed), and eagerly laying out
    /// `defaultWindowSize` heterogeneous rows in that one transaction is
    /// the bulk of the 0.5–1.2s switch stall traced on 2026-08-05.
    /// Painting a smaller tail first and growing to steady state right
    /// after the first frame splits the cost into two transactions, the
    /// second of which lands behind a bottom anchor (invisible at the
    /// tail).
    private static let entryWindowSize = 40

    /// Shrinks the window to `entryWindowSize` for a room's first paint.
    /// Called by the views at the top of their open sequence, BEFORE
    /// `start()`. Guarded to the untouched steady-state size so it never
    /// fights a window someone else grew — a scroll-position restore's
    /// `ensureWindowContains` (either order: our shrink then its grow,
    /// or its grow then our no-op) and a reader left up in history both
    /// keep their larger window.
    public func beginEntryWindow() {
        // An active in-conversation search owns the viewport: its jump can
        // complete BEFORE this view mounts (warm cached VM), and shrinking
        // here would unmount the landed-on row — the view's 200ms re-assert
        // scrolls to nothing and `settleEntryWindow`'s bottom-anchored
        // regrow parks the transcript back at the tail (Bugbot, PR #172).
        // Skipping the entry optimization just re-pays the original
        // room-switch layout cost for this one open.
        guard chatSearch == nil else { return }
        guard visibleWindowSize == Self.defaultWindowSize, windowTailAnchorID == nil else { return }
        visibleWindowSize = Self.entryWindowSize
        recomputeWindow()
    }

    /// Grows the entry window to steady state after the first frame has
    /// painted. Same `isExtendingWindow` hold as `extendHistoryWindow`
    /// so the views' bottom anchor covers the prepend. No-op if the
    /// window already reached (or passed) steady state — e.g. a restore
    /// widened it first.
    public func settleEntryWindow() async {
        guard visibleWindowSize < Self.defaultWindowSize else { return }
        isExtendingWindow = true
        visibleWindowSize = Self.defaultWindowSize
        Self.logger.diag("entry window settle → \(self.visibleWindowSize) rows (of \(self.rows.count) local)")
        recomputeWindow()
        try? await Task.sleep(nanoseconds: 150_000_000)
        isExtendingWindow = false
    }

    /// Snaps the render window back to its steady-state size. Called by
    /// the views only at moments when no reader can be up in history —
    /// the jump-to-bottom tap and leaving the room while following the
    /// tail — so shrinking never removes rows anyone is looking at.
    public func resetHistoryWindow() {
        guard visibleWindowSize != Self.defaultWindowSize || windowTailAnchorID != nil else { return }
        Self.logger.diag("window reset \(self.visibleWindowSize) → \(Self.defaultWindowSize) rows (anchor \(self.windowTailAnchorID ?? "nil"))")
        windowTailAnchorID = nil
        visibleWindowSize = Self.defaultWindowSize
        recomputeWindow()
    }

    /// Generation-guarded twin of `resetHistoryWindow()` for the views'
    /// room-leave `onDisappear` — the same shape (and the same reason)
    /// as `stop(ifGeneration:)`: the VM is cached per room, and on a
    /// same-room remount SwiftUI can run the NEW view's `.task`/`start()`
    /// before the OLD view's `onDisappear`. An unconditional reset there
    /// lands AFTER the successor's scroll restore has widened the window
    /// and collapses it under a reader who is up in history. Guarded, it
    /// only fires when no successor has started — i.e. the room is
    /// genuinely being left, which is when trimming the cached window is
    /// wanted (the 2026-08-21 switch-stall fix).
    ///
    /// It then parks the window at the entry size. `beginEntryWindow()`
    /// runs from the views' `.task`, which is AFTER the first body — so a
    /// cached VM left at steady state painted all 120 rows on re-entry,
    /// was shrunk to 40 a moment later and grown back to 120 after that:
    /// three transcript builds per revisit where a first visit pays two.
    /// Parked here, a revisit's first paint is the entry window, the
    /// `.task`'s `beginEntryWindow()` is a no-op and `settleEntryWindow()`
    /// grows it as usual. Nothing is on screen to notice the shrink.
    public func resetHistoryWindow(ifGeneration generation: Int) {
        guard generation == observationGeneration else { return }
        resetHistoryWindow()
        beginEntryWindow()
    }

    /// Grows the window (without animation concerns — called before the
    /// view scrolls) so a remembered scroll position outside the default
    /// tail window can actually be scrolled to on restore. Holds
    /// `isExtendingWindow` through the widening's layout pass exactly
    /// like `extendHistoryWindow` above: restore runs with follow-tail
    /// off, so without the flag the views' `.sizeChanges` anchor is
    /// `nil` while the prepend lands and the viewport can jump before
    /// the caller's `scrollTo` positions it (Bugbot, PR #18).
    public func ensureWindowContains(_ id: String) {
        let index = rows.lastIndex { row in
            if case .message(let item) = row { return item.id == id }
            return row.id == id
        }
        guard let index else { return }
        let needed = rows.count - index + 20
        if needed <= Self.maxWindowSize {
            guard needed > visibleWindowSize || windowTailAnchorID != nil else { return }
            windowTailAnchorID = nil
            visibleWindowSize = max(visibleWindowSize, min(Self.maxWindowSize, needed))
        } else {
            // Too deep for a tail-attached window: anchor a capped
            // window ~20 rows below the target so the restore scrollTo
            // (anchor .bottom) has context under it.
            let upper = min(rows.count, index + 21)
            if upper >= rows.count {
                windowTailAnchorID = nil
            } else if let anchor = anchorID(atOrBelow: upper - 1, notBelow: index) {
                // Floored at the target: an anchor found BELOW `index`
                // would build a window whose newest row is older than
                // the target, excluding it entirely and no-op'ing the
                // caller's scrollTo. The floor makes "the target is in
                // the window" total — worst case the target row itself
                // anchors.
                windowTailAnchorID = anchor
            } else {
                // Nothing anchorable in [target, target+20] — the target
                // itself is transient (echo/ephemeral). Tail-attach the
                // max window as the least-wrong fallback.
                windowTailAnchorID = nil
            }
            visibleWindowSize = Self.maxWindowSize
        }
        isExtendingWindow = true
        recomputeWindow()
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 150_000_000)
            isExtendingWindow = false
        }
    }

    /// Pending scroll anchor for a TOC jump. Views observe this exactly
    /// like the existing scroll-restore flow (`pendingRestoreID` in
    /// ChatView.swift / MacChatView.swift): disengage tail-follow, call
    /// `ensureWindowContains(id)`, `proxy.scrollTo(id, anchor: .top)`,
    /// then `clearPendingFocus()`.
    public private(set) var pendingFocusID: String?

    /// Clears `pendingFocusID` once a view has consumed it and scrolled.
    public func clearPendingFocus() { pendingFocusID = nil }

    /// Navigates the transcript to the message nearest (at or before)
    /// `seq` — the summaries TOC panel's jump-to-message action. Pages
    /// history backward until the target region is loaded locally,
    /// giving up when `reachedHistoryStart` latches (see
    /// `paginateBackward()`'s doc comment for why that latch, not the
    /// timeline's own return value, is the source of truth); at that point it
    /// lands on the oldest row actually available rather than doing
    /// nothing.
    ///
    /// `paginateBackward()` guarantees progress-or-latch (each call
    /// either grows `items` or advances `consecutiveNoGrowthPaginates`
    /// toward `reachedHistoryStart`) — BUT only on the path that
    /// actually runs. Its reentrancy guard (`if isPaginatingBackward {
    /// return }`) early-returns with no suspension point, so if another
    /// call is already in flight (the near-top scroll listener,
    /// `scheduleHistoryRefill`) when a TOC jump lands, looping straight
    /// back into `await paginateBackward()` would spin the MainActor
    /// synchronously forever without ever yielding it to that in-flight
    /// call's own continuation. Each iteration below checks whether its
    /// `paginateBackward()` call actually moved anything; if not, it
    /// either yields (genuinely contended — give the in-flight call a
    /// turn, then retry) or bails to the oldest-row fallback (no
    /// contention and no movement — belt-and-braces exit in case the
    /// progress-or-latch guarantee above is ever violated).
    public func focus(seq: Int64) async {
        focusTask?.cancel()
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performFocus(seq: seq)
        }
        focusTask = task
        await task.value
    }

    /// Backing task for `focus(seq:)` — see that method's doc comment for
    /// why a second call must supersede rather than race the first: two
    /// in-flight jumps would busy-yield against each other's
    /// `paginateBackward()` calls on the MainActor with no ordering
    /// guarantee over which one's `pendingFocusID` write wins. Cancelling
    /// the superseded task makes the outcome deterministic — but only
    /// because BOTH exits from the paginate loop below re-check
    /// `Task.isCancelled`: the loop-top check for the common case where
    /// cancellation lands mid-paginate, and a second check right after
    /// the loop for the uncontended `break` (no growth and nothing else
    /// in flight), which otherwise falls straight through to the
    /// unconditional `pendingFocusID` write below with no cancellation
    /// check in between. Only the most recent call's target is ever
    /// landed.
    private var focusTask: Task<Void, Never>?

    /// Hard cap on the backward paginates one focus jump may issue. Each
    /// iteration is a network round-trip plus up to a 2.5s snapshot wait —
    /// a search hit thousands of messages deep must not fetch the whole
    /// history while the transcript sits still with no cancel affordance
    /// (review 2026-08-26: this PR made `focus(seq:)` user-reachable for
    /// the first time). Hitting the cap lands on the oldest loaded row via
    /// the fallback below, same as a genuine history start.
    private static let maxFocusPaginates = 20

    private func performFocus(seq: Int64) async {
        var paginates = 0
        while nearestMessageID(atOrBefore: seq) == nil && !reachedHistoryStart {
            if Task.isCancelled { return }
            if paginates >= Self.maxFocusPaginates { break }
            let beforeCount = items.count
            await paginateBackward()
            paginates += 1
            let madeProgress = items.count != beforeCount || reachedHistoryStart
            if !madeProgress {
                guard isPaginatingBackward else { break }
                await Task.yield()
            }
        }
        // Every exit from the loop above — including the uncontended
        // `break` — must re-check: a superseded task that breaks out
        // would otherwise land its fallback target over the newer call's.
        if Task.isCancelled { return }
        let target = nearestMessageID(atOrBefore: seq) ?? oldestMessageID()
        guard let target else { return }
        ensureWindowContains(target)
        pendingFocusID = target
    }

    // MARK: In-conversation search

    /// One active in-conversation search (WhatsApp-style): the query, its
    /// matching message seqs newest-first, and which match is focused.
    /// Views render the navigation bar from this and step through matches;
    /// each step rides `focus(seq:)`, so navigating into deep history
    /// pages backward exactly like a TOC jump.
    public struct ChatSearchState: Equatable {
        public var query: String
        /// Matching message seqs, newest first (the FTS index's event ids
        /// ARE journal seqs).
        public var matchSeqs: [Int64]
        /// Index into `matchSeqs` of the focused match; 0 = newest.
        public var index: Int

        /// The bar is up but nothing has been searched yet — opened by
        /// `openChatSearch()`. The bar shows no "No matches" verdict then.
        public var isAwaitingQuery: Bool { query.isEmpty }
    }

    /// Non-nil while the in-conversation search bar is up.
    public private(set) var chatSearch: ChatSearchState?

    /// `true` from `openChatSearch()` until the bar has focused its field
    /// (`chatSearchFieldFocusHandled()`). A flag the bar clears rather than
    /// a counter it compares: the bar remounts with this cached VM (room
    /// switch back, pane branch moves) and must not re-grab focus — or pop
    /// the iOS keyboard — on every remount (review M1). A global-search tap
    /// never sets it: that bar opens mid-jump, and a keyboard would cover
    /// the match.
    public private(set) var chatSearchWantsFieldFocus = false

    /// The bar focused its field for the pending request.
    public func chatSearchFieldFocusHandled() {
        chatSearchWantsFieldFocus = false
    }

    /// Opens the bar with no query yet (⌘F, the ⓘ sheet's
    /// "Find in chat", the Coordinator's magnifier) and asks for its field
    /// to be focused; submitting runs `beginChatSearch`. With the bar
    /// already up the running search is kept and only the focus request
    /// repeats. Same no-service gate as `beginChatSearch`; entry points
    /// hide themselves on `supportsChatSearch`.
    public var supportsChatSearch: Bool { search != nil }

    public func openChatSearch() {
        guard search != nil else { return }
        if chatSearch == nil {
            chatSearch = ChatSearchState(query: "", matchSeqs: [], index: 0)
        }
        chatSearchWantsFieldFocus = true
    }

    /// Starts (or re-runs, on a new query from the bar's field) an
    /// in-conversation search and jumps to the newest match. No-op without
    /// a search service (fakes, or a device whose index failed to open) —
    /// the entry points are gated the same way. An empty result set still
    /// shows the bar, reporting "No matches" rather than silently doing
    /// nothing.
    ///
    /// `startingAt` is the message the global search row previewed (an
    /// index event id, i.e. a seq). The jump lands there instead of on the
    /// newest match when it is among the matches, so tapping a row opens
    /// the message the row showed.
    public func beginChatSearch(query: String, startingAt eventID: String? = nil) async {
        guard let search else { return }
        // Only leading whitespace goes: a trailing space is how the
        // matcher knows the last word is finished (`SearchQuery`), and the
        // global search row that hands its query over counted on it.
        let trimmed = String(query.drop(while: \.isWhitespace))
        guard !trimmed.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        let hits = (try? await search.query(trimmed, roomID: roomID, limit: Self.chatSearchMatchLimit)) ?? []
        let seqs = hits.compactMap { Int64($0.id) }
        let index = eventID.flatMap { Int64($0) }.flatMap { seqs.firstIndex(of: $0) } ?? 0
        chatSearch = ChatSearchState(query: trimmed, matchSeqs: seqs, index: index)
        guard !seqs.isEmpty else {
            // A re-query with no hits shows "No matches" — an earlier
            // query's still-paginating deep jump landing after that would
            // scroll the transcript to a match that no longer exists in
            // the bar, and its parked seq must not fire on the next
            // snapshot either (Bugbot, PR #172, two rounds). Only search's
            // OWN jump dies here: a last-message jump in flight while the
            // user types a query that finds nothing keeps going (Bugbot,
            // PR #202 — see `FocusOwner`).
            if focusOwner == .search {
                pendingChatSearchFocusSeq = nil
                focusTask?.cancel()
                focusOwner = nil
            }
            return
        }
        // A hit supersedes whatever jump was running or parked, whoever
        // owned it — the user just asked for this one.
        await focusOrPark(seq: seqs[index], owner: .search)
    }

    /// Runs a search jump when the items stream is live; parks it
    /// otherwise. The gate exists because the focus loop measures
    /// paginate progress by `items` growth, and `items` only grows
    /// through a live subscription — sampling growth against an
    /// unsubscribed stream (cold VM before `start()`, or a warm cached
    /// VM whose previous view already ran `stop()`) falsely latches
    /// `reachedHistoryStart` and kills scroll-up for the room (review +
    /// Bugbot, 2026-08-26). A parked target fires on the next stream
    /// delivery (`receiveSnapshot`). Shared by `beginChatSearch` and
    /// `stepChatSearch` — the chevrons are tappable in the same
    /// pre-first-snapshot window their bar appears in.
    private func focusOrPark(seq: Int64, owner: FocusOwner) async {
        // A milestone's marker, or a search match, folded away in the quiet
        // view: show everything so the jump lands on it. A milestone's marker
        // is always folded; a search match not loaded yet (or parked before
        // the first snapshot) may be. A loaded row that no view draws (an
        // item card's text mirror) leaves the view as it is.
        focusOwner = owner
        if hasReceivedFirstSnapshot, observationTask != nil {
            revealIfFolded(seq: seq, owner: owner, landing: true)
            pendingChatSearchFocusSeq = nil
            await focus(seq: seq)
        } else {
            // Parked: reveal now if the quiet view would hide the target,
            // but mark the jump only when it lands (a dismissed search
            // never does).
            revealIfFolded(seq: seq, owner: owner, landing: false)
            pendingChatSearchFocusSeq = seq
        }
    }

    /// Leaves the quiet view when `seq` is folded away in it (or may be, not
    /// loaded yet), so a jump lands on it.
    private func revealIfFolded(seq: Int64, owner: FocusOwner, landing: Bool) {
        guard quietView else {
            // Landing while the quiet view is off (before the Coordinator
            // started it): it must not fold the target when it comes on.
            if landing, owner == .milestone || owner == .search { markQuietJump() }
            return
        }
        let id = String(seq)
        let notLoaded = !hasReceivedFirstSnapshot || !items.contains { $0.id == id }
        if owner == .milestone || quietHiddenIDs.contains(id) || (owner == .search && notLoaded) {
            showEverything(marking: landing)
        }
    }

    /// Which feature started the jump `focusOrPark` is running or has
    /// parked. Dismissing the search bar must abort only search's own
    /// jump — a "jump to my last message" in flight while the bar happens
    /// to be up would otherwise die with it (Bugbot, PR #202).
    private enum FocusOwner { case search, lastOwnMessage, milestone, request }
    private var focusOwner: FocusOwner?

    /// Focus target parked by `focusOrPark` until the stream is live —
    /// see the comment at its write site. Shared by in-conversation search
    /// and the last-own-message jump; `focusOwner` says whose it is.
    private var pendingChatSearchFocusSeq: Int64?

    /// Steps to the adjacent match — `older: true` walks up into history
    /// (higher index in the newest-first list). Clamped at the ends.
    public func stepChatSearch(older: Bool) async {
        guard var state = chatSearch else { return }
        let next = state.index + (older ? 1 : -1)
        guard state.matchSeqs.indices.contains(next) else { return }
        state.index = next
        chatSearch = state
        await focusOrPark(seq: state.matchSeqs[next], owner: .search)
    }

    /// Dismisses the bar. The transcript stays where the user left it —
    /// which is why an in-flight deep jump must die here too: left
    /// running, its pagination keeps going and a late `pendingFocusID`
    /// write scrolls the transcript after the user dismissed search
    /// (Bugbot, PR #172).
    public func endChatSearch() {
        chatSearch = nil
        chatSearchWantsFieldFocus = false
        // Only search's own jump dies with the bar; see `FocusOwner`.
        guard focusOwner == .search else { return }
        pendingChatSearchFocusSeq = nil
        focusTask?.cancel()
        focusOwner = nil
    }

    /// Cap on navigable matches per conversation. Far beyond any realistic
    /// manual chevron walk; bounds the seq array and the FTS projection.
    private static let chatSearchMatchLimit = 500

    // MARK: Jump to my last message

    /// Scrolls the transcript to the newest message the user themself sent:
    /// the one thing scrolling can't find once an agent has run
    /// unattended for hours. Asks the timeline service first — the journal
    /// mirror knows the answer across the whole history — and falls back to
    /// the newest own row already loaded for transports without a mirror.
    /// Rides the same park-until-live jump as in-conversation search, so a
    /// tap before the first snapshot lands once the stream is up. Returns
    /// `false` when there is nothing to land on (the user never wrote in
    /// this conversation); the view keeps the transcript where it is.
    @discardableResult
    public func jumpToLastOwnMessage() async -> Bool {
        let wasLive = observationTask != nil
        let mirrorSeq = try? await timeline.newestOwnMessageSeq()
        // The view left while the mirror was answering (`stop()` ran):
        // parking now would fire a jump the user no longer wants on the
        // next open of this room (CodeRabbit, PR #202). A cold tap —
        // never live — still parks, as intended.
        if wasLive, observationTask == nil { return false }
        guard let seq = mirrorSeq ?? newestLoadedOwnMessageSeq() else { return false }
        await focusOrPark(seq: seq, owner: .lastOwnMessage)
        return true
    }

    /// Newest loaded row the user sent from the composer, by seq. A local
    /// echo's id isn't a seq (`echo:…`) and isn't a landable row either, so
    /// it's skipped rather than ending the scan.
    private func newestLoadedOwnMessageSeq() -> Int64? {
        for item in items.reversed() where item.isOwn {
            switch item.kind {
            case .text, .image, .file:
                if let seq = Int64(item.id) { return seq }
            default:
                continue
            }
        }
        return nil
    }

    // MARK: Jump to a milestone

    /// Scrolls the transcript to a milestone's anchor — the `seq` of its own
    /// `milestone` marker event (spec 2026-09-10). Rides the same
    /// park-until-live jump as in-conversation search and the
    /// last-own-message jump, so a tap made from the Missions tab *before*
    /// this room's stream is up lands once the first snapshot arrives.
    ///
    /// Its own `FocusOwner` case matters: `endChatSearch()` cancels only
    /// search's jump, so dismissing the search bar cannot kill a milestone
    /// jump that happens to be in flight. A seq that no longer exists lands
    /// on the nearest earlier row (`focus(seq:)`'s existing fallback).
    public func jumpToMilestone(seq: Int64) async {
        await focusOrPark(seq: seq, owner: .milestone)
    }

    // MARK: Your requests

    /// Cap on the Coordinator's "Your requests" list.
    public static let ownRequestsLimit = 200

    /// The user's own messages in this conversation, newest first — read
    /// from the journal mirror, so the list reaches past the loaded window.
    /// Empty when the transport has no mirror; a failed read is logged
    /// and shows as empty.
    public func ownRequests() async -> [OwnMessageSummary] {
        do {
            return try await timeline.ownMessages(limit: Self.ownRequestsLimit)
        } catch {
            Self.logger.error("own requests read failed room=\(self.roomID, privacy: .public): \(String(describing: error), privacy: .public)")
            return []
        }
    }

    /// The agent's replies to one of the user's own messages, oldest first,
    /// for "Your requests". A failed read is logged.
    /// `nil` when the read failed, so the screen can offer a retry rather
    /// than say there is no answer.
    public func answers(to request: OwnMessageSummary) async -> [AskAnswer]? {
        do {
            return try await timeline.answers(toOwnMessage: request.seq, limit: 20)
        } catch {
            Self.logger.error("answers read failed room=\(self.roomID, privacy: .public): \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    /// Scrolls the transcript to one of the user's own messages picked from
    /// "Your requests". Same park-until-live jump as a milestone, with its
    /// own `FocusOwner` so dismissing the search bar can't kill it.
    public func jumpToMessage(seq: Int64) async {
        await focusOrPark(seq: seq, owner: .request)
    }

    /// Latest `rows` message id whose seq is `<= seq`, or nil if every
    /// loaded message postdates it. `rows` is ascending (oldest first —
    /// see `applyDerivedRecompute`), so the scan can stop at the first
    /// row past the target.
    private func nearestMessageID(atOrBefore seq: Int64) -> String? {
        // A voice note's copy has no row: its words show in the note.
        if let note = voiceNoteForCopy[String(seq)] { return note }
        var best: String?
        for row in rows {
            guard case .message(let item) = row, let rowSeq = Int64(item.id) else { continue }
            if rowSeq <= seq { best = item.id } else { break }
        }
        return best
    }

    /// The oldest loaded message row's id — the fallback landing spot
    /// when the target region never loads (history genuinely doesn't
    /// reach that far back).
    private func oldestMessageID() -> String? {
        for row in rows {
            if case .message(let item) = row, Int64(item.id) != nil { return item.id }
        }
        return nil
    }

    /// `true` while a `paginateBackward()` call is in flight — and,
    /// crucially, until the paginated snapshot has been APPLIED (the call
    /// awaits the items stream delivery before returning). The views
    /// lean on that guarantee: while reading history they switch the
    /// scroll engine's `.sizeChanges` anchor to `.bottom` for the
    /// duration of a paginate, which is what keeps the same rows on
    /// screen when the fetched page prepends above the viewport. Also
    /// guards re-entry and drives the "loading earlier…" pill.
    public private(set) var isPaginatingBackward: Bool = false
    /// Flips to `true` once we've observed enough consecutive
    /// zero-growth paginate calls to be confident there is genuinely no
    /// more history to surface. Setting this stops further paginate
    /// triggers from the views' near-top scroll listener — without it,
    /// hovering near the head fires paginate on every geometry change,
    /// hammering the timeline for no result. Driven by growth of `items`
    /// rather than `TimelineService.paginateBackward`'s return value
    /// alone. See the threshold const.
    public private(set) var reachedHistoryStart: Bool = false
    /// Counts consecutive paginate calls that produced zero new items.
    /// When this hits `noGrowthLimitForReachedStart`, we flip
    /// `reachedHistoryStart`. Reset to 0 on any growth.
    private var consecutiveNoGrowthPaginates: Int = 0
    /// How many zero-growth paginates before we declare history-start.
    /// 2 is enough to filter the one-shot spurious result on a freshly-
    /// opened timeline (see `paginateBackward` doc-comment) without
    /// requiring a long stall before we stop hammering the timeline.
    private static let noGrowthLimitForReachedStart = 2
    /// Maximum time to wait after `timeline.paginateBackward` returns
    /// for `timeline.items()` to deliver a snapshot containing the new
    /// events. The timeline loads the page (from the local mirror, or
    /// over the network) asynchronously and yields the new snapshot when
    /// it's ready — typically 100-500ms, longer if a network round-trip
    /// is involved. 2.5s gives realistic networks
    /// headroom while keeping the no-growth verdict timely enough that
    /// a genuine end-of-history doesn't spin the user.
    private static let snapshotWaitTimeout: TimeInterval = 2.5
    /// Poll interval for the snapshot-arrival wait. Short enough that
    /// the loop reacts within a SwiftUI frame of the snapshot landing.
    private static let snapshotPollInterval: UInt64 = 50_000_000  // 50ms
    /// Flips to `true` after `start()` processes its first snapshot
    /// (even if that snapshot is empty) or the upstream stream finishes
    /// without yielding. The empty-state placeholder gates on this so
    /// it doesn't flash while the first snapshot is loading:
    /// `items.isEmpty` ambiguously means both "still loading" and
    /// "settled empty room" until we've definitively seen one snapshot.
    public private(set) var hasReceivedFirstSnapshot: Bool = false
    /// True only once the timeline has been CONTINUOUSLY empty for
    /// `emptyPlaceholderGraceMs`. The empty-state placeholder gates on
    /// this rather than raw `items.isEmpty`, because the timeline can
    /// transiently clear and repopulate (e.g. while the local mirror is
    /// rebuilt) — applying that empty snapshot directly flashed "no
    /// messages yet" until the events came back. Debouncing
    /// the empty→settled transition rides those resets; a genuinely empty
    /// room stays empty past the grace and still surfaces the placeholder.
    public private(set) var settledEmpty: Bool = false
    /// Grace window before an empty timeline counts as settled-empty.
    /// `var` so tests can shorten it; ~400ms comfortably covers a
    /// transient clear+repopulate without a perceptible delay before a
    /// genuinely empty room shows its placeholder.
    var emptyPlaceholderGraceMs: Int = 400
    private var emptyDebounceTask: Task<Void, Never>?
    /// True from app-foreground (`handleForeground`) until the timeline
    /// re-populates or the re-sync ceiling elapses. While set, the empty
    /// placeholder is suppressed: returning from background tears the
    /// timeline down to empty and rebuilds it over SECONDS (sync pauses
    /// in the background, then reconnects and catches up) — far longer than
    /// `emptyPlaceholderGraceMs`, so the debounce alone would flash
    /// "no messages yet" mid-resync.
    private var isResuming = false
    /// Ceiling on the resume-suppression window. A re-sync shorter than
    /// this never flashes the placeholder; content arrival ends the window
    /// early. Only a genuinely-empty room waits the full ceiling before its
    /// placeholder shows — generous on purpose (re-sync over a poor mobile
    /// link can take several seconds). `var` for tests.
    var resumeGraceMs: Int = 10_000
    private var resumeTask: Task<Void, Never>?
    /// Cache of attachment URL → resolved SwiftUI `Image`. Populated lazily by
    /// `image(for:)` so SwiftUI can re-render the row once the bytes arrive.
    /// Backed by an `LRUCache` (capped at `mediaCacheLimit`) so a long
    /// session in a media-heavy room can't grow this set without bound
    /// The value-type `LRUCache` lives directly on the
    /// view-model — `@MainActor` isolation gives us the required
    /// single-threaded mutating-get access without extra synchronisation.
    /// Values are `SizedImage` (image + native pixel size) rather than a
    /// bare `Image` because `Image` is opaque — the Mac fullscreen viewer
    /// needs the bitmap's resolution to size its sheet without upscaling.
    private var resolvedImages: LRUCache<URL, SizedImage> = LRUCache(limit: ChatViewModel.mediaCacheLimit)
    /// URLs whose fetch completed but the bytes failed to decode into a
    /// SwiftUI `Image`. Without this, `image(for:)` would loop forever:
    /// the call returns nil → `@Observable` re-renders → `image(for:)`
    /// is called again → cache miss, no in-flight guard → re-fetch.
    /// Bounded by the same LRU cap as `resolvedImages` so a session that
    /// hits many decode failures (e.g. broken thumbnails) can't leak
    /// either (QA finding #4). Stores `()` — only the key membership
    /// matters.
    private var failedRequests: LRUCache<URL, Void> = LRUCache(limit: ChatViewModel.mediaCacheLimit)

    private let timeline: TimelineService
    private let media: MediaService
    /// FTS index for the in-conversation search (`beginChatSearch`). Nil
    /// in fakes and on devices whose index failed to open — the search
    /// entry points are gated on the same service being available.
    private let search: (any SearchService)?
    private var observationTask: Task<Void, Never>?
    private var statusTask: Task<Void, Never>?
    private var sessionStateTask: Task<Void, Never>?
    private var connectionTask: Task<Void, Never>?
    /// The entries of `failedRequests` whose fetch brought no bytes at all
    /// (no connection, a server error), as opposed to bytes that would not
    /// decode. These are asked for again when the connection is back
    /// (`connectionRestored`); a file that does not decode never will.
    @ObservationIgnored private var unreachedMedia: Set<URL> = []
    /// How many times the connection has come back. A fetch that fails
    /// after it changed started before the connection returned, so it is
    /// asked again at once rather than left for the next reconnect.
    @ObservationIgnored private var connectionsRestored = 0
    /// Tracks attachment URLs with a request already in flight so we don't
    /// fire duplicate fetches on every SwiftUI re-render.
    private var inFlightRequests: Set<URL> = []

    /// File-attachment URLs whose blob download is currently in flight.
    /// `@Observable` state — the timeline's file chip reads it via
    /// `isDownloadingFile(_:)` to draw a spinner, because a large PDF
    /// takes double-digit seconds to pull through the journal server and
    /// a tap with no visible reaction reads as a dead tap.
    private var downloadingFiles: Set<URL> = []
    /// Attachment URL → temp file already written by `writeTempFile`.
    /// Re-opening an attachment must not re-download a multi-MB blob the
    /// user just waited for.
    private var fileTempURLs: [URL: URL] = [:]
    /// Media URLs (file OR image attachments) whose fetch returned a
    /// definitive 404 — reaped server-side, permanently gone. Unbounded
    /// like `fileTempURLs`, and bounded in practice by attachments the
    /// user's session has actually tried to fetch.
    private var unavailableMedia: Set<URL> = []

    /// Event IDs of ask-user prompts the user has answered (or
    /// dismissed) on THIS device, persisted across launches under
    /// `matron.answeredPrompts.<roomID>` so re-opening the room can't
    /// re-pop an already-answered sheet.
    /// Cross-DEVICE answers are detected from the timeline instead —
    /// see `isPromptAnswered(_:)` and `persistVisibleAnswers()`.
    private var answeredPromptIDs: Set<String>

    private var answeredPromptsDefaultsKey: String {
        "matron.answeredPrompts.\(roomID)"
    }

    /// Answers agent-chat consent cards. Optional so the many call sites
    /// that don't render them (tests, previews) construct unchanged; a card
    /// with no answerer renders read-only rather than offering buttons that
    /// would do nothing — the exact failure this whole change exists to fix.
    private let agentChat: (any AgentChatAnswering)?

    /// Consent cards answered on THIS device, keyed by journal seq, with the
    /// decision made. Persisted under `matron.agentChatAnswers.<roomID>`.
    ///
    /// Answering a consent card is an HTTP call, and the events that record
    /// the decision (`agentChatResolutions`) arrive a beat later — or, on a
    /// 409, say nothing this device can match. This bridges both.
    private var agentChatAnswers: [String: String]

    /// Chat cards the timeline itself settles, keyed by the card's event id
    /// — decided on another device or box, by the Coordinator, or lapsed.
    /// Rebuilt from `items` on every snapshot (`TimelineConsentFold`), so a
    /// fresh view model, a relaunch and history loaded later all agree.
    public private(set) var agentChatResolutions: [String: AgentChatCardState] = [:]

    private var agentChatAnswersDefaultsKey: String {
        "matron.agentChatAnswers.\(roomID)"
    }

    /// Live per-card state while a call is in flight or has failed. Not
    /// persisted: a send that was interrupted should come back answerable.
    private var agentChatTransientStates: [String: AgentChatCardState] = [:]

    /// Answers agent-spawn consent cards. Optional for the same reason
    /// `agentChat` is: a card with no answerer renders read-only rather than
    /// offering buttons that would do nothing.
    private let agentSpawn: (any AgentSpawnAnswering)?

    /// Spawn resolutions derived from the timeline, keyed by `request_id`.
    /// Rebuilt from `items` on every snapshot (`applyDerivedRecompute`).
    ///
    /// This is the whole point of the spawn card, and the one deliberate
    /// divergence from agent-chat: a spawn resolution is a durable journal
    /// event (`spawn_outcome`), so the answered state is READ, not
    /// remembered. Nothing here is persisted — a fresh view model, a
    /// relaunch, or another device all derive the same state from the same
    /// rows.
    public private(set) var spawnOutcomes: [String: SpawnOutcome] = [:]

    /// Live per-card state while an answer call is in flight, has failed, or
    /// was settled by a 409. In-memory only, by design: an interrupted send
    /// must come back answerable, and a real resolution comes from the
    /// timeline rather than from here.
    private var agentSpawnTransientStates: [String: AgentSpawnCardState] = [:]

    /// The Coordinator's answers to this conversation's consent cards, keyed
    /// by the card's event id — read from the timeline's `consent_decision`
    /// events (`TimelineConsentFold`), like `agentChatResolutions`.
    public private(set) var coordinatorDecisions: [String: ConsentDecisionEvent] = [:]

    /// Answers hand-over cards (`POST /grants/:id/answer`). `nil` renders
    /// them settled — no buttons with nothing behind them.
    private let grantAnswering: (any GrantAnswering)?

    /// Hand-over answers in flight, failed or made this launch, keyed by
    /// the card's event id. Not persisted: once answered the journal closes
    /// the card's mirror, and the fold reads that.
    private var handoverStates: [String: PersonHandoverCardState] = [:]

    /// The files the owner unticked on a hand-over card, keyed by the
    /// card's event id. Held here, not in the card: a timeline row is
    /// rebuilt on scroll and when the fold restates the card, and a rebuilt
    /// card would otherwise tick every file again. Not observed — the card
    /// draws its own ticks; this is only what it starts from.
    @ObservationIgnored private var handoverExclusions: [String: Set<String>] = [:]
    @ObservationIgnored private var handoverKeepSwitches: [String: Bool] = [:]

    /// Stops a session the Coordinator let start. `nil` (previews, tests)
    /// leaves the badge without its Stop session button.
    private let sessionStopper: (any SessionStopping)?

    /// Stop session taps, keyed by the stopped conversation's id. In memory
    /// only, like the spawn card's transient states.
    private var sessionStopStates: [String: SessionStopState] = [:]

    public init(roomID: String, timeline: TimelineService, media: MediaService,
                agentChat: (any AgentChatAnswering)? = nil,
                agentSpawn: (any AgentSpawnAnswering)? = nil,
                sessionStopper: (any SessionStopping)? = nil,
                grantAnswering: (any GrantAnswering)? = nil,
                search: (any SearchService)? = nil) {
        self.roomID = roomID
        self.timeline = timeline
        self.media = media
        self.agentChat = agentChat
        self.agentSpawn = agentSpawn
        self.sessionStopper = sessionStopper
        self.grantAnswering = grantAnswering
        self.search = search
        let stored = MatronDefaults.memory.stringArray(forKey: "matron.answeredPrompts.\(roomID)") ?? []
        self.answeredPromptIDs = Set(stored)
        self.agentChatAnswers = MatronDefaults.memory
            .dictionary(forKey: "matron.agentChatAnswers.\(roomID)") as? [String: String] ?? [:]
    }

    // MARK: Agent-chat consent cards

    /// Render state for one consent card. The timeline's word wins (it
    /// knows who decided); then a decision remembered here: once answered,
    /// the card is history.
    public func agentChatState(_ eventID: String) -> AgentChatCardState {
        if let resolved = agentChatResolutions[eventID] { return resolved }
        if let decision = agentChatAnswers[eventID] {
            if decision == "expired" { return .expired }
            return .answered(approved: decision == AgentChatDecision.approve.rawValue)
        }
        if let transient = agentChatTransientStates[eventID] { return transient }
        // No answerer wired: show the card, but don't offer buttons that
        // cannot resolve it.
        return agentChat == nil ? .expired : .idle
    }

    /// Answers a consent card. The ONLY path that resolves one — a reply
    /// into the room never reaches the parked row.
    ///
    /// A 409 means the row stopped awaiting an answer between the card being
    /// drawn and the tap (answered on another device, or 24h expired); that
    /// is not an error the user can act on, so it settles the card as
    /// expired rather than showing a failure they'd only retry.
    public func answerAgentChat(
        eventID: String, request: AgentChatRequest, decision: AgentChatDecision
    ) async {
        guard let agentChat, agentChatAnswers[eventID] == nil,
              agentChatResolutions[eventID] == nil else { return }
        if case .sending = agentChatState(eventID) { return }
        agentChatTransientStates[eventID] = .sending
        do {
            try await agentChat.answerAgentChat(
                ChatAsk(roomID: request.roomID, targetDeviceID: request.targetDeviceID,
                        justification: request.justification ?? "", headline: request.headline),
                decision: decision)
            rememberAgentChatAnswer(eventID, decision.rawValue)
        } catch ApprovalKeyFailure.cancelled {
            // Backed out of the approval: the card is answerable again.
            agentChatTransientStates.removeValue(forKey: eventID)
        } catch JournalAPIError.conflict {
            rememberAgentChatAnswer(eventID, "expired")
        } catch {
            agentChatTransientStates[eventID] = .failed(Self.describeAgentChatError(error))
        }
    }

    private func rememberAgentChatAnswer(_ eventID: String, _ value: String) {
        agentChatTransientStates.removeValue(forKey: eventID)
        agentChatAnswers[eventID] = value
        MatronDefaults.memory.set(agentChatAnswers, forKey: agentChatAnswersDefaultsKey)
    }

    // MARK: Agent-spawn consent cards

    /// Render state for one spawn consent card. Precedence, and the reason
    /// for it:
    ///
    /// 1. A `spawn_outcome` row for this `request_id` — the server's own
    ///    durable word on how the ask ended. It outranks everything: a card
    ///    answered on another device, or expired by the sweep, is history
    ///    here too, with no local bookkeeping involved.
    /// 2. The in-flight transient (`.sending`, a `.failed` message, or the
    ///    synthetic resolution a 409 settles the card with).
    /// 3. `.idle` — answerable — when an answerer is wired; otherwise a
    ///    read-only resolved rendering, the same convention the agent-chat
    ///    card uses: show the card, but never buttons with nothing behind
    ///    them.
    public func agentSpawnState(_ eventID: String, request: AgentSpawnRequest) -> AgentSpawnCardState {
        if let outcome = spawnOutcomes[request.requestID] { return .resolved(outcome) }
        // Answered by the Coordinator, the session not started yet: the
        // card is answered, so it must not offer Approve / Decline again.
        if let decision = coordinatorDecisions[eventID] {
            return .resolved(decision.decision == .approve
                ? .approved(requestID: request.requestID)
                : SpawnOutcome(requestID: request.requestID, outcome: SpawnOutcome.Kind.declined.rawValue))
        }
        if let transient = agentSpawnTransientStates[eventID] { return transient }
        return agentSpawn == nil ? .resolved(.expired(requestID: request.requestID)) : .idle
    }

    /// Answers a spawn consent card — the ONLY path that resolves one.
    ///
    /// Deliberately records nothing on success: the card settles when the
    /// journal's `spawn_outcome` event lands, which is also what makes the
    /// resolution honest. Approving is not "approved and done" — the child
    /// still has to start, and until it does (or fails) the card stays in
    /// `.sending`.
    ///
    /// A 409 means the row stopped awaiting an answer between the card being
    /// drawn and the tap (answered on another device, or expired); that is
    /// not something the user can act on, so it settles the card with a
    /// synthetic expired resolution — in memory, replaced the moment the
    /// real outcome syncs.
    ///
    /// Rethrows `CancellationError` (having dropped the in-flight state so
    /// the card comes back answerable); every other error settles into the
    /// card itself.
    public func answerAgentSpawn(
        eventID: String, request: AgentSpawnRequest, decision: AgentSpawnDecision
    ) async throws {
        guard let agentSpawn, spawnOutcomes[request.requestID] == nil else { return }
        if case .sending = agentSpawnState(eventID, request: request) { return }
        agentSpawnTransientStates[eventID] = .sending
        do {
            try await agentSpawn.answerAgentSpawn(
                SpawnAsk(requestID: request.requestID, targetDeviceID: request.targetDeviceID,
                         workdir: request.workdir, task: request.task, headline: request.headline),
                decision: decision)
        } catch ApprovalKeyFailure.cancelled {
            // Backed out of the approval: the card is answerable again.
            agentSpawnTransientStates.removeValue(forKey: eventID)
        } catch is CancellationError {
            agentSpawnTransientStates.removeValue(forKey: eventID)
            throw CancellationError()
        } catch JournalAPIError.conflict {
            agentSpawnTransientStates[eventID] = .resolved(.expired(requestID: request.requestID))
        } catch {
            agentSpawnTransientStates[eventID] = .failed(Self.describeAgentSpawnError(error))
        }
    }

    // MARK: Hand-over cards

    /// The files unticked on a hand-over card so far.
    public func handoverExcludedMedia(_ eventID: String) -> Set<String> {
        handoverExclusions[eventID] ?? []
    }

    public func setHandoverExcludedMedia(_ eventID: String, _ excluded: Set<String>) {
        handoverExclusions[eventID] = excluded.isEmpty ? nil : excluded
    }

    /// The owner's "Keep contributing" switch on a hand-over card, as last
    /// set — `nil` until they touch it, when the card starts from the ask.
    /// Held here for the same reason as the unticked files.
    public func handoverKeepContributing(_ eventID: String) -> Bool? {
        handoverKeepSwitches[eventID]
    }

    public func setHandoverKeepContributing(_ eventID: String, _ keep: Bool) {
        handoverKeepSwitches[eventID] = keep
    }

    /// Render state for a hand-over card: this device's own answer first,
    /// then the mirror (a closed mirror means the ask is settled), then
    /// answerable when an answerer is wired.
    public func handoverState(_ eventID: String, card: PersonConsentCard) -> PersonHandoverCardState {
        if let state = handoverStates[eventID] {
            if case .answered = state { return state }
            if case .closed = card.mirror { return .settled }
            return state
        }
        if case .closed = card.mirror { return .settled }
        return grantAnswering == nil || card.askID == nil ? .settled : .idle
    }

    /// Answers a hand-over card. The owner's Approve leaves `excludeMedia`
    /// behind and always says what the owner keeps: `keepContributing`, or
    /// the ask's own level when the switch was never touched. The
    /// recipient's answer carries neither. A 409 means the ask
    /// stopped waiting (answered elsewhere, expired, or the subject can no
    /// longer be handed over), which settles the card rather than offering
    /// a retry that cannot work.
    public func answerHandover(eventID: String, card: PersonConsentCard, approve: Bool,
                               excludeMedia: [String] = [], keepContributing: Bool? = nil) async {
        guard let grantAnswering, let grantID = card.askID, card.kind == .missionHandover,
              handoverState(eventID, card: card) != .sending,
              handoverState(eventID, card: card).isAnswerable else { return }
        handoverStates[eventID] = .sending
        let ownersApprove = card.direction == .outgoing && approve
        let leave = ownersApprove ? excludeMedia : []
        let keep = (keepContributing ?? card.handover?.keepContributing ?? false) ? "contribute" : "read"
        do {
            try await grantAnswering.answerGrant(grantID: grantID, approve: approve, excludeMedia: leave,
                                                 keepLevel: ownersApprove ? keep : nil)
            handoverStates[eventID] = .answered(approved: approve)
        } catch is CancellationError {
            handoverStates.removeValue(forKey: eventID)
        } catch JournalAPIError.conflict {
            handoverStates[eventID] = .settled
        } catch {
            handoverStates[eventID] = .failed(Self.describeAgentChatError(error))
        }
    }

    // MARK: Coordinator badge

    /// The "Approved by the Coordinator" badge for a consent card, or `nil`
    /// when the Coordinator did not answer it. A spawn card's badge offers
    /// Stop session once the journal reports the session started (its
    /// `spawn_outcome` names the child conversation) and a stopper is wired.
    public func coordinatorBadge(_ eventID: String, spawnRequest: AgentSpawnRequest? = nil) -> CoordinatorConsentBadge? {
        guard let decision = coordinatorDecisions[eventID] else { return nil }
        guard let spawnRequest, decision.decision == .approve, sessionStopper != nil,
              let outcome = spawnOutcomes[spawnRequest.requestID], outcome.kind == .started,
              let child = outcome.childConvoID
        else { return CoordinatorConsentBadge(decision: decision) }
        return CoordinatorConsentBadge(decision: decision, stoppableConvoID: child,
                                       stop: sessionStopStates[child] ?? .idle)
    }

    /// The spawned conversation whose Stop session tap is waiting on the
    /// "Stop this session?" confirmation, or `nil`. `/stop` goes through
    /// the outbox and cannot be taken back once queued, so a tap only asks;
    /// the chat screen shows the confirmation while this is set.
    public var pendingSessionStop: String?

    /// A Stop session tap: ask before stopping. Nothing is sent until
    /// `confirmSessionStop(convoID:)`. A stop already sending or sent has
    /// nothing to ask about.
    public func requestStopSpawnedSession(convoID: String) {
        guard sessionStopper != nil else { return }
        switch sessionStopStates[convoID] {
        case .sending, .sent: return
        default: pendingSessionStop = convoID
        }
    }

    /// The confirmation's Stop Session: sends the stop it asked about. Takes
    /// the id the confirmation presented rather than reading
    /// `pendingSessionStop`, which the dialog may already have cleared on
    /// its way out.
    public func confirmSessionStop(convoID: String) async {
        pendingSessionStop = nil
        await stopSpawnedSession(convoID: convoID)
    }

    /// The confirmation's Cancel (or dismissing it): nothing is sent.
    public func cancelPendingSessionStop() {
        pendingSessionStop = nil
    }

    /// Stop session: `/stop` into the spawned session's conversation. Once
    /// sent the button stays settled — the session's own chat says it
    /// stopped — and a failure can be tapped again.
    public func stopSpawnedSession(convoID: String) async {
        guard let sessionStopper else { return }
        switch sessionStopStates[convoID] {
        case .sending, .sent: return
        default: break
        }
        sessionStopStates[convoID] = .sending
        do {
            try await sessionStopper.stopSession(convoID: convoID)
            sessionStopStates[convoID] = .sent
        } catch {
            sessionStopStates[convoID] = .failed(error.localizedDescription)
        }
    }

    /// Same copy as the agent-chat card's: the failures are the same three
    /// server conditions, and a user who meets both cards should not be told
    /// the same thing two different ways.
    static func describeAgentSpawnError(_ error: Error) -> String {
        describeAgentChatError(error)
    }

    static func describeAgentChatError(_ error: Error) -> String {
        switch error {
        case JournalAPIError.transport:
            return "Couldn't reach the server — check your connection and try again."
        case JournalAPIError.notFound:
            return "That request is no longer on the server."
        default:
            return "The server refused that answer."
        }
    }

    /// Debounces the empty → `settledEmpty` transition (see `settledEmpty`).
    /// A non-empty snapshot clears it immediately (and ends any resume
    /// window — content is back); an empty one schedules the flip after the
    /// grace, so a transient clear that repopulates first never surfaces
    /// the placeholder. While `isResuming` (just returned from background),
    /// an empty snapshot is held — re-sync may still be repopulating, and
    /// `handleForeground`'s ceiling is what eventually trusts an empty
    /// room. `internal` so tests can drive the state machine directly.
    func updateSettledEmpty(isEmpty: Bool) {
        emptyDebounceTask?.cancel()
        emptyDebounceTask = nil
        guard isEmpty else {
            settledEmpty = false
            isResuming = false
            resumeTask?.cancel()
            resumeTask = nil
            return
        }
        if isResuming { return }
        let graceMs = emptyPlaceholderGraceMs
        emptyDebounceTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(graceMs))
            guard !Task.isCancelled, let self else { return }
            self.settledEmpty = true
        }
    }

    /// Call when the app returns to the foreground (scenePhase → `.active`
    /// from background). Enters the resume window: hides the empty
    /// placeholder and suppresses it until the timeline re-populates (a
    /// content snapshot ends the window) or the `resumeGraceMs` ceiling
    /// elapses and the room is confirmed still empty. Without this, a
    /// background→foreground timeline rebuild flashes "no messages yet"
    /// because the rebuild's empty window outlasts `emptyPlaceholderGraceMs`.
    public func handleForeground() {
        settledEmpty = false
        emptyDebounceTask?.cancel()
        emptyDebounceTask = nil
        isResuming = true
        let ceilingMs = resumeGraceMs
        resumeTask?.cancel()
        resumeTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(ceilingMs))
            guard !Task.isCancelled, let self else { return }
            // Re-sync window elapsed — trust the current state now.
            self.isResuming = false
            self.updateSettledEmpty(isEmpty: self.items.isEmpty)
        }
    }

    /// Monotonic token identifying the current observation run; bumped by
    /// every `start()`. Views that share a cached VM record it after their
    /// `start()` and pass it to `stop(ifGeneration:)` on disappear, so a
    /// stale view instance's teardown can never cancel a successor's
    /// freshly-started stream (Mac same-room remount hazard).
    public private(set) var observationGeneration: Int = 0

    /// Starts observing the timeline. Returns *after* the first snapshot has
    /// been applied (or the stream has finished without yielding), so callers
    /// that chain `markAsRead()` after `start()` mark the actual head of the
    /// timeline as read instead of marking an empty room as read. Returns
    /// the long-lived observation `Task` so tests can still
    /// `await task.value` to know when the stream has fully drained — the
    /// fake stream finishes after yielding queued snapshots, the live
    /// stream stays open until `stop()` cancels it.
    ///
    /// Round 3 bugbot finding #3: previously `start()` returned the task
    /// synchronously and the View's `.task { viewModel.start(); await
    /// viewModel.markAsRead() }` raced — `markAsRead()` fired before the
    /// observation Task had a chance to apply the first snapshot, so on
    /// first open nothing was marked read and unread counts were never
    /// cleared.
    @discardableResult
    public func start() async -> Task<Void, Never> {
        observationGeneration += 1
        observationTask?.cancel()
        // Fresh subscription — drop stale settled-empty state before the
        // new stream's snapshots arrive. Deliberately does NOT touch
        // `isResuming` / `resumeTask`: a background→foreground resume can
        // be in flight when `start()` runs (or runs just before it), and
        // clobbering it here would undo the suppression and flash the
        // placeholder during the rebuild (bugbot "Start clears resume
        // window"). The resume window ends on its own — content arrival or
        // the ceiling — and a fresh VM has it cleared already.
        settledEmpty = false
        emptyDebounceTask?.cancel()
        emptyDebounceTask = nil
        // Reset the snapshot coalescer so the NEW stream's first snapshot
        // commits immediately — `start()`'s "returns after the first
        // snapshot has been applied" contract must hold on a warm remount
        // too, not just on a fresh VM.
        flushPendingSnapshot()
        lastCommitInstant = nil
        // Held meters are only as fresh as the engine's status replay
        // cache: on re-subscribe the engine yields the cached value back
        // immediately when it's still valid, and after a mirror wipe (which
        // clears that cache) the meters correctly start blank instead of
        // presenting pre-wipe usage as current.
        sessionStatus = nil
        // Lookups the last `stop()` cut short: an unchanged first snapshot
        // skips the recompute that would ask again.
        if voiceLookupsCut {
            voiceLookupsCut = false
            applyDerivedRecompute()
        }
        let timeline = self.timeline
        // Box wrapping a single-shot CheckedContinuation. The observation
        // Task resumes it on the first snapshot processed (or on stream
        // completion if no snapshot ever arrives). All other paths — late
        // snapshots, stream end after the first snapshot — are no-ops.
        // Boxed via a class so the value-type continuation can be flipped
        // from inside the long-lived Task without value-type copy issues.
        let firstSignal = FirstSnapshotSignal()
        let task = Task { [weak self] in
            do {
                for try await snapshot in timeline.items() {
                    guard let self else {
                        firstSignal.fireOnce()
                        return
                    }
                    await MainActor.run {
                        self.receiveSnapshot(snapshot)
                    }
                    firstSignal.fireOnce()
                }
            } catch {
                // Stream threw — surface the message so the View can
                // render an overlay instead of an infinite spinner
                // (QA finding #10). Logged un-gated: a dead stream under
                // an open view is exactly the "panel went blank/stale"
                // evidence we need persisted after the fact.
                Self.logger.warning("timeline stream threw under an open view: \(error.localizedDescription, privacy: .public)")
                MatronFileLog.append("timeline stream threw under an open view: \(error.localizedDescription)")
                let message = error.localizedDescription
                if let self {
                    await MainActor.run {
                        // Flush BEFORE recording the error — a commit
                        // clears `error`, so the reverse order would
                        // swallow the message we're about to surface.
                        self.flushPendingSnapshot()
                        self.error = message
                    }
                }
            }
            // Stream finished (or threw) without yielding any snapshot —
            // still resume so the caller of `start()` doesn't hang on a
            // room that the live timeline never populates (or a fake set
            // up with no `snapshotsToEmit`). Flip the first-snapshot
            // flag too so the empty-state placeholder isn't stuck
            // hidden on rooms whose live timeline never warms up.
            //
            // Un-gated log: a non-cancelled finish means live updates are
            // dead for this view — the signature of a "panel froze/blanked"
            // report. Cancellation (view closed) is routine; skip it.
            if !Task.isCancelled {
                Self.logger.warning("timeline stream finished under an open view (items=\(self?.items.count ?? -1))")
                MatronFileLog.append("timeline stream finished under an open view (items=\(self?.items.count ?? -1))")
            }
            if let self {
                await MainActor.run {
                    // Stream over — apply any snapshot still held by the
                    // coalescer so the final state reflects the last thing
                    // the stream delivered. Tests lean on this: they await
                    // the observation task's completion and then assert on
                    // `items`, and a trailing coalesced snapshot must not
                    // still be pending at that point.
                    self.flushPendingSnapshot()
                    self.hasReceivedFirstSnapshot = true
                    // A room whose live timeline never warmed up is
                    // genuinely empty — let the placeholder settle in.
                    self.updateSettledEmpty(isEmpty: self.items.isEmpty)
                }
            }
            firstSignal.fireOnce()
        }
        observationTask = task

        statusTask?.cancel()
        statusTask = Task { [weak self] in
            for await update in timeline.sessionStatus() {
                guard let self else { return }
                await MainActor.run {
                    var merged = self.sessionStatus ?? SessionStatus()
                    merged.apply(update)
                    self.sessionStatus = merged
                }
            }
        }

        // Deliberately NOT reset before the stream re-arms: on a warm
        // remount mid-turn the observation re-emits the current state
        // immediately, and a false-then-true blip would flicker the stop
        // button on every chat switch.
        sessionStateTask?.cancel()
        sessionStateTask = Task { [weak self] in
            for await state in timeline.sessionState() {
                guard let self else { return }
                await MainActor.run {
                    let running = state == "running"
                    if self.isTurnRunning != running { self.isTurnRunning = running }
                }
            }
        }

        connectionTask?.cancel()
        connectionTask = Task { [weak self] in
            for await state in timeline.connectionStates() {
                guard let self else { return }
                await MainActor.run { self.noteConnection(state) }
            }
        }

        await firstSignal.wait()
        return task
    }

    /// Generation-guarded `stop()`: no-op unless `generation` still names
    /// the current observation. Use from views sharing a cached VM — an
    /// unconditional `stop()` in `onDisappear` can fire AFTER a same-room
    /// successor view's `start()` and kill its live stream.
    public func stop(ifGeneration generation: Int) {
        guard generation == observationGeneration else { return }
        stop()
    }

    /// Cancels the in-flight observation task. Call from `View.onDisappear`
    /// to release the AsyncStream's continuation. Idempotent.
    public func stop() {
        // Land any coalesced snapshot before tearing the stream down —
        // the VM outlives the view (ChatVMCache) and its items must be
        // current when the room is next opened.
        flushPendingSnapshot()
        observationTask?.cancel()
        observationTask = nil
        quietRoomsTask?.cancel()
        quietRoomsTask = nil
        statusTask?.cancel()
        statusTask = nil
        sessionStateTask?.cancel()
        sessionStateTask = nil
        connectionTask?.cancel()
        connectionTask = nil
        emptyDebounceTask?.cancel()
        emptyDebounceTask = nil
        resumeTask?.cancel()
        resumeTask = nil
        historyRefillTask?.cancel()
        historyRefillTask = nil
        focusTask?.cancel()
        focusTask = nil
        cancelVoiceLookups()
        // Leaving the room drops any parked jump, whoever owns it: a
        // target parked before this view's first snapshot must not fire
        // on the room's next open, days later.
        pendingChatSearchFocusSeq = nil
        focusOwner = nil
        // Leaving the room dismisses the in-conversation search — the VM
        // is cached, and re-opening days later must not resurrect a stale
        // bar whose match list predates everything received since.
        endChatSearch()
    }

    private var historyRefillTask: Task<Void, Never>?

    /// One-shot refetch of the newest history page after the timeline
    /// went content → empty (see the call site in `start()`'s snapshot
    /// loop). Resets the end-of-history verdict first: a wipe invalidates
    /// it, and a stale `reachedHistoryStart == true` would short-circuit
    /// the very paginate this exists to run. Single-flight so a burst of
    /// empty snapshots (store fire + overlay sweep) queues one refill.
    private func scheduleHistoryRefill() {
        guard historyRefillTask == nil else { return }
        reachedHistoryStart = false
        consecutiveNoGrowthPaginates = 0
        // Un-gated (notice, not diag): this fires at most once per mirror
        // wipe and is the pivotal breadcrumb for any "chat went blank"
        // report — it must be in the persisted log even with MatronDebug off.
        Self.logger.breadcrumb("timeline went empty under an open view — refetching newest page")
        historyRefillTask = Task { [weak self] in
            await self?.paginateBackward()
            self?.historyRefillTask = nil
        }
    }

    public func paginateBackward() async {
        // Re-entrancy guard + reached-history-start short-circuit. The
        // `reachedHistoryStart` flag isn't driven by the timeline's `Bool`
        // return alone: we count consecutive zero-growth paginate calls
        // and flip the flag after `noGrowthLimitForReachedStart`.
        if isPaginatingBackward {
            Self.logger.diag("paginateBackward: skip — already in flight")
            return
        }
        if reachedHistoryStart {
            Self.logger.diag("paginateBackward: skip — reachedHistoryStart")
            return
        }
        isPaginatingBackward = true
        defer { isPaginatingBackward = false }
        let beforeCount = items.count
        Self.logger.diag("paginateBackward: enter (items=\(beforeCount))")
        do {
            let sdkReachedStart = try await timeline.paginateBackward(requestSize: 30)
            Self.logger.diag("paginateBackward: timeline returned reachedStart=\(sdkReachedStart)")
            // Wait for the timeline.items() AsyncStream to deliver the
            // new snapshot. A page fetched over the network can take
            // 200-1000ms before the new items show up in `self.items`.
            // The previous fixed 50ms wait was a guess and lost on
            // every realistic round-trip; a few back-to-back lost
            // checks tipped `consecutiveNoGrowthPaginates` over the
            // threshold and flipped `reachedHistoryStart=true`
            // permanently, bricking scroll-up after the first paginate.
            // Poll instead: short-circuit the moment items grows, and
            // only count "no growth" if we've actually waited long
            // enough for a snapshot to plausibly arrive.
            let deadline = Date().addingTimeInterval(Self.snapshotWaitTimeout)
            while items.count == beforeCount && Date() < deadline {
                // A superseded focus jump (or a room switch) cancels us mid-wait:
                // `try? await Task.sleep` would then return instantly and spin this
                // poll on the MainActor until the deadline. Leave instead — a
                // cancelled wait is no evidence about history depth, so it must not
                // reach the no-growth accounting below either.
                if Task.isCancelled { return }
                try? await Task.sleep(nanoseconds: Self.snapshotPollInterval)
            }
            let grew = items.count > beforeCount
            Self.logger.diag("paginateBackward: done (items: \(beforeCount)→\(self.items.count), grew=\(grew))")
            if grew {
                consecutiveNoGrowthPaginates = 0
            } else {
                consecutiveNoGrowthPaginates += 1
                if consecutiveNoGrowthPaginates >= Self.noGrowthLimitForReachedStart {
                    reachedHistoryStart = true
                    Self.logger.diag("paginateBackward: reached history start (no growth across \(Self.noGrowthLimitForReachedStart) consecutive calls)")
                }
            }
        } catch {
            Self.logger.error("paginateBackward: threw — \(error.localizedDescription, privacy: .public)")
            self.error = error.localizedDescription
        }
    }

    public func markAsRead() async {
        try? await timeline.markAsRead()
    }

    // MARK: Read state (seen)

    /// Where this chat reports what was on screen (`SeenTracker`). Set by
    /// the host that builds the view model; nil in previews and tests.
    @ObservationIgnored public var seen: SeenTracker?

    /// The timeline's rows now visible (see `SeenVisibility`), by row id.
    /// `surface` identifies the view doing the showing, so the same chat in
    /// two windows dwells independently. Pass `[]` when nothing is visible
    /// (the window is covered, say).
    public func reportVisibleRows(_ rowIDs: [String], surface: UUID) {
        seen?.setVisible(surface: surface, convoID: roomID, rowIDs: rowIDs)
    }

    /// The timeline behind `surface` left the screen: flush what it saw.
    public func endSeenReporting(surface: UUID) {
        seen?.removeSurface(surface)
    }

    /// In-flight latch for `sendCommand`, per command — repeated taps on
    /// a Compact affordance (banner or gauge button) must not each queue
    /// another bare /compact while the first is still sending.
    private var commandsInFlight: Set<String> = []
    /// The last command send, which the next one waits on: a DIFFERENT
    /// command sent meanwhile (a /model picked in the ⓘ sheet while its
    /// Compact is still sending) goes out after it, in tap order, rather
    /// than being dropped by the latch (review, PR #242).
    private var lastCommandSend: Task<Void, Never>?

    /// Sends a command on the user's behalf — the Compact buttons next
    /// to the context gauge (Mac header, iOS session sheet) wire here
    /// with "/compact", the ⓘ sheet's Model / Effort pickers with
    /// "/model …" / "/effort …", and the floating `StopTurnButton` with
    /// "!esc". Commands go out one at a time, in call order — except a
    /// bang keystroke (`!esc`, `!enter`), which interrupts immediately.
    /// Deliberately bypasses `ComposerViewModel`:
    /// a button press must not disturb the composer's draft text, staged
    /// attachments, or Up-arrow history. The command lands in the
    /// timeline as an ordinary own-message, so delivery (and the
    /// bridge's response) is visible in the chat itself; a failure is
    /// logged rather than surfaced because the button has no error UI
    /// and the missing echo already tells the user nothing went out.
    public func sendCommand(_ command: String) async {
        guard commandsInFlight.insert(command).inserted else { return }
        defer { commandsInFlight.remove(command) }
        // A bang keystroke (`!esc` = Stop, `!enter` — the bridge's rescue
        // keys, `BotCommand.defaults`) interrupts NOW: it never waits
        // behind a command still sending, and nothing queues behind it.
        if Self.isInterrupt(command) {
            await Self.send(command, via: timeline)
            return
        }
        let previous = lastCommandSend
        let timeline = self.timeline
        let send = Task {
            await previous?.value
            await Self.send(command, via: timeline)
        }
        lastCommandSend = send
        await send.value
    }

    /// Whether `command` is an interrupt keystroke (`!esc`, `!enter`)
    /// that bypasses `sendCommand`'s queue.
    static func isInterrupt(_ command: String) -> Bool {
        command.hasPrefix("!")
    }

    private static func send(_ command: String, via timeline: TimelineService) async {
        do {
            try await timeline.sendText(command)
        } catch {
            logger.warning("sendCommand \(command, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// The ⓘ sheet's Model / Effort pickers: sends the
    /// row's command for `option` — exactly what the user would type —
    /// through `sendCommand`, so it queues behind a Compact still sending.
    public func chooseSessionOption(_ option: SessionStatus.Option, in row: SessionSettingRow) async {
        await sendCommand(row.command(for: option))
    }

    /// Retry handler for own-messages whose send state is `.failed` or
    /// `.queued` — the timeline's tap-to-retry affordance. Requeues the
    /// message's outbox row and forces a send attempt (or a reconnect
    /// nudge when offline); the echo's state updates flow back through
    /// the normal `items()` snapshot stream.
    public func retrySend(itemID: String) {
        Self.logger.info("retrySend tapped for item=\(itemID, privacy: .public)")
        let timeline = self.timeline
        Task { await timeline.retrySend(itemID: itemID) }
    }

    /// Discards an unsent (queued/failed) own-message — the escape hatch
    /// for a message the user no longer wants delivered.
    public func discardSend(itemID: String) {
        Self.logger.info("discardSend tapped for item=\(itemID, privacy: .public)")
        let timeline = self.timeline
        Task { await timeline.discardSend(itemID: itemID) }
    }

    /// Mac toolbar refresh button + ⌘R menu shortcut wire here. Re-paginating
    /// from the head re-fetches the latest events; on Mac there's no
    /// pull-to-refresh gesture so this is the only manual-refresh path.
    public func refresh() async {
        await paginateBackward()
    }

    /// Returns the cached SwiftUI `Image` for an attachment URL, or `nil` and
    /// kicks off a background fetch. The fetch updates `resolvedImages` on
    /// completion, which triggers `@Observable` re-evaluation so the row
    /// can render the resolved image. Idempotent: repeat calls for the
    /// same URL coalesce to a single in-flight request, and URLs whose
    /// fetch returned non-decodable bytes are remembered so we don't loop.
    public func image(for url: URL) -> Image? {
        if let cached = resolvedImages[url] { return cached.image }
        if unavailableMedia.contains(url) { return nil }
        if failedRequests.contains(url) { return nil }
        guard !inFlightRequests.contains(url) else { return nil }
        inFlightRequests.insert(url)
        let restoredAtStart = connectionsRestored
        Task { [weak self, media] in
            // An outcome, not `sizedImage(for:)` — a reaped image's 404
            // must land in `unavailableMedia` (permanent, drives the
            // "Image expired" placeholder) rather than the retry-bounded
            // `failedRequests` LRU (Bugbot, PR #139). The journal's small
            // copy, not the file: the timeline draws it in a 280-pt box,
            // and the fullscreen viewer fetches the original.
            let outcome = await media.previewOutcome(mxcURL: url)
            // Off the main actor: an animated GIF's frame timings are read
            // from the whole file, which is not free for a long one.
            let img: SizedImage? = await Task.detached(priority: .userInitiated) {
                if case .data(let bytes) = outcome { return SizedImage.decode(bytes) }
                return nil
            }.value
            guard let self else { return }
            await MainActor.run {
                if let img {
                    self.resolvedImages[url] = img
                } else if case .notFound = outcome {
                    self.unavailableMedia.insert(url)
                } else {
                    // `()` — only the key membership matters; `LRUCache`
                    // doesn't expose an insert-key-only API so the value
                    // is the unit type.
                    self.failedRequests[url] = ()
                    if case .failure = outcome { self.unreachedMedia.insert(url) }
                }
                self.inFlightRequests.remove(url)
                // The connection came back while this fetch was out: its
                // failure is already old news.
                if self.connectionsRestored != restoredAtStart, self.unreachedMedia.contains(url) {
                    self.connectionRestored()
                }
            }
        }
        return nil
    }

    /// The connection to the journal is back: images whose fetch failed
    /// for want of one are forgotten as failures, so the rows showing them
    /// ask again (`failedRequests` is observed) instead of staying blank
    /// until the chat is reopened. Decode failures stay remembered.
    public func connectionRestored() {
        connectionsRestored += 1
        guard !unreachedMedia.isEmpty else { return }
        let retry = unreachedMedia
        unreachedMedia = []
        for url in retry { failedRequests[url] = nil }
    }

    /// Follows the connection. A fetch can also fail on a socket that only
    /// looked alive, so every arrival at a live connection retries what
    /// failed, not only one that follows a known drop.
    func noteConnection(_ state: SyncConnectionState) {
        switch state {
        case .connecting, .offline: break
        case .catchingUp, .running: connectionRestored()
        }
    }

    /// Fetches bytes for an attachment URL and writes them to
    /// a temporary file under `FileManager.default.temporaryDirectory`,
    /// returning the URL. Used by the fullscreen-preview path on file
    /// attachments — iOS hands the temp URL to `ShareLink`, Mac hands
    /// it to `NSWorkspace.shared.open`. Returns `nil` if the fetch
    /// fails so the View can fall back to a no-op (better than
    /// presenting a broken preview).
    ///
    /// The temp filename preserves the original `filename` so the
    /// downstream preview / share UI shows a sensible label instead
    /// of a UUID. Files written here are *not* cleaned up — the OS
    /// reaps the temp directory between launches and the size cost
    /// is bounded by attachments the user has actively opened.
    /// Whether a file attachment's blob download is currently in flight —
    /// drives the timeline chip's spinner. `@Observable` re-evaluates the
    /// row when `downloadingFiles` changes, so the spinner appears on tap
    /// and clears when the open/preview fires.
    public func isDownloadingFile(_ mxcURL: URL) -> Bool {
        downloadingFiles.contains(mxcURL)
    }

    /// Whether a fetch for this attachment came back 404 — the blob was
    /// reaped server-side (journal media reaper), which is permanent: blob
    /// ids are immutable. Drives the chip's "Expired" state for events that
    /// synced BEFORE the reap and so never carry the payload tombstone
    /// (`TimelineItem.Kind`'s `expired`) — the 404 on tap is how an
    /// already-synced client learns. Same row-invalidation channel as
    /// `isDownloadingFile`.
    public func isMediaUnavailable(_ mxcURL: URL) -> Bool {
        unavailableMedia.contains(mxcURL)
    }

    /// The authenticated media path this chat fetches through — for the
    /// markdown preview, which reads an attachment's bytes itself.
    public nonisolated var mediaService: any MediaService { media }

    public func writeTempFile(mxcURL: URL, filename: String) async -> URL? {
        // Known-reaped blob: no request — the server already said 404 and
        // ids never come back.
        guard !unavailableMedia.contains(mxcURL) else { return nil }
        // Repeat open: serve the temp file written last time (the OS may
        // have reaped it between launches — fall through and re-download
        // if it's gone).
        if let cached = fileTempURLs[mxcURL],
           FileManager.default.fileExists(atPath: cached.path) {
            return cached
        }
        // Re-tap while the (multi-second) download is still running: a
        // no-op, not a second parallel download. The chip's spinner
        // (driven by `isDownloadingFile`) is the "hold on" signal.
        guard !downloadingFiles.contains(mxcURL) else { return nil }
        downloadingFiles.insert(mxcURL)
        defer { downloadingFiles.remove(mxcURL) }
        let data: Data
        switch await media.fetchOutcome(mxcURL: mxcURL) {
        case .data(let bytes):
            data = bytes
        case .notFound:
            // Permanent: flip the chip to Expired and stop re-fetching.
            unavailableMedia.insert(mxcURL)
            return nil
        case .failure:
            // Transient (network/auth): stay silent and retryable.
            return nil
        }
        // Namespace by a digest of the attachment URL: distinct
        // attachments routinely share a display filename ("report.pdf"
        // from two rooms), and a shared flat directory would let the
        // second download clobber the first — after which the temp-file
        // cache above serves the wrong attachment's bytes (Bugbot,
        // PR #138). The human-friendly basename is preserved for the
        // share/preview label; uniqueness lives in the parent directory.
        // Sanitisation (path-traversal, directory separators — the
        // filename arrives from attacker-controllable event metadata) and the digest-namespaced write both live in
        // `AttachmentTempFiles` (fix wave, item H) so the items-tracker
        // hosts can reuse the exact same two mitigations for comment/
        // create file attachments instead of re-deriving them.
        do {
            let dest = try AttachmentTempFiles.write(data, name: filename, blobRef: mxcURL.absoluteString)
            fileTempURLs[mxcURL] = dest
            return dest
        } catch {
            Self.logger.error("writeTempFile failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// Read-only view of the resolved-image cache for a single URL. Wraps
    /// the underlying `LRUCache`'s `mutating get` so external observers
    /// (tests, debug overlays) can check what's resolved without holding
    /// a write reference to the view-model. Touching a URL through this
    /// accessor does promote it to MRU on the underlying LRU — the same
    /// behaviour `image(for:)` produces, so observation stays aligned
    /// with rendering.
    public func resolvedImage(for url: URL) -> Image? { resolvedImages[url]?.image }

    /// Native pixel size of an already-resolved image, or `nil` while the
    /// fetch is still outstanding (or failed). Passive — never triggers a
    /// fetch; callers pair it with `image(for:)`, which does. The Mac
    /// fullscreen viewer uses this to open its sheet at the image's
    /// natural on-screen size instead of a fixed small frame.
    public func imagePixelSize(for url: URL) -> CGSize? { resolvedImages[url]?.pixelSize }

    /// The frames of an already-resolved image whose file is animated
    /// (GIF, APNG, WebP); `nil` for a still or one not fetched yet.
    /// Passive, like `imagePixelSize(for:)`.
    public func imageAnimation(for url: URL) -> AnimatedImageSource? { resolvedImages[url]?.animation }

    // MARK: - Ask-user prompts (Phase 5 Task 11)

    /// The bridge's durable resolution for a busy-queue card (keyed by the
    /// card's event id), or `nil` while the card is still live. The mapper
    /// hides each `queued_release` prompt_reply as an answer row keyed
    /// `"qr:<prompt_id>"`; matching is by the card's own
    /// `queuedReleasePromptID`, NOT by seq — a "Send all now" tap on one
    /// card flushes the whole queue and the bridge emits one release per
    /// sent card, which is how the sibling cards' dead buttons retire.
    /// Deliberately not `isOwn`-gated: releases are bridge-authored
    /// facts about the queue (sent / cancelled / expired), not another
    /// user's answer, and the card must resolve for everyone.
    ///
    /// Earliest release wins (unlike `spawnOutcomes`, where later rows
    /// win): the realistic double is a committed `send` followed by boot
    /// reconcile's terminal `expired`, and the card should keep reporting
    /// the send that actually happened rather than downgrade to the
    /// generic resolved state.
    ///
    /// Never folded into `answeredPromptIDs` — safe because a release
    /// always has a higher seq than its card and `items` is the full
    /// local history (the 120-row window is render-only), so any store
    /// that holds the card holds its release. If local event trimming is
    /// ever added, this is the invariant that breaks first.
    private func queuedReleaseAnswer(forPrompt eventID: String) -> [String]? {
        releaseResolvedAnswers[eventID]
    }

    /// Backing memo for `queuedReleaseAnswer(forPrompt:)`, card event id →
    /// release values. Rebuilt in `applyDerivedRecompute`'s single pass and
    /// assigned only on change (same idiom as `spawnOutcomes`) — the
    /// lookups run from view bodies per ask row per snapshot, and a
    /// full-history scan there is exactly the per-row cost the timeline's
    /// CPU history warns about.
    private var releaseResolvedAnswers: [String: [String]] = [:]

    /// Folds cross-device answers visible in the current timeline into
    /// the persisted `answeredPromptIDs` set, so a prompt resolved on
    /// another device (or here) stays resolved across later snapshots.
    ///
    /// The inline `AskUserCard` reads answered-state from the live
    /// timeline via `isPromptAnswered`. On a fresh timeline the answer
    /// can arrive after the prompt, or a transient snapshot can
    /// momentarily drop it; in
    /// that window `isPromptAnswered` flips back to `false`, so a
    /// resolved prompt looks unanswered again and accepts a duplicate
    /// reply (bugbot "Cross-device answers not persisted"). Folding the
    /// answer into the UserDefaults set the moment it's first seen makes
    /// the resolved state sticky. The views drive this on every `items`
    /// change.
    ///
    /// Intersected with the prompts actually present: `answeredInTimeline`
    /// also holds the user's replies to ORDINARY messages, and persisting
    /// those would grow the defaults set without bound.
    public func persistVisibleAnswers() {
        var answeredInTimeline: Set<String> = []
        var promptIDsInTimeline: Set<String> = []
        for item in items {
            if case .askUserAnswer(let promptID, _) = item.kind,
               !promptID.isEmpty, item.isOwn {
                answeredInTimeline.insert(promptID)
            }
            if item.isOwn, let target = item.inReplyToEventID {
                answeredInTimeline.insert(target)
            }
            if case .askUser(let id, _) = item.kind {
                promptIDsInTimeline.insert(id)
            }
        }
        for id in answeredInTimeline.intersection(promptIDsInTimeline)
        where !answeredPromptIDs.contains(id) {
            markPromptAnswered(id)
        }
    }

    /// True if `eventID`'s ask-user prompt has been answered by US — on
    /// this device (persisted in `answeredPromptIDs`) or on another of
    /// our devices (an `isOwn` `button_response` or `m.in_reply_to` reply
    /// for it is in the current timeline). Another user's button answer
    /// in a multi-member room does NOT count (bugbot "Others' button
    /// answers dismiss sheet"). It answers "is THIS prompt resolved",
    /// which the views use to decide whether an already-open sheet should
    /// close. An empty `items` reads as NOT answered —
    /// a transient timeline clear empties `items` momentarily, and an
    /// open sheet must not drop on that (bugbot "Ask sheet drops on
    /// clear") nor be yanked to a newer prompt (bugbot "New prompt
    /// replaces open sheet").
    public func isPromptAnswered(_ eventID: String) -> Bool {
        if answeredPromptIDs.contains(eventID) { return true }
        for item in items where item.isOwn {
            if case .askUserAnswer(let promptID, _) = item.kind, promptID == eventID {
                return true
            }
            if item.inReplyToEventID == eventID {
                return true
            }
        }
        if queuedReleaseAnswer(forPrompt: eventID) != nil {
            return true
        }
        return false
    }

    /// Called after a successful send (or explicit dismissal) so the
    /// prompt can't re-pop — the same event can be delivered again
    /// after the user already answered. Persisted per room.
    public func markPromptAnswered(_ eventID: String) {
        answeredPromptIDs.insert(eventID)
        MatronDefaults.memory.set(Array(answeredPromptIDs), forKey: answeredPromptsDefaultsKey)
    }

    /// Builds the sheet ViewModel for a pending prompt. Factory lives
    /// here so the `TimelineService` stays private to this class —
    /// the Views never hold a service reference directly.
    public func makeAskUserSheetViewModel(
        eventID: String,
        event: AskUserEvent,
        onClose: @escaping () -> Void
    ) -> AskUserSheetViewModel {
        AskUserSheetViewModel(
            event: event,
            promptEventID: eventID,
            timeline: timeline,
            onClose: onClose
        )
    }

    /// Stable per-prompt `AskUserSheetViewModel` cache for the inline
    /// `AskUserCard`. The card looks its VM up by prompt event ID every render;
    /// without caching, a fresh VM each timeline snapshot would reset the user's
    /// in-progress selection / typing. Keyed by prompt event ID, bounded by
    /// the room's open prompts plus those on screen (`pruneAskViewModels`)
    /// and torn down with this (per-room) view model.
    private var askViewModels: [String: AskUserSheetViewModel] = [:]

    /// Cached prompts seen settled while their answer was in the timeline.
    /// An answer from another device or a queue release only shows as rows
    /// near the card; once those rows leave too, `isPromptAnswered` can no
    /// longer tell, so the settlement is remembered here until the view
    /// model is dropped.
    private var settledAskIDs: Set<String> = []

    /// Drops the cached ask view models that can hold nothing the user
    /// still needs: an answered or expired prompt that is no longer in the
    /// timeline. An open prompt keeps its view model wherever it is, so a
    /// card that comes back (after scrolling, or a timeline clear that
    /// leaves only placeholder rows) still has what the user had typed.
    private func pruneAskViewModels() {
        guard !askViewModels.isEmpty else { return }
        var shown: Set<String> = []
        for item in items {
            if case .askUser(let id, _) = item.kind { shown.insert(id) }
        }
        for (id, vm) in askViewModels {
            if !settledAskIDs.contains(id) && (vm.isExpired || isPromptAnswered(id)) {
                settledAskIDs.insert(id)
            }
            if !shown.contains(id) && settledAskIDs.contains(id) {
                askViewModels[id] = nil
                settledAskIDs.remove(id)
            }
        }
    }

    /// Returns the stable `AskUserSheetViewModel` for the `.askUser` prompt with
    /// `eventID`, creating + caching it on first use. `nil` if no such prompt is
    /// in the current timeline. Send-success marks the prompt answered (via the
    /// VM's `onClose`) so the inline card flips to its resolved state.
    public func askViewModel(forPrompt eventID: String) -> AskUserSheetViewModel? {
        if let existing = askViewModels[eventID] { return existing }
        guard let event = askEvent(forPrompt: eventID) else { return nil }
        let vm = makeAskUserSheetViewModel(eventID: eventID, event: event) { [weak self] in
            self?.markPromptAnswered(eventID)
        }
        askViewModels[eventID] = vm
        return vm
    }

    /// The chosen answer for `promptEventID`, for the card's resolved state, or
    /// `nil` if not yet answered. Buttons: maps the hidden `.askUserAnswer`
    /// `selectedValues` back to option labels via the prompt's options (so
    /// cross-device answers display). Text channel: the reply message body.
    public func answerSummary(forPrompt promptEventID: String) -> String? {
        for item in items {
            if case .askUserAnswer(let pid, let values) = item.kind,
               pid == promptEventID, item.isOwn {
                return mapValuesToLabels(values, promptEventID: promptEventID)
            }
        }
        for item in items where item.isOwn && item.inReplyToEventID == promptEventID {
            if case .text(let body, _) = item.kind { return body }
        }
        // Release-resolved queue card: name the action via the card's own
        // option labels ("⚡ Send all now"). An `expired` release matches
        // no option and shows the generic resolved state — "You chose:
        // expired" would be a lie, nobody chose anything.
        if let values = queuedReleaseAnswer(forPrompt: promptEventID),
           values != ["expired"] {
            return mapValuesToLabels(values, promptEventID: promptEventID)
        }
        return nil
    }

    /// The `AskUserEvent` for a prompt event ID, scanned from the timeline.
    private func askEvent(forPrompt eventID: String) -> AskUserEvent? {
        for item in items {
            if case .askUser(let id, let evt) = item.kind, id == eventID { return evt }
        }
        return nil
    }

    private func mapValuesToLabels(_ values: [String], promptEventID: String) -> String {
        var labelByValue: [String: String] = [:]
        if let evt = askEvent(forPrompt: promptEventID) {
            switch evt.kind {
            case .choice(let options, _), .multiChoice(let options, _):
                for opt in options { labelByValue[opt.value] = opt.label }
            case .text, .boolean:
                break
            }
        }
        // A saved edit retires the card for its replacement: the user's own
        // `edit_save`, then the bridge's `edited` release. Neither is one of
        // the card's buttons.
        labelByValue[AskUserEvent.QueuedEdit.saveChoice] = labelByValue[AskUserEvent.QueuedEdit.saveChoice] ?? "✎ Edited"
        labelByValue["edited"] = labelByValue["edited"] ?? "✎ Edited"
        return values.map { labelByValue[$0] ?? $0 }.joined(separator: ", ")
    }

    /// Live count of cached resolved images. Test seam for asserting
    /// LRU eviction without exposing the raw storage.
    public var resolvedImageCount: Int { resolvedImages.count }

    /// Live count of remembered decode failures. Test seam for asserting
    /// LRU eviction without exposing the raw storage.
    public var failedRequestCount: Int { failedRequests.count }

    #if DEBUG
    // MARK: - Perf rig (Mac timeline spec)

    /// Rig-only: feeds a growing streaming reply through the real snapshot
    /// path (coalescing included), as the journal stream would.
    public func debugReceiveStreamingText(_ text: String, messageRef: String) {
        var snapshot = items.filter { $0.id != "eph:\(messageRef)" }
        snapshot.append(JournalTimelineMapper.streamingItem(messageRef: messageRef, text: text, convoTS: Date()))
        receiveSnapshot(snapshot)
    }

    /// Rig-only: retires the streaming row, as a finalized reply would.
    public func debugEndStreaming(messageRef: String) {
        receiveSnapshot(items.filter { $0.id != "eph:\(messageRef)" })
    }
    #endif
}

/// Single-shot signal used by `ChatViewModel.start()` to bridge "first
/// timeline snapshot processed" from the long-lived observation Task back
/// to the `start()` caller. Class-typed so the underlying continuation can
/// be flipped by reference from inside the Task closure (a value-type
/// `CheckedContinuation` would be copied each time it's captured).
///
/// `fireOnce()` is idempotent: subsequent calls are no-ops, so it's safe
/// to call from both the first-snapshot path and the stream-completion
/// fallback. `wait()` returns immediately if `fireOnce()` already ran;
/// otherwise it suspends until it does.
///
/// `@unchecked Sendable` is required because the `CheckedContinuation` that
/// `wait()` parks must be flipped from inside the long-lived observation
/// `Task` (a different actor / thread). Strict concurrency would otherwise
/// reject capturing `pending` across that hop. The `NSLock` enforces the
/// safety the type signature elides.
private final class FirstSnapshotSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    private var pending: [CheckedContinuation<Void, Never>] = []

    func fireOnce() {
        lock.lock()
        guard !fired else { lock.unlock(); return }
        fired = true
        let waiters = pending
        pending = []
        lock.unlock()
        for waiter in waiters { waiter.resume() }
    }

    func wait() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            lock.lock()
            if fired {
                lock.unlock()
                cont.resume()
            } else {
                pending.append(cont)
                lock.unlock()
            }
        }
    }
}
