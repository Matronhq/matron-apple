import XCTest
import MatronEvents
import MatronModels
import MatronJournal
@testable import MatronViewModels

/// A reply of yours that waits on the agent's busy queue reads as queued in
/// the item thread, with the card's own Send now. The
/// bridge's `queued_release` card names the reply it holds (`item:
/// {item_id, comment_id}`) and its release row settles it.
@MainActor
final class ItemQueuedRepliesTests: XCTestCase {
    private static func event(_ seq: Int64, type: String, sender: String = "agent:lab-mac", payload: [String: Any]) -> JournalEvent {
        JournalEvent(seq: seq, convoID: "c1", ts: Date(timeIntervalSince1970: Double(seq)), sender: sender, type: type,
                     payloadData: try! JSONSerialization.data(withJSONObject: payload))
    }
    private static func card(_ seq: Int64, prompt: String, item: String = "it_1", comment: String?, sendOne: Bool = false,
                             sender: String = "agent:lab-mac") -> JournalEvent {
        var source: [String: Any] = ["item_id": item]
        if let comment { source["comment_id"] = comment }
        var actions: [[String: Any]] = [["id": "send"], ["id": "cancel"]]
        if sendOne { actions.insert(["id": "send_one"], at: 1) }
        return event(seq, type: JournalEventType.prompt, sender: sender, payload: [
            "kind": "queued_release", "prompt_id": prompt, "items": [["id": "\(prompt)::0", "text": "📌 Item #12"]],
            "actions": actions, "item": source,
        ])
    }
    private static func release(_ seq: Int64, prompt: String, action: String, sender: String = "agent:lab-mac") -> JournalEvent {
        event(seq, type: JournalEventType.promptReply, sender: sender,
              payload: ["kind": "queued_release", "prompt_id": prompt, "action": action])
    }

    // MARK: - Derivation

    func testOnlyALiveResendCardMakesItsReplyEditable() {
        func editableCard(_ seq: Int64, prompt: String, comment: String, mode: String?) -> JournalEvent {
            var payload: [String: Any] = [
                "kind": "queued_release", "prompt_id": prompt, "items": [["id": "\(prompt)::0", "text": "t"]],
                "actions": [["id": "send"], ["id": "cancel"]], "item": ["item_id": "it_1", "comment_id": comment],
            ]
            if let mode { payload["edit"] = ["mode": mode, "hold_seconds": 600] }
            return Self.event(seq, type: JournalEventType.prompt, payload: payload)
        }
        let rows = [
            editableCard(10, prompt: "pr_a", comment: "ic_live", mode: "resend"),
            editableCard(11, prompt: "pr_b", comment: "ic_gone", mode: "resend"),
            editableCard(12, prompt: "pr_c", comment: "ic_old", mode: nil),
            Self.release(20, prompt: "pr_b", action: "send"),
        ]
        XCTAssertEqual(ItemQueuedReplies.editable(rows: rows, itemID: "it_1"), ["ic_live"])
        XCTAssertEqual(ItemQueuedReplies.editable(rows: rows, itemID: "it_2"), [])
    }


    func testALiveCardMarksItsReplyQueuedWithTheCardsSeq() {
        let rows = [Self.card(10, prompt: "pr_a", comment: "ic_1", sendOne: true)]
        XCTAssertEqual(ItemQueuedReplies.derive(rows: rows, itemID: "it_1"),
                       ["ic_1": .queued(convoID: "c1", targetSeq: 10, offersSendOne: true)])
    }

    func testReleasesSettleTheReply() {
        let rows = [
            Self.card(10, prompt: "pr_sent", comment: "ic_sent"), Self.card(11, prompt: "pr_one", comment: "ic_one"),
            Self.card(12, prompt: "pr_cancel", comment: "ic_cancel"), Self.card(13, prompt: "pr_exp", comment: "ic_exp"),
            Self.release(20, prompt: "pr_sent", action: "send"), Self.release(21, prompt: "pr_one", action: "send_one"),
            Self.release(22, prompt: "pr_cancel", action: "cancel"), Self.release(23, prompt: "pr_exp", action: "expired"),
        ]
        XCTAssertEqual(ItemQueuedReplies.derive(rows: rows, itemID: "it_1"),
                       ["ic_cancel": .cancelled, "ic_exp": .notDelivered],
                       "delivered replies are absent: they read as sent, which they were")
    }

    func testTheEarliestReleaseWins() {
        let rows = [Self.card(10, prompt: "pr_a", comment: "ic_1"),
                    Self.release(20, prompt: "pr_a", action: "send"), Self.release(21, prompt: "pr_a", action: "expired")]
        XCTAssertEqual(ItemQueuedReplies.derive(rows: rows, itemID: "it_1"), [:],
                       "a boot reconcile's expired after a committed send must not unsend it")
    }

    func testOnlyThisItemsBridgeAuthoredCardsWithACommentCount() {
        let rows = [
            Self.card(10, prompt: "pr_other", item: "it_2", comment: "ic_2"),
            Self.card(11, prompt: "pr_filed", comment: nil), // a user-filed item: no comment to mark
            Self.card(12, prompt: "pr_forged", comment: "ic_1", sender: "user:alice"),
            Self.event(13, type: JournalEventType.prompt, payload: ["kind": "queued_release", "prompt_id": "pr_untagged"]),
            Self.event(14, type: JournalEventType.prompt, payload: ["question": "A or B?", "item": ["item_id": "it_1", "comment_id": "ic_9"]]),
        ]
        XCTAssertEqual(ItemQueuedReplies.derive(rows: rows, itemID: "it_1"), [:])
    }

    func testAReleaseFromAnyoneButTheBridgeIsIgnored() {
        let rows = [Self.card(10, prompt: "pr_a", comment: "ic_1"), Self.release(20, prompt: "pr_a", action: "send", sender: "user:alice")]
        XCTAssertEqual(ItemQueuedReplies.derive(rows: rows, itemID: "it_1"),
                       ["ic_1": .queued(convoID: "c1", targetSeq: 10, offersSendOne: false)])
    }

    func testSendNowPicksJustThisReplyWhenTheCardCan() {
        XCTAssertEqual(ItemQueuedReplies.sendNowChoice(offersSendOne: true), "send_one")
        XCTAssertEqual(ItemQueuedReplies.sendNowChoice(offersSendOne: false), "send")
    }

    // MARK: - View model

    private final class Store: ItemsStoreReading, @unchecked Sendable {
        var itemCont: AsyncStream<TrackerItem?>.Continuation?
        /// The thread and outbox every read and stream starts from.
        var thread: [TrackerComment] = []
        var outbox: [ItemOutboxRecord] = []
        func comments(itemID: String) throws -> [TrackerComment] { thread }
        func item(id: String) throws -> TrackerItem? { nil }
        func itemOutboxRows(itemID: String) throws -> [ItemOutboxRecord] { outbox }
        func itemSectionsStream(scope: ItemsScope) -> AsyncStream<ItemsIndexSections> { AsyncStream { _ in } }
        func itemStream(id: String) -> AsyncStream<TrackerItem?> { AsyncStream { self.itemCont = $0 } }
        func commentsStream(itemID: String) -> AsyncStream<[TrackerComment]> { AsyncStream { $0.yield(self.thread) } }
        func itemOutboxStream(itemID: String) -> AsyncStream<[ItemOutboxRecord]> { AsyncStream { $0.yield(self.outbox) } }
        func itemOutboxCreatesStream() -> AsyncStream<[ItemOutboxRecord]> { AsyncStream { _ in } }
    }
    private final class Sync: ItemsSyncing, @unchecked Sendable {
        private let lock = NSLock()
        private var _refetched: [String] = []
        private var _drains = 0
        private var _cancelled: [String] = []
        private var _cancelResult = OutboxCancelResult.cancelled
        var refetched: [String] { lock.withLock { _refetched } }
        var drains: Int { lock.withLock { _drains } }
        var cancelled: [String] { lock.withLock { _cancelled } }
        /// What `cancelQueuedComment` answers.
        var cancelResult: OutboxCancelResult {
            get { lock.withLock { _cancelResult } } set { lock.withLock { _cancelResult = newValue } }
        }
        func refresh(scope: ItemsScope) async -> ItemsRefreshOutcome { .succeeded }
        func refreshItem(id: String) async { lock.withLock { _refetched.append(id) } }
        func enqueueComment(itemID: String, localID: String, body: String, attachments: [TrackerAttachment], action: String?, replyTo: String?) async {}
        func queueComment(itemID: String, localID: String, body: String, attachments: [TrackerAttachment]) async -> Bool { true }
        private var _queued: [(body: String, replaces: String?, files: [String])] = []
        /// The typed replies queued, each with the reply it stands in for
        /// and its attachments' names.
        var queued: [(body: String, replaces: String?, files: [String])] { lock.withLock { _queued } }
        func queueComment(itemID: String, localID: String, body: String, attachments: [TrackerAttachment], replaces: String?) async -> Bool {
            lock.withLock { _queued.append((body, replaces, attachments.map(\.name))) }
            return true
        }
        func enqueueCreate(localID: String, _ new: NewItem) async -> Bool { true }
        func supportedStream() async -> AsyncStream<Bool> { AsyncStream { $0.yield(true) } }
        func drainOutbox() async { lock.withLock { _drains += 1 } }
        func cancelQueuedComment(localID: String) async -> OutboxCancelResult {
            lock.withLock { _cancelled.append(localID); return _cancelResult }
        }
    }
    private final class API: ItemsProviding, @unchecked Sendable {
        func uploadMedia(_ data: Data, contentType: String) async throws -> String { "blob-1" }
        func closeItem(id: String, resolution: ItemResolution, comment: String?) async throws -> TrackerItem { fatalError() }
        func reopenItem(id: String, comment: String?) async throws -> TrackerItem { fatalError() }
        func listItems(_ query: ItemsListQuery) async throws -> ItemsPage { fatalError() }
        func item(id: String) async throws -> (item: TrackerItem, comments: [TrackerComment]) { fatalError() }
        func createItem(_ new: NewItem, idempotencyKey: String?) async throws -> TrackerItem { fatalError() }
        func updateItem(id: String, _ patch: ItemPatch) async throws -> TrackerItem { fatalError() }
        func commentItem(id: String, body: String, attachments: [TrackerAttachment], action: String?, replyTo: String?, idempotencyKey: String?) async throws -> (item: TrackerItem, comment: TrackerComment?) { fatalError() }
        func rankItem(id: String, _ change: ItemRankChange) async throws -> TrackerItem { fatalError() }
    }
    private final class Cards: QueuedRepliesReading, @unchecked Sendable {
        private let lock = NSLock()
        private var rows: [JournalEvent] = []
        private var conts: [AsyncStream<[JournalEvent]>.Continuation] = []
        private var _asked: [String] = []
        var asked: [String] { lock.withLock { _asked } }
        func queuedReleaseEventsStream(convoID: String) -> AsyncStream<[JournalEvent]> {
            AsyncStream { cont in
                let now = self.lock.withLock { () -> [JournalEvent] in
                    self._asked.append(convoID); self.conts.append(cont); return self.rows
                }
                cont.yield(now)
            }
        }
        func land(_ rows: [JournalEvent]) {
            let conts = lock.withLock { () -> [AsyncStream<[JournalEvent]>.Continuation] in self.rows = rows; return self.conts }
            for c in conts { c.yield(rows) }
        }
    }
    private final class Release: QueuedReplySending, @unchecked Sendable {
        private let lock = NSLock()
        private var _sent: [(String, Int64, String)] = []
        private var _fail = false
        var sent: [(String, Int64, String)] { lock.withLock { _sent } }
        var fail: Bool { get { lock.withLock { _fail } } set { lock.withLock { _fail = newValue } } }
        struct Offline: Error {}
        /// Runs while a release is on its way, before it returns.
        var onSend: (@Sendable () async -> Void)?
        func sendQueuedRelease(convoID: String, targetSeq: Int64, choice: String) async throws {
            let f = lock.withLock { () -> Bool in _sent.append((convoID, targetSeq, choice)); return _fail }
            if f { throw Offline() }
            await onSend?()
        }
    }

    private final class Follower: QueuedRepliesFollowing, @unchecked Sendable {
        private let lock = NSLock()
        private var _followed: [(UUID, String)] = []
        private var _unfollowed: [UUID] = []
        /// Whether the device needs the hold: `true` on "For you only".
        private var _takes: Bool
        var takes: Bool { get { lock.withLock { _takes } } set { lock.withLock { _takes = newValue } } }
        init(takes: Bool) { _takes = takes }
        var followed: [(UUID, String)] { lock.withLock { _followed } }
        var unfollowed: [UUID] { lock.withLock { _unfollowed } }
        func followConversation(_ token: UUID, convoID: String) async -> Bool {
            lock.withLock { _followed.append((token, convoID)) }
            return takes
        }
        func unfollowConversation(_ token: UUID) async { lock.withLock { _unfollowed.append(token) } }
    }

    private static let item = TrackerItem(id: "it_1", num: 12, kind: .question, state: .open, resolution: nil, awaiting: .agent,
                                          title: "Which auth?", body: "", labels: [], links: [], originConvoID: "c1")

    private func make(cards: Cards = Cards(), release: Release? = Release(), store: Store = Store(),
                      sync: Sync = Sync(), unsentReplies: UnsentReplyStore? = nil,
                      follower: Follower? = nil) async throws -> (ItemDetailViewModel, Store, Sync) {
        let vm = ItemDetailViewModel(itemID: "it_1", store: store, api: API(), sync: sync, queuedCards: cards, queuedRelease: release,
                                     queuedFollow: follower, unsentReplies: unsentReplies)
        vm.start()
        try await waitUntil { sync.refetched == ["it_1"] && store.itemCont != nil }
        store.itemCont?.yield(Self.item)
        try await waitUntil { vm.item != nil }
        return (vm, store, sync)
    }

    private struct TimedOut: Error {}
    private func waitUntil(_ cond: @escaping () -> Bool, timeout: TimeInterval = 2,
                           file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !cond() {
            if Date() > deadline { XCTFail("timed out waiting", file: file, line: line); throw TimedOut() }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    func testTheThreadFollowsTheOriginConversationsCardsLive() async throws {
        let cards = Cards()
        let (vm, _, _) = try await make(cards: cards)
        try await waitUntil { cards.asked == ["c1"] }
        XCTAssertEqual(vm.queuedReplies, [:])
        cards.land([Self.card(10, prompt: "pr_a", comment: "ic_1", sendOne: true)])
        try await waitUntil { vm.queuedReplies["ic_1"] != nil }
        XCTAssertEqual(vm.queuedReplies["ic_1"], .queued(convoID: "c1", targetSeq: 10, offersSendOne: true))
        cards.land([Self.card(10, prompt: "pr_a", comment: "ic_1", sendOne: true), Self.release(11, prompt: "pr_a", action: "send")])
        try await waitUntil { vm.queuedReplies.isEmpty }
    }

    /// "For you only": the journal sends the origin conversation's cards
    /// only while this device views it, so the open thread holds it, and
    /// lets go of the same hold when it closes.
    func testTheOpenThreadHoldsItsOriginConversationAndLetsGoOnLeaving() async throws {
        let follower = Follower(takes: true)
        let (vm, _, _) = try await make(follower: follower)
        try await waitUntil { follower.followed.count == 1 }
        XCTAssertEqual(follower.followed.map(\.1), ["c1"])
        XCTAssertEqual(follower.unfollowed, [])
        vm.stop()
        try await waitUntil { follower.unfollowed.count == 1 }
        XCTAssertEqual(follower.unfollowed, follower.followed.map(\.0), "the hold it took, and only that one")
    }

    /// "Everything" (or the Coordinator's conversation): the device already
    /// gets the cards, so the engine takes no hold and none is let go.
    func testAConversationAlreadyCarriedIsNeverLetGo() async throws {
        let follower = Follower(takes: false)
        let (vm, _, _) = try await make(follower: follower)
        try await waitUntil { follower.followed.count == 1 }
        vm.stop()
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(follower.unfollowed, [])
    }

    /// Asking again for the conversation already held takes no second
    /// hold; a hold refused earlier is asked for again; an empty origin (an
    /// item with no owner conversation here) is never followed.
    func testTheOriginFollowAsksAgainOnlyWhenItHoldsNothing() async throws {
        let follower = Follower(takes: false)
        let follow = OriginConversationFollow(follower)
        follow.follow("")
        follow.follow("c1")
        try await waitUntil { follower.followed.count == 1 }
        follower.takes = true
        follow.follow("c1")
        try await waitUntil { follower.followed.count == 2 }
        follow.follow("c1")
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(follower.followed.map(\.1), ["c1", "c1"], "held now, so not asked a third time")
        follow.follow(nil)
        try await waitUntil { follower.unfollowed.count == 1 }
        XCTAssertEqual(follower.unfollowed, [follower.followed[1].0])
    }

    func testSendNowAnswersTheCardAndShowsSendingUntilTheReleaseLands() async throws {
        let cards = Cards(); let release = Release()
        let (vm, _, _) = try await make(cards: cards, release: release)
        cards.land([Self.card(10, prompt: "pr_a", comment: "ic_1", sendOne: true)])
        try await waitUntil { vm.queuedReplies["ic_1"] != nil }
        let tap = Task { await vm.sendQueuedReplyNow(commentID: "ic_1") }
        try await waitUntil { release.sent.count == 1 }
        XCTAssertEqual(release.sent.map(\.0), ["c1"]); XCTAssertEqual(release.sent.map(\.1), [10])
        XCTAssertEqual(release.sent.map(\.2), ["send_one"])
        XCTAssertEqual(vm.queuedReplies["ic_1"], .sending, "until the bridge's release row says what happened")
        defer { tap.cancel() }
        cards.land([Self.card(10, prompt: "pr_a", comment: "ic_1", sendOne: true), Self.release(11, prompt: "pr_a", action: "send_one")])
        try await waitUntil { vm.queuedReplies.isEmpty }
    }

    func testAFailedSendNowStaysQueuedAndTappable() async throws {
        let cards = Cards(); let release = Release(); release.fail = true
        let (vm, _, _) = try await make(cards: cards, release: release)
        cards.land([Self.card(10, prompt: "pr_a", comment: "ic_1")])
        try await waitUntil { vm.queuedReplies["ic_1"] != nil }
        await vm.sendQueuedReplyNow(commentID: "ic_1")
        guard case .sendFailed(let convo, let seq, let one, _) = vm.queuedReplies["ic_1"] else {
            return XCTFail("expected sendFailed, got \(String(describing: vm.queuedReplies["ic_1"]))")
        }
        XCTAssertEqual(convo, "c1"); XCTAssertEqual(seq, 10); XCTAssertFalse(one)
        release.fail = false
        vm.sendNowConfirmTimeout = .milliseconds(50)
        await vm.sendQueuedReplyNow(commentID: "ic_1")
        XCTAssertEqual(release.sent.map(\.2), ["send", "send"], "a card without send_one releases the queue")
        guard case .sendFailed(_, _, _, let reason) = vm.queuedReplies["ic_1"] else {
            return XCTFail("a tap the bridge never confirmed must come back tappable")
        }
        XCTAssertTrue(reason.contains("hasn't confirmed"))
    }

    func testCancelledAndUnqueuedRepliesOfferNothingToSend() async throws {
        let cards = Cards(); let release = Release()
        let (vm, _, _) = try await make(cards: cards, release: release)
        cards.land([Self.card(10, prompt: "pr_a", comment: "ic_1"), Self.release(11, prompt: "pr_a", action: "cancel")])
        try await waitUntil { vm.queuedReplies["ic_1"] != nil }
        XCTAssertEqual(vm.queuedReplies["ic_1"], .cancelled)
        await vm.sendQueuedReplyNow(commentID: "ic_1")
        await vm.sendQueuedReplyNow(commentID: "ic_nope")
        XCTAssertTrue(release.sent.isEmpty)
    }

    func testWithoutAReleaserSendNowDoesNothing() async throws {
        let cards = Cards()
        let (vm, _, _) = try await make(cards: cards, release: nil)
        cards.land([Self.card(10, prompt: "pr_a", comment: "ic_1")])
        try await waitUntil { vm.queuedReplies["ic_1"] != nil }
        await vm.sendQueuedReplyNow(commentID: "ic_1")
        XCTAssertEqual(vm.queuedReplies["ic_1"], .queued(convoID: "c1", targetSeq: 10, offersSendOne: false))
    }

    func testSendNowOnAnOutboxReplyDrainsTheOutboxAtOnce() async throws {
        let (vm, _, sync) = try await make()
        await vm.sendPendingNow()
        XCTAssertEqual(sync.drains, 1)
    }

    /// A first tap's timeout must not fail a later tap still in flight —
    /// the item closed and reopened in between (the view model is kept by
    /// the Mac pane), and the reply was tapped again.
    func testAnEarlierTapsTimeoutLeavesALaterTapAlone() async throws {
        let cards = Cards(); let release = Release()
        let (vm, store, sync) = try await make(cards: cards, release: release)
        cards.land([Self.card(10, prompt: "pr_a", comment: "ic_1")])
        try await waitUntil { vm.queuedReplies["ic_1"] != nil }
        vm.sendNowConfirmTimeout = .milliseconds(300)
        let first = Task { await vm.sendQueuedReplyNow(commentID: "ic_1") }
        try await waitUntil { release.sent.count == 1 }
        vm.stop(); vm.start()
        try await waitUntil { sync.refetched.count == 2 }
        store.itemCont?.yield(Self.item)
        try await waitUntil { vm.queuedReplies["ic_1"] == .queued(convoID: "c1", targetSeq: 10, offersSendOne: false) }
        vm.sendNowConfirmTimeout = .seconds(30)
        let second = Task { await vm.sendQueuedReplyNow(commentID: "ic_1") }
        try await waitUntil { release.sent.count == 2 }
        await first.value // the first attempt's timeout has fired by now
        XCTAssertEqual(vm.queuedReplies["ic_1"], .sending, "the later tap is still waiting on its release")
        second.cancel()
    }

    // MARK: - Cancel

    func testCancelAnswersTheCardWithCancelAndShowsCancellingUntilTheReleaseLands() async throws {
        let cards = Cards(); let release = Release()
        let (vm, _, _) = try await make(cards: cards, release: release)
        cards.land([Self.card(10, prompt: "pr_a", comment: "ic_1", sendOne: true)])
        try await waitUntil { vm.queuedReplies["ic_1"] != nil }
        let tap = Task { await vm.cancelQueuedReply(commentID: "ic_1") }
        defer { tap.cancel() }
        try await waitUntil { release.sent.count == 1 }
        XCTAssertEqual(release.sent.map(\.0), ["c1"]); XCTAssertEqual(release.sent.map(\.1), [10])
        XCTAssertEqual(release.sent.map(\.2), ["cancel"], "the card's own cancel withdraws just this reply, send_one card or not")
        XCTAssertEqual(vm.queuedReplies["ic_1"], .cancelling)
        cards.land([Self.card(10, prompt: "pr_a", comment: "ic_1", sendOne: true), Self.release(11, prompt: "pr_a", action: "cancel")])
        try await waitUntil { vm.queuedReplies["ic_1"] == .cancelled }
    }

    func testAnUnconfirmedCancelComesBackStillQueuedAndTappable() async throws {
        let cards = Cards(); let release = Release()
        let (vm, _, _) = try await make(cards: cards, release: release)
        cards.land([Self.card(10, prompt: "pr_a", comment: "ic_1")])
        try await waitUntil { vm.queuedReplies["ic_1"] != nil }
        vm.sendNowConfirmTimeout = .milliseconds(50)
        await vm.cancelQueuedReply(commentID: "ic_1")
        guard case .sendFailed(_, let seq, _, let reason) = vm.queuedReplies["ic_1"] else {
            return XCTFail("expected sendFailed, got \(String(describing: vm.queuedReplies["ic_1"]))")
        }
        XCTAssertEqual(seq, 10)
        XCTAssertTrue(reason.contains("hasn't confirmed the cancel"))
        // Still on the queue, so both buttons apply again.
        release.fail = true
        await vm.cancelQueuedReply(commentID: "ic_1")
        guard case .sendFailed(_, _, _, let offline) = vm.queuedReplies["ic_1"] else { return XCTFail("still queued") }
        XCTAssertTrue(offline.contains("Couldn't reach the journal"))
        XCTAssertEqual(release.sent.map(\.2), ["cancel", "cancel"])
    }

    func testOnlyAQueuedReplyCanBeCancelled() async throws {
        let cards = Cards(); let release = Release()
        let (vm, _, _) = try await make(cards: cards, release: release)
        cards.land([Self.card(10, prompt: "pr_a", comment: "ic_1"), Self.release(11, prompt: "pr_a", action: "expired")])
        try await waitUntil { vm.queuedReplies["ic_1"] == .notDelivered }
        await vm.cancelQueuedReply(commentID: "ic_1")
        await vm.cancelQueuedReply(commentID: "ic_nope")
        XCTAssertTrue(release.sent.isEmpty)
    }

    private static func reply(_ id: String, body: String) -> TrackerComment {
        TrackerComment(id: id, itemID: "it_1", author: .user, body: body, createdAt: Date(timeIntervalSince1970: 1))
    }

    func testEditAndResendPutsANeverDeliveredReplysTextInTheReplyBox() async throws {
        let cards = Cards(); let store = Store()
        store.thread = [Self.reply("ic_1", body: "Use OAuth"), Self.reply("ic_2", body: "Still queued")]
        let (vm, _, _) = try await make(cards: cards, store: store)
        try await waitUntil { vm.comments.count == 2 }
        cards.land([Self.card(10, prompt: "pr_a", comment: "ic_1"), Self.release(11, prompt: "pr_a", action: "cancel"),
                    Self.card(12, prompt: "pr_b", comment: "ic_2")])
        try await waitUntil { vm.queuedReplies.count == 2 }
        vm.editAndResend(commentID: "ic_2")
        XCTAssertEqual(vm.draft, "", "a reply still queued can still be sent as it is")
        vm.editAndResend(commentID: "ic_1")
        XCTAssertEqual(vm.draft, "Use OAuth")
        vm.draft = "Actually  "
        vm.editAndResend(commentID: "ic_1")
        XCTAssertEqual(vm.draft, "Actually\n\nUse OAuth", "never over what's already typed")
        vm.editAndResend(commentID: "ic_1")
        XCTAssertEqual(vm.draft, "Actually\n\nUse OAuth", "a second tap doesn't paste it twice")
    }

    private static func resendCard(_ seq: Int64, prompt: String, comment: String) -> JournalEvent {
        event(seq, type: JournalEventType.prompt, payload: [
            "kind": "queued_release", "prompt_id": prompt, "items": [["id": "\(prompt)::0", "text": "📌 Item #12"]],
            "actions": [["id": "send"], ["id": "cancel"]], "item": ["item_id": "it_1", "comment_id": comment],
            "edit": ["mode": "resend", "hold_seconds": 600],
        ])
    }

    func testEditHoldsTheQueuedReplyAndPutsItsTextInTheReplyBox_sendingCancelsTheOriginalFirst() async throws {
        let cards = Cards(); let release = Release(); let store = Store()
        store.thread = [Self.reply("ic_1", body: "Use OAuth")]
        let (vm, _, _) = try await make(cards: cards, release: release, store: store)
        try await waitUntil { vm.comments.count == 1 }
        cards.land([Self.resendCard(10, prompt: "pr_a", comment: "ic_1")])
        try await waitUntil { vm.editableQueuedReplies == ["ic_1"] }
        vm.draft = "half a thought"
        await vm.editQueuedReply(commentID: "ic_1")
        XCTAssertEqual(release.sent.map(\.2), ["edit"])
        XCTAssertEqual(release.sent.map(\.1), [10])
        XCTAssertEqual(vm.editingQueuedReplyID, "ic_1")
        XCTAssertEqual(vm.draft, "Use OAuth")
        vm.draft = "Use OAuth with PKCE"
        let send = Task { await vm.submitComment() }
        try await waitUntil { release.sent.count == 2 }
        XCTAssertEqual(release.sent.map(\.2), ["edit", "cancel"], "the original is withdrawn before the edit goes")
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(vm.draft, "Use OAuth with PKCE", "nothing is posted until the bridge confirms the cancel")
        cards.land([Self.resendCard(10, prompt: "pr_a", comment: "ic_1"), Self.release(11, prompt: "pr_a", action: "cancel")])
        await send.value
        XCTAssertNil(vm.editingQueuedReplyID)
        XCTAssertEqual(vm.draft, "")
        XCTAssertEqual(vm.queuedReplies["ic_1"], .cancelled)
        XCTAssertNil(vm.error)
    }

    /// A reply that comes back while Edit is open (an earlier page's send
    /// failed) is held aside: it isn't sent with the edit, it is saved
    /// meanwhile, and it is in the box once the edit has gone.
    func testAReplyComingBackDuringAnEditIsKeptOutOfTheEdit() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("unsent-\(UUID())")
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let replies = UnsentReplyStore(directory: directory)
        let cards = Cards(); let release = Release(); let store = Store(); let sync = Sync()
        store.thread = [Self.reply("ic_1", body: "Use OAuth")]
        let (vm, _, _) = try await make(cards: cards, release: release, store: store, sync: sync, unsentReplies: replies)
        try await waitUntil { vm.comments.count == 1 }
        cards.land([Self.resendCard(10, prompt: "pr_a", comment: "ic_1")])
        try await waitUntil { vm.editableQueuedReplies == ["ic_1"] }
        vm.draft = "typed before"
        await vm.editQueuedReply(commentID: "ic_1")
        vm.draft = "Use OAuth with PKCE"

        vm.takeBack(UnsentReply(text: "came back"))
        XCTAssertEqual(vm.draft, "Use OAuth with PKCE")
        XCTAssertEqual(UnsentReplyStore(directory: directory).reply(for: .item("it_1")).text, "typed before\n\ncame back")

        let send = Task { await vm.submitComment() }
        try await waitUntil { release.sent.count == 2 }
        cards.land([Self.resendCard(10, prompt: "pr_a", comment: "ic_1"), Self.release(11, prompt: "pr_a", action: "cancel")])
        await send.value
        XCTAssertEqual(sync.queued.map(\.body), ["Use OAuth with PKCE"])
        XCTAssertEqual(vm.draft, "came back")
        XCTAssertEqual(UnsentReplyStore(directory: directory).reply(for: .item("it_1")).text, "came back")
    }

    /// Leaving the item mid-edit ends the edit on that page: a voice note
    /// it still sends goes as a reply of its own, and never withdraws or
    /// stands in for the queued reply.
    func testAVoiceNoteFromAPageClosedMidEditDoesNotReplaceTheQueuedReply() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("unsent-\(UUID())")
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let cards = Cards(); let release = Release(); let store = Store(); let sync = Sync()
        store.thread = [Self.reply("ic_1", body: "Use OAuth")]
        let (vm, _, _) = try await make(cards: cards, release: release, store: store, sync: sync,
                                        unsentReplies: UnsentReplyStore(directory: directory))
        try await waitUntil { vm.comments.count == 1 }
        cards.land([Self.resendCard(10, prompt: "pr_a", comment: "ic_1")])
        try await waitUntil { vm.editableQueuedReplies == ["ic_1"] }
        await vm.editQueuedReply(commentID: "ic_1")
        vm.stop()
        XCTAssertNil(vm.editingQueuedReplyID)

        let recording = FileManager.default.temporaryDirectory.appendingPathComponent("v-\(UUID()).m4a")
        try Data("AUDIO".utf8).write(to: recording)
        let message = await vm.sendVoiceNote(url: recording)
        XCTAssertNil(message)
        XCTAssertEqual(release.sent.map(\.2), ["edit"], "nothing withdrew the queued reply")
        XCTAssertEqual(sync.queued.map(\.replaces), [nil])
        XCTAssertEqual(sync.queued.map(\.body), [""])
    }

    // MARK: - An edit takes the cancelled reply's place

    func testAnEditedReplyIsQueuedNamingTheCancelledReplyItReplaces() async throws {
        let cards = Cards(); let release = Release(); let store = Store(); let sync = Sync()
        store.thread = [Self.reply("ic_1", body: "Use OAuth")]
        let (vm, _, _) = try await make(cards: cards, release: release, store: store, sync: sync)
        try await waitUntil { vm.comments.count == 1 }
        cards.land([Self.resendCard(10, prompt: "pr_a", comment: "ic_1")])
        try await waitUntil { vm.editableQueuedReplies == ["ic_1"] }
        await vm.editQueuedReply(commentID: "ic_1")
        vm.draft = "Use OAuth with PKCE"
        let send = Task { await vm.submitComment() }
        try await waitUntil { release.sent.count == 2 }
        cards.land([Self.resendCard(10, prompt: "pr_a", comment: "ic_1"), Self.release(11, prompt: "pr_a", action: "cancel")])
        await send.value
        XCTAssertEqual(sync.queued.map(\.body), ["Use OAuth with PKCE"])
        XCTAssertEqual(sync.queued.map(\.replaces), ["ic_1"])
        XCTAssertNil(vm.replacingCommentID, "the next reply is a reply of its own")
        vm.draft = "And another thing"
        await vm.submitComment()
        XCTAssertEqual(sync.queued.map(\.replaces), ["ic_1", nil])
    }

    func testEditAndResendOnACancelledReplyReplacesIt_oneWhoseSessionEndedDoesNot() async throws {
        let cards = Cards(); let store = Store(); let sync = Sync()
        store.thread = [Self.reply("ic_1", body: "Use OAuth"), Self.reply("ic_2", body: "Use SAML")]
        let (vm, _, _) = try await make(cards: cards, store: store, sync: sync)
        try await waitUntil { vm.comments.count == 2 }
        cards.land([Self.card(10, prompt: "pr_a", comment: "ic_1"), Self.release(11, prompt: "pr_a", action: "cancel"),
                    Self.card(12, prompt: "pr_b", comment: "ic_2"), Self.release(13, prompt: "pr_b", action: "expired")])
        try await waitUntil { vm.queuedReplies.count == 2 }
        vm.editAndResend(commentID: "ic_2")
        XCTAssertNil(vm.replacingCommentID, "a reply that was never withdrawn stays in the thread")
        await vm.submitComment()
        vm.editAndResend(commentID: "ic_1")
        XCTAssertEqual(vm.replacingCommentID, "ic_1")
        await vm.submitComment()
        XCTAssertEqual(sync.queued.map(\.replaces), [nil, "ic_1"])
    }

    func testTheThreadLeavesOutACancelledReplyItsEditReplaced() async throws {
        let store = Store()
        store.thread = [Self.reply("ic_1", body: "Use OAuth"),
                        TrackerComment(id: "ic_2", itemID: "it_1", author: .user, body: "Use OAuth with PKCE", replaces: "ic_1")]
        let (vm, _, _) = try await make(store: store)
        try await waitUntil { vm.comments.count == 2 }
        XCTAssertEqual(vm.threadComments.map(\.id), ["ic_2"])
        XCTAssertEqual(vm.threadLoadedCommentCount, 1)
    }

    func testAnEditStillWaitingInTheOutboxAlreadyHidesTheReplyItReplaces() async throws {
        let store = Store()
        store.thread = [Self.reply("ic_1", body: "Use OAuth")]
        store.outbox = [ItemOutboxRecord(localID: "L1", itemID: "it_1", op: "comment",
                                         payloadJSON: #"{"body":"Use OAuth with PKCE","attachments":[],"replaces":"ic_1"}"#,
                                         createdAt: 1, attempts: 1, lastError: "Server error (HTTP 502).")]
        let (vm, _, sync) = try await make(store: store)
        try await waitUntil { vm.comments.count == 1 && vm.pendingComments.count == 1 }
        XCTAssertEqual(vm.threadComments, [], "one reply on screen: the edit, waiting to send")
        // Cancelling the waiting edit brings the original back, and the
        // text is still an edit of it.
        store.outbox = []
        await vm.cancelPendingReply(localID: "L1")
        XCTAssertEqual(sync.cancelled, ["L1"])
        XCTAssertEqual(vm.threadComments.map(\.id), ["ic_1"])
        XCTAssertEqual(vm.draft, "Use OAuth with PKCE")
        XCTAssertEqual(vm.replacingCommentID, "ic_1")
    }

    func testAnEditCancelledFromElsewhereStillTakesTheCancelledReplysPlace() async throws {
        let cards = Cards(); let release = Release(); let store = Store(); let sync = Sync()
        store.thread = [Self.reply("ic_1", body: "Use OAuth")]
        let (vm, _, _) = try await make(cards: cards, release: release, store: store, sync: sync)
        try await waitUntil { vm.comments.count == 1 }
        cards.land([Self.resendCard(10, prompt: "pr_a", comment: "ic_1")])
        try await waitUntil { vm.editableQueuedReplies == ["ic_1"] }
        await vm.editQueuedReply(commentID: "ic_1")
        vm.draft = "Use OAuth with PKCE"
        // Cancelled on the card in the conversation, not by Send here.
        cards.land([Self.resendCard(10, prompt: "pr_a", comment: "ic_1"), Self.release(11, prompt: "pr_a", action: "cancel")])
        try await waitUntil { vm.editingQueuedReplyID == nil }
        XCTAssertEqual(vm.replacingCommentID, "ic_1")
        await vm.submitComment()
        XCTAssertEqual(sync.queued.map(\.replaces), ["ic_1"])
        XCTAssertEqual(release.sent.map(\.2), ["edit"], "nothing left to cancel")
    }

    func testACancelWhileTheHoldIsOnItsWayStillPutsTheTextInTheBox() async throws {
        let cards = Cards(); let release = Release(); let store = Store(); let sync = Sync()
        store.thread = [Self.reply("ic_1", body: "Use OAuth")]
        let (vm, _, _) = try await make(cards: cards, release: release, store: store, sync: sync)
        try await waitUntil { vm.comments.count == 1 }
        cards.land([Self.resendCard(10, prompt: "pr_a", comment: "ic_1")])
        try await waitUntil { vm.editableQueuedReplies == ["ic_1"] }
        vm.draft = "By the way"
        let cancelled = [Self.resendCard(10, prompt: "pr_a", comment: "ic_1"), Self.release(11, prompt: "pr_a", action: "cancel")]
        release.onSend = {
            cards.land(cancelled)
            // Long enough for the view model to take the release in.
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        let edit = Task { await vm.editQueuedReply(commentID: "ic_1") }
        try await waitUntil { vm.replacingCommentID == "ic_1" }
        XCTAssertEqual(vm.draft, "By the way\n\nUse OAuth", "in the box as soon as it is the reply being replaced, before the hold returns")
        await edit.value
        XCTAssertEqual(vm.draft, "By the way\n\nUse OAuth", "and not pasted twice")
    }

    func testAnEditCarriesTheFilesOfTheReplyItReplaces() async throws {
        let cards = Cards(); let store = Store(); let sync = Sync()
        let file = TrackerAttachment(blobRef: "blob_1", mime: "application/pdf", name: "plan.pdf", size: 10)
        store.thread = [TrackerComment(id: "ic_1", itemID: "it_1", author: .user, body: "See the plan", attachments: [file])]
        let (vm, _, _) = try await make(cards: cards, store: store, sync: sync)
        try await waitUntil { vm.comments.count == 1 }
        cards.land([Self.card(10, prompt: "pr_a", comment: "ic_1"), Self.release(11, prompt: "pr_a", action: "cancel")])
        try await waitUntil { vm.queuedReplies["ic_1"] == .cancelled }
        vm.editAndResend(commentID: "ic_1")
        vm.draft = "See the plan, page 2"
        await vm.submitComment()
        XCTAssertEqual(sync.queued.map(\.files), [["plan.pdf"]], "the hidden original's file is not lost")
        XCTAssertEqual(sync.queued.map(\.replaces), ["ic_1"])
    }

    func testACancelledReplyOfFilesAloneIsNotReplacedByTheNextReply() async throws {
        let cards = Cards(); let store = Store(); let sync = Sync()
        let file = TrackerAttachment(blobRef: "blob_1", mime: "application/pdf", name: "plan.pdf", size: 10)
        store.thread = [TrackerComment(id: "ic_1", itemID: "it_1", author: .user, body: "", attachments: [file])]
        let (vm, _, _) = try await make(cards: cards, store: store, sync: sync)
        try await waitUntil { vm.comments.count == 1 }
        cards.land([Self.card(10, prompt: "pr_a", comment: "ic_1"), Self.release(11, prompt: "pr_a", action: "cancel")])
        try await waitUntil { vm.queuedReplies["ic_1"] == .cancelled }
        vm.editAndResend(commentID: "ic_1")
        XCTAssertNil(vm.replacingCommentID, "nothing went into the box, so nothing is an edit of it")
        vm.draft = "Something else entirely"
        await vm.submitComment()
        XCTAssertEqual(sync.queued.map(\.replaces), [nil])
        XCTAssertEqual(sync.queued.map(\.files), [[]])
    }

    func testOnlyTheUsersOwnRepliesAreEverLeftOut() {
        let mine = Self.reply("ic_1", body: "Use OAuth")
        let agents = TrackerComment(id: "ic_2", itemID: "it_1", author: .agent, body: "Noted")
        XCTAssertEqual(ItemQueuedReplies.hidingReplaced([mine, agents], replaced: ["ic_1", "ic_2"]).map(\.id), ["ic_2"])
        XCTAssertEqual(ItemQueuedReplies.hidingReplaced([mine, agents], replaced: []).map(\.id), ["ic_1", "ic_2"])
    }

    func testACommentDecodesTheReplyItReplaces() {
        let json: [String: Any] = ["id": "ic_2", "item_id": "it_1", "author": "user", "kind": "comment", "body": "x",
                                   "created_at": 1_000, "replaces": "ic_1"]
        XCTAssertEqual(TrackerComment(json: json)?.replaces, "ic_1")
        var plain = json; plain["replaces"] = nil
        XCTAssertNil(TrackerComment(json: plain)?.replaces)
        let cached = ItemCommentRecord(TrackerComment(json: json)!).comment
        XCTAssertEqual(cached.replaces, "ic_1", "kept in the local cache")
    }

    func testAnUnconfirmedCancelKeepsTheEditInTheBoxAndTheReplyBeingEdited() async throws {
        let cards = Cards(); let release = Release(); let store = Store()
        store.thread = [Self.reply("ic_1", body: "Use OAuth")]
        let (vm, _, _) = try await make(cards: cards, release: release, store: store)
        vm.sendNowConfirmTimeout = .milliseconds(300)
        try await waitUntil { vm.comments.count == 1 }
        cards.land([Self.resendCard(10, prompt: "pr_a", comment: "ic_1")])
        try await waitUntil { vm.editableQueuedReplies == ["ic_1"] }
        await vm.editQueuedReply(commentID: "ic_1")
        vm.draft = "Use OAuth with PKCE"
        await vm.submitComment()
        XCTAssertEqual(vm.draft, "Use OAuth with PKCE")
        XCTAssertEqual(vm.editingQueuedReplyID, "ic_1")
        XCTAssertNotNil(vm.error)
    }

    func testCancelEditReleasesTheHoldAndGivesTheReplyBoxBack() async throws {
        let cards = Cards(); let release = Release(); let store = Store()
        store.thread = [Self.reply("ic_1", body: "Use OAuth")]
        let (vm, _, _) = try await make(cards: cards, release: release, store: store)
        try await waitUntil { vm.comments.count == 1 }
        cards.land([Self.resendCard(10, prompt: "pr_a", comment: "ic_1")])
        try await waitUntil { vm.editableQueuedReplies == ["ic_1"] }
        vm.draft = "half a thought"
        await vm.editQueuedReply(commentID: "ic_1")
        await vm.cancelQueuedReplyEdit()
        XCTAssertEqual(release.sent.map(\.2), ["edit", "edit_cancel"])
        XCTAssertNil(vm.editingQueuedReplyID)
        XCTAssertEqual(vm.draft, "half a thought")
    }

    func testAReplyThatLeavesTheQueueMidEditEndsTheEdit() async throws {
        let cards = Cards(); let release = Release(); let store = Store()
        store.thread = [Self.reply("ic_1", body: "Use OAuth")]
        let (vm, _, _) = try await make(cards: cards, release: release, store: store)
        try await waitUntil { vm.comments.count == 1 }
        cards.land([Self.resendCard(10, prompt: "pr_a", comment: "ic_1")])
        try await waitUntil { vm.editableQueuedReplies == ["ic_1"] }
        await vm.editQueuedReply(commentID: "ic_1")
        cards.land([Self.resendCard(10, prompt: "pr_a", comment: "ic_1"), Self.release(11, prompt: "pr_a", action: "send")])
        try await waitUntil { vm.editingQueuedReplyID == nil }
        XCTAssertNotNil(vm.error)
        XCTAssertEqual(vm.draft, "Use OAuth", "the edit stays in the box to send or clear")
    }

    /// A reply held aside during an edit joins the box however the edit
    /// ends: here its queued reply left the queue.
    func testAHeldReplyJoinsTheBoxWhenTheQueuedReplyLeavesMidEdit() async throws {
        let cards = Cards(); let release = Release(); let store = Store()
        store.thread = [Self.reply("ic_1", body: "Use OAuth")]
        let (vm, _, _) = try await make(cards: cards, release: release, store: store,
                                        unsentReplies: UnsentReplyStore(directory: unsentDirectory()))
        try await waitUntil { vm.comments.count == 1 }
        cards.land([Self.resendCard(10, prompt: "pr_a", comment: "ic_1")])
        try await waitUntil { vm.editableQueuedReplies == ["ic_1"] }
        await vm.editQueuedReply(commentID: "ic_1")
        vm.takeBack(UnsentReply(text: "came back"))
        XCTAssertEqual(vm.draft, "Use OAuth")
        cards.land([Self.resendCard(10, prompt: "pr_a", comment: "ic_1"), Self.release(11, prompt: "pr_a", action: "send")])
        try await waitUntil { vm.editingQueuedReplyID == nil }
        XCTAssertEqual(vm.draft, "Use OAuth\n\ncame back")
    }

    /// The queued reply is cancelled from elsewhere mid-edit: the edit
    /// takes its place, and a reply held aside stays apart from it.
    func testAHeldReplyStaysApartWhenTheQueuedReplyIsCancelledElsewhere() async throws {
        let cards = Cards(); let release = Release(); let store = Store(); let sync = Sync()
        let directory = unsentDirectory()
        store.thread = [Self.reply("ic_1", body: "Use OAuth")]
        let (vm, _, _) = try await make(cards: cards, release: release, store: store, sync: sync,
                                        unsentReplies: UnsentReplyStore(directory: directory))
        try await waitUntil { vm.comments.count == 1 }
        cards.land([Self.resendCard(10, prompt: "pr_a", comment: "ic_1")])
        try await waitUntil { vm.editableQueuedReplies == ["ic_1"] }
        await vm.editQueuedReply(commentID: "ic_1")
        vm.draft = "Use OAuth with PKCE"
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID())-note.png")
        try Data([1]).write(to: source)
        let file = try StagedAttachment.stage(moving: source, filename: "note.png")
        vm.takeBack(UnsentReply(text: "came back", attachments: [file]))
        XCTAssertTrue(vm.stagedAttachments.isEmpty, "the returned file is held aside")
        cards.land([Self.resendCard(10, prompt: "pr_a", comment: "ic_1"), Self.release(11, prompt: "pr_a", action: "cancel")])
        try await waitUntil { vm.editingQueuedReplyID == nil }
        XCTAssertEqual(vm.replacingCommentID, "ic_1")
        XCTAssertEqual(vm.draft, "Use OAuth with PKCE", "the held reply is not in the edit")
        XCTAssertTrue(vm.stagedAttachments.isEmpty)
        await vm.submitComment()
        XCTAssertEqual(sync.queued.map(\.body), ["Use OAuth with PKCE"])
        XCTAssertEqual(sync.queued.map(\.replaces), ["ic_1"])
        XCTAssertEqual(sync.queued.first?.files ?? ["?"], [], "the file didn't go with the edit")
        XCTAssertEqual(vm.draft, "came back")
        XCTAssertEqual(vm.stagedAttachments.map(\.filename), ["note.png"])
        let saved = UnsentReplyStore(directory: directory).reply(for: .item("it_1"))
        XCTAssertEqual(saved.text, "came back")
        XCTAssertEqual(saved.attachments.map(\.filename), ["note.png"])
        file.deleteStagedCopy()
    }

    /// Cancel edit: a held reply joins what was typed before Edit.
    func testAHeldReplyJoinsWhatWasTypedBeforeEditOnCancel() async throws {
        let cards = Cards(); let release = Release(); let store = Store()
        store.thread = [Self.reply("ic_1", body: "Use OAuth")]
        let (vm, _, _) = try await make(cards: cards, release: release, store: store,
                                        unsentReplies: UnsentReplyStore(directory: unsentDirectory()))
        try await waitUntil { vm.comments.count == 1 }
        cards.land([Self.resendCard(10, prompt: "pr_a", comment: "ic_1")])
        try await waitUntil { vm.editableQueuedReplies == ["ic_1"] }
        vm.draft = "typed before"
        await vm.editQueuedReply(commentID: "ic_1")
        vm.takeBack(UnsentReply(text: "came back"))
        await vm.cancelQueuedReplyEdit()
        XCTAssertEqual(vm.draft, "typed before\n\ncame back")
    }

    /// A reply that comes back while the edit's original is being withdrawn
    /// is held too: it isn't sent with the edit.
    func testAReplyComingBackWhileTheOriginalIsWithdrawnIsNotSentWithTheEdit() async throws {
        let cards = Cards(); let release = Release(); let store = Store(); let sync = Sync()
        store.thread = [Self.reply("ic_1", body: "Use OAuth")]
        let (vm, _, _) = try await make(cards: cards, release: release, store: store, sync: sync,
                                        unsentReplies: UnsentReplyStore(directory: unsentDirectory()))
        try await waitUntil { vm.comments.count == 1 }
        cards.land([Self.resendCard(10, prompt: "pr_a", comment: "ic_1")])
        try await waitUntil { vm.editableQueuedReplies == ["ic_1"] }
        await vm.editQueuedReply(commentID: "ic_1")
        vm.draft = "Use OAuth with PKCE"
        let send = Task { await vm.submitComment() }
        try await waitUntil { release.sent.count == 2 }
        vm.takeBack(UnsentReply(text: "came back"))
        cards.land([Self.resendCard(10, prompt: "pr_a", comment: "ic_1"), Self.release(11, prompt: "pr_a", action: "cancel")])
        await send.value
        XCTAssertEqual(sync.queued.map(\.body), ["Use OAuth with PKCE"])
        XCTAssertEqual(vm.draft, "came back")
    }

    private func unsentDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("unsent-\(UUID())")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testACardWithoutResendEditOffersNoEdit() async throws {
        let cards = Cards(); let release = Release(); let store = Store()
        store.thread = [Self.reply("ic_1", body: "Use OAuth")]
        let (vm, _, _) = try await make(cards: cards, release: release, store: store)
        try await waitUntil { vm.comments.count == 1 }
        cards.land([Self.card(10, prompt: "pr_a", comment: "ic_1")])
        try await waitUntil { vm.queuedReplies["ic_1"] != nil }
        await vm.editQueuedReply(commentID: "ic_1")
        XCTAssertTrue(release.sent.isEmpty)
        XCTAssertNil(vm.editingQueuedReplyID)
    }

    private static func outboxRow(_ localID: String, body: String, action: String? = nil) -> ItemOutboxRecord {
        var payload: [String: Any] = ["body": body, "attachments": [Any]()]
        if let action { payload["action"] = action }
        let json = String(data: try! JSONSerialization.data(withJSONObject: payload), encoding: .utf8)!
        return ItemOutboxRecord(localID: localID, itemID: "it_1", op: "comment", payloadJSON: json, createdAt: 0, attempts: 1, lastError: "offline")
    }

    func testCancellingAnOutboxReplyWithdrawsItAndReturnsItsTextToTheReplyBox() async throws {
        let store = Store(); let sync = Sync()
        store.outbox = [Self.outboxRow("L1", body: "Use OAuth"), Self.outboxRow("L2", body: "Yes", action: "Yes")]
        let (vm, _, _) = try await make(store: store, sync: sync)
        try await waitUntil { vm.pendingComments.count == 2 }
        await vm.cancelPendingReply(localID: "L1")
        await vm.cancelPendingReply(localID: "L1") // a double-click
        XCTAssertEqual(sync.cancelled, ["L1"], "the second tap finds nothing left to cancel")
        XCTAssertEqual(vm.pendingComments.map(\.localID), ["L2"], "gone at once, not on the stream's next delivery")
        XCTAssertEqual(vm.draft, "Use OAuth")
        XCTAssertEqual(sync.refetched, ["it_1", "it_1"], "refetched, in case an earlier attempt did land")
        await vm.cancelPendingReply(localID: "L2")
        XCTAssertEqual(vm.draft, "Use OAuth", "a queued tap's label is not a reply to edit")
        XCTAssertNil(vm.error)
    }

    func testAnOutboxReplyAlreadyBeingPostedStays() async throws {
        let store = Store(); let sync = Sync(); sync.cancelResult = .alreadySent
        store.outbox = [Self.outboxRow("L1", body: "Use OAuth")]
        let (vm, _, _) = try await make(store: store, sync: sync)
        try await waitUntil { vm.pendingComments.count == 1 }
        await vm.cancelPendingReply(localID: "L1")
        XCTAssertEqual(vm.pendingComments.map(\.localID), ["L1"])
        XCTAssertEqual(vm.draft, "")
        XCTAssertEqual(vm.error, "That reply is already on its way and can't be cancelled.")
        sync.cancelResult = .failed
        await vm.cancelPendingReply(localID: "L1")
        XCTAssertEqual(vm.pendingComments.map(\.localID), ["L1"])
        XCTAssertEqual(vm.error, "Couldn't cancel that reply. Try again.", "a store failure is not a reply on its way")
    }
}
