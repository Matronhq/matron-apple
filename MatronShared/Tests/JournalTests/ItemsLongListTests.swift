import XCTest
import MatronModels
import MatronEvents
@testable import MatronJournal

/// A journal that pages its list the way the real one does: newest first,
/// `since` as a floor, and a cursor naming the last item of the page before.
/// The pages are tiny, so a list longer than one run reads (50 pages) needs
/// only a few hundred items.
private final class LongListJournal: ItemsProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var _items: [String: TrackerItem] = [:]
    private var _shared: [String: TrackerItem] = [:]
    private var _queries: [ItemsListQuery] = []
    private var _itemCalls: [String] = []
    private var _failListCall: Int?
    private var _rejectCursors = false
    private var _holdOlderPages = false
    private var _heldPages: [CheckedContinuation<Void, Never>] = []
    private var _holdChanges = false
    private var _heldChanges: [CheckedContinuation<Void, Never>] = []
    private var _stallItems = false
    private var _holdItem = false
    private var _heldItems: [CheckedContinuation<Void, Never>] = []
    let pageSize: Int

    init(pageSize: Int = 4) { self.pageSize = pageSize }

    func put(_ items: [TrackerItem]) { lock.withLock { for i in items { _items[i.id] = i } } }
    func putShared(_ items: [TrackerItem]) { lock.withLock { for i in items { _shared[i.id] = i } } }
    func endShare(of id: String) { lock.withLock { _shared[id] = nil } }
    /// Every list request so far.
    var queries: [ItemsListQuery] { lock.withLock { _queries } }
    var ownQueries: [ItemsListQuery] { queries.filter { !$0.shared } }
    var sharedQueries: [ItemsListQuery] { queries.filter(\.shared) }
    var itemCalls: [String] { lock.withLock { _itemCalls } }
    /// The list request, counted from 1, that fails as if offline.
    func failListCall(_ n: Int?) { lock.withLock { _failListCall = n } }
    /// Answers 400 to every cursor, as a journal that no longer reads them.
    func rejectCursors(_ on: Bool) { lock.withLock { _rejectCursors = on } }

    /// Holds every request for a page after the first until released.
    func holdOlderPages() { lock.withLock { _holdOlderPages = true } }
    var isHoldingAPage: Bool { lock.withLock { !_heldPages.isEmpty } }
    func releaseOlderPages() {
        let held = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            _holdOlderPages = false
            defer { _heldPages = [] }
            return _heldPages
        }
        held.forEach { $0.resume() }
    }
    /// Holds the next request for what changed until released.
    func holdNextChanges() { lock.withLock { _holdChanges = true } }
    var isHoldingChanges: Bool { lock.withLock { !_heldChanges.isEmpty } }
    func releaseChanges() {
        let held = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            defer { _heldChanges = [] }
            return _heldChanges
        }
        held.forEach { $0.resume() }
    }
    /// Every read of one item hangs until it is cancelled, as on a
    /// connection that has gone quiet.
    func stallItems() { lock.withLock { _stallItems = true } }
    /// Holds the next read of one item until released.
    func holdNextItem() { lock.withLock { _holdItem = true } }
    var isHoldingAnItem: Bool { lock.withLock { !_heldItems.isEmpty } }
    func releaseItem() {
        let held = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            defer { _heldItems = [] }
            return _heldItems
        }
        held.forEach { $0.resume() }
    }

    func listItems(_ q: ItemsListQuery) async throws -> ItemsPage {
        try Task.checkCancellation()
        let (fails, holds, holdsChanges) = lock.withLock { () -> (Bool, Bool, Bool) in
            _queries.append(q)
            let changes = _holdChanges && q.since != nil
            if changes { _holdChanges = false }
            return (_failListCall == _queries.count, _holdOlderPages && q.cursor != nil, changes)
        }
        if fails { throw JournalAPIError.transport("offline") }
        if holdsChanges { await withCheckedContinuation { c in lock.withLock { _heldChanges.append(c) } } }
        if holds {
            await withCheckedContinuation { c in
                // Released between the check above and here: go on at once.
                let released = lock.withLock { () -> Bool in
                    if _holdOlderPages { _heldPages.append(c) }
                    return !_holdOlderPages
                }
                if released { c.resume() }
            }
        }
        if q.cursor != nil, lock.withLock({ _rejectCursors }) { throw JournalAPIError.http(status: 400, message: "bad_request") }
        return lock.withLock {
            var rows = Array((q.shared ? _shared : _items).values)
            if let convo = q.convoID { rows = rows.filter { $0.originConvoID == convo } }
            if let state = q.state { rows = rows.filter { $0.state == state } }
            if let since = q.since { rows = rows.filter { $0.updatedAt >= since } }
            rows.sort { ($0.updatedAt, $0.num) > ($1.updatedAt, $1.num) }
            if let cursor = q.cursor {
                let parts = cursor.split(separator: "/").compactMap { Double($0) }
                rows = rows.filter { ($0.updatedAt.timeIntervalSince1970, Double($0.num)) < (parts[0], parts[1]) }
            }
            let page = Array(rows.prefix(pageSize))
            let more = rows.count > pageSize
            return ItemsPage(items: page, nextCursor: more ? page.last.map { "\($0.updatedAt.timeIntervalSince1970)/\($0.num)" } : nil)
        }
    }

    func item(id: String) async throws -> (item: TrackerItem, comments: [TrackerComment]) {
        let holds = lock.withLock { () -> Bool in
            _itemCalls.append(id)
            defer { _holdItem = false }
            return _holdItem
        }
        if lock.withLock({ _stallItems }) { try await Task.sleep(for: .seconds(60)) }
        if holds { await withCheckedContinuation { c in lock.withLock { _heldItems.append(c) } } }
        guard let item = lock.withLock({ _items[id] ?? _shared[id] }) else { throw JournalAPIError.notFound }
        return (item, [])
    }

    func createItem(_ new: NewItem, idempotencyKey: String?) async throws -> TrackerItem { fatalError() }
    func updateItem(id: String, _ patch: ItemPatch) async throws -> TrackerItem { fatalError() }
    func commentItem(id: String, body: String, attachments: [TrackerAttachment], action: String?, replyTo: String?, idempotencyKey: String?) async throws -> (item: TrackerItem, comment: TrackerComment?) { fatalError() }
    func closeItem(id: String, resolution: ItemResolution, comment: String?) async throws -> TrackerItem { fatalError() }
    func reopenItem(id: String, comment: String?) async throws -> TrackerItem { fatalError() }
    func rankItem(id: String, _ change: ItemRankChange) async throws -> TrackerItem { fatalError() }
    func uploadMedia(_ data: Data, contentType: String) async throws -> String { "blob" }
}

/// A tracker longer than one run of the list read covers: it is downloaded
/// once, not again on every reconnect and every return to the front, and it
/// stays out of the way of the thread the user is opening.
final class ItemsLongListTests: XCTestCase {
    /// More pages than one run of the list read used to take (50).
    private let long = 240

    private func item(_ n: Int, updated: TimeInterval? = nil, title: String = "T") -> TrackerItem {
        TrackerItem(id: "it_\(n)", num: n, kind: .task, title: title, originConvoID: "c1",
                    updatedAt: Date(timeIntervalSince1970: updated ?? TimeInterval(1_000 + n)))
    }

    /// An item of another person's mission: no origin conversation.
    private func granted(_ n: Int) -> TrackerItem {
        TrackerItem(id: "it_\(n)", num: n, kind: .task, title: "Theirs", originConvoID: "",
                    updatedAt: Date(timeIntervalSince1970: TimeInterval(1_000 + n)), missionID: "ms_bob", missionNum: 3)
    }

    private func make(_ api: LongListJournal, reconcileInterval: TimeInterval? = nil,
                      pacer: RefreshPacer = RefreshPacer(interval: .zero, activity: AppActivity()))
        throws -> (ItemsSync, JournalStore, AsyncStream<SyncConnectionState>.Continuation) {
        let store = try makeTestStore(.queue)
        let (states, continuation) = AsyncStream<SyncConnectionState>.makeStream()
        let sync = ItemsSync(api: api, store: store, markers: { AsyncStream { _ in } }, connectionStates: { states },
                             reconcileInterval: reconcileInterval,
                             listPacer: pacer)
        return (sync, store, continuation)
    }

    private func waitUntil(_ what: String, _ condition: () throws -> Bool) async throws {
        let deadline = Date().addingTimeInterval(5)
        while try !condition() {
            guard Date() < deadline else { return XCTFail("timed out waiting until \(what)") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    // MARK: Reading the list once

    func testALongListIsReadOnceThenOnlyForWhatChanged() async throws {
        let api = LongListJournal()
        api.put((1...long).map { item($0) })
        let (sync, store, _) = try make(api)

        await sync.refresh(scope: .all)
        await sync.refresh(scope: .all)
        XCTAssertEqual(try store.items(scope: .all).count, long, "every item arrives, however long the list")

        let before = api.queries.count
        api.put([item(7, updated: 5_000, title: "Changed")])
        await sync.refresh(scope: .all)
        XCTAssertEqual(api.queries.count - before, 1, "one request brings what changed")
        XCTAssertNotNil(api.queries.last?.since)
        XCTAssertEqual(try store.item(id: "it_7")?.title, "Changed")
    }

    func testAnInterruptedReadCarriesOnWhereItStopped() async throws {
        let api = LongListJournal()
        api.put((1...40).map { item($0) })
        let (sync, store, _) = try make(api)

        api.failListCall(6)
        guard case .failed = await sync.refresh(scope: .all) else { return XCTFail("expected a failure") }
        XCTAssertEqual(try store.items(scope: .all).count, 20)

        await sync.refresh(scope: .all)
        XCTAssertEqual(try store.items(scope: .all).count, 40)
        // 10 pages in all: the one that failed is asked for twice, and the
        // second run starts with one request for what changed meanwhile.
        XCTAssertEqual(api.queries.count, 12, "the pages already read are not read again")
    }

    func testAnItemThatChangesWhileTheOlderPagesAreReadIsNotMissed() async throws {
        let api = LongListJournal()
        api.put((1...40).map { item($0) })
        let (sync, store, _) = try make(api)
        api.holdOlderPages()
        let first = Task { await sync.refresh(scope: .all) }
        try await waitUntil("an older page is asked for") { api.isHoldingAPage }
        // Moves from the part not read yet to the front of the list.
        api.put([item(2, updated: 5_000, title: "Changed")])
        api.releaseOlderPages()
        _ = await first.value

        await sync.refresh(scope: .all)
        XCTAssertEqual(try store.items(scope: .all).count, 40)
        XCTAssertEqual(try store.item(id: "it_2")?.title, "Changed")
    }

    func testARefusedCursorStartsTheListAgain() async throws {
        let api = LongListJournal()
        api.put((1...40).map { item($0) })
        let (sync, store, _) = try make(api)
        api.failListCall(4)
        _ = await sync.refresh(scope: .all)

        api.rejectCursors(true)
        _ = await sync.refresh(scope: .all)
        api.rejectCursors(false)
        await sync.refresh(scope: .all)
        XCTAssertEqual(try store.items(scope: .all).count, 40)
    }

    /// The cursor is refused while a read of what changed is on its way: that
    /// read must not leave a watermark behind, which would hide the older
    /// items for good.
    func testACursorRefusedDuringAnotherReadStillStartsTheListAgain() async throws {
        let api = LongListJournal()
        api.put((1...40).map { item($0) })
        let (sync, store, _) = try make(api)
        api.holdOlderPages()
        let first = Task { await sync.refresh(scope: .all) }
        try await waitUntil("an older page is asked for") { api.isHoldingAPage }
        api.holdNextChanges()
        let second = Task { await sync.refresh(scope: .all) }
        try await waitUntil("what changed is asked for") { api.isHoldingChanges }
        api.rejectCursors(true)
        api.releaseOlderPages()
        guard case .failed = await first.value else { return XCTFail("the cursor was refused") }
        api.rejectCursors(false)
        api.releaseChanges()
        guard case .failed = await second.value else { return XCTFail("the list is not complete") }

        await sync.refresh(scope: .all)
        XCTAssertEqual(try store.items(scope: .all).count, 40)
    }

    /// Left for the background partway, the list is not complete and must
    /// not be reported as if it were; the return carries on.
    func testAReadCutShortByTheBackgroundIsNotReportedAsComplete() async throws {
        let api = LongListJournal()
        api.put((1...40).map { item($0) })
        let activity = AppActivity()
        let (sync, store, _) = try make(api, pacer: RefreshPacer(interval: .seconds(600), activity: activity))
        api.holdOlderPages()
        let refresh = Task { await sync.refresh(scope: .all) }
        try await waitUntil("an older page is asked for") { api.queries.count == 2 }
        activity.setActive(false)
        api.releaseOlderPages()
        guard case .failed = await refresh.value else { return XCTFail("the list is not complete") }
        XCTAssertLessThan(try store.items(scope: .all).count, 40)

        activity.setActive(true)
        let outcome = await sync.refresh(scope: .all)
        XCTAssertEqual(outcome, .succeeded)
        XCTAssertEqual(try store.items(scope: .all).count, 40)
    }

    /// An older page that fails is asked for again on the next reconnect,
    /// however soon that comes.
    func testAFailedOlderPageIsAskedForAgainOnTheNextReconnect() async throws {
        let api = LongListJournal()
        api.put((1...40).map { item($0) })
        let (sync, store, states) = try make(api, pacer: RefreshPacer(interval: .seconds(600), activity: AppActivity()))
        api.failListCall(3)
        await sync.start()
        states.yield(.catchingUp)
        try await waitUntil("a page has failed") { api.queries.count == 3 }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertLessThan(try store.items(scope: .all).count, 40)
        states.yield(.connecting)
        states.yield(.catchingUp)
        try await waitUntil("the rest has arrived") { try store.items(scope: .all).count == 40 }
        await sync.stop()
    }

    // MARK: Staying out of the way

    func testTheReturnToTheFrontDoesNotWaitForTheOlderPages() async throws {
        let api = LongListJournal()
        api.put((1...40).map { item($0) })
        let (sync, store, _) = try make(api)
        api.holdOlderPages()
        let returned = expectation(description: "the return's own read is done")
        Task { await sync.refreshOnReturn(); returned.fulfill() }
        await fulfillment(of: [returned], timeout: 5)
        XCTAssertNotNil(try store.item(id: "it_40"), "the newest items are here")
        api.releaseOlderPages()
        try await waitUntil("the older pages have arrived") { try store.items(scope: .all).count == 40 }
    }

    func testAnOpenPageHearsOfItsNewerItemBeforeTheOlderPagesArrive() async throws {
        let api = LongListJournal()
        api.put((1...40).map { item($0) })
        let (sync, _, _) = try make(api)
        let stream = await sync.deferredItemsRead()
        let named = expectation(description: "the open page is told")
        let listening = Task { for await ids in stream where ids.contains("it_40") { named.fulfill(); return } }
        defer { listening.cancel() }
        api.holdOlderPages()
        let refresh = Task { await sync.refresh(scope: .all) }
        await fulfillment(of: [named], timeout: 5)
        api.releaseOlderPages()
        _ = await refresh.value
    }

    func testTheOlderPagesWaitForAThreadBeingRead() async throws {
        let api = LongListJournal()
        api.put((1...40).map { item($0) })
        let (sync, store, _) = try make(api)
        api.holdNextItem()
        let thread = Task { await sync.refreshItem(id: "it_3") }
        try await waitUntil("the thread is being read") { api.isHoldingAnItem }
        let refresh = Task { await sync.refresh(scope: .all) }
        try await waitUntil("the newest page is read") { !api.queries.isEmpty }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(api.queries.count, 1, "no older page is asked for while a thread is being read")
        api.releaseItem()
        await thread.value
        _ = await refresh.value
        XCTAssertEqual(try store.items(scope: .all).count, 40)
    }

    /// Signing out must not wait for a thread that never arrives.
    func testStoppingDoesNotWaitForAStalledThread() async throws {
        let api = LongListJournal()
        api.put((1...40).map { item($0) })
        let (sync, _, _) = try make(api)
        api.stallItems()
        let thread = Task { await sync.refreshItem(id: "it_3") }
        try await waitUntil("the thread is asked for") { api.itemCalls == ["it_3"] }
        let refresh = Task { await sync.refresh(scope: .all) }
        try await waitUntil("the newest page is read") { !api.queries.isEmpty }
        try await Task.sleep(for: .milliseconds(100))
        let stopped = expectation(description: "stopped")
        Task { await sync.stop(); stopped.fulfill() }
        await fulfillment(of: [stopped], timeout: 5)
        thread.cancel(); refresh.cancel()
    }

    // MARK: Ended shares

    func testLookingForEndedSharesDoesNotReadTheUsersOwnList() async throws {
        let api = LongListJournal()
        api.put((1...long).map { item($0) })
        let (sync, store, _) = try make(api)
        try store.upsertItems([granted(900), granted(901)])
        api.putShared([granted(901)])

        let outcome = await sync.reconcile()

        XCTAssertEqual(outcome, .succeeded)
        XCTAssertEqual(api.ownQueries.count, 0)
        XCTAssertNil(try store.item(id: "it_900"), "its share ended")
        XCTAssertNotNil(try store.item(id: "it_901"))
    }

    func testAReconnectDoesNotReadTheWholeListAgain() async throws {
        let api = LongListJournal()
        api.put((1...long).map { item($0) })
        let (sync, store, states) = try make(api, reconcileInterval: 6 * 60 * 60)
        await sync.start()
        states.yield(.running)
        try await waitUntil("the whole list is here") { try store.items(scope: .all).count == long }
        try await Task.sleep(for: .milliseconds(200))
        let before = api.queries.count
        for _ in 0..<3 {
            states.yield(.connecting)
            states.yield(.catchingUp)
            states.yield(.running)
        }
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertLessThanOrEqual(api.queries.count - before, 6, "two small requests for each reconnect, no more")
        await sync.stop()
    }
}
