import Foundation
import os
import MatronModels
import MatronEvents

/// Why a `refresh(scope:)` pass could not fetch, in a form that can leave
/// the actor.
///
/// It carries the message rather than the error because the outcome travels
/// out through a `Task` value (the refresh-coalescing joiners), and `Task`'s
/// success type must be `Sendable` — `any Error` is not. The concrete error
/// stays where it was caught: in the log line next to this. What callers
/// actually need is the sentence to show the user, and `localizedDescription`
/// is what they were showing anyway.
public struct ItemsRefreshFailure: Error, LocalizedError, Equatable, Sendable {
    public let message: String
    public init(_ error: any Error) { self.message = error.localizedDescription }
    public init(message: String) { self.message = message }
    public var errorDescription: String? { message }
}

/// What a `refresh(scope:)` pass actually did.
///
/// The refresh has always swallowed its own failures — it drives a banner,
/// not a `throws` — which is right for a banner and wrong for anything that
/// reads the store afterwards and draws a conclusion from a MISS.
/// `TrackerItemLinkResolver` did exactly that, and told the user a tapped
/// `#65` "isn't on this device yet" when the truth was "you're offline".
public enum ItemsRefreshOutcome: Equatable, Sendable {
    /// The list was fetched (possibly truncated by the page cap) and the
    /// store is up to date as far as this pass got.
    case succeeded
    /// The journal has no tracker routes (404). Not a transport fault: the
    /// server answered, and `isSupported` is now false.
    case unsupported
    /// `stop()` landed mid-pass (sign-out / teardown), so the run was
    /// abandoned before writing. Nothing was fetched, but nothing failed
    /// either — and by definition nobody is left on screen to be told.
    case stopped
    /// The fetch (or a store write inside it) threw.
    case failed(ItemsRefreshFailure)
}

/// Keeps the local tracker cache fresh (spec: Apps → ItemsSync). Three
/// triggers refetch: a marker event for an item (refetch that item), a
/// panel open / explicit refresh (since-watermark list), and a reconnect
/// (same). An item outbox holds comments and creates written offline and
/// drains whenever the connection is running.
public actor ItemsSync {
    private static let logger = Logger(subsystem: "chat.matron", category: "items-sync")
    /// Pagination safety valve (fix round 1, minor #5): a runaway or
    /// looping server pagination must not spin this actor forever.
    private static let maxPages = 50
    /// How far back the one-off `backfillLastUserInput` reaches: the most
    /// recently updated closed items, which is what the Closed tab shows
    /// first. Older rows keep sorting by their close time.
    private static let lastUserInputBackfillPages = 4
    /// In-memory copy of the store's "backfill done" flag, so a refresh
    /// stops reading it once it is true.
    private var lastUserInputBackfillDone = false

    private let api: any ItemsProviding
    private let store: JournalStore
    private let markers: @Sendable () -> AsyncStream<(convoID: String, marker: ItemMarkerEvent)>
    private let connectionStates: @Sendable () -> AsyncStream<SyncConnectionState>
    /// Base delay for the outbox retry backoff (`min(60s, retryBase ×
    /// 2^attempts)`). Overridable so tests can bound the wait instead of
    /// waiting out a real multi-second backoff.
    private let retryBase: TimeInterval
    private var markerTask: Task<Void, Never>?
    private var stateTask: Task<Void, Never>?
    /// Scheduled after a retryable drain failure; cancelled by `stop()` and
    /// by any fresh drain trigger (`drainOutbox()`), since a fresh trigger
    /// supersedes whatever backoff was pending.
    private var retryTask: Task<Void, Never>?
    /// Drain re-entrancy: a `while` loop rather than a plain guard so an
    /// enqueue that lands mid-drain (e.g. `enqueueComment` firing while a
    /// reconnect drain is in flight) is never lost — it sets `drainRequested`
    /// and the running drain loops once more before releasing `draining`.
    /// Only honored when the just-finished pass was clean (see
    /// `drainOutbox`) — a same-cycle re-request during a FAILED pass does
    /// not immediately retry (that would hammer a dead network); the
    /// scheduled backoff `retryTask` (or the next external trigger) handles
    /// that instead.
    private var draining = false
    private var drainRequested = false
    /// The outbox row the drain is posting right now, `nil` between rows.
    /// Its request may already have reached the journal, so
    /// `cancelQueuedComment` refuses it rather than delete a row whose
    /// comment could land anyway.
    private var postingLocalID: String?
    /// Per-item refetch coalescing (fix round 1, minor #8): a marker event
    /// and the drain's own inline `refreshItem` after a successful comment
    /// can race for the same item id. Rather than let two concurrent GETs
    /// land their `replaceComments` out of order, a refetch already in
    /// flight for an id just notes that another pass is wanted and then
    /// AWAITS that run (Bugbot, PR #198: callers such as the detail view
    /// model take "refreshItem returned" to mean "the store now holds the
    /// server's thread", so an early return would let a stale cache pass
    /// as loaded); the in-flight run repeats once more after it finishes.
    private var inFlightRefetches: [String: Task<Void, Never>] = [:]
    private var refetchAgain: Set<String> = []
    /// Items whose last refetch failed (offline, server error), for
    /// `refreshItemSucceeded`.
    private var failedRefetches: Set<String> = []
    /// Per-SCOPE list-refresh coalescing (fix round 3). `refreshItem` has
    /// always coalesced; `refresh(scope:)` did not, so a reconnect, a panel
    /// pull-to-refresh and a tracker-link miss retry
    /// (`TrackerItemLinkResolver`) landing together each ran their own full
    /// paginated GET over the same rows. Concurrent callers now await the
    /// run already in flight for that scope.
    ///
    /// Deliberately NOT `refetchAgain`-style repeat: a joiner wants "the
    /// list, freshly fetched", not "a fetch that started strictly after I
    /// asked". The cost is a narrow window — an item created after the
    /// running pass issued its request isn't guaranteed to be in it — which
    /// the link resolver reports honestly as "not on this device yet"
    /// rather than papering over with a second full fetch per tap.
    private var inFlightRefreshes: [ItemsScope: Task<ItemsRefreshOutcome, Never>] = [:]
    public private(set) var isSupported = true
    private var supportedContinuations: [UUID: AsyncStream<Bool>.Continuation] = [:]
    /// Set by `stop()`, cleared by `start()`. Fix wave, item G: `stop()`
    /// used to just cancel the marker/state/retry `Task`s and return —
    /// anything already suspended mid-await inside `refresh`,
    /// `refreshItemOnce` or `drainOnce` (a network call in flight, most
    /// commonly) would resume once its `await` completed and go right on
    /// writing to the store, racing whatever `stop()`'s caller does next
    /// (a sign-out `wipe()`, most commonly). Every write site in those
    /// three methods re-checks this flag immediately after its await,
    /// before touching `store`.
    private var stopped = false
    /// Keeps a reconnect from re-reading the list one just read (the app's
    /// own read on return to the front, or the catch-up's), and keeps the
    /// background from reading it at all unless an item changed.
    private let listPacer: RefreshPacer
    /// Whether the socket is replaying what this device missed.
    private var catchingUp = false
    /// Tests wait on this rather than on time: a state and a marker reach
    /// the sync on separate tasks.
    var isCatchingUpForTesting: Bool { catchingUp }
    var hasDeferredChangesForTesting: Bool { listChanged }
    /// An item changed while the cache was not being kept current item by
    /// item (during a catch-up, or in the background): the list is re-read
    /// once the catch-up ends.
    private var listChanged = false
    /// The items whose markers `listChanged` stands for. An open item page
    /// refetches its thread when its id is published here
    /// (`deferredItemsRead()`): the list read writes item rows, not comments.
    private var deferredItemIDs: Set<String> = []
    /// The missions those items were on when their markers landed: an
    /// item that moved or left a mission changes that mission's counts too.
    private var deferredItemMissionIDs: Set<String> = []
    private var deferredWatchers: [UUID: AsyncStream<Set<String>>.Continuation] = [:]
    /// The copy (`updatedAt`) of each item a list read last told the open
    /// pages about. An item whose marker is replayed after that is named
    /// again only if a newer copy has arrived since.
    private var namedCopies: [String: Date] = [:]
    /// Spec 2026-09-28 missions dashboard §3.7: an item change on a mission
    /// changes that mission's `needs_you` / `open_items`, which live on the
    /// mission row. The `item` marker carries no `mission_id`, so the
    /// mission is resolved here, from the row this actor just fetched (and
    /// the row it replaced). Set by the app to `MissionsSync.refreshMission`.
    private var missionRefetcher: (@Sendable (String) async -> Void)?
    /// How often a reconnect may also run `reconcile()`; `nil` turns the
    /// reconnect trigger off (the first `.running` after `start()` always
    /// counts as due when this is set). Kept in memory, so every launch and
    /// every sign-in reconciles once.
    private let reconcileInterval: TimeInterval?
    /// Live `shared` frames for missions other people share with this user.
    /// A `mission_removed` (the share ended, or the contact was removed)
    /// runs a reconcile at once instead of waiting for the next due one.
    private let sharedMissions: (@Sendable () -> AsyncStream<SharedMissionSignal>)?
    private var sharedTask: Task<Void, Never>?
    /// When the last reconcile completed cleanly; `nil` until one has in
    /// this session.
    private var lastReconcileAt: Date?
    /// Reconcile coalescing: a trigger that lands while one runs flags
    /// `reconcileAgain` and awaits the running one, which then repeats once
    /// — the running pass may have fetched its lists before the change the
    /// new trigger reports.
    private var inFlightReconcile: Task<ItemsRefreshOutcome, Never>?
    private var reconcileAgain = false
    /// Ids `refreshItemOnce` wrote since the current reconcile started.
    /// Such a row was just served by the journal, so it is never removed by
    /// a pass whose lists may predate it.
    private var refreshedSinceReconcileStart: Set<String> = []
    /// A cached row stamped this close to (or after) the start of a
    /// reconcile is left alone: it was written by something racing the
    /// pass (a mission page's detail fetch, an outbox commit), and the
    /// lists may predate it. Generous enough to absorb clock skew between
    /// this device and the journal.
    static let reconcileRecentWindow: TimeInterval = 10 * 60
    /// The most rows one reconcile checks one by one (`GET /items/:id`) —
    /// a bound on the requests a single pass can make. Anything beyond it
    /// waits for the next pass.
    static let maxReconcileChecks = 100

    /// Items whose markers are waiting for their refetch, oldest first,
    /// each id once. A reconnect replays every marker the device missed,
    /// often several for one item; fetched one marker at a time, a new
    /// item's refetch waited behind all of them.
    private var pendingMarkerIDs: [String] = []
    private var markerDrain: Task<Void, Never>?
    /// Names the drain `markerDrain` holds, so one that `stop()` cancelled
    /// cannot clear the slot of the drain a later `start()` made.
    private var markerDrainGeneration = 0
    /// How many items' refetches run at once while markers are waiting.
    static let markerFetchWidth = 4
    /// Told how each list refresh went and how long it took. The app's
    /// launch timings read it; nothing in this actor depends on it.
    private var refreshObserver: (@Sendable (ItemsScope, ItemsRefreshOutcome, Duration) -> Void)?

    public func setRefreshObserver(_ observer: (@Sendable (ItemsScope, ItemsRefreshOutcome, Duration) -> Void)?) {
        refreshObserver = observer
    }

    public func setMissionRefetcher(_ refetcher: @escaping @Sendable (String) async -> Void) {
        missionRefetcher = refetcher
    }

    /// Fire-and-forget: this actor must not wait on a mission fetch, and
    /// `MissionsSync` coalesces repeats of the same id itself.
    private func refetchMissions(_ ids: Set<String>) {
        guard let refetcher = missionRefetcher else { return }
        for id in ids.sorted() { Task { await refetcher(id) } }
    }

    public init(api: any ItemsProviding, store: JournalStore,
                markers: @escaping @Sendable () -> AsyncStream<(convoID: String, marker: ItemMarkerEvent)>,
                connectionStates: @escaping @Sendable () -> AsyncStream<SyncConnectionState>,
                retryBase: TimeInterval = 2,
                reconcileInterval: TimeInterval? = 6 * 60 * 60,
                sharedMissions: (@Sendable () -> AsyncStream<SharedMissionSignal>)? = nil,
                listPacer: RefreshPacer = RefreshPacer(interval: .seconds(30))) {
        self.api = api; self.store = store; self.markers = markers; self.connectionStates = connectionStates
        self.listPacer = listPacer
        self.retryBase = retryBase
        self.reconcileInterval = reconcileInterval
        self.sharedMissions = sharedMissions
    }

    public func supportedStream() -> AsyncStream<Bool> {
        AsyncStream { c in
            let id = UUID()
            supportedContinuations[id] = c
            c.yield(isSupported)
            c.onTermination = { _ in Task { await self.dropSupported(id) } }
        }
    }
    private func dropSupported(_ id: UUID) { supportedContinuations.removeValue(forKey: id) }
    private func setSupported(_ v: Bool) {
        guard v != isSupported else { return }
        isSupported = v
        for c in supportedContinuations.values { c.yield(v) }
    }

    public func start() {
        stopped = false
        guard markerTask == nil else { return }
        let markers = markers()
        markerTask = Task { [weak self] in
            for await (_, marker) in markers {
                guard let self else { return }
                await self.noteMarker(marker)
            }
        }
        let states = connectionStates()
        stateTask = Task { [weak self] in
            for await state in states {
                guard let self else { return }
                switch state {
                case .catchingUp:
                    // The socket is up, so the journal is reachable: fetch
                    // the list now, in one request, rather than once the
                    // replay of everything this device missed has ended.
                    // The For you list is then current while the rest of
                    // the catch-up is still arriving. Skipped when the list
                    // was read moments ago (the app reads it itself on
                    // return to the front) or the app is in the background.
                    await self.beginCatchUp()
                case .running:
                    // No `setSupported(true)` here: publishing "supported"
                    // before the probe would flash true→false for an old
                    // journal that 404s on GET /items. `refresh` publishes
                    // the real result once it knows it.
                    await self.endCatchUp()
                    await self.drainOutbox()
                    if self.listPacer.isAppActive, await self.reconcileDue() { await self.reconcile() }
                case .connecting, .offline:
                    await self.leaveCatchUp()
                }
            }
        }
        if let sharedMissions {
            let signals = sharedMissions()
            sharedTask = Task { [weak self] in
                for await signal in signals where signal.event == SharedMissionSignal.missionRemoved {
                    guard let self else { return }
                    await self.reconcile()
                }
            }
        }
        // No eager `Task { await drainOutbox() }` here (fix round 1, minor
        // #6): the connection state stream always replays `.running` once
        // caught up, even on a cold start, and that already drains — a
        // second, unordered kick here only invited a race with the first
        // `enqueueComment` (see the fix-round-1 report for the bug that
        // race caused).
    }

    /// `async` (fix wave, item G): cancelling the marker/state/retry
    /// `Task`s alone let a suspended in-flight refresh/refetch/drain resume
    /// after this returned and write to the store — a race with whatever
    /// the caller does next (typically a sign-out wipe). Awaiting each
    /// task's `.value` after cancelling it means `stop()` genuinely doesn't
    /// return until nothing more will happen; combined with the `stopped`
    /// checks inside `refresh`/`refreshItemOnce`/`drainOnce`, a suspended
    /// await that resumes with cancellation still pending bails out before
    /// touching the store instead of completing the write. Both app hosts'
    /// `AppDependencies` teardowns already call this with `await`, and
    /// `ItemsSyncing` (the protocol VMs depend on) doesn't expose `stop` at
    /// all, so this is source-compatible.
    ///
    /// This used to stop only the marker/state/
    /// retry tasks — any `refresh(scope:)` suspended inside `listItems`
    /// (an `inFlightRefreshes` entry) was left running. `stopped` alone
    /// didn't protect it: `refreshOnce`'s guard fires on RESUME, and if a
    /// caller called `start()` (which resets `stopped = false`) before that
    /// resume happened, the guard read `stopped` as false again and wrote
    /// pre-stop data into a session that had already moved on. Now `stop()`
    /// cancels every in-flight refresh AND awaits it before returning, so
    /// `start()` can never run until the old task has already taken its
    /// `Task.isCancelled` exit in `refreshOnce` and deregistered itself.
    ///
    /// Fix round 8: every CAPTURED task's own entry is gone by the time
    /// this returns (self-deregistration, no wipe needed), but the map as
    /// a whole is not guaranteed empty — a `start()` + `refresh(scope:)`
    /// racing this method's own suspension can legitimately register a
    /// brand-new task for some scope while this is still awaiting
    /// something else, and that entry must survive. See the removed-wipe
    /// comment below.
    public func stop() async {
        stopped = true
        let mt = markerTask; let st = stateTask; let rt = retryTask; let sh = sharedTask
        let md = markerDrain
        markerTask = nil; stateTask = nil; retryTask = nil; sharedTask = nil; markerDrain = nil
        pendingMarkerIDs.removeAll()
        mt?.cancel(); st?.cancel(); rt?.cancel(); sh?.cancel(); md?.cancel()
        let refreshes = Array(inFlightRefreshes.values)
        for task in refreshes { task.cancel() }
        let reconciling = inFlightReconcile
        reconciling?.cancel()
        // The next session (a sign-in after this sign-out) reconciles on
        // its first connect.
        lastReconcileAt = nil
        await mt?.value; await st?.value; await rt?.value; await sh?.value; await md?.value
        for task in refreshes { _ = await task.value }
        _ = await reconciling?.value
        // No blanket `inFlightRefreshes = [:]` here: every refresh task deregisters ITSELF (see `refresh(scope:)`)
        // with no suspension before returning, so by the time its `.value`
        // above has resumed, its own entry is already gone — the wipe was
        // redundant for the tasks this method captured and awaited. It was
        // actively harmful for anything else: if a `start()` + `refresh()`
        // ran while this method was suspended on `await task.value` (an
        // unstructured await releases the actor, so that interleaving is
        // real), the new task registers a NEW entry under the same scope
        // key — and the blanket wipe that used to sit here would have
        // deleted that live, still-running registration out from under
        // it, leaving it to orphan itself unregistered and letting a
        // later caller spawn a duplicate fetch instead of joining it.
    }

    /// Runs a list refresh and REPORTS what happened. This used to swallow every outcome: it drives a banner and an
    /// `isSupported` flag, so nothing needed a return value — until
    /// `TrackerItemLinkResolver` started using "refreshed, still missing"
    /// to tell the user an item "isn't on this device yet". Offline, that
    /// sentence was a lie: the fetch never happened. Callers that only want
    /// the side effects can still ignore the result.
    ///
    /// Joiners of a coalesced run get the SAME outcome as the owner — the
    /// value comes out of the one shared `Task`, so two taps racing a
    /// single fetch can't disagree about whether it worked.
    @discardableResult
    public func refresh(scope: ItemsScope) async -> ItemsRefreshOutcome {
        if let running = inFlightRefreshes[scope] {
            return await running.value
        }
        // `run` is captured by the task body it creates: the closure only runs after this initializer returns,
        // so `run` is always set by the time the self-deregistration below
        // reads it. That identity check — not just "is *a* task registered
        // for this scope" — is what makes deregistration safe against
        // `stop()` racing a `start()` + `refresh()`: if `stop()` cancelled
        // and is awaiting THIS task while a new `refresh(scope:)` call
        // registers a fresh task under the same scope key, this task must
        // not delete that newer registration on its way out.
        var run: Task<ItemsRefreshOutcome, Never>!
        run = Task { [self] in
            let started = ContinuousClock.now
            let outcome = await refreshOnce(scope: scope)
            refreshObserver?(scope, outcome, ContinuousClock.now - started)
            // Deregistered here, with no suspension between the last line
            // of the run and the removal — same discipline as
            // `refreshItem`, so a joiner can never await a task that has
            // already finished AND deregistered. Only clear the slot if it
            // still holds THIS task; if it now holds a different (newer)
            // task, leave it alone.
            if inFlightRefreshes[scope] == run {
                inFlightRefreshes[scope] = nil
            }
            return outcome
        }
        inFlightRefreshes[scope] = run
        return await run.value
    }

    /// Once per device: refetches the most recently updated closed items
    /// so the rows cached before `last_user_input_at` existed carry it. A
    /// since-watermark refresh never re-delivers them (nothing about them
    /// changed), and without it the Closed tab would order only items
    /// touched after the update by the user's input. Runs only once a
    /// refresh has seen the field, so a journal that predates it costs no
    /// request. Best effort: once the field has been seen the refetch is
    /// recorded as owed, so a failed or interrupted attempt is retried by
    /// the next `.all` refresh even if that one returns no row carrying
    /// the field (review, PR 343).
    private func backfillLastUserInput(journalSendsIt: Bool) async {
        guard !lastUserInputBackfillDone else { return }
        guard let state = try? store.itemsLastUserInputBackfilled() as Bool?? else { return }
        switch state {
        case true?:
            lastUserInputBackfillDone = true
            return
        case false?:
            break
        case nil:
            guard journalSendsIt else { return }
            try? store.setItemsLastUserInputBackfilled(false)
        }
        var query = ItemsListQuery()
        query.limit = 500
        query.sort = .updated
        query.state = .closed
        do {
            for _ in 0..<Self.lastUserInputBackfillPages {
                let page = try await api.listItems(query)
                guard !stopped, !Task.isCancelled else { return }
                try store.upsertItems(page.items)
                guard let cursor = page.nextCursor else { break }
                query.cursor = cursor
            }
            try store.setItemsLastUserInputBackfilled(true)
            lastUserInputBackfillDone = true
        } catch {
            Self.logger.warning("last_user_input_at backfill failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func refreshOnce(scope: ItemsScope) async -> ItemsRefreshOutcome {
        var query = ItemsListQuery()
        query.limit = 500
        query.sort = .updated
        if case .convo(let id) = scope { query.convoID = id }
        if let mark = try? store.itemsWatermark(scope: scope) { query.since = mark.addingTimeInterval(-1) }
        // Newest `updated_at` across every page actually fetched this run.
        // Persisted as the new watermark ONLY if the whole loop completes
        // without throwing AND without truncating (see `truncated` below)
        // — advancing it on a partial run would let a later refresh
        // believe it already has data it never actually fetched,
        // permanently skipping the gap.
        var newestSeen: Date?
        var seenCursors: Set<String> = []
        var pageCount = 0
        // Set by either bail-out branch below (fix round 2, IMPORTANT #2):
        // both the repeated-cursor guard and the page cap fall out through
        // the ordinary "no more cursor" path, which — before this flag —
        // still looked like a complete run to the watermark-advance check
        // that follows the loop, silently reopening the DESC-ordered older
        // tail as permanently skipped.
        var truncated = false
        // Whether this journal sends `last_user_input_at` at all — the
        // cue for the one-off backfill below.
        var sawLastUserInput = false
        // The items this read brought a newer copy of.
        var newer: Set<String> = []
        do {
            repeat {
                let page = try await api.listItems(query)
                // `Task.isCancelled` alongside `stopped` (fix round 7): a
                // task `stop()` cancelled is checked on its OWN
                // cancellation flag, which stays true forever for that
                // task even if a subsequent `start()` resets the shared
                // `stopped` var before this resumes.
                guard !stopped, !Task.isCancelled else { return .stopped }
                newer.formUnion(try store.upsertItems(page.items))
                for i in page.items where newestSeen == nil || i.updatedAt > newestSeen! { newestSeen = i.updatedAt }
                if !sawLastUserInput { sawLastUserInput = page.items.contains { $0.lastUserInputAt != nil } }
                pageCount += 1
                if let cursor = page.nextCursor, seenCursors.contains(cursor) {
                    Self.logger.error("refresh(\(String(describing: scope), privacy: .public)): nextCursor repeated (\(cursor, privacy: .public)) — stopping pagination")
                    truncated = true
                    query.cursor = nil
                } else if pageCount >= Self.maxPages {
                    if page.nextCursor != nil {
                        Self.logger.error("refresh(\(String(describing: scope), privacy: .public)): hit \(Self.maxPages, privacy: .public)-page cap — stopping pagination")
                        truncated = true
                    }
                    query.cursor = nil
                } else {
                    if let cursor = page.nextCursor { seenCursors.insert(cursor) }
                    query.cursor = page.nextCursor
                }
            } while query.cursor != nil
            if let newestSeen, !truncated {
                do {
                    try store.setItemsWatermark(newestSeen, scope: scope)
                } catch {
                    Self.logger.error("setItemsWatermark failed for \(String(describing: scope), privacy: .public): \(error.localizedDescription, privacy: .public)")
                }
            }
            if scope == .all { await backfillLastUserInput(journalSendsIt: sawLastUserInput) }
            guard !stopped, !Task.isCancelled else { return .stopped }
            setSupported(true)
            // A list read brings item rows, not their threads. An item
            // page that is open refetches its thread now, rather than when
            // the replay reaches the item's marker: the read at the start
            // of a catch-up, or on return to the front, is how the page on
            // screen gets ahead of everything else this device missed.
            if scope == .all, !newer.isEmpty {
                for id in newer { namedCopies[id] = (try? store.item(id: id))?.updatedAt }
                for watcher in deferredWatchers.values { watcher.yield(newer) }
            }
            // A successful refresh is also what proves the tracker routes
            // exist, which is what unblocks a `.paused` drain (fix round 3,
            // Bugbot finding on PR #185 ~156): `drainOnce` gates on
            // `isSupported`, but until now nothing re-kicked the drain
            // after `isSupported` flipped true outside of `.running` or a
            // fresh enqueue — a 404-probe-then-recovery (or an
            // auth-pause-then-refresh) could leave rows queued
            // indefinitely, waiting for a reconnect or another enqueue that
            // might not come. `drainOutbox()` is re-entrancy-safe (the
            // `draining` guard), so calling it here unconditionally is
            // cheap when there's nothing to do.
            if let pending = try? store.itemOutboxPending(), !pending.isEmpty {
                await drainOutbox()
            }
            return .succeeded
        } catch JournalAPIError.notFound {
            setSupported(false)
            return .unsupported
        } catch {
            Self.logger.warning("refresh failed: \(error.localizedDescription, privacy: .public)")
            return .failed(ItemsRefreshFailure(error))
        }
    }

    /// Whether a reconnect should also reconcile: never with no interval,
    /// always for the first connect of a session, then once per interval.
    func reconcileDue(now: Date = Date()) -> Bool {
        guard let reconcileInterval, !stopped else { return false }
        guard let last = lastReconcileAt else { return true }
        return now.timeIntervalSince(last) >= reconcileInterval
    }

    /// Removes cached items the journal no longer serves to this user —
    /// above all the items of a mission another person shared, once that
    /// share ends or the contact is removed. The since-watermark refresh
    /// only ever adds and updates rows, so without this they would stay on
    /// the device for good.
    ///
    /// Reads the complete lists (`GET /items` and `GET /items?scope=shared`,
    /// every page, no watermark). A cached row in neither list is only a
    /// CANDIDATE: it is fetched on its own, and removed only when the
    /// journal answers 404 for it — which keeps a row that merely moved
    /// between pages while the lists were read (they page by `updated_at`,
    /// and an item updated mid-pass can slip past the cursor). Nothing is
    /// removed when either list fails, comes back truncated, or the pass is
    /// stopped; a row with an outbox entry, one refreshed during the pass,
    /// and one stamped close to the pass's start are always kept.
    @discardableResult
    public func reconcile() async -> ItemsRefreshOutcome {
        if let running = inFlightReconcile {
            reconcileAgain = true
            return await running.value
        }
        var run: Task<ItemsRefreshOutcome, Never>!
        run = Task { [self] in
            var outcome = await reconcileOnce()
            while reconcileAgain, outcome != .stopped {
                reconcileAgain = false
                outcome = await reconcileOnce()
            }
            reconcileAgain = false
            if inFlightReconcile == run { inFlightReconcile = nil }
            return outcome
        }
        inFlightReconcile = run
        return await run.value
    }

    /// Every id a complete list holds, or `nil` when the list was cut
    /// short (a repeated cursor or the page cap): a partial list is never
    /// grounds to remove anything. Rows of the user's own list are written
    /// as they arrive, exactly as a refresh writes them; the shared list
    /// only answers "still readable", since this pass must not add other
    /// people's items to the tracker.
    private func completeListIDs(shared: Bool) async throws -> Set<String>? {
        var query = ItemsListQuery()
        query.limit = 500
        query.sort = .updated
        query.shared = shared
        var ids: Set<String> = []
        var seenCursors: Set<String> = []
        for _ in 0..<Self.maxPages {
            let page = try await api.listItems(query)
            try Task.checkCancellation()
            guard !stopped else { throw CancellationError() }
            if !shared { try store.upsertItems(page.items) }
            ids.formUnion(page.items.map(\.id))
            guard let cursor = page.nextCursor else { return ids }
            guard seenCursors.insert(cursor).inserted else {
                Self.logger.error("reconcile: nextCursor repeated (\(cursor, privacy: .public)) — not removing anything")
                return nil
            }
            query.cursor = cursor
        }
        Self.logger.error("reconcile: hit \(Self.maxPages, privacy: .public)-page cap — not removing anything")
        return nil
    }

    private func reconcileOnce() async -> ItemsRefreshOutcome {
        guard !stopped, !Task.isCancelled else { return .stopped }
        guard isSupported else { return .unsupported }
        let startedAt = Date()
        refreshedSinceReconcileStart.removeAll()
        do {
            guard let own = try await completeListIDs(shared: false),
                  let shared = try await completeListIDs(shared: true) else {
                return .failed(ItemsRefreshFailure(message: "The item list was incomplete."))
            }
            let cached = try store.itemUpdatedAts()
            let pending = try store.itemOutboxItemIDs()
            let recent = startedAt.addingTimeInterval(-Self.reconcileRecentWindow)
            var candidates = cached
                .filter { id, stamp in !own.contains(id) && !shared.contains(id) && !pending.contains(id) && stamp < recent }
                .map(\.key).sorted()
            if candidates.count > Self.maxReconcileChecks {
                Self.logger.notice("reconcile: \(candidates.count, privacy: .public) candidates, checking the first \(Self.maxReconcileChecks, privacy: .public)")
                candidates = Array(candidates.prefix(Self.maxReconcileChecks))
            }
            var gone: [String] = []
            var checkFailure: (any Error)?
            for id in candidates {
                do {
                    let r = try await api.item(id: id)
                    guard !stopped, !Task.isCancelled else { return .stopped }
                    try store.upsertItems([r.item])
                    try store.replaceComments(itemID: id, r.comments)
                } catch JournalAPIError.notFound {
                    gone.append(id)
                } catch {
                    // Offline or failing: stop asking. What was already
                    // answered 404 is still definitely gone.
                    checkFailure = error
                    break
                }
            }
            guard !stopped, !Task.isCancelled else { return .stopped }
            let doomed = gone.filter { !refreshedSinceReconcileStart.contains($0) }
            let removed = try store.deleteItems(ids: doomed)
            if !removed.isEmpty {
                Self.logger.notice("reconcile: removed \(removed.count, privacy: .public) item(s) no longer readable")
            }
            if let checkFailure {
                Self.logger.warning("reconcile check failed: \(checkFailure.localizedDescription, privacy: .public)")
                return .failed(ItemsRefreshFailure(checkFailure))
            }
            lastReconcileAt = Date()
            return .succeeded
        } catch is CancellationError {
            return .stopped
        } catch {
            guard !stopped, !Task.isCancelled else { return .stopped }
            Self.logger.warning("reconcile failed: \(error.localizedDescription, privacy: .public)")
            return .failed(ItemsRefreshFailure(error))
        }
    }

    /// One marker off the socket: its tap is applied at once, and its item
    /// joins the refetch queue unless it is already waiting there.
    private func beginCatchUp() async {
        catchingUp = true
        guard listPacer.take() else { return }
        await refreshList()
    }

    /// The catch-up ended. The list is re-read if an item changed during
    /// it (its markers were not fetched one by one), or if nothing read it
    /// recently: a socket that was already caught up never catches up.
    private func endCatchUp() async {
        catchingUp = false
        defer { namedCopies.removeAll() }
        if listChanged {
            _ = listPacer.take(changed: true)
            await readDeferredChanges()
        } else if listPacer.take() {
            await refreshList()
        }
    }

    private func leaveCatchUp() async {
        catchingUp = false
    }

    @discardableResult
    private func refreshList() async -> ItemsRefreshOutcome {
        let outcome = await refresh(scope: .all)
        if case .failed = outcome { listPacer.reset() }
        return outcome
    }

    /// Reads the list for the markers that were not fetched one by one,
    /// then tells open item pages which of their items changed. Never joins
    /// a read already in flight: that one may have reached the journal
    /// before the markers' changes did.
    private func readDeferredChanges() async {
        listChanged = false
        let ids = deferredItemIDs
        let missionsBefore = deferredItemMissionIDs
        deferredItemIDs.removeAll()
        deferredItemMissionIDs.removeAll()
        if let running = inFlightRefreshes[.all] { _ = await running.value }
        switch await refreshList() {
        case .succeeded:
            guard !ids.isEmpty else { return }
            // A list read (this one, or the one at the start of the
            // catch-up) has already named the items whose stored copy is
            // the one it brought.
            let unnamed = ids.filter { id in
                guard let named = namedCopies[id] else { return true }
                return (try? store.item(id: id))?.updatedAt != named
            }
            if !unnamed.isEmpty { for watcher in deferredWatchers.values { watcher.yield(Set(unnamed)) } }
            // A mission's counts (needs you, open items) follow its items:
            // refetch, once each, every mission the changed items belong
            // to now or belonged to before.
            let missions = ids.compactMap { try? store.item(id: $0)?.missionID }
            refetchMissions(missionsBefore.union(missions))
        case .failed, .stopped:
            // Still owed: the next catch-up's end or return to the front.
            listChanged = true
            deferredItemIDs.formUnion(ids)
            deferredItemMissionIDs.formUnion(missionsBefore)
        case .unsupported:
            break
        }
    }

    /// The ids of items that changed while the cache was kept current by
    /// list reads alone (during a catch-up, or in the background), each
    /// time a list read has covered them. An open item page whose id is in
    /// one refetches its thread.
    public func deferredItemsRead() -> AsyncStream<Set<String>> {
        // Unbounded: each set is the only record of the items it names, and a
        // page busy refetching must still see every one of them afterwards.
        AsyncStream(bufferingPolicy: .unbounded) { c in
            let id = UUID()
            deferredWatchers[id] = c
            c.onTermination = { _ in Task { await self.dropDeferredWatcher(id) } }
        }
    }

    private func dropDeferredWatcher(_ id: UUID) {
        deferredWatchers.removeValue(forKey: id)
    }

    /// The app came back to the front: For you first, one request for what
    /// changed in the tracker, sent before the socket has been checked. The
    /// reconnect that follows does not read the list again.
    public func refreshOnReturn() async {
        _ = listPacer.take(changed: true)
        await readDeferredChanges()
    }

    private func noteMarker(_ marker: ItemMarkerEvent) {
        guard !stopped else { return }
        applyCommentTap(marker)
        // Replayed in a catch-up, or landed in the background: the list
        // re-read when the catch-up ends covers every such item in one
        // request, where fetching each would send one per event.
        if catchingUp || !listPacer.isAppActive {
            listChanged = true
            deferredItemIDs.insert(marker.itemID)
            if let missionID = (try? store.item(id: marker.itemID))?.missionID {
                deferredItemMissionIDs.insert(missionID)
            }
            return
        }
        if !pendingMarkerIDs.contains(marker.itemID) { pendingMarkerIDs.append(marker.itemID) }
        guard markerDrain == nil else { return }
        markerDrainGeneration += 1
        let generation = markerDrainGeneration
        markerDrain = Task { [weak self] in await self?.drainMarkers(generation: generation) }
    }

    /// Refetches the items whose markers are waiting, a few at a time. An
    /// item marked again while its refetch runs is queued again, so the
    /// last fetch of an item always starts after its last marker.
    private func drainMarkers(generation: Int) async {
        while !pendingMarkerIDs.isEmpty, !stopped, !Task.isCancelled {
            let batch = Array(pendingMarkerIDs.prefix(Self.markerFetchWidth))
            pendingMarkerIDs.removeFirst(batch.count)
            await withTaskGroup(of: Void.self) { group in
                for id in batch { group.addTask { await self.refreshItem(id: id) } }
            }
        }
        if markerDrainGeneration == generation { markerDrain = nil }
    }

    public func refreshItem(id: String) async {
        if let running = inFlightRefetches[id] {
            refetchAgain.insert(id)
            await running.value
            return
        }
        let run = Task { [self] in
            await refreshItemOnce(id: id)
            while refetchAgain.remove(id) != nil {
                await refreshItemOnce(id: id)
            }
            // Deregister HERE, with no suspension between the final
            // `refetchAgain` check and the removal (Bugbot/CodeRabbit,
            // PR #198): if the owner cleared it after `await run.value`
            // instead, a joiner arriving in that window would flag
            // `refetchAgain`, await an already-finished task, and return
            // with its flag never consumed.
            inFlightRefetches[id] = nil
        }
        inFlightRefetches[id] = run
        await run.value
    }

    /// `refreshItem`, then whether the item and its thread are now stored
    /// from the journal: false when the fetch failed. The background
    /// preview prefetch uses it to try an item again later.
    public func refreshItemSucceeded(id: String) async -> Bool {
        await refreshItem(id: id)
        return !failedRefetches.contains(id)
    }

    private func refreshItemOnce(id: String) async {
        // Read before the fetch: the mission the cached row names now is
        // the one an item moved OFF.
        let previousMissionID = (try? store.item(id: id))?.missionID
        do {
            let r = try await api.item(id: id)
            guard !stopped else { return }
            try store.upsertItems([r.item])
            try store.replaceComments(itemID: id, r.comments)
            refreshedSinceReconcileStart.insert(id)
            failedRefetches.remove(id)
            setSupported(true)
            refetchMissions(Set([previousMissionID, r.item.missionID].compactMap { $0 }))
        } catch {
            failedRefetches.insert(id)
            // The page still shows the old thread: the list read at the end
            // of the catch-up names the item again.
            namedCopies[id] = nil
            Self.logger.warning("item refetch \(id, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// A tap on a comment's buttons, as its `commented` marker reports it
    /// (`comment.action` + `comment.reply_to`): the label is marked as
    /// chosen on the asking comment at once, from the marker alone
    /// (comment-actions contract, 2026-10-04). The refetch every marker
    /// triggers still follows and stays the authority.
    private func applyCommentTap(_ marker: ItemMarkerEvent) {
        guard !stopped, marker.action == .commented, let tap = marker.comment, let asking = tap.replyTo else { return }
        do {
            // A multi-select answer names every label it ticked.
            if !tap.selected.isEmpty {
                try store.markCommentSelectionChosen(itemID: marker.itemID, commentID: asking, labels: tap.selected)
            } else if let label = tap.action {
                try store.markCommentActionChosen(itemID: marker.itemID, commentID: asking, label: label)
            }
        } catch {
            Self.logger.warning("marking comment \(asking, privacy: .public) chosen failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// `action` and `replyTo` are optional so rows queued by a build that
    /// predates item (or comment) action buttons still decode.
    /// `replaces` (an edited resend's cancelled original) likewise.
    /// `selected` (a multi-select answer's ticked labels) likewise; a row
    /// carries it or `action`, never both.
    /// `files` (a reply's attachments not uploaded yet) likewise: the drain
    /// uploads each and moves it to `attachments` before it posts.
    private struct CommentPayload: Codable {
        var body: String; var attachments: [TrackerAttachment]; var action: String?; var replyTo: String?; var replaces: String?
        var selected: [String]?
        var files: [QueuedReplyFile]?
    }
    /// Only the fields the apps-side create flow currently needs.
    /// `labels`/`links`/`awaiting`/`position`/`supersedes` are deliberately
    /// not round-tripped through the outbox — `enqueueCreate` never
    /// receives them from callers yet (controller-deferred, fix round 1
    /// minor #11). If a caller starts passing them, extend this payload
    /// (and the `NewItem(...)` reconstruction in `drainOnce`) to match.
    private struct CreatePayload: Codable { var kind: String; var title: String; var body: String; var convoID: String; var attachments: [TrackerAttachment] }

    public func enqueueComment(itemID: String, localID: String, body: String, attachments: [TrackerAttachment], action: String? = nil, replyTo: String? = nil) async {
        // An enqueue racing sign-out must not insert after `wipeOutbox()`
        // has already run (fix wave, item I3) — `stop()` is called before
        // the wipe, so this flag being set means the outbox is either
        // already cleared or about to be, and a fresh row landing after
        // that would survive into the next session's fresh sign-in.
        guard !stopped else { return }
        insertCommentRow(itemID: itemID, localID: localID, body: body, attachments: attachments, action: action, replyTo: replyTo)
        await drainOutbox()
    }

    /// Queues a multi-select answer — the ticked labels, `replyTo` naming
    /// the asking comment (`nil` for the item's own question) — through the
    /// same outbox as a tap, and drains it. `body` is what the thread shows
    /// for the answer while it waits.
    public func enqueueSelection(itemID: String, localID: String, selected: [String], body: String, replyTo: String?) async {
        guard !stopped, !selected.isEmpty else { return }
        let payload = (try? String(data: JSONEncoder().encode(CommentPayload(body: body, attachments: [], action: nil, replyTo: replyTo,
                                                                             replaces: nil, selected: selected)),
                                   encoding: .utf8)) ?? "{}"
        do {
            try store.itemOutboxInsert([ItemOutboxRecord(localID: localID, itemID: itemID, op: "comment", payloadJSON: payload,
                                                          createdAt: Int64(Date().timeIntervalSince1970 * 1000), attempts: 0, lastError: nil)])
        } catch {
            Self.logger.error("enqueueSelection insert failed for \(localID, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return
        }
        await drainOutbox()
    }

    /// `enqueueComment` without waiting for delivery — see the protocol
    /// requirement. Same stopped guard (fix wave, item I3); the drain is
    /// kicked in the background, as `enqueueCreate` does.
    @discardableResult
    public func queueComment(itemID: String, localID: String, body: String, attachments: [TrackerAttachment]) async -> Bool {
        await queueComment(itemID: itemID, localID: localID, body: body, attachments: attachments, replaces: nil)
    }

    /// `queueComment` for an edited resend: `replaces` is the cancelled
    /// reply it stands in for, and rides the outbox row to the POST.
    @discardableResult
    public func queueComment(itemID: String, localID: String, body: String, attachments: [TrackerAttachment], replaces: String?) async -> Bool {
        guard !stopped else { return false }
        guard insertCommentRow(itemID: itemID, localID: localID, body: body, attachments: attachments, action: nil, replaces: replaces) else { return false }
        Task { [weak self] in await self?.drainOutbox() }
        return true
    }

    /// Queues a reply whose `files` are still on this device: they are
    /// moved into the queue's folder (`MediaOutboxFiles`) and the reply's
    /// outbox row is written before anything touches the network, so it is
    /// kept with no connection and across relaunches. The drain uploads
    /// each file, then posts the comment once under `localID`, in order
    /// with every other queued write. `attachments` are ones already
    /// uploaded (an edited reply's), and come first.
    ///
    /// Returns `.notQueued`, with the files where they were, when nothing
    /// was queued (stopped, a file that couldn't be moved, or the local
    /// write failed).
    @discardableResult
    public func queueReply(itemID: String, localID: String, body: String, attachments: [TrackerAttachment],
                           files: [QueuedMediaAttachment], replaces: String?) async -> ReplyQueueResult {
        guard !stopped else { return .notQueued }
        var moved: [(file: String, from: URL)] = []
        func putBack() {
            for entry in moved {
                try? FileManager.default.moveItem(at: MediaOutboxFiles.url(for: entry.file), to: entry.from)
            }
        }
        var queued: [QueuedReplyFile] = []
        do {
            for (index, attachment) in files.enumerated() {
                let file = try MediaOutboxFiles.adopt(attachment.fileURL, localID: "reply-\(localID)-\(index + 1)")
                moved.append((file, attachment.fileURL))
                let size = (try? FileManager.default.attributesOfItem(
                    atPath: MediaOutboxFiles.url(for: file).path)[.size] as? Int) ?? 0
                queued.append(QueuedReplyFile(file: file, mime: attachment.contentType, name: attachment.name, size: Int64(size)))
            }
        } catch {
            Self.logger.error("queueReply couldn't keep a file for \(localID, privacy: .public): \(error.localizedDescription, privacy: .public)")
            putBack()
            return .notQueued
        }
        guard insertCommentRow(itemID: itemID, localID: localID, body: body, attachments: attachments, action: nil,
                               replaces: replaces, files: queued) else {
            putBack()
            return .notQueued
        }
        Task { [weak self] in await self?.drainOutbox() }
        return .queued
    }

    /// The most attachments the journal accepts on one comment (its
    /// `ATTACHMENTS_MAX`). A reply with more is queued as several comments.
    public static let maxAttachmentsPerComment = 20

    /// One reply as the comments it is posted as: the text, action and
    /// reply target with the first `maxAttachmentsPerComment` attachments,
    /// then the rest in further comments of at most that many, in order.
    /// The first keeps `localID` (the id the composer tracks); the others
    /// are `localID-002`, `localID-003`, … — each its own idempotency key
    /// (`ItemOutboxRecord.replyPartID`).
    static func commentBatches(localID: String, body: String, attachments: [TrackerAttachment], action: String?,
                               replyTo: String?) -> [(localID: String, body: String, attachments: [TrackerAttachment], action: String?, replyTo: String?)] {
        let size = maxAttachmentsPerComment
        guard attachments.count > size else { return [(localID, body, attachments, action, replyTo)] }
        return stride(from: 0, to: attachments.count, by: size).enumerated().map { index, start in
            let chunk = Array(attachments[start..<min(start + size, attachments.count)])
            return index == 0 ? (localID, body, chunk, action, replyTo)
                : (ItemOutboxRecord.replyPartID(localID, index: index + 1), "", chunk, nil, nil)
        }
    }

    /// `commentBatches` for a reply some of whose attachments are still
    /// files on this device: the uploaded ones first, then the files, in
    /// order, at most `maxAttachmentsPerComment` of both to a comment.
    static func replyParts(localID: String, body: String, attachments: [TrackerAttachment], files: [QueuedReplyFile],
                           action: String?, replyTo: String?)
        -> [(localID: String, body: String, attachments: [TrackerAttachment], files: [QueuedReplyFile], action: String?, replyTo: String?)] {
        let size = maxAttachmentsPerComment
        let uploaded = attachments.count
        let total = uploaded + files.count
        guard total > size else { return [(localID, body, attachments, files, action, replyTo)] }
        return stride(from: 0, to: total, by: size).enumerated().map { index, start in
            let end = min(start + size, total)
            let sent = Array(attachments[min(start, uploaded)..<min(end, uploaded)])
            let local = Array(files[max(start - uploaded, 0)..<max(end - uploaded, 0)])
            return index == 0 ? (localID, body, sent, local, action, replyTo)
                : (ItemOutboxRecord.replyPartID(localID, index: index + 1), "", sent, local, nil, nil)
        }
    }

    @discardableResult
    private func insertCommentRow(itemID: String, localID: String, body: String, attachments: [TrackerAttachment], action: String?, replyTo: String? = nil, replaces: String? = nil, files: [QueuedReplyFile] = []) -> Bool {
        // One timestamp for every part: the outbox orders by time, then
        // local id, and the parts' ids sort in order and together, so no
        // other reply queued in the same instant can land between them.
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let rows = Self.replyParts(localID: localID, body: body, attachments: attachments, files: files, action: action, replyTo: replyTo)
            .map { batch in
                // Only the reply's first part stands in for the original.
                let payload = (try? String(data: JSONEncoder().encode(CommentPayload(body: batch.body, attachments: batch.attachments,
                                                                                     action: batch.action, replyTo: batch.replyTo,
                                                                                     replaces: batch.localID == localID ? replaces : nil,
                                                                                     files: batch.files.isEmpty ? nil : batch.files)),
                                           encoding: .utf8)) ?? "{}"
                return ItemOutboxRecord(localID: batch.localID, itemID: itemID, op: "comment", payloadJSON: payload,
                                        createdAt: now, attempts: 0, lastError: nil)
            }
        do {
            try store.itemOutboxInsert(rows)
            return true
        } catch {
            Self.logger.error("enqueueComment insert failed for \(localID, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    /// Inserts the outbox row and returns whether that insert succeeded
    /// (fix wave, item I3) — `false` when stopped or the write throws.
    /// The drain itself is kicked in the background, NOT awaited (fix
    /// wave, item I2): the composer's "Make task" flow used to hold
    /// `isSending` across this whole call, including the drain's network
    /// round-trip, for a write that's already durable once the outbox row
    /// lands. `drainOutbox()`'s own retry/backoff loop owns delivery from
    /// here.
    @discardableResult
    public func enqueueCreate(localID: String, _ new: NewItem) async -> Bool {
        // Same race as `enqueueComment` above — see that guard's comment.
        guard !stopped else { return false }
        let payload = (try? String(data: JSONEncoder().encode(CreatePayload(kind: new.kind.rawValue, title: new.title, body: new.body, convoID: new.convoID, attachments: new.attachments)), encoding: .utf8)) ?? "{}"
        do {
            try store.itemOutboxInsert(ItemOutboxRecord(localID: localID, itemID: nil, op: "create", payloadJSON: payload,
                                                         createdAt: Int64(Date().timeIntervalSince1970 * 1000), attempts: 0, lastError: nil))
        } catch {
            Self.logger.error("enqueueCreate insert failed for \(localID, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return false
        }
        Task { [weak self] in await self?.drainOutbox() }
        return true
    }

    /// Cancel on a reply still in the outbox: deletes its row, so it is
    /// never posted. On part of a split reply it also withdraws the parts
    /// after it that are still queued — the rest of what was sent with it
    /// — leaving any earlier part, which has its own Cancel, alone. A part
    /// being posted right now can't be withdrawn (`.alreadySent`), but the
    /// parts after it still are.
    public func cancelQueuedComment(localID: String) -> OutboxCancelResult {
        do {
            guard let row = try store.itemOutboxRecord(localID: localID) else { return .alreadySent }
            let part = row.replyPart
            let posting = postingLocalID == localID
            let later = try row.itemID.map { try store.itemOutboxRows(itemID: $0) } ?? []
            let ids = (posting ? [] : [localID]) + later
                .filter { $0.replyPart.replyID == part.replyID && $0.replyPart.index > part.index && $0.localID != postingLocalID }
                .map(\.localID)
            try store.itemOutboxDelete(localIDs: ids)
            return posting ? .alreadySent : .cancelled
        } catch {
            Self.logger.error("cancelQueuedComment failed for \(localID, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return .failed
        }
    }

    /// Send now on an item's queued replies: any the journal refused go
    /// back in the drain (the cause may be gone — a journal update, say),
    /// and the drain runs at once rather than after the retry backoff.
    public func retryComments(itemID: String) async {
        guard !stopped else { return }
        do {
            try store.itemOutboxReleaseRejected(itemID: itemID)
        } catch {
            Self.logger.error("releasing refused replies on \(itemID, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
        }
        await drainOutbox()
    }

    public func drainOutbox() async {
        // A fresh trigger (an enqueue, a reconnect, `start()`) supersedes
        // any pending backoff retry.
        retryTask?.cancel(); retryTask = nil
        guard !draining else { drainRequested = true; return }
        draining = true
        defer { draining = false }
        repeat {
            drainRequested = false
            switch await drainOnce() {
            case .clean:
                break // falls through to the `while drainRequested` check below
            case .retry(let attempts):
                // Stopped early on a retryable failure: schedule the
                // backoff retry and stop, even if `drainRequested` got set
                // while we were mid-attempt (e.g. another caller kicked
                // `drainOutbox()` during the same failing network call) —
                // retrying instantly would just fail the same way again.
                scheduleRetry(afterAttempts: attempts)
                return
            case .paused:
                // Auth lost, or the routes aren't proven to exist yet
                // (fix round 2, IMPORTANT #3): stop entirely. No backoff
                // timer — a successful `refresh` (proving support) or a
                // fresh sign-in is what unblocks this, not a clock. Also
                // deliberately does NOT honor `drainRequested`: looping
                // again here would just hit the same pause immediately.
                return
            }
        } while drainRequested
    }

    private func scheduleRetry(afterAttempts attempts: Int) {
        let delay = min(60, retryBase * pow(2, Double(attempts)))
        retryTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(delay, 0) * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            await self.retryFired()
        }
    }

    /// Runs on the actor when the backoff timer fires. Clears `retryTask`
    /// to `nil` BEFORE calling `drainOutbox()` (fix round 2, CRITICAL #1):
    /// `drainOutbox()` unconditionally cancels whatever `retryTask`
    /// currently holds, on the theory that any fresh trigger supersedes a
    /// pending backoff. Without this indirection, the firing task WAS that
    /// `retryTask` — calling `drainOutbox()` directly from inside it made
    /// the drain cancel its own currently-running `Task`, so every network
    /// call inside made `URLSession` throw `CancellationError` immediately
    /// (mapped to a retryable `.transport` failure), which scheduled
    /// another retry that self-cancelled the same way — attempts inflated
    /// forever and no retry ever actually delivered.
    private func retryFired() async {
        retryTask = nil
        // `stop()` may have landed during the actor hop; a cancelled retry
        // must not drain (it would burn an attempt and reschedule itself).
        // `stopped` is the same check by another name (fix wave, item G) —
        // `stop()` now cancels this Task too, but checking the flag
        // directly here doesn't depend on that cancellation having already
        // been observed by the time this actor-isolated call runs.
        guard !Task.isCancelled, !stopped else { return }
        await drainOutbox()
    }

    /// How a failed outbox request should be handled. Distinct from a
    /// simple retryable/non-retryable bool (fix round 2, IMPORTANT #3):
    /// auth/support loss needs a third behavior — leave the row alone and
    /// stop, rather than either deleting it (poison) or bumping its
    /// attempt count and scheduling a timed retry (retryable).
    private enum FailureDisposition {
        /// Transient (offline, 5xx, 408/429): mark the attempt, stop the
        /// pass, and let the backoff timer retry it.
        case retryable
        /// This exact request can never succeed (409, other 4xx): drop the
        /// row and keep draining the rest of the queue.
        case poison
        /// The device's session/credentials were rejected: leave the row
        /// queued untouched (no delete, no attempt bump) and stop the pass
        /// without scheduling a backoff — `wipeOutbox()` on sign-out clears
        /// these rows, and a fresh sign-in's `.running` drains them if they
        /// survive.
        case pause
    }

    /// `JournalAPIError` cases classified per `FailureDisposition`. Any
    /// other `Error` (a decode failure, an unexpected throw) is treated as
    /// retryable — the safe default for something we don't recognize is to
    /// not silently drop or freeze a user's data.
    private func disposition(for error: Error) -> FailureDisposition {
        // A queued file that has gone from this device can't be uploaded
        // on any later try.
        if error is QueuedReplyFileMissing { return .poison }
        guard let apiError = error as? JournalAPIError else { return .retryable }
        switch apiError {
        case .unauthenticated, .badCredentials, .forbidden:
            // 401/403-credentials cases (`JournalAPI.swift` maps HTTP 401
            // → `.unauthenticated` and 403 → `.forbidden`/`.badCredentials`
            // before this ever sees a raw `.http` status) — a lost or
            // rejected session, not a permanently-bad request.
            return .pause
        case .conflict:
            return .poison
        case .approvalRequired, .approvalInvalid:
            // A tap the journal will not take unsigned (the item became
            // step-up, or the account got a key, after it was queued):
            // refused for good, with the reason shown, so the person can
            // tap again and sign.
            return .poison
        case .accountLocked:
            // The whole account is locked: nothing is wrong with the row.
            // Leave it queued until the lock is cleared.
            return .pause
        case .notFound:
            // The journal never deletes items server-side (fix round 2,
            // IMPORTANT #3b) — a 404 on a write is far likelier "this
            // journal doesn't have the tracker routes yet" than "the item
            // was deleted out from under us". Retryable: `refresh` catching
            // its own `.notFound` is what actually flips `isSupported`
            // false and pauses the queue (see the `drainOnce` guard).
            return .retryable
        case .http(let status, _):
            if status == 408 || status == 429 { return .retryable }
            return (400...499).contains(status) ? .poison : .retryable
        case .lockedOut, .rateLimited, .transport:
            return .retryable
        }
    }

    /// What a refused reply's row says about why it didn't send: a known
    /// refusal in words, the journal's own words when it gives them (its
    /// `message`), otherwise the status. The For you list shows it too,
    /// when a tap on one of its rows is refused.
    static func rejectionReason(for error: Error) -> String {
        if let missing = error as? QueuedReplyFileMissing { return missing.localizedDescription }
        switch error as? JournalAPIError {
        case .http(_, "too_many_attachments"):
            // Replies are split before sending, so only a journal with a
            // lower limit than this app's says this.
            return "The journal refused this reply: it has more attachments than the journal accepts on one reply."
        case .http(let status, let message):
            let detail = message.isEmpty || message == "bad_request" ? "" : ": \(message)"
            return "The journal refused this reply (error \(status)\(detail))."
        case .conflict(let message?) where !message.isEmpty:
            // The journal's own sentence, whole: "Already answered: this
            // request was approved." on a stale tap on a consent ask.
            return message
        case .conflict:
            return "The journal refused this reply: it conflicts with the item's current state."
        case .approvalRequired:
            return "This answer needs a signature from your approval key. Tap the button again to approve it."
        case .approvalInvalid(let reason):
            return JournalAPIError.approvalInvalidText(reason)
        case .accountLocked:
            return "This account is locked."
        default:
            return "The journal refused this reply: \(error.localizedDescription)"
        }
    }

    private enum DrainOutcome {
        /// Every pending row was either applied or dropped as poison — the
        /// whole pass completed.
        case clean
        /// Stopped early on a retryable failure; carries the failed row's
        /// post-mark attempt count for the backoff calculation.
        case retry(attempts: Int)
        /// Stopped early because the routes aren't proven to exist yet
        /// (`!isSupported`) or a request was rejected on auth grounds.
        case paused
    }

    /// POSTs a queued comment. A queued TAP whose button the agent has
    /// since removed (the journal's 400 `unknown_action` — the offer
    /// changed while the user was offline, or the asking comment is gone)
    /// is still the user's reply:
    /// it is re-sent once as a typed reply, same body, no action. The
    /// same idempotency key is safe to reuse — the journal checks the
    /// action before it inserts, so the rejected request stored nothing
    /// under that key (matron-journal `addComment`).
    private func postComment(itemID: String, payload p: CommentPayload, idempotencyKey: String) async throws -> (item: TrackerItem, comment: TrackerComment?) {
        do {
            if let selected = p.selected, !selected.isEmpty {
                return try await api.answerItem(id: itemID, selected: selected, body: p.body, replyTo: p.replyTo, idempotencyKey: idempotencyKey)
            }
            return try await api.commentItem(id: itemID, body: p.body, attachments: p.attachments, action: p.action, replyTo: p.replyTo, replaces: p.replaces, idempotencyKey: idempotencyKey)
        } catch JournalAPIError.http(status: 400, message: "unknown_action") where (p.action != nil || p.selected?.isEmpty == false) && !stopped {
            Self.logger.notice("outbox row \(idempotencyKey, privacy: .public): action no longer offered — re-sending as a typed reply")
            return try await api.commentItem(id: itemID, body: p.body, attachments: p.attachments, action: nil, replyTo: nil, idempotencyKey: idempotencyKey)
        }
    }

    /// Uploads the files a queued reply still holds on this device, in
    /// order, recording each upload on the row as it lands (so a later
    /// attempt names the same upload instead of making another) and
    /// removing the file. Returns the payload ready to post, or `nil` when
    /// the reply was cancelled or held back, or sync stopped, meanwhile.
    /// Throws what an upload threw: the caller's failure handling applies
    /// to it as to the post.
    private func uploadQueuedFiles(localID: String, payload: CommentPayload) async throws -> CommentPayload? {
        var p = payload
        while let next = p.files?.first {
            guard FileManager.default.fileExists(atPath: next.fileURL.path) else {
                throw QueuedReplyFileMissing(name: next.name)
            }
            // Streamed from the file: a large video is never read into memory.
            let blobRef = try await api.uploadMedia(fileAt: next.fileURL, contentType: next.mime)
            guard !stopped else { return nil }
            p.attachments.append(TrackerAttachment(blobRef: blobRef, mime: next.mime, name: next.name, size: next.size))
            p.files?.removeFirst()
            if p.files?.isEmpty == true { p.files = nil }
            guard let current = try store.itemOutboxRecord(localID: localID), !current.isRejected else { return nil }
            let json = String(data: try JSONEncoder().encode(p), encoding: .utf8) ?? "{}"
            guard try store.itemOutboxSetPayload(localID: localID, payloadJSON: json, uploadedFile: next.file) else { return nil }
        }
        return p
    }

    private func drainOnce() async -> DrainOutcome {
        // Rows wait until a `refresh` proves the tracker routes exist on
        // this journal (fix round 2, IMPORTANT #3a) — draining against an
        // unproven journal risks exactly the poison-row misclassification
        // #3b fixes for `.notFound` in the first place.
        guard isSupported else { return .paused }
        guard !stopped else { return .clean }
        guard let rows = try? store.itemOutboxPending() else { return .clean }
        for row in rows {
            guard !stopped else { return .clean }
            // Cancelled (deleted) since this pass read the outbox: it stays
            // unsent. A failed read keeps the row — dropping a reply on a
            // read error would be worse than posting one the user cancelled
            // in that instant.
            guard (try? store.itemOutboxContains(localID: row.localID)) != false else { continue }
            // Held back since this pass read the outbox (an earlier part of
            // its reply was refused): it waits for Send now with the rest.
            if (try? store.itemOutboxRecord(localID: row.localID))??.isRejected == true { continue }
            postingLocalID = row.localID
            defer { postingLocalID = nil }
            do {
                switch row.op {
                case "comment":
                    guard let itemID = row.itemID, let data = row.payloadJSON.data(using: .utf8),
                          var p = try? JSONDecoder().decode(CommentPayload.self, from: data) else { try store.itemOutboxDelete(localID: row.localID); continue }
                    if p.files?.isEmpty == false {
                        // Nothing of the comment has been posted while its
                        // files upload, so Cancel can still withdraw it.
                        postingLocalID = nil
                        guard let ready = try await uploadQueuedFiles(localID: row.localID, payload: p) else { continue }
                        p = ready
                        postingLocalID = row.localID
                        // Cancelled between the last upload and here.
                        guard (try? store.itemOutboxContains(localID: row.localID)) != false else { continue }
                    }
                    let r = try await postComment(itemID: itemID, payload: p, idempotencyKey: row.localID)
                    guard !stopped else { return .clean }
                    // Keep the posted comment locally BEFORE deleting the
                    // outbox row and BEFORE the coalesced `refreshItem`
                    // below (fix wave, item A): `refreshItem` is a plain
                    // GET that can itself fail (offline blip, journal
                    // hiccup) — if it does, the row is already gone from
                    // the outbox, so without this the reply would be
                    // invisible until the detail sheet is reopened.
                    // `insertComments` is an upsert, not a replace, so it
                    // can't race-delete anything `refreshItem` also wrote.
                    try store.commitOutboxResult(item: r.item, comment: r.comment, deletingLocalID: row.localID)
                    await refreshItem(id: itemID)
                case "create":
                    guard let data = row.payloadJSON.data(using: .utf8), let p = try? JSONDecoder().decode(CreatePayload.self, from: data),
                          let kind = ItemKind(rawValue: p.kind) else { try store.itemOutboxDelete(localID: row.localID); continue }
                    let item = try await api.createItem(NewItem(kind: kind, title: p.title, body: p.body, attachments: p.attachments, convoID: p.convoID), idempotencyKey: row.localID)
                    guard !stopped else { return .clean }
                    try store.commitOutboxResult(item: item, deletingLocalID: row.localID)
                default:
                    try store.itemOutboxDelete(localID: row.localID)
                }
            } catch {
                // A throw can land after `stop()` flipped `stopped` mid-await
                // (fix wave, item I3): the per-row `guard !stopped` above
                // this `do` only covers the window BEFORE the network
                // call/store write starts, not a `stop()` that races in
                // while it's suspended. Without this recheck, a stale
                // failure here would still mark an attempt or delete a row
                // (a write racing whatever `stop()`'s caller does next,
                // typically a sign-out wipe) and, worse, `.retry` would make
                // the OUTER `drainOutbox()` schedule a fresh `retryTask`
                // after `stop()` already awaited the old one to nil —
                // resurrecting a retry the caller believed was fully torn
                // down. `.clean` schedules nothing and writes nothing.
                guard !stopped else { return .clean }
                switch disposition(for: error) {
                case .retryable:
                    do {
                        try store.itemOutboxMarkAttempt(localID: row.localID, error: error.localizedDescription)
                    } catch let markError {
                        Self.logger.error("itemOutboxMarkAttempt failed for \(row.localID, privacy: .public): \(markError.localizedDescription, privacy: .public)")
                    }
                    // Stop at the first retryable failure: the rest will
                    // fail the same way (offline) and order matters for
                    // comments on one item.
                    return .retry(attempts: row.attempts + 1)
                case .poison where row.op == "comment":
                    // A reply the journal refused outright (409, other 4xx)
                    // will not succeed on an automatic retry, but it is the
                    // person's words and files: keep it, out of the drain,
                    // with the reason, so the thread shows it as not sent
                    // until they send it again or cancel it. Deleting it
                    // here made a refused reply vanish without a word.
                    let reason = Self.rejectionReason(for: error)
                    Self.logger.error("outbox row \(row.localID, privacy: .public) refused (\(error.localizedDescription, privacy: .public)) — kept for the user")
                    do {
                        // The rest of a split reply waits with it.
                        try store.itemOutboxReject(localID: row.localID, reason: reason,
                                                   holdingLaterPartsWith: "Not sent: an earlier part of this reply was refused.",
                                                   at: Int64(Date().timeIntervalSince1970 * 1000))
                    } catch let markError {
                        // Not recorded: stop the pass rather than post the
                        // later parts of this reply without it. The retry
                        // posts it again and records the refusal then.
                        Self.logger.error("itemOutboxReject failed for \(row.localID, privacy: .public): \(markError.localizedDescription, privacy: .public)")
                        return .retry(attempts: row.attempts + 1)
                    }
                case .poison:
                    // A refused create has nothing of the person's beyond a
                    // title they can type again, and no thread to show it
                    // in: drop it and keep draining the rest of the queue.
                    Self.logger.error("outbox row \(row.localID, privacy: .public) rejected non-retryably (\(error.localizedDescription, privacy: .public)) — dropping")
                    do {
                        try store.itemOutboxDelete(localID: row.localID)
                    } catch let delError {
                        Self.logger.error("itemOutboxDelete failed for poisoned row \(row.localID, privacy: .public): \(delError.localizedDescription, privacy: .public)")
                    }
                case .pause:
                    Self.logger.notice("outbox row \(row.localID, privacy: .public) paused (auth/session rejected): \(error.localizedDescription, privacy: .public) — left queued")
                    return .paused
                }
            }
        }
        return .clean
    }
}

/// A queued reply's file is no longer on this device, so the reply can't
/// be sent as it was written.
struct QueuedReplyFileMissing: LocalizedError {
    let name: String
    var errorDescription: String? {
        name.isEmpty ? "Not sent: an attached file is no longer on this device."
                     : "Not sent: \(name) is no longer on this device."
    }
}

/// What queueing a reply with its files still on the device did
/// (`ItemsSync.queueReply`).
public enum ReplyQueueResult: Equatable, Sendable {
    /// Kept on the device: the sync uploads the files and posts it.
    case queued
    /// Nothing was queued, and the files are where they were.
    case notQueued
    /// This sync keeps no files (a test double): the caller uploads them
    /// itself and queues the comment with the uploads.
    case unavailable
}

/// What Cancel on an outbox reply did (`ItemsSync.cancelQueuedComment`).
public enum OutboxCancelResult: Equatable, Sendable {
    /// Withdrawn: it will never be posted.
    case cancelled
    /// Being posted right now (the journal may already have it), or already
    /// posted and gone from the outbox.
    case alreadySent
    /// The local store failed; the reply is still queued.
    case failed
}
