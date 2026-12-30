import XCTest
import MatronModels
import MatronJournal
@testable import MatronViewModels

@MainActor
final class ItemDetailViewModelTests: XCTestCase {
    private final class Store: ItemsStoreReading, @unchecked Sendable {
        var itemCont: AsyncStream<TrackerItem?>.Continuation?; var commentsCont: AsyncStream<[TrackerComment]>.Continuation?
        var outboxCont: AsyncStream<[ItemOutboxRecord]>.Continuation?
        /// What the synchronous read returns — the "store after the refetch".
        var storedComments: [TrackerComment] = []
        func comments(itemID: String) throws -> [TrackerComment] { storedComments }
        /// What the synchronous item / outbox reads return — the store as
        /// it is, ahead of whatever the streams have delivered so far.
        var storedItem: TrackerItem?
        var storedOutbox: [ItemOutboxRecord] = []
        func item(id: String) throws -> TrackerItem? { storedItem }
        func itemOutboxRows(itemID: String) throws -> [ItemOutboxRecord] { storedOutbox }
        func itemSectionsStream(scope: ItemsScope) -> AsyncStream<ItemsIndexSections> { AsyncStream { _ in } }
        func itemStream(id: String) -> AsyncStream<TrackerItem?> { AsyncStream { self.itemCont = $0 } }
        var commentsStreams = 0
        func commentsStream(itemID: String) -> AsyncStream<[TrackerComment]> { commentsStreams += 1; return AsyncStream { self.commentsCont = $0 } }
        func itemOutboxStream(itemID: String) -> AsyncStream<[ItemOutboxRecord]> { AsyncStream { self.outboxCont = $0; $0.yield([]) } }
        func itemOutboxCreatesStream() -> AsyncStream<[ItemOutboxRecord]> { AsyncStream { _ in } }
    }
    // Main-actor fakes: the view model calls them from the main actor, and
    // as plain classes their async methods ran on the global executor,
    // mutating these arrays while the test read them (a signal 11 on CI).
    @MainActor private final class Sync: ItemsSyncing {
        var comments: [(String, String, [TrackerAttachment])] = []; var refetched: [String] = []
        /// When set, `refreshItem` suspends until `releaseRefresh()`.
        var holdRefresh = false
        private var refreshGate: CheckedContinuation<Void, Never>?
        var isHeld: Bool { refreshGate != nil }
        func releaseRefresh() { let c = refreshGate; refreshGate = nil; c?.resume() }
        func refresh(scope: ItemsScope) async -> ItemsRefreshOutcome { .succeeded }
        func refreshItem(id: String) async {
            if holdRefresh { holdRefresh = false; await withCheckedContinuation { refreshGate = $0 } }
            refetched.append(id)
        }
        /// How many of the next reads fail.
        var failingReads = 0
        func refreshItemSucceeded(id: String) async -> Bool {
            await refreshItem(id: id)
            guard failingReads > 0 else { return true }
            failingReads -= 1
            return false
        }
        /// The `action` each enqueued comment carried, in order.
        var actions: [String?] = []
        /// The `replyTo` each enqueued comment carried, in order.
        var replyTos: [String?] = []
        /// Runs inside `enqueueComment` with the row's localID — lets a
        /// test put the queued row into the store the way `ItemsSync` does.
        var onEnqueue: ((String) -> Void)?
        /// When set, the next `enqueueComment` suspends until `releaseEnqueue()`.
        var holdEnqueue = false
        private var enqueueGate: CheckedContinuation<Void, Never>?
        var isEnqueueHeld: Bool { enqueueGate != nil }
        func releaseEnqueue() { let c = enqueueGate; enqueueGate = nil; c?.resume() }
        func enqueueComment(itemID: String, localID: String, body: String, attachments: [TrackerAttachment], action: String?, replyTo: String?) async {
            comments.append((itemID, body, attachments)); actions.append(action); replyTos.append(replyTo)
            onEnqueue?(localID)
            if holdEnqueue { holdEnqueue = false; await withCheckedContinuation { enqueueGate = $0 } }
        }
        /// What `sendTap` answers, after recording the tap as an enqueue.
        var tapOutcome: ItemTapOutcome = .queued
        func sendTap(itemID: String, localID: String, label: String, replyTo: String?) async -> ItemTapOutcome {
            await enqueueComment(itemID: itemID, localID: localID, body: label, attachments: [], action: label, replyTo: replyTo)
            return tapOutcome
        }
        /// Queued-only: records the row like `enqueueComment` but, like the
        /// real `ItemsSync`, never waits on delivery (the enqueue gate
        /// models a drain in flight, which this must not block on).
        var queueFails = false
        func queueComment(itemID: String, localID: String, body: String, attachments: [TrackerAttachment]) async -> Bool {
            if queueFails { return false }
            comments.append((itemID, body, attachments)); actions.append(nil); replyTos.append(nil)
            onEnqueue?(localID)
            return true
        }
        /// What `queueReply` answers. `.unavailable`, the default, is a
        /// sync that keeps no files: the upload-first tests are unchanged.
        var replyQueueResult: ReplyQueueResult = .unavailable
        /// The replies handed to `queueReply`, in order.
        var queuedReplies: [(localID: String, body: String, attachments: [TrackerAttachment], files: [QueuedMediaAttachment], replaces: String?)] = []
        func queueReply(itemID: String, localID: String, body: String, attachments: [TrackerAttachment],
                        files: [QueuedMediaAttachment], replaces: String?) async -> ReplyQueueResult {
            guard replyQueueResult == .queued else { return replyQueueResult }
            queuedReplies.append((localID, body, attachments, files, replaces))
            onEnqueue?(localID)
            return .queued
        }
        func enqueueCreate(localID: String, _ new: NewItem) async -> Bool { true }
        func supportedStream() async -> AsyncStream<Bool> { AsyncStream { $0.yield(true) } }
        /// The items Send now asked to retry, in order.
        var retried: [String] = []
        func retryComments(itemID: String) async { retried.append(itemID) }
        /// What Cancel answers; `onCancel` lets a test change the store as
        /// the real outbox would.
        var cancelResult: OutboxCancelResult = .failed
        var onCancel: ((String) -> Void)?
        func cancelQueuedComment(localID: String) async -> OutboxCancelResult { onCancel?(localID); return cancelResult }
    }
    @MainActor private final class API: ItemsProviding {
        var uploads: [String] = []; var closes: [(ItemResolution, String?)] = []
        var failUpload = false
        /// When set, the next `uploadMedia` suspends until `releaseUpload()`.
        var holdUpload = false
        private var uploadGate: CheckedContinuation<Void, Never>?
        var isUploadHeld: Bool { uploadGate != nil }
        func releaseUpload() { let c = uploadGate; uploadGate = nil; c?.resume() }
        func uploadMedia(_ data: Data, contentType: String) async throws -> String {
            if holdUpload { holdUpload = false; await withCheckedContinuation { uploadGate = $0 } }
            if failUpload { throw JournalAPIError.transport("upload failed") }
            uploads.append(contentType); return "blob-\(uploads.count)"
        }
        /// Staged files: (name, size on disk) as streamed from the tray's copy.
        var fileUploads: [(String, Int)] = []
        func uploadMedia(fileAt url: URL, contentType: String) async throws -> String {
            let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? -1
            fileUploads.append((url.lastPathComponent, size))
            return try await uploadMedia(Data(), contentType: contentType)
        }
        func closeItem(id: String, resolution: ItemResolution, comment: String?) async throws -> TrackerItem { closes.append((resolution, comment)); return TrackerItem(id: id, num: 1, kind: .task, state: .closed, title: "", originConvoID: "c1") }
        func reopenItem(id: String, comment: String?) async throws -> TrackerItem { return TrackerItem(id: id, num: 1, kind: .task, title: "", originConvoID: "c1") }
        func listItems(_ query: ItemsListQuery) async throws -> ItemsPage { fatalError() }
        func item(id: String) async throws -> (item: TrackerItem, comments: [TrackerComment]) { fatalError() }
        func createItem(_ new: NewItem, idempotencyKey: String?) async throws -> TrackerItem { fatalError() }
        func updateItem(id: String, _ patch: ItemPatch) async throws -> TrackerItem { fatalError() }
        func commentItem(id: String, body: String, attachments: [TrackerAttachment], action: String?, replyTo: String?, idempotencyKey: String?) async throws -> (item: TrackerItem, comment: TrackerComment?) { fatalError() }
        func rankItem(id: String, _ change: ItemRankChange) async throws -> TrackerItem { fatalError() }
    }

    // MARK: Read state

    private final class SentOps: @unchecked Sendable {
        private let lock = NSLock(); private var ops: [ClientOp] = []
        func append(_ op: ClientOp) { lock.lock(); ops.append(op); lock.unlock() }
        var all: [ClientOp] { lock.lock(); defer { lock.unlock() }; return ops }
    }

    /// Spec 2026-09-30: an item open on screen counts as seen through its
    /// newest rendered comment, and each newer comment is reported as it
    /// arrives. Covered (a Mac push) or closed, nothing more is reported.
    func testAnItemOnScreenReportsItemSeenThroughItsNewestComment() async throws {
        let sent = SentOps()
        let seen = SeenTracker { sent.append($0) }
        let store = Store()
        let vm = ItemDetailViewModel(itemID: "it_1", store: store, api: API(), sync: Sync(), seen: seen)
        vm.start()
        vm.setOnScreen(true)
        try await waitUntil { store.itemCont != nil && store.commentsCont != nil }
        XCTAssertTrue(sent.all.isEmpty, "nothing until the item itself has loaded")
        store.itemCont?.yield(TrackerItem(id: "it_1", num: 1, kind: .question, title: "Q", originConvoID: "c1"))
        try await waitUntil { sent.all.count == 1 }
        XCTAssertEqual(sent.all, [.itemSeen(itemID: "it_1", throughCommentAt: 0)])

        let t1 = Date(timeIntervalSince1970: 1_700_000_000)
        let t2 = Date(timeIntervalSince1970: 1_700_000_060)
        store.commentsCont?.yield([
            TrackerComment(id: "ic_2", itemID: "it_1", author: .user, body: "b", createdAt: t2),
            TrackerComment(id: "ic_1", itemID: "it_1", author: .user, body: "a", createdAt: t1),
        ])
        try await waitUntil { sent.all.count == 2 }
        XCTAssertEqual(sent.all.last, .itemSeen(itemID: "it_1", throughCommentAt: 1_700_000_060_000))

        vm.setOnScreen(false)
        store.commentsCont?.yield([TrackerComment(id: "ic_3", itemID: "it_1", author: .user, body: "c",
                                                  createdAt: t2.addingTimeInterval(60))])
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(sent.all.count, 2, "a covered item reports nothing new")
        vm.stop()
    }

    /// Bugbot (PR 279): a Mac width-crossing remount shows the same view
    /// model from a new host, and the old host's disappear can land after
    /// the new host's appear. The item must stay on screen.
    func testAnOldHostLeavingAfterTheNewOneAppearsKeepsTheItemOnScreen() async throws {
        let sent = SentOps()
        let seen = SeenTracker { sent.append($0) }
        let store = Store()
        let vm = ItemDetailViewModel(itemID: "it_1", store: store, api: API(), sync: Sync(), seen: seen)
        vm.start()
        let old = UUID(), new = UUID()
        vm.setOnScreen(true, host: old)
        vm.setOnScreen(true, host: new)
        vm.setOnScreen(false, host: old)
        try await waitUntil { store.itemCont != nil && store.commentsCont != nil }
        store.itemCont?.yield(TrackerItem(id: "it_1", num: 1, kind: .question, title: "Q", originConvoID: "c1"))
        try await waitUntil { sent.all.count == 1 }
        store.commentsCont?.yield([TrackerComment(id: "ic_1", itemID: "it_1", author: .user, body: "a",
                                                  createdAt: Date(timeIntervalSince1970: 1_700_000_000))])
        try await waitUntil { sent.all.count == 2 }
        XCTAssertEqual(sent.all.last, .itemSeen(itemID: "it_1", throughCommentAt: 1_700_000_000_000))
        vm.stop()
    }

    func testLoadedCommentCountIsSetFromTheStoreOnceTheOpeningRefetchCompletes() async throws {
        let sync = Sync(); let store = Store()
        // The refetch has landed in the store but its stream delivery is
        // still in flight: the count must not run ahead of the thread.
        store.storedComments = [TrackerComment(id: "ic_1", itemID: "it_1", author: .user, body: "x")]
        let vm = ItemDetailViewModel(itemID: "it_1", store: store, api: API(), sync: sync)
        XCTAssertNil(vm.loadedCommentCount)
        vm.start()
        try await waitUntil { vm.loadedCommentCount != nil }
        XCTAssertEqual(sync.refetched, ["it_1"])
        XCTAssertEqual(vm.comments.map(\.id), ["ic_1"], "comments are read from the store before the count is set")
        XCTAssertEqual(vm.loadedCommentCount, 1)
        // Restarting re-arms the gate until the new refetch lands.
        vm.stop()
        vm.start()
        try await waitUntil { sync.refetched.count == 2 && vm.loadedCommentCount == 1 }
    }

    /// A read that fails as the item opens is tried again until one works;
    /// the thread used to stay as it was until the item changed.
    func testAFailedOpeningReadIsTriedAgainUntilItArrives() async throws {
        let sync = Sync(); let store = Store()
        sync.failingReads = 2
        let vm = ItemDetailViewModel(itemID: "it_1", store: store, api: API(), sync: sync)
        vm.openingReadRetryDelays = [.milliseconds(10), .milliseconds(10), .milliseconds(10), .milliseconds(10)]
        vm.start()
        try await waitUntil { sync.refetched.count == 3 }
        XCTAssertNotNil(vm.loadedCommentCount, "the page does not wait for the new tries")
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(sync.refetched.count, 3, "nothing more is asked for once the thread is here")
        vm.stop()
    }

    /// The thread that arrives after a failed opening read is the history,
    /// not a new reply, even when another read brings it before the next
    /// try: it counts as loaded, so the page stays where the reader is.
    func testAThreadThatArrivesAfterAFailedOpeningReadCountsAsLoaded() async throws {
        let sync = Sync(); let store = Store()
        let vm = ItemDetailViewModel(itemID: "it_1", store: store, api: API(), sync: sync)
        // Also when every new try has failed.
        sync.failingReads = 2
        vm.openingReadRetryDelays = [.milliseconds(10)]
        vm.start()
        // The failed read took the subscription again.
        try await waitUntil { sync.refetched.count == 2 && vm.loadedCommentCount == 0 && store.commentsStreams == 2 }
        try? await Task.sleep(nanoseconds: 50_000_000)
        let thread = [TrackerComment(id: "ic_1", itemID: "it_1", author: .user, body: "x"),
                      TrackerComment(id: "ic_2", itemID: "it_1", author: .agent, body: "y")]
        store.storedComments = thread
        store.commentsCont?.yield(thread)
        try await waitUntil { vm.comments.count == 2 }
        XCTAssertEqual(vm.loadedCommentCount, 2)

        // From here on a new comment is a new reply again.
        store.commentsCont?.yield(thread + [TrackerComment(id: "ic_3", itemID: "it_1", author: .agent, body: "z")])
        try await waitUntil { vm.comments.count == 3 }
        XCTAssertEqual(vm.loadedCommentCount, 2)
        vm.stop()
    }

    func testClosingTheItemEndsTheNewTries() async throws {
        let sync = Sync(); let store = Store()
        sync.failingReads = 100
        let vm = ItemDetailViewModel(itemID: "it_1", store: store, api: API(), sync: sync)
        vm.openingReadRetryDelays = Array(repeating: .milliseconds(50), count: 4)
        vm.start()
        try await waitUntil { vm.loadedCommentCount != nil }
        vm.stop()
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(sync.refetched.count, 1)
    }

    /// Bugbot (PR #198, round 4): the comments subscription taken at
    /// `start()` may still hold a pre-refetch snapshot when the refetch
    /// completes; it is dropped and re-taken, so that snapshot can never
    /// overwrite the loaded thread.
    func testStaleSubscriptionCannotOverwriteTheLoadedThread() async throws {
        let sync = Sync(); let store = Store()
        store.storedComments = [TrackerComment(id: "ic_1", itemID: "it_1", author: .user, body: "x"),
                                TrackerComment(id: "ic_2", itemID: "it_1", author: .agent, body: "y")]
        let vm = ItemDetailViewModel(itemID: "it_1", store: store, api: API(), sync: sync)
        sync.holdRefresh = true
        vm.start()
        try await waitUntil { store.commentsCont != nil && sync.isHeld }
        let stale = store.commentsCont!                      // the subscription taken at start()
        store.commentsCont = nil
        sync.releaseRefresh()
        try await waitUntil { vm.loadedCommentCount == 2 }
        try await waitUntil { store.commentsCont != nil }   // the fresh subscription
        stale.yield([])                                      // the old one's late, empty snapshot
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(vm.comments.map(\.id), ["ic_1", "ic_2"], "the stale subscription must be ignored")
        store.commentsCont?.yield(store.storedComments + [TrackerComment(id: "ic_3", itemID: "it_1", author: .user, body: "z")])
        try await waitUntil { vm.comments.count == 3 }
    }

    /// A file on disk to stage, as a picker/paste/drop would hand over.
    private func makeFile(_ name: String, bytes: [UInt8] = [1]) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("item-vm-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(name)
        try Data(bytes).write(to: url)
        return url
    }

    func testSubmitUploadsThenEnqueuesAndClearsDraft() async throws {
        let api = API(); let sync = Sync()
        let vm = ItemDetailViewModel(itemID: "it_1", store: Store(), api: api, sync: sync)
        vm.draft = " use A "
        await vm.attachFiles([try makeFile("s.png")])
        await vm.submitComment()
        XCTAssertEqual(api.uploads, ["image/png"])
        XCTAssertEqual(api.fileUploads.map(\.0), ["s.png"], "Uploaded from the staged file, not read into memory")
        XCTAssertEqual(sync.comments.first?.2.first?.size, 1)
        XCTAssertEqual(sync.comments.first?.1, "use A")
        XCTAssertEqual(sync.comments.first?.2.first?.blobRef, "blob-1")
        XCTAssertEqual(vm.draft, "")
        await vm.submitComment()
        XCTAssertEqual(sync.comments.count, 1, "empty draft + no attachments is a no-op")
    }

    /// Dropping, pasting or picking a file stages it — nothing uploads, no
    /// comment is queued, and the half-written reply is left alone (a dropped image posted on its own at once).
    func testAttachingStagesWithoutSending() async throws {
        let api = API(); let sync = Sync()
        let vm = ItemDetailViewModel(itemID: "it_1", store: Store(), api: api, sync: sync)
        vm.draft = "still composing"
        let source = try makeFile("shot.png", bytes: [9, 9, 9])
        await vm.attachFiles([source])
        XCTAssertEqual(vm.stagedAttachments.map(\.filename), ["shot.png"])
        XCTAssertEqual(vm.stagedAttachments.first?.mimeType, "image/png")
        XCTAssertEqual(vm.stagedAttachments.first?.sizeBytes, 3)
        XCTAssertNotEqual(vm.stagedAttachments.first?.url, source, "the tray holds OUR copy, not the caller's URL")
        XCTAssertTrue(api.uploads.isEmpty)
        XCTAssertTrue(sync.comments.isEmpty)
        XCTAssertEqual(vm.draft, "still composing")
        XCTAssertTrue(vm.canSubmit)
    }

    /// Send: the text and every staged attachment leave as ONE comment, in
    /// the order they were staged; the tray empties and its copies go.
    func testSendIsOneCommentCarryingTextAndEveryStagedAttachment() async throws {
        let api = API(); let sync = Sync()
        let vm = ItemDetailViewModel(itemID: "it_1", store: Store(), api: api, sync: sync)
        await vm.attachFiles([try makeFile("a.png"), try makeFile("b.pdf", bytes: [1, 2])])
        vm.draft = "Here are both"
        let copies = vm.stagedAttachments.map(\.url)
        await vm.submitComment()
        XCTAssertEqual(sync.comments.count, 1)
        XCTAssertEqual(sync.comments.first?.1, "Here are both")
        XCTAssertEqual(sync.comments.first?.2.map(\.name), ["a.png", "b.pdf"])
        XCTAssertEqual(sync.comments.first?.2.map(\.mime), ["image/png", "application/pdf"])
        XCTAssertEqual(sync.comments.first?.2.map(\.size), [1, 2])
        XCTAssertEqual(sync.comments.first?.2.map(\.blobRef), ["blob-1", "blob-2"])
        XCTAssertEqual(vm.draft, "")
        XCTAssertTrue(vm.stagedAttachments.isEmpty)
        XCTAssertFalse(vm.canSubmit)
        for url in copies { XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "sent copies are deleted") }
    }

    /// An attachment on its own is a reply, as in chat.
    func testAttachmentOnlySendHasAnEmptyBody() async throws {
        let api = API(); let sync = Sync()
        let vm = ItemDetailViewModel(itemID: "it_1", store: Store(), api: api, sync: sync)
        await vm.attachFiles([try makeFile("s.png")])
        XCTAssertTrue(vm.canSubmit)
        await vm.submitComment()
        XCTAssertEqual(sync.comments.count, 1)
        XCTAssertEqual(sync.comments.first?.1, "")
        XCTAssertEqual(sync.comments.first?.2.count, 1)
    }

    /// A file staged while the send's uploads are in flight is not part of
    /// that send: it stays in the tray for the next reply.
    func testAttachmentStagedDuringASendStaysForTheNextReply() async throws {
        let api = API(); let sync = Sync()
        let vm = ItemDetailViewModel(itemID: "it_1", store: Store(), api: api, sync: sync)
        await vm.attachFiles([try makeFile("first.png")])
        vm.draft = "one"
        api.holdUpload = true
        let send = Task { await vm.submitComment() }
        try await waitUntil { api.isUploadHeld }
        await vm.attachFiles([try makeFile("second.png")])
        api.releaseUpload()
        await send.value
        XCTAssertEqual(sync.comments.first?.2.map(\.name), ["first.png"])
        XCTAssertEqual(vm.stagedAttachments.map(\.filename), ["second.png"])
    }

    /// The Mac reply field stays editable while a send uploads: text
    /// typed then is the next reply. A successful send must not wipe it,
    /// and a failed one must not overwrite it with the old text.
    func testTextTypedDuringASendIsNeverWiped() async throws {
        let api = API(); let sync = Sync()
        let vm = ItemDetailViewModel(itemID: "it_1", store: Store(), api: api, sync: sync)
        await vm.attachFiles([try makeFile("a.png")])
        vm.draft = "first"
        api.holdUpload = true
        let send = Task { await vm.submitComment() }
        try await waitUntil { api.isUploadHeld }
        XCTAssertEqual(vm.draft, "", "the field clears at the tap")
        XCTAssertTrue(vm.stagedAttachments.isEmpty, "the tray clears at the tap")
        vm.draft = "second"
        api.releaseUpload()
        await send.value
        XCTAssertEqual(sync.comments.first?.1, "first")
        XCTAssertEqual(vm.draft, "second")

        await vm.attachFiles([try makeFile("b.png")])
        api.failUpload = true
        api.holdUpload = true
        let failing = Task { await vm.submitComment() }
        try await waitUntil { api.isUploadHeld }
        vm.draft = "third"
        api.releaseUpload()
        await failing.value
        XCTAssertNotNil(vm.error)
        XCTAssertEqual(vm.draft, "third", "a failed send's restore must not overwrite newer text")
        XCTAssertEqual(vm.stagedAttachments.map(\.filename), ["b.png"], "the unsent attachment is back in the tray")
    }

    /// Bugbot, PR #274: Send clears the field at the tap, so while the
    /// uploads run the reply must still be visible — as a sending row in
    /// the thread (text + attachment count) until the outbox row replaces
    /// it; a failed upload takes the row away and puts the reply back.
    func testTheReplyShowsAsSendingWhileItUploads() async throws {
        let api = API(); let sync = Sync()
        let vm = ItemDetailViewModel(itemID: "it_1", store: Store(), api: api, sync: sync)
        await vm.attachFiles([try makeFile("a.png"), try makeFile("b.png")])
        vm.draft = "Here you go"
        XCTAssertNil(vm.sendingReplies.last)
        api.holdUpload = true
        let send = Task { await vm.submitComment() }
        try await waitUntil { api.isUploadHeld }
        XCTAssertEqual(vm.sendingReplies.last?.body, "Here you go")
        XCTAssertEqual(vm.sendingReplies.last?.attachmentCount, 2)
        api.releaseUpload()
        await send.value
        XCTAssertNil(vm.sendingReplies.last, "the outbox row takes over once enqueued")
        XCTAssertEqual(sync.comments.count, 1)

        await vm.attachFiles([try makeFile("c.png")])
        vm.draft = "again"
        api.failUpload = true
        api.holdUpload = true
        let failing = Task { await vm.submitComment() }
        try await waitUntil { api.isUploadHeld }
        XCTAssertEqual(vm.sendingReplies.last?.body, "again")
        api.releaseUpload()
        await failing.value
        XCTAssertNil(vm.sendingReplies.last)
        XCTAssertEqual(vm.draft, "again")
        XCTAssertEqual(vm.stagedAttachments.map(\.filename), ["c.png"])
    }

    /// Bugbot, PR #274 (round 2): the sending row must go the moment the
    /// reply is durably in the outbox — not after the drain posts it. The
    /// drain deletes the outbox row and stores the posted comment (server
    /// id) in one transaction, so a row still shown by then duplicates the
    /// comment. The fake's enqueue gate stands in for a drain in flight.
    func testTheSendingRowGoesOnceTheReplyIsQueued_notAfterItPosts() async throws {
        let api = API(); let sync = Sync()
        let vm = ItemDetailViewModel(itemID: "it_1", store: Store(), api: api, sync: sync)
        vm.draft = "posted fast"
        sync.holdEnqueue = true
        let send = Task { await vm.submitComment() }
        try await waitUntil { sync.comments.count == 1 }
        // Let the send reach its next step if it isn't blocked on delivery.
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertNil(vm.sendingReplies.last, "queued is enough: the outbox row (or the posted comment) shows the reply")
        sync.releaseEnqueue()
        await send.value
        XCTAssertNil(vm.sendingReplies.last)
    }

    private func outboxRow(_ localID: String) -> ItemOutboxRecord {
        ItemOutboxRecord(localID: localID, itemID: "it_1", op: "comment", payloadJSON: "{\"body\":\"x\",\"attachments\":[]}",
                         createdAt: 0, attempts: 0, lastError: nil)
    }

    /// Bugbot, PR #274 (round 3): queued is durable, but the thread shows
    /// the outbox only via its stream. The sending row stays until the
    /// stream delivers the row — a stale pre-insert snapshot must not make
    /// the reply vanish in between.
    func testTheSendingRowStaysUntilTheOutboxStreamShowsTheRow() async throws {
        let sync = Sync(); let store = Store()
        sync.onEnqueue = { store.storedOutbox = [self.outboxRow($0)] }
        let vm = ItemDetailViewModel(itemID: "it_1", store: store, api: API(), sync: sync)
        vm.start()
        try await waitUntil { store.outboxCont != nil }
        vm.draft = "keep me visible"
        await vm.submitComment()
        let localID = try XCTUnwrap(store.storedOutbox.first?.localID)
        XCTAssertEqual(vm.sendingReplies.last?.localID, localID, "queued, but the thread can't show it yet")
        store.outboxCont?.yield([])                      // stale, from before the insert
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertNotNil(vm.sendingReplies.last, "a stale snapshot must not make the reply vanish")
        store.outboxCont?.yield(store.storedOutbox)      // the row arrives
        try await waitUntil { vm.pendingComments.map(\.localID) == [localID] }
        XCTAssertNil(vm.sendingReplies.last, "the outbox row now shows the reply")
        vm.stop()
    }

    /// The drain can post before the stream ever shows the row (the row's
    /// delete and the comment's insert are one transaction). Once the
    /// store has neither the row nor needs it, the thread shows the posted
    /// comment and the sending row goes — at the same moment.
    func testTheSendingRowHandsOverToThePostedComment() async throws {
        let sync = Sync(); let store = Store()
        sync.onEnqueue = { store.storedOutbox = [self.outboxRow($0)] }
        let vm = ItemDetailViewModel(itemID: "it_1", store: store, api: API(), sync: sync)
        vm.start()
        try await waitUntil { store.outboxCont != nil && sync.refetched == ["it_1"] }
        vm.draft = "posted fast"
        await vm.submitComment()
        XCTAssertNotNil(vm.sendingReplies.last)
        // The drain posts: row deleted, comment stored, in one go.
        store.storedOutbox = []
        store.storedComments = [TrackerComment(id: "ic_srv", itemID: "it_1", author: .user, body: "posted fast")]
        store.outboxCont?.yield([])
        try await waitUntil { vm.sendingReplies.isEmpty }
        XCTAssertEqual(vm.comments.map(\.id), ["ic_srv"], "the posted comment is on screen as the row goes")
        vm.stop()
    }

    /// Bugbot, PR #274 (round 4): a second reply can start while the
    /// first is queued but not yet on screen. Each shows its own sending
    /// row, and each is settled by its OWN id — the first's row arriving
    /// must not clear the second mid-upload, nor the second hide the first.
    func testTwoRepliesInFlightEachKeepTheirOwnRow() async throws {
        let api = API(); let sync = Sync(); let store = Store()
        sync.onEnqueue = { store.storedOutbox.append(self.outboxRow($0)) }
        let vm = ItemDetailViewModel(itemID: "it_1", store: store, api: api, sync: sync)
        vm.start()
        try await waitUntil { store.outboxCont != nil }
        vm.draft = "first"
        await vm.submitComment()
        let firstID = try XCTUnwrap(store.storedOutbox.first?.localID)
        XCTAssertEqual(vm.sendingReplies.map(\.body), ["first"])

        await vm.attachFiles([try makeFile("b.png")])
        vm.draft = "second"
        api.holdUpload = true
        let second = Task { await vm.submitComment() }
        try await waitUntil { api.isUploadHeld }
        XCTAssertEqual(vm.sendingReplies.map(\.body), ["first", "second"], "the second must not hide the first")

        store.outboxCont?.yield(store.storedOutbox)       // the FIRST row arrives
        try await waitUntil { vm.pendingComments.map(\.localID) == [firstID] }
        XCTAssertEqual(vm.sendingReplies.map(\.body), ["second"], "only the first hands over; the second is still uploading")

        api.releaseUpload()
        await second.value
        XCTAssertEqual(vm.sendingReplies.map(\.body), ["second"], "queued, stream not caught up")
        store.outboxCont?.yield(store.storedOutbox)
        try await waitUntil { vm.sendingReplies.isEmpty }
        vm.stop()
    }

    func testStopClearsTheSendingRow() async throws {
        let sync = Sync(); let store = Store()
        sync.onEnqueue = { store.storedOutbox = [self.outboxRow($0)] }
        let vm = ItemDetailViewModel(itemID: "it_1", store: store, api: API(), sync: sync)
        vm.draft = "x"
        await vm.submitComment()
        XCTAssertNotNil(vm.sendingReplies.last)
        vm.stop()
        XCTAssertNil(vm.sendingReplies.last)
    }

    /// Bugbot, PR #274 (round 3): if nothing could be queued, the
    /// attachments come back too — their staged copies still on disk.
    func testAQueueFailureRestoresTheTray() async throws {
        let sync = Sync(); sync.queueFails = true
        let vm = ItemDetailViewModel(itemID: "it_1", store: Store(), api: API(), sync: sync)
        await vm.attachFiles([try makeFile("keep.png")])
        let staged = vm.stagedAttachments
        vm.draft = "with a picture"
        await vm.submitComment()
        XCTAssertEqual(vm.stagedAttachments, staged)
        XCTAssertTrue(FileManager.default.fileExists(atPath: staged[0].url.path))
        XCTAssertEqual(vm.draft, "with a picture")
        XCTAssertNotNil(vm.error)
    }

    /// Nothing queued (sync stopped / local write failed): the words come
    /// back to the composer with an error rather than vanishing.
    func testAReplyThatCouldNotBeQueuedComesBack() async {
        let sync = Sync(); sync.queueFails = true
        let vm = ItemDetailViewModel(itemID: "it_1", store: Store(), api: API(), sync: sync)
        vm.draft = "don't lose me"
        await vm.submitComment()
        XCTAssertEqual(vm.draft, "don't lose me")
        XCTAssertNotNil(vm.error)
        XCTAssertNil(vm.sendingReplies.last)
    }

    /// Review, PR #274: a second Send while one is still uploading is a
    /// no-op — no second comment, and the text typed meanwhile stays put.
    func testASecondSendWhileOneIsInFlightDoesNothing() async throws {
        let api = API(); let sync = Sync()
        let vm = ItemDetailViewModel(itemID: "it_1", store: Store(), api: api, sync: sync)
        await vm.attachFiles([try makeFile("a.png")])
        vm.draft = "first"
        api.holdUpload = true
        let send = Task { await vm.submitComment() }
        try await waitUntil { api.isUploadHeld }
        XCTAssertTrue(vm.isBusy)
        vm.draft = "second"
        await vm.submitComment()
        XCTAssertEqual(vm.draft, "second", "the in-flight guard leaves the new text alone")
        api.releaseUpload()
        await send.value
        XCTAssertEqual(sync.comments.map(\.1), ["first"])
        XCTAssertEqual(api.uploads.count, 1)
    }

    /// Review, PR #274: a temp file the app wrote (paste, picked photo) is
    /// MOVED into the tray — one file on disk, not a temp plus a copy.
    func testTemporaryFilesAreMovedNotCopied() async throws {
        let vm = ItemDetailViewModel(itemID: "it_1", store: Store(), api: API(), sync: Sync())
        let temp = try makeFile("pasted.png", bytes: [7, 7])
        await vm.attachTemporaryFiles([temp])
        XCTAssertFalse(FileManager.default.fileExists(atPath: temp.path), "the temp source is taken over")
        let staged = try XCTUnwrap(vm.stagedAttachments.first)
        XCTAssertEqual(try Data(contentsOf: staged.url), Data([7, 7]))
        XCTAssertEqual(staged.sizeBytes, 2)
        XCTAssertEqual(staged.mimeType, "image/png")
    }

    /// The user's own file (a Finder drop, a panel pick) is copied and left alone.
    func testCallerOwnedFilesAreCopiedAndKept() async throws {
        let vm = ItemDetailViewModel(itemID: "it_1", store: Store(), api: API(), sync: Sync())
        let original = try makeFile("mine.pdf")
        await vm.attachFiles([original])
        XCTAssertTrue(FileManager.default.fileExists(atPath: original.path))
        XCTAssertEqual(vm.stagedAttachments.count, 1)
    }

    func testOversizedTemporaryFileIsRefusedAndDeleted() async throws {
        let vm = ItemDetailViewModel(itemID: "it_1", store: Store(), api: API(), sync: Sync())
        let big = try makeFile("huge.mov")
        let handle = try FileHandle(forWritingTo: big)
        try handle.truncate(atOffset: UInt64(ItemDetailViewModel.maxAttachmentBytes + 1))
        try handle.close()
        await vm.attachTemporaryFiles([big])
        XCTAssertTrue(vm.stagedAttachments.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: big.path), "a refused temp file is ours to delete")
        XCTAssertEqual(vm.error, ItemDetailViewModel.oversizeMessage(filename: "huge.mov"))
    }

    /// Review, PR #274: closing the item deletes the tray's staged copies.
    func testStopDiscardsTheTray() async throws {
        let vm = ItemDetailViewModel(itemID: "it_1", store: Store(), api: API(), sync: Sync())
        vm.start()
        await vm.attachFiles([try makeFile("a.png"), try makeFile("b.png")])
        let copies = vm.stagedAttachments.map(\.url)
        vm.stop()
        XCTAssertTrue(vm.stagedAttachments.isEmpty)
        for url in copies { XCTAssertFalse(FileManager.default.fileExists(atPath: url.path)) }
    }

    /// `start()` restarts the streams without touching the tray.
    func testStartKeepsTheTray() async throws {
        let vm = ItemDetailViewModel(itemID: "it_1", store: Store(), api: API(), sync: Sync())
        await vm.attachFiles([try makeFile("a.png")])
        vm.start()
        XCTAssertEqual(vm.stagedAttachments.count, 1)
        vm.stop()
    }

    /// A send that fails after the item closed deletes its attachments
    /// instead of restoring them into a tray nobody will see.
    func testAFailedSendAfterStopDeletesInsteadOfRestoring() async throws {
        let api = API(); let sync = Sync()
        api.failUpload = true
        let vm = ItemDetailViewModel(itemID: "it_1", store: Store(), api: api, sync: sync)
        await vm.attachFiles([try makeFile("a.png")])
        let copy = try XCTUnwrap(vm.stagedAttachments.first?.url)
        api.holdUpload = true
        let send = Task { await vm.submitComment() }
        try await waitUntil { api.isUploadHeld }
        vm.stop()
        api.releaseUpload()
        await send.value
        XCTAssertTrue(vm.stagedAttachments.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path))
    }

    func testRemovingAStagedAttachmentDeletesItsCopy() async throws {
        let vm = ItemDetailViewModel(itemID: "it_1", store: Store(), api: API(), sync: Sync())
        await vm.attachFiles([try makeFile("a.png"), try makeFile("b.png")])
        let removed = try XCTUnwrap(vm.stagedAttachments.first)
        vm.removeAttachment(id: removed.id)
        XCTAssertEqual(vm.stagedAttachments.map(\.filename), ["b.png"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: removed.url.path))
    }

    /// Over the tracker's upload cap: refused at attach time, with the
    /// reason, while any other files in the same batch still stage.
    func testOversizedFileIsRefusedAtAttachTime() async throws {
        let vm = ItemDetailViewModel(itemID: "it_1", store: Store(), api: API(), sync: Sync())
        let big = try makeFile("huge.mov")
        let handle = try FileHandle(forWritingTo: big)
        try handle.truncate(atOffset: UInt64(ItemDetailViewModel.maxAttachmentBytes + 1))
        try handle.close()
        await vm.attachFiles([big, try makeFile("ok.png")])
        XCTAssertEqual(vm.stagedAttachments.map(\.filename), ["ok.png"])
        XCTAssertEqual(vm.error, "huge.mov is larger than 100 MB and wasn't attached.")
    }

    func testHundredMegabyteFileStagesButOneByteMoreIsRefused() async throws {
        let api = API(); let sync = Sync()
        let vm = ItemDetailViewModel(itemID: "it_1", store: Store(), api: api, sync: sync)
        defer { vm.discardAttachments() }
        let accepted = try makeFile("video.mov")
        let refused = try makeFile("too-big.mov")
        for (url, size) in [(accepted, 100_000_000), (refused, 100_000_001)] {
            let handle = try FileHandle(forWritingTo: url)
            try handle.truncate(atOffset: UInt64(size))
            try handle.close()
        }
        await vm.attachTemporaryFiles([accepted, refused])
        XCTAssertEqual(vm.stagedAttachments.map(\.filename), ["video.mov"])
        XCTAssertEqual(vm.stagedAttachments.first?.sizeBytes, 100_000_000)
        XCTAssertEqual(vm.error, "too-big.mov is larger than 100 MB and wasn't attached.")
        XCTAssertFalse(FileManager.default.fileExists(atPath: refused.path))
        await vm.submitComment()
        XCTAssertEqual(api.fileUploads.map(\.0), ["video.mov"])
        XCTAssertEqual(api.fileUploads.map(\.1), [100_000_000])
        XCTAssertEqual(sync.comments.first?.2.first?.size, 100_000_000)
    }

    func testUnreadableFileReportsAndStagesNothing() async throws {
        let vm = ItemDetailViewModel(itemID: "it_1", store: Store(), api: API(), sync: Sync())
        await vm.attachFiles([URL(fileURLWithPath: "/nonexistent/\(UUID()).png")])
        XCTAssertTrue(vm.stagedAttachments.isEmpty)
        XCTAssertNotNil(vm.error)
    }

    func testVoiceNoteIsAnAudioAttachmentComment() async throws {
        let api = API(); let sync = Sync()
        let vm = ItemDetailViewModel(itemID: "it_1", store: Store(), api: api, sync: sync)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("v-\(UUID()).m4a")
        try Data([0, 1, 2]).write(to: url)
        await vm.sendVoiceNote(url: url)
        XCTAssertEqual(api.uploads, ["audio/mp4"])
        XCTAssertEqual(sync.comments.first?.2.first?.mime, "audio/mp4")
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    /// A note started on an item can be stopped after the user
    /// has left that item's page (its view model already stopped) — it
    /// must still be posted there, and report success to the session.
    func testVoiceNoteSendsAfterTheItemPageClosed() async throws {
        let api = API(); let sync = Sync()
        let vm = ItemDetailViewModel(itemID: "it_1", store: Store(), api: api, sync: sync)
        vm.start()
        vm.stop()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("v-\(UUID()).m4a")
        try Data([0, 1, 2]).write(to: url)
        let error = await vm.sendVoiceNote(url: url)
        XCTAssertNil(error)
        XCTAssertEqual(sync.comments.first?.2.first?.mime, "audio/mp4")
    }

    func testQuestionOffersAnsweredOnlyOnceTheUserHasReplied() {
        XCTAssertEqual(ItemDetailViewModel.resolutions(for: .question, userHasReplied: false), [.cancelled])
        XCTAssertEqual(ItemDetailViewModel.resolutions(for: .question, userHasReplied: true), [.answered, .cancelled])
        XCTAssertEqual(ItemDetailViewModel.resolutions(for: .task, userHasReplied: false), [.done, .cancelled])
        XCTAssertEqual(ItemDetailViewModel.resolutions(for: .notice, userHasReplied: false), [.done, .cancelled])
        XCTAssertEqual(ItemDetailViewModel.resolutions(for: nil, userHasReplied: true), [])
    }

    func testUserHasRepliedCountsOnlyTheirOwnComments() async throws {
        let api = API(); let sync = Sync(); let store = Store()
        let vm = ItemDetailViewModel(itemID: "it_1", store: store, api: api, sync: sync)
        vm.start()
        try await waitUntil { sync.refetched == ["it_1"] }
        store.itemCont?.yield(TrackerItem(id: "it_1", num: 1, kind: .question, awaiting: .user, title: "Q", originConvoID: "c1"))
        try await waitUntil { vm.item?.kind == .question }
        XCTAssertEqual(vm.availableResolutions, [.cancelled])
        // An agent comment and a status row are not a reply from the user.
        store.commentsCont?.yield([
            TrackerComment(id: "a", itemID: "it_1", author: .agent, body: "Options are…", createdAt: Date()),
            TrackerComment(id: "s", itemID: "it_1", author: .user, kind: .status, body: "", createdAt: Date()),
        ])
        try await waitUntil { vm.comments.count == 2 }
        XCTAssertEqual(vm.availableResolutions, [.cancelled])
        store.commentsCont?.yield([TrackerComment(id: "u", itemID: "it_1", author: .user, body: "Keep it.", createdAt: Date())])
        try await waitUntil { vm.comments.count == 1 }
        XCTAssertEqual(vm.availableResolutions, [.answered, .cancelled])
    }

    /// Bugbot: a reply the user just sent sits in the outbox until the
    /// thread catches up — it is still their reply, so the question must
    /// not read as unanswered in the meantime.
    func testAPendingReplyCountsAsHavingReplied() async throws {
        let api = API(); let sync = Sync(); let store = Store()
        let vm = ItemDetailViewModel(itemID: "it_1", store: store, api: api, sync: sync)
        vm.start()
        try await waitUntil { sync.refetched == ["it_1"] }
        store.itemCont?.yield(TrackerItem(id: "it_1", num: 1, kind: .question, awaiting: .user, title: "Q", originConvoID: "c1"))
        try await waitUntil { vm.item?.kind == .question }
        XCTAssertEqual(vm.availableResolutions, [.cancelled])
        store.outboxCont?.yield([ItemOutboxRecord(localID: "L1", itemID: "it_1", op: "comment", payloadJSON: "{\"body\":\"Keep it.\",\"attachments\":[]}",
                                                  createdAt: 0, attempts: 0, lastError: nil)])
        try await waitUntil { vm.pendingComments.count == 1 }
        XCTAssertEqual(vm.availableResolutions, [.answered, .cancelled])
    }

    /// A reply the journal refused has not reached anyone: it is shown,
    /// but it does not make the question read as answered.
    func testARefusedReplyDoesNotCountAsHavingReplied() async throws {
        let api = API(); let sync = Sync(); let store = Store()
        let vm = ItemDetailViewModel(itemID: "it_1", store: store, api: api, sync: sync)
        vm.start()
        try await waitUntil { sync.refetched == ["it_1"] }
        store.itemCont?.yield(TrackerItem(id: "it_1", num: 1, kind: .question, awaiting: .user, title: "Q", originConvoID: "c1"))
        try await waitUntil { vm.item?.kind == .question }
        store.outboxCont?.yield([ItemOutboxRecord(localID: "L1", itemID: "it_1", op: "comment", payloadJSON: "{\"body\":\"Keep it.\",\"attachments\":[]}",
                                                  createdAt: 0, attempts: 1, lastError: "The journal refused this reply (error 400).", rejectedAt: 1)])
        try await waitUntil { vm.pendingComments.count == 1 }
        XCTAssertEqual(vm.availableResolutions, [.cancelled])
    }

    /// Cancel on the first part of a split reply takes the later parts off
    /// screen with it, and a stale outbox snapshot can't put them back.
    func testCancellingASplitReplyHidesItsLaterParts() async throws {
        let sync = Sync(); let store = Store()
        let vm = ItemDetailViewModel(itemID: "it_1", store: store, api: API(), sync: sync)
        vm.start()
        try await waitUntil { store.outboxCont != nil }
        let row = { (id: String, body: String) in
            ItemOutboxRecord(localID: id, itemID: "it_1", op: "comment", payloadJSON: "{\"body\":\"\(body)\",\"attachments\":[]}",
                             createdAt: 1, attempts: 1, lastError: nil)
        }
        let parts = [row("R", "hi"), row("R-002", ""), row("R-003", ""), row("S", "other")]
        store.outboxCont?.yield(parts)
        try await waitUntil { vm.pendingComments.count == 4 }
        sync.cancelResult = .cancelled
        sync.onCancel = { _ in store.storedOutbox = [parts[3]] }
        await vm.cancelPendingReply(localID: "R")
        XCTAssertEqual(vm.pendingComments.map(\.localID), ["S"])
        store.outboxCont?.yield(parts)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(vm.pendingComments.map(\.localID), ["S"], "a stale snapshot doesn't bring the cancelled parts back")
        XCTAssertEqual(vm.draft, "hi")
    }

    /// Send now goes through `retryComments` for this item, so a refused
    /// reply is tried again, not just whatever is still queued.
    func testSendNowRetriesThisItemsReplies() async throws {
        let sync = Sync()
        let vm = ItemDetailViewModel(itemID: "it_1", store: Store(), api: API(), sync: sync)
        await vm.sendPendingNow()
        XCTAssertEqual(sync.retried, ["it_1"])
    }

    func testCloseReverseAndResolutions() async throws {
        let api = API(); let sync = Sync(); let store = Store()
        let vm = ItemDetailViewModel(itemID: "it_1", store: store, api: api, sync: sync)
        vm.start()
        // Opening the detail sheet must itself trigger a refetch (that's
        // the only path comments reach the local cache) — poll for it
        // instead of sleeping blindly, since it races the store streams'
        // subscription.
        try await waitUntil { sync.refetched == ["it_1"] }
        store.itemCont?.yield(TrackerItem(id: "it_1", num: 1, kind: .decision, title: "D", originConvoID: "c1"))
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(vm.availableResolutions, [.reversed, .decided, .cancelled])
        await vm.reverse()
        XCTAssertEqual(api.closes.first?.0, .reversed)
        XCTAssertEqual(sync.refetched, ["it_1", "it_1"])
    }

    /// Offline at Send: the upload fails before anything is queued, so the
    /// draft AND the tray survive intact for a retry — and the retry then
    /// sends them together.
    func testSubmitUploadFailureKeepsDraftAndTrayForARetry() async throws {
        let api = API(); let sync = Sync()
        api.failUpload = true
        let vm = ItemDetailViewModel(itemID: "it_1", store: Store(), api: api, sync: sync)
        vm.draft = "keep me"
        await vm.attachFiles([try makeFile("s.png")])
        let staged = vm.stagedAttachments
        await vm.submitComment()
        XCTAssertNotNil(vm.error)
        XCTAssertEqual(vm.draft, "keep me")
        XCTAssertEqual(vm.stagedAttachments, staged)
        XCTAssertTrue(FileManager.default.fileExists(atPath: staged[0].url.path), "the staged copy survives a failed upload")
        XCTAssertTrue(sync.comments.isEmpty)
        api.failUpload = false
        await vm.submitComment()
        XCTAssertEqual(sync.comments.count, 1)
        XCTAssertEqual(sync.comments.first?.1, "keep me")
        XCTAssertEqual(sync.comments.first?.2.map(\.name), ["s.png"])
    }

    /// Where the sync keeps a reply's files itself, Send uploads nothing:
    /// the reply is handed over whole, with its files, and the box clears.
    /// Having no connection is then not a failure.
    func testSubmitWithAFileQueueHandsTheFilesOverWithoutUploading() async throws {
        let api = API(); let sync = Sync()
        api.failUpload = true
        sync.replyQueueResult = .queued
        let vm = ItemDetailViewModel(itemID: "it_1", store: Store(), api: api, sync: sync)
        vm.draft = " see these "
        await vm.attachFiles([try makeFile("s.png"), try makeFile("song.mp3")])
        let staged = vm.stagedAttachments
        await vm.submitComment()
        XCTAssertNil(vm.error)
        XCTAssertTrue(api.fileUploads.isEmpty, "nothing is uploaded from here")
        XCTAssertTrue(sync.comments.isEmpty)
        XCTAssertEqual(sync.queuedReplies.count, 1)
        let reply = try XCTUnwrap(sync.queuedReplies.first)
        XCTAssertEqual(reply.body, "see these")
        XCTAssertTrue(reply.attachments.isEmpty)
        XCTAssertEqual(reply.files.map(\.name), ["s.png", "song.mp3"])
        XCTAssertEqual(reply.files.map(\.contentType), staged.map(\.mimeType))
        XCTAssertEqual(reply.files.map(\.fileURL), staged.map(\.url))
        XCTAssertEqual(reply.files.map(\.type), ["image", "file"])
        XCTAssertEqual(vm.draft, "")
        XCTAssertTrue(vm.stagedAttachments.isEmpty)
    }

    /// The reply couldn't be stored: the text and the tray come back.
    func testSubmitWithAFileQueueThatCannotStoreItPutsTheReplyBack() async throws {
        let api = API(); let sync = Sync()
        sync.replyQueueResult = .notQueued
        let vm = ItemDetailViewModel(itemID: "it_1", store: Store(), api: api, sync: sync)
        vm.draft = "keep me"
        await vm.attachFiles([try makeFile("s.png")])
        let staged = vm.stagedAttachments
        await vm.submitComment()
        XCTAssertEqual(vm.error, "Couldn't queue your reply.")
        XCTAssertEqual(vm.draft, "keep me")
        XCTAssertEqual(vm.stagedAttachments, staged)
        XCTAssertTrue(FileManager.default.fileExists(atPath: staged[0].url.path))
        XCTAssertTrue(api.fileUploads.isEmpty)
        XCTAssertTrue(sync.comments.isEmpty)
    }

    /// A voice note recorded on an item goes the same way: queued with
    /// the typed text, the note first, nothing uploaded from here.
    func testAVoiceNoteWithAFileQueueIsQueuedWithTheReply() async throws {
        let api = API(); let sync = Sync()
        api.failUpload = true
        sync.replyQueueResult = .queued
        let vm = ItemDetailViewModel(itemID: "it_1", store: Store(), api: api, sync: sync)
        vm.draft = "listen"
        await vm.attachFiles([try makeFile("s.png")])
        let failure = await vm.sendVoiceNote(url: try makeFile("recording.m4a", bytes: [1, 2, 3]))
        XCTAssertNil(failure)
        let reply = try XCTUnwrap(sync.queuedReplies.first)
        XCTAssertEqual(reply.body, "listen")
        XCTAssertEqual(reply.files.map(\.name), ["voice-note.m4a", "s.png"])
        XCTAssertEqual(reply.files.first?.contentType, "audio/mp4")
        XCTAssertEqual(reply.files.first?.asFile, false)
        XCTAssertTrue(api.fileUploads.isEmpty)
        XCTAssertEqual(vm.draft, "")
        XCTAssertTrue(vm.stagedAttachments.isEmpty)
    }

    /// Text alone has no files to keep: it is queued as it always was.
    func testSubmitWithAFileQueueSendsTextAloneAsAComment() async throws {
        let sync = Sync()
        sync.replyQueueResult = .queued
        let vm = ItemDetailViewModel(itemID: "it_1", store: Store(), api: API(), sync: sync)
        vm.draft = "just words"
        await vm.submitComment()
        XCTAssertEqual(sync.comments.map(\.1), ["just words"])
        XCTAssertTrue(sync.queuedReplies.isEmpty)
    }

    /// Fix wave, item B: attaching a file/photo must not post whatever's
    /// sitting half-written in `draft`, and must not clear it.
    func testSubmitAttachmentsLeavesDraftIntactAndEnqueuesEmptyBody() async {
        let api = API(); let sync = Sync()
        let vm = ItemDetailViewModel(itemID: "it_1", store: Store(), api: api, sync: sync)
        vm.draft = "still composing this"
        let ok = await vm.submitAttachments([(Data([1]), "s.png", "image/png")])
        XCTAssertTrue(ok)
        XCTAssertEqual(api.uploads, ["image/png"])
        XCTAssertEqual(sync.comments.first?.1, "", "attachment-only comment has an empty body, not the draft text")
        XCTAssertEqual(sync.comments.first?.2.first?.blobRef, "blob-1")
        XCTAssertEqual(vm.draft, "still composing this", "the in-progress draft is left alone")
    }

    /// A recording on disk, as `VoiceRecorder` leaves it.
    private func makeRecording() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("v-\(UUID()).m4a")
        try Data("AUDIO".utf8).write(to: url)
        return url
    }

    /// A voice note on an item goes out with the reply —
    /// ONE comment, the typed text as its body, the note as the first
    /// attachment and the tray after it — so the agent gets the text, the
    /// transcript and the photo in one 📌 turn. The field and tray clear.
    func testVoiceNoteCarriesTheDraftAndLeadsTheTray() async throws {
        let api = API(); let sync = Sync()
        let vm = ItemDetailViewModel(itemID: "it_1", store: Store(), api: api, sync: sync)
        vm.draft = " use A "
        await vm.attachFiles([try makeFile("s.png")])
        let photo = try XCTUnwrap(vm.stagedAttachments.first)
        let recording = try makeRecording()

        let message = await vm.sendVoiceNote(url: recording)

        XCTAssertNil(message)
        XCTAssertEqual(sync.comments.count, 1, "one comment, not one per attachment")
        XCTAssertEqual(sync.comments.first?.1, "use A")
        XCTAssertEqual(sync.comments.first?.2.map(\.name), ["voice-note.m4a", "s.png"])
        XCTAssertEqual(sync.comments.first?.2.map(\.mime), ["audio/mp4", "image/png"])
        XCTAssertEqual(sync.comments.first?.2.first?.size, Int64("AUDIO".utf8.count))
        XCTAssertEqual(api.uploads, ["audio/mp4", "image/png"])
        XCTAssertEqual(vm.draft, "")
        XCTAssertTrue(vm.stagedAttachments.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: recording.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: photo.url.path), "sent staged copies are deleted")
    }

    /// The field and tray clear as the send starts, not when the upload
    /// returns — the same optimistic clear as Send — and the reply shows
    /// as "Sending…" meanwhile.
    func testVoiceNoteClearsTheDraftAndTrayWhileTheUploadIsInFlight() async throws {
        let api = API(); let sync = Sync()
        api.holdUpload = true
        let vm = ItemDetailViewModel(itemID: "it_1", store: Store(), api: api, sync: sync)
        vm.draft = "typed"
        await vm.attachFiles([try makeFile("s.png")])

        let sending = Task { await vm.sendVoiceNote(url: try makeRecording()) }
        try await waitUntil { api.isUploadHeld }

        XCTAssertEqual(vm.draft, "", "the field must be empty WHILE the note uploads")
        XCTAssertTrue(vm.stagedAttachments.isEmpty, "…and so must the tray")
        XCTAssertTrue(vm.isBusy)
        XCTAssertEqual(vm.sendingReplies.map(\.body), ["typed"])
        XCTAssertEqual(vm.sendingReplies.first?.attachmentCount, 2)

        api.releaseUpload()
        let message = try await sending.value
        XCTAssertNil(message)
        XCTAssertEqual(sync.comments.first?.1, "typed")
        XCTAssertFalse(vm.isBusy)
    }

    /// A note that doesn't go out puts the reply back as it was composed:
    /// the text in the field, the note at the head of the tray with the
    /// photo behind it, so Send re-sends the same one comment. Reported
    /// once, by `VoiceNoteSession`'s row; the recording now lives in the
    /// tray, so the session has no file left to Retry.
    func testVoiceNoteUploadFailurePutsTheTextAndTheNoteBackInTheReply() async throws {
        let api = API(); let sync = Sync()
        api.failUpload = true
        let vm = ItemDetailViewModel(itemID: "it_1", store: Store(), api: api, sync: sync)
        vm.draft = "typed"
        await vm.attachFiles([try makeFile("s.png")])
        let recording = try makeRecording()

        let message = await vm.sendVoiceNote(url: recording)

        XCTAssertTrue(message?.hasSuffix("— it's back in the reply.") ?? false, message ?? "nil")
        XCTAssertNil(vm.error, "reported once, by VoiceNoteSession's failure row")
        XCTAssertEqual(vm.draft, "typed")
        XCTAssertEqual(vm.stagedAttachments.map(\.filename), ["voice-note.m4a", "s.png"])
        XCTAssertEqual(vm.stagedAttachments.first?.mimeType, "audio/mp4")
        XCTAssertEqual(try vm.stagedAttachments.first.map { try Data(contentsOf: $0.url) }, Data("AUDIO".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: recording.path),
                       "the session's copy is gone, so its row offers Dismiss rather than a second Retry")
        XCTAssertTrue(vm.sendingReplies.isEmpty)
        XCTAssertTrue(sync.comments.isEmpty)

        // Back online, Send sends the same reply as one comment.
        api.failUpload = false
        await vm.submitComment()
        XCTAssertEqual(sync.comments.count, 1)
        XCTAssertEqual(sync.comments.first?.1, "typed")
        XCTAssertEqual(sync.comments.first?.2.map(\.name), ["voice-note.m4a", "s.png"])
    }

    /// Nothing queued (the local write failed): the same restore as an
    /// upload failure.
    func testVoiceNoteQueueFailurePutsTheReplyBack() async throws {
        let sync = Sync()
        sync.queueFails = true
        let vm = ItemDetailViewModel(itemID: "it_1", store: Store(), api: API(), sync: sync)
        vm.draft = "typed"

        let message = await vm.sendVoiceNote(url: try makeRecording())

        XCTAssertEqual(message, "Couldn't queue your reply. — it's back in the reply.")
        XCTAssertEqual(vm.draft, "typed")
        XCTAssertEqual(vm.stagedAttachments.map(\.filename), ["voice-note.m4a"])
        vm.discardAttachments()
    }

    /// A late failure must not overwrite what the user started typing
    /// after the note went off — the same guard as Send.
    func testVoiceNoteFailureDoesNotOverwriteNewTyping() async throws {
        let api = API(); let sync = Sync()
        api.holdUpload = true
        api.failUpload = true
        let vm = ItemDetailViewModel(itemID: "it_1", store: Store(), api: api, sync: sync)
        vm.draft = "first reply"

        let sending = Task { await vm.sendVoiceNote(url: try makeRecording()) }
        try await waitUntil { api.isUploadHeld }
        vm.draft = "second reply"
        api.releaseUpload()
        let message = try await sending.value

        XCTAssertNotNil(message)
        XCTAssertEqual(vm.draft, "second reply")
        XCTAssertEqual(vm.stagedAttachments.map(\.filename), ["voice-note.m4a"], "the note still comes back")
        vm.discardAttachments()
    }

    /// A note can be stopped after its item's page has gone.
    /// If it then fails there is no tray to go back to, so the recording
    /// is moved back to the recorder's file — the session's row keeps
    /// Retry — and the retry still carries the typed text.
    func testVoiceNoteFailingAfterTheItemClosedKeepsTheRecordingForRetry() async throws {
        let api = API(); let sync = Sync()
        api.failUpload = true
        let vm = ItemDetailViewModel(itemID: "it_1", store: Store(), api: api, sync: sync)
        vm.start()
        vm.draft = "typed"
        vm.stop()
        let recording = try makeRecording()

        let message = await vm.sendVoiceNote(url: recording)

        XCTAssertEqual(message?.hasPrefix("Couldn't upload an attachment"), true, message ?? "nil")
        XCTAssertFalse(message?.contains("back in the reply") ?? true, "a closed item has no reply to go back to")
        XCTAssertEqual(try Data(contentsOf: recording), Data("AUDIO".utf8), "the recording is back for Retry")
        XCTAssertTrue(vm.stagedAttachments.isEmpty)

        api.failUpload = false
        let retried = await vm.sendVoiceNote(url: recording)
        XCTAssertNil(retried)
        XCTAssertEqual(sync.comments.first?.1, "typed")
        XCTAssertEqual(sync.comments.first?.2.map(\.name), ["voice-note.m4a"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: recording.path))
    }

    /// If the recording can't be staged (a full disk), it still goes out —
    /// on its own, straight from the recorder's file, leaving the draft and
    /// tray alone. A failure there keeps that file for Retry, as before.
    func testVoiceNoteWhenStagingFailsSendsTheRecordingAloneAndKeepsTheReply() async throws {
        let api = API(); let sync = Sync()
        let vm = ItemDetailViewModel(itemID: "it_1", store: Store(), api: api, sync: sync)
        vm.stageVoiceNote = { _ in throw CocoaError(.fileWriteOutOfSpace) }
        vm.draft = "typed"
        await vm.attachFiles([try makeFile("s.png")])
        let recording = try makeRecording()

        let message = await vm.sendVoiceNote(url: recording)

        XCTAssertNil(message)
        XCTAssertEqual(sync.comments.first?.1, "")
        XCTAssertEqual(sync.comments.first?.2.map(\.name), ["voice-note.m4a"])
        XCTAssertEqual(sync.comments.first?.2.map(\.mime), ["audio/mp4"])
        XCTAssertEqual(vm.draft, "typed")
        XCTAssertEqual(vm.stagedAttachments.map(\.filename), ["s.png"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: recording.path))

        let again = try makeRecording()
        api.failUpload = true
        let failed = await vm.sendVoiceNote(url: again)
        XCTAssertNotNil(failed)
        XCTAssertNil(vm.error, "reported once, by VoiceNoteSession's failure row")
        XCTAssertTrue(FileManager.default.fileExists(atPath: again.path),
                      "the unstaged recording survives a failed send so it can be retried")
        try? FileManager.default.removeItem(at: again)
        vm.discardAttachments()
    }

    /// A note stopped from the app-wide indicator can upload while a typed
    /// reply still is: the first to finish must not report the other as
    /// done.
    func testVoiceNoteFinishingDuringATypedReplyLeavesTheItemBusy() async throws {
        let api = API(); let sync = Sync()
        api.holdUpload = true
        let vm = ItemDetailViewModel(itemID: "it_1", store: Store(), api: api, sync: sync)
        await vm.attachFiles([try makeFile("s.png")])

        let typed = Task { await vm.submitComment() }
        try await waitUntil { api.isUploadHeld }

        let message = await vm.sendVoiceNote(url: try makeRecording())

        XCTAssertNil(message)
        XCTAssertTrue(vm.isBusy, "the typed reply is still uploading")
        api.releaseUpload()
        await typed.value
        XCTAssertFalse(vm.isBusy)
        XCTAssertEqual(sync.comments.count, 2)
    }

    /// End to end with the app-wide session: a failed note is in the
    /// reply's tray, and the session's row has nothing of its own to
    /// retry — Dismiss only, so the note can't be sent twice.
    func testVoiceNoteSessionFailedNoteGoesToTheTrayAndTheRowOffersDismissOnly() async throws {
        final class Silent: AudioRecording {
            func record() -> Bool { true }
            func stop() {}
        }
        let session = VoiceNoteSession(recorder: VoiceRecorder(
            requestPermission: { true },
            makeRecorder: { _ in Silent() },
            observeInterruptions: { _ in {} }), measureAudio: { _ in 5 })
        let api = API()
        api.failUpload = true
        let vm = ItemDetailViewModel(itemID: "it_1", store: Store(), api: api, sync: Sync())
        vm.draft = "typed"

        try await session.start(.init(kind: .item("it_1"), title: "Item")) { url, _ in
            // The fake recorder writes nothing; stand in for its file.
            try? Data("AUDIO".utf8).write(to: url)
            return await vm.sendVoiceNote(url: url)
        }
        XCTAssertEqual(vm.draft, "typed", "recording leaves the draft where it is")
        await session.stopAndSend()?.value

        XCTAssertEqual(session.failures.count, 1)
        XCTAssertEqual(session.failures.first?.canRetry, false)
        XCTAssertEqual(vm.stagedAttachments.map(\.filename), ["voice-note.m4a"])
        XCTAssertEqual(vm.draft, "typed")
        vm.discardAttachments()
    }

    /// Fix wave, item I4: unlike an upload failure (which keeps the file
    /// so the SAME data can be retried), an empty/unreadable recording
    /// will read the same way again — there's nothing worth keeping the
    /// temp file around for, and the old early return orphaned it.
    func testSendVoiceNoteEmptyRecordingDeletesFileAndSetsError() async throws {
        let api = API(); let sync = Sync()
        let vm = ItemDetailViewModel(itemID: "it_1", store: Store(), api: api, sync: sync)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("v-\(UUID()).m4a")
        try Data().write(to: url)
        let message = await vm.sendVoiceNote(url: url)
        XCTAssertEqual(message, "Voice note was empty.")
        XCTAssertNil(vm.error, "reported once, by VoiceNoteSession's failure row")
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "an empty recording's temp file must not be orphaned")
        XCTAssertTrue(sync.comments.isEmpty)
        XCTAssertTrue(api.uploads.isEmpty)
    }

    // MARK: Item action buttons (contract 2026-09-24)

    private func startedWithItem(_ item: TrackerItem, sync: Sync, store: Store) async throws -> ItemDetailViewModel {
        let vm = ItemDetailViewModel(itemID: item.id, store: store, api: API(), sync: sync)
        vm.start()
        try await waitUntil { sync.refetched == [item.id] && store.itemCont != nil }
        store.itemCont?.yield(item)
        try await waitUntil { vm.item == item }
        return vm
    }

    private func question(state: ItemState = .open, actions: [String] = ["Go", "Wait"], chosen: String? = nil) -> TrackerItem {
        TrackerItem(id: "it_1", num: 1, kind: .question, state: state, awaiting: .user, title: "Q", originConvoID: "c1",
                    actions: actions, chosenAction: chosen)
    }

    func testTappingAnActionQueuesItsLabelAsTheBodyAndTheAction() async throws {
        let sync = Sync(); let store = Store()
        let vm = try await startedWithItem(question(), sync: sync, store: store)
        vm.draft = "half-written"
        XCTAssertEqual(vm.offeredActions, ["Go", "Wait"])
        await vm.chooseAction("Go")
        XCTAssertEqual(sync.comments.map(\.1), ["Go"])
        XCTAssertEqual(sync.actions, ["Go"])
        XCTAssertEqual(sync.comments.first?.0, "it_1")
        XCTAssertEqual(vm.draft, "half-written", "a tap never touches the reply being typed")
    }

    /// An approval that could not be sent (no connection) is not queued:
    /// the reason is shown, and the button is free to be tapped again.
    func testATapThatWasNotSentShowsWhyAndFreesTheButton() async throws {
        let sync = Sync(); let store = Store()
        sync.tapOutcome = .notSent(ItemsSync.approvalOfflineReason)
        let vm = try await startedWithItem(question(), sync: sync, store: store)
        await vm.chooseAction("Go")
        XCTAssertEqual(vm.error, ItemsSync.approvalOfflineReason)
        XCTAssertNil(vm.selectedAction, "nothing is on its way")
        await vm.chooseAction("Go")
        XCTAssertEqual(sync.actions, ["Go", "Go"], "it can be tapped again")
    }

    /// A tap the journal refused stays in the outbox, shown as not sent,
    /// but it is not the user's choice: the button doesn't stay selected
    /// and can be tapped again.
    func testARefusedTapIsNotShownAsChosen() async throws {
        let sync = Sync(); let store = Store()
        let vm = try await startedWithItem(question(), sync: sync, store: store)
        let refused = ItemOutboxRecord(localID: "L1", itemID: "it_1", op: "comment",
                                       payloadJSON: "{\"body\":\"Go\",\"attachments\":[],\"action\":\"Go\"}",
                                       createdAt: 1, attempts: 1, lastError: "The journal refused this reply (error 400).", rejectedAt: 2)
        sync.onEnqueue = { _ in store.storedOutbox = [refused] }
        await vm.chooseAction("Go")
        XCTAssertNil(vm.selectedAction, "the refused tap lets go at once")
        store.outboxCont?.yield([refused])
        try await waitUntil { vm.pendingComments.count == 1 }
        XCTAssertNil(vm.selectedAction)
        await vm.chooseAction("Go")
        XCTAssertEqual(sync.actions, ["Go", "Go"], "it can be tapped again")
    }

    func testClosedItemOffersNoActionsAndIgnoresATap() async throws {
        let sync = Sync(); let store = Store()
        let vm = try await startedWithItem(question(state: .closed), sync: sync, store: store)
        XCTAssertEqual(vm.offeredActions, [])
        await vm.chooseAction("Go")
        XCTAssertTrue(sync.comments.isEmpty)
    }

    func testUnknownActionIsIgnored() async throws {
        let sync = Sync(); let store = Store()
        let vm = try await startedWithItem(question(), sync: sync, store: store)
        await vm.chooseAction("Maybe")
        XCTAssertTrue(sync.comments.isEmpty)
    }

    func testItemWithoutActionsOffersNone() async throws {
        let sync = Sync(); let store = Store()
        let vm = try await startedWithItem(question(actions: []), sync: sync, store: store)
        XCTAssertEqual(vm.offeredActions, [])
        XCTAssertNil(vm.selectedAction)
    }

    /// The journal's `chosen_action` shows as selected; a tap still
    /// waiting in the outbox outranks it (the user just changed their
    /// mind), and re-tapping the selected one sends nothing.
    func testSelectedActionFollowsTheJournalThenAPendingTap() async throws {
        let sync = Sync(); let store = Store()
        let vm = try await startedWithItem(question(chosen: "Go"), sync: sync, store: store)
        XCTAssertEqual(vm.selectedAction, "Go")
        await vm.chooseAction("Go")
        XCTAssertTrue(sync.comments.isEmpty, "the already-chosen action is not re-sent")

        store.outboxCont?.yield([
            ItemOutboxRecord(localID: "L1", itemID: "it_1", op: "comment", payloadJSON: "{\"body\":\"hi\",\"attachments\":[]}",
                             createdAt: 1, attempts: 0, lastError: nil),
            ItemOutboxRecord(localID: "L2", itemID: "it_1", op: "comment",
                             payloadJSON: "{\"body\":\"Wait\",\"attachments\":[],\"action\":\"Wait\"}",
                             createdAt: 2, attempts: 0, lastError: nil),
            ItemOutboxRecord(localID: "L3", itemID: "it_1", op: "comment", payloadJSON: "{\"body\":\"later\",\"attachments\":[]}",
                             createdAt: 3, attempts: 0, lastError: nil),
        ])
        try await waitUntil { vm.pendingComments.count == 3 }
        XCTAssertEqual(vm.selectedAction, "Wait", "the latest queued tap wins, typed replies don't clear it")
    }

    /// A pending tap on an action the item no longer offers (the agent
    /// changed `actions`) must not show a stale selection.
    func testPendingTapOnAWithdrawnActionIsNotSelected() async throws {
        let sync = Sync(); let store = Store()
        let vm = try await startedWithItem(question(actions: ["Yes"]), sync: sync, store: store)
        store.outboxCont?.yield([
            ItemOutboxRecord(localID: "L1", itemID: "it_1", op: "comment",
                             payloadJSON: "{\"body\":\"Go\",\"attachments\":[],\"action\":\"Go\"}",
                             createdAt: 1, attempts: 0, lastError: nil),
        ])
        try await waitUntil { vm.pendingComments.count == 1 }
        XCTAssertNil(vm.selectedAction)
    }

    private func tapRow(_ localID: String, _ label: String) -> ItemOutboxRecord {
        ItemOutboxRecord(localID: localID, itemID: "it_1", op: "comment",
                         payloadJSON: "{\"body\":\"\(label)\",\"attachments\":[],\"action\":\"\(label)\"}",
                         createdAt: 1, attempts: 0, lastError: nil)
    }

    /// Review (PR #242): the tap queued offline stays selected from the
    /// moment it is enqueued — the outbox stream reports the row a hop
    /// later, and in that gap the button must neither flicker back to
    /// unselected nor accept a second, duplicate tap.
    func testAQueuedTapStaysSelectedAndARepeatTapSendsNothing() async throws {
        let sync = Sync(); let store = Store()
        let vm = try await startedWithItem(question(), sync: sync, store: store)
        sync.onEnqueue = { store.storedOutbox = [self.tapRow($0, "Go")] }   // offline: the row stays queued
        await vm.chooseAction("Go")
        XCTAssertEqual(vm.selectedAction, "Go", "selected before the outbox stream has reported the row")
        await vm.chooseAction("Go")
        XCTAssertEqual(sync.actions, ["Go"], "a repeat tap on the pending label queues nothing")
    }

    /// Two taps landing while the first is still being enqueued: the
    /// second, on the same label, is ignored.
    func testADoubleTapWhileTheFirstIsEnqueueingQueuesOnce() async throws {
        let sync = Sync(); let store = Store()
        let vm = try await startedWithItem(question(), sync: sync, store: store)
        sync.onEnqueue = { store.storedOutbox = [self.tapRow($0, "Go")] }
        sync.holdEnqueue = true
        let first = Task { await vm.chooseAction("Go") }
        try await waitUntil { sync.isEnqueueHeld }
        XCTAssertEqual(vm.selectedAction, "Go")
        await vm.chooseAction("Go")
        sync.releaseEnqueue()
        await first.value
        XCTAssertEqual(sync.actions, ["Go"])
        XCTAssertEqual(vm.selectedAction, "Go")
    }

    /// A tap that was posted before the enqueue returned (online) shows
    /// the journal's answer at once, and the in-flight marker does not
    /// outlive it: when the agent later withdraws the choice, nothing
    /// stays selected.
    func testATapPostedAtOnceHandsOverToTheJournalsChoice() async throws {
        let sync = Sync(); let store = Store()
        let vm = try await startedWithItem(question(), sync: sync, store: store)
        sync.onEnqueue = { _ in store.storedItem = self.question(chosen: "Go") }  // row already drained
        await vm.chooseAction("Go")
        XCTAssertEqual(vm.selectedAction, "Go")
        store.itemCont?.yield(question(chosen: "Go"))                        // the stream confirms the tap
        try await waitUntil { vm.item?.chosenAction == "Go" }
        store.itemCont?.yield(question(actions: ["Go", "Wait"], chosen: nil))
        try await waitUntil { vm.item?.chosenAction == nil }
        XCTAssertNil(vm.selectedAction, "no stale in-flight marker once the tap has settled")
    }

    /// CodeRabbit (PR #242): snapshots the streams already had in flight —
    /// an empty outbox, the item from before the tap — can land after
    /// `chooseAction` read the store. The choice must survive them until a
    /// newer item snapshot confirms it.
    func testStaleSnapshotsAfterATapKeepItSelected() async throws {
        let sync = Sync(); let store = Store()
        let vm = try await startedWithItem(question(), sync: sync, store: store)
        sync.onEnqueue = { _ in store.storedItem = self.question(chosen: "Go") }  // posted at once
        await vm.chooseAction("Go")
        store.outboxCont?.yield([])                   // stale: before the row
        store.itemCont?.yield(question())             // stale: before the choice
        try await waitUntil { vm.item?.chosenAction == nil }
        XCTAssertEqual(vm.selectedAction, "Go", "a stale snapshot never unselects the tap")
        await vm.chooseAction("Go")
        XCTAssertEqual(sync.actions, ["Go"], "and never lets a duplicate through")
        store.itemCont?.yield(question(chosen: "Go"))
        try await waitUntil { vm.item?.chosenAction == "Go" }
        XCTAssertEqual(vm.selectedAction, "Go")
    }

    /// Bugbot (PR #242): a queued tap the drain drops as poison deletes
    /// only its outbox row — no item write — so the button must not stay
    /// selected, and the label must be tappable again.
    func testADroppedQueuedTapIsNoLongerSelected() async throws {
        let sync = Sync(); let store = Store()
        let vm = try await startedWithItem(question(), sync: sync, store: store)
        sync.onEnqueue = { store.storedOutbox = [self.tapRow($0, "Go")] }   // offline: queued
        await vm.chooseAction("Go")
        let row = store.storedOutbox
        store.outboxCont?.yield(row)                                     // the stream shows the row
        try await waitUntil { !vm.pendingComments.isEmpty }
        store.storedOutbox = []
        store.outboxCont?.yield([])                                      // dropped: no item write
        try await waitUntil { vm.pendingComments.isEmpty }
        XCTAssertNil(vm.selectedAction, "a dropped tap is not shown as chosen")
        await vm.chooseAction("Go")
        XCTAssertEqual(sync.actions, ["Go", "Go"], "the label can be tapped again")
    }

    /// On a pool the outbox stream coalesces commits: the enqueue and the
    /// drop can reach it as one snapshot, so it never shows the row. The
    /// enqueue's own read saw it queued; a later snapshot without it, with
    /// the store agreeing, means it left.
    func testADroppedTapTheStreamNeverShowedIsNoLongerSelected() async throws {
        let sync = Sync(); let store = Store()
        let vm = try await startedWithItem(question(), sync: sync, store: store)
        sync.onEnqueue = { store.storedOutbox = [self.tapRow($0, "Go")] }   // offline: queued
        await vm.chooseAction("Go")
        store.storedOutbox = []
        store.outboxCont?.yield([])                                      // queued and dropped, one snapshot
        try await waitUntil { vm.pendingComments.isEmpty }
        XCTAssertNil(vm.selectedAction, "a dropped tap is not shown as chosen")
        await vm.chooseAction("Go")
        XCTAssertEqual(sync.actions, ["Go", "Go"], "the label can be tapped again")
    }

    /// The other side of that rule: a snapshot from before the enqueue,
    /// landing after it, lacks the row too, but the store still holds it.
    func testAStaleSnapshotWhileTheTapIsQueuedKeepsItSelected() async throws {
        let sync = Sync(); let store = Store()
        let vm = try await startedWithItem(question(), sync: sync, store: store)
        sync.onEnqueue = { store.storedOutbox = [self.tapRow($0, "Go")] }   // offline: queued
        await vm.chooseAction("Go")
        store.outboxCont?.yield([])                                      // stale: before the row
        try await waitUntil { vm.pendingComments.isEmpty }
        XCTAssertEqual(vm.selectedAction, "Go")
        await vm.chooseAction("Go")
        XCTAssertEqual(sync.actions, ["Go"], "no duplicate tap")
    }

    // MARK: Comment action buttons (contract 2026-10-04)

    private func asking(_ id: String = "ic_ask", actions: [String] = ["Go", "Wait"], chosen: String? = nil) -> TrackerComment {
        TrackerComment(id: id, itemID: "it_1", author: .agent, body: "Ship it?", createdAt: Date(timeIntervalSince1970: 1),
                       actions: actions, chosenAction: chosen)
    }

    /// A view model on `item` whose loaded thread is `thread`.
    private func startedWithThread(_ thread: [TrackerComment], item: TrackerItem? = nil, sync: Sync, store: Store) async throws -> ItemDetailViewModel {
        store.storedComments = thread
        let vm = try await startedWithItem(item ?? question(actions: []), sync: sync, store: store)
        try await waitUntil { vm.loadedCommentCount == thread.count }
        return vm
    }

    private func commentTapRow(_ localID: String, _ label: String, replyTo: String) -> ItemOutboxRecord {
        ItemOutboxRecord(localID: localID, itemID: "it_1", op: "comment",
                         payloadJSON: "{\"body\":\"\(label)\",\"attachments\":[],\"action\":\"\(label)\",\"replyTo\":\"\(replyTo)\"}",
                         createdAt: 1, attempts: 0, lastError: nil)
    }

    func testTappingACommentsButtonQueuesTheLabelWithTheAskingCommentsID() async throws {
        let sync = Sync(); let store = Store()
        let vm = try await startedWithThread([asking()], sync: sync, store: store)
        vm.draft = "half-written"
        await vm.chooseCommentAction(commentID: "ic_ask", label: "Go")
        XCTAssertEqual(sync.comments.map(\.1), ["Go"])
        XCTAssertEqual(sync.actions, ["Go"])
        XCTAssertEqual(sync.replyTos, ["ic_ask"])
        XCTAssertEqual(vm.draft, "half-written", "a tap never touches the reply being typed")
    }

    /// The item's own tap still names no comment.
    func testTappingTheItemsButtonSendsNoReplyTo() async throws {
        let sync = Sync(); let store = Store()
        let vm = try await startedWithItem(question(), sync: sync, store: store)
        await vm.chooseAction("Go")
        XCTAssertEqual(sync.replyTos, [nil])
    }

    func testCommentTapIsIgnoredForAnUnknownCommentOrLabelAndOnAClosedItem() async throws {
        let sync = Sync(); let store = Store()
        let vm = try await startedWithThread([asking()], sync: sync, store: store)
        await vm.chooseCommentAction(commentID: "ic_ask", label: "Maybe")
        await vm.chooseCommentAction(commentID: "ic_missing", label: "Go")
        XCTAssertTrue(sync.comments.isEmpty)

        let closedSync = Sync()
        let closed = try await startedWithThread([asking(chosen: "Go")], item: question(state: .closed, actions: []), sync: closedSync, store: Store())
        XCTAssertEqual(closed.selectedCommentActions, [:], "a closed item draws no buttons, so marks none")
        await closed.chooseCommentAction(commentID: "ic_ask", label: "Wait")
        XCTAssertTrue(closedSync.comments.isEmpty)
    }

    /// Each question keeps its own answer: the journal's `chosen_action`
    /// per comment, a queued tap outranking it for ITS comment only, and
    /// the item's own selection untouched by either.
    func testEachCommentShowsItsOwnChoiceAndAQueuedTapOutranksTheJournal() async throws {
        let sync = Sync(); let store = Store()
        let thread = [asking("ic_a", chosen: "Go"), asking("ic_b", chosen: "Wait"), asking("ic_c"),
                      TrackerComment(id: "ic_d", itemID: "it_1", author: .user, body: "hello")]
        let vm = try await startedWithThread(thread, item: question(actions: ["Go", "Wait"]), sync: sync, store: store)
        XCTAssertEqual(vm.selectedCommentActions, ["ic_a": "Go", "ic_b": "Wait"])
        await vm.chooseCommentAction(commentID: "ic_a", label: "Go")
        XCTAssertTrue(sync.comments.isEmpty, "the already-chosen label is not re-sent")

        store.outboxCont?.yield([commentTapRow("L1", "Wait", replyTo: "ic_a")])
        try await waitUntil { vm.pendingComments.count == 1 }
        XCTAssertEqual(vm.selectedCommentActions, ["ic_a": "Wait", "ic_b": "Wait"])
        XCTAssertNil(vm.selectedAction, "a tap on a comment's button is never the item's own choice")
    }

    /// And the other way round: a queued tap on the item's own buttons
    /// marks no comment, even one offering the same label.
    func testAQueuedItemTapMarksNoComment() async throws {
        let sync = Sync(); let store = Store()
        let vm = try await startedWithThread([asking()], item: question(actions: ["Go", "Wait"]), sync: sync, store: store)
        store.outboxCont?.yield([tapRow("L1", "Go")])
        try await waitUntil { vm.pendingComments.count == 1 }
        XCTAssertEqual(vm.selectedAction, "Go")
        XCTAssertEqual(vm.selectedCommentActions, [:])
    }

    /// A choice or a queued tap naming a label the comment doesn't offer
    /// never shows.
    func testAChoiceTheCommentDoesNotOfferIsNotSelected() async throws {
        let sync = Sync(); let store = Store()
        let vm = try await startedWithThread([asking(actions: ["Yes"], chosen: "Go")], sync: sync, store: store)
        store.outboxCont?.yield([commentTapRow("L1", "Wait", replyTo: "ic_ask")])
        try await waitUntil { vm.pendingComments.count == 1 }
        XCTAssertEqual(vm.selectedCommentActions, [:])
    }

    /// Queued offline: selected from the moment it is enqueued, before the
    /// outbox stream reports the row, and a repeat tap queues nothing.
    func testAQueuedCommentTapStaysSelectedAndARepeatTapSendsNothing() async throws {
        let sync = Sync(); let store = Store()
        let vm = try await startedWithThread([asking()], sync: sync, store: store)
        sync.onEnqueue = { store.storedOutbox = [self.commentTapRow($0, "Go", replyTo: "ic_ask")] }
        await vm.chooseCommentAction(commentID: "ic_ask", label: "Go")
        XCTAssertEqual(vm.selectedCommentActions, ["ic_ask": "Go"])
        await vm.chooseCommentAction(commentID: "ic_ask", label: "Go")
        XCTAssertEqual(sync.actions, ["Go"])
    }

    func testADoubleCommentTapWhileTheFirstIsEnqueueingQueuesOnce() async throws {
        let sync = Sync(); let store = Store()
        let vm = try await startedWithThread([asking()], sync: sync, store: store)
        sync.onEnqueue = { store.storedOutbox = [self.commentTapRow($0, "Go", replyTo: "ic_ask")] }
        sync.holdEnqueue = true
        let first = Task { await vm.chooseCommentAction(commentID: "ic_ask", label: "Go") }
        try await waitUntil { sync.isEnqueueHeld }
        XCTAssertEqual(vm.selectedCommentActions, ["ic_ask": "Go"])
        await vm.chooseCommentAction(commentID: "ic_ask", label: "Go")
        sync.releaseEnqueue()
        await first.value
        XCTAssertEqual(sync.actions, ["Go"])
        XCTAssertEqual(vm.selectedCommentActions, ["ic_ask": "Go"])
    }

    /// Posted before the enqueue returned (online): the store's thread
    /// already carries the choice. Stale snapshots still in flight — an
    /// empty outbox, the thread from before the tap — never unselect it or
    /// let a duplicate through, and once the stream confirms the choice the
    /// in-flight marker is gone: a later change of mind made elsewhere
    /// shows as the journal reports it.
    func testAPostedCommentTapSurvivesStaleSnapshotsThenFollowsTheJournal() async throws {
        let sync = Sync(); let store = Store()
        let vm = try await startedWithThread([asking()], sync: sync, store: store)
        sync.onEnqueue = { _ in store.storedComments = [self.asking(chosen: "Go")] }   // row already drained
        await vm.chooseCommentAction(commentID: "ic_ask", label: "Go")
        XCTAssertEqual(vm.comments.first?.chosenAction, "Go", "the store's thread is taken at once")

        store.outboxCont?.yield([])                       // stale: before the row
        store.commentsCont?.yield([asking()])             // stale: before the choice
        try await waitUntil { vm.comments.first?.chosenAction == nil }
        XCTAssertEqual(vm.selectedCommentActions, ["ic_ask": "Go"], "a stale snapshot never unselects the tap")
        await vm.chooseCommentAction(commentID: "ic_ask", label: "Go")
        XCTAssertEqual(sync.actions, ["Go"], "and never lets a duplicate through")

        store.commentsCont?.yield([asking(chosen: "Go")])     // the stream confirms the tap
        try await waitUntil { vm.comments.first?.chosenAction == "Go" }
        store.commentsCont?.yield([asking(chosen: "Wait")])   // tapped again on another device
        try await waitUntil { vm.comments.first?.chosenAction == "Wait" }
        XCTAssertEqual(vm.selectedCommentActions, ["ic_ask": "Wait"], "no stale in-flight marker once the tap has settled")
    }

    /// A queued tap the drain drops (or re-sends as a typed reply) leaves
    /// the outbox without marking the asking comment: the button must not
    /// stay selected, and the label is tappable again.
    func testADroppedQueuedCommentTapIsNoLongerSelected() async throws {
        let sync = Sync(); let store = Store()
        let vm = try await startedWithThread([asking()], sync: sync, store: store)
        sync.onEnqueue = { store.storedOutbox = [self.commentTapRow($0, "Go", replyTo: "ic_ask")] }
        await vm.chooseCommentAction(commentID: "ic_ask", label: "Go")
        store.outboxCont?.yield(store.storedOutbox)                      // the stream shows the row
        try await waitUntil { !vm.pendingComments.isEmpty }
        store.storedOutbox = []
        store.outboxCont?.yield([])                                      // dropped: nothing marked
        try await waitUntil { vm.pendingComments.isEmpty }
        XCTAssertEqual(vm.selectedCommentActions, [:])
        await vm.chooseCommentAction(commentID: "ic_ask", label: "Go")
        XCTAssertEqual(sync.actions, ["Go", "Go"], "the label can be tapped again")
    }

    /// `testADroppedTapTheStreamNeverShowedIsNoLongerSelected`, for a
    /// comment's buttons.
    func testADroppedCommentTapTheStreamNeverShowedIsNoLongerSelected() async throws {
        let sync = Sync(); let store = Store()
        let vm = try await startedWithThread([asking()], sync: sync, store: store)
        sync.onEnqueue = { store.storedOutbox = [self.commentTapRow($0, "Go", replyTo: "ic_ask")] }
        await vm.chooseCommentAction(commentID: "ic_ask", label: "Go")
        store.storedOutbox = []
        store.outboxCont?.yield([])                                      // queued and dropped, one snapshot
        try await waitUntil { vm.pendingComments.isEmpty }
        XCTAssertEqual(vm.selectedCommentActions, [:])
        await vm.chooseCommentAction(commentID: "ic_ask", label: "Go")
        XCTAssertEqual(sync.actions, ["Go", "Go"], "the label can be tapped again")
    }

    func testAStaleSnapshotWhileACommentTapIsQueuedKeepsItSelected() async throws {
        let sync = Sync(); let store = Store()
        let vm = try await startedWithThread([asking()], sync: sync, store: store)
        sync.onEnqueue = { store.storedOutbox = [self.commentTapRow($0, "Go", replyTo: "ic_ask")] }
        await vm.chooseCommentAction(commentID: "ic_ask", label: "Go")
        store.outboxCont?.yield([])                                      // stale: before the row
        try await waitUntil { vm.pendingComments.isEmpty }
        XCTAssertEqual(vm.selectedCommentActions, ["ic_ask": "Go"])
        await vm.chooseCommentAction(commentID: "ic_ask", label: "Go")
        XCTAssertEqual(sync.actions, ["Go"], "no duplicate tap")
    }

    /// The agent replaced the comment's buttons while the tap was on its
    /// way: the in-flight marker yields to the thread.
    func testAnInFlightCommentTapYieldsWhenItsLabelIsWithdrawn() async throws {
        let sync = Sync(); let store = Store()
        let vm = try await startedWithThread([asking()], sync: sync, store: store)
        sync.onEnqueue = { _ in store.storedComments = [self.asking(chosen: "Go")] }
        await vm.chooseCommentAction(commentID: "ic_ask", label: "Go")
        store.commentsCont?.yield([asking(actions: ["Yes", "No"])])
        try await waitUntil { vm.comments.first?.actions == ["Yes", "No"] }
        XCTAssertEqual(vm.selectedCommentActions, [:])
        store.commentsCont?.yield([asking()])
        try await waitUntil { vm.comments.first?.actions == ["Go", "Wait"] }
        XCTAssertEqual(vm.selectedCommentActions, [:], "the marker did not outlive the withdrawal")
    }

    // MARK: Unsent reply kept on disk

    /// A fresh store over `directory`: the same folder read by a new
    /// process, as after the app restarts.
    private func unsentStore(_ directory: URL) -> UnsentReplyStore {
        UnsentReplyStore(directory: directory)
    }

    private func unsentDirectory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("unsent-\(UUID())", isDirectory: true)
    }

    /// Leaving the item keeps the reply: the text and the staged file are
    /// there when the item opens again, and the file is still on disk.
    func testLeavingTheItemKeepsTheReplyForTheNextVisit() async throws {
        let replies = unsentStore(unsentDirectory())
        let vm = ItemDetailViewModel(itemID: "it_1", store: Store(), api: API(), sync: Sync(), unsentReplies: replies)
        vm.start()
        vm.draft = "half a thought"
        await vm.attachFiles([try makeFile("a.png")])
        let copy = try XCTUnwrap(vm.stagedAttachments.first?.url)
        vm.stop()
        XCTAssertTrue(FileManager.default.fileExists(atPath: copy.path), "leaving the item doesn't delete the file")

        let again = ItemDetailViewModel(itemID: "it_1", store: Store(), api: API(), sync: Sync(), unsentReplies: replies)
        again.start()
        XCTAssertEqual(again.draft, "half a thought")
        XCTAssertEqual(again.stagedAttachments.map(\.filename), ["a.png"])
        let other = ItemDetailViewModel(itemID: "it_2", store: Store(), api: API(), sync: Sync(), unsentReplies: replies)
        XCTAssertEqual(other.draft, "", "each item has its own box")
        XCTAssertTrue(other.stagedAttachments.isEmpty)
        again.discardAttachments()
    }

    /// The reported bug: a voice note that fails to upload goes back in the
    /// reply. Leaving the item and restarting the app keeps it there, and
    /// Send then sends it with the typed text.
    func testAFailedVoiceNoteSurvivesLeavingTheItemAndARestart() async throws {
        let directory = unsentDirectory()
        let api = API(); api.failUpload = true
        let vm = ItemDetailViewModel(itemID: "it_1", store: Store(), api: api, sync: Sync(), unsentReplies: unsentStore(directory))
        vm.start()
        vm.draft = "listen to this"
        let message = await vm.sendVoiceNote(url: try makeRecording())
        XCTAssertEqual(message?.hasSuffix("it's back in the reply."), true, message ?? "nil")
        vm.stop()

        let sync = Sync(); let working = API()
        let relaunched = ItemDetailViewModel(itemID: "it_1", store: Store(), api: working, sync: sync,
                                             unsentReplies: unsentStore(directory))
        relaunched.start()
        XCTAssertEqual(relaunched.draft, "listen to this")
        XCTAssertEqual(relaunched.stagedAttachments.map(\.filename), ["voice-note.m4a"])
        let note = try XCTUnwrap(relaunched.stagedAttachments.first)
        XCTAssertEqual(try Data(contentsOf: note.url), Data("AUDIO".utf8))

        await relaunched.submitComment()
        XCTAssertEqual(sync.comments.first?.1, "listen to this")
        XCTAssertEqual(sync.comments.first?.2.map(\.name), ["voice-note.m4a"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: note.url.path))
        let after = ItemDetailViewModel(itemID: "it_1", store: Store(), api: API(), sync: Sync(), unsentReplies: unsentStore(directory))
        XCTAssertEqual(after.draft, "", "Send clears the saved box")
        XCTAssertTrue(after.stagedAttachments.isEmpty)
    }

    /// A send that fails after the item closed goes to the item's saved
    /// box, not the bin.
    func testASendFailingAfterTheItemClosedIsKeptForTheNextVisit() async throws {
        let replies = unsentStore(unsentDirectory())
        let api = API(); api.failUpload = true
        let vm = ItemDetailViewModel(itemID: "it_1", store: Store(), api: api, sync: Sync(), unsentReplies: replies)
        vm.start()
        vm.draft = "typed"
        await vm.attachFiles([try makeFile("a.png")])
        api.holdUpload = true
        let send = Task { await vm.submitComment() }
        try await waitUntil { api.isUploadHeld }
        vm.stop()
        api.releaseUpload()
        await send.value

        let again = ItemDetailViewModel(itemID: "it_1", store: Store(), api: API(), sync: Sync(), unsentReplies: replies)
        again.start()
        XCTAssertEqual(again.draft, "typed")
        XCTAssertEqual(again.stagedAttachments.map(\.filename), ["a.png"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(again.stagedAttachments.first).url.path))
        again.discardAttachments()
    }

    /// The item was opened again while the old page's send was still
    /// uploading: the failed reply lands in the page on screen, after what
    /// has been typed there.
    func testASendFailingAfterTheItemClosedLandsInThePageShowingItNow() async throws {
        let replies = unsentStore(unsentDirectory())
        let api = API(); api.failUpload = true
        let vm = ItemDetailViewModel(itemID: "it_1", store: Store(), api: api, sync: Sync(), unsentReplies: replies)
        vm.start()
        vm.draft = "first"
        await vm.attachFiles([try makeFile("a.png")])
        api.holdUpload = true
        let send = Task { await vm.submitComment() }
        try await waitUntil { api.isUploadHeld }
        vm.stop()

        let again = ItemDetailViewModel(itemID: "it_1", store: Store(), api: API(), sync: Sync(), unsentReplies: replies)
        again.start()
        XCTAssertEqual(again.draft, "", "the reply is still sending")
        again.draft = "second"
        api.releaseUpload()
        await send.value

        XCTAssertEqual(again.draft, "second\n\nfirst")
        XCTAssertEqual(again.stagedAttachments.map(\.filename), ["a.png"])
        again.discardAttachments()
    }

    /// The app stops while a reply uploads: the next launch puts it back in
    /// the box rather than losing it.
    func testAReplyStillUploadingWhenTheAppStopsComesBackAtTheNextLaunch() async throws {
        let directory = unsentDirectory()
        let api = API(); api.holdUpload = true
        let vm = ItemDetailViewModel(itemID: "it_1", store: Store(), api: api, sync: Sync(), unsentReplies: unsentStore(directory))
        vm.start()
        vm.draft = "in flight"
        await vm.attachFiles([try makeFile("a.png")])
        let send = Task { await vm.submitComment() }
        try await waitUntil { api.isUploadHeld }

        let relaunched = ItemDetailViewModel(itemID: "it_1", store: Store(), api: API(), sync: Sync(),
                                             unsentReplies: unsentStore(directory))
        XCTAssertEqual(relaunched.draft, "in flight")
        XCTAssertEqual(relaunched.stagedAttachments.map(\.filename), ["a.png"])

        api.failUpload = true
        api.releaseUpload()
        await send.value
    }

    /// A note stopped after its item's page closed goes alone: what waits
    /// in the box isn't sent with it, and stays there, once.
    func testANoteFromAClosedPageLeavesTheSavedBoxAlone() async throws {
        let replies = unsentStore(unsentDirectory())
        let sync = Sync()
        let vm = ItemDetailViewModel(itemID: "it_1", store: Store(), api: API(), sync: sync, unsentReplies: replies)
        vm.start()
        vm.draft = "typed"
        vm.stop()
        let message = await vm.sendVoiceNote(url: try makeRecording())
        XCTAssertNil(message)
        XCTAssertEqual(sync.comments.first?.1, "")
        XCTAssertEqual(sync.comments.first?.2.map(\.name), ["voice-note.m4a"])
        let again = ItemDetailViewModel(itemID: "it_1", store: Store(), api: API(), sync: Sync(), unsentReplies: replies)
        XCTAssertEqual(again.draft, "typed")
    }

    /// A page started again after stopping reads the box again, including
    /// a reply that came back to it meanwhile.
    func testStartingAgainReadsTheSavedBox() async throws {
        let replies = unsentStore(unsentDirectory())
        let vm = ItemDetailViewModel(itemID: "it_1", store: Store(), api: API(), sync: Sync(), unsentReplies: replies)
        vm.start()
        vm.draft = "mine"
        vm.stop()
        replies.giveBack(UnsentReply(text: "came back"), to: .item("it_1"), epoch: replies.epoch)
        vm.start()
        XCTAssertEqual(vm.draft, "mine\n\ncame back")
        vm.draft += "!"
        XCTAssertEqual(replies.reply(for: .item("it_1")).text, "mine\n\ncame back!")
        vm.stop()
    }

    /// ✕ removes a file from the saved box too.
    func testRemovingAnAttachmentRemovesItFromTheSavedBox() async throws {
        let replies = unsentStore(unsentDirectory())
        let vm = ItemDetailViewModel(itemID: "it_1", store: Store(), api: API(), sync: Sync(), unsentReplies: replies)
        vm.start()
        await vm.attachFiles([try makeFile("a.png"), try makeFile("b.png")])
        vm.removeAttachment(id: try XCTUnwrap(vm.stagedAttachments.first).id)
        vm.stop()
        let again = ItemDetailViewModel(itemID: "it_1", store: Store(), api: API(), sync: Sync(), unsentReplies: replies)
        XCTAssertEqual(again.stagedAttachments.map(\.filename), ["b.png"])
        again.discardAttachments()
    }

    /// Sign-out deletes every saved box and staged file, and a page of the
    /// old account that is still open can't save into the next one.
    func testSignOutWipesTheSavedBoxAndIgnoresLateWrites() async throws {
        let directory = unsentDirectory()
        let replies = unsentStore(directory)
        let vm = ItemDetailViewModel(itemID: "it_1", store: Store(), api: API(), sync: Sync(), unsentReplies: replies)
        vm.start()
        vm.draft = "old account"
        await vm.attachFiles([try makeFile("a.png")])
        let copy = try XCTUnwrap(vm.stagedAttachments.first?.url)
        replies.wipeAll()
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path))
        vm.draft = "typed after sign-out"
        let next = ItemDetailViewModel(itemID: "it_1", store: Store(), api: API(), sync: Sync(), unsentReplies: unsentStore(directory))
        XCTAssertEqual(next.draft, "")
        XCTAssertTrue(next.stagedAttachments.isEmpty)
    }

    func testCloseWithCommentPassesCommentThrough() async {
        let api = API(); let sync = Sync()
        let vm = ItemDetailViewModel(itemID: "it_1", store: Store(), api: api, sync: sync)
        await vm.close(resolution: .done, comment: "why")
        XCTAssertEqual(api.closes.first?.0, .done)
        XCTAssertEqual(api.closes.first?.1, "why")
    }
}

/// Polls `condition` until it's true or `timeout` elapses, throwing on
/// timeout instead of failing via a fixed sleep — used where a fixed sleep
/// would either be flaky (too short) or slow the suite down (too long).
private struct WaitTimeoutError: Error, CustomStringConvertible {
    var description: String { "condition not met before timeout" }
}
/// Main-actor: a nonisolated async helper runs on the global executor, so
/// `condition` read the view model off the main actor while it was writing.
@MainActor
private func waitUntil(timeout: TimeInterval = 2.0, pollInterval: UInt64 = 5_000_000,
                       _ condition: () -> Bool) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() {
        if Date() >= deadline { throw WaitTimeoutError() }
        try await Task.sleep(nanoseconds: pollInterval)
    }
}
