import XCTest
import GRDB
import MatronModels
import os
@testable import MatronJournal

final class JournalStoreItemsTests: XCTestCase {
    private func makeStore() throws -> JournalStore { try JournalStore(databaseURL: nil, ownSender: "user:alice") }
    private func item(_ id: String, num: Int, kind: ItemKind = .task, convo: String = "c1", awaiting: ItemAwaiting? = .agent,
                      state: ItemState = .open, rank: Double = 1024, updated: TimeInterval = 1) -> TrackerItem {
        TrackerItem(id: id, num: num, kind: kind, state: state, awaiting: awaiting, rank: rank, title: "T\(num)",
                    originConvoID: convo, updatedAt: Date(timeIntervalSince1970: updated))
    }

    func testMigrationV9CreatesTables() throws {
        let store = try makeStore()
        let names = try store.db.read { db in try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type='table'") }
        XCTAssertTrue(names.contains("item")); XCTAssertTrue(names.contains("item_comment")); XCTAssertTrue(names.contains("item_outbox"))
    }

    func testUpsertRoundTripsAndScopes() throws {
        let store = try makeStore()
        try store.upsertItems([item("it_1", num: 1), item("it_2", num: 2, kind: .question, convo: "c2", awaiting: .user)])
        XCTAssertEqual(try store.item(id: "it_1")?.title, "T1")
        XCTAssertEqual(try store.items(scope: .convo("c2")).map(\.id), ["it_2"])
        XCTAssertEqual(try store.items(scope: .all).count, 2)
        try store.upsertItems([item("it_1", num: 1, state: .closed, updated: 5)])
        XCTAssertEqual(try store.item(id: "it_1")?.state, .closed)
        XCTAssertEqual(try store.item(id: "it_1")?.updatedAt, Date(timeIntervalSince1970: 5))
        XCTAssertEqual(try store.needsUserCounts(), ["c2": 1])
    }

    /// Bugbot (PR #242): a GET that left before a write can land after it;
    /// the older copy must not roll the item back. An equal stamp saves.
    func testUpsertNeverRollsAnItemBackToAnOlderCopy() throws {
        let store = try makeStore()
        try store.upsertItems([item("it_1", num: 1, state: .closed, updated: 5)])
        try store.upsertItems([item("it_1", num: 1, state: .open, updated: 3)])
        XCTAssertEqual(try store.item(id: "it_1")?.state, .closed, "the stale copy is ignored")
        try store.upsertItems([item("it_1", num: 1, state: .open, updated: 5)])
        XCTAssertEqual(try store.item(id: "it_1")?.state, .open, "an equal stamp still saves")
    }

    /// `[#65](matron://item/65)` resolves the tapped NUMBER to a
    /// local item id before the app navigates.
    func testItemByNumberFindsTheItemAndMissesCleanly() throws {
        let store = try makeStore()
        try store.upsertItems([item("it_1", num: 1), item("it_65", num: 65, convo: "c2")])
        XCTAssertEqual(try store.item(num: 65)?.id, "it_65")
        XCTAssertEqual(try store.item(num: 65)?.title, "T65")
        XCTAssertEqual(try store.item(num: 1)?.id, "it_1")
        XCTAssertNil(try store.item(num: 999), "an item this device has never synced must miss, not throw")
        XCTAssertNil(try store.item(num: 0))
    }

    func testCommentsReplaceWholesale() throws {
        let store = try makeStore()
        try store.upsertItems([item("it_1", num: 1)])
        try store.replaceComments(itemID: "it_1", [TrackerComment(id: "ic_1", itemID: "it_1", author: .user, body: "a"),
                                                   TrackerComment(id: "ic_2", itemID: "it_1", author: .agent, body: "b")])
        try store.replaceComments(itemID: "it_1", [TrackerComment(id: "ic_2", itemID: "it_1", author: .agent, body: "b2")])
        let rows = try store.db.read { db in try ItemCommentRecord.fetchAll(db) }
        XCTAssertEqual(rows.map(\.id), ["ic_2"]); XCTAssertEqual(rows.first?.body, "b2")
    }

    /// Fix wave, item A: `insertComments` is an upsert (`save`), not a
    /// `replaceComments`-style delete-then-insert — it must leave existing
    /// rows for the same item alone.
    func testInsertCommentsUpsertsWithoutDeletingExisting() throws {
        let store = try makeStore()
        try store.upsertItems([item("it_1", num: 1)])
        try store.replaceComments(itemID: "it_1", [TrackerComment(id: "ic_1", itemID: "it_1", author: .user, body: "a")])
        try store.insertComments([TrackerComment(id: "ic_2", itemID: "it_1", author: .agent, body: "b")])
        let rows = try store.db.read { db in try ItemCommentRecord.fetchAll(db) }
        XCTAssertEqual(Set(rows.map(\.id)), ["ic_1", "ic_2"], "ic_1 survives — insertComments doesn't delete existing rows")

        // Idempotent: inserting the same id again with new content upserts, not duplicates.
        try store.insertComments([TrackerComment(id: "ic_2", itemID: "it_1", author: .agent, body: "b-edited")])
        let rows2 = try store.db.read { db in try ItemCommentRecord.fetchAll(db) }
        XCTAssertEqual(rows2.count, 2)
        XCTAssertEqual(rows2.first { $0.id == "ic_2" }?.body, "b-edited")
    }

    /// Fix wave, item C: feeds `ItemsPanelViewModel.pendingCreates`. Each
    /// insert is awaited-through one at a time (rather than firing both
    /// writes before reading) — `ValueObservation` tracks the whole
    /// `item_outbox` table region, so a "comment" row insert still
    /// triggers a recomputation (and its own stream emission); asserting
    /// on that emission too pins the "comment rows are filtered out"
    /// behaviour, not just the final state.
    func testItemOutboxCreatesStreamOnlyYieldsCreateRows() async throws {
        let store = try makeStore()
        let stream = store.itemOutboxCreatesStream()
        var it = stream.makeAsyncIterator()
        let first = await it.next()
        XCTAssertEqual(first?.count, 0)
        try store.itemOutboxInsert(ItemOutboxRecord(localID: "L1", itemID: "it_1", op: "comment", payloadJSON: "{}", createdAt: 1, attempts: 0, lastError: nil))
        let afterComment = await it.next()
        XCTAssertEqual(afterComment?.count, 0, "a comment-op row must not appear in the creates-only stream")
        try store.itemOutboxInsert(ItemOutboxRecord(localID: "L2", itemID: nil, op: "create", payloadJSON: "{}", createdAt: 2, attempts: 0, lastError: nil))
        let afterCreate = await it.next()
        XCTAssertEqual(afterCreate?.map(\.localID), ["L2"], "only the create row is yielded")
    }

    func testItemSectionsStreamFiresOnUpsert() async throws {
        let store = try makeStore()
        let stream = store.itemSectionsStream(scope: .convo("c1"))
        var it = stream.makeAsyncIterator()
        let first = await it.next()
        XCTAssertEqual(first, ItemsIndexSections())
        try store.upsertItems([item("it_1", num: 1)])
        let second = await it.next()
        XCTAssertEqual(second?.tasks.map(\.id), ["it_1"])
    }

    func testCommitOutboxResultIsOneWrite() throws {
        let store = try makeStore()
        try store.itemOutboxInsert(ItemOutboxRecord(localID: "L1", itemID: nil, op: "create", payloadJSON: "{}", createdAt: 1, attempts: 0, lastError: nil))
        let comment = TrackerComment(id: "ic_1", itemID: "it_1", author: .user, body: "hi")
        try store.commitOutboxResult(item: item("it_1", num: 1), comment: comment, deletingLocalID: "L1")
        XCTAssertEqual(try store.item(id: "it_1")?.num, 1)
        XCTAssertEqual(try store.db.read { db in try ItemCommentRecord.fetchCount(db) }, 1)
        XCTAssertTrue(try store.itemOutboxPending().isEmpty)
    }

    func testOutboxLifecycle() throws {
        let store = try makeStore()
        let rec = ItemOutboxRecord(localID: "L1", itemID: "it_1", op: "comment", payloadJSON: "{\"body\":\"x\"}", createdAt: 1, attempts: 0, lastError: nil)
        try store.itemOutboxInsert(rec)
        XCTAssertEqual(try store.itemOutboxPending().map(\.localID), ["L1"])
        try store.itemOutboxMarkAttempt(localID: "L1", error: "offline")
        XCTAssertEqual(try store.itemOutboxRows(itemID: "it_1").first?.attempts, 1)
        XCTAssertEqual(try store.itemOutboxRows(itemID: "it_1").first?.lastError, "offline")
        try store.itemOutboxDelete(localID: "L1")
        XCTAssertTrue(try store.itemOutboxPending().isEmpty)
    }

    func testWipeItemsClearsAllThree() throws {
        let store = try makeStore()
        try store.upsertItems([item("it_1", num: 1)])
        try store.replaceComments(itemID: "it_1", [TrackerComment(id: "ic_1", itemID: "it_1", author: .user, body: "a")])
        try store.itemOutboxInsert(ItemOutboxRecord(localID: "L1", itemID: "it_1", op: "comment", payloadJSON: "{}", createdAt: 1, attempts: 0, lastError: nil))
        try store.wipeItems()
        XCTAssertTrue(try store.items(scope: .all).isEmpty)
        XCTAssertTrue(try store.itemOutboxPending().isEmpty)
    }

    /// Fix round 1 (CRITICAL #1/#2): the per-scope refresh watermark lives
    /// in `meta`, keyed independently per scope. `wipeItems()` clearing the
    /// cache without also clearing these would let a subsequent refresh
    /// believe it's still caught up on data that no longer exists locally.
    func testItemsWatermarkIsPerScopeAndClearedByWipeItems() throws {
        let store = try makeStore()
        XCTAssertNil(try store.itemsWatermark(scope: .all))
        XCTAssertNil(try store.itemsWatermark(scope: .convo("c1")))

        try store.setItemsWatermark(Date(timeIntervalSince1970: 100), scope: .all)
        try store.setItemsWatermark(Date(timeIntervalSince1970: 50), scope: .convo("c1"))
        XCTAssertEqual(try store.itemsWatermark(scope: .all), Date(timeIntervalSince1970: 100))
        XCTAssertEqual(try store.itemsWatermark(scope: .convo("c1")), Date(timeIntervalSince1970: 50))
        // A different convo's key must not collide with "c1"'s.
        XCTAssertNil(try store.itemsWatermark(scope: .convo("c2")))

        try store.setItemsWatermark(Date(timeIntervalSince1970: 200), scope: .all)
        XCTAssertEqual(try store.itemsWatermark(scope: .all), Date(timeIntervalSince1970: 200), "re-setting overwrites, not accumulates")

        try store.wipeItems()
        XCTAssertNil(try store.itemsWatermark(scope: .all))
        XCTAssertNil(try store.itemsWatermark(scope: .convo("c1")))
    }

    /// The place of an unfinished list read only counts next to a
    /// watermark, so whatever clears the watermark starts the list again.
    func testTheListCursorOnlyCountsNextToAWatermark() throws {
        let store = try makeStore()
        try store.setItemsListProgress(newest: Date(timeIntervalSince1970: 100), nextCursor: "k1", scope: .all)
        XCTAssertEqual(try store.itemsWatermark(scope: .all), Date(timeIntervalSince1970: 100))
        XCTAssertEqual(try store.itemsListCursor(scope: .all), "k1")
        XCTAssertNil(try store.itemsListCursor(scope: .convo("c1")))

        // A newer watermark leaves the unread pages where they are.
        try store.setItemsWatermark(Date(timeIntervalSince1970: 200), scope: .all)
        XCTAssertEqual(try store.itemsListCursor(scope: .all), "k1")

        // What a migration that adds an item column does.
        try store.db.write { db in try db.execute(sql: "DELETE FROM meta WHERE key = 'items_watermark_all'") }
        XCTAssertNil(try store.itemsListCursor(scope: .all))
        // A fresh read that ends on its first page forgets the old place.
        try store.setItemsListProgress(newest: Date(timeIntervalSince1970: 300), nextCursor: nil, scope: .all)
        XCTAssertNil(try store.itemsListCursor(scope: .all))
    }

    func testTheListCursorOnlyMovesOnFromThePageItNamed() throws {
        let store = try makeStore()
        try store.setItemsListProgress(newest: Date(timeIntervalSince1970: 100), nextCursor: "k1", scope: .all)
        try store.advanceItemsListCursor(from: "k0", to: "k9", scope: .all)
        XCTAssertEqual(try store.itemsListCursor(scope: .all), "k1", "a page of a read that was replaced meanwhile")
        try store.advanceItemsListCursor(from: "k1", to: "k2", scope: .all)
        XCTAssertEqual(try store.itemsListCursor(scope: .all), "k2")
        try store.advanceItemsListCursor(from: "k2", to: nil, scope: .all)
        XCTAssertNil(try store.itemsListCursor(scope: .all))
        XCTAssertNotNil(try store.itemsWatermark(scope: .all))
        try store.clearItemsListProgress(scope: .all)
        XCTAssertNil(try store.itemsWatermark(scope: .all))
    }

    /// Controller ruling (fix round 2): `wipe()` is the `snapshot_required`
    /// replay-gap path, NOT the sign-out path — it must clear the tracker
    /// cache (item, item_comment; both are refetched) but must NOT touch
    /// `item_outbox`, exactly like it already leaves the text-message
    /// `outbox` alone. Eating unsent tracker comments/creates on a replay
    /// gap would be the same bug as eating unsent chat messages.
    func testFullWipeClearsCacheButKeepsItemOutbox() throws {
        let store = try makeStore()
        try store.upsertItems([item("it_1", num: 1)])
        try store.replaceComments(itemID: "it_1", [TrackerComment(id: "ic_1", itemID: "it_1", author: .user, body: "a")])
        try store.itemOutboxInsert(ItemOutboxRecord(localID: "L1", itemID: "it_1", op: "comment", payloadJSON: "{}", createdAt: 1, attempts: 0, lastError: nil))
        try store.setItemsWatermark(Date(timeIntervalSince1970: 100), scope: .all)
        try store.wipe()
        XCTAssertTrue(try store.items(scope: .all).isEmpty)
        let commentCount = try store.db.read { db in try ItemCommentRecord.fetchCount(db) }
        XCTAssertEqual(commentCount, 0)
        // The unsent comment's outbox row must survive a replay-gap wipe.
        XCTAssertEqual(try store.itemOutboxPending().map(\.localID), ["L1"])
        // `wipe()` does a blanket `DELETE FROM meta` (fix round 1): the
        // watermark must not survive either, or the next refresh would
        // believe it's caught up on a mirror that was just cleared.
        XCTAssertNil(try store.itemsWatermark(scope: .all))
    }

    /// `wipeOutbox()` is the sign-out path (paired with `wipe()` in
    /// `AppDependencies.signOut()`) and must clear `item_outbox` alongside
    /// the text-message `outbox` — the next signed-in account must not
    /// inherit (or send) the previous user's queued tracker comments/creates.
    func testWipeOutboxClearsItemOutbox() throws {
        let store = try makeStore()
        try store.upsertItems([item("it_1", num: 1)])
        try store.itemOutboxInsert(ItemOutboxRecord(localID: "L1", itemID: "it_1", op: "comment", payloadJSON: "{}", createdAt: 1, attempts: 0, lastError: nil))
        try store.wipeOutbox()
        XCTAssertTrue(try store.itemOutboxPending().isEmpty)
    }

    func testCommentStatusSnapshotRoundTrips() throws {
        let store = try makeStore()
        try store.upsertItems([item("it_1", num: 1)])
        let from = TrackerItem.StatusSnapshot(state: .open, resolution: nil, awaiting: .agent)
        let to = TrackerItem.StatusSnapshot(state: .closed, resolution: .done, awaiting: nil)
        let statusComment = TrackerComment(id: "ic_1", itemID: "it_1", author: .agent, kind: .status, body: "",
                                           statusFrom: from, statusTo: to)
        let plainComment = TrackerComment(id: "ic_2", itemID: "it_1", author: .user, body: "just a comment")
        try store.replaceComments(itemID: "it_1", [statusComment, plainComment])

        let comments = try store.db.read { db in try ItemCommentRecord.fetchAll(db) }.map(\.comment)
        let readStatus = comments.first { $0.id == "ic_1" }
        let readPlain = comments.first { $0.id == "ic_2" }

        XCTAssertEqual(readStatus?.kind, .status)
        XCTAssertEqual(readStatus?.statusFrom, from)
        XCTAssertEqual(readStatus?.statusTo, to)

        XCTAssertEqual(readPlain?.kind, .comment)
        XCTAssertNil(readPlain?.statusFrom)
        XCTAssertNil(readPlain?.statusTo)
    }

    /// The origin label names the box as well as the
    /// conversation, e.g. "dev-mac · Missions plan", so a tracker row or
    /// the item-detail origin button reads as "which box, which chat"
    /// rather than just the chat title.
    func testConversationOriginLabelsNameTheBox() async throws {
        let store = try makeStore()
        try store.replaceAgents([AgentDTO(id: 7, name: "dev-mac"), AgentDTO(id: 9, name: "")])
        try store.applyColdSnapshot([
            ConvoSummaryDTO(id: "c1", title: "Missions plan", sessionState: "running", lastSeq: 1, snippet: "", createdAt: 1, agentDeviceID: 7),
            ConvoSummaryDTO(id: "c2", title: "No box", sessionState: "running", lastSeq: 1, snippet: "", createdAt: 1),
            ConvoSummaryDTO(id: "c3", title: "", sessionState: "running", lastSeq: 1, snippet: "", createdAt: 1, agentDeviceID: 7),
            ConvoSummaryDTO(id: "c4", title: "Empty agent name", sessionState: "running", lastSeq: 1, snippet: "", createdAt: 1, agentDeviceID: 9),
        ], headSeq: 1)

        let labels = try await store.conversationOriginLabels()
        XCTAssertEqual(labels["c1"], "dev-mac \u{00B7} Missions plan", "box present names the box")
        XCTAssertEqual(labels["c2"], "No box", "no agent on the conversation falls back to the title alone")
        XCTAssertNil(labels["c3"], "an empty title is omitted from the map, box or not")
        XCTAssertEqual(labels["c4"], "Empty agent name", "an agent row with an empty name falls back to the title alone")

        func origin(_ id: String) async -> JournalStore.ConversationOrigin? {
            var iterator = store.conversationOriginStream(id: id).makeAsyncIterator()
            return await iterator.next()
        }
        let c1 = await origin("c1"), c2 = await origin("c2"), c3 = await origin("c3"), unknown = await origin("c4-does-not-exist")
        XCTAssertEqual(c1, .init(exists: true, label: "dev-mac \u{00B7} Missions plan", title: "Missions plan"))
        XCTAssertEqual(c2, .init(exists: true, label: "No box", title: "No box"))
        XCTAssertEqual(c3, .init(exists: true, label: nil, title: nil), "empty title is nil from the single-id stream too")
        XCTAssertEqual(unknown, .unknown, "unknown id is nil")
    }

    /// For you rows show an item's mission chip, so an item on the mission
    /// its origin conversation is titled after ("[ab] Launch plan") gets
    /// an origin label without the title: the box and the short.
    func testItemOriginLabelsDropTheMissionNameOnTheCurrentMission() async throws {
        let store = try makeStore()
        try store.replaceAgents([AgentDTO(id: 7, name: "dev-mac")])
        try store.upsertMissions([
            Mission(id: "ms_1", num: 61, title: "Launch plan", originConvoID: "c1"),
            Mission(id: "ms_2", num: 62, title: "Other work", originConvoID: "c9"),
        ])
        try store.applyColdSnapshot([
            ConvoSummaryDTO(id: "c1", title: "[ab] Launch plan", sessionState: "running", lastSeq: 1, snippet: "",
                            createdAt: 1, agentDeviceID: 7, missionID: "ms_1", missionIDKnown: true),
            ConvoSummaryDTO(id: "c2", title: "Unrelated title", sessionState: "running", lastSeq: 1, snippet: "",
                            createdAt: 1, agentDeviceID: 7, missionID: "ms_1", missionIDKnown: true),
            ConvoSummaryDTO(id: "c3", title: "[cd] Launch plan", sessionState: "running", lastSeq: 1, snippet: "",
                            createdAt: 1, missionID: "ms_1", missionIDKnown: true),
        ], headSeq: 1)

        let labels = try await store.itemOriginLabels()
        func item(_ origin: String, mission: String?) -> TrackerItem {
            TrackerItem(id: "it_\(origin)", num: 1, kind: .notice, awaiting: .user, title: "T", originConvoID: origin,
                        missionID: mission, missionNum: mission == nil ? nil : 61)
        }
        XCTAssertEqual(labels.label(for: item("c1", mission: "ms_1")), "dev-mac \u{00B7} [ab]")
        XCTAssertEqual(labels.label(for: item("c1", mission: "ms_2")), "dev-mac \u{00B7} [ab] Launch plan",
                       "on another mission the title still says something the chip does not")
        XCTAssertEqual(labels.label(for: item("c1", mission: nil)), "dev-mac \u{00B7} [ab] Launch plan")
        XCTAssertEqual(labels.label(for: item("c2", mission: "ms_1")), "dev-mac \u{00B7} Unrelated title",
                       "a title that is not the mission's name stays")
        XCTAssertEqual(labels.label(for: item("c3", mission: "ms_1")), "[cd]", "no box: the short alone")
        XCTAssertNil(labels.label(for: item("c-unknown", mission: "ms_1")))
        let plain = try await store.conversationOriginLabels()
        XCTAssertEqual(labels.labels, plain, "the full labels match the plain map")
    }

    /// Backs the conversation-link pills: the plain title
    /// (no box prefix — a pill names the conversation), `""` for a known but
    /// untitled one, `nil` for an id this device has never seen.
    func testConversationTitleDistinguishesUntitledFromUnknown() async throws {
        let store = try makeStore()
        try store.replaceAgents([AgentDTO(id: 7, name: "dev-mac")])
        try store.applyColdSnapshot([
            ConvoSummaryDTO(id: "c1", title: "Missions plan", sessionState: "running", lastSeq: 1, snippet: "", createdAt: 1, agentDeviceID: 7),
            ConvoSummaryDTO(id: "c2", title: "", sessionState: "running", lastSeq: 1, snippet: "", createdAt: 1),
        ], headSeq: 1)

        let titled = try await store.conversationTitle(id: "c1")
        let untitled = try await store.conversationTitle(id: "c2")
        let unknown = try await store.conversationTitle(id: "nope")
        XCTAssertEqual(titled, "Missions plan")
        XCTAssertEqual(untitled, "")
        XCTAssertNil(unknown)
    }
}

/// `upsertItems` with a page the store already holds: no row is written.
class ItemUpsertUnchangedPageTests: XCTestCase {
    /// `ItemUpsertUnchangedPagePoolTests` runs it again on a pool.
    class var writerKind: StoreWriterKind { .queue }

    /// The poll re-sends every item. An upsert page whose items are all as
    /// stored writes no row: the feed publishes nothing, so no index
    /// projection is recomputed, and no item observation re-fetches.
    func testAnUnchangedUpsertPageCommitsNothing() throws {
        let metrics = StoreMetrics()
        let store = try makeTestStore(Self.writerKind, metrics: metrics)
        let page = (1...20).map { n in
            TrackerItem(id: "i\(n)", num: n, kind: n % 2 == 0 ? .question : .task, awaiting: .user, rank: Double(n),
                        title: "Item \(n)", body: "Body", labels: ["a", "b"],
                        links: [TrackerLink(url: "https://example.com/\(n)", title: "Link")],
                        attachments: [TrackerAttachment(blobRef: "blob\(n)", mime: "image/png", name: "shot.png", size: 10)],
                        originConvoID: "c1", createdAt: Date(timeIntervalSince1970: 1_900_000_000),
                        updatedAt: Date(timeIntervalSince1970: 1_900_000_000 + Double(n)), commentCount: 2,
                        missionID: "m1", missionNum: 1, actions: ["Go", "Stop"], chosenAction: "Go",
                        originConvoTitle: "Chat", lastUserInputAt: Date(timeIntervalSince1970: 1_900_000_000),
                        working: ItemWorking(state: .running),
                        handover: ItemHandover(state: .offered, toConvoID: "c2", expiresAt: Date(timeIntervalSince1970: 1_900_100_000)),
                        contributor: Contributor(name: "carol"))
        }
        try store.upsertItems(page)
        let raw = FeedRecorder()
        let rawSubscription = store.changeFeed.subscribe(tables: .item, raw.handle)
        defer { rawSubscription.cancel() }
        _ = metrics.drain()

        try store.upsertItems(page)
        try store.upsertItems(Array(page.reversed()))

        XCTAssertEqual(raw.sets.count, 0, "an unchanged page changed no row")
        XCTAssertNil(metrics.drain().observations.first { $0.name == "storeChangeFeed" })
        XCTAssertEqual(try store.items(scope: .all), page)

        // One changed item in the page is one row.
        var changed = page
        changed[3] = TrackerItem(id: "i4", num: 4, kind: .task, title: "Renamed", originConvoID: "c1",
                                 updatedAt: Date(timeIntervalSince1970: 1_900_000_010))
        try store.upsertItems(changed)
        XCTAssertEqual(raw.sets.count, 1)
        XCTAssertEqual(raw.sets.first?.items.upserted.values.map(\.id), ["i4"])
    }

    /// A list page also says whose each item is. A row that says so already
    /// is read and left alone: an `UPDATE` that matches nothing changes no
    /// row, but is still compiled and run for every item of the page.
    func testARowThatSaysWhoseItIsAlreadyRunsNoUpdate() throws {
        let store = try makeTestStore(Self.writerKind)
        let updates = OSAllocatedUnfairLock(initialState: 0)
        try store.db.writeWithoutTransaction { db in
            db.trace(options: .statement) { event in
                guard case let .statement(s) = event, s.sql.hasPrefix("UPDATE item ") else { return }
                updates.withLock { $0 += 1 }
            }
        }
        func updatesRun(by page: [TrackerItem], ownerKnown: Bool) throws -> Int {
            updates.withLock { $0 = 0 }
            try store.upsertItems(page, ownerKnown: ownerKnown)
            return updates.withLock { $0 }
        }
        func owners() throws -> [Int64?] {
            try store.db.read { db in try (Int64?).fetchAll(db, sql: "SELECT shared FROM item ORDER BY num") }
        }
        func item(_ n: Int, convo: String = "c1", theirs: Bool = false) -> TrackerItem {
            TrackerItem(id: "i\(n)", num: n, kind: .task, title: "Item \(n)", originConvoID: convo,
                        createdAt: Date(timeIntervalSince1970: 1), updatedAt: Date(timeIntervalSince1970: 1), sharedByAnother: theirs)
        }
        let own = (1...20).map { item($0) }
        let theirs = [item(21, convo: "", theirs: true), item(22, convo: "")]

        XCTAssertEqual(try updatesRun(by: own, ownerKnown: true), 0, "a new row is the user's own as inserted")
        XCTAssertEqual(try updatesRun(by: own, ownerKnown: true), 0)
        XCTAssertEqual(try updatesRun(by: theirs, ownerKnown: false), 2, "another person's says so once")
        XCTAssertEqual(try updatesRun(by: theirs, ownerKnown: false), 0)
        XCTAssertEqual(try owners(), Array(repeating: nil, count: 20) + [1, 1])

        // Not known before the update, and one that turns out to be the
        // user's own after all.
        try store.db.write { db in try db.execute(sql: "UPDATE item SET shared = 2 WHERE num <= 3") }
        XCTAssertEqual(try updatesRun(by: own, ownerKnown: false), 0, "a copy that does not say changes nothing")
        XCTAssertEqual(try owners().prefix(4), [2, 2, 2, nil])
        XCTAssertEqual(try updatesRun(by: own + [item(22, convo: "")], ownerKnown: true), 4)
        XCTAssertEqual(try owners(), Array(repeating: nil, count: 20) + [1, nil])
    }
}

final class ItemUpsertUnchangedPagePoolTests: ItemUpsertUnchangedPageTests {
    override class var writerKind: StoreWriterKind { .pool }
}
