import Foundation
import GRDB
import os
import MatronModels
import MatronEvents

/// Why a refresh could not fetch, in a form that can leave the actor —
/// same reasoning as `ItemsRefreshFailure`: the outcome travels out through
/// a `Task` value, whose success type must be `Sendable`, and `any Error`
/// is not. The concrete error stays in the log line beside it.
public struct MissionsRefreshFailure: Error, LocalizedError, Equatable, Sendable {
    public let message: String
    /// A database error's own text is SQL ("SQLite error 4: Database is
    /// suspended - while executing UPDATE \"mission\" …"), which these
    /// messages reach the user as — the Projects alert shows `message`
    /// verbatim. The log line beside every failure keeps the real error.
    public init(_ error: any Error) {
        self.message = error is DatabaseError ? Self.localSaveFailedMessage : error.localizedDescription
    }
    public init(message: String) { self.message = message }
    public static let localSaveFailedMessage =
        "Couldn't save the latest changes on this device. Pull to refresh to try again."
    public var errorDescription: String? { message }
}

/// What a `refresh()` pass actually did. `.unsupported` is a real answer
/// from an old journal (404 on `GET /missions`), not a transport fault —
/// the Missions tab hides itself on it.
public enum MissionsRefreshOutcome: Equatable, Sendable {
    case succeeded
    case unsupported
    /// Nothing written and nothing to report: the sync was stopped, or the
    /// databases were suspended and the work waits for the resume.
    case stopped
    case failed(MissionsRefreshFailure)
}

/// Keeps the local mission cache fresh (spec: Apps → Shared core). Three
/// triggers refetch: a `mission`/`milestone` marker (refetch THAT mission),
/// a reconnect (full list), and an explicit refresh from a view model. The
/// first two wait until a screen draws the list (`ListScreens`).
/// Markers are invalidation signals only — nothing they carry is written to
/// the store but that a mission closed (`noteClosed`), because a marker
/// written across the privacy boundary has no title at all.
///
/// There is no outbox: the one write the apps can make (a user close) is an
/// interactive, foreground action that reports its own failure.
public actor MissionsSync {
    private static let logger = Logger(subsystem: "chat.matron", category: "missions-sync")

    private let api: any MissionsProviding
    private let store: JournalStore
    private let markers: @Sendable () -> AsyncStream<(convoID: String, marker: MissionMarker)>
    private let connectionStates: @Sendable () -> AsyncStream<SyncConnectionState>
    private var markerTask: Task<Void, Never>?
    private var stateTask: Task<Void, Never>?
    /// List-refresh coalescing, mirroring `ItemsSync.refresh(scope:)`: a
    /// reconnect, a tab open and a pull-to-refresh landing together each
    /// ran their own full GET over the same rows. There is only one scope
    /// here, so one slot suffices.
    private var inFlightRefresh: Task<MissionsRefreshOutcome, Never>?
    /// Per-mission refetch coalescing, mirroring `ItemsSync.refreshItem`: a
    /// joiner AWAITS the run already in flight (callers take "refreshMission
    /// returned" to mean the store now holds the server's page), and the
    /// running pass repeats once more if another was requested meanwhile.
    private var inFlightRefetches: [String: Task<MissionsRefreshOutcome, Never>] = [:]
    private var refetchAgain: Set<String> = []
    /// Fix round 2, H1: ids a detail refresh (`refreshMissionOnce`) has
    /// written since the CURRENT full-list `GET` started. `refreshOnce`
    /// clears this immediately before issuing `api.listMissions` and
    /// passes it to `replaceMissions(_:keeping:)`, so a mission that
    /// didn't exist when the list request was made — but was created and
    /// detail-fetched (via a marker) while that request was still in
    /// flight — survives the authoritative sweep instead of being read
    /// as "the list doesn't have it, so it's gone."
    private var protectedSinceListStart: Set<String> = []
    /// Missions this session has seen close. A close is final, so a read
    /// that answers from before one is stored with it applied.
    private var knownClosed: Set<String> = []
    /// When each mission's needs-you count was last taken from the stored
    /// items, in recounts so far. A read that went out before that may bring
    /// an older number, so the count is taken again as it is stored.
    private var recountedAt: [String: Int] = [:]
    private var recounts = 0
    private func recounted(since start: Int) -> Set<String> { Set(recountedAt.filter { $0.value > start }.keys) }
    /// Test-only observability seam — see the increment site in
    /// `refreshMission(id:)`.
    private(set) var refetchJoins = 0
    /// The same for list reads asked for while another ran.
    private(set) var listJoins = 0
    public private(set) var isSupported = true
    private var supportedContinuations: [UUID: AsyncStream<Bool>.Continuation] = [:]
    /// Set by `stop()`, cleared by `start()`. Every write site re-checks it
    /// immediately after its await, so a call suspended in the network when
    /// sign-out lands cannot resume and write into a wiped store.
    private var stopped = false
    /// Paces the list re-read on reconnect and on return to the front.
    private let pacer: RefreshPacer
    /// Whether anything on screen draws the list. The host's screens report
    /// to it (`MissionsDashboardViewModel`).
    public nonisolated let listScreens: ListScreens
    /// The list was read whole since this sync was made.
    private var hasReadList = false
    /// Whether the read in flight asked only for what changed.
    private var inFlightReadsChanges = false
    /// The most missions new to this device a catch-up fetches one by one.
    /// Past that, one read of the changes is the cheaper way to learn them.
    static let maxNewMissionsReadAlone = 50
    private var foregroundTask: Task<Void, Never>?
    /// Whether the socket is replaying what this device missed.
    private var catchingUp = false
    /// Tests wait on this rather than on time: a state and a marker reach
    /// the sync on separate tasks.
    var isCatchingUpForTesting: Bool { catchingUp }
    var hasDeferredChangesForTesting: Bool { listChanged }
    var deferredMissionCountForTesting: Int { deferredMissionIDs.count }
    /// A mission changed while the list was not being kept current one
    /// mission at a time (during a catch-up, in the background, or with no
    /// screen drawing the list): the
    /// next re-read of the list goes out whatever the pacer's interval.
    private var listChanged = false
    /// The missions whose markers `listChanged` stands for. The list read
    /// writes mission rows, not milestones: an open mission page refetches
    /// its mission when its id is published (`deferredMissionsRead()`).
    private var deferredMissionIDs: Set<String> = []
    private var deferredWatchers: [UUID: AsyncStream<Set<String>>.Continuation] = [:]
    /// Work whose store write the suspended databases refused (the app was
    /// backgrounded while its fetch was in the network): the full list,
    /// and single missions by id. `databasesResumed()` fetches them again.
    /// Deferred, never reported — see `Error.isDatabaseSuspension`.
    private var listDeferredUntilResume = false
    private var missionsDeferredUntilResume: Set<String> = []

    public init(api: any MissionsProviding, store: JournalStore,
                markers: @escaping @Sendable () -> AsyncStream<(convoID: String, marker: MissionMarker)>,
                connectionStates: @escaping @Sendable () -> AsyncStream<SyncConnectionState>,
                pacer: RefreshPacer = RefreshPacer(), listScreens: ListScreens = ListScreens(showing: true)) {
        self.api = api; self.store = store; self.markers = markers; self.connectionStates = connectionStates
        self.pacer = pacer
        self.listScreens = listScreens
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
                // No `setSupported(true)` here: publishing "supported"
                // before the probe would flash true→false for an old
                // journal that 404s. `refresh` publishes the real answer.
                await self.noteState(state)
            }
        }
        let foreground = pacer.foregroundSignals()
        foregroundTask = Task { [weak self] in
            for await _ in foreground {
                guard let self else { return }
                await self.refreshListIfDue()
            }
        }
    }

    /// Awaits every in-flight task before returning, so a caller that
    /// follows this with a store wipe cannot be raced by a suspended
    /// network call resuming into a write. Same contract as `ItemsSync.stop`.
    public func stop() async {
        stopped = true
        let mt = markerTask; let st = stateTask; let ft = foregroundTask
        markerTask = nil; stateTask = nil; foregroundTask = nil
        mt?.cancel(); st?.cancel(); ft?.cancel()
        let refresh = inFlightRefresh
        refresh?.cancel()
        let refetches = Array(inFlightRefetches.values)
        for t in refetches { t.cancel() }
        await mt?.value; await st?.value; await ft?.value
        _ = await refresh?.value
        for t in refetches { await t.value }
    }

    /// A live mission marker refetches that mission at once while a screen
    /// draws the list. One replayed in a catch-up, or one that lands with
    /// the app in the background, only marks the list as changed: the
    /// catch-up can carry dozens, and the one list re-read that follows
    /// covers them all.
    private func noteMarker(_ marker: MissionMarker) async {
        guard !stopped else { return }
        let missionID = marker.missionID
        let live = !catchingUp && pacer.isAppActive
        if live, listScreens.isShowing || !isStored(missionID) {
            await fetchChanged(missionID)
            return
        }
        if case .mission(let event) = marker, event.action == .closed { noteClosed(missionID) }
        guard live else {
            listChanged = true
            deferredMissionIDs.insert(missionID)
            return
        }
        noteUnread(missionID)
    }

    /// Fetches a mission that changed, and keeps the change for the next
    /// reconnect or list read when that fails.
    private func fetchChanged(_ missionID: String) async {
        guard case .failed = await refreshMission(id: missionID) else { return }
        listChanged = true
        deferredMissionIDs.insert(missionID)
    }

    /// The badge counts open missions only, and a mission can close over
    /// items still waiting on the user, so a close is written to the stored
    /// row from the marker alone: it is final, and gives nothing away. The
    /// next read brings the rest of the row.
    private func noteClosed(_ missionID: String) {
        knownClosed.insert(missionID)
        do {
            try store.markMissionClosed(id: missionID)
        } catch where error.isDatabaseSuspension {
            missionsDeferredUntilResume.insert(missionID)
        } catch {
            Self.logger.warning("mission close not stored: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// An item filed on this mission changed, or moved on or off it: the
    /// mission's counts are out of date. With no list on screen, the one
    /// count something still shows (the badge) comes from the stored items,
    /// and the rest wait for the next list read.
    public func itemsChanged(inMission id: String) async {
        guard !stopped else { return }
        guard !listScreens.isShowing, isStored(id) else {
            await fetchChanged(id)
            return
        }
        recounts += 1
        recountedAt[id] = recounts
        do {
            try store.recountNeedsYou(missionID: id)
        } catch where error.isDatabaseSuspension {
            missionsDeferredUntilResume.insert(id)
        } catch {
            Self.logger.warning("needs-you recount failed: \(error.localizedDescription, privacy: .public)")
        }
        noteUnread(id)
    }

    /// A stored mission changed and nothing on screen draws the list. The
    /// next list read brings its row; a page open on it refetches it now.
    private func noteUnread(_ missionID: String) {
        listChanged = true
        for watcher in deferredWatchers.values { watcher.yield([missionID]) }
    }

    /// A mission the store cannot read counts as stored: the list read that
    /// follows is what repairs that, not a request for each event.
    private func isStored(_ missionID: String) -> Bool {
        do { return try store.mission(id: missionID) != nil } catch { return true }
    }

    private var isStoreEmpty: Bool { (try? store.hasMissions()) == false }

    private func noteState(_ state: SyncConnectionState) async {
        switch state {
        case .catchingUp:
            catchingUp = true
        case .running:
            catchingUp = false
            await refreshListIfDue()
        case .connecting, .offline:
            catchingUp = false
        }
    }

    /// The session has started: reads the list only when a screen draws it
    /// or this device holds no missions at all.
    public func refreshAtLaunch() async -> MissionsRefreshOutcome {
        guard listScreens.isShowing || isStoreEmpty else { return .stopped }
        return await refresh()
    }

    /// A screen that draws the list came up: reads it, unless it was read
    /// before and nothing has changed since.
    public func listAppeared() async {
        // A read already out may be all this needs.
        if let running = inFlightRefresh { _ = await running.value }
        guard !stopped, listChanged || !hasReadList else { return }
        listChanged = true
        await refreshListIfDue()
    }

    /// With no list on screen, what a catch-up brought is settled without
    /// the list: an open mission page refetches its mission, and missions
    /// new to this device are fetched on their own, one after another, so
    /// links to them and their items find them. Too many of those, and one
    /// read of the changes brings them all.
    private func settleWithoutList() async {
        let ids = deferredMissionIDs
        var new = ids.filter { !isStored($0) }
        deferredMissionIDs.removeAll()
        if !ids.isEmpty { for watcher in deferredWatchers.values { watcher.yield(ids) } }
        if new.count > Self.maxNewMissionsReadAlone {
            if case .failed = await refreshChanges() {
                deferredMissionIDs.formUnion(new)
                return
            }
            new = []
        }
        for id in new.sorted() {
            guard !stopped, pacer.isAppActive else {
                deferredMissionIDs.insert(id)
                continue
            }
            if case .failed = await refreshMission(id: id) { deferredMissionIDs.insert(id) }
        }
    }

    /// The list re-read on reconnect and on return to the front: paced,
    /// unless a mission is known to have changed meanwhile, and only for a
    /// screen that draws it.
    private func refreshListIfDue() async {
        guard !stopped, pacer.isAppActive else { return }
        if !listScreens.isShowing, !isStoreEmpty { return await settleWithoutList() }
        guard !stopped, pacer.take(changed: listChanged) else { return }
        // A read already in flight may have reached the journal before the
        // changes noted since did: wait it out and read again.
        if listChanged, let running = inFlightRefresh { _ = await running.value }
        if case .failed = await refresh() {
            pacer.reset()
            listChanged = true
        }
    }

    /// The ids of missions that changed while the cache was kept current by
    /// list reads alone (a catch-up, or the background), each time a list
    /// read has covered them. An open mission page whose id is in one
    /// refetches its mission, milestones included.
    public func deferredMissionsRead() -> AsyncStream<Set<String>> {
        // Unbounded: each set is the only record of the missions it names, and a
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

    /// The host resumed the databases (iOS foregrounding). Re-runs every
    /// fetch whose write was refused while they were suspended — a fresh
    /// `GET`, never the stale answer that was in hand at the time.
    public func databasesResumed() async {
        guard !stopped else { return }
        let list = listDeferredUntilResume
        let ids = missionsDeferredUntilResume
        listDeferredUntilResume = false
        missionsDeferredUntilResume.removeAll()
        if list { _ = listScreens.isShowing ? await refresh() : await refreshChanges() }
        for id in ids.sorted() { _ = await refreshMission(id: id) }
    }

    /// Full `GET /missions` (both states — the list shows open and a
    /// collapsed Closed section). Joiners of a coalesced run get the SAME
    /// outcome, so two triggers racing one fetch cannot disagree.
    @discardableResult
    public func refresh() async -> MissionsRefreshOutcome {
        if let running = inFlightRefresh {
            let changesOnly = inFlightReadsChanges
            listJoins += 1
            let outcome = await running.value
            return changesOnly ? await refresh() : outcome
        }
        return await read(changes: false)
    }

    /// Reads the missions changed since the last read of the list, or every
    /// mission the first time. It leaves the other missions' counts as they
    /// were (a count moves with items and sessions, which change no
    /// mission), so it does for a screen that only names missions, and the
    /// dashboard still reads the whole list for itself.
    @discardableResult
    public func refreshChanges() async -> MissionsRefreshOutcome {
        // One list read at a time: both use `protectedSinceListStart`.
        while let running = inFlightRefresh {
            listJoins += 1
            _ = await running.value
        }
        guard !stopped else { return .stopped }
        return await read(changes: true)
    }

    private func read(changes: Bool) async -> MissionsRefreshOutcome {
        inFlightReadsChanges = changes
        var run: Task<MissionsRefreshOutcome, Never>!
        run = Task { [self] in
            let outcome = await readOnce(changes: changes)
            // Deregister with no suspension between the last line of the
            // run and the removal, and only if the slot still holds THIS
            // task — a `stop()` racing a `start()` + `refresh()` must not
            // let this task delete a newer registration on its way out.
            if inFlightRefresh == run { inFlightRefresh = nil }
            return outcome
        }
        inFlightRefresh = run
        return await run.value
    }

    private func readOnce(changes: Bool) async -> MissionsRefreshOutcome {
        guard changes else { return await readOnce(since: nil) }
        do {
            return await readOnce(since: try store.listWatermark(.missions))
        } catch {
            return .failed(MissionsRefreshFailure(error))
        }
    }

    /// `since` nil: the whole list.
    private func readOnce(since: Date?) async -> MissionsRefreshOutcome {
        // The dashboard needs the full list, unlike `ItemsSync`: the row
        // counts (`open_items`, `needs_you`, …) are server-side aggregates
        // over OTHER tables (item, milestone, mission_conversation), not
        // columns on `mission` itself. A `?since=` filtered on
        // `missions.updated_at` cannot see an item answered or closed. A
        // full `GET` is always right, but it can be megabytes, so it goes
        // out for a screen that draws the list (`ListScreens`), not on every
        // connect, and never for one that needs only the missions' names.
        //
        // The whole list covers every change noted before it.
        let changed = listChanged, ids = deferredMissionIDs
        if since == nil {
            listChanged = false
            deferredMissionIDs.removeAll()
        }
        var covered = since != nil
        defer {
            if !covered {
                listChanged = listChanged || changed
                deferredMissionIDs.formUnion(ids)
            }
        }
        // Fix round 2, H1: cleared right before the request so anything
        // a detail refresh writes from here on is provably "since this
        // list GET started," and therefore must survive the sweep below
        // even if this response predates it.
        protectedSinceListStart.removeAll()
        let start = recounts
        do {
            var query = MissionsListQuery()
            // A second of overlap, as for the items.
            query.since = since?.addingTimeInterval(-1)
            let decoded = try await api.listMissions(query)
            guard !stopped, !Task.isCancelled else { return .stopped }
            // A mission a concurrent detail refresh just wrote is newer than
            // this (now stale) response (fix round 2, H1), and one this
            // device merely failed to DECODE this time (`droppedIDs` — fix
            // round 2, addendum) is not gone: both are kept as they are.
            let keeping = protectedSinceListStart.union(decoded.droppedIDs)
            let watermark = ListWatermark.reached(by: decoded.missions.map(\.updatedAt), dropped: decoded.droppedIDs)
            if let since {
                guard try store.mergeMissionChanges(decoded.missions, since: since, keeping: keeping, closed: knownClosed,
                                                    recounting: recounted(since: start), watermark: watermark)
                else { return await readOnce(since: nil) }
            } else {
                // The complete list, so this write is authoritative and a
                // mission the server no longer returns must not linger
                // (CodeRabbit #209 MAJOR).
                try store.replaceMissions(decoded.missions, keeping: keeping, closed: knownClosed,
                                          recounting: recounted(since: start), watermark: watermark)
                covered = true
                hasReadList = true
                if !ids.isEmpty { for watcher in deferredWatchers.values { watcher.yield(ids) } }
            }
            setSupported(true)
            return .succeeded
        } catch JournalAPIError.notFound {
            // The journal has no /missions routes. Not a transport fault:
            // the server answered, and the tab hides itself.
            covered = true // there is no list to owe a read of
            setSupported(false)
            return .unsupported
        } catch where error.isDatabaseSuspension {
            Self.logger.notice("missions refresh deferred until the databases resume")
            listDeferredUntilResume = true
            return .stopped
        } catch {
            Self.logger.warning("missions refresh failed: \(error.localizedDescription, privacy: .public)")
            return .failed(MissionsRefreshFailure(error))
        }
    }

    /// `GET /missions/:id` — the mission row, its milestones, its open items
    /// and its conversations, all written in one pass. Called on a marker
    /// and whenever a mission page opens. Returns the outcome (MAJOR-4) so
    /// `MissionDetailViewModel.refresh()` can tell a transport failure from
    /// a quiet success and surface it — a swallowed failure here, combined
    /// with the page's optimistic "not on this device yet" placeholder,
    /// used to be a permanent, un-retryable dead end.
    @discardableResult
    public func refreshMission(id: String) async -> MissionsRefreshOutcome {
        if let running = inFlightRefetches[id] {
            refetchAgain.insert(id)
            // Test-only observability (internal, not private, so
            // `@testable` tests can await it): incremented the instant a
            // joiner registers against an in-flight run, so a test can
            // deterministically wait for that registration instead of
            // sleeping a fixed interval and hoping it happened in time
            // (CodeRabbit #209 fix round 2, M1).
            refetchJoins += 1
            return await running.value
        }
        let run = Task<MissionsRefreshOutcome, Never> { [self] in
            var outcome = await refreshMissionOnce(id: id)
            while refetchAgain.remove(id) != nil { outcome = await refreshMissionOnce(id: id) }
            // Deregister here, with no suspension between the final
            // `refetchAgain` check and the removal, so a joiner can never
            // await a task that has already finished AND deregistered.
            inFlightRefetches[id] = nil
            return outcome
        }
        inFlightRefetches[id] = run
        return await run.value
    }

    private func refreshMissionOnce(id: String) async -> MissionsRefreshOutcome {
        let start = recounts
        do {
            let detail = try await api.mission(id: id)
            guard !stopped else { return .stopped }
            // The detail's items are ordinary tracker rows carrying
            // `mission_id`; upserting them keeps the tracker cache and the
            // mission page in agreement without a second /items fetch.
            // Before the mission, whose needs-you count may be taken from them.
            if !detail.items.isEmpty { try store.upsertItems(detail.items) }
            let stored: Set<String> = [detail.mission.id]
            try store.upsertMissions([detail.mission], closed: knownClosed.intersection(stored),
                                     recounting: recounted(since: start).intersection(stored))
            try store.replaceMilestones(missionID: detail.mission.id, detail.milestones)
            try store.replaceMissionConversations(missionID: detail.mission.id, detail.conversations)
            // Fix round 2, H1: protects this id from a concurrent,
            // now-stale list refresh's sweep — see `protectedSinceListStart`.
            protectedSinceListStart.insert(detail.mission.id)
            setSupported(true)
            return .succeeded
        } catch JournalAPIError.notFound {
            // Unknown, or invisible to this caller. Not a support signal —
            // `refresh()` owns `isSupported` — and not a failure to surface
            // either: the page has nothing to retry into.
            Self.logger.notice("mission \(id, privacy: .public) not found or not visible")
            return .succeeded
        } catch where error.isDatabaseSuspension {
            Self.logger.notice("mission refetch \(id, privacy: .public) deferred until the databases resume")
            missionsDeferredUntilResume.insert(id)
            return .stopped
        } catch {
            Self.logger.warning("mission refetch \(id, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            return .failed(MissionsRefreshFailure(error))
        }
    }

    /// The user's own close. Throws so the view model can surface the real
    /// message; the returned row is written straight to the store so the
    /// page flips to "closed" without waiting for a marker round-trip.
    @discardableResult
    public func closeMission(id: String, summary: String) async throws -> Mission {
        let mission = try await api.closeMission(id: id, summary: summary)
        guard !stopped else { return mission }
        do {
            try store.upsertMissions([mission])
        } catch where error.isDatabaseSuspension {
            // The close itself succeeded on the journal; only this device's
            // copy is behind. Fetched again on resume, not reported.
            missionsDeferredUntilResume.insert(mission.id)
            return mission
        }
        // Fix round 5 (Bugbot): same reasoning as `refreshMissionOnce`'s
        // insert — an in-flight list GET issued before this close landed
        // can still be holding the OLDER, still-open snapshot when it
        // returns; without protecting this id, that (now stale) response
        // would overwrite the just-closed row. No suspension between the
        // upsert above and this insert.
        protectedSinceListStart.insert(mission.id)
        knownClosed.insert(mission.id)
        return mission
    }
}
