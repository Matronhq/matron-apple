import XCTest
import MatronModels
import MatronEvents
@testable import MatronJournal

private final class Atomic<T>: @unchecked Sendable {
    private let lock = NSLock(); private var value: T
    init(_ value: T) { self.value = value }
    func get() -> T { lock.withLock { value } }
    func set(_ v: T) { lock.withLock { value = v } }
}

private final class IDRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var ids: [String] = []
    func record(_ id: String) { lock.withLock { ids.append(id) } }
    var recorded: [String] { lock.withLock { ids } }
}

private final class FakeItems: ItemsProviding, @unchecked Sendable {
    let lock = NSLock()
    private var _listResponses: [ItemsPage] = []
    private var _listQueries: [ItemsListQuery] = []
    private var _detail: [String: (TrackerItem, [TrackerComment])] = [:]
    private var _commentCalls: [(String, String)] = []
    private var _commentActions: [String?] = []
    private var _commentReplyTos: [String?] = []
    private var _commentAttachments: [[TrackerAttachment]] = []
    private var _failComments = false
    private var _listError: Error?
    /// Per-call error queue, checked before `listError`: `nil` means
    /// "succeed this call" (fall through to `listResponses`), non-nil
    /// means "throw this specific error for this call only". Lets a test
    /// script "page 1 succeeds, page 2 throws" (fix round 1, CRITICAL #1's
    /// mid-pagination-failure test) without `listError`'s blanket
    /// every-call behavior.
    private var _listErrorQueue: [Error?] = []
    /// Per-item override for `commentItem`, so one outbox row can be a
    /// poison rejection while another (different item) in the same drain
    /// pass still succeeds (fix round 1, IMPORTANT #4).
    private var _commentErrorForItemID: [String: Error] = [:]
    /// Items whose CURRENT actions no longer include whatever a tap sends:
    /// a `commentItem` carrying an `action` answers the journal's
    /// 400 `{error:"unknown_action"}`; one without an action succeeds.
    private var _staleActionItemIDs: Set<String> = []
    /// Fix wave, item G: when set, the NEXT `commentItem` call suspends on
    /// `_gate` instead of returning immediately, so a test can call
    /// `sync.stop()` while a drain is genuinely in flight (rather than
    /// racing a real network call) and then release it to observe what
    /// resumes.
    private var _blockNextComment = false
    private var _gate: CheckedContinuation<Void, Never>?
    /// Fix wave, item I2: the sibling gate for `createItem`, so a test can
    /// prove `ItemsSync.enqueueCreate` returns before its background
    /// drain's network call completes — hold this open, call
    /// `enqueueCreate`, observe it already returned, THEN release.
    private var _blockNextCreate = false
    private var _createGate: CheckedContinuation<Void, Never>?
    /// Bugbot (PR #198): the gate for `item(id:)`, so a test can hold one
    /// refetch open and prove a second, coalesced `refreshItem` for the
    /// same id awaits it rather than returning at once.
    private var _blockNextItem = false
    private var _itemGate: CheckedContinuation<Void, Never>?
    private var _itemCalls = 0
    /// Answers for `item(id:)` that are served once and then forgotten, so
    /// a test can let the drain's own read of a question succeed while the
    /// refetch after the post still fails (no `detail`).
    private var _detailOnce: [String: (TrackerItem, [TrackerComment])] = [:]
    private var _createError: Error?
    private var _createCalls = 0
    /// Every id `item(id:)` was asked for, in order.
    private var _itemIDsFetched: [String] = []
    /// Fix round 3: the gate for `listItems`, so a test can hold one
    /// `refresh(scope:)` open inside its network call and prove a second,
    /// concurrent refresh of the same scope joins it instead of issuing a
    /// second paginated GET.
    private var _blockNextList = false
    /// A QUEUE, not a single slot: the wipe
    /// regression test needs two `listItems` calls gated at once (an
    /// unrelated scope `stop()` genuinely blocks on, and the `.all`
    /// scope whose live-while-gated registration the old wipe deleted).
    /// A single slot would have the second gate silently overwrite and
    /// leak the first's continuation. `releaseListGate()` pops FIFO —
    /// every pre-existing single-gate-at-a-time test is unaffected.
    private var _listGates: [CheckedContinuation<Void, Never>] = []

    var listResponses: [ItemsPage] {
        get { lock.withLock { _listResponses } }
        set { lock.withLock { _listResponses = newValue } }
    }
    var listQueries: [ItemsListQuery] { lock.withLock { _listQueries } }
    var detail: [String: (TrackerItem, [TrackerComment])] {
        get { lock.withLock { _detail } }
        set { lock.withLock { _detail = newValue } }
    }
    var detailOnce: [String: (TrackerItem, [TrackerComment])] {
        get { lock.withLock { _detailOnce } }
        set { lock.withLock { _detailOnce = newValue } }
    }
    /// Thrown by every `createItem` while set.
    var createError: Error? {
        get { lock.withLock { _createError } }
        set { lock.withLock { _createError = newValue } }
    }
    var createCalls: Int { lock.withLock { _createCalls } }
    var commentCalls: [(String, String)] { lock.withLock { _commentCalls } }
    /// The `action` each `commentItem` call carried, in call order.
    var commentActions: [String?] { lock.withLock { _commentActions } }
    /// The `replyTo` each `commentItem` call carried, in order.
    var commentReplyTos: [String?] { lock.withLock { _commentReplyTos } }
    /// The attachments each `commentItem` call carried, in call order.
    var commentAttachments: [[TrackerAttachment]] { lock.withLock { _commentAttachments } }
    var failComments: Bool {
        get { lock.withLock { _failComments } }
        set { lock.withLock { _failComments = newValue } }
    }
    var listError: Error? {
        get { lock.withLock { _listError } }
        set { lock.withLock { _listError = newValue } }
    }
    var listErrorQueue: [Error?] {
        get { lock.withLock { _listErrorQueue } }
        set { lock.withLock { _listErrorQueue = newValue } }
    }
    var commentErrorForItemID: [String: Error] {
        get { lock.withLock { _commentErrorForItemID } }
        set { lock.withLock { _commentErrorForItemID = newValue } }
    }
    var staleActionItemIDs: Set<String> {
        get { lock.withLock { _staleActionItemIDs } }
        set { lock.withLock { _staleActionItemIDs = newValue } }
    }
    var blockNextComment: Bool {
        get { lock.withLock { _blockNextComment } }
        set { lock.withLock { _blockNextComment = newValue } }
    }
    /// True once a `commentItem` call is actually suspended on the gate —
    /// lets a test wait for the in-flight call to truly be in-flight
    /// before calling `stop()`, instead of racing a fixed sleep against
    /// the actor hop.
    var isGated: Bool { lock.withLock { _gate != nil } }
    var blockNextItem: Bool {
        get { lock.withLock { _blockNextItem } }
        set { lock.withLock { _blockNextItem = newValue } }
    }
    var isItemGated: Bool { lock.withLock { _itemGate != nil } }
    var blockNextList: Bool {
        get { lock.withLock { _blockNextList } }
        set { lock.withLock { _blockNextList = newValue } }
    }
    var isListGated: Bool { lock.withLock { !_listGates.isEmpty } }
    /// How many `listItems` calls are CURRENTLY suspended on a gate —
    /// lets a test wait for a SECOND concurrent gate specifically, not
    /// just "at least one" (`isListGated` alone can't distinguish that).
    var listGateCount: Int { lock.withLock { _listGates.count } }
    /// Releases the OLDEST held gate — a no-op if none is held.
    func releaseListGate() {
        let cont = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            guard !_listGates.isEmpty else { return nil }
            return _listGates.removeFirst()
        }
        cont?.resume()
    }
    var itemCalls: Int { lock.withLock { _itemCalls } }
    var itemIDsFetched: [String] { lock.withLock { _itemIDsFetched } }
    func releaseItemGate() {
        let cont = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            let c = _itemGate; _itemGate = nil; return c
        }
        cont?.resume()
    }
    /// Resumes a `commentItem` call currently suspended on the gate, if
    /// any. A no-op if nothing is waiting (e.g. called before the drain
    /// actually reached the gated call).
    func releaseGate() {
        let cont = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            let c = _gate; _gate = nil; return c
        }
        cont?.resume()
    }
    var blockNextCreate: Bool {
        get { lock.withLock { _blockNextCreate } }
        set { lock.withLock { _blockNextCreate = newValue } }
    }
    /// True once a `createItem` call is actually suspended on its gate.
    var isCreateGated: Bool { lock.withLock { _createGate != nil } }
    func releaseCreateGate() {
        let cont = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            let c = _createGate; _createGate = nil; return c
        }
        cont?.resume()
    }

    func listItems(_ q: ItemsListQuery) async throws -> ItemsPage {
        // Fix round 2, CRITICAL #1: a cancelled drain Task must actually
        // throw here, the way a cancelled `URLSession.data(for:)` would in
        // production — otherwise a test can't tell a self-cancelling retry
        // apart from a working one (nothing else in this fake blocks on
        // real I/O that the runtime would cancel for us).
        try Task.checkCancellation()
        lock.withLock { _listQueries.append(q) }
        let shouldGateList = lock.withLock { () -> Bool in
            guard _blockNextList else { return false }
            _blockNextList = false
            return true
        }
        if shouldGateList {
            await withCheckedContinuation { cont in lock.withLock { _listGates.append(cont) } }
        }
        // Two-step lock: first check whether a queued entry exists at all
        // (so an empty queue correctly falls through to the blanket
        // `listError`), THEN pop it. Collapsing this into one `withLock`
        // that returns `Error?` and assigning it to an `Error??` local
        // silently auto-wraps `.none` into `.some(.none)` — which made
        // `if let` on the outer optional always succeed and permanently
        // shadowed the `listError` fallback.
        let hasQueued = lock.withLock { !_listErrorQueue.isEmpty }
        if hasQueued {
            let queuedError = lock.withLock { _listErrorQueue.removeFirst() }
            if let err = queuedError { throw err }
        } else if let err = listError {
            throw err
        }
        return lock.withLock { _listResponses.isEmpty ? ItemsPage(items: [], nextCursor: nil) : _listResponses.removeFirst() }
    }
    func item(id: String) async throws -> (item: TrackerItem, comments: [TrackerComment]) {
        try Task.checkCancellation()
        let shouldGate = lock.withLock { () -> Bool in
            _itemCalls += 1
            _itemIDsFetched.append(id)
            guard _blockNextItem else { return false }
            _blockNextItem = false
            return true
        }
        if shouldGate {
            await withCheckedContinuation { cont in lock.withLock { _itemGate = cont } }
        }
        if let once = lock.withLock({ _detailOnce.removeValue(forKey: id) }) { return (once.0, once.1) }
        guard let d = detail[id] else { throw JournalAPIError.notFound }
        return (d.0, d.1)
    }
    func createItem(_ new: NewItem, idempotencyKey: String?) async throws -> TrackerItem {
        let shouldGate = lock.withLock { () -> Bool in
            guard _blockNextCreate else { return false }
            _blockNextCreate = false
            return true
        }
        if shouldGate {
            await withCheckedContinuation { cont in lock.withLock { _createGate = cont } }
        }
        lock.withLock { _createCalls += 1 }
        if let err = createError { throw err }
        return TrackerItem(id: "it_new", num: 9, kind: new.kind, title: new.title, originConvoID: new.convoID)
    }
    func updateItem(id: String, _ patch: ItemPatch) async throws -> TrackerItem { fatalError() }
    func commentItem(id: String, body: String, attachments: [TrackerAttachment], action: String?, replyTo: String?, idempotencyKey: String?) async throws -> (item: TrackerItem, comment: TrackerComment?) {
        try Task.checkCancellation()
        let shouldGate = lock.withLock { () -> Bool in
            guard _blockNextComment else { return false }
            _blockNextComment = false
            return true
        }
        if shouldGate {
            await withCheckedContinuation { cont in lock.withLock { _gate = cont } }
        }
        lock.withLock { _commentCalls.append((id, idempotencyKey ?? "")); _commentActions.append(action); _commentReplyTos.append(replyTo); _commentAttachments.append(attachments) }
        if let err = commentErrorForItemID[id] { throw err }
        if action != nil, staleActionItemIDs.contains(id) { throw JournalAPIError.http(status: 400, message: "unknown_action") }
        if failComments { throw JournalAPIError.transport("offline") }
        let item = TrackerItem(id: id, num: 1, kind: .question, awaiting: .agent, title: "Q", originConvoID: "c1")
        return (item, TrackerComment(id: "ic_srv", itemID: id, author: .user, body: body, action: action, replyTo: replyTo))
    }
    func closeItem(id: String, resolution: ItemResolution, comment: String?) async throws -> TrackerItem { fatalError() }
    func reopenItem(id: String, comment: String?) async throws -> TrackerItem { fatalError() }
    func rankItem(id: String, _ change: ItemRankChange) async throws -> TrackerItem { fatalError() }
    func uploadMedia(_ data: Data, contentType: String) async throws -> String { "blob" }

    /// File uploads, for replies queued with their files: each call
    /// records the file it was given, takes the next scripted error if
    /// there is one, fails while `failUploads` is set, and otherwise
    /// answers `blob-<n>`, counting successful uploads from 1.
    private var _uploadedFiles: [String] = []
    private var _uploadSuccesses = 0
    private var _uploadErrorQueue: [Error?] = []
    private var _failUploads = false
    private var _blockNextUpload = false
    private var _uploadGate: CheckedContinuation<Void, Never>?
    var uploadedFiles: [String] { lock.withLock { _uploadedFiles } }
    var uploadErrorQueue: [Error?] {
        get { lock.withLock { _uploadErrorQueue } }
        set { lock.withLock { _uploadErrorQueue = newValue } }
    }
    var failUploads: Bool {
        get { lock.withLock { _failUploads } }
        set { lock.withLock { _failUploads = newValue } }
    }
    var blockNextUpload: Bool {
        get { lock.withLock { _blockNextUpload } }
        set { lock.withLock { _blockNextUpload = newValue } }
    }
    var isUploadGated: Bool { lock.withLock { _uploadGate != nil } }
    func releaseUploadGate() {
        let cont = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            let c = _uploadGate; _uploadGate = nil; return c
        }
        cont?.resume()
    }
    func uploadMedia(fileAt url: URL, contentType: String) async throws -> String {
        try Task.checkCancellation()
        let shouldGate = lock.withLock { () -> Bool in
            _uploadedFiles.append(url.lastPathComponent)
            guard _blockNextUpload else { return false }
            _blockNextUpload = false
            return true
        }
        if shouldGate {
            await withCheckedContinuation { cont in lock.withLock { _uploadGate = cont } }
        }
        let hasQueued = lock.withLock { !_uploadErrorQueue.isEmpty }
        if hasQueued {
            let queuedError = lock.withLock { _uploadErrorQueue.removeFirst() }
            if let err = queuedError { throw err }
        } else if failUploads {
            throw JournalAPIError.transport("offline")
        }
        return lock.withLock { () -> String in
            _uploadSuccesses += 1
            return "blob-\(_uploadSuccesses)"
        }
    }
}

class ItemsSyncTests: XCTestCase {
    /// `ItemsSyncPoolTests` runs the whole suite again on a pool.
    class var writerKind: StoreWriterKind { .queue }

    private func make(api: FakeItems, retryBase: TimeInterval = 2,
                      reconcileInterval: TimeInterval? = 6 * 60 * 60,
                      listPacer: RefreshPacer = RefreshPacer(interval: .seconds(30), activity: AppActivity())) throws -> (ItemsSync, JournalStore, AsyncStream<(convoID: String, marker: ItemMarkerEvent)>.Continuation, AsyncStream<SyncConnectionState>.Continuation) {
        let store = try makeTestStore(Self.writerKind)
        let (markers, mc) = AsyncStream<(convoID: String, marker: ItemMarkerEvent)>.makeStream()
        let (states, sc) = AsyncStream<SyncConnectionState>.makeStream()
        let sync = ItemsSync(api: api, store: store, markers: { markers }, connectionStates: { states }, retryBase: retryBase,
                             reconcileInterval: reconcileInterval, listPacer: listPacer, ownDeviceID: 7)
        return (sync, store, mc, sc)
    }

    private func marker(_ id: String) -> (convoID: String, marker: ItemMarkerEvent) {
        (convoID: "c1", marker: ItemMarkerEvent(itemID: id, num: 1, kind: .task, title: "T", action: .commented, by: .user))
    }

    // MARK: Reconnect and catch-up pacing

    func testMarkersReplayedInACatchUpAreCoveredByOneListRead() async throws {
        let api = FakeItems()
        api.detail["it_1"] = (item("it_1", num: 1, updated: 5), [])
        api.detail["it_2"] = (item("it_2", num: 2, updated: 6), [])
        let (sync, _, markers, states) = try make(api: api, reconcileInterval: nil)
        await sync.start()
        states.yield(.catchingUp)
        try await waitUntil { api.listQueries.count == 1 }
        markers.yield(marker("it_1"))
        markers.yield(marker("it_2"))
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(api.itemCalls, 0, "a replayed marker is not fetched on its own")
        states.yield(.running)
        try await waitUntil { api.listQueries.count == 2 }
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(api.itemCalls, 0)
        XCTAssertEqual(api.listQueries.count, 2, "one list read when the catch-up ends covers them")
    }

    func testAReconnectRightAfterTheReturnReadDoesNotReadAgain() async throws {
        let api = FakeItems()
        let (sync, _, _, states) = try make(api: api, reconcileInterval: nil)
        await sync.start()
        await sync.refreshOnReturn()
        XCTAssertEqual(api.listQueries.count, 1)
        states.yield(.catchingUp)
        states.yield(.running)
        try? await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(api.listQueries.count, 1, "the catch-up does not repeat the read the return just made")
    }

    func testAnAlreadyCaughtUpSocketReadsTheListWhenNothingReadItRecently() async throws {
        let api = FakeItems()
        let (sync, _, _, states) = try make(api: api, reconcileInterval: nil)
        await sync.start()
        states.yield(.running)
        try await waitUntil { api.listQueries.count == 1 }
    }

    func testInTheBackgroundOnlyAChangedListIsRead() async throws {
        let api = FakeItems()
        api.detail["it_1"] = (item("it_1", num: 1, updated: 5), [])
        let activity = AppActivity(active: false)
        let (sync, _, markers, states) = try make(api: api, reconcileInterval: nil, listPacer: RefreshPacer(interval: .seconds(30), activity: activity))
        await sync.start()
        states.yield(.catchingUp)
        states.yield(.running)
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(api.listQueries.count, 0, "a wake with nothing new reads nothing")
        states.yield(.catchingUp)
        markers.yield(marker("it_1"))
        try? await Task.sleep(nanoseconds: 50_000_000)
        states.yield(.running)
        try await waitUntil { api.listQueries.count == 1 }
        XCTAssertEqual(api.itemCalls, 0)
    }

    func testItemsChangedInACatchUpArePublishedOnceTheListHasCoveredThem() async throws {
        let api = FakeItems()
        let (sync, _, markers, states) = try make(api: api, reconcileInterval: nil)
        await sync.start()
        let stream = await sync.deferredItemsRead()
        let deferred = Task { await firstValue(of: stream) }
        states.yield(.catchingUp)
        try await waitUntil { api.listQueries.count == 1 }
        markers.yield(marker("it_1"))
        markers.yield(marker("it_2"))
        try? await Task.sleep(nanoseconds: 50_000_000)
        try await waitUntilAsync { await sync.hasDeferredChangesForTesting }
        states.yield(.running)
        let ids = await deferred.value
        XCTAssertEqual(ids, ["it_1", "it_2"])
        XCTAssertEqual(api.listQueries.count, 2)
    }

    func testAListReadNamesTheItemsItBroughtANewerCopyOf() async throws {
        let api = FakeItems()
        let (sync, store, _, states) = try make(api: api, reconcileInterval: nil)
        try store.upsertItems([item("it_1", num: 1, updated: 5), item("it_2", num: 2, updated: 5)])
        // The journal's copy of it_1 is newer; it_2 is as stored; it_3 is new.
        api.listResponses = [ItemsPage(items: [item("it_1", num: 1, updated: 9), item("it_2", num: 2, updated: 5),
                                               item("it_3", num: 3, updated: 8)], nextCursor: nil)]
        await sync.start()
        let stream = await sync.deferredItemsRead()
        let named = Task { await firstValue(of: stream) }
        // The read at the start of a catch-up: an open page for it_1 hears
        // of it now, not when the replay reaches the item's marker.
        states.yield(.catchingUp)
        let ids = await named.value
        XCTAssertEqual(ids, ["it_1", "it_3"])
        XCTAssertEqual(api.listQueries.count, 1)
    }

    func testAnItemNamedAtTheStartOfACatchUpIsNotNamedAgainForItsMarker() async throws {
        let api = FakeItems()
        let (sync, store, markers, states) = try make(api: api, reconcileInterval: nil)
        try store.upsertItems([item("it_1", num: 1, updated: 5), item("it_2", num: 2, updated: 5)])
        // The read at the start brings a newer it_1.
        api.listResponses = [ItemsPage(items: [item("it_1", num: 1, updated: 9)], nextCursor: nil)]
        await sync.start()
        let stream = await sync.deferredItemsRead()
        let heard = Atomic<[Set<String>]>([])
        let listening = Task { for await ids in stream { heard.set(heard.get() + [ids]) } }
        defer { listening.cancel() }
        states.yield(.catchingUp)
        try await waitUntil { heard.get().count == 1 }
        // The replay then brings both items' markers; the read at the end
        // brings nothing newer.
        markers.yield(marker("it_1"))
        markers.yield(marker("it_2"))
        try await waitUntilAsync { await sync.hasDeferredChangesForTesting }
        states.yield(.running)
        try await waitUntil { heard.get().count == 2 }
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(heard.get(), [["it_1"], ["it_2"]], "it_1's page already has the copy its marker stands for")
    }

    func testAnItemNamedByTheListReadIsNotNamedAgainForItsMarker() async throws {
        let api = FakeItems()
        let (sync, store, markers, states) = try make(api: api, reconcileInterval: nil)
        try store.upsertItems([item("it_1", num: 1, updated: 5), item("it_2", num: 2, updated: 5)])
        await sync.start()
        let stream = await sync.deferredItemsRead()
        let heard = Atomic<[Set<String>]>([])
        let listening = Task { for await ids in stream { heard.set(heard.get() + [ids]) } }
        defer { listening.cancel() }
        states.yield(.catchingUp)
        try await waitUntil { api.listQueries.count == 1 }
        markers.yield(marker("it_1"))
        markers.yield(marker("it_2"))
        try await waitUntilAsync { await sync.hasDeferredChangesForTesting }
        // The read at the end brings a newer it_1 only.
        api.listResponses = [ItemsPage(items: [item("it_1", num: 1, updated: 9)], nextCursor: nil)]
        states.yield(.running)
        try await waitUntil { heard.get().count == 2 }
        XCTAssertEqual(heard.get(), [["it_1"], ["it_2"]])
    }

    func testACatchUpsChangesAreNotCoveredByAReadThatStartedBeforeThem() async throws {
        let api = FakeItems()
        let (sync, _, markers, states) = try make(api: api, reconcileInterval: nil)
        await sync.start()
        api.blockNextList = true
        let early = Task { await sync.refreshOnReturn() }
        try await waitUntil { api.listQueries.count == 1 }
        states.yield(.catchingUp)
        try await waitUntilAsync { await sync.isCatchingUpForTesting }
        markers.yield(marker("it_1"))
        try? await Task.sleep(nanoseconds: 50_000_000)
        states.yield(.running)
        try? await Task.sleep(nanoseconds: 50_000_000)
        api.releaseListGate()
        await early.value
        try await waitUntil({ api.listQueries.count == 2 }, timeout: 5)
    }

    func testALiveMarkerInFrontStillFetchesItsItem() async throws {
        let api = FakeItems()
        api.detail["it_1"] = (item("it_1", num: 1, updated: 5), [])
        let (sync, store, markers, states) = try make(api: api, reconcileInterval: nil)
        await sync.start()
        states.yield(.running)
        try await waitUntil { api.listQueries.count == 1 }
        markers.yield(marker("it_1"))
        try await waitUntil { try store.item(id: "it_1") != nil }
        XCTAssertEqual(api.itemCalls, 1)
    }
    private func item(_ id: String, num: Int, updated: TimeInterval) -> TrackerItem {
        TrackerItem(id: id, num: num, kind: .task, title: "T", originConvoID: "c1", updatedAt: Date(timeIntervalSince1970: updated))
    }

    /// Per-scope persisted watermark (fix round 1, CRITICAL #1/#2): each
    /// scope's `since` comes from its OWN persisted high-water mark, not a
    /// shared `MAX(updated_at)` over the whole local `item` table — a
    /// `.convo` refresh must not inherit `.all`'s watermark (or vice
    /// versa), since either could skip items the other scope never
    /// actually fetched.
    func testRefreshPagesAndUsesWatermark() async throws {
        let api = FakeItems()
        // Newest first, as the journal lists them.
        api.listResponses = [ItemsPage(items: [item("b", num: 2, updated: 20)], nextCursor: "n"), ItemsPage(items: [item("a", num: 1, updated: 10)], nextCursor: nil)]
        let (sync, store, _, _) = try make(api: api)
        await sync.refresh(scope: .convo("c1"))
        XCTAssertEqual(try store.items(scope: .all).count, 2)
        XCTAssertEqual(api.listQueries.count, 2); XCTAssertEqual(api.listQueries[1].cursor, "n"); XCTAssertEqual(api.listQueries[0].convoID, "c1")
        XCTAssertNil(api.listQueries[0].since, "no persisted watermark yet for this scope → full fetch")
        XCTAssertEqual(try store.itemsWatermark(scope: .convo("c1")), Date(timeIntervalSince1970: 20), "watermark = newest updated_at seen across every fetched page")
        XCTAssertNil(try store.itemsListCursor(scope: .convo("c1")), "nothing is left to read")

        // A second refresh of the SAME scope now uses that persisted watermark.
        api.listResponses = [ItemsPage(items: [], nextCursor: nil)]
        await sync.refresh(scope: .convo("c1"))
        XCTAssertEqual(api.listQueries[2].since, Date(timeIntervalSince1970: 19), "since = watermark − 1s")
        XCTAssertEqual(api.listQueries[2].convoID, "c1")

        // `.all` has never been fetched — its OWN watermark is still unset,
        // independent of convo("c1")'s, so it's still a full fetch.
        api.listResponses = [ItemsPage(items: [], nextCursor: nil)]
        await sync.refresh(scope: .all)
        XCTAssertNil(api.listQueries[3].since, "per-scope watermark: .all is independent of convo(\"c1\")'s")
        XCTAssertNil(api.listQueries[3].convoID)

        let supported = await sync.isSupported
        XCTAssertTrue(supported)
    }

    /// Rows cached before `last_user_input_at` existed never come back in
    /// a since-watermark refresh, so the first `.all` refresh that sees
    /// the field refetches recently closed items once. A journal that
    /// does not send the field costs no extra request.
    func testLastUserInputBackfillRunsOnceAfterTheJournalSendsTheField() async throws {
        let api = FakeItems()
        let (sync, store, _, _) = try make(api: api)
        try store.upsertItems([TrackerItem(id: "old", num: 1, kind: .question, state: .closed, title: "T", originConvoID: "c1",
                                           updatedAt: Date(timeIntervalSince1970: 5), closedAt: Date(timeIntervalSince1970: 5))])

        api.listResponses = [ItemsPage(items: [item("a", num: 2, updated: 10)], nextCursor: nil)]
        await sync.refresh(scope: .all)
        XCTAssertEqual(api.listQueries.count, 1, "no item carried the field: no backfill")
        XCTAssertNil(try store.itemsLastUserInputBackfilled())

        let input = Date(timeIntervalSince1970: 3)
        let touched = TrackerItem(id: "b", num: 3, kind: .question, title: "T", originConvoID: "c1",
                                  updatedAt: Date(timeIntervalSince1970: 20), lastUserInputAt: Date(timeIntervalSince1970: 20))
        let refetched = TrackerItem(id: "old", num: 1, kind: .question, state: .closed, title: "T", originConvoID: "c1",
                                    updatedAt: Date(timeIntervalSince1970: 5), closedAt: Date(timeIntervalSince1970: 5),
                                    lastUserInputAt: input)
        api.listResponses = [ItemsPage(items: [touched], nextCursor: nil), ItemsPage(items: [refetched], nextCursor: nil)]
        await sync.refresh(scope: .all)
        XCTAssertEqual(api.listQueries.count, 3)
        XCTAssertEqual(api.listQueries[2].state, .closed); XCTAssertNil(api.listQueries[2].since)
        XCTAssertEqual(try store.item(id: "old")?.lastUserInputAt, input, "the cached row now carries it")
        XCTAssertEqual(try store.itemsLastUserInputBackfilled(), true)

        api.listResponses = [ItemsPage(items: [touched], nextCursor: nil)]
        await sync.refresh(scope: .all)
        XCTAssertEqual(api.listQueries.count, 4, "once per device")
    }

    /// A backfill that fails stays owed: the next `.all` refresh retries
    /// it even when that refresh returns no row carrying the field.
    func testLastUserInputBackfillIsRetriedAfterAFailure() async throws {
        let api = FakeItems()
        let (sync, store, _, _) = try make(api: api)
        let touched = TrackerItem(id: "b", num: 3, kind: .question, title: "T", originConvoID: "c1",
                                  updatedAt: Date(timeIntervalSince1970: 20), lastUserInputAt: Date(timeIntervalSince1970: 20))
        api.listResponses = [ItemsPage(items: [touched], nextCursor: nil)]
        api.listErrorQueue = [nil, URLError(.timedOut)]
        await sync.refresh(scope: .all)
        XCTAssertEqual(try store.itemsLastUserInputBackfilled(), false, "seen, and still owed")

        api.listResponses = [ItemsPage(items: [], nextCursor: nil), ItemsPage(items: [], nextCursor: nil)]
        await sync.refresh(scope: .all)
        XCTAssertEqual(api.listQueries.last?.state, .closed, "retried with nothing new in the refresh itself")
        XCTAssertEqual(try store.itemsLastUserInputBackfilled(), true)
    }

    /// CRITICAL #1: a throw partway through pagination must NOT leave a
    /// watermark on its own for whatever pages happened to land first —
    /// that would permanently convince the next refresh it's already caught
    /// up past a gap it never actually fetched (the journal returns
    /// `sort=updated` DESC, so the pages that DID land are the newest ones;
    /// a naive "read MAX(updated_at) back from the table" watermark would
    /// look correct while silently missing everything after the failure).
    /// The cursor of the first page not read is kept with it, and the next
    /// refresh reads on from there.
    func testMidPaginationFailureKeepsThePlaceOfTheUnreadPages() async throws {
        struct BoomError: Error {}
        let api = FakeItems()
        api.listResponses = [ItemsPage(items: [item("a", num: 1, updated: 10)], nextCursor: "n")]
        api.listErrorQueue = [nil, BoomError()] // call 1 succeeds (page 1), call 2 throws
        let (sync, store, _, _) = try make(api: api)
        await sync.refresh(scope: .all)
        XCTAssertEqual(try store.itemsListCursor(scope: .all), "n", "the watermark never stands without the place of the gap")
        XCTAssertEqual(try store.items(scope: .all).count, 1, "page 1's item, upserted before the failure, is still cached")

        // The NEXT refresh fetches what changed, then the gap.
        api.listErrorQueue = []
        api.listResponses = [ItemsPage(items: [], nextCursor: nil), ItemsPage(items: [item("b", num: 2, updated: 5)], nextCursor: nil)]
        await sync.refresh(scope: .all)
        XCTAssertEqual(api.listQueries.count, 4)
        XCTAssertNotNil(api.listQueries[2].since); XCTAssertNil(api.listQueries[2].cursor)
        XCTAssertNil(api.listQueries[3].since); XCTAssertEqual(api.listQueries[3].cursor, "n")
        XCTAssertEqual(try store.items(scope: .all).count, 2)
        XCTAssertNil(try store.itemsListCursor(scope: .all))
    }

    /// Fix round 3: `refreshItem` has always coalesced per id; `refresh`
    /// did not, so a reconnect, a pull-to-refresh and a tracker-link miss
    /// retry arriving together each ran their own full paginated GET.
    func testConcurrentSameScopeRefreshesShareOneFetch() async throws {
        let api = FakeItems()
        api.blockNextList = true
        let (sync, _, _, _) = try make(api: api)

        let first = Task { await sync.refresh(scope: .all) }
        // The first call is now genuinely suspended INSIDE the network
        // call, so the actor is free for the second one to enter and join.
        while !api.isListGated { await Task.yield() }

        let secondStarted = Atomic(false)
        let secondFinished = Atomic(false)
        let second = Task {
            secondStarted.set(true)
            await sync.refresh(scope: .all)
            secondFinished.set(true)
        }
        while !secondStarted.get() { await Task.yield() }
        for _ in 0..<50 { await Task.yield() }

        // If it had NOT joined, it would have issued its own (ungated —
        // the gate is one-shot) fetch and already returned by now.
        XCTAssertFalse(secondFinished.get(), "the second caller must await the run already in flight")

        api.releaseListGate()
        _ = await first.value
        _ = await second.value
        XCTAssertEqual(api.listQueries.count, 1, "two concurrent .all refreshes hit the API once")

        // Coalescing is per-run, not a permanent latch: once the run is
        // done the next refresh fetches again.
        await sync.refresh(scope: .all)
        XCTAssertEqual(api.listQueries.count, 2)
    }

    /// The refresh REPORTS what it did. It still
    /// swallows the error as far as its own side effects go (banner,
    /// `isSupported`), but a caller that re-reads the store afterwards has
    /// to be able to tell "fetched, genuinely absent" from "never fetched".
    func testRefreshReportsWhatItDid() async throws {
        let api = FakeItems()
        api.listResponses = [ItemsPage(items: [item("a", num: 1, updated: 10)], nextCursor: nil)]
        let (sync, _, _, _) = try make(api: api)
        let ok = await sync.refresh(scope: .all)
        XCTAssertEqual(ok, .succeeded)

        // A journal with no tracker routes answered — that is not a fault.
        api.listError = JournalAPIError.notFound
        let unsupported = await sync.refresh(scope: .all)
        XCTAssertEqual(unsupported, .unsupported)

        api.listError = JournalAPIError.transport("offline")
        let failed = await sync.refresh(scope: .all)
        guard case .failed(let failure) = failed else { return XCTFail("expected .failed, got \(failed)") }
        XCTAssertEqual(failure.message, JournalAPIError.transport("offline").localizedDescription,
                       "the message the user is shown is the underlying error's")
    }

    /// Every joiner of a COALESCED run must observe the same outcome as the
    /// owner. A joiner that got a silent success
    /// out of a fetch that actually failed would go on to tell the user a
    /// tapped `#65` "isn't on this device yet" while offline — the exact
    /// bug the outcome exists to prevent, reintroduced through the round-3
    /// coalescing.
    func testCoalescedRefreshJoinersShareTheFailure() async throws {
        let api = FakeItems()
        api.listError = JournalAPIError.transport("offline")
        api.blockNextList = true
        let (sync, _, _, _) = try make(api: api)

        let first = Task { await sync.refresh(scope: .all) }
        while !api.isListGated { await Task.yield() }

        let secondStarted = Atomic(false)
        let second = Task { () -> ItemsRefreshOutcome in
            secondStarted.set(true)
            return await sync.refresh(scope: .all)
        }
        while !secondStarted.get() { await Task.yield() }
        for _ in 0..<50 { await Task.yield() }

        api.releaseListGate()
        let outcomes = [await first.value, await second.value]
        XCTAssertEqual(api.listQueries.count, 1, "still one fetch for the two callers")
        for (caller, outcome) in zip(["owner", "joiner"], outcomes) {
            guard case .failed(let failure) = outcome else {
                return XCTFail("\(caller) expected .failed, got \(outcome)")
            }
            XCTAssertEqual(failure.message, JournalAPIError.transport("offline").localizedDescription)
        }
    }

    func testConcurrentDifferentScopesStillFetchIndependently() async throws {
        let api = FakeItems()
        api.blockNextList = true
        let (sync, _, _, _) = try make(api: api)

        let first = Task { await sync.refresh(scope: .all) }
        while !api.isListGated { await Task.yield() }
        // A DIFFERENT scope is a different query — it must not be starved
        // by the in-flight `.all`.
        await sync.refresh(scope: .convo("c1"))
        XCTAssertEqual(api.listQueries.count, 2)
        api.releaseListGate()
        _ = await first.value
    }

    /// `stop()` used to cancel
    /// and await only the marker/state/retry tasks, leaving any
    /// `refresh(scope:)` suspended inside `listItems` running. The
    /// `stopped` flag alone didn't protect it: `refreshOnce`'s guard reads
    /// `stopped` only when the call RESUMES, and a `start()` racing ahead
    /// of `stop()`'s own completion (e.g. a caller that fires `start()`
    /// for a new session without first awaiting the previous `stop()`)
    /// could reset the flag back to `false` before that resume — so the
    /// pre-stop fetch's page landed in the store as if it belonged to the
    /// new session. `stop()` now cancels every in-flight refresh and
    /// AWAITS it before returning, and — the part that actually closes the
    /// race below, where `start()` runs WHILE `stop()` is still
    /// suspended waiting on the gated call — `refreshOnce` bails on that
    /// specific task's own `Task.isCancelled` (set synchronously inside
    /// `stop()`, before its first await, so it can never be undone by a
    /// later `start()` resetting the shared flag).
    func testStopCancelsInFlightRefreshSoAConcurrentStartCannotLetStaleDataLand() async throws {
        let api = FakeItems()
        api.blockNextList = true
        api.listResponses = [ItemsPage(items: [item("stale", num: 65, updated: 10)], nextCursor: nil)]
        let (sync, store, _, _) = try make(api: api)

        let owner = Task { await sync.refresh(scope: .all) }
        while !api.isListGated { await Task.yield() }

        // A joiner arriving while the fetch is gated must see the same
        // `.stopped` outcome as the owner once `stop()` cancels the run —
        // neither caller may believe the fetch "worked" or "genuinely
        // found nothing".
        let joinerStarted = Atomic(false)
        let joiner = Task { () -> ItemsRefreshOutcome in
            joinerStarted.set(true)
            return await sync.refresh(scope: .all)
        }
        while !joinerStarted.get() { await Task.yield() }
        for _ in 0..<50 { await Task.yield() }

        // `stop()` begins cancelling the in-flight run and then suspends
        // waiting for it to retire — it cannot complete until the gate
        // below is released. Fire `start()` for a "new session" right
        // behind it, WITHOUT first awaiting `stop()` to return, so the
        // shared `stopped` flag is reset to `false` while the old run is
        // still suspended. This is the exact window the fix has to close.
        let stopTask = Task { await sync.stop() }
        for _ in 0..<50 { await Task.yield() }
        await sync.start()

        api.releaseListGate()
        let ownerOutcome = await owner.value
        let joinerOutcome = await joiner.value
        await stopTask.value

        XCTAssertEqual(ownerOutcome, .stopped, "start() resetting `stopped` must not make the pre-stop fetch look like it succeeded")
        XCTAssertEqual(joinerOutcome, .stopped)
        XCTAssertNil(try store.item(num: 65), "the pre-stop fetch's page must never reach the store, even though start() ran before it resumed")

        // The new session's own refresh behaves normally afterwards.
        api.listResponses = [ItemsPage(items: [item("fresh", num: 66, updated: 20)], nextCursor: nil)]
        let fresh = await sync.refresh(scope: .all)
        XCTAssertEqual(fresh, .succeeded)
        XCTAssertNil(try store.item(num: 65), "still nothing from the pre-stop task after the new session's own fetch")
        XCTAssertEqual(try store.item(num: 66)?.id, "fresh")
    }

    /// `stop()` used to end
    /// with an unconditional `inFlightRefreshes = [:]`, run AFTER
    /// awaiting every task it had captured and cancelled. That is
    /// harmless for the tasks it actually captured — each deregisters
    /// itself with no suspension before returning, so by the time
    /// `stop()`'s own `await task.value` resumed, that entry was already
    /// gone. It is NOT harmless for a task `stop()` never captured at
    /// all: a `start()` + `refresh(scope:.all)` that registers a FRESH
    /// task while `stop()` is still suspended awaiting something else
    /// entirely (a different scope, here) sails past the same blanket
    /// wipe, deleting that live, still-in-flight registration — and a
    /// third caller arriving afterward sees an empty map and issues a
    /// DUPLICATE fetch instead of joining the one already running. The
    /// fix deletes the wipe outright and makes every task's
    /// self-deregistration check its own identity first
    /// (`inFlightRefreshes[scope] == run`), so nothing can ever clear a
    /// DIFFERENT task's registration.
    ///
    /// Two gates are held at once here — an unrelated scope `stop()`
    /// genuinely blocks on, and `.all`'s own fresh registration — which
    /// is exactly why `FakeItems`' list gate became a queue for this
    /// round rather than a single slot.
    func testStopDoesNotWipeATaskRegisteredAfterTheOldOneRetired() async throws {
        let api = FakeItems()
        api.blockNextList = true
        let (sync, _, _, _) = try make(api: api)

        // An UNRELATED scope's refresh, gated inside its own network call
        // — this is what keeps `stop()` genuinely suspended below,
        // independent of anything to do with `.all`.
        let stalling = Task { await sync.refresh(scope: .convo("stalling")) }
        try await waitUntil { api.isListGated }

        let stopTask = Task { await sync.stop() }
        for _ in 0..<50 { await Task.yield() }

        // A fresh `.all` refresh, registered and gated WHILE `stop()` is
        // still suspended awaiting the stalling task above — exactly what
        // a caller doing `start()` then `refresh(scope:.all)` while
        // `stop()` is still finishing up looks like. `.all` was never in
        // flight before this, so this is unambiguously a NEW
        // registration, not a joiner of anything.
        api.listResponses = [ItemsPage(items: [item("fresh", num: 66, updated: 20)], nextCursor: nil)]
        api.blockNextList = true
        let fresh = Task { () -> ItemsRefreshOutcome in
            await sync.start()
            return await sync.refresh(scope: .all)
        }
        try await waitUntil { api.listGateCount == 2 }

        // Release ONLY the stalling task's gate — `fresh`'s stays held.
        // The stalling task resumes, sees its own cancellation and
        // retires; `stop()`'s `for task in refreshes { await task.value }`
        // can now complete.
        api.releaseListGate()

        // Force `stop()` to run to completion NOW, while `fresh` is still
        // gated (still holding its slot in `inFlightRefreshes`) — exactly
        // where the old blanket wipe deleted it out from under it.
        await stopTask.value

        // A third, concurrent caller arriving while `fresh` is STILL
        // gated must join IT rather than see an empty (wiped) map and
        // spawn a duplicate fetch.
        let joinerStarted = Atomic(false)
        let joiner = Task { () -> ItemsRefreshOutcome in
            joinerStarted.set(true)
            return await sync.refresh(scope: .all)
        }
        while !joinerStarted.get() { await Task.yield() }
        for _ in 0..<50 { await Task.yield() }

        api.releaseListGate()
        let freshOutcome = await fresh.value
        let joinerOutcome = await joiner.value

        XCTAssertEqual(freshOutcome, .succeeded)
        XCTAssertEqual(joinerOutcome, .succeeded)
        XCTAssertEqual(api.listQueries.count, 2,
                       "one fetch for the stalling (unrelated-scope) task, one for the fresh `.all` task — the joiner shares the fresh task's fetch rather than issuing a third")
    }

    func testNotFoundMarksUnsupported() async throws {
        let api = FakeItems(); api.listError = JournalAPIError.notFound
        let (sync, _, _, _) = try make(api: api)
        let outcome = await sync.refresh(scope: .all)
        XCTAssertEqual(outcome, .unsupported)
        let supported = await sync.isSupported
        XCTAssertFalse(supported)
    }

    func testMarkerRefetchesThatItem() async throws {
        let api = FakeItems()
        api.detail["it_1"] = (item("it_1", num: 1, updated: 5), [TrackerComment(id: "ic_1", itemID: "it_1", author: .user, body: "x")])
        let (sync, store, markers, _) = try make(api: api)
        await sync.start()
        markers.yield((convoID: "c1", marker: ItemMarkerEvent(itemID: "it_1", num: 1, kind: .task, title: "T", action: .commented, by: .user)))
        try await waitUntil { try store.item(id: "it_1") != nil }
        let comments = try await store.db.read { db in try ItemCommentRecord.fetchCount(db) }
        XCTAssertEqual(comments, 1)
    }

    /// Bugbot (PR #198): a `refreshItem` that lands while another refetch
    /// of the same id is in flight must not return until the store holds
    /// the server's thread — the detail view model reads "returned" as
    /// "loaded". It waits for the in-flight run, which then runs once more.
    func testCoalescedRefreshItemAwaitsTheInFlightRun() async throws {
        let api = FakeItems()
        api.detail["it_1"] = (item("it_1", num: 1, updated: 5), [TrackerComment(id: "ic_1", itemID: "it_1", author: .user, body: "x")])
        let (sync, store, _, _) = try make(api: api)
        await sync.start()
        api.blockNextItem = true
        let first = Task { await sync.refreshItem(id: "it_1") }
        try await waitUntil { api.isItemGated }
        let secondReturned = Atomic(false)
        let second = Task { await sync.refreshItem(id: "it_1"); secondReturned.set(true) }
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertFalse(secondReturned.get(), "the coalesced caller must wait for the in-flight refetch")
        api.releaseItemGate()
        await first.value
        await second.value
        XCTAssertEqual(api.itemCalls, 2, "the in-flight run repeats once for the coalesced request")
        XCTAssertEqual(try store.comments(itemID: "it_1").map(\.id), ["ic_1"])
    }

    /// Loading a thread ahead of time joins a read of it that is already
    /// running, and does not ask for it twice.
    func testLoadThreadJoinsARunningReadAndSaysWhetherItArrived() async throws {
        let api = FakeItems()
        api.detail["it_1"] = (item("it_1", num: 1, updated: 5), [TrackerComment(id: "ic_1", itemID: "it_1", author: .user, body: "x")])
        let (sync, store, _, _) = try make(api: api)
        await sync.start()
        api.blockNextItem = true
        let first = Task { await sync.refreshItem(id: "it_1") }
        try await waitUntil { api.isItemGated }
        let returned = Atomic(false)
        let ahead = Task { let arrived = await sync.loadThread(id: "it_1"); returned.set(true); return arrived }
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertFalse(returned.get(), "it waits for the read that is running")
        api.releaseItemGate()
        await first.value
        let arrived = await ahead.value
        XCTAssertTrue(arrived)
        XCTAssertEqual(api.itemCalls, 1)
        XCTAssertEqual(try store.comments(itemID: "it_1").map(\.id), ["ic_1"])

        let missing = await sync.loadThread(id: "it_gone")
        XCTAssertFalse(missing)
        XCTAssertEqual(api.itemCalls, 2, "with none running it sends its own")
    }

    /// The running read can have left before the reply that made the thread
    /// worth fetching was written: joining it alone would keep the old
    /// thread and call it current.
    func testLoadThreadAsksAgainWhenTheReadItJoinedCameTooEarly() async throws {
        let api = FakeItems()
        func counted(_ comments: Int, updated: TimeInterval) -> TrackerItem {
            TrackerItem(id: "it_1", num: 1, kind: .task, title: "T", originConvoID: "c1", updatedAt: Date(timeIntervalSince1970: updated),
                        commentCount: comments, lastCommentAt: Date(timeIntervalSince1970: updated))
        }
        func reply(_ id: String, at: TimeInterval) -> TrackerComment {
            TrackerComment(id: id, itemID: "it_1", author: .agent, body: "x", createdAt: Date(timeIntervalSince1970: at))
        }
        api.detailOnce["it_1"] = (counted(1, updated: 5), [reply("ic_1", at: 5)])
        api.detail["it_1"] = (counted(2, updated: 9), [reply("ic_1", at: 5), reply("ic_2", at: 9)])
        let (sync, store, _, _) = try make(api: api)
        await sync.start()
        api.blockNextItem = true
        let opened = Task { await sync.refreshItem(id: "it_1") }
        try await waitUntil { api.isItemGated }
        // The list brings the newer row while that read is out.
        try store.upsertItems([counted(2, updated: 9)])
        let ahead = Task { await sync.loadThread(id: "it_1") }
        try? await Task.sleep(nanoseconds: 50_000_000)
        api.releaseItemGate()
        await opened.value
        let arrived = await ahead.value
        XCTAssertTrue(arrived)
        XCTAssertEqual(try store.comments(itemID: "it_1").map(\.id), ["ic_1", "ic_2"])
        XCTAssertEqual(api.itemCalls, 2)
    }

    // MARK: A background wake reads what it has heard of

    func testReadChangesHeardWaitsForTheReadThatIsRunning() async throws {
        let api = FakeItems()
        api.listResponses = [ItemsPage(items: [item("it_1", num: 1, updated: 5)], nextCursor: nil)]
        let (sync, store, _, _) = try make(api: api)
        await sync.readChangesHeard()
        XCTAssertEqual(api.listQueries.count, 0, "nothing heard of, nothing asked")
        api.blockNextList = true
        let read = Task { await sync.refreshOnReturn() }
        try await waitUntil { api.isListGated }
        let returned = Atomic(false)
        let wait = Task { await sync.readChangesHeard(); returned.set(true) }
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertFalse(returned.get())
        api.releaseListGate()
        await wait.value
        XCTAssertNotNil(try store.item(id: "it_1"))
        await read.value
        XCTAssertEqual(api.listQueries.count, 1)
    }

    /// The socket stayed up, so no catch-up ends and nothing else reads the
    /// list for an item that changed while the app was in the background.
    func testReadChangesHeardReadsTheListForAChangeOnALiveSocket() async throws {
        let api = FakeItems()
        let (sync, _, markers, _) = try make(api: api, reconcileInterval: nil,
                                             listPacer: RefreshPacer(interval: .seconds(30), activity: AppActivity(active: false)))
        await sync.start()
        markers.yield(marker("it_1"))
        try await waitUntilAsync { await sync.hasDeferredChangesForTesting }
        XCTAssertEqual(api.listQueries.count, 0)
        await sync.readChangesHeard()
        XCTAssertEqual(api.listQueries.count, 1)
        await sync.readChangesHeard()
        XCTAssertEqual(api.listQueries.count, 1, "nothing has changed since")
    }

    /// The change a push was about may not have reached this device yet when
    /// the wake asks: the list is read whatever was heard.
    func testReadChangesHeardAsksAnywayForAChangeNotHeardOfYet() async throws {
        let api = FakeItems()
        api.listResponses = [ItemsPage(items: [item("it_1", num: 1, updated: 5)], nextCursor: nil)]
        let (sync, store, _, states) = try make(api: api, reconcileInterval: nil,
                                                listPacer: RefreshPacer(interval: .seconds(30), activity: AppActivity(active: false)))
        await sync.start()
        states.yield(.running)
        await sync.readChangesHeard(askAnyway: true)
        XCTAssertEqual(api.listQueries.count, 1)
        XCTAssertNotNil(try store.item(id: "it_1"), "stored by the time it returns")
    }

    /// A read that was already out may have left before the change: it is
    /// waited for, then one more follows.
    func testReadChangesHeardAsksAnywayAfterAReadThatIsRunning() async throws {
        let api = FakeItems()
        let (sync, _, _, _) = try make(api: api, reconcileInterval: nil)
        api.blockNextList = true
        let read = Task { await sync.refreshOnReturn() }
        try await waitUntil { api.isListGated }
        let heard = Task { await sync.readChangesHeard(askAnyway: true) }
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(api.listQueries.count, 1)
        api.releaseListGate()
        await read.value
        await heard.value
        XCTAssertEqual(api.listQueries.count, 2)
    }

    /// A change heard of while a list read is out is not in its answer for
    /// certain: another read follows.
    func testReadChangesHeardReadsAgainForAChangeDuringARead() async throws {
        let api = FakeItems()
        let (sync, _, markers, _) = try make(api: api, reconcileInterval: nil,
                                             listPacer: RefreshPacer(interval: .seconds(30), activity: AppActivity(active: false)))
        await sync.start()
        api.blockNextList = true
        let read = Task { await sync.refreshOnReturn() }
        try await waitUntil { api.isListGated }
        markers.yield(marker("it_1"))
        try await waitUntilAsync { await sync.hasDeferredChangesForTesting }
        let heard = Task { await sync.readChangesHeard() }
        try? await Task.sleep(nanoseconds: 50_000_000)
        api.releaseListGate()
        await read.value
        await heard.value
        XCTAssertEqual(api.listQueries.count, 2)
    }

    func testOutboxDrainsOnRunningAndDeletesOnSuccess() async throws {
        let api = FakeItems(); api.failComments = true
        let (sync, store, _, states) = try make(api: api)
        await sync.start()
        await sync.enqueueComment(itemID: "it_1", localID: "L1", body: "hello", attachments: [])
        try await waitUntil { try store.itemOutboxRows(itemID: "it_1").first?.attempts == 1 }
        api.failComments = false
        states.yield(.running)
        try await waitUntil { try store.itemOutboxPending().isEmpty }
        XCTAssertEqual(api.commentCalls.map(\.1), ["L1", "L1"], "idempotency key = local id on every attempt")
        XCTAssertEqual(try store.item(id: "it_1")?.awaiting, .agent)
    }

    /// IMPORTANT #3 (fix round 1) / CRITICAL #1 (fix round 2): a failed
    /// drain schedules exactly one delayed retry (`min(60s, retryBase ×
    /// 2^attempts)`) instead of waiting solely for an external trigger.
    /// `retryBase` is injected as 0.05s so the test doesn't wait out a real
    /// backoff, and — critically — `.running` is NEVER yielded here, so
    /// the outbox draining is proof the retry timer (not the reconnect
    /// path exercised by the test above) did the work.
    ///
    /// The exact-count assertion (not `>=`) is the regression test for fix
    /// round 2, CRITICAL #1: the retry Task used to call `drainOutbox()`
    /// directly on itself, which cancelled its own currently-running
    /// `Task` (`drainOutbox()` unconditionally cancels whatever
    /// `retryTask` holds), so — now that `FakeItems`'s methods `try
    /// Task.checkCancellation()` first, the way a real cancelled
    /// `URLSession` call would throw — every retry attempt threw
    /// `CancellationError` immediately, was classified retryable, bumped
    /// `attempts`, and scheduled ANOTHER self-cancelling retry, forever.
    /// With that bug, `failComments = false` becoming true again would
    /// never actually get observed, and this test would time out.
    func testFailedDrainSchedulesBackoffRetry() async throws {
        let api = FakeItems(); api.failComments = true
        let (sync, store, _, _) = try make(api: api, retryBase: 0.05)
        await sync.start()
        await sync.enqueueComment(itemID: "it_1", localID: "L1", body: "hello", attachments: [])
        try await waitUntil { try store.itemOutboxRows(itemID: "it_1").first?.attempts == 1 }
        api.failComments = false
        try await waitUntil { try store.itemOutboxPending().isEmpty }
        XCTAssertEqual(api.commentCalls.count, 2, "exactly one original attempt + one retry-delivered attempt — no self-cancel retry storm")
        XCTAssertEqual(try store.item(id: "it_1")?.awaiting, .agent)
    }

    /// Fix round 2, IMPORTANT #2: a pagination run cut short by a repeated
    /// `nextCursor` must not persist a watermark for the pages that DID
    /// land. The journal returns
    /// `sort=updated` DESC, so bailing out early always leaves an older,
    /// unfetched tail — persisting a watermark here would make the NEXT
    /// refresh believe that tail was already covered and skip it forever.
    func testRepeatedCursorTruncatesPaginationAndLeavesWatermarkUnset() async throws {
        let api = FakeItems()
        let loopingPage = ItemsPage(items: [item("a", num: 1, updated: 10)], nextCursor: "loop")
        api.listResponses = [loopingPage, loopingPage, loopingPage]
        let (sync, store, _, _) = try make(api: api)
        await sync.refresh(scope: .all)
        XCTAssertNil(try store.itemsWatermark(scope: .all), "a truncated pagination run must not persist a watermark")
        XCTAssertEqual(api.listQueries.count, 2, "stops as soon as the SAME cursor repeats a second time")
    }

    /// Fix round 2, IMPORTANT #3a: the drain must not attempt outbox rows
    /// before a `refresh` has proven the tracker routes exist on this
    /// journal — attempting (and thus mark-attempting or poisoning) rows
    /// against an unproven journal is exactly the kind of misclassification
    /// #3b guards against for `.notFound` specifically.
    func testDrainWaitsForSupportBeforeAttemptingRows() async throws {
        let api = FakeItems(); api.listError = JournalAPIError.notFound
        let (sync, store, _, _) = try make(api: api)
        await sync.refresh(scope: .all) // proves unsupported
        let supported = await sync.isSupported
        XCTAssertFalse(supported)

        try store.itemOutboxInsert(ItemOutboxRecord(localID: "L1", itemID: "it_1", op: "comment", payloadJSON: #"{"body":"x","attachments":[]}"#, createdAt: 0, attempts: 0, lastError: nil))
        await sync.drainOutbox()
        XCTAssertEqual(try store.itemOutboxRows(itemID: "it_1").first?.attempts, 0, "no attempt is made while unsupported")
        XCTAssertEqual(api.commentCalls.count, 0, "commentItem is never called while isSupported is false")
        XCTAssertEqual(try store.itemOutboxPending().count, 1)
    }

    /// Fix round 3 (Bugbot finding on PR #185, ~ItemsSync.swift:156): a
    /// successful `refresh` — the thing that flips `isSupported` true — must
    /// itself resume a paused drain, not just publish the flag. Before this
    /// fix, `drainOnce`'s support gate (added in fix round 2) meant a
    /// 404-probe-then-recovery (or an auth pause that later clears) left
    /// rows queued forever unless SOMETHING ELSE happened to also trigger a
    /// drain — a reconnect (`.running`) or a fresh enqueue. A refresh that
    /// proves support with no reconnect and no further enqueue must not
    /// strand rows that were already sitting in the outbox.
    func testRefreshDrainsOutboxOnceSupportIsProven() async throws {
        let api = FakeItems(); api.listError = JournalAPIError.notFound
        let (sync, store, _, _) = try make(api: api)
        await sync.refresh(scope: .all)
        let supportedBefore = await sync.isSupported
        XCTAssertFalse(supportedBefore)

        // Enqueueing while unsupported inserts the row, but `drainOnce`'s
        // support gate skips actually attempting it.
        await sync.enqueueComment(itemID: "it_1", localID: "L1", body: "hello", attachments: [])
        XCTAssertEqual(try store.itemOutboxPending().map(\.localID), ["L1"])
        XCTAssertEqual(api.commentCalls.count, 0, "the drain never attempted the row while unsupported")

        // The routes now exist. `refresh` succeeding must itself drain the
        // outbox — no `.running` state is ever yielded in this test, so
        // `.running`'s own `drainOutbox()` call cannot be what did this.
        api.listError = nil
        await sync.refresh(scope: .all)
        try await waitUntil { try store.itemOutboxPending().isEmpty }
        XCTAssertEqual(api.commentCalls.count, 1)
        XCTAssertEqual(try store.item(id: "it_1")?.awaiting, .agent)
    }

    /// Fix round 2, IMPORTANT #3b: a 404 on a WRITE (comment/create) is
    /// retryable, not poison — the journal never deletes items
    /// server-side, so a 404 here is far likelier "this journal doesn't
    /// have the tracker routes yet" than "the item is really gone". The
    /// row must survive with its attempt count bumped, not get silently
    /// dropped the way a genuinely-poisoned 400/409 does.
    func testNotFoundOnOutboxWriteIsRetryableNotPoison() async throws {
        let api = FakeItems()
        api.commentErrorForItemID = ["it_1": JournalAPIError.notFound]
        let (sync, store, _, _) = try make(api: api)
        try store.itemOutboxInsert(ItemOutboxRecord(localID: "L1", itemID: "it_1", op: "comment", payloadJSON: #"{"body":"x","attachments":[]}"#, createdAt: 0, attempts: 0, lastError: nil))
        await sync.drainOutbox()
        XCTAssertEqual(try store.itemOutboxRows(itemID: "it_1").first?.attempts, 1, "404 is retryable: the row survives with a bumped attempt count, not poisoned")
        XCTAssertEqual(api.commentCalls.count, 1)
    }

    /// Fix round 2, IMPORTANT #3c: a rejected session/credentials pauses
    /// the queue rather than poisoning the row (deleting it) or treating
    /// it as an ordinary retryable failure (counting an attempt and
    /// scheduling a timed backoff retry) — sign-out's `wipeOutbox()`
    /// clears these rows, and a fresh sign-in's `.running` drains them if
    /// they're still queued.
    func testAuthRejectionPausesWithoutDeletingCountingOrRetrying() async throws {
        let api = FakeItems()
        api.commentErrorForItemID = ["it_1": JournalAPIError.unauthenticated]
        let (sync, store, _, _) = try make(api: api, retryBase: 0.05)
        try store.itemOutboxInsert(ItemOutboxRecord(localID: "L1", itemID: "it_1", op: "comment", payloadJSON: #"{"body":"x","attachments":[]}"#, createdAt: 0, attempts: 0, lastError: nil))
        await sync.drainOutbox()
        XCTAssertEqual(try store.itemOutboxRows(itemID: "it_1").first?.attempts, 0, "an auth rejection must not count as an attempt")
        XCTAssertEqual(api.commentCalls.count, 1)

        // No backoff retry gets scheduled — wait well past what the retry
        // delay would have been and confirm nothing more happened.
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(api.commentCalls.count, 1, "no backoff retry is scheduled on a pause")
        XCTAssertEqual(try store.itemOutboxPending().count, 1, "the row is left queued, not deleted")
    }

    /// IMPORTANT #4: a non-retryable rejection (400) must not block rows
    /// behind it in the same outbox — it leaves the drain and the pass
    /// continues. The refused reply is KEPT, with its reason, not deleted:
    /// it is the user's, and deleting it made it vanish without a word.
    func testPoisonRowIsSkippedNotBlockingQueue() async throws {
        let api = FakeItems()
        api.commentErrorForItemID = ["it_bad": JournalAPIError.http(status: 400, message: "bad request")]
        let (sync, store, _, _) = try make(api: api)
        try store.itemOutboxInsert(ItemOutboxRecord(localID: "L1", itemID: "it_bad", op: "comment", payloadJSON: #"{"body":"bad","attachments":[]}"#, createdAt: 0, attempts: 0, lastError: nil))
        try store.itemOutboxInsert(ItemOutboxRecord(localID: "L2", itemID: "it_good", op: "comment", payloadJSON: #"{"body":"ok","attachments":[]}"#, createdAt: 1, attempts: 0, lastError: nil))
        await sync.drainOutbox()
        try await waitUntil { try store.itemOutboxPending().isEmpty }
        XCTAssertEqual(api.commentCalls.map(\.0), ["it_bad", "it_good"], "the refused row is not retried and does not block the row behind it")
        XCTAssertEqual(try store.item(id: "it_good")?.awaiting, .agent)
        let kept = try store.itemOutboxRows(itemID: "it_bad")
        XCTAssertEqual(kept.map(\.localID), ["L1"], "the refused reply stays in the outbox for the thread to show")
        XCTAssertTrue(kept.first?.isRejected == true)
        XCTAssertEqual(kept.first?.lastError, "The journal refused this reply (error 400: bad request).")
    }

    /// A reply with more attachments than the journal takes on one comment
    /// is posted as several comments of at most that many, in order, the
    /// text on the first — not refused whole.
    func testReplyOverTheAttachmentLimitIsPostedInBatches() async throws {
        let api = FakeItems()
        let (sync, store, _, _) = try make(api: api)
        await sync.start()
        let files = (1...42).map { TrackerAttachment(blobRef: "b\($0)", mime: "text/csv", name: "f\($0).csv", size: 10) }
        await sync.enqueueComment(itemID: "it_1", localID: "L1", body: "the exports", attachments: files)
        try await waitUntil { try store.itemOutboxRows(itemID: "it_1").isEmpty && api.commentCalls.count == 3 }
        XCTAssertEqual(api.commentAttachments.map(\.count), [20, 20, 2])
        XCTAssertEqual(api.commentAttachments.flatMap { $0 }.map(\.name), files.map(\.name), "every file, once, in the order attached")
        XCTAssertEqual(api.commentCalls.map(\.1), ["L1", "L1-002", "L1-003"], "each batch is its own idempotent request")
    }

    /// Another reply queued in the same instant never lands between the
    /// parts of a split one, and parts past the ninth keep their order.
    func testSplitReplyPartsStayTogetherAndInOrder() async throws {
        let api = FakeItems(); api.failComments = true
        let (sync, store, _, _) = try make(api: api)
        await sync.start()
        let files = (1...205).map { TrackerAttachment(blobRef: "b\($0)", mime: "text/csv", name: "f\($0).csv", size: 1) }
        await sync.queueComment(itemID: "it_1", localID: "B", body: "big", attachments: files)
        // Same timestamp as the split reply's parts, another reply's id.
        let parts = try store.itemOutboxRows(itemID: "it_1")
        try store.itemOutboxInsert(ItemOutboxRecord(localID: "C", itemID: "it_1", op: "comment", payloadJSON: #"{"body":"other","attachments":[]}"#,
                                                    createdAt: parts[0].createdAt, attempts: 0, lastError: nil))
        let ids = try store.itemOutboxPending().map(\.localID)
        XCTAssertEqual(Array(ids.prefix(11)), ["B"] + (2...11).map { String(format: "B-%03d", $0) })
        XCTAssertEqual(ids.last, "C", "the other reply sorts after every part, not between them")
    }

    /// Cancel on part of a split reply withdraws it and the parts after it,
    /// never an earlier part.
    func testCancelOnASplitReplyWithdrawsThePartsAfterIt() async throws {
        let api = FakeItems(); api.failComments = true
        // A long backoff, and wait out the first failed attempt: a cancel
        // while a part is being posted is `.alreadySent` by design, so the
        // drain must be idle when the test cancels.
        let (sync, store, _, _) = try make(api: api, retryBase: 60)
        await sync.start()
        let files = (1...45).map { TrackerAttachment(blobRef: "b\($0)", mime: "text/csv", name: "f\($0).csv", size: 1) }
        await sync.queueComment(itemID: "it_1", localID: "R", body: "hi", attachments: files)
        let deadline = Date().addingTimeInterval(5)
        while api.commentCalls.isEmpty, Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertFalse(api.commentCalls.isEmpty, "the drain tried the first part")
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(try store.itemOutboxRows(itemID: "it_1").map(\.localID), ["R", "R-002", "R-003"])
        let first = await sync.cancelQueuedComment(localID: "R-002"); XCTAssertEqual(first, .cancelled)
        XCTAssertEqual(try store.itemOutboxRows(itemID: "it_1").map(\.localID), ["R"])
        let second = await sync.cancelQueuedComment(localID: "R"); XCTAssertEqual(second, .cancelled)
        XCTAssertTrue(try store.itemOutboxRows(itemID: "it_1").isEmpty)
    }

    /// A refused part holds back the rest of its reply, and Send now sends
    /// them all again, in order.
    func testARefusedPartHoldsBackTheRestOfItsReply() async throws {
        let api = FakeItems()
        api.commentErrorForItemID = ["it_1": JournalAPIError.http(status: 400, message: "bad_request")]
        let (sync, store, _, _) = try make(api: api)
        await sync.start()
        let files = (1...45).map { TrackerAttachment(blobRef: "b\($0)", mime: "text/csv", name: "f\($0).csv", size: 1) }
        await sync.enqueueComment(itemID: "it_1", localID: "R", body: "hi", attachments: files)
        let rows = try store.itemOutboxRows(itemID: "it_1")
        XCTAssertEqual(rows.map(\.localID), ["R", "R-002", "R-003"])
        XCTAssertTrue(rows.allSatisfy(\.isRejected), "every part waits")
        XCTAssertEqual(api.commentCalls.map(\.1), ["R"], "nothing after the refused part was posted")
        XCTAssertEqual(rows.last?.lastError, "Not sent: an earlier part of this reply was refused.")
        api.commentErrorForItemID = [:]
        await sync.retryComments(itemID: "it_1")
        try await waitUntil { try store.itemOutboxRows(itemID: "it_1").isEmpty }
        XCTAssertEqual(api.commentCalls.map(\.1), ["R", "R", "R-002", "R-003"])
    }

    /// Cancel on a part being posted right now can't stop that part, but
    /// the parts after it are still withdrawn.
    func testCancelOnAPartBeingPostedStillWithdrawsTheRest() async throws {
        let api = FakeItems(); api.blockNextComment = true
        let (sync, store, _, _) = try make(api: api)
        await sync.start()
        let files = (1...45).map { TrackerAttachment(blobRef: "b\($0)", mime: "text/csv", name: "f\($0).csv", size: 1) }
        await sync.queueComment(itemID: "it_1", localID: "R", body: "hi", attachments: files)
        try await waitUntil { api.isGated }
        let result = await sync.cancelQueuedComment(localID: "R")
        XCTAssertEqual(result, .alreadySent)
        XCTAssertEqual(try store.itemOutboxRows(itemID: "it_1").map(\.localID), ["R"], "only the part on its way is left")
        api.releaseGate()
        try await waitUntil { try store.itemOutboxRows(itemID: "it_1").isEmpty }
        XCTAssertEqual(api.commentCalls.map(\.1), ["R"], "nothing after it was posted")
    }

    func testReplyPartParsing() {
        XCTAssertEqual(ItemOutboxRecord.replyPart(of: "R-002").replyID, "R")
        XCTAssertEqual(ItemOutboxRecord.replyPart(of: "R-002").index, 2)
        XCTAssertEqual(ItemOutboxRecord.replyPart(of: "R").index, 1)
        let uuid = "6C638B24-545F-46D8-8AA1-F268682126EB"
        XCTAssertEqual(ItemOutboxRecord.replyPart(of: uuid).replyID, uuid, "a plain UUID is a whole reply")
        XCTAssertEqual(ItemOutboxRecord.replyPart(of: uuid + "-012").index, 12)
        XCTAssertEqual(ItemOutboxRecord.replyPart(of: "R-001").index, 1, "there is no part 001; the first part has no suffix")
        XCTAssertEqual(ItemOutboxRecord.replyPart(of: "R-001").replyID, "R-001")
    }

    func testRejectionReasonsReadAsSentences() {
        XCTAssertEqual(ItemsSync.rejectionReason(for: JournalAPIError.http(status: 400, message: "bad_request")), "The journal refused this reply (error 400).")
        XCTAssertEqual(ItemsSync.rejectionReason(for: JournalAPIError.http(status: 400, message: "too_many_attachments")),
                       "The journal refused this reply: it has more attachments than the journal accepts on one reply.")
        XCTAssertEqual(ItemsSync.rejectionReason(for: JournalAPIError.http(status: 422, message: "Body too long")),
                       "The journal refused this reply (error 422: Body too long).")
        XCTAssertEqual(ItemsSync.rejectionReason(for: JournalAPIError.conflict(message: "Already answered: this request was approved.")),
                       "Already answered: this request was approved.")
        XCTAssertEqual(ItemsSync.rejectionReason(for: JournalAPIError.conflict()),
                       "The journal refused this reply: it conflicts with the item's current state.")
    }

    func testCommentBatchesKeepTheTextAndActionOnTheFirstOnly() {
        let files = (1...21).map { TrackerAttachment(blobRef: "b\($0)", mime: "text/csv", name: "f\($0).csv", size: 1) }
        let batches = ItemsSync.commentBatches(localID: "L", body: "hi", attachments: files, action: "Go", replyTo: "ic_1")
        XCTAssertEqual(batches.map(\.localID), ["L", "L-002"])
        XCTAssertEqual(batches.map(\.body), ["hi", ""])
        XCTAssertEqual(batches.map(\.action), ["Go", nil])
        XCTAssertEqual(batches.map(\.replyTo), ["ic_1", nil])
        XCTAssertEqual(ItemsSync.commentBatches(localID: "L", body: "hi", attachments: Array(files.prefix(20)), action: nil, replyTo: nil).count, 1,
                       "exactly the limit is still one comment")
    }

    /// A refused reply is not re-posted by later drains — only Send now
    /// (`retryComments`) puts it back, and it posts then.
    func testRefusedReplyWaitsForSendNow() async throws {
        let api = FakeItems()
        api.commentErrorForItemID = ["it_1": JournalAPIError.http(status: 400, message: "bad_request")]
        let (sync, store, _, _) = try make(api: api)
        await sync.start()
        await sync.enqueueComment(itemID: "it_1", localID: "L1", body: "hello", attachments: [])
        try await waitUntil { try store.itemOutboxRows(itemID: "it_1").first?.isRejected == true }
        XCTAssertEqual(try store.itemOutboxRows(itemID: "it_1").first?.lastError, "The journal refused this reply (error 400).",
                       "the bare code adds nothing for a person to read")
        await sync.drainOutbox()
        XCTAssertEqual(api.commentCalls.count, 1, "an ordinary drain leaves a refused reply alone")
        api.commentErrorForItemID = [:]
        await sync.retryComments(itemID: "it_1")
        try await waitUntil { try store.itemOutboxRows(itemID: "it_1").isEmpty }
        XCTAssertEqual(api.commentCalls.count, 2)
        XCTAssertEqual(try store.comments(itemID: "it_1").map(\.body), ["hello"])
    }

    /// Fix wave, item A: `commentItem`'s response is kept locally
    /// (`insertComments`) BEFORE the outbox row is deleted and before the
    /// coalesced `refreshItem` GET that follows — so a reply is never
    /// invisible just because that follow-up GET happened to fail.
    /// `FakeItems.item(id:)` throws `.notFound` by default (no `detail`
    /// entry populated for "it_1"), standing in for that failure.
    func testCommentSurvivesEvenWhenFollowUpRefreshItemFails() async throws {
        let api = FakeItems()
        let (sync, store, _, _) = try make(api: api)
        try store.itemOutboxInsert(ItemOutboxRecord(localID: "L1", itemID: "it_1", op: "comment", payloadJSON: #"{"body":"hello","attachments":[]}"#, createdAt: 0, attempts: 0, lastError: nil))
        await sync.drainOutbox()
        XCTAssertTrue(try store.itemOutboxPending().isEmpty, "the write itself succeeded, so the outbox row is gone")
        let comments = try await store.db.read { db in try ItemCommentRecord.fetchAll(db) }.map(\.comment)
        XCTAssertEqual(comments.map(\.id), ["ic_srv"], "the server-returned comment is kept locally even though the follow-up refreshItem GET failed")
        XCTAssertEqual(try store.item(id: "it_1")?.title, "Q", "the item snapshot from commentItem's response is also upserted")
    }

    /// Fix wave, item G: a `stop()` that lands while a drain is genuinely
    /// suspended mid-network-call must prevent that call's result from
    /// ever reaching the store, and must not leave a retry scheduled
    /// behind it.
    func testStopAbortsInFlightDrainWithoutWriting() async throws {
        let api = FakeItems()
        let (sync, store, _, _) = try make(api: api, retryBase: 0.05)
        try store.itemOutboxInsert(ItemOutboxRecord(localID: "L1", itemID: "it_1", op: "comment", payloadJSON: #"{"body":"x","attachments":[]}"#, createdAt: 0, attempts: 0, lastError: nil))
        api.blockNextComment = true
        let drainTask = Task { await sync.drainOutbox() }
        try await waitUntil { api.isGated }
        await sync.stop()
        api.releaseGate()
        _ = await drainTask.value

        XCTAssertEqual(try store.itemOutboxPending().map(\.localID), ["L1"], "the row is untouched — neither deleted nor attempt-bumped")
        XCTAssertNil(try store.item(id: "it_1"), "no store write happened after stop()")
        let comments = try await store.db.read { db in try ItemCommentRecord.fetchCount(db) }
        XCTAssertEqual(comments, 0)

        // No retry task exists: wait past what the (fast, 0.05s-based)
        // backoff would have been and confirm no second attempt fires.
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(api.commentCalls.count, 1, "no retry task exists after a stop() aborts the in-flight call")
    }

    /// Fix wave, item I3: the sibling case to the test above — a resumed
    /// call that THROWS after `stop()` flipped `stopped` must hit the same
    /// guard as a successful resume, at the top of the per-row `catch`
    /// block. Without it, the catch would still mark the attempt (a write
    /// racing whatever `stop()`'s caller does next) and, for a retryable
    /// disposition, the OUTER `drainOutbox()` would schedule a fresh
    /// `retryTask` after `stop()` already awaited the old one to nil.
    func testStopAbortsInFlightDrainOnThrowWithoutWritingOrRetrying() async throws {
        let api = FakeItems()
        let (sync, store, _, _) = try make(api: api, retryBase: 0.05)
        try store.itemOutboxInsert(ItemOutboxRecord(localID: "L1", itemID: "it_1", op: "comment", payloadJSON: #"{"body":"x","attachments":[]}"#, createdAt: 0, attempts: 0, lastError: nil))
        api.blockNextComment = true
        api.commentErrorForItemID = ["it_1": JournalAPIError.transport("offline")]
        let drainTask = Task { await sync.drainOutbox() }
        try await waitUntil { api.isGated }
        await sync.stop()
        api.releaseGate()
        _ = await drainTask.value

        let pending = try store.itemOutboxPending()
        XCTAssertEqual(pending.map(\.localID), ["L1"], "the row is untouched — neither deleted nor attempt-bumped")
        XCTAssertEqual(pending.first?.attempts, 0, "no attempt marked for a throw that resumes after stop()")
        XCTAssertNil(pending.first?.lastError)

        // No retry task exists: wait past what the (fast, 0.05s-based)
        // backoff would have been and confirm no second attempt fires.
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(api.commentCalls.count, 1, "no retry task exists after a post-stop throw")
    }

    /// Fix wave, item I3: an enqueue racing sign-out must not insert after
    /// `wipeOutbox()` — both hosts' teardown calls `stop()` before wiping,
    /// so `stopped` being set is the signal a late-arriving enqueue must
    /// respect.
    func testEnqueueAfterStopDoesNotInsertIntoOutbox() async throws {
        let api = FakeItems()
        let (sync, store, _, _) = try make(api: api)
        await sync.stop()
        await sync.enqueueComment(itemID: "it_1", localID: "L1", body: "x", attachments: [])
        let created = await sync.enqueueCreate(localID: "L2", NewItem(kind: .task, title: "T", convoID: "c1"))
        XCTAssertFalse(created, "fix wave, item I3: enqueueCreate must report failure when stopped")
        XCTAssertTrue(try store.itemOutboxPending().isEmpty, "an enqueue racing sign-out must not insert after stop()")
    }

    /// Fix wave, item I2: `enqueueCreate` must return once the row is
    /// durably inserted, WITHOUT waiting for the drain's network
    /// round-trip — the composer used to hold `isSending` (and thus block
    /// the UI) across that whole round-trip for a write that's already
    /// safe once queued. Proven by gating `createItem` open: if
    /// `enqueueCreate` awaited the drain (the pre-fix-wave shape), this
    /// test would hang until the gate was released, never reaching the
    /// `waitUntil` below.
    func testEnqueueCreateReturnsBeforeTheBackgroundDrainCompletes() async throws {
        let api = FakeItems()
        let (sync, store, _, _) = try make(api: api)
        api.blockNextCreate = true
        let created = await sync.enqueueCreate(localID: "L1", NewItem(kind: .task, title: "T", convoID: "c1"))
        XCTAssertTrue(created, "the insert itself must succeed and return promptly")
        try await waitUntil { api.isCreateGated }
        XCTAssertEqual(try store.itemOutboxPending().map(\.localID), ["L1"],
                       "still pending — the background drain's network call hasn't resolved yet")
        api.releaseCreateGate()
        try await waitUntil { try store.itemOutboxPending().isEmpty }
    }

    /// Item action buttons (contract 2026-09-24): a tapped action rides
    /// the ordinary comment outbox, and its `action` survives the queue —
    /// including a failed first attempt — to reach the POST, and the
    /// posted comment keeps it locally.
    func testQueuedActionCommentCarriesItsActionThroughARetry() async throws {
        let api = FakeItems(); api.failComments = true
        let (sync, store, _, states) = try make(api: api)
        await sync.start()
        try store.upsertItems([question()])
        await sync.enqueueComment(itemID: "it_1", localID: "L1", body: "Go", attachments: [], action: "Go")
        try await waitUntil { try store.itemOutboxRows(itemID: "it_1").first?.attempts == 1 }
        XCTAssertEqual(try store.itemOutboxRows(itemID: "it_1").first?.commentAction, "Go",
                       "the queued row itself says which action it is")
        api.failComments = false
        // The retry reads the question again first: it is unchanged.
        api.detailOnce["it_1"] = (question(), [])
        states.yield(.running)
        try await waitUntil { try store.itemOutboxPending().isEmpty }
        XCTAssertEqual(api.commentActions, ["Go", "Go"])
        XCTAssertEqual(try store.comments(itemID: "it_1").first?.action, "Go")
    }

    /// The item's buttons changed just as the tap went out, so the journal
    /// answers 400 `unknown_action`. The tap is kept as not sent, with the
    /// reason. The label is NOT sent again as a typed reply: it answered a
    /// question that is no longer there.
    func testATapOnAVanishedActionIsKeptAsNotSentAndNeverResentAsText() async throws {
        let api = FakeItems(); api.staleActionItemIDs = ["it_1"]
        let (sync, store, _, _) = try make(api: api)
        await sync.start()
        await sync.enqueueComment(itemID: "it_1", localID: "L1", body: "Go", attachments: [], action: "Go")
        try await waitUntil { try store.itemOutboxRows(itemID: "it_1").first?.isRejected == true }
        XCTAssertEqual(api.commentActions, ["Go"], "one attempt, and no second one without the action")
        XCTAssertEqual(try store.itemOutboxRows(itemID: "it_1").first?.lastError, ItemsSync.questionChangedOnArrivalReason)
        XCTAssertTrue(try store.comments(itemID: "it_1").isEmpty, "nothing of the tap reached the thread")
    }

    /// Any other 400 on a tap is refused the same way, with the journal's
    /// own reason.
    func testOtherBadRequestOnATapIsStillPoison() async throws {
        let api = FakeItems(); api.commentErrorForItemID = ["it_1": JournalAPIError.http(status: 400, message: "bad request")]
        let (sync, store, _, _) = try make(api: api)
        await sync.start()
        await sync.enqueueComment(itemID: "it_1", localID: "L1", body: "Go", attachments: [], action: "Go")
        try await waitUntil { try store.itemOutboxPending().isEmpty && !api.commentCalls.isEmpty }
        XCTAssertEqual(api.commentActions, ["Go"])
        XCTAssertTrue(try store.itemOutboxRows(itemID: "it_1").first?.isRejected == true, "kept as refused, not re-sent")
    }

    // MARK: Comment action buttons (contract 2026-10-04)

    private func askingComment(chosen: String? = nil) -> TrackerComment {
        TrackerComment(id: "ic_ask", itemID: "it_1", author: .agent, body: "Ship it?", createdAt: Date(timeIntervalSince1970: 1),
                       actions: ["Go", "Wait"], chosenAction: chosen)
    }

    /// A tap on a comment's buttons rides the same outbox with `replyTo`
    /// naming the asking comment, survives a failed first attempt, and —
    /// once posted — marks the label as chosen on the asking comment in
    /// the write that removes the row, before any refetch (which this fake
    /// fails: no `detail`).
    func testQueuedCommentTapCarriesReplyToAndMarksTheAskingComment() async throws {
        let api = FakeItems(); api.failComments = true
        let (sync, store, _, states) = try make(api: api)
        try store.replaceComments(itemID: "it_1", [askingComment()])
        await sync.start()
        try store.upsertItems([question()])
        await sync.enqueueComment(itemID: "it_1", localID: "L1", body: "Go", attachments: [], action: "Go", replyTo: "ic_ask")
        try await waitUntil { try store.itemOutboxRows(itemID: "it_1").first?.attempts == 1 }
        let row = try XCTUnwrap(try store.itemOutboxRows(itemID: "it_1").first)
        XCTAssertEqual(row.commentAction, "Go")
        XCTAssertEqual(row.commentReplyTo, "ic_ask", "the queued row itself says which comment it answers")
        XCTAssertNil(try store.comments(itemID: "it_1").first?.chosenAction, "nothing is recorded until the journal takes the tap")
        api.failComments = false
        // The retry reads the question again first: it is unchanged.
        api.detailOnce["it_1"] = (question(), [askingComment()])
        states.yield(.running)
        try await waitUntil { try store.itemOutboxPending().isEmpty }
        XCTAssertEqual(api.commentReplyTos, ["ic_ask", "ic_ask"])
        let thread = try store.comments(itemID: "it_1")
        XCTAssertEqual(thread.first { $0.id == "ic_ask" }?.chosenAction, "Go")
        let tap = try XCTUnwrap(thread.first { $0.id == "ic_srv" })
        XCTAssertEqual(tap.action, "Go")
        XCTAssertEqual(tap.replyTo, "ic_ask")
    }

    /// A tap on the item's own buttons still carries no `replyTo`.
    func testItemTapCarriesNoReplyTo() async throws {
        let api = FakeItems()
        let (sync, store, _, states) = try make(api: api)
        await sync.start()
        states.yield(.running)
        await sync.enqueueComment(itemID: "it_1", localID: "L1", body: "Go", attachments: [], action: "Go")
        try await waitUntil { try store.itemOutboxPending().isEmpty && !api.commentCalls.isEmpty }
        XCTAssertEqual(api.commentReplyTos, [nil])
    }

    /// The asking comment's buttons changed just as the tap went out:
    /// `unknown_action`. The tap is kept as not sent and never re-sent as
    /// a typed reply; nothing is marked.
    func testACommentTapOnAVanishedActionIsKeptAsNotSent() async throws {
        let api = FakeItems(); api.staleActionItemIDs = ["it_1"]
        let (sync, store, _, _) = try make(api: api)
        try store.replaceComments(itemID: "it_1", [askingComment()])
        await sync.start()
        await sync.enqueueComment(itemID: "it_1", localID: "L1", body: "Go", attachments: [], action: "Go", replyTo: "ic_ask")
        try await waitUntil { try store.itemOutboxRows(itemID: "it_1").first?.isRejected == true }
        XCTAssertEqual(api.commentActions, ["Go"])
        XCTAssertEqual(api.commentReplyTos, ["ic_ask"])
        XCTAssertNil(try store.comments(itemID: "it_1").first { $0.id == "ic_ask" }?.chosenAction)
    }

    // MARK: A queued tap is checked against the question before it is sent

    /// An open question waiting on the user, with two buttons.
    private func question(_ id: String = "it_1", title: String = "Ship it?", body: String = "The build is green.",
                          actions: [String] = ["Go", "Wait"], state: ItemState = .open,
                          awaiting: ItemAwaiting? = .user, chosen: String? = nil, labels: [String] = [],
                          consent: String? = nil) -> TrackerItem {
        TrackerItem(id: id, num: 1, kind: .question, state: state, awaiting: awaiting, title: title, body: body, labels: labels,
                    originConvoID: "c1", actions: actions, chosenAction: chosen, consentKind: consent)
    }

    /// Queues a tap on "Go" while offline, then lets the drain see
    /// `current` as the journal's copy of the question.
    private func drainQueuedTap(now current: (TrackerItem, [TrackerComment]), replyTo: String? = nil,
                                thread: [TrackerComment] = []) async throws -> (FakeItems, JournalStore) {
        let api = FakeItems(); api.failComments = true
        let (sync, store, _, states) = try make(api: api)
        try store.upsertItems([question()])
        if !thread.isEmpty { try store.replaceComments(itemID: "it_1", thread) }
        await sync.start()
        await sync.enqueueComment(itemID: "it_1", localID: "L1", body: "Go", attachments: [], action: "Go", replyTo: replyTo)
        try await waitUntil { try store.itemOutboxRows(itemID: "it_1").first?.attempts == 1 }
        api.failComments = false
        api.detail["it_1"] = current
        states.yield(.running)
        try await waitUntil { try store.itemOutboxPending().isEmpty }
        await sync.stop()
        return (api, store)
    }

    private func assertNotSent(_ result: (FakeItems, JournalStore), _ why: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let (api, store) = result
        XCTAssertEqual(api.commentCalls.count, 1, "only the attempt made offline; \(why)", file: file, line: line)
        let row = try XCTUnwrap(try store.itemOutboxRows(itemID: "it_1").first, why, file: file, line: line)
        XCTAssertTrue(row.isRejected, why, file: file, line: line)
        XCTAssertEqual(row.lastError, ItemsSync.questionChangedReason, why, file: file, line: line)
        XCTAssertEqual(row.lastError, "This question changed while you were offline. Your tap was not sent.", file: file, line: line)
    }

    func testAQueuedTapIsNotSentWhenTheQuestionWasReworded() async throws {
        try assertNotSent(try await drainQueuedTap(now: (question(body: "The build is red. Ship anyway?"), [])), "the words changed")
        try assertNotSent(try await drainQueuedTap(now: (question(title: "Roll back?"), [])), "the title changed")
    }

    func testAQueuedTapIsNotSentWhenTheButtonsChanged() async throws {
        try assertNotSent(try await drainQueuedTap(now: (question(actions: ["Go", "Cancel"]), [])), "re-asked with other buttons")
        // The same labels in another order are another question on screen.
        try assertNotSent(try await drainQueuedTap(now: (question(actions: ["Wait", "Go"]), [])), "buttons reordered")
    }

    func testAQueuedTapIsNotSentWhenTheItemWasClosed() async throws {
        try assertNotSent(try await drainQueuedTap(now: (question(state: .closed, awaiting: nil), [])), "closed")
    }

    func testAQueuedTapIsNotSentWhenTheItemNoLongerAwaitsTheUser() async throws {
        try assertNotSent(try await drainQueuedTap(now: (question(awaiting: .agent, chosen: "Wait"), [])), "answered elsewhere")
        try assertNotSent(try await drainQueuedTap(now: (question(awaiting: .agent), [])), "handed back to the agent")
    }

    func testAQueuedTapIsSentWhenTheQuestionIsUnchanged() async throws {
        let (api, store) = try await drainQueuedTap(now: (question(), []))
        XCTAssertEqual(api.commentActions, ["Go", "Go"])
        XCTAssertEqual(api.commentCalls.map(\.1), ["L1", "L1"], "one id for the tap's whole life")
        XCTAssertTrue(try store.itemOutboxRows(itemID: "it_1").isEmpty)
    }

    /// The tap reached the journal and only its response was lost (or the
    /// same answer was given on another device): the question carries this
    /// very answer, so nothing is sent again and nothing is reported.
    func testAQueuedTapWhoseAnswerIsAlreadyRecordedGoesQuietly() async throws {
        let (api, store) = try await drainQueuedTap(now: (question(awaiting: .agent, chosen: "Go"), []))
        XCTAssertEqual(api.commentCalls.count, 1)
        XCTAssertTrue(try store.itemOutboxRows(itemID: "it_1").isEmpty, "no row, and no note of a failure")
    }

    func testAQueuedCommentTapIsNotSentWhenItsQuestionChangedOrWent() async throws {
        let reworded = TrackerComment(id: "ic_ask", itemID: "it_1", author: .agent, body: "Ship it on Friday?",
                                      createdAt: Date(timeIntervalSince1970: 1), actions: ["Go", "Wait"])
        try assertNotSent(try await drainQueuedTap(now: (question(), [reworded]), replyTo: "ic_ask", thread: [askingComment()]),
                          "the follow-up was reworded")
        try assertNotSent(try await drainQueuedTap(now: (question(), []), replyTo: "ic_ask", thread: [askingComment()]),
                          "the follow-up has gone")
        try assertNotSent(try await drainQueuedTap(now: (question(), [askingComment(chosen: "Wait")]), replyTo: "ic_ask",
                                                   thread: [askingComment()]), "answered elsewhere")
    }

    /// Drains a typed reply and, behind it, a tap on "Go" that has waited
    /// since long ago, with `current` as the journal's copy of the question.
    private func drainReplyThenTap(now current: (TrackerItem, [TrackerComment]), replyTo: String? = nil) async throws -> (FakeItems, JournalStore) {
        let api = FakeItems()
        let (sync, store, _, _) = try make(api: api)
        try store.upsertItems([question()])
        api.detail["it_1"] = current
        let target = replyTo.map { #","replyTo":"\#($0)""# } ?? ""
        try store.itemOutboxInsert([
            ItemOutboxRecord(localID: "L1", itemID: "it_1", op: "comment", payloadJSON: #"{"body":"One more thing","attachments":[]}"#,
                             createdAt: 1, attempts: 0, lastError: nil),
            ItemOutboxRecord(localID: "L2", itemID: "it_1", op: "comment",
                             payloadJSON: #"{"body":"Go","attachments":[],"action":"Go","queuedAt":2\#(target)}"#,
                             createdAt: 2, attempts: 0, lastError: nil)
        ])
        await sync.start()
        await sync.drainOutbox()
        try await waitUntil { try store.itemOutboxPending().isEmpty }
        await sync.stop()
        return (api, store)
    }

    /// The reply that went first made the item wait on the agent, so whom it
    /// waits on says nothing. The answer it already carries does.
    func testATapBehindAReplyIsNotSentWhenTheQuestionWasAnsweredElsewhere() async throws {
        for (result, why) in [
            (try await drainReplyThenTap(now: (question(awaiting: .agent, chosen: "Wait"), [])), "the item's own question"),
            (try await drainReplyThenTap(now: (question(awaiting: .agent), [askingComment(chosen: "Wait")]), replyTo: "ic_ask"), "a follow-up")
        ] {
            let (api, store) = result
            XCTAssertEqual(api.commentCalls.map(\.1), ["L1"], why)
            let row = try XCTUnwrap(try store.itemOutboxRows(itemID: "it_1").first, why)
            XCTAssertEqual(row.localID, "L2", why)
            XCTAssertTrue(row.isRejected, why)
            XCTAssertEqual(row.lastError, ItemsSync.questionChangedReason, why)
        }
    }

    func testATapBehindAReplyIsSentWhenTheQuestionIsUnanswered() async throws {
        for (result, why) in [
            (try await drainReplyThenTap(now: (question(awaiting: .agent), [])), "the item's own question"),
            (try await drainReplyThenTap(now: (question(awaiting: .agent), [askingComment()]), replyTo: "ic_ask"), "a follow-up")
        ] {
            XCTAssertEqual(result.0.commentCalls.map(\.1), ["L1", "L2"], why)
            XCTAssertTrue(try result.1.itemOutboxRows(itemID: "it_1").isEmpty, why)
        }
    }

    /// A tap made this moment is posted without a check, but not once it
    /// has waited behind a reply that failed: the question may have been
    /// answered meanwhile.
    func testAFreshTapThatWaitedBehindAFailedReplyIsChecked() async throws {
        let api = FakeItems()
        api.commentErrorForItemID = ["it_1": JournalAPIError.http(status: 500, message: "boom")]
        let (sync, store, _, _) = try make(api: api, retryBase: 60)
        try store.upsertItems([question()])
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        try store.itemOutboxInsert([
            ItemOutboxRecord(localID: "L1", itemID: "it_1", op: "comment", payloadJSON: #"{"body":"One more thing","attachments":[]}"#,
                             createdAt: now, attempts: 0, lastError: nil),
            ItemOutboxRecord(localID: "L2", itemID: "it_1", op: "comment",
                             payloadJSON: #"{"body":"Go","attachments":[],"action":"Go","queuedAt":\#(now)}"#,
                             createdAt: now + 1, attempts: 0, lastError: nil)
        ])
        await sync.drainOutbox()
        XCTAssertEqual(try store.itemOutboxRecord(localID: "L2")?.attempts, 1)
        api.commentErrorForItemID = [:]
        api.detail["it_1"] = (question(awaiting: .agent, chosen: "Wait"), [])
        await sync.drainOutbox()
        await sync.stop()
        XCTAssertEqual(api.commentCalls.map(\.1), ["L1", "L1"], "the reply again, not the tap")
        XCTAssertEqual(try store.itemOutboxRecord(localID: "L2")?.lastError, ItemsSync.questionChangedReason)
    }

    /// Drains two taps on one question, "Go" and then "Wait", when the
    /// journal already carries "Go", tapped on `device` (this one is 7).
    private func drainTwoTaps(device: Int64, firstAttempts: Int, replyTo: String?) async throws -> (FakeItems, JournalStore) {
        let api = FakeItems()
        let (sync, store, _, _) = try make(api: api)
        try store.upsertItems([question()])
        let tap = TrackerComment(id: "ic_tap", itemID: "it_1", author: .user, deviceID: device, body: "Go",
                                 createdAt: Date(timeIntervalSince1970: 2), action: "Go", replyTo: replyTo)
        api.detail["it_1"] = replyTo == nil
            ? (question(awaiting: .agent, chosen: "Go"), [tap])
            : (question(awaiting: .agent), [askingComment(chosen: "Go"), tap])
        let target = replyTo.map { #","replyTo":"\#($0)""# } ?? ""
        try store.itemOutboxInsert([("L1", "Go", firstAttempts), ("L2", "Wait", 0)].enumerated().map { index, tap in
            ItemOutboxRecord(localID: tap.0, itemID: "it_1", op: "comment",
                             payloadJSON: #"{"body":"\#(tap.1)","attachments":[],"action":"\#(tap.1)","queuedAt":\#(index + 1)\#(target)}"#,
                             createdAt: Int64(index + 1), attempts: tap.2, lastError: nil)
        })
        await sync.start()
        await sync.drainOutbox()
        try await waitUntil { try store.itemOutboxPending().isEmpty }
        await sync.stop()
        return (api, store)
    }

    /// The first tap reached the journal and its response was lost, or the
    /// app stopped before the failure was noted. The answer it left there
    /// is the user's own, so a second one queued after it is sent.
    func testASecondTapIsSentWhenTheFirstTurnsOutToBeDelivered() async throws {
        for (attempts, replyTo) in [(1, nil), (0, nil), (1, "ic_ask"), (0, "ic_ask")] {
            let why = "\(replyTo ?? "the item's own question"), tried \(attempts) times"
            let (api, store) = try await drainTwoTaps(device: 7, firstAttempts: attempts, replyTo: replyTo)
            XCTAssertEqual(api.commentCalls.map(\.1), ["L2"], why)
            XCTAssertTrue(try store.itemOutboxRows(itemID: "it_1").isEmpty, why)
        }
    }

    /// The same answer came from another device, so the question was
    /// answered elsewhere, whether or not the first tap was tried.
    func testASecondTapIsNotSentWhenTheFirstNeverWentOut() async throws {
        for (attempts, replyTo) in [(0, nil), (1, nil), (0, "ic_ask"), (1, "ic_ask")] {
            let why = "\(replyTo ?? "the item's own question"), tried \(attempts) times"
            let (api, store) = try await drainTwoTaps(device: 8, firstAttempts: attempts, replyTo: replyTo)
            XCTAssertTrue(api.commentCalls.isEmpty, why)
            let row = try XCTUnwrap(try store.itemOutboxRows(itemID: "it_1").first, why)
            XCTAssertEqual(row.localID, "L2", why)
            XCTAssertEqual(row.lastError, ItemsSync.questionChangedReason, why)
        }
    }

    /// Send now puts a refused tap back in the drain. However recent the tap
    /// is, the question is read again first.
    func testSendNowOnARecentRefusedTapChecksTheQuestion() async throws {
        let api = FakeItems()
        api.commentErrorForItemID = ["it_1": JournalAPIError.http(status: 400, message: "bad_request")]
        let (sync, store, _, _) = try make(api: api)
        try store.upsertItems([question()])
        await sync.start()
        let outcome = await sync.sendTap(itemID: "it_1", localID: "L1", label: "Go", replyTo: nil)
        XCTAssertEqual(outcome, .queued)
        try await waitUntil { try store.itemOutboxRows(itemID: "it_1").first?.isRejected == true }
        api.commentErrorForItemID = [:]
        api.detail["it_1"] = (question(awaiting: .agent, chosen: "Wait"), [])
        await sync.retryComments(itemID: "it_1")
        try await waitUntil { try store.itemOutboxRows(itemID: "it_1").first?.isRejected == true }
        XCTAssertEqual(api.commentCalls.count, 1, "nothing is posted: the question was answered elsewhere")
        XCTAssertEqual(try store.itemOutboxRows(itemID: "it_1").first?.lastError, ItemsSync.questionChangedReason)
        await sync.stop()
    }

    /// The question could not be read: the tap waits. It is not sent
    /// unchecked, and it is not given up on.
    func testAQueuedTapWaitsWhileTheQuestionCannotBeRead() async throws {
        let api = FakeItems(); api.failComments = true
        let (sync, store, _, states) = try make(api: api, retryBase: 60)
        try store.upsertItems([question()])
        await sync.start()
        await sync.enqueueComment(itemID: "it_1", localID: "L1", body: "Go", attachments: [], action: "Go")
        try await waitUntil { try store.itemOutboxRows(itemID: "it_1").first?.attempts == 1 }
        api.failComments = false
        states.yield(.running)
        // More than one pass can run on a reconnect; each counts an attempt.
        try await waitUntil { (try store.itemOutboxRows(itemID: "it_1").first?.attempts ?? 0) >= 2 }
        XCTAssertEqual(api.commentCalls.count, 1, "nothing is posted without the check")
        XCTAssertFalse(try XCTUnwrap(try store.itemOutboxRows(itemID: "it_1").first).isRejected)
        await sync.stop()
    }

    /// Tapping again on a question whose earlier tap was held back clears
    /// the old note: the new tap is the answer.
    func testTappingAgainClearsTheHeldBackTap() async throws {
        let (_, store) = try await drainQueuedTap(now: (question(body: "The build is red. Ship anyway?"), []))
        XCTAssertEqual(try store.itemOutboxRows(itemID: "it_1").map(\.localID), ["L1"])
        let api = FakeItems()
        let (markers, _) = AsyncStream<(convoID: String, marker: ItemMarkerEvent)>.makeStream()
        let (states, _) = AsyncStream<SyncConnectionState>.makeStream()
        let sync = ItemsSync(api: api, store: store, markers: { markers }, connectionStates: { states }, reconcileInterval: nil)
        await sync.start()
        let outcome = await sync.sendTap(itemID: "it_1", localID: "L2", label: "Wait", replyTo: nil)
        XCTAssertEqual(outcome, .queued)
        try await waitUntil { try store.itemOutboxRows(itemID: "it_1").isEmpty }
        XCTAssertEqual(api.commentCalls.map(\.1), ["L2"])
        XCTAssertEqual(api.commentActions, ["Wait"])
        await sync.stop()
    }

    func testTheTapDigestCoversTheWordsAndTheButtons() {
        let base = ItemsSync.tapPromptDigest(item: question(), comment: nil)
        XCTAssertEqual(base, ItemsSync.tapPromptDigest(item: question(awaiting: .agent, chosen: "Go"), comment: nil),
                       "who it waits on and what was chosen are not part of what was asked")
        XCTAssertNotEqual(base, ItemsSync.tapPromptDigest(item: question(body: "Other words"), comment: nil))
        XCTAssertNotEqual(base, ItemsSync.tapPromptDigest(item: question(actions: ["Go"]), comment: nil))
        XCTAssertNotEqual(base, ItemsSync.tapPromptDigest(item: question(), comment: askingComment()))
    }

    // MARK: Approvals are never queued

    /// Approve on a consent ask (starting a session, here) with no
    /// connection: it fails at once with a sentence that says so, and
    /// nothing is left in the outbox to be sent later.
    func testAnApprovalTapOfflineFailsAtOnceAndIsNotQueued() async throws {
        let api = FakeItems(); api.failComments = true
        let (sync, store, _, _) = try make(api: api)
        try store.upsertItems([question(actions: ["Approve", "Decline"], labels: ["consent"], consent: "spawn")])
        await sync.start()
        let outcome = await sync.sendTap(itemID: "it_1", localID: "L1", label: "Approve", replyTo: nil)
        XCTAssertEqual(outcome, .notSent(ItemsSync.approvalOfflineReason))
        XCTAssertTrue(try store.itemOutboxRows(itemID: "it_1").isEmpty, "an approval never waits in the outbox")
        XCTAssertEqual(api.commentCalls.count, 1)
        // Every way in: the plain enqueue of an action reply too.
        await sync.enqueueComment(itemID: "it_1", localID: "L2", body: "Approve", attachments: [], action: "Approve")
        XCTAssertTrue(try store.itemOutboxRows(itemID: "it_1").isEmpty)
        await sync.stop()
    }

    func testAnApprovalTapOnlineIsPostedOnceWithItsOwnId() async throws {
        let api = FakeItems()
        let (sync, store, _, _) = try make(api: api)
        // An item the journal labelled as a consent ask, of a kind this
        // app does not know by name.
        try store.upsertItems([question(actions: ["Approve", "Decline"], labels: ["consent"])])
        await sync.start()
        let outcome = await sync.sendTap(itemID: "it_1", localID: "L1", label: "Approve", replyTo: nil)
        XCTAssertEqual(outcome, .sent)
        XCTAssertEqual(api.commentCalls.map(\.1), ["L1"])
        XCTAssertEqual(api.commentActions, ["Approve"])
        XCTAssertTrue(try store.itemOutboxRows(itemID: "it_1").isEmpty)
        await sync.stop()
    }

    /// A refusal (answered already, most often) comes back in the
    /// journal's own words, and is not queued either.
    func testARefusedApprovalTapSaysWhyAndIsNotQueued() async throws {
        let api = FakeItems()
        api.commentErrorForItemID = ["it_1": JournalAPIError.conflict(message: "Already answered: this request was approved.")]
        let (sync, store, _, _) = try make(api: api)
        try store.upsertItems([question(actions: ["Approve", "Decline"], labels: ["consent"], consent: "chat")])
        await sync.start()
        let outcome = await sync.sendTap(itemID: "it_1", localID: "L1", label: "Approve", replyTo: nil)
        XCTAssertEqual(outcome, .notSent("Already answered: this request was approved."))
        XCTAssertTrue(try store.itemOutboxRows(itemID: "it_1").isEmpty)
        await sync.stop()
    }

    /// An approval left in the outbox by a build that still queued them is
    /// not sent when the drain reaches it.
    func testAnApprovalFoundInTheOutboxIsNotSent() async throws {
        let api = FakeItems()
        api.detail["it_1"] = (question(actions: ["Approve", "Decline"], labels: ["consent"], consent: "spawn"), [])
        let (sync, store, _, _) = try make(api: api)
        try store.itemOutboxInsert(ItemOutboxRecord(localID: "L1", itemID: "it_1", op: "comment",
                                                    payloadJSON: #"{"body":"Approve","attachments":[],"action":"Approve"}"#,
                                                    createdAt: 0, attempts: 0, lastError: nil))
        await sync.drainOutbox()
        XCTAssertTrue(api.commentCalls.isEmpty)
        let row = try XCTUnwrap(try store.itemOutboxRows(itemID: "it_1").first)
        XCTAssertTrue(row.isRejected)
        XCTAssertEqual(row.lastError, ItemsSync.approvalNeverQueuedReason)
    }

    // MARK: Creates and the drain's order

    /// A create the journal refuses is kept as not created, with the
    /// reason, until it is retried or discarded.
    func testARefusedCreateIsKeptWithTheReasonAndCanBeRetried() async throws {
        let api = FakeItems(); api.createError = JournalAPIError.http(status: 400, message: "title_too_long")
        let (sync, store, _, _) = try make(api: api)
        await sync.start()
        let queued = await sync.enqueueCreate(localID: "L1", NewItem(kind: .task, title: "T", body: "", convoID: "c1"))
        XCTAssertTrue(queued)
        try await waitUntil { try store.itemOutboxRecord(localID: "L1")?.isRejected == true }
        XCTAssertEqual(try store.itemOutboxRecord(localID: "L1")?.lastError, "The journal refused this item (error 400: title_too_long).")
        XCTAssertEqual(api.createCalls, 1, "a refused create is not retried on its own")
        api.createError = nil
        await sync.retryCreate(localID: "L1")
        try await waitUntil { try store.itemOutboxRecord(localID: "L1") == nil }
        XCTAssertEqual(api.createCalls, 2)
        XCTAssertNotNil(try store.item(id: "it_new"))
        await sync.stop()
    }

    func testARefusedCreateCanBeDiscarded() async throws {
        let api = FakeItems(); api.createError = JournalAPIError.http(status: 400, message: "bad request")
        let (sync, store, _, _) = try make(api: api)
        await sync.start()
        _ = await sync.enqueueCreate(localID: "L1", NewItem(kind: .task, title: "T", body: "", convoID: "c1"))
        try await waitUntil { try store.itemOutboxRecord(localID: "L1")?.isRejected == true }
        let result = await sync.discardCreate(localID: "L1")
        XCTAssertEqual(result, .cancelled)
        XCTAssertNil(try store.itemOutboxRecord(localID: "L1"))
        await sync.stop()
    }

    /// A failure that is about one request (a server error on one item)
    /// holds back that item's later rows, in order, and lets every other
    /// item's rows through.
    func testARetryableFailureOnOneItemDoesNotBlockTheOthers() async throws {
        let api = FakeItems()
        api.commentErrorForItemID = ["it_a": JournalAPIError.http(status: 500, message: "boom")]
        let (sync, store, _, _) = try make(api: api, retryBase: 60)
        for (index, row) in [("L1", "it_a"), ("L2", "it_a"), ("L3", "it_b"), ("L4", "it_b")].enumerated() {
            try store.itemOutboxInsert(ItemOutboxRecord(localID: row.0, itemID: row.1, op: "comment",
                                                        payloadJSON: #"{"body":"x","attachments":[]}"#,
                                                        createdAt: Int64(index), attempts: 0, lastError: nil))
        }
        await sync.drainOutbox()
        XCTAssertEqual(api.commentCalls.map(\.1), ["L1", "L3", "L4"], "it_a's second reply waits behind its first; it_b's go")
        XCTAssertEqual(try store.itemOutboxPending().map(\.localID), ["L1", "L2"])
        XCTAssertEqual(try store.itemOutboxRecord(localID: "L1")?.attempts, 1)
        XCTAssertEqual(try store.itemOutboxRecord(localID: "L2")?.attempts, 1, "never tried, but it waits too")
        await sync.stop()
    }

    /// No connection is not about one request: the pass stops at the first
    /// failure, as before, rather than time out on every row in turn.
    func testNoConnectionStillStopsThePassAtTheFirstRow() async throws {
        let api = FakeItems(); api.failComments = true
        let (sync, store, _, _) = try make(api: api, retryBase: 60)
        for (index, row) in [("L1", "it_a"), ("L2", "it_b")].enumerated() {
            try store.itemOutboxInsert(ItemOutboxRecord(localID: row.0, itemID: row.1, op: "comment",
                                                        payloadJSON: #"{"body":"x","attachments":[]}"#,
                                                        createdAt: Int64(index), attempts: 0, lastError: nil))
        }
        await sync.drainOutbox()
        XCTAssertEqual(api.commentCalls.map(\.1), ["L1"])
        XCTAssertEqual(try store.itemOutboxPending().map(\.localID), ["L1", "L2"])
        let waiting = try XCTUnwrap(store.itemOutboxRecord(localID: "L2"))
        XCTAssertEqual(waiting.attempts, 1, "never tried, but it waits for the retry too: \"Waiting to send\", not \"Sending…\"")
        XCTAssertNotNil(waiting.lastError)
        await sync.stop()
    }

    /// A tap made on another device arrives as a `commented` marker with
    /// `comment.action` + `comment.reply_to`: the label is marked as chosen
    /// on the cached asking comment from the marker alone — the refetch
    /// that follows fails here (no `detail`) and the mark still stands.
    func testATapMarkerMarksTheAskingCommentWithoutARefetch() async throws {
        let api = FakeItems()
        let (sync, store, markers, _) = try make(api: api)
        try store.replaceComments(itemID: "it_1", [askingComment(chosen: "Wait")])
        await sync.start()
        markers.yield((convoID: "c1", marker: ItemMarkerEvent(
            itemID: "it_1", num: 1, kind: .question, title: "Q", action: .commented, by: .user,
            comment: .init(id: "ic_tap", body: "Go", action: "Go", replyTo: "ic_ask"))))
        try await waitUntil { try store.comments(itemID: "it_1").first?.chosenAction == "Go" }
        XCTAssertEqual(try store.comments(itemID: "it_1").map(\.id), ["ic_ask"], "only the choice changes; the thread itself waits for the refetch")
    }

    /// Markers that are not a tap on a comment's buttons mark nothing: a
    /// tap on the item's own buttons (no `reply_to`), a typed reply, and a
    /// tap naming a label the cached comment doesn't offer.
    func testOtherMarkersLeaveCommentChoicesAlone() async throws {
        let api = FakeItems()
        let (sync, store, markers, _) = try make(api: api)
        try store.replaceComments(itemID: "it_1", [askingComment()])
        await sync.start()
        for comment in [ItemMarkerEvent.Comment(id: "ic_a", body: "Go", action: "Go"),
                        .init(id: "ic_b", body: "Go"),
                        .init(id: "ic_c", body: "Maybe", action: "Maybe", replyTo: "ic_ask")] {
            markers.yield((convoID: "c1", marker: ItemMarkerEvent(itemID: "it_1", num: 1, kind: .question, title: "Q",
                                                                  action: .commented, by: .user, comment: comment)))
        }
        // Markers for one item share a refetch, so the fetch count does not
        // say all three were read. A marker for another item does: markers
        // are taken in order, and its refetch is the last to start.
        markers.yield((convoID: "c1", marker: ItemMarkerEvent(itemID: "it_last", num: 2, kind: .question, title: "Last",
                                                              action: .created, by: .agent)))
        try await waitUntil { api.itemIDsFetched.contains("it_last") }
        XCTAssertNil(try store.comments(itemID: "it_1").first?.chosenAction)
    }

    /// A reconnect replays every marker the device missed, often several
    /// for one item. They share one refetch, so a new item's refetch does
    /// not wait behind a request per marker.
    func testMarkersWaitingForOneItemShareARefetch() async throws {
        let api = FakeItems()
        let (sync, _, markers, _) = try make(api: api)
        await sync.start()
        func marker(_ id: String) -> (convoID: String, marker: ItemMarkerEvent) {
            (convoID: "c1", marker: ItemMarkerEvent(itemID: id, num: 1, kind: .question, title: "Q",
                                                    action: .updated, by: .agent))
        }
        api.blockNextItem = true
        markers.yield(marker("it_first"))
        try await waitUntil { api.isItemGated }
        for _ in 0..<5 { markers.yield(marker("it_busy")) }
        markers.yield(marker("it_new"))
        // Let the six markers be read while the first refetch is held.
        try await Task.sleep(nanoseconds: 100_000_000)
        api.releaseItemGate()
        // Both ride the same batch, in either order.
        try await waitUntil { api.itemIDsFetched.contains("it_new") && api.itemIDsFetched.contains("it_busy") }
        XCTAssertEqual(api.itemIDsFetched.filter { $0 == "it_busy" }.count, 1,
                       "five markers waiting for one item cost one request")
    }

    /// The tracker list is fetched as soon as the socket is up, not once
    /// the replay of what the device missed has ended.
    func testTheListIsRefreshedWhenTheSocketComesUp() async throws {
        let api = FakeItems()
        let (sync, _, _, states) = try make(api: api)
        await sync.start()
        states.yield(.connecting)
        states.yield(.catchingUp)
        try await waitUntil { api.listQueries.count == 1 }
        XCTAssertNil(api.listQueries[0].convoID)
    }

    /// The app's launch timings hear how each list refresh went.
    func testTheRefreshObserverHearsEachListRefresh() async throws {
        let api = FakeItems()
        let (sync, _, _, _) = try make(api: api)
        let heard = HeardRefreshes()
        await sync.setRefreshObserver { scope, outcome, _ in heard.add(scope, outcome) }
        _ = await sync.refresh(scope: .all)
        XCTAssertEqual(heard.all.map(\.0), [.all])
        XCTAssertEqual(heard.all.map(\.1), [.succeeded])
    }

    /// A reply sent from the composer with staged attachments is ONE
    /// comment carrying text and every attachment. Offline, that row must
    /// sit in the outbox whole — body and every blob ref — and reach the
    /// journal as the same single comment once the connection is back.
    func testReplyWithAttachmentsSurvivesTheOutboxWhole() async throws {
        let api = FakeItems(); api.failComments = true
        let (sync, store, _, states) = try make(api: api)
        await sync.start()
        let attachments = [TrackerAttachment(blobRef: "b1", mime: "image/png", name: "a.png", size: 1),
                           TrackerAttachment(blobRef: "b2", mime: "application/pdf", name: "b.pdf", size: 2)]
        await sync.enqueueComment(itemID: "it_1", localID: "L1", body: "Here are both", attachments: attachments)
        try await waitUntil { try store.itemOutboxRows(itemID: "it_1").first?.attempts == 1 }
        let row = try XCTUnwrap(try store.itemOutboxRows(itemID: "it_1").first)
        struct Payload: Decodable { var body: String; var attachments: [TrackerAttachment] }
        let queued = try JSONDecoder().decode(Payload.self, from: Data(row.payloadJSON.utf8))
        XCTAssertEqual(queued.body, "Here are both")
        XCTAssertEqual(queued.attachments.map(\.blobRef), ["b1", "b2"])
        api.failComments = false
        states.yield(.running)
        try await waitUntil { try store.itemOutboxPending().isEmpty }
        XCTAssertEqual(api.commentCalls.map(\.1), ["L1", "L1"], "one comment, retried under its own key")
        XCTAssertEqual(api.commentAttachments.last?.map(\.blobRef), ["b1", "b2"])
    }

    /// Bugbot, PR #274 (round 2): `queueComment` returns once the row is
    /// in the outbox, with the POST still in flight — the composer's
    /// sending row must not outlive the queueing.
    func testQueueCommentReturnsBeforeDelivery() async throws {
        let api = FakeItems(); api.blockNextComment = true
        let (sync, store, _, _) = try make(api: api)
        await sync.start()
        let queued = await sync.queueComment(itemID: "it_1", localID: "L1", body: "hi", attachments: [])
        XCTAssertTrue(queued)
        XCTAssertEqual(try store.itemOutboxRows(itemID: "it_1").map(\.localID), ["L1"], "durable before delivery")
        try await waitUntil { api.isGated }
        XCTAssertTrue(api.commentCalls.isEmpty, "the POST has not completed yet")
        api.releaseGate()
        try await waitUntil { try store.itemOutboxPending().isEmpty && api.commentCalls.count == 1 }
    }

    func testQueueCommentAfterStopQueuesNothing() async throws {
        let (sync, store, _, _) = try make(api: FakeItems())
        await sync.start()
        await sync.stop()
        let queued = await sync.queueComment(itemID: "it_1", localID: "L1", body: "hi", attachments: [])
        XCTAssertFalse(queued)
        XCTAssertTrue(try store.itemOutboxRows(itemID: "it_1").isEmpty)
    }

    func testPlainCommentSendsNoAction() async throws {
        let api = FakeItems()
        let (sync, store, _, _) = try make(api: api)
        await sync.start()
        await sync.enqueueComment(itemID: "it_1", localID: "L1", body: "hello", attachments: [])
        try await waitUntil { try store.itemOutboxPending().isEmpty && !api.commentCalls.isEmpty }
        XCTAssertEqual(api.commentActions, [nil])
    }

    // MARK: Mission refetch (spec 2026-09-28 missions dashboard §3.7)

    func testAnItemMarkerRefetchesTheItemsMission() async throws {
        let api = FakeItems()
        api.detail["it_1"] = (TrackerItem(id: "it_1", num: 1, kind: .question, awaiting: .user, title: "Q",
                                          originConvoID: "c1", updatedAt: Date(timeIntervalSince1970: 5),
                                          missionID: "ms_1", missionNum: 61), [])
        let (sync, _, markers, _) = try make(api: api)
        let asked = IDRecorder()
        await sync.setMissionRefetcher { asked.record($0) }
        await sync.start()
        markers.yield((convoID: "c1", marker: ItemMarkerEvent(itemID: "it_1", num: 1, kind: .question, title: "Q",
                                                              action: .created, by: .agent)))
        try await waitUntil { asked.recorded == ["ms_1"] }
    }

    /// Moving an item between missions changes BOTH missions' counts.
    func testAnItemMovedBetweenMissionsRefetchesBoth() async throws {
        let api = FakeItems()
        let (sync, store, _, _) = try make(api: api)
        try store.upsertItems([TrackerItem(id: "it_1", num: 1, kind: .question, awaiting: .user, title: "Q",
                                           originConvoID: "c1", missionID: "ms_old", missionNum: 60)])
        api.detail["it_1"] = (TrackerItem(id: "it_1", num: 1, kind: .question, awaiting: .user, title: "Q",
                                          originConvoID: "c1", updatedAt: Date(timeIntervalSince1970: 5),
                                          missionID: "ms_new", missionNum: 61), [])
        let asked = IDRecorder()
        await sync.setMissionRefetcher { asked.record($0) }
        await sync.refreshItem(id: "it_1")
        try await waitUntil { Set(asked.recorded) == ["ms_old", "ms_new"] }
    }

    /// Bugbot: an item whose marker waited for the list read (a catch-up)
    /// and that left a mission meanwhile changes the counts of the mission
    /// it left as well as the one it is on now.
    func testAnItemMovedDuringACatchUpRefetchesBothMissions() async throws {
        let api = FakeItems()
        let (sync, store, markers, states) = try make(api: api, reconcileInterval: nil)
        let before = TrackerItem(id: "it_1", num: 1, kind: .question, awaiting: .user, title: "Q",
                                 originConvoID: "c1", updatedAt: Date(timeIntervalSince1970: 4),
                                 missionID: "ms_old", missionNum: 60)
        try store.upsertItems([before])
        let moved = TrackerItem(id: "it_1", num: 1, kind: .question, awaiting: .user, title: "Q",
                                originConvoID: "c1", updatedAt: Date(timeIntervalSince1970: 5),
                                missionID: "ms_new", missionNum: 61)
        api.listResponses = [ItemsPage(items: [before], nextCursor: nil), ItemsPage(items: [moved], nextCursor: nil)]
        let asked = IDRecorder()
        await sync.setMissionRefetcher { asked.record($0) }
        await sync.start()
        states.yield(.catchingUp)
        try await waitUntil { api.listQueries.count == 1 }
        markers.yield(marker("it_1"))
        try? await Task.sleep(nanoseconds: 50_000_000)
        states.yield(.running)
        try await waitUntil { Set(asked.recorded) == ["ms_old", "ms_new"] }
        XCTAssertEqual(api.itemCalls, 0, "the list read covered the item")
    }

    func testAnItemOnNoMissionRefetchesNothing() async throws {
        let api = FakeItems()
        api.detail["it_1"] = (item("it_1", num: 1, updated: 5), [])
        let (sync, _, _, _) = try make(api: api)
        let asked = IDRecorder()
        await sync.setMissionRefetcher { asked.record($0) }
        await sync.refreshItem(id: "it_1")
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(asked.recorded, [])
    }

    // MARK: - Cancel on an outbox reply

    private func outboxRow(_ localID: String, body: String = "x") -> ItemOutboxRecord {
        ItemOutboxRecord(localID: localID, itemID: "it_1", op: "comment", payloadJSON: #"{"body":"\#(body)","attachments":[]}"#,
                         createdAt: 0, attempts: 1, lastError: "offline")
    }

    /// A reply waiting out a backoff is withdrawn: its row goes, and no
    /// later drain posts it.
    func testCancelledOutboxReplyIsNeverPosted() async throws {
        let api = FakeItems()
        let (sync, store, _, _) = try make(api: api)
        try store.itemOutboxInsert(outboxRow("L1"))
        let cancelled = await sync.cancelQueuedComment(localID: "L1")
        XCTAssertEqual(cancelled, .cancelled)
        XCTAssertEqual(try store.itemOutboxPending().map(\.localID), [])
        await sync.drainOutbox()
        XCTAssertEqual(api.commentCalls.count, 0)
    }

    /// The row the drain is posting right now may already be in the
    /// journal: Cancel refuses it, and the post lands as normal.
    func testCancelRefusesTheReplyBeingPosted() async throws {
        let api = FakeItems()
        let (sync, store, _, _) = try make(api: api)
        try store.itemOutboxInsert(outboxRow("L1"))
        api.blockNextComment = true
        let drain = Task { await sync.drainOutbox() }
        try await waitUntil { api.isGated }
        let cancelled = await sync.cancelQueuedComment(localID: "L1")
        XCTAssertEqual(cancelled, .alreadySent, "the request may already have reached the journal")
        api.releaseGate()
        await drain.value
        XCTAssertEqual(api.commentCalls.map(\.1), ["L1"])
        XCTAssertEqual(try store.itemOutboxPending().map(\.localID), [], "posted and committed")
    }

    /// A pass reads the outbox once: a later row cancelled while an earlier
    /// one is posting must be skipped, not posted from the stale snapshot.
    func testAReplyCancelledMidPassIsSkipped() async throws {
        let api = FakeItems()
        let (sync, store, _, _) = try make(api: api)
        try store.itemOutboxInsert(outboxRow("L1"))
        var second = outboxRow("L2"); second.createdAt = 1
        try store.itemOutboxInsert(second)
        api.blockNextComment = true
        let drain = Task { await sync.drainOutbox() }
        try await waitUntil { api.isGated }
        let cancelled = await sync.cancelQueuedComment(localID: "L2")
        XCTAssertEqual(cancelled, .cancelled)
        api.releaseGate()
        await drain.value
        XCTAssertEqual(api.commentCalls.map(\.1), ["L1"], "the cancelled reply never left")
    }

    /// Already gone from the outbox (posted): nothing to withdraw.
    func testCancellingAReplyNoLongerInTheOutboxReportsItSent() async throws {
        let (sync, _, _, _) = try make(api: FakeItems())
        let cancelled = await sync.cancelQueuedComment(localID: "gone")
        XCTAssertEqual(cancelled, .alreadySent)
    }

    // MARK: Replies queued with their files

    /// A file of the caller's, in a folder of its own.
    private func replyFile(_ name: String, _ text: String = "bytes") throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("items-sync-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(name)
        try Data(text.utf8).write(to: url)
        return url
    }

    private func queuedFile(_ url: URL, mime: String) -> QueuedMediaAttachment {
        QueuedMediaAttachment(fileURL: url, type: mime.hasPrefix("image/") ? "image" : "file",
                              name: url.lastPathComponent, contentType: mime)
    }

    /// With no connection the reply is kept, files and all, and nothing is
    /// posted; when the connection returns the files are uploaded in order
    /// and the comment is posted once, under its own id, before a reply
    /// queued after it.
    func testAReplyWithFilesWaitsThenUploadsAndPostsOnceInOrder() async throws {
        let api = FakeItems(); api.failUploads = true
        let (sync, store, _, states) = try make(api: api)
        await sync.start()
        let localID = "L-\(UUID().uuidString)"
        let photo = try replyFile("photo.png"), notes = try replyFile("notes.txt", "longer text")
        let queued = await sync.queueReply(itemID: "it_1", localID: localID, body: "Both attached",
                                           attachments: [], files: [queuedFile(photo, mime: "image/png"), queuedFile(notes, mime: "text/plain")],
                                           replaces: nil)
        XCTAssertEqual(queued, .queued)
        XCTAssertFalse(FileManager.default.fileExists(atPath: photo.path), "moved into the queue")
        try await waitUntil { try store.itemOutboxRows(itemID: "it_1").first?.attempts == 1 }
        await sync.queueComment(itemID: "it_1", localID: "\(localID)-later", body: "and a follow-up", attachments: [])
        let row = try XCTUnwrap(try store.itemOutboxRows(itemID: "it_1").first)
        XCTAssertFalse(row.isRejected, "no connection is not a refusal")
        XCTAssertEqual(row.commentBody, "Both attached")
        XCTAssertEqual(row.commentAttachmentNames, ["photo.png", "notes.txt"])
        let waiting = row.commentQueuedFiles
        XCTAssertEqual(waiting.map(\.mime), ["image/png", "text/plain"])
        XCTAssertEqual(waiting.map(\.size), [5, 11])
        XCTAssertTrue(waiting.allSatisfy { FileManager.default.fileExists(atPath: $0.fileURL.path) })
        XCTAssertTrue(api.commentCalls.isEmpty, "nothing is posted before its files are uploaded")

        api.failUploads = false
        states.yield(.running)
        try await waitUntil { try store.itemOutboxPending().isEmpty }
        XCTAssertEqual(api.commentCalls.map(\.1), [localID, "\(localID)-later"], "once each, in the order they were written")
        let sent = try XCTUnwrap(api.commentAttachments.first)
        XCTAssertEqual(sent.map(\.name), ["photo.png", "notes.txt"])
        XCTAssertEqual(sent.map(\.blobRef), ["blob-1", "blob-2"])
        XCTAssertEqual(sent.map(\.mime), ["image/png", "text/plain"])
        XCTAssertEqual(sent.map(\.size), [5, 11])
        XCTAssertTrue(waiting.allSatisfy { !FileManager.default.fileExists(atPath: $0.fileURL.path) }, "the queued copies are gone once sent")
    }

    /// A file that was uploaded before the connection dropped is named
    /// again on the next attempt, not uploaded a second time.
    func testAFileAlreadyUploadedIsNotUploadedAgain() async throws {
        let api = FakeItems()
        api.uploadErrorQueue = [nil, JournalAPIError.transport("offline")]
        let (sync, store, _, states) = try make(api: api)
        await sync.start()
        let localID = "L-\(UUID().uuidString)"
        let first = try replyFile("a.txt"), second = try replyFile("b.txt")
        await sync.queueReply(itemID: "it_1", localID: localID, body: "",
                              attachments: [], files: [queuedFile(first, mime: "text/plain"), queuedFile(second, mime: "text/plain")],
                              replaces: nil)
        try await waitUntil { try store.itemOutboxRows(itemID: "it_1").first?.attempts == 1 }
        let row = try XCTUnwrap(try store.itemOutboxRows(itemID: "it_1").first)
        XCTAssertEqual(row.commentQueuedFiles.map(\.name), ["b.txt"], "the first is uploaded and recorded")
        XCTAssertEqual(row.commentAttachmentNames, ["a.txt", "b.txt"])

        states.yield(.running)
        try await waitUntil { try store.itemOutboxPending().isEmpty }
        XCTAssertEqual(api.uploadedFiles.count, 3, "a, b (failed), b again")
        XCTAssertEqual(Set(api.uploadedFiles).count, 2)
        XCTAssertEqual(api.commentCalls.map(\.1), [localID])
        XCTAssertEqual(api.commentAttachments.first?.map(\.blobRef), ["blob-1", "blob-2"])
    }

    /// A file the journal refuses is a real failure: the reply is kept,
    /// out of the drain, with the reason, and Cancel removes it and its
    /// files.
    func testARefusedUploadKeepsTheReplyUntilItIsCancelled() async throws {
        let api = FakeItems()
        api.uploadErrorQueue = [JournalAPIError.http(status: 413, message: "too_large")]
        let (sync, store, _, _) = try make(api: api)
        await sync.start()
        let localID = "L-\(UUID().uuidString)"
        await sync.queueReply(itemID: "it_1", localID: localID, body: "see this",
                              attachments: [], files: [queuedFile(try replyFile("big.mov"), mime: "video/quicktime")], replaces: nil)
        try await waitUntil { try store.itemOutboxRows(itemID: "it_1").first?.isRejected == true }
        let row = try XCTUnwrap(try store.itemOutboxRows(itemID: "it_1").first)
        XCTAssertEqual(row.lastError, "The journal refused this reply (error 413: too_large).")
        XCTAssertTrue(api.commentCalls.isEmpty)
        let kept = try XCTUnwrap(row.commentQueuedFiles.first)
        XCTAssertTrue(FileManager.default.fileExists(atPath: kept.fileURL.path), "kept for Send now")

        let cancelled = await sync.cancelQueuedComment(localID: localID)
        XCTAssertEqual(cancelled, .cancelled)
        XCTAssertTrue(try store.itemOutboxRows(itemID: "it_1").isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: kept.fileURL.path))
    }

    /// Send now on a refused reply tries the same file again and posts it.
    func testSendNowOnARefusedUploadTriesAgain() async throws {
        let api = FakeItems()
        api.uploadErrorQueue = [JournalAPIError.http(status: 413, message: "too_large")]
        let (sync, store, _, _) = try make(api: api)
        await sync.start()
        let localID = "L-\(UUID().uuidString)"
        await sync.queueReply(itemID: "it_1", localID: localID, body: "",
                              attachments: [], files: [queuedFile(try replyFile("clip.mov"), mime: "video/quicktime")], replaces: nil)
        try await waitUntil { try store.itemOutboxRows(itemID: "it_1").first?.isRejected == true }
        await sync.retryComments(itemID: "it_1")
        try await waitUntil { try store.itemOutboxRows(itemID: "it_1").isEmpty }
        XCTAssertEqual(api.commentCalls.map(\.1), [localID])
        XCTAssertEqual(api.commentAttachments.first?.map(\.name), ["clip.mov"])
    }

    /// While its files are still uploading nothing of the reply has been
    /// posted, so Cancel withdraws it and it is never posted.
    func testCancelWhileAFileUploadsWithdrawsTheReply() async throws {
        let api = FakeItems(); api.blockNextUpload = true
        let (sync, store, _, _) = try make(api: api)
        await sync.start()
        let localID = "L-\(UUID().uuidString)"
        await sync.queueReply(itemID: "it_1", localID: localID, body: "never mind",
                              attachments: [], files: [queuedFile(try replyFile("a.txt"), mime: "text/plain")], replaces: nil)
        try await waitUntil { api.isUploadGated }
        let cancelled = await sync.cancelQueuedComment(localID: localID)
        XCTAssertEqual(cancelled, .cancelled)
        api.releaseUploadGate()
        await sync.drainOutbox()
        XCTAssertTrue(api.commentCalls.isEmpty)
        XCTAssertTrue(try store.itemOutboxRows(itemID: "it_1").isEmpty)
    }

    /// A queued file that has gone from the device can't be sent later
    /// either: the reply is kept as not sent, with the reason.
    func testAMissingQueuedFileIsReportedNotRetriedForEver() async throws {
        let api = FakeItems(); api.failUploads = true
        let (sync, store, _, states) = try make(api: api)
        await sync.start()
        let localID = "L-\(UUID().uuidString)"
        await sync.queueReply(itemID: "it_1", localID: localID, body: "",
                              attachments: [], files: [queuedFile(try replyFile("gone.txt"), mime: "text/plain")], replaces: nil)
        try await waitUntil { try store.itemOutboxRows(itemID: "it_1").first?.attempts == 1 }
        let file = try XCTUnwrap(try store.itemOutboxRows(itemID: "it_1").first?.commentQueuedFiles.first)
        try FileManager.default.removeItem(at: file.fileURL)
        api.failUploads = false
        states.yield(.running)
        try await waitUntil { try store.itemOutboxRows(itemID: "it_1").first?.isRejected == true }
        XCTAssertEqual(try store.itemOutboxRows(itemID: "it_1").first?.lastError, "Not sent: gone.txt is no longer on this device.")
        XCTAssertTrue(api.commentCalls.isEmpty)
    }

    func testQueueReplyAfterStopLeavesTheFilesWhereTheyWere() async throws {
        let (sync, store, _, _) = try make(api: FakeItems())
        await sync.start()
        await sync.stop()
        let file = try replyFile("a.txt")
        let queued = await sync.queueReply(itemID: "it_1", localID: "L-\(UUID().uuidString)", body: "hi", attachments: [],
                                           files: [queuedFile(file, mime: "text/plain")], replaces: nil)
        XCTAssertEqual(queued, .notQueued)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertTrue(try store.itemOutboxRows(itemID: "it_1").isEmpty)
    }

    /// Uploaded attachments first, then the files, at most twenty of both
    /// to a comment; the text rides on the first only.
    func testReplyPartsSplitUploadedAttachmentsAndFilesTogether() {
        let uploaded = (1...15).map { TrackerAttachment(blobRef: "b\($0)", mime: "text/plain", name: "u\($0)", size: 1) }
        let files = (1...10).map { QueuedReplyFile(file: "f\($0)", mime: "text/plain", name: "f\($0)", size: 1) }
        let parts = ItemsSync.replyParts(localID: "L", body: "hi", attachments: uploaded, files: files, action: nil, replyTo: nil)
        XCTAssertEqual(parts.map { $0.localID }, ["L", "L-002"])
        XCTAssertEqual(parts.map { $0.body }, ["hi", ""])
        XCTAssertEqual(parts.map { $0.attachments.count }, [15, 0])
        XCTAssertEqual(parts.map { $0.files.map(\.name) }, [["f1", "f2", "f3", "f4", "f5"], ["f6", "f7", "f8", "f9", "f10"]])
        let one = ItemsSync.replyParts(localID: "L", body: "hi", attachments: [], files: Array(files.prefix(3)), action: nil, replyTo: nil)
        XCTAssertEqual(one.count, 1)
        XCTAssertEqual(one.first?.files.count, 3)
    }

    /// Signing out clears the outbox, and the files its replies still held.
    func testWipingTheOutboxRemovesQueuedReplyFiles() async throws {
        let api = FakeItems(); api.failUploads = true
        let (sync, store, _, _) = try make(api: api)
        await sync.start()
        await sync.queueReply(itemID: "it_1", localID: "L-\(UUID().uuidString)", body: "",
                              attachments: [], files: [queuedFile(try replyFile("a.txt"), mime: "text/plain")], replaces: nil)
        try await waitUntil { try store.itemOutboxRows(itemID: "it_1").first?.attempts == 1 }
        let file = try XCTUnwrap(try store.itemOutboxRows(itemID: "it_1").first?.commentQueuedFiles.first)
        await sync.stop()
        try store.wipeOutbox()
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.fileURL.path))
    }

    private func waitUntilAsync(_ cond: () async -> Bool, timeout: TimeInterval = 5) async throws {
        struct TimeoutError: Error, CustomStringConvertible { var description: String { "waitUntilAsync timed out" } }
        let start = Date()
        while !(await cond()) {
            if Date().timeIntervalSince(start) > timeout { throw TimeoutError() }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    private func waitUntil(_ cond: @escaping () throws -> Bool, timeout: TimeInterval = 2) async throws {
        struct TimeoutError: Error, CustomStringConvertible { var description: String { "waitUntil timed out" } }
        let start = Date()
        while !(try cond()) {
            if Date().timeIntervalSince(start) > timeout { throw TimeoutError() }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }
}

private final class HeardRefreshes: @unchecked Sendable {
    private let lock = NSLock()
    private var heard: [(ItemsScope, ItemsRefreshOutcome)] = []
    func add(_ scope: ItemsScope, _ outcome: ItemsRefreshOutcome) { lock.withLock { heard.append((scope, outcome)) } }
    var all: [(ItemsScope, ItemsRefreshOutcome)] { lock.withLock { heard } }
}

final class ItemsSyncPoolTests: ItemsSyncTests {
    override class var writerKind: StoreWriterKind { .pool }
}
