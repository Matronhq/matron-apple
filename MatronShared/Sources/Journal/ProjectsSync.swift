import Foundation
import os
import MatronModels
import MatronEvents

public enum ProjectsRefreshOutcome: Equatable, Sendable {
    case succeeded
    /// `GET /projects` 404: a journal that predates projects.
    case unsupported
    /// Nothing written and nothing to report: the sync was stopped, or the
    /// databases were suspended and the work waits for the resume.
    case stopped
    case failed(MissionsRefreshFailure)
}

public enum ProjectRefreshOutcome: Equatable, Sendable {
    /// The id the journal answered with — a merged project's TARGET.
    case loaded(projectID: String)
    case notFound
    /// As `ProjectsRefreshOutcome.stopped`, including a suspension.
    case stopped
    case failed(MissionsRefreshFailure)
}

/// Keeps the local project cache and conversation links fresh (spec
/// 2026-09-30 §4.2, §6). Cloned from `MissionsSync`: markers are
/// invalidation signals only, nothing they carry is written.
public actor ProjectsSync {
    private static let logger = Logger(subsystem: "chat.matron", category: "projects-sync")

    private let api: any ProjectsProviding
    private let store: JournalStore
    private let markers: @Sendable () -> AsyncStream<(convoID: String, marker: MissionMarker)>
    private let connectionStates: @Sendable () -> AsyncStream<SyncConnectionState>
    private var markerTask: Task<Void, Never>?
    private var stateTask: Task<Void, Never>?
    /// How each read of the pass went, in order.
    private var inFlightRefresh: Task<[ProjectsRefreshOutcome], Never>?
    /// The reads the running pass has begun.
    private var readsBegun = 0
    enum ListRead { case changes, whole }
    /// The read asked for while one runs: the running pass repeats ONCE,
    /// however many requests arrived (the marker flood rule). The whole
    /// list covers the changes, so it wins.
    private var nextRead: ListRead?
    var queuedReadForTesting: ListRead? { nextRead }
    /// Whether the journal sends only what changed when asked for that: an
    /// older one sends every project. Nil until it has answered.
    private var sendsChanges: Bool?
    /// Ids a detail fetch wrote since the current list GET
    /// started — kept by `replaceProjects` (same race as `MissionsSync` H1).
    private var protectedSinceListStart: Set<String> = []
    /// Conversation id → number of on-screen chat views showing it. Fix
    /// round 1: survives `stop()`/`start()` (a reconnect) on purpose — a
    /// chat that never left the screen must keep refetching its links once
    /// the marker stream resumes, with no `beginWatching` call to redo it.
    private var watched: [String: Int] = [:]
    private var inFlightLinks: [String: Task<Void, Never>] = [:]
    private var linksAgain: Set<String> = []
    /// Fix round 1: per-project detail coalescing, mirroring
    /// `MissionsSync.inFlightRefetches` — an out-of-order or merely slower
    /// second response for the SAME id must not race the first.
    private var inFlightDetails: [String: Task<ProjectRefreshOutcome, Never>] = [:]
    private var detailAgain: Set<String> = []
    /// Test-only observability seam — see the increment site in
    /// `refreshProject(id:)`. Not private, so `@testable` tests can await it.
    private(set) var detailJoins = 0
    /// The same for list reads asked for while another ran.
    private(set) var listJoins = 0
    public private(set) var isSupported = true
    private var supportedContinuations: [UUID: AsyncStream<Bool>.Continuation] = [:]
    /// Set by `stop()`, cleared by `start()`. Every write site re-checks it
    /// immediately after its await, so a call suspended in the network when
    /// sign-out lands cannot resume and write into a wiped store. Not
    /// private, so a test can poll it (`waitUntil { await sync.stopped }`)
    /// instead of sleeping a fixed interval to synchronize with `stop()`'s
    /// synchronous prefix.
    private(set) var stopped = false
    /// Work whose store write the suspended databases refused (the app was
    /// backgrounded while its fetch was in the network) — the list, project
    /// details and conversation links. `databasesResumed()` fetches them
    /// again. Same rule as `MissionsSync`.
    private var listDeferredUntilResume = false
    private var projectsDeferredUntilResume: Set<String> = []
    /// Paces the list re-read on reconnect and on return to the front.
    private let pacer: RefreshPacer
    /// Whether anything on screen draws the list (as in `MissionsSync`).
    private let listScreens: ListScreens
    /// Projects asked for on their own because the store did not hold them.
    private var unknownAsked: Set<String> = []
    var hasDeferredChangesForTesting: Bool { listChanged }
    private var foregroundTask: Task<Void, Never>?
    /// Whether the socket is replaying what this device missed.
    private var catchingUp = false
    /// A mission event landed while the list was not being kept current
    /// event by event (during a catch-up, in the background, or with no
    /// screen drawing the list): the next re-read goes out whatever the
    /// pacer's interval.
    private var listChanged = false
    private var linksDeferredUntilResume: Set<String> = []
    /// Mission rows the journal returned from `setMissionProject` whose
    /// write was refused. Kept and written on resume rather than re-fetched:
    /// an unfiled mission is in no project, so no project detail would
    /// carry it, and this sync has no mission fetch of its own.
    private var missionRowsDeferredUntilResume: [String: Mission] = [:]

    public init(api: any ProjectsProviding, store: JournalStore,
                markers: @escaping @Sendable () -> AsyncStream<(convoID: String, marker: MissionMarker)>,
                connectionStates: @escaping @Sendable () -> AsyncStream<SyncConnectionState>,
                pacer: RefreshPacer = RefreshPacer(), listScreens: ListScreens = ListScreens(showing: true)) {
        self.api = api; self.store = store; self.markers = markers; self.connectionStates = connectionStates
        self.pacer = pacer
        self.listScreens = listScreens
    }

    // MARK: Support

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

    // MARK: Lifetime

    public func start() {
        stopped = false
        guard markerTask == nil else { return }
        let markers = markers()
        markerTask = Task { [weak self] in
            for await (convoID, _) in markers {
                guard let self else { return }
                await self.markerLanded(convoID: convoID)
            }
        }
        let states = connectionStates()
        stateTask = Task { [weak self] in
            for await state in states {
                guard let self else { return }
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

    /// Fix round 1 (Important): cancels every in-flight run BEFORE awaiting
    /// it, mirroring `MissionsSync.stop` — the order matters, not just the
    /// presence of the calls. Without cancelling first, a `start()` fired
    /// while `stop()` is still suspended here (a real window: `stop()`
    /// yields at the first `await` below, and the actor is free again
    /// until it resumes) resets the shared `stopped` flag back to `false`
    /// before a gated fetch resolves — at that point `Task.isCancelled` on
    /// the specific, already-cancelled run is the ONLY thing left standing
    /// between a stale response and the store, because it is permanent
    /// once set and cannot be undone by that later `start()` (same
    /// reasoning as `ItemsSync`'s `testStopCancelsInFlightRefreshSo…` fix).
    /// `watched` is deliberately NOT cleared here — see its declaration.
    public func stop() async {
        stopped = true
        let mt = markerTask, st = stateTask, ft = foregroundTask
        markerTask = nil; stateTask = nil; foregroundTask = nil
        mt?.cancel(); st?.cancel(); ft?.cancel()
        let refresh = inFlightRefresh
        refresh?.cancel()
        let links = Array(inFlightLinks.values)
        for t in links { t.cancel() }
        let details = Array(inFlightDetails.values)
        for t in details { t.cancel() }
        await mt?.value; await st?.value; await ft?.value
        _ = await refresh?.value
        for t in links { await t.value }
        for t in details { await t.value }
    }

    /// The host resumed the databases (iOS foregrounding). Re-runs every
    /// fetch whose write was refused while they were suspended.
    public func databasesResumed() async {
        guard !stopped else { return }
        let list = listDeferredUntilResume
        let ids = projectsDeferredUntilResume
        let convos = linksDeferredUntilResume
        let rows = missionRowsDeferredUntilResume
        listDeferredUntilResume = false
        projectsDeferredUntilResume.removeAll()
        linksDeferredUntilResume.removeAll()
        missionRowsDeferredUntilResume.removeAll()
        if !rows.isEmpty {
            do {
                _ = try writeUnlessSuspended({ try store.upsertMissions(Array(rows.values)) },
                                             orDefer: { missionRowsDeferredUntilResume.merge(rows) { new, _ in new } })
            } catch {
                Self.logger.warning("deferred mission rows failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        if list { await refreshForScreens() }
        for id in ids.sorted() { _ = await refreshProject(id: id) }
        for convoID in convos.sorted() { await refreshConversationMissions(convoID: convoID) }
    }

    /// Runs a store write for a fetch or an action the journal has already
    /// answered. A suspension refusal is deferred to the resume (`deferral`
    /// records what to fetch again) and reported as `false`; any other
    /// error throws.
    private func writeUnlessSuspended(_ write: () throws -> Void,
                                      orDefer deferral: () -> Void) throws -> Bool {
        do {
            try write()
            return true
        } catch where error.isDatabaseSuspension {
            Self.logger.notice("projects write deferred until the databases resume")
            deferral()
            return false
        }
    }

    /// Never awaits the fetches it starts: the marker loop must keep
    /// draining so a flood collapses into one repeat (`refreshAgain`).
    private func markerLanded(convoID: String) {
        if watched[convoID, default: 0] > 0 {
            Task { await self.refreshConversationMissions(convoID: convoID) }
        }
        // Replayed in a catch-up, landed in the background, or nothing on
        // screen draws the list: the one list re-read after it covers every
        // such event.
        if catchingUp || !pacer.isAppActive || !listScreens.isShowing {
            listChanged = true
            return
        }
        if inFlightRefresh != nil { nextRead = .whole } else { Task { await self.refresh() } }
    }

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

    private var isStoreEmpty: Bool { (try? store.hasProjects()) == false }

    /// The session has started: reads the list only when a screen draws it
    /// or this device holds no projects at all. A screen that comes up
    /// later reads it itself (`refresh()`).
    public func refreshAtLaunch() async -> ProjectsRefreshOutcome {
        guard listScreens.isShowing || isStoreEmpty else { return .stopped }
        return await refresh()
    }

    /// Fetches one project this device has not heard of, for a page that
    /// names it: the list that would bring it is read only for the screens
    /// that draw it. Asked until the journal answers, then not again.
    public func loadProjectIfUnknown(id: String) async {
        guard !stopped, isSupported, !unknownAsked.contains(id) else { return }
        do { guard try store.project(id: id) == nil else { return } } catch { return }
        unknownAsked.insert(id)
        switch await refreshProject(id: id) {
        case .loaded, .notFound: break
        case .failed, .stopped: unknownAsked.remove(id)
        }
    }

    /// The list re-read on reconnect and on return to the front: paced,
    /// unless a mission event landed meanwhile, and only for a screen that
    /// draws it.
    private func refreshListIfDue() async {
        guard !stopped, listScreens.isShowing || isStoreEmpty, pacer.take(changed: listChanged) else { return }
        listChanged = false
        if case .failed = await refresh() {
            pacer.reset()
            listChanged = true
        }
    }

    // MARK: List

    /// Reads every project, for a screen that draws them all with their
    /// counts.
    @discardableResult
    public func refresh() async -> ProjectsRefreshOutcome { await read(.whole) }

    /// Reads the projects changed since the last read of the list, or every
    /// project the first time. It leaves the other projects' counts as they
    /// were (a count moves with items and sessions, which change no
    /// project), so it does for a screen that only names projects.
    @discardableResult
    public func refreshChanges() async -> ProjectsRefreshOutcome { await read(.changes) }

    /// `refreshChanges()` for a page that only offers projects in a menu:
    /// not when that would download every project.
    public func refreshForMenu() async {
        guard isSupported, sendsChanges != false, (try? store.listWatermark(.projects)) ?? nil != nil else { return }
        await refreshChanges()
    }

    /// The whole list for a screen that draws the counts, else what changed:
    /// after a write made here, or one the suspended databases refused.
    private func refreshForScreens() async {
        _ = await read(listScreens.isShowing ? .whole : .changes)
    }

    private func read(_ kind: ListRead) async -> ProjectsRefreshOutcome {
        guard !stopped else { return .stopped }
        if let running = inFlightRefresh {
            if nextRead != .whole { nextRead = kind }
            listJoins += 1
            // The read that answers this caller is the next to begin.
            let own = readsBegun
            let outcomes = await running.value
            return own < outcomes.count ? outcomes[own] : .stopped
        }
        readsBegun = 1
        var run: Task<[ProjectsRefreshOutcome], Never>!
        run = Task { [self] in
            var outcomes = [await readOnce(kind)]
            while let next = nextRead, !stopped {
                nextRead = nil
                readsBegun += 1
                outcomes.append(await readOnce(next))
            }
            if inFlightRefresh == run { inFlightRefresh = nil }
            return outcomes
        }
        inFlightRefresh = run
        return await run.value[0]
    }

    private func readOnce(_ kind: ListRead) async -> ProjectsRefreshOutcome {
        guard kind == .changes else { return await readOnce(since: nil) }
        do {
            return await readOnce(since: try store.listWatermark(.projects))
        } catch {
            return .failed(MissionsRefreshFailure(error))
        }
    }

    /// `since` nil: the whole list.
    private func readOnce(since: Date?) async -> ProjectsRefreshOutcome {
        protectedSinceListStart.removeAll()
        // Only the whole list covers every change noted before it.
        let changed = listChanged
        if since == nil { listChanged = false }
        var covered = since != nil
        defer { if !covered { listChanged = listChanged || changed } }
        do {
            // A second of overlap, as for the items.
            let decoded = try await api.listProjects(since: since?.addingTimeInterval(-1))
            guard !stopped, !Task.isCancelled else { return .stopped }
            let keeping = protectedSinceListStart.union(decoded.droppedIDs)
            let watermark = ListWatermark.reached(by: decoded.projects.map(\.updatedAt), dropped: decoded.droppedIDs)
            if since != nil { sendsChanges = decoded.isPartial }
            if let since, decoded.isPartial {
                guard try store.mergeProjectChanges(decoded.projects, since: since, keeping: keeping, watermark: watermark)
                else { return await readOnce(since: nil) }
            } else {
                try store.replaceProjects(decoded.projects, keeping: keeping, watermark: watermark)
                covered = true
            }
            setSupported(true)
            return .succeeded
        } catch JournalAPIError.notFound {
            covered = true // there is no list to owe a read of
            setSupported(false)
            return .unsupported
        } catch where error.isDatabaseSuspension {
            Self.logger.notice("projects refresh deferred until the databases resume")
            listDeferredUntilResume = true
            return .stopped
        } catch {
            Self.logger.warning("projects refresh failed: \(error.localizedDescription, privacy: .public)")
            return .failed(MissionsRefreshFailure(error))
        }
    }

    // MARK: One project

    /// R1 (preflight 2026-09-30-projects-apple): `ProjectDetail` carries no
    /// `needsYou` — the journal's project-detail item rows are slim (no
    /// `created_at`), so decoding them would let an authoritative upsert
    /// overwrite a fully-synced cached item with one missing fields. The
    /// project page reads needs-you from the item cache `ItemsSync` fills.
    ///
    /// Fix round 1: coalesced per id, mirroring `MissionsSync.refreshMission`
    /// — a joiner awaits the SAME in-flight run rather than issuing its own
    /// concurrent GET, and the running pass repeats once more for it. This
    /// closes an out-of-order window: two independently-ordered detail
    /// fetches for the same id could otherwise land in whichever order the
    /// network happened to deliver them, letting an older response win.
    @discardableResult
    public func refreshProject(id: String) async -> ProjectRefreshOutcome {
        guard !stopped else { return .stopped }
        if let running = inFlightDetails[id] {
            detailAgain.insert(id)
            detailJoins += 1
            return await running.value
        }
        let run = Task<ProjectRefreshOutcome, Never> { [self] in
            var outcome = await refreshProjectOnce(id: id)
            while detailAgain.remove(id) != nil { outcome = await refreshProjectOnce(id: id) }
            inFlightDetails[id] = nil
            return outcome
        }
        inFlightDetails[id] = run
        return await run.value
    }

    private func refreshProjectOnce(id: String) async -> ProjectRefreshOutcome {
        do {
            let detail = try await api.project(id: id)
            guard !stopped, !Task.isCancelled else { return .stopped }
            try store.upsertProjects([detail.project])
            try store.setProjectSessionsByBox(id: detail.project.id, detail.sessionsByBox)
            try store.upsertMissions(detail.missions)
            try store.upsertMilestones(detail.recentMilestones)
            // Projects view v2: the roll-up's first pages. Its milestone
            // rows are full milestones, cached like `recentMilestones`.
            if let feed = detail.feed {
                try store.setProjectFeed(id: detail.project.id, feed)
                try store.upsertMilestones(feed.milestones.rows.map(\.milestone))
            }
            // Same race as `refreshOnce`'s `protectedSinceListStart`: an
            // in-flight list GET issued before this landed must not let its
            // (now stale) response revert or delete what was just written.
            protectedSinceListStart.insert(detail.project.id)
            return .loaded(projectID: detail.project.id)
        } catch JournalAPIError.notFound {
            return .notFound
        } catch where error.isDatabaseSuspension {
            Self.logger.notice("project \(id, privacy: .public) refresh deferred until the databases resume")
            projectsDeferredUntilResume.insert(id)
            return .stopped
        } catch {
            Self.logger.warning("project \(id, privacy: .public) refresh failed: \(error.localizedDescription, privacy: .public)")
            return .failed(MissionsRefreshFailure(error))
        }
    }

    // MARK: Feed pages

    /// `GET /projects/:id/feed`, passed straight through: pages past the
    /// first are the caller's to keep (the project page holds them in
    /// memory), so nothing here touches the store.
    public func projectFeed(id: String, kind: ProjectFeedKind, before: String?,
                            limit: Int? = nil) async throws -> ProjectFeedSlice {
        try await api.projectFeed(id: id, kind: kind, before: before, limit: limit)
    }

    // MARK: Conversation links (the header chip)

    /// A chat view came on screen. Counted, so two windows on one
    /// conversation keep it watched until both leave. Returns at once; the
    /// first fetch runs in the background.
    public func beginWatching(convoID: String) {
        guard !stopped else { return }
        watched[convoID, default: 0] += 1
        Task { await self.refreshConversationMissions(convoID: convoID) }
    }

    public func endWatching(convoID: String) {
        guard let n = watched[convoID] else { return }
        watched[convoID] = n <= 1 ? nil : n - 1
    }

    public func refreshConversationMissions(convoID: String) async {
        guard !stopped else { return }
        if let running = inFlightLinks[convoID] {
            linksAgain.insert(convoID)
            await running.value
            return
        }
        let run = Task { [self] in
            await refreshLinksOnce(convoID)
            while linksAgain.remove(convoID) != nil { await refreshLinksOnce(convoID) }
            inFlightLinks[convoID] = nil
        }
        inFlightLinks[convoID] = run
        await run.value
    }

    /// Skips the network once `GET /projects` has answered 404 (pr3-review
    /// M5): an old journal has no `/conversations/:id/missions` either, so
    /// every chat open and every marker in a watched chat would cost a
    /// round trip that 404s. Only that 404 flips `isSupported` (a transient
    /// list failure leaves it alone), and the next successful list refresh
    /// flips it back, so links resume on their own.
    private func refreshLinksOnce(_ convoID: String) async {
        guard !stopped, isSupported else { return }
        do {
            let links = try await api.conversationMissions(convoID: convoID)
            guard !stopped, !Task.isCancelled else { return }
            try store.replaceConversationMissionLinks(convoID: convoID, links)
            for id in Set(links.compactMap(\.mission.projectID)).sorted() {
                Task { await self.loadProjectIfUnknown(id: id) }
            }
        } catch JournalAPIError.notFound {
            // An old journal, or a conversation it doesn't know: the local
            // derivation in `missionsStream(convoID:)` stands.
        } catch where error.isDatabaseSuspension {
            linksDeferredUntilResume.insert(convoID)
        } catch {
            Self.logger.warning("links \(convoID, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: Writes (interactive; each throws its real message)

    public func mergeProject(id: String, into: String) async throws {
        try await api.mergeProject(id: id, into: into)
        guard !stopped else { return }
        await refreshForScreens()
        _ = await refreshProject(id: into)
    }

    /// The journal holds the new title; the list and the project are read
    /// again so the store's rows are the journal's.
    public func renameProject(id: String, title: String) async throws {
        try await api.renameProject(id: id, title: title)
        guard !stopped else { return }
        await refreshForScreens()
        _ = await refreshProject(id: id)
    }

    /// Closes the project, then reads the list and the project again. A
    /// project that was closed already (on another device, say) is what
    /// was asked for, so that is no error: the reads catch this device up.
    public func closeProject(id: String, summary: String) async throws {
        do {
            try await api.closeProject(id: id, summary: summary)
        } catch ProjectCloseError.alreadyClosed {
            // Nothing to write; fall through to the reads.
        }
        guard !stopped else { return }
        await refreshForScreens()
        _ = await refreshProject(id: id)
    }

    @discardableResult
    public func setMissionProject(missionID: String, project: String?) async throws -> Mission {
        let mission = try await api.setMissionProject(missionID: missionID, project: project)
        guard !stopped else { return mission }
        guard try writeUnlessSuspended({ try store.upsertMissions([mission]) },
                                       orDefer: {
            missionRowsDeferredUntilResume[mission.id] = mission
            listDeferredUntilResume = true
        }) else { return mission }
        Task { await self.refreshForScreens() }
        return mission
    }
}
