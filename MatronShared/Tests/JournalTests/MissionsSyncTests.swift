import XCTest
import MatronModels
import MatronEvents
@testable import MatronJournal

private final class FakeMissions: MissionsProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var _list: [Mission] = []
    private var _listDroppedIDs: [String] = []
    private var _listSinces: [Date?] = []
    private var _listError: Error?
    private var _details: [String: MissionDetail] = [:]
    private var _detailError: Error?
    private var _detailCalls: [String] = []
    private var _closed: [(String, String)] = []
    /// Holds the NEXT `mission(id:)` open so a test can prove a second,
    /// coalesced refetch joins the first instead of issuing its own GET.
    private var _blockNextDetail = false
    private var _detailGate: CheckedContinuation<Void, Never>?
    /// Holds the NEXT `listMissions(_:)` open — fix round 2, H1: lets a
    /// test prove a detail refresh that completes WHILE a list GET is
    /// still in flight isn't clobbered by that (now stale) list response.
    private var _blockNextList = false
    private var _listGate: CheckedContinuation<Void, Never>?

    var list: [Mission] { get { lock.withLock { _list } } set { lock.withLock { _list = newValue } } }
    /// Fix round 2, addendum: ids `listMissions` reports as locally
    /// undecodable on its NEXT call, so a test can prove they're
    /// protected from the authoritative replace's stale-id sweep.
    var listDroppedIDs: [String] { get { lock.withLock { _listDroppedIDs } } set { lock.withLock { _listDroppedIDs = newValue } } }
    var listCalls: Int { listSinces.count }
    /// What each list read asked for: nil the whole list, else the changes
    /// since a time.
    var listSinces: [Date?] { lock.withLock { _listSinces } }
    var listError: Error? { get { lock.withLock { _listError } } set { lock.withLock { _listError = newValue } } }
    var details: [String: MissionDetail] { get { lock.withLock { _details } } set { lock.withLock { _details = newValue } } }
    var detailError: Error? { get { lock.withLock { _detailError } } set { lock.withLock { _detailError = newValue } } }
    var detailCalls: [String] { lock.withLock { _detailCalls } }
    var closed: [(String, String)] { lock.withLock { _closed } }
    var blockNextDetail: Bool { get { lock.withLock { _blockNextDetail } } set { lock.withLock { _blockNextDetail = newValue } } }
    var isDetailGated: Bool { lock.withLock { _detailGate != nil } }
    func releaseDetailGate() {
        let c = lock.withLock { () -> CheckedContinuation<Void, Never>? in defer { _detailGate = nil }; return _detailGate }
        c?.resume()
    }
    var blockNextList: Bool { get { lock.withLock { _blockNextList } } set { lock.withLock { _blockNextList = newValue } } }
    var isListGated: Bool { lock.withLock { _listGate != nil } }
    func releaseListGate() {
        let c = lock.withLock { () -> CheckedContinuation<Void, Never>? in defer { _listGate = nil }; return _listGate }
        c?.resume()
    }

    func listMissions(_ query: MissionsListQuery) async throws -> MissionsListDecode {
        lock.withLock { _listSinces.append(query.since) }
        if blockNextList {
            blockNextList = false
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in lock.withLock { _listGate = c } }
        }
        if let e = listError { throw e }
        return MissionsListDecode(missions: list.filter { query.since == nil || $0.updatedAt >= query.since! }, droppedIDs: listDroppedIDs)
    }

    func mission(id: String) async throws -> MissionDetail {
        lock.withLock { _detailCalls.append(id) }
        if blockNextDetail {
            blockNextDetail = false
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in lock.withLock { _detailGate = c } }
        }
        if let e = detailError { throw e }
        guard let d = details[id] else { throw JournalAPIError.notFound }
        return d
    }

    func milestones(convoID: String) async throws -> [Milestone] { [] }

    func closeMission(id: String, summary: String) async throws -> Mission {
        lock.withLock { _closed.append((id, summary)) }
        guard let m = details[id]?.mission else { throw JournalAPIError.notFound }
        return Mission(id: m.id, num: m.num, state: .closed, title: m.title, body: m.body,
                       closeSummary: summary, closedBy: .user, closedOverOpenItems: 1,
                       originConvoID: m.originConvoID, createdAt: m.createdAt, updatedAt: m.updatedAt,
                       closedAt: Date(timeIntervalSince1970: 99))
    }
}

final class MissionsSyncTests: XCTestCase {
    private func mission(_ id: String, num: Int) -> Mission {
        Mission(id: id, num: num, title: "M\(num)", originConvoID: "c1",
                createdAt: Date(timeIntervalSince1970: 1), updatedAt: Date(timeIntervalSince1970: 2),
                lastMilestoneAt: Date(timeIntervalSince1970: 3))
    }

    private func make(api: FakeMissions,
                      pacer: RefreshPacer = RefreshPacer(interval: .zero, activity: AppActivity()),
                      listScreens: ListScreens = ListScreens(showing: true)) throws -> (MissionsSync, JournalStore,
                                                    AsyncStream<(convoID: String, marker: MissionMarker)>.Continuation,
                                                    AsyncStream<SyncConnectionState>.Continuation) {
        let store = try JournalStore(databaseURL: nil, ownSender: "user:alice")
        let (markers, mc) = AsyncStream<(convoID: String, marker: MissionMarker)>.makeStream()
        let (states, sc) = AsyncStream<SyncConnectionState>.makeStream()
        let sync = MissionsSync(api: api, store: store, markers: { markers }, connectionStates: { states }, pacer: pacer,
                                listScreens: listScreens)
        return (sync, store, mc, sc)
    }

    private func milestoneMarker() -> (convoID: String, marker: MissionMarker) {
        (convoID: "c1", marker: .milestone(MilestoneMarkerEvent(
            milestoneID: "ml_1", num: 62, kind: .userInput, title: "step",
            missionID: "ms_1", missionNum: 61, missionTitle: nil, by: .agent)))
    }

    func testMarkersReplayedInACatchUpAreCoveredByOneListRead() async throws {
        let api = FakeMissions()
        api.list = [mission("ms_1", num: 61)]
        let (sync, _, markers, states) = try make(api: api, pacer: RefreshPacer(interval: .seconds(600), activity: AppActivity()))
        await sync.start()
        states.yield(.running)
        try await waitUntil { api.listCalls == 1 }
        states.yield(.connecting)
        states.yield(.catchingUp)
        try? await Task.sleep(nanoseconds: 50_000_000)
        markers.yield(milestoneMarker())
        markers.yield(milestoneMarker())
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(api.detailCalls, [], "a replayed marker is not fetched on its own")
        states.yield(.running)
        try await waitUntil { api.listCalls == 2 }
        XCTAssertEqual(api.detailCalls, [])
        await sync.stop()
    }

    func testMissionsChangedInACatchUpArePublishedOnceTheListHasCoveredThem() async throws {
        let api = FakeMissions()
        api.list = [mission("ms_1", num: 61)]
        let (sync, _, markers, states) = try make(api: api, pacer: RefreshPacer(interval: .seconds(600), activity: AppActivity()))
        await sync.start()
        let stream = await sync.deferredMissionsRead()
        let deferred = Task { await firstValue(of: stream) }
        states.yield(.catchingUp)
        try await waitUntil { await sync.isCatchingUpForTesting }
        markers.yield(milestoneMarker())
        try await waitUntil { await sync.hasDeferredChangesForTesting }
        states.yield(.running)
        let ids = await deferred.value
        XCTAssertEqual(ids, ["ms_1"])
        await sync.stop()
    }

    // MARK: No list on screen

    /// The list can be megabytes: with no screen drawing it, neither a
    /// reconnect nor a live event downloads it, or the mission.
    func testWithNoListOnScreenAKnownMissionsChangeDownloadsNothing() async throws {
        let api = FakeMissions()
        let (sync, store, markers, states) = try make(api: api, listScreens: ListScreens(showing: false))
        try store.upsertMissions([mission("ms_1", num: 61)])
        await sync.start()
        states.yield(.running)
        markers.yield(milestoneMarker())
        try await waitUntil { await sync.hasDeferredChangesForTesting }
        states.yield(.catchingUp)
        states.yield(.running)
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(api.listCalls, 0)
        XCTAssertEqual(api.detailCalls, [])
        await sync.stop()
    }

    private func mission(_ id: String, num: Int, title: String, project: String? = nil, updated: TimeInterval) -> Mission {
        Mission(id: id, num: num, title: title, originConvoID: "c1", createdAt: Date(timeIntervalSince1970: 1),
                updatedAt: Date(timeIntervalSince1970: updated), projectID: project)
    }

    func testChangesAreReadSinceTheNewestMissionTheListBrought() async throws {
        let api = FakeMissions()
        api.list = [mission("ms_1", num: 61, title: "One", project: "pr_1", updated: 100), mission("ms_2", num: 62, title: "Two", updated: 200)]
        let (sync, store, _, _) = try make(api: api, listScreens: ListScreens(showing: false))
        let first = await sync.refreshChanges()
        XCTAssertEqual(first, .succeeded)
        // Opening a mission brings a newer row; it says nothing about the rest.
        try store.upsertMissions([mission("ms_9", num: 69, title: "Nine", updated: 900)])
        api.list = [mission("ms_1", num: 61, title: "One", project: "pr_2", updated: 300), mission("ms_2", num: 62, title: "Two", updated: 200),
                    mission("ms_3", num: 63, title: "Three", updated: 250)]
        let second = await sync.refreshChanges()
        XCTAssertEqual(second, .succeeded)
        XCTAssertEqual(api.listSinces.map { $0?.timeIntervalSince1970 }, [nil, 199])
        XCTAssertEqual(try store.missions(state: nil).map(\.title).sorted(), ["Nine", "One", "Three", "Two"])
        XCTAssertEqual(try store.mission(id: "ms_1")?.projectID, "pr_2", "moved on another device")
    }

    /// The changes leave out the counts that follow items, so a screen that
    /// draws the whole list still needs it, during such a read or after one.
    func testAReadOfTheChangesDoesNotStandForTheWholeList() async throws {
        let api = FakeMissions()
        api.list = [mission("ms_1", num: 61, title: "One", updated: 100)]
        let screens = ListScreens(showing: false)
        let (sync, _, markers, _) = try make(api: api, listScreens: screens)
        await sync.start()
        _ = await sync.refresh()
        markers.yield(milestoneMarker())
        try await waitUntil { await sync.hasDeferredChangesForTesting }
        api.blockNextList = true
        async let changes = sync.refreshChanges()
        try await waitUntil { api.isListGated }
        async let whole = sync.refresh()
        try await waitUntil { await sync.listJoins == 1 }
        api.releaseListGate()
        _ = await (changes, whole)
        XCTAssertEqual(api.listSinces.map { $0 == nil }, [true, false, true])

        markers.yield(milestoneMarker())
        try await waitUntil { await sync.hasDeferredChangesForTesting }
        _ = await sync.refreshChanges()
        screens.appeared()
        await sync.listAppeared()
        XCTAssertEqual(api.listSinces.map { $0 == nil }, [true, false, true, false, true])
        await sync.stop()
    }

    func testAMissionThatFailsToDecodeIsAskedForAgain() async throws {
        let api = FakeMissions()
        api.list = [mission("ms_1", num: 61, title: "One", updated: 100)]
        let (sync, _, _, _) = try make(api: api, listScreens: ListScreens(showing: false))
        _ = await sync.refreshChanges()
        api.list.append(mission("ms_2", num: 62, title: "Two", updated: 200))
        api.listDroppedIDs = ["ms_3"]
        _ = await sync.refreshChanges()
        api.listDroppedIDs = []
        _ = await sync.refreshChanges()
        _ = await sync.refreshChanges()
        XCTAssertEqual(api.listSinces.map { $0?.timeIntervalSince1970 }, [nil, 99, 99, 199])
    }

    /// The store was cleared while the changes were on their way: on their
    /// own they would pass for the whole list.
    func testChangesToAListClearedMeanwhileBecomeAWholeRead() async throws {
        let api = FakeMissions()
        api.list = [mission("ms_1", num: 61, title: "One", updated: 100), mission("ms_2", num: 62, title: "Two", updated: 200)]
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
        XCTAssertEqual(try store.missions(state: nil).count, 2)
    }

    /// Opened while the changes were on their way, or known to have closed
    /// or to have another count: the older answer changes none of that.
    func testChangesKeepWhatThisDeviceKnowsBetter() async throws {
        let api = FakeMissions()
        api.list = [mission("ms_1", num: 61, title: "Old", updated: 100), mission("ms_2", num: 62, title: "Two", updated: 100)]
        api.details["ms_1"] = MissionDetail(mission: mission("ms_1", num: 61, title: "New", updated: 300), milestones: [], items: [], conversations: [])
        let (sync, store, markers, _) = try make(api: api, listScreens: ListScreens(showing: false))
        await sync.start()
        _ = await sync.refreshChanges()
        api.blockNextList = true
        async let changes = sync.refreshChanges()
        try await waitUntil { api.isListGated }
        _ = await sync.refreshMission(id: "ms_1")
        markers.yield((convoID: "c1", marker: .mission(MissionMarkerEvent(missionID: "ms_2", num: 62, action: .closed))))
        try await waitUntil { try store.mission(id: "ms_2")?.state == .closed }
        api.releaseListGate()
        _ = await changes
        XCTAssertEqual(try store.mission(id: "ms_1")?.title, "New")
        XCTAssertEqual(try store.mission(id: "ms_2")?.state, .closed)
        await sync.stop()
    }

    /// A mission page's answer and a list can cross: whichever lands last,
    /// the newer row stays, as the next read asks only for what came after.
    func testTheNewerRowStaysWhenADetailAndAListCross() async throws {
        for whole in [true, false] {
            let api = FakeMissions()
            api.list = [mission("ms_1", num: 61, title: "Old", updated: 100)]
            api.details["ms_1"] = MissionDetail(mission: mission("ms_1", num: 61, title: "Old", updated: 100), milestones: [], items: [], conversations: [])
            let (sync, store, _, _) = try make(api: api, listScreens: ListScreens(showing: false))
            _ = await sync.refresh()
            let newer = [mission("ms_1", num: 61, title: "New", updated: 200), mission("ms_2", num: 62, title: "Two", updated: 300)]

            api.blockNextList = true
            async let list = whole ? sync.refresh() : sync.refreshChanges()
            try await waitUntil { api.isListGated }
            _ = await sync.refreshMission(id: "ms_1")
            api.list = newer
            api.releaseListGate()
            _ = await list
            XCTAssertEqual(try store.mission(id: "ms_1")?.title, "New", "the list landed last, whole: \(whole)")

            api.blockNextDetail = true
            async let detail = sync.refreshMission(id: "ms_1")
            try await waitUntil { api.isDetailGated }
            api.list[0] = mission("ms_1", num: 61, title: "Newest", updated: 400)
            _ = await (whole ? sync.refresh() : sync.refreshChanges())
            api.releaseDetailGate()
            _ = await detail
            XCTAssertEqual(try store.mission(id: "ms_1")?.title, "Newest", "the detail landed last, whole: \(whole)")
        }
    }

    /// Both keep note of what lands while they run, so one waits for the other.
    func testTheChangesAreNotReadWhileTheWholeListIs() async throws {
        let api = FakeMissions()
        api.list = [mission("ms_1", num: 61, title: "One", updated: 100)]
        let (sync, _, _, _) = try make(api: api, listScreens: ListScreens(showing: false))
        _ = await sync.refresh()
        api.blockNextList = true
        async let whole = sync.refresh()
        try await waitUntil { api.isListGated }
        async let changes = sync.refreshChanges()
        try await waitUntil { await sync.listJoins == 1 }
        XCTAssertEqual(api.listCalls, 2)
        api.releaseListGate()
        _ = await (whole, changes)
        XCTAssertEqual(api.listSinces.map { $0 == nil }, [true, true, false])
    }

    /// A journal put back to an earlier copy of itself changes missions at
    /// times this device has already read past.
    func testTheWholeListTakesTheWatermarkBackWithIt() async throws {
        let api = FakeMissions()
        api.list = [mission("ms_1", num: 61, title: "One", updated: 200)]
        let (sync, _, _, _) = try make(api: api, listScreens: ListScreens(showing: false))
        _ = await sync.refresh()
        api.list = [mission("ms_1", num: 61, title: "One", updated: 100)]
        _ = await sync.refresh()
        _ = await sync.refreshChanges()
        XCTAssertEqual(api.listSinces.map { $0?.timeIntervalSince1970 }, [nil, nil, 99])
    }

    /// Back from a long time away with more new missions than are worth
    /// fetching one by one: one read of the changes brings them, and an
    /// open page whose mission is among the changed ones is told.
    func testManyNewMissionsAfterACatchUpComeWithOneReadOfTheChanges() async throws {
        let api = FakeMissions()
        api.list = [mission("ms_0", num: 1, title: "Zero", updated: 100)]
        let (sync, store, markers, states) = try make(api: api, listScreens: ListScreens(showing: false))
        _ = await sync.refreshChanges()
        await sync.start()
        let stream = await sync.deferredMissionsRead()
        let deferred = Task { await firstValue(of: stream) }
        let new = (1...MissionsSync.maxNewMissionsReadAlone + 1).map { mission("ms_\($0)", num: $0 + 1, title: "M\($0)", updated: 200) }
        api.list += new
        states.yield(.catchingUp)
        try await waitUntil { await sync.isCatchingUpForTesting }
        for id in ["ms_0"] + new.map(\.id) {
            markers.yield((convoID: "c1", marker: .mission(MissionMarkerEvent(missionID: id, num: 2, action: .created))))
        }
        try await waitUntil { await sync.deferredMissionCountForTesting == new.count + 1 }
        api.listError = URLError(.timedOut)
        states.yield(.running)
        try await waitUntil { await sync.deferredMissionCountForTesting == new.count }
        // That read failed, so the next connect asks again.
        api.listError = nil
        states.yield(.running)
        try await waitUntil { try store.missions(state: nil).count == new.count + 1 }
        XCTAssertEqual(api.listSinces.map { $0?.timeIntervalSince1970 }, [nil, 99, 99])
        XCTAssertEqual(api.detailCalls, [])
        let ids = await deferred.value
        XCTAssertEqual(ids?.contains("ms_0"), true)
        await sync.stop()
    }

    func testAListComingOnScreenReadsWhatChangedAndThenNothingMore() async throws {
        let api = FakeMissions()
        api.list = [mission("ms_1", num: 61)]
        let screens = ListScreens(showing: false)
        let (sync, store, markers, _) = try make(api: api, listScreens: screens)
        try store.upsertMissions([mission("ms_1", num: 61)])
        await sync.start()
        screens.appeared()
        await sync.listAppeared()
        XCTAssertEqual(api.listCalls, 1, "never read since the launch")
        await sync.listAppeared()
        XCTAssertEqual(api.listCalls, 1, "nothing has changed since")

        screens.disappeared()
        markers.yield(milestoneMarker())
        try await waitUntil { await sync.hasDeferredChangesForTesting }
        screens.appeared()
        await sync.listAppeared()
        XCTAssertEqual(api.listCalls, 2)
        await sync.stop()
    }

    func testAListComingOnScreenDuringAReadWaitsForItInsteadOfReadingAgain() async throws {
        let api = FakeMissions()
        api.list = [mission("ms_1", num: 61)]
        api.blockNextList = true
        let screens = ListScreens(showing: false)
        let (sync, _, _, _) = try make(api: api, listScreens: screens)
        let launch = Task { await sync.refreshAtLaunch() }
        try await waitUntil { api.isListGated }
        screens.appeared()
        let appeared = Task { await sync.listAppeared() }
        try? await Task.sleep(nanoseconds: 50_000_000)
        api.releaseListGate()
        _ = await launch.value
        await appeared.value
        XCTAssertEqual(api.listCalls, 1)
    }

    func testAFailedReadIsTriedAgainWhenTheListComesBackOnScreen() async throws {
        let api = FakeMissions()
        api.listError = URLError(.timedOut)
        let screens = ListScreens(showing: true)
        let (sync, store, _, _) = try make(api: api, listScreens: screens)
        try store.upsertMissions([mission("ms_1", num: 61)])
        await sync.listAppeared()
        XCTAssertEqual(api.listCalls, 1)
        api.listError = nil
        await sync.listAppeared()
        XCTAssertEqual(api.listCalls, 2)
    }

    /// A mission page is open on its own, with no list: it still hears of
    /// its mission's changes, live and from a catch-up.
    func testAnOpenMissionPageIsToldWithNoListOnScreen() async throws {
        let api = FakeMissions()
        let (sync, store, markers, states) = try make(api: api, listScreens: ListScreens(showing: false))
        try store.upsertMissions([mission("ms_1", num: 61)])
        await sync.start()
        let first = await sync.deferredMissionsRead()
        markers.yield(milestoneMarker())
        let live = await firstValue(of: first)
        XCTAssertEqual(live, ["ms_1"])
        let second = await sync.deferredMissionsRead()

        states.yield(.catchingUp)
        try await waitUntil { await sync.isCatchingUpForTesting }
        markers.yield(milestoneMarker())
        try await waitUntil { await sync.deferredMissionCountForTesting == 1 }
        states.yield(.running)
        let caughtUp = await firstValue(of: second)
        XCTAssertEqual(caughtUp, ["ms_1"])
        XCTAssertEqual(api.listCalls, 0)
        await sync.stop()
    }

    /// A mission this device has never held is fetched on its own, so a
    /// link to it, or an item on it, finds it.
    func testANewMissionIsFetchedOnItsOwnWithNoListOnScreen() async throws {
        let api = FakeMissions()
        api.details["ms_1"] = MissionDetail(mission: mission("ms_1", num: 61), milestones: [], items: [], conversations: [])
        let (sync, store, markers, states) = try make(api: api, listScreens: ListScreens(showing: false))
        try store.upsertMissions([mission("ms_0", num: 60)])
        await sync.start()
        states.yield(.catchingUp)
        try await waitUntil { await sync.isCatchingUpForTesting }
        markers.yield(milestoneMarker())
        try await waitUntil { await sync.hasDeferredChangesForTesting }
        XCTAssertEqual(api.detailCalls, [])
        states.yield(.running)
        try await waitUntil { (try? store.mission(id: "ms_1")) != nil }
        markers.yield(milestoneMarker())
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(api.detailCalls, ["ms_1"], "known by now, so the second change downloads nothing")
        XCTAssertEqual(api.listCalls, 0)
        await sync.stop()
    }

    func testADeviceWithNoMissionsReadsTheListAtOnce() async throws {
        let api = FakeMissions()
        api.list = [mission("ms_1", num: 61)]
        let (sync, _, _, _) = try make(api: api, listScreens: ListScreens(showing: false))
        let first = await sync.refreshAtLaunch()
        XCTAssertEqual(first, .succeeded)
        let second = await sync.refreshAtLaunch()
        XCTAssertEqual(second, .stopped)
        XCTAssertEqual(api.listCalls, 1)
    }

    /// The badge adds up each mission's needs-you count, so an answered
    /// item must lower it without the mission being downloaded.
    func testAnItemChangeRecountsNeedsYouFromTheStoredItems() async throws {
        let api = FakeMissions()
        let (sync, store, _, _) = try make(api: api, listScreens: ListScreens(showing: false))
        let known = mission("ms_1", num: 61)
        try store.upsertMissions([Mission(id: known.id, num: known.num, title: known.title, originConvoID: known.originConvoID,
                                          createdAt: known.createdAt, updatedAt: known.updatedAt, needsYou: 3)])
        func item(_ id: String, _ num: Int, _ awaiting: ItemAwaiting?, _ state: ItemState = .open) -> TrackerItem {
            TrackerItem(id: id, num: num, kind: .question, state: state, awaiting: awaiting, title: id,
                        originConvoID: "c1", missionID: "ms_1", missionNum: 61)
        }
        try store.upsertItems([item("it_1", 1, .user), item("it_2", 2, .agent), item("it_3", 3, .user, .closed)])
        await sync.itemsChanged(inMission: "ms_1")
        XCTAssertEqual(try store.mission(id: "ms_1")?.needsYou, 1)
        XCTAssertEqual(api.detailCalls, [])
        let changed = await sync.hasDeferredChangesForTesting
        XCTAssertTrue(changed, "the list's other counts are read when it is next on screen")
    }

    /// Closed over items still waiting on the user: they stop counting on
    /// the badge at once, live or from a catch-up, with nothing downloaded.
    func testACloseReachesTheStoredMissionWithNoListOnScreen() async throws {
        let api = FakeMissions()
        let (sync, store, markers, states) = try make(api: api, listScreens: ListScreens(showing: false))
        try store.upsertMissions([mission("ms_1", num: 61), mission("ms_2", num: 62)])
        func closed(_ id: String, _ num: Int) -> (convoID: String, marker: MissionMarker) {
            (convoID: "c1", marker: .mission(MissionMarkerEvent(missionID: id, num: num, action: .closed)))
        }
        await sync.start()
        markers.yield(closed("ms_1", 61))
        try await waitUntil { try store.mission(id: "ms_1")?.state == .closed }
        states.yield(.catchingUp)
        try await waitUntil { await sync.isCatchingUpForTesting }
        markers.yield(closed("ms_2", 62))
        try await waitUntil { try store.mission(id: "ms_2")?.state == .closed }
        states.yield(.running)
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(try store.mission(id: "ms_1")?.title, "M61")
        XCTAssertEqual(api.detailCalls, [])
        XCTAssertEqual(api.listCalls, 0)
        await sync.stop()
    }

    /// An answer the journal gave before the close must not open it again.
    func testACloseOutlastsTheReadsAlreadyOut() async throws {
        let api = FakeMissions()
        api.list = [mission("ms_1", num: 61)]
        api.details["ms_1"] = MissionDetail(mission: mission("ms_1", num: 61), milestones: [], items: [], conversations: [])
        let (sync, store, markers, _) = try make(api: api, listScreens: ListScreens(showing: false))
        try store.upsertMissions([mission("ms_1", num: 61)])
        await sync.start()
        api.blockNextList = true
        api.blockNextDetail = true
        let list = Task { await sync.refresh() }
        let detail = Task { await sync.refreshMission(id: "ms_1") }
        try await waitUntil { api.isListGated && api.isDetailGated }
        markers.yield((convoID: "c1", marker: .mission(MissionMarkerEvent(missionID: "ms_1", num: 61, action: .closed))))
        try await waitUntil { try store.mission(id: "ms_1")?.state == .closed }
        api.releaseListGate()
        _ = await list.value
        XCTAssertEqual(try store.mission(id: "ms_1")?.state, .closed, "the older list leaves it closed")
        api.releaseDetailGate()
        _ = await detail.value
        XCTAssertEqual(try store.mission(id: "ms_1")?.state, .closed, "and so does the older mission")
        await sync.stop()
    }

    /// The same for a mission this device has never held: the older list
    /// still brings it, closed.
    func testAMissionThatClosesBeforeItIsStoredArrivesClosed() async throws {
        let api = FakeMissions()
        api.list = [mission("ms_1", num: 61), mission("ms_2", num: 63)]
        let (sync, store, markers, states) = try make(api: api, listScreens: ListScreens(showing: false))
        try store.upsertMissions([mission("ms_1", num: 61)])
        await sync.start()
        api.blockNextList = true
        let list = Task { await sync.refresh() }
        try await waitUntil { api.isListGated }
        states.yield(.catchingUp)
        try? await Task.sleep(nanoseconds: 50_000_000)
        markers.yield((convoID: "c1", marker: .mission(MissionMarkerEvent(missionID: "ms_2", num: 63, action: .closed))))
        try? await Task.sleep(nanoseconds: 100_000_000)
        api.releaseListGate()
        _ = await list.value
        XCTAssertEqual(try store.mission(id: "ms_2")?.state, .closed)
        XCTAssertEqual(try store.mission(id: "ms_1")?.state, .open)
        await sync.stop()
    }

    /// A count the journal took before an item changed must not replace the
    /// one taken from the stored items after it.
    func testARecountOutlastsTheReadsAlreadyOut() async throws {
        let api = FakeMissions()
        let older = Mission(id: "ms_1", num: 61, title: "M61", originConvoID: "c1", needsYou: 1)
        api.list = [older]
        api.details["ms_1"] = MissionDetail(mission: older, milestones: [], items: [], conversations: [])
        let (sync, store, _, _) = try make(api: api, listScreens: ListScreens(showing: false))
        try store.upsertMissions([older])
        api.blockNextList = true
        api.blockNextDetail = true
        let list = Task { await sync.refresh() }
        let detail = Task { await sync.refreshMission(id: "ms_1") }
        try await waitUntil { api.isListGated && api.isDetailGated }
        await sync.itemsChanged(inMission: "ms_1")
        XCTAssertEqual(try store.mission(id: "ms_1")?.needsYou, 0)
        api.releaseListGate()
        _ = await list.value
        XCTAssertEqual(try store.mission(id: "ms_1")?.needsYou, 0, "after the older list")
        api.releaseDetailGate()
        _ = await detail.value
        XCTAssertEqual(try store.mission(id: "ms_1")?.needsYou, 0, "after the older mission")
        await sync.refresh()
        XCTAssertEqual(try store.mission(id: "ms_1")?.needsYou, 1, "a read that went out since is believed")
    }

    /// A mission read again after the recount is newer than both the recount
    /// and the list that is still out.
    func testAnOlderListLeavesTheCountOfAMissionReadSinceTheRecount() async throws {
        let api = FakeMissions()
        func counted(_ needsYou: Int) -> Mission {
            Mission(id: "ms_1", num: 61, title: "M61", originConvoID: "c1", updatedAt: Date(timeIntervalSince1970: 2), needsYou: needsYou)
        }
        api.list = [counted(1)]
        api.details["ms_1"] = MissionDetail(mission: counted(2), milestones: [], items: [], conversations: [])
        let (sync, store, _, _) = try make(api: api, listScreens: ListScreens(showing: false))
        try store.upsertMissions([counted(1)])
        api.blockNextList = true
        let list = Task { await sync.refresh() }
        try await waitUntil { api.isListGated }
        await sync.itemsChanged(inMission: "ms_1")
        await sync.refreshMission(id: "ms_1")
        XCTAssertEqual(try store.mission(id: "ms_1")?.needsYou, 2)
        api.releaseListGate()
        _ = await list.value
        XCTAssertEqual(try store.mission(id: "ms_1")?.needsYou, 2)
    }

    func testANewMissionThatFailedToLoadIsTriedAgainOnTheNextConnect() async throws {
        let api = FakeMissions()
        api.details["ms_2"] = MissionDetail(mission: mission("ms_2", num: 63), milestones: [], items: [], conversations: [])
        api.detailError = URLError(.timedOut)
        let (sync, store, markers, states) = try make(api: api, listScreens: ListScreens(showing: false))
        try store.upsertMissions([mission("ms_1", num: 61)])
        await sync.start()
        markers.yield((convoID: "c1", marker: .mission(MissionMarkerEvent(missionID: "ms_2", num: 63, action: .created))))
        try await waitUntil { await sync.hasDeferredChangesForTesting }
        XCTAssertEqual(api.detailCalls, ["ms_2"])
        api.detailError = nil
        states.yield(.running)
        try await waitUntil { try store.mission(id: "ms_2") != nil }
        XCTAssertEqual(api.detailCalls, ["ms_2", "ms_2"])
        XCTAssertEqual(api.listCalls, 0)
        await sync.stop()
    }

    func testAnItemChangeReadsTheMissionWhileAListIsOnScreen() async throws {
        let api = FakeMissions()
        let (sync, store, _, _) = try make(api: api)
        try store.upsertMissions([mission("ms_1", num: 61)])
        await sync.itemsChanged(inMission: "ms_1")
        XCTAssertEqual(api.detailCalls, ["ms_1"])
    }

    // MARK: Pacing

    func testAQuietReconnectInsideTheIntervalReadsNothing() async throws {
        let api = FakeMissions()
        api.list = [mission("ms_1", num: 61)]
        let (sync, _, _, states) = try make(api: api, pacer: RefreshPacer(interval: .seconds(600), activity: AppActivity()))
        await sync.start()
        states.yield(.running)
        try await waitUntil { api.listCalls == 1 }
        states.yield(.connecting)
        states.yield(.catchingUp)
        states.yield(.running)
        try? await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(api.listCalls, 1)
        await sync.stop()
    }

    func testABackgroundMarkerWaitsForTheFront() async throws {
        let api = FakeMissions()
        api.list = [mission("ms_1", num: 61)]
        let activity = AppActivity(active: false)
        let (sync, _, markers, states) = try make(api: api, pacer: RefreshPacer(interval: .seconds(600), activity: activity))
        await sync.start()
        states.yield(.running)
        markers.yield(milestoneMarker())
        try? await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(api.listCalls, 0)
        XCTAssertEqual(api.detailCalls, [])
        activity.setActive(true)
        try await waitUntil { api.listCalls == 1 }
        await sync.stop()
    }

    func testReconnectFetchesTheWholeListIntoTheStore() async throws {
        let api = FakeMissions()
        api.list = [mission("ms_1", num: 61), mission("ms_2", num: 62)]
        let (sync, store, _, states) = try make(api: api)
        await sync.start()
        states.yield(.running)
        try await waitUntil { try store.missions(state: nil).count == 2 }
        XCTAssertEqual(try store.missions(state: nil).map(\.id).sorted(), ["ms_1", "ms_2"])
        await sync.stop()
    }

    /// CodeRabbit #209 MAJOR: the full-list refresh IS authoritative — a
    /// mission the server stops returning must not linger, and neither
    /// must its cached milestones/conversations (no FK cascade on those
    /// tables — `JournalStore.replaceMissions`).
    func testReconnectDropsAMissionTheServerNoLongerReturns() async throws {
        let api = FakeMissions()
        api.list = [mission("ms_1", num: 61), mission("ms_2", num: 62)]
        let (sync, store, _, _) = try make(api: api)
        let firstOutcome = await sync.refresh()
        XCTAssertEqual(firstOutcome, .succeeded)
        try store.replaceMilestones(missionID: "ms_1", [
            Milestone(id: "ml_1", missionID: "ms_1", num: 1, kind: .userInput, title: "step",
                     convoID: "c1", seq: 400, createdAt: Date(timeIntervalSince1970: 4)),
        ])
        try store.replaceMissionConversations(missionID: "ms_1", [
            MissionConversation(id: "c1", title: "Session", box: "box-2", state: "running"),
        ])
        // Fix round 2, L2: a tracker item pointed at "ms_1" must stop
        // naming it once the mission is gone from the cache.
        try store.upsertItems([
            TrackerItem(id: "it_1", num: 900, kind: .task, title: "carry", originConvoID: "c1",
                       missionID: "ms_1", missionNum: 61),
        ])
        api.list = [mission("ms_2", num: 62)]
        let secondOutcome = await sync.refresh()
        XCTAssertEqual(secondOutcome, .succeeded)
        XCTAssertEqual(try store.missions(state: nil).map(\.id), ["ms_2"])
        XCTAssertEqual(try store.milestones(missionID: "ms_1"), [])
        XCTAssertEqual(try store.missionConversations(missionID: "ms_1"), [])
        let survivingItem = try store.item(id: "it_1")
        XCTAssertNil(survivingItem?.missionID, "an item pointed at a deleted mission must be cleared, not left dangling")
        XCTAssertNil(survivingItem?.missionNum)
        await sync.stop()
    }

    /// CodeRabbit #209 fix round 2, H1: a list GET issued before a
    /// mission existed can still be in flight when a marker-driven
    /// detail refresh for that NEW mission completes FIRST — the (now
    /// stale) list response must not delete the mission the detail
    /// refresh just wrote.
    func testAConcurrentDetailRefreshSurvivesAStaleInFlightListRefresh() async throws {
        let api = FakeMissions()
        // The list response, once released, carries its OWN (stale) row
        // for "ms_2" too — not just an absent one — so this pins fix
        // round 3, N3: `keeping:` alone stops the row from being
        // DELETED, but the stale row was still upserted over whatever
        // the concurrent detail fetch just wrote, reverting its fields
        // until the next refresh. The fresh title must survive, not just
        // the row's existence.
        api.list = [
            mission("ms_1", num: 61),
            Mission(id: "ms_2", num: 62, title: "stale title from an earlier snapshot", originConvoID: "c1",
                    updatedAt: Date(timeIntervalSince1970: 1)),
        ]
        api.details = ["ms_2": MissionDetail(mission: mission("ms_2", num: 62), milestones: [], items: [], conversations: [])]
        let (sync, store, _, _) = try make(api: api)
        api.blockNextList = true
        let listTask = Task { await sync.refresh() }
        try await waitUntil { api.isListGated }
        let detailOutcome = await sync.refreshMission(id: "ms_2")
        XCTAssertEqual(detailOutcome, .succeeded)
        XCTAssertEqual(try store.mission(id: "ms_2")?.title, "M62",
                       "the detail refresh must land before the stale list response is even released")
        api.releaseListGate()
        let listOutcome = await listTask.value
        XCTAssertEqual(listOutcome, .succeeded)
        XCTAssertEqual(try store.mission(id: "ms_2")?.title, "M62",
                       "the concurrent detail refresh's fields must survive the now-stale list response's upsert, not just the row's existence")
        await sync.stop()
    }

    /// CodeRabbit #209 fix round 2, addendum (Bugbot on #216): a mission
    /// this device merely failed to DECODE on the next list response —
    /// as opposed to one the server actually stopped returning — must
    /// survive the authoritative replace.
    func testAMissionDroppedByLocalDecodeFailureSurvivesTheReplace() async throws {
        let api = FakeMissions()
        api.list = [mission("ms_1", num: 61)]
        let (sync, store, _, _) = try make(api: api)
        let firstOutcome = await sync.refresh()
        XCTAssertEqual(firstOutcome, .succeeded)
        // "ms_2" is cached some other way (a prior detail refresh, say),
        // and the NEXT list response's row for it fails to decode.
        try store.upsertMissions([mission("ms_2", num: 62)])
        api.listDroppedIDs = ["ms_2"]
        let secondOutcome = await sync.refresh()
        XCTAssertEqual(secondOutcome, .succeeded)
        XCTAssertEqual(try store.missions(state: nil).map(\.id).sorted(), ["ms_1", "ms_2"])
        await sync.stop()
    }

    func testMarkerForAMissionRefetchesThatMissionOnly() async throws {
        let api = FakeMissions()
        api.details = ["ms_1": MissionDetail(
            mission: mission("ms_1", num: 61),
            milestones: [Milestone(id: "ml_1", missionID: "ms_1", num: 62, kind: .userInput, title: "step",
                                   convoID: "c1", seq: 400, createdAt: Date(timeIntervalSince1970: 4))],
            items: [], conversations: [MissionConversation(id: "c1", title: "Session", box: "box-2", state: "running")])]
        let (sync, store, markers, _) = try make(api: api)
        await sync.start()
        markers.yield((convoID: "c1", marker: .milestone(MilestoneMarkerEvent(
            milestoneID: "ml_1", num: 62, kind: .userInput, title: "step",
            missionID: "ms_1", missionNum: 61, missionTitle: nil, by: .agent))))
        try await waitUntil { try store.mission(id: "ms_1") != nil }
        XCTAssertEqual(api.detailCalls, ["ms_1"])
        XCTAssertEqual(try store.milestones(missionID: "ms_1").map(\.seq), [400])
        XCTAssertEqual(try store.missionConversations(missionID: "ms_1").map(\.id), ["c1"])
        // The marker carried NO mission_title — the store still learned the
        // real title, because it came from the fetch, not the marker.
        XCTAssertEqual(try store.mission(id: "ms_1")?.title, "M61")
        await sync.stop()
    }

    /// Mirrors `ItemsSyncTests.testCoalescedRefreshItemAwaitsTheInFlightRun`:
    /// a joiner does not issue its own concurrent GET, but the in-flight run
    /// repeats once more for it before returning — so the joiner's await
    /// really does mean "the store now holds a page fetched after my call
    /// landed," at the cost of one extra request rather than a stale read.
    func testConcurrentRefetchesForOneMissionCoalesceIntoOneRepeatedRequest() async throws {
        let api = FakeMissions()
        api.details = ["ms_1": MissionDetail(mission: mission("ms_1", num: 61), milestones: [], items: [], conversations: [])]
        let (sync, _, _, _) = try make(api: api)
        api.blockNextDetail = true
        let first = Task { await sync.refreshMission(id: "ms_1") }
        try await waitUntil { api.isDetailGated }
        let joinsBefore = await sync.refetchJoins
        let second = Task { await sync.refreshMission(id: "ms_1") }
        // Deterministic joiner barrier (CodeRabbit #209 fix round 2, M1):
        // the earlier version released the gate right after spawning
        // `second`, timed a fixed sleep to give it a chance to (wrongly)
        // return, and only then checked the FINAL call count — on a
        // loaded machine, `second` might not even have been SCHEDULED
        // yet within that sleep, so the assertion could pass for the
        // wrong reason. Waiting on the actor's own `refetchJoins` counter
        // instead proves `second` actually reached the "already in
        // flight" branch and registered itself, with no timing guesswork.
        try await waitUntil { await sync.refetchJoins > joinsBefore }
        XCTAssertEqual(api.detailCalls.filter { $0 == "ms_1" }.count, 1,
                       "only one request may be active before the gate releases")
        api.releaseDetailGate()
        _ = await first.value
        _ = await second.value
        XCTAssertEqual(api.detailCalls.filter { $0 == "ms_1" }.count, 2,
                       "the in-flight run repeats once for the coalesced joiner rather than issuing a separate concurrent GET")
        await sync.stop()
    }

    func testA404MarksTheJournalUnsupportedAndPublishesIt() async throws {
        let api = FakeMissions()
        api.listError = JournalAPIError.notFound
        let (sync, _, _, _) = try make(api: api)
        var seen: [Bool] = []
        let stream = await sync.supportedStream()
        let watcher = Task { for await v in stream { seen.append(v); if seen.count == 2 { return } } }
        let outcome = await sync.refresh()
        XCTAssertEqual(outcome, .unsupported)
        _ = await watcher.value
        XCTAssertEqual(seen, [true, false])
        await sync.stop()
    }

    /// A failed refresh must leave the cached tables exactly as they were —
    /// the mission list keeps showing what it had (spec, Error handling).
    func testAFailedRefreshKeepsTheCacheAndReportsTheFailure() async throws {
        let api = FakeMissions()
        api.list = [mission("ms_1", num: 61)]
        let (sync, store, _, _) = try make(api: api)
        let firstOutcome = await sync.refresh()
        XCTAssertEqual(firstOutcome, .succeeded)
        api.listError = JournalAPIError.transport("offline")
        guard case .failed = await sync.refresh() else { return XCTFail("expected .failed") }
        XCTAssertEqual(try store.missions(state: nil).map(\.id), ["ms_1"])
        // Fix round 3, N5: pins L1's "a transport error is not a support
        // signal" — only `.notFound` (404) may flip `isSupported`.
        let s = await sync.isSupported
        XCTAssertTrue(s)
        await sync.stop()
    }

    func testCloseWritesTheReturnedMissionStraightIntoTheStore() async throws {
        let api = FakeMissions()
        api.details = ["ms_1": MissionDetail(mission: mission("ms_1", num: 61), milestones: [], items: [], conversations: [])]
        let (sync, store, _, _) = try make(api: api)
        try store.upsertMissions([mission("ms_1", num: 61)])
        let closed = try await sync.closeMission(id: "ms_1", summary: "Done.")
        XCTAssertEqual(closed.state, .closed)
        XCTAssertEqual(api.closed.map(\.1), ["Done."])
        XCTAssertEqual(try store.mission(id: "ms_1")?.state, .closed)
        XCTAssertEqual(try store.mission(id: "ms_1")?.closedOverOpenItems, 1)
        await sync.stop()
    }

    /// Fix round 5 (Bugbot): `closeMission` upserted the returned row but
    /// never protected its id — an in-flight list GET issued before the
    /// close landed can still be holding the OLDER, still-open snapshot
    /// when it returns, reverting the just-closed row. Mirrors the H1
    /// race test, but for the close path instead of a detail refresh.
    func testCloseSurvivesAStaleInFlightListRefresh() async throws {
        let api = FakeMissions()
        api.details = ["ms_1": MissionDetail(mission: mission("ms_1", num: 61), milestones: [], items: [], conversations: [])]
        // Still "open" in the gated response — a snapshot taken before
        // the close landed.
        api.list = [mission("ms_1", num: 61)]
        let (sync, store, _, _) = try make(api: api)
        api.blockNextList = true
        let listTask = Task { await sync.refresh() }
        try await waitUntil { api.isListGated }
        let closed = try await sync.closeMission(id: "ms_1", summary: "Done.")
        XCTAssertEqual(closed.state, .closed)
        XCTAssertEqual(try store.mission(id: "ms_1")?.state, .closed,
                       "the close must land before the stale list response is even released")
        api.releaseListGate()
        let listOutcome = await listTask.value
        XCTAssertEqual(listOutcome, .succeeded)
        XCTAssertEqual(try store.mission(id: "ms_1")?.state, .closed,
                       "the closed mission must survive the now-stale, still-open list response")
        await sync.stop()
    }

    /// Polls a condition rather than sleeping a fixed interval.
    private func waitUntil(timeout: TimeInterval = 2, _ condition: () async throws -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if try await condition() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("condition not met within \(timeout)s")
    }
}

/// A mission refetch (marker or page open) racing the iPhone app's
/// background transition: its `UPDATE "mission"` lands on the suspended
/// database. Same contract as `ProjectsSyncSuspensionTests`.
final class MissionsSyncSuspensionTests: XCTestCase {
    private var url: URL!
    private var controller: DatabaseSuspensionController!

    override func setUp() {
        super.setUp()
        url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("missions-suspension-\(UUID().uuidString).sqlite")
        controller = DatabaseSuspensionController()
    }

    override func tearDown() {
        controller.setInBackground(false)
        for suffix in ["", "-wal", "-shm"] {
            try? FileManager.default.removeItem(atPath: url.path + suffix)
        }
        super.tearDown()
    }

    private func mission(_ id: String, title: String) -> Mission {
        Mission(id: id, num: 61, title: title, originConvoID: "c1",
                createdAt: Date(timeIntervalSince1970: 1), updatedAt: Date(timeIntervalSince1970: 2))
    }

    private func waitUntil(timeout: TimeInterval = 2, _ condition: () throws -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while try !condition() {
            guard Date() < deadline else { return XCTFail("timed out") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    /// A marker that arrives in the background while a list read is in
    /// flight, and that read then lands on the suspended database: the
    /// change stays pending, so the return to the front reads the list at
    /// once (not paced) and tells open mission pages.
    func testAChangeHeldDuringASuspendedListReadIsReadOnTheReturnToTheFront() async throws {
        let api = FakeMissions()
        api.list = [mission("ms_1", title: "M")]
        let store = try JournalStore(databaseURL: url, ownSender: "user:alice", observesSuspension: true)
        let activity = AppActivity(active: true)
        let (markers, mc) = AsyncStream<(convoID: String, marker: MissionMarker)>.makeStream()
        let (states, sc) = AsyncStream<SyncConnectionState>.makeStream()
        let sync = MissionsSync(api: api, store: store, markers: { markers }, connectionStates: { states },
                                pacer: RefreshPacer(interval: .seconds(600), activity: activity))
        await sync.start()
        let published = NSLock()
        nonisolated(unsafe) var publishedIDs: Set<String>?
        let deferred = await sync.deferredMissionsRead()
        let reader = Task { for await ids in deferred { published.withLock { publishedIDs = ids } } }

        api.blockNextList = true
        sc.yield(.running)
        try await waitUntil { api.isListGated }
        activity.setActive(false)
        controller.setInBackground(true)
        mc.yield((convoID: "c1", marker: .milestone(MilestoneMarkerEvent(
            milestoneID: "ml_1", num: 62, kind: .userInput, title: "step",
            missionID: "ms_1", missionNum: 61, missionTitle: nil, by: .agent))))
        try await Task.sleep(for: .milliseconds(100))
        api.releaseListGate()
        try await Task.sleep(for: .milliseconds(100))

        controller.setInBackground(false)
        await sync.databasesResumed()
        activity.setActive(true)
        try await waitUntil { published.withLock { publishedIDs } == ["ms_1"] }
        reader.cancel()
        await sync.stop()
    }

    func testAListReadRefusedBySuspensionComesBackAsChangesUnlessAScreenDrawsTheList() async throws {
        let api = FakeMissions()
        api.list = [mission("ms_1", title: "M")]
        let store = try JournalStore(databaseURL: url, ownSender: "user:alice", observesSuspension: true)
        let screens = ListScreens(showing: false)
        let sync = MissionsSync(api: api, store: store, markers: { AsyncStream { _ in } },
                                connectionStates: { AsyncStream { _ in } }, listScreens: screens)
        _ = await sync.refreshChanges()
        for _ in 1...2 {
            api.blockNextList = true
            let pending = Task { await sync.refreshChanges() }
            try await waitUntil { api.isListGated }
            controller.setInBackground(true)
            api.releaseListGate()
            let outcome = await pending.value
            XCTAssertEqual(outcome, .stopped)
            controller.setInBackground(false)
            await sync.databasesResumed()
            screens.appeared()
        }
        XCTAssertEqual(api.listSinces.map { $0 == nil }, [true, false, false, false, true])
    }

    func testRefetchRefusedBySuspensionIsDeferredNotReportedAndRunsAgainOnResume() async throws {
        let api = FakeMissions()
        let store = try JournalStore(databaseURL: url, ownSender: "user:alice", observesSuspension: true)
        let sync = MissionsSync(api: api, store: store, markers: { AsyncStream { _ in } },
                                connectionStates: { AsyncStream { _ in } })
        try store.upsertMissions([mission("ms_1", title: "Old")])
        api.details = ["ms_1": MissionDetail(mission: mission("ms_1", title: "New"), milestones: [], items: [],
                                             conversations: [])]

        api.blockNextDetail = true
        let pending = Task { await sync.refreshMission(id: "ms_1") }
        try await waitUntil { api.isDetailGated }
        controller.setInBackground(true)
        api.releaseDetailGate()
        let outcome = await pending.value

        XCTAssertEqual(outcome, .stopped, "a suspension is deferred work, not a failure to show")
        XCTAssertEqual(try store.mission(id: "ms_1")?.title, "Old")

        controller.setInBackground(false)
        await sync.databasesResumed()
        XCTAssertEqual(api.detailCalls, ["ms_1", "ms_1"])
        XCTAssertEqual(try store.mission(id: "ms_1")?.title, "New")
    }
}
