import XCTest
import GRDB
import MatronModels
import MatronEvents
@testable import MatronJournal

private final class FakeProjects: ProjectsProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var _list: [Project] = []
    private var _listError: Error?
    private var _listSinces: [Date?] = []
    private var _answersChanges = true
    private var _listDroppedIDs: [String] = []
    private var _details: [String: ProjectDetail] = [:]
    private var _links: [String: [ConversationMissionLink]] = [:]
    private var _linkCalls: [String] = []
    private var _merged: [(String, String)] = []
    private var _renamed: [(String, String)] = []
    private var _closed: [(String, String)] = []
    private var _closeError: Error?
    private var _filed: [(String, String?)] = []
    private var _listGate: CheckedContinuation<Void, Never>?
    private var _blockNextList = false
    private var _detailCalls: [String] = []
    private var _blockNextDetail = false
    private var _detailGate: CheckedContinuation<Void, Never>?
    private var _blockNextLinks = false
    private var _linksGate: CheckedContinuation<Void, Never>?
    private var _feedPages: [String: ProjectFeedSlice] = [:]
    private var _feedCalls: [(String, ProjectFeedKind, String?, Int?)] = []

    var list: [Project] { get { lock.withLock { _list } } set { lock.withLock { _list = newValue } } }
    var listError: Error? { get { lock.withLock { _listError } } set { lock.withLock { _listError = newValue } } }
    var listCalls: Int { listSinces.count }
    /// What each list read asked for: nil the whole list, else the changes
    /// since a time.
    var listSinces: [Date?] { lock.withLock { _listSinces } }
    /// False: a journal without `since` on `GET /projects`, which answers
    /// with the whole list.
    var answersChanges: Bool { get { lock.withLock { _answersChanges } } set { lock.withLock { _answersChanges = newValue } } }
    var listDroppedIDs: [String] { get { lock.withLock { _listDroppedIDs } } set { lock.withLock { _listDroppedIDs = newValue } } }
    var details: [String: ProjectDetail] { get { lock.withLock { _details } } set { lock.withLock { _details = newValue } } }
    var links: [String: [ConversationMissionLink]] { get { lock.withLock { _links } } set { lock.withLock { _links = newValue } } }
    var linkCalls: [String] { lock.withLock { _linkCalls } }
    /// `projectFeed` answers, keyed by `before` ("" for the first page).
    var feedPages: [String: ProjectFeedSlice] { get { lock.withLock { _feedPages } } set { lock.withLock { _feedPages = newValue } } }
    var feedCalls: [(String, ProjectFeedKind, String?, Int?)] { lock.withLock { _feedCalls } }
    var merged: [(String, String)] { lock.withLock { _merged } }
    var renamed: [(String, String)] { lock.withLock { _renamed } }
    var closed: [(String, String)] { lock.withLock { _closed } }
    var closeError: Error? { get { lock.withLock { _closeError } } set { lock.withLock { _closeError = newValue } } }
    var filed: [(String, String?)] { lock.withLock { _filed } }
    var blockNextList: Bool { get { lock.withLock { _blockNextList } } set { lock.withLock { _blockNextList = newValue } } }
    var isListGated: Bool { lock.withLock { _listGate != nil } }
    func releaseListGate() {
        let c = lock.withLock { () -> CheckedContinuation<Void, Never>? in defer { _listGate = nil }; return _listGate }
        c?.resume()
    }
    /// Fix round 1: gates `project(id:)`, mirroring `FakeMissions`'s detail
    /// gate — proves a coalesced `refreshProject` joiner doesn't issue its
    /// own concurrent GET.
    var detailCalls: [String] { lock.withLock { _detailCalls } }
    var blockNextDetail: Bool { get { lock.withLock { _blockNextDetail } } set { lock.withLock { _blockNextDetail = newValue } } }
    var isDetailGated: Bool { lock.withLock { _detailGate != nil } }
    func releaseDetailGate() {
        let c = lock.withLock { () -> CheckedContinuation<Void, Never>? in defer { _detailGate = nil }; return _detailGate }
        c?.resume()
    }

    /// PR 278 review: gates `conversationMissions(convoID:)`, so a test can
    /// hold a links fetch in the network across a `stop()`/`start()`.
    var blockNextLinks: Bool { get { lock.withLock { _blockNextLinks } } set { lock.withLock { _blockNextLinks = newValue } } }
    var isLinksGated: Bool { lock.withLock { _linksGate != nil } }
    func releaseLinksGate() {
        let c = lock.withLock { () -> CheckedContinuation<Void, Never>? in defer { _linksGate = nil }; return _linksGate }
        c?.resume()
    }

    func listProjects(since: Date?) async throws -> ProjectsListDecode {
        lock.withLock { _listSinces.append(since) }
        if blockNextList {
            blockNextList = false
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in lock.withLock { _listGate = c } }
        }
        if let e = listError { throw e }
        guard let since, answersChanges else { return ProjectsListDecode(projects: list, droppedIDs: listDroppedIDs) }
        return ProjectsListDecode(projects: list.filter { $0.updatedAt >= since }, droppedIDs: listDroppedIDs, isPartial: true)
    }
    func project(id: String) async throws -> ProjectDetail {
        let shouldGate = lock.withLock { () -> Bool in
            _detailCalls.append(id)
            guard _blockNextDetail else { return false }
            _blockNextDetail = false
            return true
        }
        if shouldGate {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in lock.withLock { _detailGate = c } }
        }
        guard let d = details[id] else { throw JournalAPIError.notFound }
        return d
    }
    func mergeProject(id: String, into: String) async throws { lock.withLock { _merged.append((id, into)) } }
    func renameProject(id: String, title: String) async throws { lock.withLock { _renamed.append((id, title)) } }
    func closeProject(id: String, summary: String) async throws {
        lock.withLock { _closed.append((id, summary)) }
        if let e = closeError { throw e }
    }
    func setMissionProject(missionID: String, project: String?) async throws -> Mission {
        lock.withLock { _filed.append((missionID, project)) }
        return Mission(id: missionID, num: 61, title: "M61", originConvoID: "c1",
                       createdAt: Date(timeIntervalSince1970: 1), updatedAt: Date(timeIntervalSince1970: 3),
                       projectID: project)
    }
    func conversationMissions(convoID: String) async throws -> [ConversationMissionLink] {
        let shouldGate = lock.withLock { () -> Bool in
            _linkCalls.append(convoID)
            guard _blockNextLinks else { return false }
            _blockNextLinks = false
            return true
        }
        if shouldGate {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in lock.withLock { _linksGate = c } }
        }
        guard let l = links[convoID] else { throw JournalAPIError.notFound }
        return l
    }
    func projectFeed(id: String, kind: ProjectFeedKind, before: String?, limit: Int?) async throws -> ProjectFeedSlice {
        lock.withLock { _feedCalls.append((id, kind, before, limit)) }
        guard let page = feedPages[before ?? ""] else { throw JournalAPIError.notFound }
        return page
    }
}

/// Fix round 1 test infra: production's `JournalSyncEngine.missionMarkers()`
/// mints a FRESH `AsyncStream` (with its own registration) on every call —
/// so a `stop()`/`start()` cycle gets an independent stream, unaffected by
/// the old one. `ProjectsSyncTests.make(api:)` hands back the SAME captured
/// stream on every call instead, which is fine for every other test here
/// (none of them call `start()` twice) but wrong for a restart test: once
/// any consumer of a plain `AsyncStream` observes cancellation, the stream
/// itself finishes for ALL iterators, including ones created afterward —
/// so a second `start()` reusing that same stream would silently never see
/// another marker. This hub mints a new stream per `stream()` call and
/// yields into whichever one is current, matching the real engine.
private final class MarkerHub: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: AsyncStream<(convoID: String, marker: MissionMarker)>.Continuation?
    func stream() -> AsyncStream<(convoID: String, marker: MissionMarker)> {
        let (s, c) = AsyncStream<(convoID: String, marker: MissionMarker)>.makeStream()
        lock.withLock { continuation = c }
        return s
    }
    func yield(_ value: (convoID: String, marker: MissionMarker)) {
        lock.withLock { continuation }?.yield(value)
    }
}

final class ProjectsSyncTests: XCTestCase {
    private func project(_ id: String, num: Int) -> Project {
        Project(id: id, num: num, title: "P\(num)", createdAt: Date(timeIntervalSince1970: 1),
                updatedAt: Date(timeIntervalSince1970: 2))
    }

    private func make(api: FakeProjects,
                      listScreens: ListScreens = ListScreens(showing: true)) throws -> (ProjectsSync, JournalStore,
                                                     AsyncStream<(convoID: String, marker: MissionMarker)>.Continuation,
                                                     AsyncStream<SyncConnectionState>.Continuation) {
        let store = try JournalStore(databaseURL: nil, ownSender: "user:alice")
        let (markers, mc) = AsyncStream<(convoID: String, marker: MissionMarker)>.makeStream()
        let (states, sc) = AsyncStream<SyncConnectionState>.makeStream()
        let sync = ProjectsSync(api: api, store: store, markers: { markers }, connectionStates: { states },
                                listScreens: listScreens)
        return (sync, store, mc, sc)
    }

    private func marker(_ missionID: String = "ms_1") -> MissionMarker {
        .mission(MissionMarkerEvent(missionID: missionID, num: 61, action: .joined))
    }

    /// Fix round 1: accepts an `async` condition too (a plain, non-async
    /// closure still satisfies this), so a test can poll an actor property
    /// (`await sync.stopped`, `await sync.detailJoins`) instead of
    /// sleeping a fixed interval and hoping the actor got there in time.
    private func waitUntil(timeout: TimeInterval = 2, _ condition: () async throws -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while try await !condition() {
            guard Date() < deadline else { return XCTFail("timed out") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func testReconnectFetchesTheListIntoTheStore() async throws {
        let api = FakeProjects()
        api.list = [project("pj_1", num: 1), project("pj_2", num: 2)]
        let (sync, store, _, states) = try make(api: api)
        await sync.start()
        states.yield(.running)
        try await waitUntil { try store.projects().count == 2 }
        await sync.stop()
    }

    /// Review Focus: an old journal answers 404 — unsupported, not an error.
    // MARK: No list on screen

    func testWithNoListOnScreenAMissionEventDownloadsNothing() async throws {
        let api = FakeProjects()
        let (sync, store, markers, states) = try make(api: api, listScreens: ListScreens(showing: false))
        try store.upsertProjects([project("pr_1", num: 1)])
        await sync.start()
        states.yield(.running)
        markers.yield((convoID: "c1", marker: marker()))
        try await waitUntil { await sync.hasDeferredChangesForTesting }
        states.yield(.catchingUp)
        states.yield(.running)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(api.listCalls, 0)
        await sync.stop()
    }

    func testAReadCoversTheChangesBeforeIt() async throws {
        let api = FakeProjects()
        api.list = [project("pr_1", num: 1)]
        let screens = ListScreens(showing: false)
        let (sync, store, markers, states) = try make(api: api, listScreens: screens)
        try store.upsertProjects([project("pr_1", num: 1)])
        await sync.start()
        markers.yield((convoID: "c1", marker: marker()))
        try await waitUntil { await sync.hasDeferredChangesForTesting }
        screens.appeared()
        _ = await sync.refresh()
        XCTAssertEqual(api.listCalls, 1)
        let owed = await sync.hasDeferredChangesForTesting
        XCTAssertFalse(owed)
        api.listError = URLError(.timedOut)
        screens.disappeared()
        markers.yield((convoID: "c1", marker: marker()))
        try await waitUntil { await sync.hasDeferredChangesForTesting }
        _ = await sync.refresh()
        let stillOwed = await sync.hasDeferredChangesForTesting
        XCTAssertTrue(stillOwed, "a failed read covered nothing")
        _ = states
        await sync.stop()
    }

    func testADeviceWithNoProjectsReadsTheListAtOnce() async throws {
        let api = FakeProjects()
        api.list = [project("pr_1", num: 1)]
        let (sync, _, _, _) = try make(api: api, listScreens: ListScreens(showing: false))
        let first = await sync.refreshAtLaunch()
        XCTAssertEqual(first, .succeeded)
        let second = await sync.refreshAtLaunch()
        XCTAssertEqual(second, .stopped)
        XCTAssertEqual(api.listCalls, 1)
    }

    // MARK: Only what changed

    private func project(_ id: String, num: Int, title: String, updated: TimeInterval) -> Project {
        Project(id: id, num: num, title: title, createdAt: Date(timeIntervalSince1970: 1),
                updatedAt: Date(timeIntervalSince1970: updated))
    }

    func testChangesAreReadSinceTheNewestProjectTheListBrought() async throws {
        let api = FakeProjects()
        api.list = [project("pr_1", num: 1, title: "One", updated: 100), project("pr_2", num: 2, title: "Two", updated: 200)]
        let (sync, store, _, _) = try make(api: api, listScreens: ListScreens(showing: false))
        let first = await sync.refreshChanges()
        XCTAssertEqual(first, .succeeded)
        XCTAssertEqual(api.listSinces, [nil], "nothing read yet: the whole list")

        // A detail fetch brings a newer row; it says nothing about the rest.
        try store.upsertProjects([project("pr_9", num: 9, title: "Nine", updated: 900)])
        api.list = [project("pr_1", num: 1, title: "One, renamed", updated: 300), project("pr_2", num: 2, title: "Two", updated: 200),
                    project("pr_3", num: 3, title: "Three", updated: 250)]
        let second = await sync.refreshChanges()
        XCTAssertEqual(second, .succeeded)
        XCTAssertEqual(api.listSinces.last??.timeIntervalSince1970, 199)
        XCTAssertEqual(try store.projects().map(\.title).sorted(), ["Nine", "One, renamed", "Three", "Two"],
                       "changed and new ones land, and nothing is dropped")
        _ = await sync.refreshChanges()
        XCTAssertEqual(api.listSinces.last??.timeIntervalSince1970, 299)
    }

    /// A whole list asked for while only the changes are on their way still
    /// goes out, and so does a second read of the changes.
    func testAReadAskedForDuringAnotherGoesOutAfterIt() async throws {
        let api = FakeProjects()
        api.list = [project("pr_1", num: 1, title: "One", updated: 100)]
        let (sync, _, _, _) = try make(api: api, listScreens: ListScreens(showing: false))
        _ = await sync.refresh()
        api.blockNextList = true
        async let changes = sync.refreshChanges()
        try await waitUntil { api.isListGated }
        async let whole = sync.refresh()
        try await waitUntil { await sync.queuedReadForTesting == .whole }
        async let again = sync.refreshChanges()
        try await waitUntil { await sync.listJoins == 2 }
        api.releaseListGate()
        _ = await (changes, whole, again)
        XCTAssertEqual(api.listSinces.map { $0 == nil }, [true, false, true], "the whole list covers the changes too")
    }

    /// A project page's answer and a list can cross: whichever lands last,
    /// the newer row stays, as the next read asks only for what came after.
    func testTheNewerRowStaysWhenADetailAndAListCross() async throws {
        let mission = { (title: String, updated: TimeInterval) in
            Mission(id: "ms_1", num: 61, title: title, originConvoID: "c1", updatedAt: Date(timeIntervalSince1970: updated), projectID: "pr_1")
        }
        for whole in [true, false] {
            let api = FakeProjects()
            api.list = [project("pr_1", num: 1, title: "Old", updated: 100)]
            api.details["pr_1"] = ProjectDetail(project: project("pr_1", num: 1, title: "Old", updated: 100), missions: [mission("Old", 100)],
                                                recentMilestones: [], sessionsByBox: [:])
            let (sync, store, _, _) = try make(api: api, listScreens: ListScreens(showing: false))
            _ = await sync.refresh()

            api.blockNextList = true
            async let list = whole ? sync.refresh() : sync.refreshChanges()
            try await waitUntil { api.isListGated }
            _ = await sync.refreshProject(id: "pr_1")
            api.list = [project("pr_1", num: 1, title: "New", updated: 200), project("pr_2", num: 2, title: "Two", updated: 300)]
            api.releaseListGate()
            _ = await list
            XCTAssertEqual(try store.project(id: "pr_1")?.title, "New", "the list landed last, whole: \(whole)")

            api.blockNextDetail = true
            async let detail = sync.refreshProject(id: "pr_1")
            try await waitUntil { api.isDetailGated }
            api.list[0] = project("pr_1", num: 1, title: "Newest", updated: 400)
            _ = await (whole ? sync.refresh() : sync.refreshChanges())
            try store.upsertMissions([mission("Newest", 400)])
            api.releaseDetailGate()
            _ = await detail
            XCTAssertEqual(try store.project(id: "pr_1")?.title, "Newest", "the detail landed last, whole: \(whole)")
            XCTAssertEqual(try store.mission(id: "ms_1")?.title, "Newest")
        }
    }

    /// The whole list failed and the changes read after it did not: whoever
    /// asked for the list must hear that it still has to be read.
    func testEachCallerHearsHowItsOwnReadWent() async throws {
        let api = FakeProjects()
        api.list = [project("pr_1", num: 1, title: "One", updated: 100)]
        let (sync, _, _, _) = try make(api: api, listScreens: ListScreens(showing: false))
        _ = await sync.refresh()
        for failing in 0..<3 {
            var callers: [Task<ProjectsRefreshOutcome, Never>] = []
            for turn in 0..<3 {
                // Each asks while the one before it reads.
                api.blockNextList = true
                let joins = await sync.listJoins
                callers.append(Task { turn == 1 ? await sync.refreshChanges() : await sync.refresh() })
                if turn > 0 {
                    try await waitUntil { await sync.listJoins == joins + 1 }
                    api.listError = turn - 1 == failing ? URLError(.timedOut) : nil
                    api.releaseListGate()
                }
                try await waitUntil { api.listCalls == 1 + failing * 3 + turn + 1 && api.isListGated }
            }
            api.listError = failing == 2 ? URLError(.timedOut) : nil
            api.releaseListGate()
            for (turn, caller) in callers.enumerated() {
                let outcome = await caller.value
                if turn == failing, case .failed = outcome { continue }
                XCTAssertEqual(outcome, .succeeded, "read \(turn), when \(failing) fails")
                XCTAssertNotEqual(turn, failing)
            }
        }
    }

    /// The changes leave out the counts that follow items, so a list that
    /// changed is still read whole for the screen that draws it.
    func testAReadOfTheChangesDoesNotStandForTheWholeList() async throws {
        let api = FakeProjects()
        api.list = [project("pr_1", num: 1, title: "One", updated: 100)]
        let screens = ListScreens(showing: false)
        let (sync, _, markers, _) = try make(api: api, listScreens: screens)
        await sync.start()
        _ = await sync.refresh()
        markers.yield((convoID: "c1", marker: marker()))
        try await waitUntil { await sync.hasDeferredChangesForTesting }
        _ = await sync.refreshChanges()
        let stillDue = await sync.hasDeferredChangesForTesting
        XCTAssertTrue(stillDue)

        screens.appeared()
        api.blockNextList = true
        async let changes = sync.refreshChanges()
        try await waitUntil { api.isListGated }
        markers.yield((convoID: "c1", marker: marker()))
        try await waitUntil { await sync.queuedReadForTesting == .whole }
        api.releaseListGate()
        _ = await changes
        XCTAssertEqual(api.listSinces.map { $0 == nil }, [true, false, false, true])
        await sync.stop()
    }

    /// A journal put back to an earlier copy of itself changes projects at
    /// times this device has already read past.
    func testTheWholeListTakesTheWatermarkBackWithIt() async throws {
        let api = FakeProjects()
        api.list = [project("pr_1", num: 1, title: "One", updated: 200)]
        let (sync, _, _, _) = try make(api: api, listScreens: ListScreens(showing: false))
        _ = await sync.refresh()
        api.list = [project("pr_1", num: 1, title: "One", updated: 100)]
        _ = await sync.refresh()
        _ = await sync.refreshChanges()
        XCTAssertEqual(api.listSinces.map { $0?.timeIntervalSince1970 }, [nil, nil, 99])
    }

    /// An older journal ignores `since` and sends everything: that is a
    /// whole list, so a project it no longer has goes.
    func testAJournalThatAnswersWithTheWholeListIsTakenAtItsWord() async throws {
        let api = FakeProjects()
        api.answersChanges = false
        api.list = [project("pr_1", num: 1, title: "One", updated: 100), project("pr_2", num: 2, title: "Two", updated: 200)]
        let (sync, store, _, _) = try make(api: api, listScreens: ListScreens(showing: false))
        _ = await sync.refreshChanges()
        api.list = [project("pr_1", num: 1, title: "One", updated: 100)]
        _ = await sync.refreshChanges()
        XCTAssertEqual(try store.projects().map(\.id), ["pr_1"])
        XCTAssertEqual(api.listCalls, 2)
        // A page that only offers projects in a menu is not worth that.
        await sync.refreshForMenu()
        XCTAssertEqual(api.listCalls, 2)
    }

    func testAMenuReadsTheChangesButNeverTheWholeList() async throws {
        let api = FakeProjects()
        api.list = [project("pr_1", num: 1, title: "One", updated: 100)]
        let (sync, store, _, _) = try make(api: api, listScreens: ListScreens(showing: false))
        await sync.refreshForMenu()
        XCTAssertEqual(api.listCalls, 0, "never read yet, so it would be the whole list")
        _ = await sync.refresh()
        api.list.append(project("pr_2", num: 2, title: "Two", updated: 200))
        await sync.refreshForMenu()
        XCTAssertEqual(api.listSinces.map { $0 == nil }, [true, false])
        XCTAssertEqual(try store.projects().count, 2)
    }

    /// A row this build could not read is asked for again each time: moving
    /// past it would leave it out for good.
    func testAProjectThatFailsToDecodeIsAskedForAgain() async throws {
        let api = FakeProjects()
        api.list = [project("pr_1", num: 1, title: "One", updated: 100)]
        let (sync, _, _, _) = try make(api: api, listScreens: ListScreens(showing: false))
        _ = await sync.refreshChanges()
        api.list.append(project("pr_2", num: 2, title: "Two", updated: 200))
        api.listDroppedIDs = ["pr_3"]
        _ = await sync.refreshChanges()
        api.listDroppedIDs = []
        _ = await sync.refreshChanges()
        _ = await sync.refreshChanges()
        XCTAssertEqual(api.listSinces.map { $0?.timeIntervalSince1970 }, [nil, 99, 99, 199])
    }

    /// The store was cleared while the changes were on their way: on their
    /// own they would pass for the whole list.
    func testChangesToAListClearedMeanwhileBecomeAWholeRead() async throws {
        let api = FakeProjects()
        api.list = [project("pr_1", num: 1, title: "One", updated: 100), project("pr_2", num: 2, title: "Two", updated: 200)]
        let (sync, store, _, _) = try make(api: api, listScreens: ListScreens(showing: false))
        _ = await sync.refreshChanges()
        api.blockNextList = true
        async let changes = sync.refreshChanges()
        try await waitUntil { api.isListGated }
        try store.wipeMissions()
        api.releaseListGate()
        let outcome = await changes
        XCTAssertEqual(outcome, .succeeded)
        XCTAssertEqual(api.listSinces.map { $0 == nil }, [true, false, true])
        XCTAssertEqual(try store.projects().count, 2)
    }

    func testAProjectReadWhileTheChangesWereOnTheirWayIsNotOverwritten() async throws {
        let api = FakeProjects()
        api.list = [project("pr_1", num: 1, title: "Old", updated: 100)]
        api.details["pr_1"] = ProjectDetail(project: project("pr_1", num: 1, title: "New", updated: 300), missions: [],
                                            recentMilestones: [], sessionsByBox: [:])
        let (sync, store, _, _) = try make(api: api, listScreens: ListScreens(showing: false))
        _ = await sync.refreshChanges()
        api.blockNextList = true
        async let changes = sync.refreshChanges()
        try await waitUntil { api.isListGated }
        _ = await sync.refreshProject(id: "pr_1")
        api.releaseListGate()
        _ = await changes
        XCTAssertEqual(try store.project(id: "pr_1")?.title, "New")
    }

    /// After a rename, close, merge or move, the rows that changed are all
    /// there is to read, unless a screen draws the whole list and its counts.
    func testAWriteReadsTheWholeListOnlyForAScreenThatDrawsIt() async throws {
        let api = FakeProjects()
        api.list = [project("pr_1", num: 1, title: "One", updated: 100)]
        let screens = ListScreens(showing: false)
        let (sync, _, _, _) = try make(api: api, listScreens: screens)
        _ = await sync.refresh()
        try await sync.renameProject(id: "pr_1", title: "Uno")
        try await sync.closeProject(id: "pr_1", summary: "done")
        try await sync.mergeProject(id: "pr_1", into: "pr_2")
        _ = try await sync.setMissionProject(missionID: "ms_1", project: "pr_1")
        try await waitUntil { api.listCalls == 5 }
        XCTAssertEqual(api.listSinces.map { $0 == nil }, [true, false, false, false, false])
        screens.appeared()
        try await sync.renameProject(id: "pr_1", title: "Eins")
        XCTAssertEqual(api.listSinces.last, .some(nil))
        XCTAssertEqual(api.listCalls, 6)
    }

    /// A chat, or a mission page, names a project made since the list was
    /// last read: that project alone is fetched, and only once.
    func testAProjectThisDeviceHasNotHeardOfIsFetchedOnItsOwn() async throws {
        let api = FakeProjects()
        api.details["pr_2"] = ProjectDetail(project: project("pr_2", num: 2), missions: [], recentMilestones: [], sessionsByBox: [:])
        let filed = Mission(id: "ms_1", num: 61, title: "M", originConvoID: "c1", projectID: "pr_2", projectNum: 2)
        api.links = ["c1": [ConversationMissionLink(mission: filed, isCurrent: true)]]
        let (sync, store, _, _) = try make(api: api, listScreens: ListScreens(showing: false))
        try store.upsertProjects([project("pr_1", num: 1)])
        await sync.refreshConversationMissions(convoID: "c1")
        try await waitUntil { try store.project(id: "pr_2") != nil }
        await sync.refreshConversationMissions(convoID: "c1")
        await sync.loadProjectIfUnknown(id: "pr_1")
        await sync.loadProjectIfUnknown(id: "pr_404")
        await sync.loadProjectIfUnknown(id: "pr_404")
        XCTAssertEqual(api.detailCalls, ["pr_2", "pr_404"])
        XCTAssertEqual(api.listCalls, 0)
    }

    // MARK: Support

    func testListNotFoundIsUnsupported() async throws {
        let api = FakeProjects()
        api.listError = JournalAPIError.notFound
        let (sync, _, _, _) = try make(api: api)
        var supported = await sync.supportedStream().makeAsyncIterator()
        let initial = await supported.next()
        XCTAssertEqual(initial, true, "optimistic until proven")
        let outcome = await sync.refresh()
        XCTAssertEqual(outcome, .unsupported)
        let updated = await supported.next()
        XCTAssertEqual(updated, false)
    }

    /// R1 (preflight): `ProjectDetail` carries no `needsYou` — the journal's
    /// project-detail rows are slim and would clobber the fully-synced item
    /// cache. Only the project, its missions and its milestones land.
    func testRefreshProjectWritesEveryPart() async throws {
        let api = FakeProjects()
        let mission = Mission(id: "ms_1", num: 61, title: "M", originConvoID: "c1", projectID: "pj_1")
        api.details["pj_1"] = ProjectDetail(
            project: project("pj_1", num: 1), missions: [mission],
            recentMilestones: [Milestone(id: "ml_1", missionID: "ms_1", num: 70, kind: .progress, title: "s",
                                         convoID: "c1", seq: 1)],
            sessionsByBox: ["slate": 2])
        let (sync, store, _, _) = try make(api: api)
        let outcome = await sync.refreshProject(id: "pj_1")
        XCTAssertEqual(outcome, .loaded(projectID: "pj_1"))
        XCTAssertNotNil(try store.project(id: "pj_1"))
        XCTAssertEqual(try store.mission(id: "ms_1")?.projectID, "pj_1")
        XCTAssertEqual(try store.milestones(missionID: "ms_1").map(\.id), ["ml_1"])
    }

    /// Projects view v2: the detail's first feed pages land in
    /// `feed_json`, and its milestone rows in the milestone cache.
    func testRefreshProjectWritesTheFeedAndItsMilestones() async throws {
        let api = FakeProjects()
        api.details["pj_1"] = ProjectDetail(project: project("pj_1", num: 1), missions: [], recentMilestones: [],
                                            sessionsByBox: [:], feed: JournalStoreProjectsTests.feed)
        let (sync, store, _, _) = try make(api: api)
        _ = await sync.refreshProject(id: "pj_1")
        var feeds = store.projectFeedStream(id: "pj_1").makeAsyncIterator()
        let feed = await feeds.next()
        XCTAssertEqual(feed, .some(JournalStoreProjectsTests.feed))
        XCTAssertEqual(try store.milestones(missionID: "ms_1").map(\.id), ["ml_1"])
    }

    /// The case the brief singles out, end to end: a list refresh writes
    /// the card, then a detail refresh (whose project has no card fields)
    /// must leave it — and a later list refresh must leave the feed.
    func testListAndDetailRefreshesKeepEachOthersColumns() async throws {
        let api = FakeProjects()
        api.list = [JournalStoreProjectsTests.withCard(project("pj_1", num: 1), JournalStoreProjectsTests.card)]
        api.details["pj_1"] = ProjectDetail(project: project("pj_1", num: 1), missions: [], recentMilestones: [],
                                            sessionsByBox: ["slate": 1], feed: JournalStoreProjectsTests.feed)
        let (sync, store, _, _) = try make(api: api)
        _ = await sync.refresh()
        _ = await sync.refreshProject(id: "pj_1")
        XCTAssertEqual(try store.project(id: "pj_1")?.card, JournalStoreProjectsTests.card)
        _ = await sync.refresh()
        var feeds = store.projectFeedStream(id: "pj_1").makeAsyncIterator()
        let feed = await feeds.next()
        XCTAssertEqual(feed, .some(JournalStoreProjectsTests.feed))
        XCTAssertEqual(try store.project(id: "pj_1")?.card, JournalStoreProjectsTests.card)
    }

    /// An older journal's detail has no feed: nothing is written, and a
    /// feed cached earlier is left as it was.
    func testADetailWithoutAFeedWritesNone() async throws {
        let api = FakeProjects()
        api.details["pj_1"] = ProjectDetail(project: project("pj_1", num: 1), missions: [], recentMilestones: [],
                                            sessionsByBox: [:])
        let (sync, store, _, _) = try make(api: api)
        _ = await sync.refreshProject(id: "pj_1")
        var feeds = store.projectFeedStream(id: "pj_1").makeAsyncIterator()
        let feed = await feeds.next()
        XCTAssertEqual(feed, .some(nil))
    }

    func testProjectFeedPassesStraightThroughAndWritesNothing() async throws {
        let api = FakeProjects()
        let page = ProjectFeedPage<ProjectMilestone>(total: 9, rows: JournalStoreProjectsTests.feed.milestones.rows,
                                                     nextBefore: nil)
        api.feedPages["cur"] = .milestones(page)
        let (sync, store, _, _) = try make(api: api)
        let slice = try await sync.projectFeed(id: "pj_1", kind: .milestones, before: "cur", limit: 50)
        XCTAssertEqual(slice, .milestones(page))
        XCTAssertEqual(api.feedCalls.first?.0, "pj_1")
        XCTAssertEqual(api.feedCalls.first?.1, .milestones)
        XCTAssertEqual(api.feedCalls.first?.2, "cur")
        XCTAssertEqual(api.feedCalls.first?.3, 50)
        XCTAssertEqual(try store.milestones(missionID: "ms_1"), [], "pages past the first stay in memory")
    }

    /// A merged project's detail answers with the target (spec §4.2).
    func testRefreshingAMergedProjectReportsTheTarget() async throws {
        let api = FakeProjects()
        api.details["pj_old"] = ProjectDetail(project: project("pj_new", num: 2), missions: [],
                                              recentMilestones: [], sessionsByBox: [:])
        let (sync, _, _, _) = try make(api: api)
        let outcome = await sync.refreshProject(id: "pj_old")
        XCTAssertEqual(outcome, .loaded(projectID: "pj_new"))
        let missing = await sync.refreshProject(id: "pj_gone")
        XCTAssertEqual(missing, .notFound)
    }

    /// A catch-up replay floods markers: the list refresh coalesces, and an
    /// unwatched conversation's links are never fetched.
    func testAMarkerFloodCostsAtMostTwoListFetchesAndNoLinkFetches() async throws {
        let api = FakeProjects()
        api.blockNextList = true
        let (sync, _, markers, _) = try make(api: api)
        await sync.start()
        markers.yield((convoID: "c-unwatched", marker: marker()))
        try await waitUntil { api.isListGated }
        for _ in 0..<50 { markers.yield((convoID: "c-unwatched", marker: marker())) }
        try await Task.sleep(for: .milliseconds(100))
        api.releaseListGate()
        try await waitUntil { api.listCalls == 2 }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(api.listCalls, 2)
        XCTAssertEqual(api.linkCalls, [])
        await sync.stop()
    }

    func testAWatchedConversationRefetchesItsLinksOnOpenAndOnAMarker() async throws {
        let api = FakeProjects()
        let m = Mission(id: "ms_1", num: 61, title: "M", originConvoID: "c1")
        api.links["c1"] = [ConversationMissionLink(mission: m, isCurrent: true, joinedAt: Date(timeIntervalSince1970: 1))]
        let (sync, store, markers, _) = try make(api: api)
        await sync.start()
        await sync.beginWatching(convoID: "c1")
        try await waitUntil { try store.conversationMissions(convoID: "c1").sections.current?.id == "ms_1" }
        markers.yield((convoID: "c1", marker: marker()))
        try await waitUntil { api.linkCalls.count == 2 }
        await sync.endWatching(convoID: "c1")
        markers.yield((convoID: "c1", marker: marker()))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(api.linkCalls.count, 2, "no longer watched")
        await sync.stop()
    }

    func testWritesLandInTheStore() async throws {
        let api = FakeProjects()
        let (sync, store, _, _) = try make(api: api)
        let filed = try await sync.setMissionProject(missionID: "ms_1", project: "pj_a")
        XCTAssertEqual(filed.projectID, "pj_a")
        XCTAssertEqual(try store.mission(id: "ms_1")?.projectID, "pj_a")
        try await sync.mergeProject(id: "pj_a", into: "pj_b")
        XCTAssertEqual(api.merged.map(\.1), ["pj_b"])
    }

    /// A rename and a close are written, then the list and the project
    /// are read again: the journal's rows are the ones the store keeps.
    func testRenameAndCloseReadTheProjectAgain() async throws {
        let api = FakeProjects()
        let (sync, _, _, _) = try make(api: api)
        let lists = api.listCalls
        try await sync.renameProject(id: "pj_a", title: "Docs site launch")
        XCTAssertEqual(api.renamed.map(\.1), ["Docs site launch"])
        XCTAssertEqual(api.listCalls, lists + 1)
        XCTAssertEqual(api.detailCalls.last, "pj_a")
        try await sync.closeProject(id: "pj_a", summary: "Closed from the app.")
        XCTAssertEqual(api.closed.map(\.1), ["Closed from the app."])
        XCTAssertEqual(api.listCalls, lists + 2)
    }

    /// Open missions refuse the close: the error reaches the caller. A
    /// project closed elsewhere already is what was asked for: no error,
    /// and the list is read again to catch up.
    func testCloseRefusedOrAlreadyDone() async throws {
        let api = FakeProjects()
        let (sync, _, _, _) = try make(api: api)
        api.closeError = ProjectCloseError.openMissions
        let lists = api.listCalls
        do { try await sync.closeProject(id: "pj_a", summary: "s"); XCTFail("expected a throw") }
        catch { XCTAssertEqual(error as? ProjectCloseError, .openMissions) }
        XCTAssertEqual(api.listCalls, lists, "nothing changed, nothing to read")
        api.closeError = ProjectCloseError.alreadyClosed
        try await sync.closeProject(id: "pj_a", summary: "s")
        XCTAssertEqual(api.listCalls, lists + 1)
    }

    /// Fix round 1: the fixed 50ms sleep was a guess at how long `stop()`
    /// needs to set `stopped = true` before the gate releases — replaced
    /// with a poll on the actor's own (test-only) `stopped` flag, so the
    /// ordering is guaranteed rather than merely likely.
    func testStopPreventsLaterWrites() async throws {
        let api = FakeProjects()
        api.list = [project("pj_1", num: 1)]
        api.blockNextList = true
        let (sync, store, _, _) = try make(api: api)
        let run = Task { await sync.refresh() }
        try await waitUntil { api.isListGated }
        let stopping = Task { await sync.stop() }
        try await waitUntil { await sync.stopped }
        api.releaseListGate()
        _ = await run.value
        await stopping.value
        XCTAssertEqual(try store.projects(), [])
    }

    /// Fix round 1 (Important): `stop()` must cancel the in-flight run
    /// BEFORE awaiting it, mirroring `MissionsSync.stop` and `ItemsSync`'s
    /// own race fix. `stop()` yields at its first await (waiting on the
    /// marker/state tasks, then the refresh task), which is a real window
    /// where another actor call — here, a concurrent `start()` — can run
    /// and reset the SHARED `stopped` flag back to `false` before the
    /// gated fetch resolves. Once that happens, only `Task.isCancelled` on
    /// the specific run `stop()` already cancelled (permanent, and immune
    /// to the later `start()`) can still keep the stale response out of
    /// the store — proving `stop()` returns promptly with the CORRECT
    /// outcome once the gate is released, not a stale "succeeded".
    func testStopCancelsTheGatedFetchBeforeAConcurrentStartCanLetItLand() async throws {
        let api = FakeProjects()
        api.list = [project("pj_1", num: 1)]
        api.blockNextList = true
        let (sync, store, _, _) = try make(api: api)
        let owner = Task { await sync.refresh() }
        try await waitUntil { api.isListGated }
        let stopTask = Task { await sync.stop() }
        try await waitUntil { await sync.stopped }
        await sync.start()
        api.releaseListGate()
        let outcome = await owner.value
        await stopTask.value
        XCTAssertEqual(outcome, .stopped,
                       "a concurrent start() resetting the shared flag must not let the pre-stop fetch's stale response land")
        XCTAssertEqual(try store.projects(), [], "the cancelled fetch's response must never reach the store")
        await sync.stop()
    }

    /// PR 278 review: the links refresh gets the same guard as the list and
    /// detail refreshes. A `start()` that lands while `stop()` is suspended
    /// resets `stopped`, so only `Task.isCancelled` on the run `stop()`
    /// cancelled can keep the pre-stop response out of the store.
    func testStopCancelsAGatedLinksFetchBeforeAConcurrentStartCanLetItLand() async throws {
        let api = FakeProjects()
        let m = Mission(id: "ms_1", num: 61, title: "M", originConvoID: "c1")
        api.links["c1"] = [ConversationMissionLink(mission: m, isCurrent: true, joinedAt: Date(timeIntervalSince1970: 1))]
        api.blockNextLinks = true
        let (sync, store, _, _) = try make(api: api)
        let owner = Task { await sync.refreshConversationMissions(convoID: "c1") }
        try await waitUntil { api.isLinksGated }
        let stopTask = Task { await sync.stop() }
        try await waitUntil { await sync.stopped }
        await sync.start()
        api.releaseLinksGate()
        await owner.value
        await stopTask.value
        XCTAssertEqual(try store.conversationMissions(convoID: "c1").links, [],
                       "the cancelled links fetch's response must never reach the store")
        await sync.stop()
    }

    /// Fix round 2: `watched` must survive a `stop()`/`start()` cycle (a
    /// reconnect) — a chat that never left the screen has no reason to
    /// call `beginWatching` again, so if the count were cleared, a marker
    /// landing after the restart would silently stop refreshing its links.
    func testWatchedConversationsSurviveARestart() async throws {
        let api = FakeProjects()
        let m = Mission(id: "ms_1", num: 61, title: "M", originConvoID: "c1")
        api.links["c1"] = [ConversationMissionLink(mission: m, isCurrent: true, joinedAt: Date(timeIntervalSince1970: 1))]
        let store = try JournalStore(databaseURL: nil, ownSender: "user:alice")
        let hub = MarkerHub()
        let (states, _) = AsyncStream<SyncConnectionState>.makeStream()
        let sync = ProjectsSync(api: api, store: store, markers: { hub.stream() }, connectionStates: { states })
        await sync.start()
        await sync.beginWatching(convoID: "c1")
        try await waitUntil { api.linkCalls.count == 1 }
        await sync.stop()
        await sync.start()
        hub.yield((convoID: "c1", marker: marker()))
        try await waitUntil { api.linkCalls.count == 2 }
        await sync.stop()
    }

    /// Mirrors `MissionsSyncTests.testConcurrentRefetchesForOneMissionCoalesceIntoOneRepeatedRequest`:
    /// an out-of-order or merely slower SECOND detail fetch for the same id
    /// must not race the first — a joiner awaits the in-flight run, which
    /// then repeats once more for it, rather than letting two
    /// independently-ordered responses land in whichever order the network
    /// happens to deliver them.
    func testConcurrentRefreshesForOneProjectCoalesceIntoOneRepeatedRequest() async throws {
        let api = FakeProjects()
        api.details["pj_1"] = ProjectDetail(project: project("pj_1", num: 1), missions: [],
                                            recentMilestones: [], sessionsByBox: [:])
        let (sync, _, _, _) = try make(api: api)
        api.blockNextDetail = true
        let first = Task { await sync.refreshProject(id: "pj_1") }
        try await waitUntil { api.isDetailGated }
        let joinsBefore = await sync.detailJoins
        let second = Task { await sync.refreshProject(id: "pj_1") }
        try await waitUntil { await sync.detailJoins > joinsBefore }
        XCTAssertEqual(api.detailCalls.filter { $0 == "pj_1" }.count, 1,
                       "only one request may be active before the gate releases")
        api.releaseDetailGate()
        let firstOutcome = await first.value
        let secondOutcome = await second.value
        XCTAssertEqual(firstOutcome, .loaded(projectID: "pj_1"))
        XCTAssertEqual(secondOutcome, .loaded(projectID: "pj_1"))
        XCTAssertEqual(api.detailCalls.filter { $0 == "pj_1" }.count, 2,
                       "the in-flight run repeats once for the coalesced joiner rather than issuing a separate concurrent GET")
        await sync.stop()
    }

    /// Mirrors `MissionsSyncTests.testAConcurrentDetailRefreshSurvivesAStaleInFlightListRefresh`
    /// (fix round 2, H1): a list GET issued before a project's fresh detail
    /// lands must not let its (now stale) response revert or delete that
    /// project once it resolves — `protectedSinceListStart` is the same
    /// mechanism `replaceProjects(keeping:)` already honors.
    func testAConcurrentDetailRefreshSurvivesAStaleInFlightListRefresh() async throws {
        let api = FakeProjects()
        api.list = [
            project("pj_1", num: 1),
            Project(id: "pj_2", num: 2, title: "stale title from an earlier snapshot",
                   createdAt: Date(timeIntervalSince1970: 1), updatedAt: Date(timeIntervalSince1970: 2)),
        ]
        api.details["pj_2"] = ProjectDetail(project: project("pj_2", num: 2), missions: [],
                                            recentMilestones: [], sessionsByBox: [:])
        let (sync, store, _, _) = try make(api: api)
        api.blockNextList = true
        let listTask = Task { await sync.refresh() }
        try await waitUntil { api.isListGated }
        let detailOutcome = await sync.refreshProject(id: "pj_2")
        XCTAssertEqual(detailOutcome, .loaded(projectID: "pj_2"))
        XCTAssertEqual(try store.project(id: "pj_2")?.title, "P2",
                       "the detail refresh must land before the stale list response is even released")
        api.releaseListGate()
        let listOutcome = await listTask.value
        XCTAssertEqual(listOutcome, .succeeded)
        XCTAssertEqual(try store.project(id: "pj_2")?.title, "P2",
                       "the concurrent detail refresh's fields must survive the now-stale list response's upsert")
        await sync.stop()
    }

    /// Fix round 2: `isSupported` must flip back to `true` once the
    /// journal starts answering `GET /projects` again — an old-journal
    /// probe must not be a permanent, one-way trip.
    func testUnsupportedRecoversWhenTheJournalStartsAnsweringAgain() async throws {
        let api = FakeProjects()
        api.listError = JournalAPIError.notFound
        let (sync, _, _, _) = try make(api: api)
        var seen: [Bool] = []
        let stream = await sync.supportedStream()
        let watcher = Task { for await v in stream { seen.append(v); if seen.count == 3 { return } } }
        let firstOutcome = await sync.refresh()
        XCTAssertEqual(firstOutcome, .unsupported)
        api.listError = nil
        api.list = [project("pj_1", num: 1)]
        let secondOutcome = await sync.refresh()
        XCTAssertEqual(secondOutcome, .succeeded)
        _ = await watcher.value
        XCTAssertEqual(seen, [true, false, true])
        await sync.stop()
    }

    /// pr3-review M5: once `GET /projects` has answered 404, chat opens
    /// and markers in a watched chat fetch no links. A transient list
    /// failure never turns links off, and a later success turns them back on.
    func testLinksSkipTheNetworkOnlyWhileTheJournalIsKnownUnsupported() async throws {
        let api = FakeProjects()
        let (sync, _, markers, _) = try make(api: api)
        api.listError = URLError(.timedOut)
        let transient = await sync.refresh()
        XCTAssertEqual(transient, .failed(MissionsRefreshFailure(URLError(.timedOut))))
        await sync.refreshConversationMissions(convoID: "c1")
        XCTAssertEqual(api.linkCalls, ["c1"], "a transient failure is not the 404 signal")

        api.listError = JournalAPIError.notFound
        let unsupported = await sync.refresh()
        XCTAssertEqual(unsupported, .unsupported)
        await sync.refreshConversationMissions(convoID: "c1")
        await sync.start()
        await sync.beginWatching(convoID: "c2")
        markers.yield((convoID: "c2", marker: marker()))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(api.linkCalls, ["c1"], "no link fetch on an old journal: not direct, not on open, not on a marker")

        api.listError = nil
        let recovered = await sync.refresh()
        XCTAssertEqual(recovered, .succeeded)
        await sync.refreshConversationMissions(convoID: "c1")
        XCTAssertEqual(api.linkCalls, ["c1", "c1"], "a success turns links back on")
        await sync.stop()
    }

    /// Fix round 2: a conversation the journal doesn't know (or an old
    /// journal with no route at all) answers 404 — swallowed, same as
    /// `MissionsSync`'s equivalent, leaving the local derivation in place
    /// rather than throwing or logging it as a failure.
    func testLinksNotFoundIsSwallowed() async throws {
        let api = FakeProjects()
        let (sync, store, _, _) = try make(api: api)
        await sync.refreshConversationMissions(convoID: "c-unknown")
        XCTAssertEqual(api.linkCalls, ["c-unknown"])
        XCTAssertEqual(try store.conversationMissions(convoID: "c-unknown").links, [],
                       "a 404 leaves the local derivation untouched rather than throwing")
    }

    /// Fix round 2: a merge must refresh both the list (the source
    /// disappears from it) and the target's own detail (its counts moved).
    func testMergeRefreshesBothTheListAndTheTarget() async throws {
        let api = FakeProjects()
        api.list = [project("pj_b", num: 2)]
        api.details["pj_b"] = ProjectDetail(project: project("pj_b", num: 2), missions: [],
                                            recentMilestones: [], sessionsByBox: [:])
        let (sync, store, _, _) = try make(api: api)
        try await sync.mergeProject(id: "pj_a", into: "pj_b")
        XCTAssertEqual(api.merged.map(\.1), ["pj_b"])
        XCTAssertEqual(api.listCalls, 1, "merge refreshes the list")
        XCTAssertEqual(api.detailCalls, ["pj_b"], "merge refreshes the target's detail")
        XCTAssertEqual(try store.projects().map(\.id), ["pj_b"])
        await sync.stop()
    }
}

/// The Projects tab's "SQLite error 4: Database is suspended - while
/// executing UPDATE \"mission\" …" alert: a project detail fetch was in the
/// network when the iPhone app went to the background, and its cache write
/// landed on the suspended database. Runs against a real file-backed store
/// observing GRDB's suspension, driven by a private controller.
final class ProjectsSyncSuspensionTests: XCTestCase {
    private var url: URL!
    private var controller: DatabaseSuspensionController!

    override func setUp() {
        super.setUp()
        url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("projects-suspension-\(UUID().uuidString).sqlite")
        controller = DatabaseSuspensionController()
    }

    override func tearDown() {
        controller.setInBackground(false)
        for suffix in ["", "-wal", "-shm"] {
            try? FileManager.default.removeItem(atPath: url.path + suffix)
        }
        super.tearDown()
    }

    private func project(_ id: String, num: Int) -> Project {
        Project(id: id, num: num, title: "P\(num)", createdAt: Date(timeIntervalSince1970: 1),
                updatedAt: Date(timeIntervalSince1970: 2))
    }

    private func make(api: FakeProjects) throws -> (ProjectsSync, JournalStore) {
        let store = try JournalStore(databaseURL: url, ownSender: "user:alice", observesSuspension: true)
        let sync = ProjectsSync(api: api, store: store, markers: { AsyncStream { _ in } },
                                connectionStates: { AsyncStream { _ in } })
        return (sync, store)
    }

    private func waitUntil(timeout: TimeInterval = 2, _ condition: () async throws -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while try await !condition() {
            guard Date() < deadline else { return XCTFail("timed out") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func testDetailWriteRefusedBySuspensionIsDeferredNotReportedAndRefetchedOnResume() async throws {
        let api = FakeProjects()
        let (sync, store) = try make(api: api)
        // Cached already, so the detail's write is the `UPDATE "mission"`
        // from the report rather than an insert.
        try store.upsertMissions([Mission(id: "ms_1", num: 61, title: "Old", originConvoID: "c1", projectID: "pj_1")])
        api.details["pj_1"] = ProjectDetail(
            project: project("pj_1", num: 1),
            missions: [Mission(id: "ms_1", num: 61, title: "New", originConvoID: "c1", projectID: "pj_1")],
            recentMilestones: [], sessionsByBox: [:])

        api.blockNextDetail = true
        let pending = Task { await sync.refreshProject(id: "pj_1") }
        try await waitUntil { api.isDetailGated }
        controller.setInBackground(true)   // the app goes to the background mid-fetch
        api.releaseDetailGate()
        let outcome = await pending.value

        XCTAssertEqual(outcome, .stopped, "a suspension is deferred work, not a failure to show")
        XCTAssertEqual(try store.mission(id: "ms_1")?.title, "Old", "nothing landed while suspended")

        controller.setInBackground(false)
        await sync.databasesResumed()
        XCTAssertEqual(api.detailCalls, ["pj_1", "pj_1"], "the resume fetches the project again")
        XCTAssertEqual(try store.mission(id: "ms_1")?.title, "New")
        XCTAssertNotNil(try store.project(id: "pj_1"))

        await sync.databasesResumed()
        XCTAssertEqual(api.detailCalls.count, 2, "deferred work runs once, not on every resume")
    }

    /// The answer was never stored, so the project is still unknown and may
    /// be asked for again.
    func testAnUnknownProjectWhoseWriteWasRefusedCanBeAskedForAgain() async throws {
        let api = FakeProjects()
        let (sync, store) = try make(api: api)
        api.details["pj_1"] = ProjectDetail(project: project("pj_1", num: 1), missions: [], recentMilestones: [], sessionsByBox: [:])
        api.blockNextDetail = true
        let pending = Task { await sync.loadProjectIfUnknown(id: "pj_1") }
        try await waitUntil { api.isDetailGated }
        controller.setInBackground(true)
        api.releaseDetailGate()
        await pending.value
        controller.setInBackground(false)
        XCTAssertNil(try store.project(id: "pj_1"))
        await sync.loadProjectIfUnknown(id: "pj_1")
        XCTAssertNotNil(try store.project(id: "pj_1"))
    }

    func testListWriteRefusedBySuspensionIsDeferredAndRefetchedOnResume() async throws {
        let api = FakeProjects()
        api.list = [project("pj_1", num: 1)]
        let (sync, store) = try make(api: api)

        api.blockNextList = true
        let pending = Task { await sync.refresh() }
        try await waitUntil { api.isListGated }
        controller.setInBackground(true)
        api.releaseListGate()
        let outcome = await pending.value
        XCTAssertEqual(outcome, .stopped)
        XCTAssertEqual(try store.projects().count, 0)

        controller.setInBackground(false)
        await sync.databasesResumed()
        XCTAssertEqual(api.listCalls, 2)
        XCTAssertEqual(try store.projects().map(\.id), ["pj_1"])
    }

    func testUnfilingWhileSuspendedLandsTheJournalsRowOnResume() async throws {
        // Bugbot: an unfiled mission is in no project, so no project
        // detail would ever carry its new row. The returned row is kept.
        let api = FakeProjects()
        let (sync, store) = try make(api: api)
        try store.upsertMissions([Mission(id: "ms_1", num: 61, title: "M61", originConvoID: "c1",
                                          updatedAt: Date(timeIntervalSince1970: 2), projectID: "pj_1")])
        controller.setInBackground(true)
        let returned = try await sync.setMissionProject(missionID: "ms_1", project: nil)
        XCTAssertNil(returned.projectID, "the journal's answer is returned, not an error")
        XCTAssertEqual(try store.mission(id: "ms_1")?.projectID, "pj_1")

        controller.setInBackground(false)
        await sync.databasesResumed()
        XCTAssertNil(try store.mission(id: "ms_1")?.projectID)
    }

    func testResumeWithNothingDeferredFetchesNothing() async throws {
        let api = FakeProjects()
        let (sync, _) = try make(api: api)
        await sync.databasesResumed()
        XCTAssertEqual(api.listCalls, 0)
        XCTAssertEqual(api.detailCalls, [])
    }

    func testFailureMessageNeverCarriesSQL() {
        let sql = DatabaseError(resultCode: .SQLITE_ABORT, message: "Database is suspended",
                                sql: "UPDATE \"mission\" SET \"num\"=? WHERE \"id\"=?")
        let failure = MissionsRefreshFailure(sql)
        XCTAssertFalse(failure.message.contains("SQL"), failure.message)
        XCTAssertFalse(failure.message.contains("UPDATE"), failure.message)
        XCTAssertEqual(failure.message, MissionsRefreshFailure.localSaveFailedMessage)
        XCTAssertEqual(MissionsRefreshFailure(JournalAPIError.notFound).message,
                       JournalAPIError.notFound.localizedDescription, "non-database errors keep their copy")
    }
}
