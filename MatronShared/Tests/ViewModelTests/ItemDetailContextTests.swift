import XCTest
import MatronModels
import MatronJournal
@testable import MatronViewModels

/// The item detail's context block: the item's mission and the
/// conversation that owns it — always, even when this device has no row for
/// it.
@MainActor
final class ItemDetailContextTests: XCTestCase {
    // MARK: - ItemContext.make

    private static func item(origin: String = "c-origin", missionID: String? = "m1", missionNum: Int? = 61,
                             originTitle: String? = nil) -> TrackerItem {
        TrackerItem(id: "it_1", num: 10_563, kind: .task, title: "Ship it", originConvoID: origin,
                    missionID: missionID, missionNum: missionNum, originConvoTitle: originTitle)
    }

    private static let mission = Mission(id: "m1", num: 61, title: "Launch the docs site", originConvoID: "c-origin")

    /// The tag a `[ab]` title makes on its own, with no box letter.
    private static let shortOnly = SessionTagInputs(boxLetter: nil, boxName: nil, sessionShort: "ab")

    func testTheMissionRowNamesTheMissionByNameThenTitle() {
        let byTitle = ItemContext.make(item: Self.item(), currentConvoID: nil, mission: Self.mission,
                                       ownerLabel: nil, ownerIsOpenable: true)
        XCTAssertEqual(byTitle.mission, .init(num: 61, label: "#61 Launch the docs site"))
        let named = Mission(id: "m1", num: 61, title: "Launch the docs site", originConvoID: "c-origin", name: "Docs")
        let byName = ItemContext.make(item: Self.item(), currentConvoID: nil, mission: named,
                                      ownerLabel: nil, ownerIsOpenable: true)
        XCTAssertEqual(byName.mission?.label, "#61 Docs")
    }

    func testAMissionThisDeviceDoesNotHaveIsNamedByNumber() {
        let context = ItemContext.make(item: Self.item(), currentConvoID: nil, mission: nil,
                                       ownerLabel: nil, ownerIsOpenable: true)
        XCTAssertEqual(context.mission, .init(num: 61, label: "Mission #61"))
    }

    func testAnItemWithNoMissionHasOnlyTheOwnerRow() {
        let context = ItemContext.make(item: Self.item(missionID: nil, missionNum: nil), currentConvoID: nil, mission: nil,
                                       ownerLabel: nil, ownerIsOpenable: true)
        XCTAssertEqual(context, ItemContext(owner: .init(id: "c-origin", label: "Conversation")))
    }

    func testTheOwnerRowIsAlwaysThereFallingBackToTheJournalTitleThenAGenericLabel() {
        let local = ItemContext.make(item: Self.item(originTitle: "[ab] Server"), currentConvoID: nil, mission: nil,
                                     ownerLabel: "dev-mac · [ab] Server", ownerIsOpenable: true)
        XCTAssertEqual(local.owner, .init(id: "c-origin", label: "dev-mac · [ab] Server", title: "Server", tag: Self.shortOnly))
        let server = ItemContext.make(item: Self.item(originTitle: "[ab] Server"), currentConvoID: nil, mission: nil,
                                      ownerLabel: nil, ownerIsOpenable: true)
        XCTAssertEqual(server.owner, .init(id: "c-origin", label: "[ab] Server", title: "Server", tag: Self.shortOnly))
        let unnamed = ItemContext.make(item: Self.item(), currentConvoID: nil, mission: nil,
                                       ownerLabel: nil, ownerIsOpenable: true)
        XCTAssertEqual(unnamed.owner, .init(id: "c-origin", label: "Conversation"))
    }

    func testAPendingOfferKeepsTheOwnerAndShowsEvenInsideTheOwningChat() {
        let offer = ItemHandover(state: .offered, toConvoID: "c-target", toConvoTitle: "Review changes",
                                 expiresAt: Date(timeIntervalSince1970: 60))
        let base = Self.item(missionID: nil, missionNum: nil, originTitle: "Original chat")
        let offered = TrackerItem(id: base.id, num: base.num, kind: base.kind, title: base.title,
                                  originConvoID: base.originConvoID, originConvoTitle: base.originConvoTitle, handover: offer)
        let outside = ItemContext.make(item: offered, currentConvoID: nil, mission: nil, ownerLabel: nil, ownerIsOpenable: true)
        XCTAssertEqual(outside.owner, .init(id: "c-origin", label: "Original chat"))
        XCTAssertEqual(outside.handover, offer)
        let inside = ItemContext.make(item: offered, currentConvoID: "c-origin", mission: nil, ownerLabel: nil, ownerIsOpenable: true)
        XCTAssertNil(inside.owner)
        XCTAssertEqual(inside.handover, offer)
        XCTAssertFalse(inside.isEmpty)
        let settled = ItemContext.make(item: base, currentConvoID: "c-origin", mission: nil, ownerLabel: nil, ownerIsOpenable: true)
        XCTAssertTrue(settled.isEmpty)
    }

    func testInsideItsOwnConversationTheOwnerRowHidesButTheMissionRowStays() {
        let context = ItemContext.make(item: Self.item(), currentConvoID: "c-origin", mission: Self.mission,
                                       ownerLabel: "dev-mac · [ab] Server", ownerIsOpenable: true)
        XCTAssertEqual(context.mission?.num, 61)
        XCTAssertNil(context.owner)
    }

    func testInsideAnotherConversationTheOwnerRowShows() {
        let context = ItemContext.make(item: Self.item(), currentConvoID: "c-elsewhere", mission: nil,
                                       ownerLabel: nil, ownerIsOpenable: true)
        XCTAssertEqual(context.owner?.id, "c-origin")
    }

    func testAGrantedItemHasNoOwnerRow() {
        let context = ItemContext.make(item: Self.item(origin: ""), currentConvoID: nil, mission: Self.mission,
                                       ownerLabel: nil, ownerIsOpenable: false)
        XCTAssertNil(context.owner)
        XCTAssertEqual(context.mission?.num, 61)
        XCTAssertTrue(ItemContext.make(item: Self.item(origin: "", missionID: nil, missionNum: nil), currentConvoID: nil,
                                       mission: nil, ownerLabel: nil, ownerIsOpenable: false).isEmpty)
    }

    func testAnOwnerThisDeviceHasNoRowForIsNamedButNotOpenable() {
        let context = ItemContext.make(item: Self.item(originTitle: "[ab] Server"), currentConvoID: nil, mission: Self.mission,
                                       ownerLabel: nil, ownerIsOpenable: false)
        XCTAssertEqual(context.owner, .init(id: "c-origin", label: "[ab] Server", isOpenable: false,
                                            title: "Server", tag: Self.shortOnly))
    }

    /// The pill shows the local title, its `[bc]` short peeled off into
    /// the tag; the store's tag (with the box letter) wins over a tag made
    /// from the title alone.
    func testTheOwnerPillTakesTheLocalTitleAndTheStoresTag() {
        let boxed = SessionTagInputs(boxLetter: "D", boxName: "dev-mac", sessionShort: "cd")
        let context = ItemContext.make(item: Self.item(originTitle: "[ab] Old name"), currentConvoID: nil, mission: nil,
                                       ownerLabel: "dev-mac · [cd] New name", ownerIsOpenable: true,
                                       ownerTitle: "[cd] New name", ownerTag: boxed)
        XCTAssertEqual(context.owner, .init(id: "c-origin", label: "dev-mac · [cd] New name", title: "New name", tag: boxed))
        let untagged = ItemContext.make(item: Self.item(originTitle: "Plain chat"), currentConvoID: nil, mission: nil,
                                        ownerLabel: nil, ownerIsOpenable: true)
        XCTAssertEqual(untagged.owner?.title, "Plain chat")
        XCTAssertNil(untagged.owner?.tag)
    }

    /// A room's pill draws its `A↔B` tag, which already says "room", so
    /// the bridge's room marker leaves the title; without a room tag the
    /// marker stays, as in the chat list.
    func testARoomTagDropsTheRoomMarkerFromThePillTitle() {
        let room = SessionTagInputs(boxLetter: "D", boxName: "dev-mac", sessionShort: "cd",
                                    roomBoxNames: ["dev-mac", "lab-mac"], roomBoxShorts: ["D", "L"])
        let context = ItemContext.make(item: Self.item(), currentConvoID: nil, mission: nil,
                                       ownerLabel: "dev-mac · ↔️ [cd] Review", ownerIsOpenable: true,
                                       ownerTitle: "↔️ [cd] Review", ownerTag: room)
        XCTAssertEqual(context.owner?.title, "Review")
        XCTAssertEqual(context.owner?.tag, room)
        let single = ItemContext.make(item: Self.item(), currentConvoID: nil, mission: nil,
                                      ownerLabel: "↔️ [cd] Review", ownerIsOpenable: true,
                                      ownerTitle: "↔️ [cd] Review", ownerTag: nil)
        XCTAssertEqual(single.owner?.title, "↔️ Review")
    }

    /// The local row is still untitled, so the title comes from the
    /// journal: its session short joins the store's box-only tag.
    func testAnUntitledLocalRowKeepsTheJournalTitlesShort() {
        let letterOnly = SessionTagInputs(boxLetter: "D", boxName: "dev-mac", sessionShort: nil)
        let context = ItemContext.make(item: Self.item(originTitle: "[ab] Server"), currentConvoID: nil, mission: nil,
                                       ownerLabel: nil, ownerIsOpenable: true, ownerTitle: nil, ownerTag: letterOnly)
        XCTAssertEqual(context.owner?.title, "Server")
        XCTAssertEqual(context.owner?.tag, SessionTagInputs(boxLetter: "D", boxName: "dev-mac", sessionShort: "ab"))
    }

    // MARK: - ItemDetailViewModel

    func testTheViewModelFollowsTheMissionAndLabelsTheOwner() async throws {
        let store = Store(); let contextStore = ContextStore(); let fetched = Fetched()
        contextStore.labels = ["c-origin": "dev-mac · [ab] Server"]
        contextStore.titles = ["c-origin": "[ab] Server"]
        let boxed = SessionTagInputs(boxLetter: "D", boxName: "dev-mac", sessionShort: "ab")
        contextStore.tags = ["c-origin": boxed]
        let vm = ItemDetailViewModel(itemID: "it_1", store: store, api: API(), sync: Sync(),
                                     contextStore: contextStore, refreshMission: { id in fetched.add(id) })
        vm.start()
        try await waitUntil { store.itemCont != nil }
        store.itemCont?.yield(Self.item())
        try await waitUntil { vm.item != nil && contextStore.missionCont != nil && fetched.all == ["m1"] }
        XCTAssertEqual(vm.context(currentConvoID: nil),
                       ItemContext(mission: .init(num: 61, label: "Mission #61"),
                                   owner: .init(id: "c-origin", label: "dev-mac · [ab] Server", title: "Server", tag: boxed)),
                       "named by number until the mission lands")
        XCTAssertEqual(fetched.all, ["m1"], "one detail fetch for a mission this device lacks")

        contextStore.missionCont?.yield(Self.mission)
        try await waitUntil { vm.context(currentConvoID: nil).mission?.label == "#61 Launch the docs site" }

        // An item update that keeps the mission costs no second fetch, even
        // if the mission row goes missing again.
        contextStore.missionCont?.yield(nil)
        store.itemCont?.yield(Self.item(originTitle: "renamed"))
        try await waitUntil { vm.item?.originConvoTitle == "renamed" && vm.context(currentConvoID: nil).mission?.label == "Mission #61" }
        XCTAssertEqual(fetched.all, ["m1"])
        XCTAssertEqual(vm.context(currentConvoID: "c-origin").owner, nil, "hidden inside its own conversation")
        vm.stop()
    }

    func testAMissionAlreadyOnThisDeviceIsNotFetched() async throws {
        let store = Store(); let contextStore = ContextStore(); let fetched = Fetched()
        contextStore.initialMission = Self.mission
        let vm = ItemDetailViewModel(itemID: "it_1", store: store, api: API(), sync: Sync(),
                                     contextStore: contextStore, refreshMission: { id in fetched.add(id) })
        vm.start()
        try await waitUntil { store.itemCont != nil }
        store.itemCont?.yield(Self.item())
        try await waitUntil { vm.context(currentConvoID: nil).mission?.label == "#61 Launch the docs site" }
        // The fetch decision is made in the same stream step that sets the
        // mission, and the stream never yielded `nil`, so no fetch exists.
        XCTAssertEqual(fetched.all, [])
        vm.stop()
    }

    /// The owner conversation syncs to this device after the item opened:
    /// the row takes the local label and becomes a link without a restart.
    func testAnOwnerThatSyncsLaterBecomesOpenable() async throws {
        let store = Store(); let contextStore = ContextStore()
        let vm = ItemDetailViewModel(itemID: "it_1", store: store, api: API(), sync: Sync(), contextStore: contextStore)
        vm.start()
        try await waitUntil { store.itemCont != nil }
        store.itemCont?.yield(Self.item(missionID: nil, missionNum: nil, originTitle: "[ab] Server"))
        try await waitUntil { vm.item != nil && contextStore.ownerCont != nil }
        XCTAssertEqual(vm.context(currentConvoID: nil).owner, .init(id: "c-origin", label: "[ab] Server", isOpenable: false,
                                                                    title: "Server", tag: Self.shortOnly))
        // The row lands with its box: the store's tag now has the letter.
        let boxed = SessionTagInputs(boxLetter: "D", boxName: "dev-mac", sessionShort: "ab")
        contextStore.tags = ["c-origin": boxed]
        contextStore.ownerCont?.yield(.init(exists: true, label: "dev-mac · [ab] Server", title: "[ab] Server"))
        try await waitUntil { vm.context(currentConvoID: nil).owner?.isOpenable == true }
        XCTAssertEqual(vm.context(currentConvoID: nil).owner, .init(id: "c-origin", label: "dev-mac · [ab] Server",
                                                                    title: "Server", tag: boxed))
        vm.stop()
    }

    /// A box renamed or re-lettered while the item is open: the roster
    /// stream fires and the pill's tag is read again.
    func testARosterChangeRereadsTheOwnersTag() async throws {
        let store = Store(); let contextStore = ContextStore()
        contextStore.labels = ["c-origin": "dev-mac · [ab] Server"]
        contextStore.titles = ["c-origin": "[ab] Server"]
        contextStore.tags = ["c-origin": SessionTagInputs(boxLetter: "D", boxName: "dev-mac", sessionShort: "ab")]
        let vm = ItemDetailViewModel(itemID: "it_1", store: store, api: API(), sync: Sync(), contextStore: contextStore)
        vm.start()
        try await waitUntil { store.itemCont != nil }
        store.itemCont?.yield(Self.item(missionID: nil, missionNum: nil))
        try await waitUntil { vm.context(currentConvoID: nil).owner?.tag?.boxLetter == "D" && contextStore.rosterCont != nil }
        let relettered = SessionTagInputs(boxLetter: "M", boxName: "dev-mac", sessionShort: "ab")
        contextStore.tags = ["c-origin": relettered]
        contextStore.rosterCont?.yield((names: [7: "dev-mac", 9: "lab-mac"], tagChars: [7: "M"]))
        try await waitUntil { vm.context(currentConvoID: nil).owner?.tag == relettered }
        vm.stop()
    }

    func testWithoutAMissionNothingIsFetched() async throws {
        let store = Store(); let contextStore = ContextStore(); let fetched = Fetched()
        let vm = ItemDetailViewModel(itemID: "it_1", store: store, api: API(), sync: Sync(),
                                     contextStore: contextStore, refreshMission: { id in fetched.add(id) })
        vm.start()
        try await waitUntil { store.itemCont != nil }
        store.itemCont?.yield(Self.item(missionID: nil, missionNum: nil, originTitle: "[ab] Server"))
        try await waitUntil { vm.item != nil }
        XCTAssertEqual(vm.context(currentConvoID: nil),
                       ItemContext(owner: .init(id: "c-origin", label: "[ab] Server", isOpenable: false,
                                                title: "Server", tag: Self.shortOnly)),
                       "named from the journal's title; no row here, so nothing to open")
        XCTAssertNil(contextStore.missionCont)
        XCTAssertEqual(fetched.all, [])
        vm.stop()
    }

    /// A comment's conversation is a tap only when this device has it, and
    /// the set follows the comments the thread holds.
    func testCommentConversationsAreOpenableOnlyWhenThisDeviceHasThem() async throws {
        let store = Store()
        let contextStore = ContextStore()
        contextStore.labels = ["c-here": "dev-mac · Audit"]
        let vm = ItemDetailViewModel(itemID: "it_1", store: store, api: API(), sync: Sync(), contextStore: contextStore)
        vm.start()
        store.itemCont?.yield(Self.item(missionID: nil, missionNum: nil))
        try await waitUntil { store.commentsCont != nil }
        store.commentsCont?.yield([
            TrackerComment(id: "ic_1", itemID: "it_1", author: .agent, body: "one", deviceName: "box-a", convoID: "c-here", convoTitle: "Audit"),
            TrackerComment(id: "ic_2", itemID: "it_1", author: .agent, body: "two", deviceName: "box-b", convoID: "c-elsewhere", convoTitle: "Runner"),
        ])
        try await waitUntil { vm.openableCommentConvoIDs == ["c-here"] }
        XCTAssertEqual(contextStore.askedKnown, ["c-here", "c-elsewhere"])
        vm.stop()
    }

    // MARK: - Fakes

    private final class Fetched: @unchecked Sendable {
        private let lock = NSLock(); private var ids: [String] = []
        func add(_ id: String) { lock.lock(); ids.append(id); lock.unlock() }
        var all: [String] { lock.lock(); defer { lock.unlock() }; return ids }
    }
    private final class ContextStore: ItemContextReading, @unchecked Sendable {
        /// Conversations this device has, by id, with their labels.
        var labels: [String: String] = [:]
        /// Their stored titles, and their session tags.
        var titles: [String: String] = [:]
        var tags: [String: SessionTagInputs] = [:]
        func sessionTag(convoID: String) -> SessionTagInputs? { tags[convoID] }
        var rosterCont: AsyncStream<(names: [Int64: String], tagChars: [Int64: String])>.Continuation?
        func agentRosterStream() -> AsyncStream<(names: [Int64: String], tagChars: [Int64: String])> {
            AsyncStream { self.rosterCont = $0 }
        }
        /// What the mission stream yields first: `nil` is "not on this
        /// device".
        var initialMission: Mission?
        var missionCont: AsyncStream<Mission?>.Continuation?
        var ownerCont: AsyncStream<JournalStore.ConversationOrigin>.Continuation?
        func missionStream(id: String) -> AsyncStream<Mission?> {
            AsyncStream { self.missionCont = $0; $0.yield(self.initialMission) }
        }
        var askedKnown: Set<String> = []
        func knownConversationIDsStream(among ids: Set<String>) -> AsyncStream<Set<String>> {
            AsyncStream { self.askedKnown = ids; $0.yield(ids.filter { self.labels[$0] != nil }) }
        }
        func conversationOriginStream(id: String) -> AsyncStream<JournalStore.ConversationOrigin> {
            AsyncStream {
                self.ownerCont = $0
                $0.yield(self.labels[id].map { .init(exists: true, label: $0, title: self.titles[id]) } ?? .unknown)
            }
        }
    }
    private final class Store: ItemsStoreReading, @unchecked Sendable {
        var itemCont: AsyncStream<TrackerItem?>.Continuation?
        func comments(itemID: String) throws -> [TrackerComment] { [] }
        func item(id: String) throws -> TrackerItem? { nil }
        func itemOutboxRows(itemID: String) throws -> [ItemOutboxRecord] { [] }
        func itemSectionsStream(scope: ItemsScope) -> AsyncStream<ItemsIndexSections> { AsyncStream { _ in } }
        func itemStream(id: String) -> AsyncStream<TrackerItem?> { AsyncStream { self.itemCont = $0 } }
        var commentsCont: AsyncStream<[TrackerComment]>.Continuation?
        func commentsStream(itemID: String) -> AsyncStream<[TrackerComment]> { AsyncStream { self.commentsCont = $0 } }
        func itemOutboxStream(itemID: String) -> AsyncStream<[ItemOutboxRecord]> { AsyncStream { $0.yield([]) } }
        func itemOutboxCreatesStream() -> AsyncStream<[ItemOutboxRecord]> { AsyncStream { _ in } }
    }
    private final class Sync: ItemsSyncing, @unchecked Sendable {
        func refresh(scope: ItemsScope) async -> ItemsRefreshOutcome { .succeeded }
        func refreshItem(id: String) async {}
        func enqueueComment(itemID: String, localID: String, body: String, attachments: [TrackerAttachment], action: String?, replyTo: String?) async {}
        func queueComment(itemID: String, localID: String, body: String, attachments: [TrackerAttachment]) async -> Bool { true }
        func enqueueCreate(localID: String, _ new: NewItem) async -> Bool { true }
        func supportedStream() async -> AsyncStream<Bool> { AsyncStream { $0.yield(true) } }
    }
    private final class API: ItemsProviding, @unchecked Sendable {
        func uploadMedia(_ data: Data, contentType: String) async throws -> String { fatalError() }
        func closeItem(id: String, resolution: ItemResolution, comment: String?) async throws -> TrackerItem { fatalError() }
        func reopenItem(id: String, comment: String?) async throws -> TrackerItem { fatalError() }
        func listItems(_ query: ItemsListQuery) async throws -> ItemsPage { fatalError() }
        func item(id: String) async throws -> (item: TrackerItem, comments: [TrackerComment]) { fatalError() }
        func createItem(_ new: NewItem, idempotencyKey: String?) async throws -> TrackerItem { fatalError() }
        func updateItem(id: String, _ patch: ItemPatch) async throws -> TrackerItem { fatalError() }
        func commentItem(id: String, body: String, attachments: [TrackerAttachment], action: String?, replyTo: String?, idempotencyKey: String?) async throws -> (item: TrackerItem, comment: TrackerComment?) { fatalError() }
        func rankItem(id: String, _ change: ItemRankChange) async throws -> TrackerItem { fatalError() }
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
}
