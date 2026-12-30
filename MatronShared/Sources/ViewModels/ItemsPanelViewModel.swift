import Foundation
import Observation
import MatronModels
import MatronJournal

/// The store reads the items panel and detail views need, as a protocol so
/// tests fake the store (mirrors `MediaBrowserStoreReading`'s pattern:
/// conformance for the real store is declared here since `MatronJournal`
/// cannot import this module).
public protocol ItemsStoreReading: Sendable {
    func itemStream(id: String) -> AsyncStream<TrackerItem?>
    func commentsStream(itemID: String) -> AsyncStream<[TrackerComment]>
    /// Synchronous snapshot of `commentsStream`'s current value — read by
    /// `ItemDetailViewModel` right after its opening refetch returns, so
    /// `hasLoadedThread` never flips ahead of the thread it vouches for.
    func comments(itemID: String) throws -> [TrackerComment]
    func itemOutboxStream(itemID: String) -> AsyncStream<[ItemOutboxRecord]>
    /// Synchronous snapshots of `itemStream` / `itemOutboxStream` — read by
    /// `ItemDetailViewModel.chooseAction` the moment its enqueue returns,
    /// so the tapped button never shows unselected in the gap before the
    /// streams catch up (review, PR #242).
    func item(id: String) throws -> TrackerItem?
    func itemOutboxRows(itemID: String) throws -> [ItemOutboxRecord]
    /// Every queued "create" outbox row, feeding `ItemsPanelViewModel.pendingCreates`.
    func itemOutboxCreatesStream() -> AsyncStream<[ItemOutboxRecord]>
    /// The items with an answer tap on their own buttons waiting in the
    /// outbox (`JournalStore.itemOutboxQueuedTapItemIDsStream`).
    func itemOutboxQueuedTapItemIDsStream() -> AsyncStream<Set<String>>
    /// The sections for a scope, kept by the store's items index.
    func itemSectionsStream(scope: ItemsScope) -> AsyncStream<ItemsIndexSections>
    /// Only the open items that await the user, newest update first: the
    /// rows at the top of For you, read without the thousands of closed
    /// items behind them. `nil` from a store that cannot serve it.
    func needsUserItems() throws -> [TrackerItem]?
}
extension JournalStore: ItemsStoreReading {}

public extension ItemsStoreReading {
    func needsUserItems() throws -> [TrackerItem]? { nil }
    /// A store with no outbox to watch — test doubles.
    func itemOutboxQueuedTapItemIDsStream() -> AsyncStream<Set<String>> { AsyncStream { $0.finish() } }
    func itemSectionsStream(scope: ItemsScope) -> AsyncStream<ItemsIndexSections> { AsyncStream { $0.finish() } }
}

public protocol ItemsSyncing: Sendable {
    /// Returns what the pass actually did so a
    /// caller that re-reads the store afterwards can tell "fetched, and it
    /// really isn't there" from "the fetch failed". `@discardableResult` —
    /// the panel and the reconnect kick still only want the side effects.
    @discardableResult
    func refresh(scope: ItemsScope) async -> ItemsRefreshOutcome
    func refreshItem(id: String) async
    /// `refreshItem`, then whether the item and its thread arrived: `false`
    /// when the read failed, so an open page can try again.
    func refreshItemSucceeded(id: String) async -> Bool
    /// `action` marks the reply as a tap on that action (`nil` for a typed
    /// reply) and `replyTo` names the comment whose buttons it answers
    /// (`nil` for the item's own); both ride the outbox row to the POST.
    func enqueueComment(itemID: String, localID: String, body: String, attachments: [TrackerAttachment], action: String?, replyTo: String?) async
    /// Sends a tap on a button: the item's own (`replyTo` nil) or a
    /// follow-up question's. An answer to a question is queued with a
    /// record of the question as the user saw it, and drained at once; an
    /// approval is posted now or not at all (`ItemsSync.sendTap`).
    @discardableResult
    func sendTap(itemID: String, localID: String, label: String, replyTo: String?) async -> ItemTapOutcome
    /// Queues a multi-select answer: the ticked labels as `selected`,
    /// `replyTo` naming the asking comment (`nil` for the item's own
    /// question), `body` the text the thread shows for it. Same outbox and
    /// delivery as `enqueueComment`.
    func enqueueSelection(itemID: String, localID: String, selected: [String], body: String, replyTo: String?) async
    /// Queues a typed reply and returns as soon as its outbox row is
    /// durable — `true` — or `false` when nothing was queued (stopped, or
    /// the local write failed). Delivery is a background drain, NOT awaited,
    /// unlike `enqueueComment`: the reply composer shows its "Sending…"
    /// row only until the reply is queued, and must not still be showing it
    /// when the drain has already posted the comment into the thread.
    @discardableResult
    func queueComment(itemID: String, localID: String, body: String, attachments: [TrackerAttachment]) async -> Bool
    /// `queueComment` for an edited resend: `replaces` is the cancelled
    /// reply the new one stands in for.
    @discardableResult
    func queueComment(itemID: String, localID: String, body: String, attachments: [TrackerAttachment], replaces: String?) async -> Bool
    /// Queues a reply whose `files` are not uploaded yet, and returns as
    /// soon as it is durable, as `queueComment` does. The files are moved
    /// into the queue; the sync uploads them when there is a connection
    /// and then posts the comment once. `attachments` are already
    /// uploaded. `.notQueued` when nothing was queued, with the files
    /// where they were; `.unavailable` from a sync that keeps no files
    /// (test doubles), whose callers upload first instead.
    @discardableResult
    func queueReply(itemID: String, localID: String, body: String, attachments: [TrackerAttachment],
                    files: [QueuedMediaAttachment], replaces: String?) async -> ReplyQueueResult
    /// Returns whether the outbox insert itself succeeded (fix wave, item
    /// I3) — `false` when the sync engine is stopped or the local write
    /// throws. Callers use this to tell "your item is queued" apart from
    /// "nothing happened"; delivery to the server is a separate, unawaited
    /// background drain (fix wave, item I2), so a `true` here means only
    /// that the row is durably queued, not that it has reached the
    /// journal yet. `@discardableResult` — most other call sites (outbox
    /// replay, tests that don't care) still don't need the value.
    @discardableResult
    func enqueueCreate(localID: String, _ new: NewItem) async -> Bool
    /// Try every queued outbox row now, skipping any backoff wait — the
    /// item thread's Send now on a reply that hasn't reached the journal.
    func drainOutbox() async
    /// Send now on an item's queued replies: refused ones go back in the
    /// drain, then it runs at once.
    func retryComments(itemID: String) async
    /// Withdraws a reply still in the outbox before it is posted — the
    /// item thread's Cancel.
    func cancelQueuedComment(localID: String) async -> OutboxCancelResult
    /// Sends a create the journal refused again — the pending row's Retry.
    func retryCreate(localID: String) async
    /// Withdraws a create still in the outbox — the pending row's Discard.
    @discardableResult
    func discardCreate(localID: String) async -> OutboxCancelResult
    // `async` (rather than a plain nonisolated requirement) because
    // `ItemsSync` is an actor and its `supportedStream()` is
    // actor-isolated — an async requirement lets that isolated method
    // satisfy the protocol with no unsafe conformance, and a synchronous
    // fake still satisfies an async requirement trivially.
    func supportedStream() async -> AsyncStream<Bool>
    /// The ids of items whose changes reached this device only through a
    /// list read (`ItemsSync.deferredItemsRead()`): an open item page whose
    /// id is among them refetches its thread.
    func deferredItemsRead() async -> AsyncStream<Set<String>>
}

public extension ItemsSyncing {
    /// A sync that knows nothing of multi-select answers queues the labels
    /// as a typed reply: the words still go.
    func enqueueSelection(itemID: String, localID: String, selected: [String], body: String, replyTo: String?) async {
        await enqueueComment(itemID: itemID, localID: localID, body: body, attachments: [], action: nil, replyTo: nil)
    }

    /// A sync that cannot tell counts every read as arrived.
    func refreshItemSucceeded(id: String) async -> Bool {
        await refreshItem(id: id)
        return true
    }

    /// A sync with no notion of taps queues the label as an action reply.
    @discardableResult
    func sendTap(itemID: String, localID: String, label: String, replyTo: String?) async -> ItemTapOutcome {
        await enqueueComment(itemID: itemID, localID: localID, body: label, attachments: [], action: label, replyTo: replyTo)
        return .queued
    }

    /// Nothing is ever deferred — test doubles and read-only hosts.
    func deferredItemsRead() async -> AsyncStream<Set<String>> { AsyncStream { $0.finish() } }

    /// A sync that knows nothing of `replaces` queues the reply without the
    /// link: the words still go.
    @discardableResult
    func queueComment(itemID: String, localID: String, body: String, attachments: [TrackerAttachment], replaces: String?) async -> Bool {
        await queueComment(itemID: itemID, localID: localID, body: body, attachments: attachments)
    }

    /// No queue for files: the caller uploads them itself.
    @discardableResult
    func queueReply(itemID: String, localID: String, body: String, attachments: [TrackerAttachment],
                    files: [QueuedMediaAttachment], replaces: String?) async -> ReplyQueueResult { .unavailable }
}
extension ItemsSync: ItemsSyncing {}

public extension ItemsSyncing {
    /// No outbox to drain — test doubles and read-only hosts. `ItemsSync`
    /// has the real one.
    func drainOutbox() async {}
    func retryComments(itemID: String) async { await drainOutbox() }
    /// No outbox to withdraw from.
    func cancelQueuedComment(localID: String) async -> OutboxCancelResult { .failed }
    /// No outbox: nothing was refused, nothing to send again or discard.
    func retryCreate(localID: String) async {}
    @discardableResult
    func discardCreate(localID: String) async -> OutboxCancelResult { .failed }
}

/// `TrackerItem.rank` is `let` (the model has no mutation API) — this is
/// the VM-local way to stage an optimistic rank for a drag reorder ahead
/// of the server's own recompute, without adding a public setter to the
/// model just for this one call site.
private extension TrackerItem {
    func with(rank: Double) -> TrackerItem {
        TrackerItem(id: id, num: num, kind: kind, state: state, resolution: resolution, awaiting: awaiting,
                    rank: rank, title: title, body: body, labels: labels, links: links, attachments: attachments,
                    supersedes: supersedes, originConvoID: originConvoID, createdBy: createdBy, createdAt: createdAt,
                    updatedAt: updatedAt, closedAt: closedAt, commentCount: commentCount, lastCommentAt: lastCommentAt,
                    hasImage: hasImage, missionID: missionID, missionNum: missionNum, deviceName: deviceName)
    }
}

/// Backs the per-chat / cross-chat items panel (spec: Apps → Panel content).
/// Reads flow from the local store (`ItemsStoreReading`'s streams); writes
/// go through `ItemsSyncing`, which owns the outbox and refetch coalescing
/// — this view model never coalesces refetches itself.
@MainActor @Observable
public final class ItemsPanelViewModel {
    public struct Sections: Equatable, Sendable {
        public var needsYou: [TrackerItem] = []
        public var tasks: [TrackerItem] = []
        public var decisions: [TrackerItem] = []
        public var done: [TrackerItem] = []
        /// Closed (or answered) questions, decisions and notices — backs the Decisions
        /// view's Closed tab: once closed, an item stays findable here instead
        /// of vanishing. Ordered by `TrackerItem.closedSortDate`, newest
        /// first, `num` desc as the tie-break. See `isDecided(_:)` — ANY closed
        /// question/decision counts, whatever its resolution (the journal
        /// doesn't enforce kind/resolution pairing, so a question closed
        /// `.done` or `.cancelled` must still show up here). Deliberately a
        /// plain field here rather than something `isEmpty` accounts for
        /// below — the per-conversation items pane (`ItemsListView`/
        /// `MacItemsPane`) shares this same `Sections` type but never
        /// reads this field, and its own emptiness check must stay exactly
        /// as it was.
        public var decided: [TrackerItem] = []
        public init() {}
        /// The store's items index's sections, as they are.
        init(_ indexed: ItemsIndexSections) {
            needsYou = indexed.needsYou; tasks = indexed.tasks; decisions = indexed.decisions
            done = indexed.done; decided = indexed.decided
        }
        public var isEmpty: Bool { needsYou.isEmpty && tasks.isEmpty && decisions.isEmpty && done.isEmpty }
    }

    /// A local "create" outbox row that hasn't landed on the server yet
    /// (fix wave, item C) — without this, an offline/in-flight create is
    /// invisible: the create sheet dismisses and the row lives only in
    /// `item_outbox` until the drain succeeds, with no on-screen trace in
    /// the meantime.
    public struct PendingItem: Equatable, Identifiable, Sendable {
        public let id: String
        public let kind: ItemKind
        public let title: String
        public let attempts: Int
        public let lastError: String?
        /// The journal refused this create (`lastError` says why): it is
        /// kept, not retried, until the user sends it again or discards it.
        public let isRefused: Bool
        public init(id: String, kind: ItemKind, title: String, attempts: Int, lastError: String?, isRefused: Bool = false) {
            self.id = id; self.kind = kind; self.title = title; self.attempts = attempts; self.lastError = lastError
            self.isRefused = isRefused
        }
    }

    /// Matches `ItemsSync.CreatePayload`'s JSON shape (kind/title/body/
    /// convoID/attachments) — a private type there, so this decodes the
    /// same wire shape independently rather than reaching across files for
    /// a `private` type. Only the fields this VM actually surfaces are
    /// declared; unknown/absent extra keys are ignored by `Decodable`.
    private struct PendingCreatePayload: Decodable { var kind: String; var title: String; var convoID: String }

    /// The home conversation, or `nil` for the app-wide Decisions instance
    /// (spec §1): `nil` starts `scope` at `.all`, disables `create` (no
    /// conversation to file into) and leaves `needsYouCount` at zero.
    public let convoID: String?
    public var scope: ItemsScope { didSet { if scope != oldValue { resubscribe() } } }
    public private(set) var sections = Sections()
    /// Whether the store has delivered anything yet.
    @ObservationIgnored private var hasPublished = false
    /// Called once, when the first rows from the store are published.
    /// The app's launch timings read it.
    @ObservationIgnored public var onFirstPublish: (@MainActor () -> Void)?
    /// Items in THIS conversation awaiting the user — the toolbar badge.
    /// Scoped to `convoID` regardless of the panel's current `scope`, so
    /// switching the list to "All" doesn't inflate the chat's badge.
    public private(set) var needsYouCount = 0
    /// Every open item awaiting the user across ALL conversations, newest
    /// `updatedAt` first. Backs the Decisions list and the tab / nav badge
    /// (spec §1, §2), so only the app-wide instance (`convoID == nil`)
    /// fills it, from the same `.all` emission as its sections; a
    /// conversation's own pane leaves it empty. One `.all` observation, not
    /// two: each re-reads every item ever synced after every item write.
    ///
    /// Notices the user has tapped "Seen" on (`markSeen`) drop out at once,
    /// ahead of the journal closing them, so the list and badge never
    /// wait on the network — or on reconnecting, when offline.
    public private(set) var awaitingYou: [TrackerItem] = []
    /// `awaitingYou.count` and `awaitingYou`'s distinct origin
    /// conversations (what the shells key their origin-label fetch on).
    /// Both are read in the shells' root body, so each is its own stored
    /// property, written only when its value changes: `awaitingYou`
    /// changes whenever any awaiting item is touched, these two far less
    /// often — so a touched item no longer re-evaluates the whole window.
    public private(set) var awaitingYouCount = 0
    /// The app icon and Dock badge: the For you count, or `nil` until the
    /// store has been read. A launch starts at zero before that, and writing
    /// that zero would clear a badge a push set while the app was closed.
    public var appBadgeCount: Int? { hasReadAwaiting ? awaitingYouCount : nil }
    private var hasReadAwaiting = false
    public private(set) var awaitingOriginConvoIDs: Set<String> = []
    /// The store's latest awaiting list, before `tapsInFlight` is hidden.
    private var awaitingSource: [TrackerItem] = []
    /// Rows answered from For you ("Seen" on a notice, Approve or Decline
    /// on a consent ask) whose tap is queued or on its way, with the tap's
    /// outbox id. Each leaves as soon as the store stops reporting the item
    /// as awaiting the user, or the journal refuses the tap.
    private var tapsInFlight: [String: String] = [:]
    /// Watches each in-flight tap's outbox row until it is posted or
    /// refused.
    private var tapWatches: [String: Task<Void, Never>] = [:]
    /// Items whose answer tap is waiting in the outbox, read from the
    /// outbox itself. `tapsInFlight` lives only as long as this object, so
    /// after the app is closed and opened again this is what keeps a row
    /// that was already answered from being offered a second time.
    private var queuedTapItemIDs: Set<String> = []
    private var queuedTapsTask: Task<Void, Never>?
    /// Ranks staged by drag reorders the journal hasn't confirmed yet,
    /// laid over every store emission until it does — the store still
    /// holds the pre-move rank, so without this a write landing mid-flight
    /// (or a sort that started before the drag) snaps the task back.
    private var stagedRanks: [String: Double] = [:]
    public private(set) var isSupported = true
    public private(set) var isRefreshing = false
    /// Creates still sitting in the local outbox, not yet confirmed by the
    /// server — filtered to `convoID` when `scope` is `.convo`, unfiltered
    /// when `scope` is `.all` (`scope` is always either `.convo(convoID)`
    /// or `.all` — see `ItemsListView`'s scope picker).
    public private(set) var pendingCreates: [PendingItem] = []
    public var error: String?

    /// Every locally-known closed question, decision or notice, ordered by the user's
    /// own last input on each, newest first (`TrackerItem.closedSortDate`)
    /// — the For you list's Closed tab. Deliberately
    /// a top-level property, not folded into `sections`: it tracks the
    /// `.all`-scope stream the app-wide Decisions instance subscribes to
    /// (like `awaitingYou`), while the per-conversation items pane's own
    /// `ItemsPanelViewModel` never populates it — see `resubscribe()`.
    ///
    /// This is ENTIRELY a local derivation: the general `.all`-scope sync
    /// (`ItemsSync.refresh`) already fetches with no `state` filter, so the
    /// local `item` table mirrors every closed item this device has ever
    /// seen, same as any other item. There is deliberately no separate
    /// server backfill for this section — one was tried and reverted
    /// (review, 2026-09-29): it mostly re-fetched rows already local (the
    /// journal has no `kind` filter for `state=closed` either, so most of
    /// a page was closed TASKS this section doesn't even show), left a
    /// "Show more" that could spin and reveal nothing once local data ran
    /// out, and surfaced a network-error alert under an otherwise-complete
    /// list when offline.
    public private(set) var decided: [TrackerItem] = []
    /// `decided`'s distinct origin conversation ids, recomputed once per
    /// store emission (not once per SwiftUI render) — feeds the host
    /// shells' `originConvoIDs` label-fetch `.task(id:)` without handing it
    /// every individual decided item (review, 2026-09-29): `decided` is
    /// unbounded (every closed item ever), while the number of DISTINCT
    /// conversations they came from grows far more slowly.
    public private(set) var decidedOriginConvoIDs: Set<String> = []
    /// How many of `decided`, from the front, the view currently shows —
    /// grows via `showMoreDecided()` and is otherwise re-derived from
    /// `desiredDecidedVisibleCount` on every store emission, so an
    /// unrelated item changing elsewhere never resets how far the user has
    /// already expanded the section.
    public private(set) var decidedVisibleCount = 0
    /// Whether there's more of `decided` beyond the current window — purely
    /// local (see `decided`'s doc comment): there is no server page beyond
    /// what's already synced to reach for.
    public var hasMoreDecided: Bool { decidedVisibleCount < decided.count }
    /// Which For you tab is showing. The hosts map `decided` into rows
    /// only while it is `.closed`, so the open list never pays for it.
    public var forYouTab: ForYouTab = .open
    /// The spare-allowance backlog — the For you list's Spare allowance
    /// tab: heavy, non-urgent tasks the Coordinator starts on a box whose
    /// weekly limit is about to reset with room left. Open tasks labelled
    /// `spare-allowance`, in the task list's own order, next first; one
    /// already started also carries `dispatched`. Filled by the app-wide
    /// instance only, like `awaitingYou`.
    public private(set) var spareAllowance: [TrackerItem] = []
    /// The task list `spareAllowance` was last filtered from. On the items
    /// index path an untouched list is the very array delivered last time,
    /// so comparing with it costs nothing and skips the filter.
    @ObservationIgnored private var spareAllowanceSource: [TrackerItem] = []
    /// The For you search field's text, shared by both tabs (a switch
    /// keeps it) and by every host of the list. The hosts filter.
    public var forYouQuery: String = ""

    private let store: any ItemsStoreReading
    private let api: any ItemsProviding
    /// Signs the taps that need an approval key. Set by the app.
    public var approvalSigner: ApprovalSigner?
    /// The chat asks still waiting on the user, where Approve on a chat
    /// ask aimed at a protected box finds the message it signs over. Set
    /// by the app; without it such an Approve sends the user to the card.
    public var chatAsks: (any AgentChatPendingReading)?
    private let sync: any ItemsSyncing
    private var itemsTask: Task<Void, Never>?
    private var pendingCreatesTask: Task<Void, Never>?
    private var supportedTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    /// The user's actual intent for how many `decided` rows to show —
    /// grown by `showMoreDecided()`; `decidedVisibleCount` is always
    /// `min(desiredDecidedVisibleCount, decided.count)`, recomputed
    /// whenever either changes.
    private var desiredDecidedVisibleCount = 0
    /// Where store emissions publish through, if anywhere (the Mac window
    /// passes the shared gate); `nil` publishes each one as it lands.
    private let gate: LiveUpdateGate?
    /// Bumped on every resubscribe and stop, so an emission parked in the
    /// gate from an old scope or a stopped observation never lands.
    private var publishGeneration = 0

    public init(convoID: String?, store: any ItemsStoreReading, api: any ItemsProviding, sync: any ItemsSyncing,
                gate: LiveUpdateGate? = nil) {
        self.convoID = convoID
        self.scope = convoID.map { .convo($0) } ?? .all
        self.store = store; self.api = api; self.sync = sync
        self.gate = gate
    }

    /// Sections rule (spec *Panel content*): `needsYou` = `needsUser` (any
    /// kind) sorted `updatedAt` desc — an item can appear here AND in
    /// `tasks`. `tasks` = kind task, open, sorted rank/num. `decisions` =
    /// kind decision, open, `createdAt` desc. `done` = closed, `closedAt`
    /// desc, capped 200.
    ///
    /// The store's items index applies the same rule as items change.
    ///
    /// Off the main actor, like the index's first read: at launch the
    /// store's queue is busy and this must not hold up a frame.
    private nonisolated static func readNeedsUser(from store: any ItemsStoreReading) async -> [TrackerItem]? {
        (try? store.needsUserItems()) ?? nil
    }

    private nonisolated static func applying(_ ranks: [String: Double], to tasks: [TrackerItem]) -> [TrackerItem] {
        tasks.map { task in ranks[task.id].map { task.with(rank: $0) } ?? task }
            .sorted { ($0.rank, $0.num) < ($1.rank, $1.num) }
    }

    /// The same rule as the store's items index (`ItemsIndexSections`),
    /// which `ItemsIndexSectionsTests` holds to this.
    public nonisolated static func sections(from items: [TrackerItem]) -> Sections {
        var s = Sections()
        s.needsYou = items.filter(\.needsUser).sorted { $0.updatedAt > $1.updatedAt }
        s.tasks = items.filter { $0.kind == .task && $0.state == .open }.sorted { ($0.rank, $0.num) < ($1.rank, $1.num) }
        s.decisions = items.filter { $0.kind == .decision && $0.state == .open }.sorted { $0.createdAt > $1.createdAt }
        s.done = Array(items.filter { $0.state == .closed }.sorted { ($0.closedAt ?? .distantPast) > ($1.closedAt ?? .distantPast) }.prefix(200))
        s.decided = items.filter(isDecided).sorted { a, b in
            let l = a.closedSortDate; let r = b.closedSortDate
            return l == r ? a.num > b.num : l > r
        }
        return s
    }

    /// Whether a closed item belongs in the For you list's Closed
    /// tab: any closed question or decision, WHATEVER its resolution.
    /// Never a task. Deliberately not filtered by resolution (review,
    /// 2026-09-29, reverting an earlier `.answered`/`.decided`/`.reversed`/
    /// `.cancelled` allowlist): the journal does not enforce kind/resolution
    /// pairing, so a question closed `.done` or `.cancelled` (an agent
    /// abandoning it rather than answering it) is still a real, closed
    /// question that must stay findable here — the section's job is "this
    /// question/decision is no longer open", not "and it resolved a
    /// particular way". `ItemGlyph.closedCaption` shows whatever
    /// resolution the item actually carries.
    ///
    /// A closed notice counts too. Nothing about it was decided, but its
    /// "Seen" tap is the user saying they have read it, and they sometimes
    /// want to find it again: without this it left For you for good.
    ///
    /// So does an open one the user has answered (`isDoneForUser`): it
    /// sorts by their answer, so what they just tapped is at the top
    /// straight away rather than once its agent gets round to closing it.
    public nonisolated static func isDecided(_ item: TrackerItem) -> Bool {
        item.isDoneForUser
    }

    /// The Decided section's default visible row count: the latest
    /// `latest` closed items. It was "the last 14 days or
    /// the latest 20" while the tracker was small; at about 300 closed
    /// items a day, 14 days was about 3,000 rows, each rebuilt and
    /// re-diffed on every item change. `decided` must already be in its
    /// display order.
    public static func defaultDecidedWindow(_ decided: [TrackerItem], latest: Int = 50) -> Int {
        min(latest, decided.count)
    }

    /// Monotonic token identifying the current observation run; bumped by
    /// every `start()`. This VM is shared per-room across surfaces (e.g.
    /// the Mac pane VM survives while the pane is closed, per this file's
    /// own doc comments), and SwiftUI can run a successor view's
    /// `.task`/`start()` before a predecessor's `onDisappear` — the same
    /// remount hazard `ChatViewModel`/`SubChatStripViewModel` guard
    /// against. Hosts record the generation after their `start()` and pass
    /// it to `stop(ifGeneration:)` so a stale surface's teardown can never
    /// cancel a successor's fresh stream.
    public private(set) var observationGeneration: Int = 0

    public func start() {
        observationGeneration += 1
        stop()
        resubscribe()
        supportedTask = Task { [weak self] in
            guard let self else { return }
            let stream = await self.sync.supportedStream()
            for await v in stream {
                guard !Task.isCancelled else { return }
                if self.isSupported != v { self.isSupported = v; StallCauseRecorder.shared.note("Items.isSupported") }
            }
        }
    }

    /// Stops the observation only if `generation` still identifies the
    /// current run — a stale host's `onDisappear` (which can fire AFTER
    /// its successor's `start()`) becomes a no-op instead of killing the
    /// shared stream. Mirrors `SubChatStripViewModel.stop(ifGeneration:)`.
    public func stop(ifGeneration generation: Int) {
        guard generation == observationGeneration else { return }
        stop()
    }

    public func stop() {
        publishGeneration += 1
        itemsTask?.cancel(); itemsTask = nil
        pendingCreatesTask?.cancel(); pendingCreatesTask = nil
        queuedTapsTask?.cancel(); queuedTapsTask = nil
        supportedTask?.cancel(); supportedTask = nil
        refreshTask?.cancel(); refreshTask = nil
    }

    private func resubscribe() {
        itemsTask?.cancel()
        publishGeneration += 1
        let generation = publishGeneration
        let scope = scope
        // The app-wide list, nothing drawn yet: the rows that need the
        // user first. The index's first read decodes every item the device
        // holds, closed ones included, and For you would sit empty until
        // it returned.
        let needsYouFirst = convoID == nil && scope == .all && !hasPublished
        // The index keeps every section in order as items change and hands
        // over a value whose untouched sections are the arrays it handed
        // over last time: nothing to sort, and comparing an untouched
        // section in `publish` costs nothing. A conversation's pane gets
        // its own conversation's sections, which a write elsewhere does
        // not touch.
        itemsTask = Task { [weak self] in
            guard let store = self?.store else { return }
            // Subscribing starts the index's first read now, beside the
            // short needs-you read; what it delivers meanwhile waits in
            // the stream's buffer.
            let indexed = store.itemSectionsStream(scope: scope)
            if needsYouFirst, let first = await Self.readNeedsUser(from: store), !first.isEmpty {
                guard let self, !Task.isCancelled else { return }
                if !self.hasPublished {
                    var early = Sections()
                    early.needsYou = first
                    self.submit(early, scope: scope, generation: generation)
                }
            }
            for await sections in indexed {
                guard let self, !Task.isCancelled else { return }
                self.submit(Sections(sections), scope: scope, generation: generation)
            }
        }
        pendingCreatesTask?.cancel()
        pendingCreatesTask = Task { [weak self] in
            guard let stream = self?.store.itemOutboxCreatesStream() else { return }
            for await rows in stream {
                guard let self, !Task.isCancelled else { return }
                let pending: [PendingItem] = rows.compactMap { row in
                    guard let data = row.payloadJSON.data(using: .utf8),
                          let payload = try? JSONDecoder().decode(PendingCreatePayload.self, from: data),
                          let kind = ItemKind(rawValue: payload.kind) else { return nil }
                    if case .convo(let home) = scope, payload.convoID != home { return nil }
                    return PendingItem(id: row.localID, kind: kind, title: payload.title, attempts: row.attempts, lastError: row.lastError,
                                       isRefused: row.isRejected)
                }
                if self.pendingCreates != pending {
                    self.pendingCreates = pending
                    StallCauseRecorder.shared.note("Items.pendingCreates")
                }
            }
        }
        queuedTapsTask?.cancel(); queuedTapsTask = nil
        // Only the app-wide instance publishes `awaitingYou`.
        if convoID == nil, scope == .all {
            queuedTapsTask = Task { [weak self] in
                guard let stream = self?.store.itemOutboxQueuedTapItemIDsStream() else { return }
                for await ids in stream {
                    guard let self, !Task.isCancelled else { return }
                    guard ids != self.queuedTapItemIDs else { continue }
                    self.queuedTapItemIDs = ids
                    self.publishAwaitingYou()
                }
            }
        }
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in await self?.refresh() }
    }

    /// Publishes one store emission now, or through the gate when there is
    /// one; an emission parked there from before a resubscribe or stop is
    /// dropped when the gate opens.
    private func submit(_ sections: Sections, scope: ItemsScope, generation: Int) {
        guard let gate else {
            publish(sections, scope: scope)
            return
        }
        gate.submit(self, "items") { [weak self] in
            guard let self, self.publishGeneration == generation else { return }
            self.publish(sections, scope: scope)
        }
    }

    /// Publishes one store emission. Each property is written only when it
    /// changed: an `@Observable` write notifies its readers whether or not
    /// the value moved on some toolchains, and every notification re-runs
    /// the bodies that read it.
    private func publish(_ derived: Sections, scope: ItemsScope) {
        if !hasPublished {
            hasPublished = true
            onFirstPublish?()
        }
        var next = derived
        // Ranks staged by a drag still in flight win over the store's, also
        // for an emission that waited in the gate since before the drag.
        if !stagedRanks.isEmpty { next.tasks = Self.applying(stagedRanks, to: next.tasks) }
        if sections != next { sections = next; StallCauseRecorder.shared.note("Items.sections") }
        let count = convoID.map { home in next.needsYou.filter { $0.originConvoID == home }.count } ?? 0
        if needsYouCount != count { needsYouCount = count }
        // Only the app-wide Decisions instance (`convoID == nil`)
        // ever surfaces `decided` and `awaitingYou` — a
        // per-conversation items pane's own VM would otherwise redo
        // this work on every emission of ITS OWN stream for fields
        // nothing reads (review, 2026-09-29). Its scope stays
        // `.all`, so `needsYou` is every conversation's.
        if convoID == nil, scope == .all {
            updateDecided(next.decided)
            updateAwaiting(next.needsYou)
            if !hasReadAwaiting { hasReadAwaiting = true }
            if next.tasks != spareAllowanceSource {
                OffMainRelease.replace(&spareAllowanceSource, with: next.tasks)
                // `tasks` is already in rank order: filtering keeps it.
                let backlog = next.tasks.filter(\.isSpareAllowanceTask)
                if spareAllowance != backlog { spareAllowance = backlog }
            }
        }
    }

    private func updateAwaiting(_ awaiting: [TrackerItem]) {
        // Unchanged: nothing below would move. On the items index path an
        // untouched list is the very array delivered last time, so this
        // costs nothing rather than a pass over every awaiting item.
        guard awaiting != awaitingSource else { return }
        // A tap stops hiding its row once the store no longer has it
        // awaiting the user (the journal closed or answered it).
        let awaitingIDs = Set(awaiting.map(\.id))
        for id in tapsInFlight.keys where !awaitingIDs.contains(id) { endTap(id) }
        awaitingSource = awaiting
        publishAwaitingYou()
    }

    private func publishAwaitingYou() {
        let shown = tapsInFlight.isEmpty && queuedTapItemIDs.isEmpty ? awaitingSource
            : awaitingSource.filter { tapsInFlight[$0.id] == nil && !queuedTapItemIDs.contains($0.id) }
        if awaitingYou != shown { awaitingYou = shown; StallCauseRecorder.shared.note("Items.awaitingYou") }
        // Explicit: an `@Observable` setter only skips an equal write on
        // newer toolchains (Swift 6.3 here; CI's still notifies).
        if awaitingYouCount != awaitingYou.count { awaitingYouCount = awaitingYou.count }
        let origins = Set(awaitingYou.map(\.originConvoID))
        if awaitingOriginConvoIDs != origins { awaitingOriginConvoIDs = origins }
    }

    /// The For you row's "Seen" button and swipe action: answers the
    /// notice with its one action, the same offline-safe outbox write as
    /// tapping the button in the item's thread
    /// (`ItemDetailViewModel.chooseAction`) — the journal closes the
    /// notice as done when the tap lands. The row leaves `awaitingYou` at
    /// once. Ignored for anything that is not an open notice offering
    /// "Seen", and for a second tap while the first is on its way.
    public func markSeen(_ itemID: String) async {
        guard let item = awaitingSource.first(where: { $0.id == itemID }), item.offersSeen else { return }
        await tap(item, label: TrackerItem.seenAction)
    }

    /// A consent ask's Approve, Accept or Decline under its For you row
    /// (`TrackerItem.rowConsentAnswers`): the same outbox tap as Seen,
    /// which the journal answers exactly as the request card. Ignored for a
    /// label the row does not carry, and while a tap on it is on its way.
    public func answer(_ itemID: String, label: String) async {
        guard let item = awaitingSource.first(where: { $0.id == itemID }),
              item.rowConsentAnswers.contains(label) else { return }
        await tap(item, label: label)
    }

    /// Hides the row and posts `label` as the item's action. A refused tap
    /// (most often a consent ask already answered on its card, on another
    /// device or by the Coordinator) brings the row back, once the item is
    /// refetched, and shows the journal's reason in `error`. A tap still
    /// queued (offline) keeps the row hidden while it waits.
    private func tap(_ item: TrackerItem, label: String) async {
        guard tapsInFlight[item.id] == nil, !queuedTapItemIDs.contains(item.id) else { return }
        let localID = UUID().uuidString
        tapsInFlight[item.id] = localID
        // A tap that needs a signature (Approve on an ask aimed at a
        // protected box) is confirmed and sent at once; the row stays on
        // screen behind the confirm sheet until the journal has taken it.
        switch await StepUpTap.send(item: item, comment: nil, label: label, chatAsks: chatAsks, api: api, sync: sync, signer: approvalSigner) {
        case .unsigned: break
        case .sent, .cancelled:
            endTap(item.id)
            publishAwaitingYou()
            return
        case .failed(let message):
            endTap(item.id)
            publishAwaitingYou()
            error = message
            return
        }
        publishAwaitingYou()
        // An approval is posted now or not at all: with no connection it
        // comes straight back with the reason, and the row with it.
        switch await sync.sendTap(itemID: item.id, localID: localID, label: label, replyTo: nil) {
        case .queued:
            break
        case .sent:
            // Posted and stored: the list now shows the item as the
            // journal has it.
            if tapsInFlight[item.id] == localID {
                endTap(item.id)
                publishAwaitingYou()
            }
            return
        case .notSent(let reason):
            if tapsInFlight[item.id] == localID {
                endTap(item.id)
                publishAwaitingYou()
            }
            error = reason
            return
        }
        // Answered or refused already (the drain usually posts it before
        // the enqueue returns)? Only a row still queued needs watching.
        guard tapsInFlight[item.id] == localID else { return }
        let row = (try? store.itemOutboxRows(itemID: item.id))?.first { $0.localID == localID }
        if let row, row.isRejected {
            await refused(itemID: item.id, localID: localID, reason: row.lastError)
        } else if row != nil {
            watchTap(itemID: item.id, localID: localID)
        } else if (try? store.item(id: item.id))??.needsUser == true {
            // Neither queued nor answered: a posted tap's item is stored
            // with the journal's answer in the same write that drops its
            // row, so the tap never reached the outbox (stopped, or the
            // local write failed). Bring the row back rather than hide it.
            endTap(item.id)
            publishAwaitingYou()
            error = "Couldn't send that answer. Try again."
        }
    }

    /// Follows a queued tap's outbox row until it leaves (posted: the row
    /// stays hidden until the store has the item answered) or is refused.
    private func watchTap(itemID: String, localID: String) {
        tapWatches[itemID]?.cancel()
        tapWatches[itemID] = Task { [weak self] in
            guard let stream = self?.store.itemOutboxStream(itemID: itemID) else { return }
            for await rows in stream {
                guard let self, !Task.isCancelled, self.tapsInFlight[itemID] == localID else { return }
                guard let row = rows.first(where: { $0.localID == localID }) else { return }
                if row.isRejected {
                    await self.refused(itemID: itemID, localID: localID, reason: row.lastError)
                    return
                }
            }
        }
    }

    /// The journal refused the tap: refetch the item, so a row answered
    /// elsewhere drops rather than coming back stale, then stop hiding it
    /// and say why.
    private func refused(itemID: String, localID: String, reason: String?) async {
        await sync.refreshItem(id: itemID)
        // The refetch may already have ended the tap (the item no longer
        // awaits the user); the reason is shown either way.
        if tapsInFlight[itemID] == localID {
            endTap(itemID)
            publishAwaitingYou()
        }
        error = reason ?? "The journal refused this answer."
    }

    private func endTap(_ itemID: String) {
        tapsInFlight[itemID] = nil
        tapWatches.removeValue(forKey: itemID)?.cancel()
    }

    /// Retry on a create the journal refused: sends it again.
    public func retryCreate(_ id: String) async {
        await sync.retryCreate(localID: id)
    }

    /// Discard on a create that has not been made yet: it is never sent.
    public func discardCreate(_ id: String) async {
        if await sync.discardCreate(localID: id) == .failed { error = "Couldn't discard that. Try again." }
    }

    public func refresh() async {
        StallCauseRecorder.shared.note("Items.isRefreshing")
        isRefreshing = true
        defer { isRefreshing = false }
        await sync.refresh(scope: scope)
    }

    /// Recomputes `decided`/`decidedOriginConvoIDs`/`decidedVisibleCount`
    /// from a fresh store emission. `desiredDecidedVisibleCount` only ever
    /// grows — it's `max`'d against a freshly-computed
    /// `defaultDecidedWindow` on every emission (not just seeded once), so
    /// a newly-closed item arriving after this VM started with zero
    /// decided items still grows the window to show it, while an unrelated
    /// item changing elsewhere (which re-fires this same stream) never
    /// shrinks a window the user has already expanded with
    /// `showMoreDecided()`.
    private func updateDecided(_ decided: [TrackerItem]) {
        // Unchanged: the origins and the window follow from `decided`
        // alone. On the items index path that makes an emission that left
        // the Done tab alone skip the pass over every decided item.
        guard self.decided != decided else { return }
        OffMainRelease.replace(&self.decided, with: decided)
        StallCauseRecorder.shared.note("Items.decided")
        let origins = Set(decided.map(\.originConvoID))
        if decidedOriginConvoIDs != origins { decidedOriginConvoIDs = origins }
        desiredDecidedVisibleCount = max(desiredDecidedVisibleCount, Self.defaultDecidedWindow(decided))
        let visible = min(desiredDecidedVisibleCount, decided.count)
        if decidedVisibleCount != visible { decidedVisibleCount = visible }
    }

    /// The "Show more" action: grows the visible window — purely from
    /// local data (see `decided`'s doc comment for why there's no server
    /// reach beyond that).
    private static let decidedPageSize = 50
    public func showMoreDecided() {
        desiredDecidedVisibleCount += Self.decidedPageSize
        decidedVisibleCount = min(desiredDecidedVisibleCount, decided.count)
    }

    /// Drag reorder inside the Tasks section. Optimistic: the local list is
    /// reordered first, the journal is told second, and a failure restores
    /// the previous order and surfaces the error. `after`/`before` are the
    /// moved item's new neighbours (computed post-removal); a move to
    /// either end sends a `position` instead.
    public func move(itemID: String, toIndex: Int) async {
        let before = sections.tasks
        guard let from = before.firstIndex(where: { $0.id == itemID }) else { return }
        var reordered = before
        let moved = reordered.remove(at: from)
        let target = min(max(toIndex, 0), reordered.count)
        // Stage a real, ordered `rank` on the moved item — not just a
        // reordered array — so a store emission that lands while
        // `rankItem` is still in flight (an unrelated row changing status,
        // say) recomputes sections from ranks that already agree with the
        // optimistic order (via `stagedRanks`), instead of snapping back
        // to the pre-move rank.
        let optimisticRank: Double
        if reordered.isEmpty { optimisticRank = moved.rank }
        else if target == 0 { optimisticRank = reordered[0].rank - 1024 }
        else if target == reordered.count { optimisticRank = reordered[reordered.count - 1].rank + 1024 }
        else { optimisticRank = (reordered[target - 1].rank + reordered[target].rank) / 2 }
        let patchedMoved = moved.with(rank: optimisticRank)
        reordered.insert(patchedMoved, at: target)
        guard reordered.map(\.id) != before.map(\.id) else { return }
        let change: ItemRankChange
        if target == 0 { change = ItemRankChange(position: "top") }
        else if target == reordered.count - 1 { change = ItemRankChange(position: "bottom") }
        else { change = ItemRankChange(after: reordered[target - 1].id, before: reordered[target + 1].id) }
        sections.tasks = reordered
        stagedRanks[itemID] = optimisticRank
        // A later drag of the same item owns the entry from here on.
        defer { if stagedRanks[itemID] == optimisticRank { stagedRanks[itemID] = nil } }
        do {
            _ = try await api.rankItem(id: itemID, change)
            await sync.refreshItem(id: itemID)
        } catch {
            sections.tasks = before
            self.error = error.localizedDescription
        }
    }

    public func create(kind: ItemKind, title: String, body: String) async {
        guard let convoID else { error = "Open a chat's tracker to file a new item."; return }
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, t.count <= 200 else { error = "Give the item a title (up to 200 characters)."; return }
        let queued = await sync.enqueueCreate(localID: UUID().uuidString, NewItem(kind: kind, title: t, body: body, convoID: convoID))
        if !queued { error = "Couldn't file the item — try again." }
    }
}
