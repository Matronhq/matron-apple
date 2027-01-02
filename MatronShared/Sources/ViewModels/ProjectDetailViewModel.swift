import Foundation
import Observation
import MatronModels
import MatronJournal

/// Backs one project page (spec 2026-09-30 §2 "Project page"). Everything
/// it shows comes from the store; `refresh()` fills the store from
/// `GET /projects/:id` and then refreshes the open missions' details so
/// their session chips have conversations to draw.
///
/// A project that was merged away redirects to its target two ways (spec
/// §4.2): the cached row is closed with `merged_into` (works offline, and
/// the instant a list refresh lands), or `GET /projects/:id` answers with
/// the target's detail — `ProjectsSync.refreshProject` reports the id the
/// journal answered with, so a different id is the redirect.
@MainActor @Observable
public final class ProjectDetailViewModel {
    public static let recentMilestoneCount = 5
    /// A re-appear this soon after the page's last completed detail pass
    /// re-reads only the project (pr3-review M6) — the dashboard's
    /// `detailFanOutThrottle`, for the same reason: Back from each mission
    /// page would otherwise re-fetch every open mission's detail.
    public static let detailRefreshThrottle = MissionsDashboardViewModel.detailFanOutThrottle

    /// The project shown. Changes when the project turns out to have been
    /// merged into another (spec §4.2 redirect), or after a merge from here.
    public private(set) var projectID: String
    public private(set) var page: ProjectPageModel?
    /// The journal says there is no such project and nothing is cached.
    public private(set) var isMissing = false
    /// The last `GET /projects/:id` failed and there is nothing cached to
    /// show (pr4-review I1, Bugbot 281-2). Hosts draw "Couldn't load this
    /// project" with a Try again that calls `refresh()`, instead of a
    /// spinner that only the next tick could end. Cleared when a load
    /// succeeds, when the store delivers the project, and while `refresh()`
    /// retries (the host shows its spinner meanwhile).
    public private(set) var loadFailed = false
    public private(set) var isBusy = false
    /// A failed user action (merge, move, add). Background refreshes never
    /// set it: a failed refresh keeps the page on screen silently, or sets
    /// `loadFailed` when there is none.
    public var error: String?
    /// Feed kinds with a `loadMore(kind:)` in flight — the host's spinner.
    public private(set) var loadingMore: Set<ProjectFeedKind> = []

    @ObservationIgnored private var project: Project?
    @ObservationIgnored private var missions: [Mission] = []
    @ObservationIgnored private var needsYou: [TrackerItem] = []
    @ObservationIgnored private var openItems: [TrackerItem] = []
    @ObservationIgnored private var milestones: [Milestone] = []
    @ObservationIgnored private var sessionsByBox: [String: Int] = [:]
    /// The detail's first page of each kind, from the store.
    @ObservationIgnored private var feed: ProjectFeed?
    /// Pages past the first that `loadMore(kind:)` fetched, merged.
    @ObservationIgnored private var more = FeedPagesLoaded()
    /// Bumped whenever a kind's first page changes: a page fetched before
    /// that is dropped.
    @ObservationIgnored private var feedGeneration: [ProjectFeedKind: Int] = [:]
    @ObservationIgnored private var reloadTasks: [ProjectFeedKind: Task<Void, Never>] = [:]
    @ObservationIgnored private var openProjects: [Project] = []
    @ObservationIgnored private var unfiled: [Mission] = []
    @ObservationIgnored private var projectTasks: [Task<Void, Never>] = []
    @ObservationIgnored private var sharedTasks: [Task<Void, Never>] = []
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var tickTask: Task<Void, Never>?
    /// Between `start()` and `stop()`: the page is on screen.
    @ObservationIgnored private var isStarted = false
    @ObservationIgnored private let store: any ProjectsStoreReading
    @ObservationIgnored private let projects: any ProjectsSyncing
    @ObservationIgnored private let missionsSync: any MissionsSyncing
    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored private let refreshInterval: Duration
    /// The project whose open missions' details were last fetched in full,
    /// and when that pass completed: the throttle's clock (same pattern as
    /// `MissionsDashboardViewModel.lastDetailFanOutCompletedAt`). A pass a
    /// `stop()` cancelled never sets it.
    @ObservationIgnored private var lastDetailPass: (projectID: String, completedAt: Date)?

    /// Test seam: whether the missions stream has delivered anything.
    var hasMissions: Bool { !missions.isEmpty }

    /// `refreshInterval` is preflight R4's tick: while the page is visible
    /// the project is re-read at the dashboard's roster cadence, because
    /// project PATCH, status, close and merge emit no marker.
    public init(projectID: String, store: any ProjectsStoreReading, projects: any ProjectsSyncing,
                missions: any MissionsSyncing, now: @escaping @Sendable () -> Date = { Date() },
                refreshInterval: Duration = .seconds(60)) {
        self.projectID = projectID; self.store = store; self.projects = projects
        self.missionsSync = missions; self.now = now; self.refreshInterval = refreshInterval
    }

    /// The page appeared: subscribe, refresh once (R4 "on appear"), then
    /// re-read the project on every tick until `stop()`. The appear's
    /// mission-detail pass is throttled (`detailRefreshThrottle`).
    public func start() {
        stop()
        isStarted = true
        sharedTasks.append(observe(store.projectsStream()) { $0.openProjects = $1.filter { $0.state == .open } })
        sharedTasks.append(observe(store.unfiledOpenMissionsStream()) { $0.unfiled = $1 })
        sharedTasks.append(Task { [weak self] in
            guard let changed = await self?.missionsSync.deferredMissionsRead() else { return }
            for await ids in changed {
                guard !Task.isCancelled else { return }
                await self?.refreshChangedMissions(ids)
            }
        })
        observeProject()
        refreshTask = Task { [weak self] in await self?.refreshOnAppear() }
        let interval = refreshInterval
        tickTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, let self else { return }
                await self.refreshProject()
            }
        }
    }

    public func stop() {
        isStarted = false
        for t in projectTasks + sharedTasks { t.cancel() }
        projectTasks = []; sharedTasks = []
        refreshTask?.cancel(); refreshTask = nil
        tickTask?.cancel(); tickTask = nil
        // An interrupted re-read leaves its kind's loaded pages unreconciled,
        // and a restart sees an unchanged first page so never resumes it:
        // drop them, and paging starts again from the first page's cursor.
        for (kind, t) in reloadTasks {
            t.cancel()
            feedGeneration[kind, default: 0] += 1
            loadingMore.remove(kind)
            setLoaded(kind, [])
        }
        reloadTasks = [:]
        rebuild()
    }

    private func observeProject() {
        for t in projectTasks { t.cancel() }
        let id = projectID
        projectTasks = [
            observe(store.projectStream(id: id)) { vm, project in
                if let project, project.state == .closed, let target = project.mergedInto, target != id {
                    vm.redirect(to: target)
                } else {
                    vm.project = project
                }
            },
            observe(store.missionsStream(projectID: id)) { $0.missions = $1 },
            observe(store.needsYouItemsStream(projectID: id)) { $0.needsYou = $1 },
            observe(store.openItemsStream(projectID: id)) { $0.openItems = $1 },
            observe(store.recentMilestonesStream(projectID: id, limit: Self.recentMilestoneCount)) { $0.milestones = $1 },
            observe(store.projectSessionsByBoxStream(id: id)) { $0.sessionsByBox = $1 },
            observe(store.projectFeedStream(id: id)) { $0.feedDelivered($1) },
        ]
    }

    private func observe<Value: Sendable>(_ stream: AsyncStream<Value>,
                                          _ apply: @escaping @MainActor (ProjectDetailViewModel, Value) -> Void) -> Task<Void, Never> {
        Task { [weak self] in
            for await value in stream {
                guard let self, !Task.isCancelled else { return }
                apply(self, value)
                self.rebuild()
            }
        }
    }

    /// The cached row says this project was merged away: follow it, and
    /// fetch the target so its page fills even if nothing of it is cached.
    private func redirect(to target: String) {
        switchTo(target)
        guard isStarted else { return }
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in await self?.refresh() }
    }

    private func switchTo(_ id: String) {
        guard id != projectID else { return }
        projectID = id
        project = nil; missions = []; needsYou = []; openItems = []; milestones = []; sessionsByBox = [:]
        feed = nil; more = FeedPagesLoaded(); loadingMore = []
        for t in reloadTasks.values { t.cancel() }
        reloadTasks = [:]
        page = nil
        isMissing = false
        loadFailed = false
        if isStarted { observeProject() }
    }

    private func rebuild() {
        guard let project else {
            if page != nil { page = nil }
            return
        }
        if loadFailed { loadFailed = false }
        var byMission: [String: [TrackerItem]] = [:]
        for item in needsYou { if let id = item.missionID { byMission[id, default: []].append(item) } }
        // Preflight R5: the journal refuses a merge from, or filing into, a
        // closed project, so a closed page offers neither. Moving a mission
        // out into an open project is still allowed (only a closed target
        // is refused), so `moveTargets` is not gated.
        let isOpen = project.state == .open
        let next = ProjectPageModel(
            project: project,
            missions: ProjectsHomeAssembly.missionRows(missions, needsYouItems: byMission, now: now()),
            closedMissions: missions.filter { $0.state == .closed },
            needsYou: needsYou, openItems: openItems, recentMilestones: milestones,
            missionNums: Dictionary(missions.map { ($0.id, $0.num) }, uniquingKeysWith: { first, _ in first }),
            sessionsByBox: sessionsByBox,
            mergeTargets: isOpen ? openProjects.filter { $0.id != project.id } : [],
            moveTargets: openProjects,
            unfiledMissions: isOpen ? unfiled : [],
            decisions: Self.merged(feed?.decisions, more.decisions),
            files: Self.merged(feed?.files, more.files),
            milestonesPage: Self.merged(feed?.milestones, more.milestones),
            hasFeed: feed != nil)
        if page != next { page = next }
    }

    // MARK: Feed (decisions, files, milestones)

    /// Pages past the first, per kind; `nil` until `loadMore` fetched one.
    /// Each holds every row fetched so far and the newest answer's total
    /// and cursor.
    struct FeedPagesLoaded {
        var decisions: ProjectFeedPage<ProjectDecision>?
        var files: ProjectFeedPage<ProjectFile>?
        var milestones: ProjectFeedPage<ProjectMilestone>?
    }

    /// The first page then the loaded rows. The total is the first page's:
    /// the minute tick keeps it the freshest (a loaded page's total dates
    /// from when it was fetched).
    private static func merged<Row>(_ first: ProjectFeedPage<Row>?, _ more: ProjectFeedPage<Row>?) -> ProjectFeedPage<Row> {
        let first = first ?? ProjectFeedPage()
        guard let more else { return first }
        var out = first.appending(more)
        out.total = first.total
        return out
    }

    /// A new first page of a kind re-reads that kind's loaded pages from
    /// the new cursor, to the same depth, so the list neither snaps back to
    /// one page on the minute tick (PR 294 review) nor guesses which rows a
    /// change pushed off and which went away (a reopened question, a
    /// deleted file): earlier versions guessed, and Bugbot kept finding
    /// rows that came back. Until the re-read lands the old loaded rows
    /// stay on screen; if it fails they go, and `loadMore` starts from the
    /// new cursor. A new first page with no cursor is complete on its own.
    private func feedDelivered(_ next: ProjectFeed?) {
        let old = feed
        feed = next
        for kind in ProjectFeedKind.allCases where Self.firstPageChanged(kind, old, next) {
            feedGeneration[kind, default: 0] += 1
            reloadTasks[kind]?.cancel(); reloadTasks[kind] = nil
            loadingMore.remove(kind)
            let depth = loadedCount(kind)
            guard depth > 0, let cursor = Self.firstCursor(kind, next) else {
                setLoaded(kind, [])
                continue
            }
            reload(kind, depth: depth, from: cursor)
        }
    }

    /// The journal's largest page (FEED_LIMIT_MAX).
    static let feedPageMax = 100

    private func reload(_ kind: ProjectFeedKind, depth: Int, from cursor: String) {
        let id = projectID, generation = feedGeneration[kind, default: 0], projects = projects
        loadingMore.insert(kind)
        reloadTasks[kind] = Task { [weak self] in
            var slices: [ProjectFeedSlice] = []
            var next: String? = cursor, got = 0
            do {
                while let before = next, got < depth {
                    let slice = try await projects.projectFeed(id: id, kind: kind, before: before,
                                                               limit: min(depth - got, Self.feedPageMax))
                    guard slice.rowCount > 0 else { break }
                    slices.append(slice); got += slice.rowCount; next = slice.nextBefore
                }
            } catch {
                slices = []
            }
            guard let self, !Task.isCancelled, id == self.projectID,
                  self.feedGeneration[kind, default: 0] == generation else { return }
            self.reloadTasks[kind] = nil
            self.loadingMore.remove(kind)
            self.setLoaded(kind, slices)
            self.rebuild()
        }
    }

    private static func firstPageChanged(_ kind: ProjectFeedKind, _ a: ProjectFeed?, _ b: ProjectFeed?) -> Bool {
        switch kind {
        case .decisions: return a?.decisions != b?.decisions
        case .files: return a?.files != b?.files
        case .milestones: return a?.milestones != b?.milestones
        }
    }

    private static func firstCursor(_ kind: ProjectFeedKind, _ feed: ProjectFeed?) -> String? {
        switch kind {
        case .decisions: return feed?.decisions.nextBefore
        case .files: return feed?.files.nextBefore
        case .milestones: return feed?.milestones.nextBefore
        }
    }

    private func loadedCount(_ kind: ProjectFeedKind) -> Int {
        switch kind {
        case .decisions: return more.decisions?.rows.count ?? 0
        case .files: return more.files?.rows.count ?? 0
        case .milestones: return more.milestones?.rows.count ?? 0
        }
    }

    /// Replaces the kind's loaded pages with `slices`, in order.
    private func setLoaded(_ kind: ProjectFeedKind, _ slices: [ProjectFeedSlice]) {
        switch kind {
        case .decisions: more.decisions = nil
        case .files: more.files = nil
        case .milestones: more.milestones = nil
        }
        slices.forEach(append)
    }

    private func append(_ slice: ProjectFeedSlice) {
        switch slice {
        case .decisions(let page): more.decisions = more.decisions.map { $0.appending(page) } ?? page
        case .files(let page): more.files = more.files.map { $0.appending(page) } ?? page
        case .milestones(let page): more.milestones = more.milestones.map { $0.appending(page) } ?? page
        }
    }

    /// The cursor `loadMore(kind:)` pages on from: the last loaded page's,
    /// else the first page's. `nil` when every row is loaded (or there is
    /// no feed yet).
    func nextBefore(_ kind: ProjectFeedKind) -> String? {
        switch kind {
        case .decisions: return more.decisions.map(\.nextBefore) ?? feed?.decisions.nextBefore
        case .files: return more.files.map(\.nextBefore) ?? feed?.files.nextBefore
        case .milestones: return more.milestones.map(\.nextBefore) ?? feed?.milestones.nextBefore
        }
    }

    /// Fetches the next (older) page of `kind` and appends it to the page
    /// model. Does nothing once the kind's `nextBefore` is nil, or while a
    /// load of that kind is in flight.
    ///
    /// The pages it fetches are kept in memory only, for as long as this
    /// view model lives: the store holds just the detail's first page of
    /// each kind. A page that lands after the page moved to another
    /// project, or after a refresh replaced the kind's first page, is
    /// dropped. Returns whether a page was appended; a failure is not an
    /// `error` alert (a host may call this on scroll), so the host decides.
    @discardableResult
    public func loadMore(kind: ProjectFeedKind) async -> Bool {
        guard let cursor = nextBefore(kind), !loadingMore.contains(kind) else { return false }
        let id = projectID, generation = feedGeneration[kind, default: 0]
        loadingMore.insert(kind)
        defer { if id == projectID, feedGeneration[kind, default: 0] == generation { loadingMore.remove(kind) } }
        let slice: ProjectFeedSlice
        do { slice = try await projects.projectFeed(id: id, kind: kind, before: cursor, limit: nil) }
        catch { return false }
        guard id == projectID, feedGeneration[kind, default: 0] == generation, nextBefore(kind) == cursor else { return false }
        append(slice)
        rebuild()
        return true
    }

    /// The Latest feed's "Show more" once every loaded row shows: the next
    /// page of every kind that still has one, fetched together (the feed's
    /// horizon moves only when the kind that sets it loads, and which kind
    /// that is changes as pages land). Kinds already loading are left to it.
    public func loadMoreActivity() async {
        guard let page else { return }
        let kinds = ProjectActivity.kindsWithMore(page).filter { !loadingMore.contains($0) }
        await withTaskGroup(of: Void.self) { group in
            for kind in kinds {
                group.addTask { @MainActor [weak self] in _ = await self?.loadMore(kind: kind) }
            }
        }
    }

    /// Re-reads the project, follows a server redirect, then refreshes the
    /// open missions' details. Never throttled.
    public func refresh() async {
        if loadFailed { loadFailed = false }
        guard await refreshProject() else { return }
        await refreshOpenMissionDetails()
    }

    /// `refresh()`, except that within `detailRefreshThrottle` of this
    /// project's last completed detail pass only the project is re-read.
    /// A server redirect still gets its detail pass: the target's missions
    /// are a different page's, and the throttle is per project.
    private func refreshOnAppear() async {
        let id = projectID
        let throttled = lastDetailPass.map {
            $0.projectID == id && now().timeIntervalSince($0.completedAt) < Self.detailRefreshThrottle
        } ?? false
        guard throttled else { return await refresh() }
        guard await refreshProject(), projectID != id else { return }
        await refreshOpenMissionDetails()
    }

    /// `GET /projects/:id` for the current id. Returns whether it loaded.
    /// An answer for an id the page has since left (a merge from here, an
    /// earlier redirect) is dropped: it must not drag the page back.
    ///
    /// A failure never raises `error`: this runs on appear and on every
    /// tick, so an offline page would get an alert a minute (pr4-review
    /// I1). With the project cached the page stays as it was, like the
    /// dashboard's roster; with nothing cached it reports `loadFailed`.
    @discardableResult
    private func refreshProject() async -> Bool {
        let requested = projectID
        let outcome = await projects.refreshProject(id: requested)
        guard requested == projectID else { return false }
        switch outcome {
        case .loaded(let resolved):
            isMissing = false
            loadFailed = false
            if resolved != requested { switchTo(resolved) }
            return true
        case .notFound:
            isMissing = project == nil
            loadFailed = false
            return false
        case .failed:
            loadFailed = project == nil
            return false
        case .stopped:
            return false
        }
    }

    /// The session chips on each mission row come from the missions'
    /// conversations, which only a detail fetch fills.
    ///
    /// The ids come from the store, read after `refreshProject()` has
    /// written the project's missions — not from `missions`, which a
    /// redirect's `switchTo` has just emptied and whose stream may not have
    /// delivered the target's rows yet (PR2-M1), and which on a first open
    /// with nothing cached is still empty when the fetch returns.
    private func refreshOpenMissionDetails() async {
        let id = projectID
        var ids: [String] = []
        for await current in store.missionsStream(projectID: id) {
            ids = current.filter { $0.state == .open }.map(\.id)
            break
        }
        guard !Task.isCancelled else { return }
        let sync = missionsSync
        await MissionsDashboardViewModel.forEach(ids, maxConcurrent: MissionsDashboardViewModel.maxDetailRefreshesInFlight) { id in
            _ = await sync.refreshMission(id: id)
        }
        guard !Task.isCancelled else { return }
        lastDetailPass = (projectID: id, completedAt: now())
    }

    /// Missions changed elsewhere, and with no list on screen nothing else
    /// reads them: this project's are read again. One that moved in from
    /// another project comes with the next `refreshProject()`.
    private func refreshChangedMissions(_ ids: Set<String>) async {
        for id in missions.map(\.id) where ids.contains(id) {
            guard !Task.isCancelled else { return }
            _ = await missionsSync.refreshMission(id: id)
        }
    }

    /// "Merge into…" (spec §4.2): its missions move to `target` and this
    /// project closes. The page follows its missions. Only an open project
    /// merges (preflight R5), and never into itself.
    public func merge(into target: String) async -> Bool {
        guard project?.state == .open else { return false }
        let source = projectID
        guard target != source else { return false }
        isBusy = true
        defer { isBusy = false }
        do {
            try await projects.mergeProject(id: source, into: target)
            switchTo(target)
            // `mergeProject` has re-read the target, so the store holds its
            // missions — the ones moved in included. Their session chips
            // need a detail pass, whatever the throttle says.
            if isStarted {
                refreshTask?.cancel()
                refreshTask = Task { [weak self] in await self?.refreshOpenMissionDetails() }
            }
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    /// "Rename…": the title less the space around it. An empty title is
    /// refused without a request, and the name it already has needs none.
    /// Only an open project is renamed: the journal refuses a closed one,
    /// and `error` says so here.
    public func rename(to title: String) async -> Bool {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, let project else { return false }
        guard project.state == .open else {
            error = ProjectActionsFormat.notOpen
            return false
        }
        guard title != project.title else { return true }
        isBusy = true
        defer { isBusy = false }
        do {
            try await projects.renameProject(id: projectID, title: title)
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    /// "Close project…": its missions stay as they are, so the journal
    /// refuses while any is open, and `error` then says so. A project that
    /// is not open is not closed again, and `error` says that too.
    public func close() async -> Bool {
        guard let project else { return false }
        guard project.state == .open else {
            error = ProjectActionsFormat.notOpen
            return false
        }
        isBusy = true
        defer { isBusy = false }
        do {
            try await projects.closeProject(id: projectID, summary: ProjectActionsFormat.closeSummary)
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    /// "Add a mission": files it into this project, which must be open
    /// (preflight R5).
    public func addMission(_ missionID: String) async {
        guard project?.state == .open else { return }
        await moveMission(missionID, to: projectID)
    }

    /// A row's "Move to…". The target must be open (preflight R5): this
    /// project when it is open, or another project the store knows is open.
    /// A closed or unknown target (a stale menu entry) is refused here
    /// rather than surfacing the journal's 409. Unfiling always works.
    public func moveMission(_ missionID: String, to projectID: String?) async {
        if let projectID {
            let targetIsOpen = projectID == self.projectID
                ? project?.state == .open
                : openProjects.contains { $0.id == projectID }
            guard targetIsOpen else { return }
        }
        isBusy = true
        defer { isBusy = false }
        do { _ = try await projects.setMissionProject(missionID: missionID, project: projectID) }
        catch { self.error = error.localizedDescription }
    }
}
