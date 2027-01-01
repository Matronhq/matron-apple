import XCTest
import MatronModels
@testable import MatronViewModels

/// For you items' picture previews are fetched in the background, within
/// limits, and not while offline.
final class ItemPreviewPrefetcherTests: XCTestCase {
    private actor Log {
        var refreshed: [String] = []
        var fetched: [String] = []
        /// Both, in the order they were asked for.
        var order: [String] = []
        var stored: [String: [TrackerComment]] = [:]
        var failOnce: Set<String> = []
        var refreshFails = false
        func refresh(_ id: String, comments: [TrackerComment]) -> Bool {
            refreshed.append(id)
            order.append("thread \(id)")
            if refreshFails { return false }
            stored[id] = comments
            return true
        }
        func setRefreshFails(_ v: Bool) { refreshFails = v }
        func comments(_ id: String) -> [TrackerComment] { stored[id] ?? [] }
        func fetch(_ ref: String) -> Bool {
            fetched.append(ref)
            order.append("picture \(ref)")
            return failOnce.remove(ref) == nil
        }
        func setStored(_ id: String, _ c: [TrackerComment]) { stored[id] = c }
        func setFailOnce(_ refs: Set<String>) { failOnce = refs }
    }

    private func png(_ ref: String, size: Int64 = 3_000_000, expired: Bool = false, kept: Bool = false, mime: String = "image/png") -> TrackerAttachment {
        TrackerAttachment(blobRef: ref, mime: mime, name: "\(ref).png", size: size, expired: expired, previewKept: kept)
    }

    private func item(_ id: String, updated: Date = Date(timeIntervalSince1970: 1000), attachments: [TrackerAttachment] = [],
                      comments: Int = 0, lastComment: Date? = nil) -> TrackerItem {
        TrackerItem(id: id, num: 1, kind: .question, title: id, attachments: attachments, originConvoID: "c1", updatedAt: updated,
                    commentCount: comments, lastCommentAt: lastComment)
    }

    private func comment(_ item: String, _ atts: [TrackerAttachment], id: String = "c", kind: TrackerComment.Kind = .comment,
                         at: Date = Date(timeIntervalSince1970: 0)) -> TrackerComment {
        TrackerComment(id: "\(item)-\(id)", itemID: item, author: .agent, kind: kind, body: "", attachments: atts, createdAt: at)
    }

    private func prefetcher(_ log: Log, threads: [String: [TrackerComment]] = [:], network: @escaping @Sendable () -> ItemPreviewPrefetcher.Network = { .online },
                            canStore: @escaping @Sendable () -> Bool = { true },
                            forYou: @escaping @Sendable () -> AsyncStream<[TrackerItem]> = { AsyncStream { $0.finish() } },
                            limits: ItemPreviewPrefetcher.Limits = .init()) -> ItemPreviewPrefetcher {
        ItemPreviewPrefetcher(
            forYou: forYou,
            storedComments: { await log.comments($0) },
            refreshItem: { id in await log.refresh(id, comments: threads[id] ?? []) },
            prefetch: { await log.fetch($0.blobRef) },
            network: network,
            canStore: canStore,
            threadSettle: .zero, settle: .zero, sleep: { _ in },
            limits: limits)
    }

    func testFetchesAnUnopenedItemsThreadThenItsPicturesPreviews() async {
        let log = Log()
        let p = prefetcher(log, threads: ["i1": [comment("i1", [png("b2"), png("b3")])]])
        await p.run([item("i1", attachments: [png("b1")])])
        let refreshed = await log.refreshed, fetched = await log.fetched
        XCTAssertEqual(refreshed, ["i1"])
        XCTAssertEqual(fetched, ["b1", "b2", "b3"])
    }

    func testAStoredThreadIsNotFetchedAgain() async {
        let log = Log()
        await log.setStored("i1", [comment("i1", [png("b2")])])
        let p = prefetcher(log)
        await p.run([item("i1")])
        let refreshed = await log.refreshed, fetched = await log.fetched
        XCTAssertEqual(refreshed, [])
        XCTAssertEqual(fetched, ["b2"])
    }

    func testSkipsGonePicturesAndLargeFilesTheJournalDoesNotShrink() async {
        let log = Log()
        await log.setStored("i1", [comment("i1", [
            png("gone", expired: true), png("kept", expired: true, kept: true),
            png("bigGif", size: 4_000_000, mime: "image/gif"), png("smallGif", size: 200_000, mime: "image/gif"),
            TrackerAttachment(blobRef: "pdf", mime: "application/pdf", name: "a.pdf", size: 10),
        ])])
        await prefetcher(log).run([item("i1")])
        let fetched = await log.fetched
        XCTAssertEqual(fetched, ["kept", "smallGif"])
    }

    func testKeepsWithinTheLimits() async {
        let log = Log()
        var limits = ItemPreviewPrefetcher.Limits()
        limits.items = 2; limits.picturesPerItem = 2; limits.pictures = 3
        for id in ["i1", "i2", "i3"] { await log.setStored(id, [comment(id, (1...4).map { png("\(id)-\($0)") })]) }
        await prefetcher(log, limits: limits).run([item("i1"), item("i2"), item("i3")])
        let fetched = await log.fetched
        XCTAssertEqual(fetched, ["i1-1", "i1-2", "i2-1"])
    }

    func testNothingOffline() async {
        let log = Log()
        await log.setStored("i1", [comment("i1", [png("b1")])])
        await prefetcher(log, network: { .offline }).run([item("i1")])
        let fetched = await log.fetched, refreshed = await log.refreshed
        XCTAssertEqual(fetched, [])
        XCTAssertEqual(refreshed, [])
    }

    func testAFailedThreadFetchLeavesTheItemForTheNextPass() async {
        let log = Log()
        await log.setRefreshFails(true)
        let p = prefetcher(log, threads: ["i1": [comment("i1", [png("b2")])]])
        await p.run([item("i1", attachments: [png("b1")])])
        await log.setRefreshFails(false)
        await p.run([item("i1", attachments: [png("b1")])])
        let refreshed = await log.refreshed, fetched = await log.fetched
        XCTAssertEqual(refreshed, ["i1", "i1"], "the thread is fetched again on the next pass")
        XCTAssertEqual(fetched, ["b1", "b1", "b2"])
    }

    func testADoneItemIsSkippedUntilItChangesAndAFailedOneIsTriedAgain() async {
        let log = Log()
        await log.setStored("i1", [comment("i1", [png("a")])])
        await log.setStored("i2", [comment("i2", [png("b")])])
        await log.setFailOnce(["b"])
        let p = prefetcher(log)
        await p.run([item("i1"), item("i2")])
        await p.run([item("i1"), item("i2")])
        await p.run([item("i1", updated: Date(timeIntervalSince1970: 2000)), item("i2")])
        let fetched = await log.fetched
        XCTAssertEqual(fetched, ["a", "b", "b", "a"], "i2 again after its failure, then i1 again once it changed")
    }

    // MARK: Threads with new replies

    private let older = Date(timeIntervalSince1970: 100), newer = Date(timeIntervalSince1970: 200)

    func testAThreadWithANewerReplyIsFetchedBeforeItIsOpened() async {
        let log = Log()
        await log.setStored("i1", [comment("i1", [], at: older)])
        let p = prefetcher(log, threads: ["i1": [comment("i1", [], at: older), comment("i1", [], id: "new", at: newer)]])
        await p.run([item("i1", comments: 2, lastComment: newer)])
        let refreshed = await log.refreshed, stored = await log.comments("i1").map(\.id)
        XCTAssertEqual(refreshed, ["i1"])
        XCTAssertEqual(stored, ["i1-c", "i1-new"])
    }

    func testAThreadMissingAReplyOlderThanTheUsersOwnIsFetched() async {
        // The user's own reply is stored as it is sent, newer than one from
        // an agent this device has not read yet.
        let log = Log()
        await log.setStored("i1", [comment("i1", [], id: "own", at: newer)])
        await prefetcher(log).run([item("i1", comments: 2, lastComment: newer)])
        let refreshed = await log.refreshed
        XCTAssertEqual(refreshed, ["i1"])
    }

    func testAThreadThatIsCurrentIsNotFetched() async {
        // A status change is not a reply, and the item does not count it.
        let log = Log()
        await log.setStored("i1", [comment("i1", [], at: older), comment("i1", [], id: "closed", kind: .status, at: newer)])
        await prefetcher(log).run([item("i1", comments: 1, lastComment: older)])
        let refreshed = await log.refreshed
        XCTAssertEqual(refreshed, [])
    }

    func testAThreadTheJournalCutsShortIsFetchedOncePerChange() async {
        // The item counts more replies than its thread ever brings.
        let log = Log()
        let short = [comment("i1", [], at: newer)]
        await log.setStored("i1", short)
        let p = prefetcher(log, threads: ["i1": short])
        await p.run([item("i1", comments: 9, lastComment: newer)])
        await p.run([item("i1", comments: 9, lastComment: newer)])
        let once = await log.refreshed
        XCTAssertEqual(once, ["i1"])
        await p.run([item("i1", updated: Date(timeIntervalSince1970: 2000), comments: 10, lastComment: newer)])
        let twice = await log.refreshed
        XCTAssertEqual(twice, ["i1", "i1"])
    }

    func testEveryThreadComesBeforeAnyPicture() async {
        let log = Log()
        let threads = ["i1", "i2", "i3", "i4"].reduce(into: [:]) { $0[$1] = [comment($1, [png("\($1)-p")])] }
        await prefetcher(log, threads: threads).run(["i1", "i2", "i3", "i4"].map { item($0) })
        let order = await log.order
        XCTAssertEqual(Set(order.prefix(4)), ["thread i1", "thread i2", "thread i3", "thread i4"])
        XCTAssertEqual(Array(order.suffix(4)), ["picture i1-p", "picture i2-p", "picture i3-p", "picture i4-p"])
    }

    func testNothingIsFetchedWhileItCouldNotBeStored() async {
        // The iPhone app is in the background with its databases suspended:
        // the answer would be thrown away.
        let log = Log()
        await prefetcher(log, canStore: { false }).run([item("i1", attachments: [png("b1")])])
        let order = await log.order
        XCTAssertEqual(order, [])
    }

    func testAPassThatCouldNotStoreRunsAgainOnceItCan() async {
        let log = Log()
        let canStore = Flag(false), asked = Flag(false)
        let items = [item("i1")], (list, yield) = AsyncStream.makeStream(of: [TrackerItem].self)
        let p = prefetcher(log, threads: ["i1": [comment("i1", [])]], canStore: { asked.value = true; return canStore.value }, forYou: { list })
        await p.start()
        yield.yield(items)
        await settles { asked.value }
        let before = await log.refreshed
        XCTAssertEqual(before, [])
        canStore.value = true
        await p.retry()
        await settles { await log.refreshed == ["i1"] }
        let after = await log.refreshed
        XCTAssertEqual(after, ["i1"])
        await p.stop()
    }

    func testThreadsAreLoadedFromTheListAsItIsNow() async {
        // A background wake: no waiting for the list to settle, and no
        // pictures.
        let log = Log()
        let items = [item("i1", attachments: [png("b1")])]
        let p = prefetcher(log, threads: ["i1": [comment("i1", [])]], forYou: { AsyncStream { $0.yield(items) } })
        await p.loadThreadsNow(atMost: .seconds(5))
        let order = await log.order
        XCTAssertEqual(order, ["thread i1"])
    }

    func testLoadingThreadsNowGivesUpOnAStalledNetwork() async {
        let items = [item("i1")]
        let (never, _) = AsyncStream.makeStream(of: Void.self)
        let p = ItemPreviewPrefetcher(
            forYou: { AsyncStream { $0.yield(items) } },
            storedComments: { _ in [] },
            refreshItem: { _ in
                // Like a real read, this does not end when its caller is
                // cancelled.
                await Task.detached { for await _ in never {} }.value
                return true
            },
            prefetch: { _ in true }, network: { .online })
        let began = ContinuousClock.now
        await p.loadThreadsNow(atMost: .milliseconds(100))
        XCTAssertLessThan(ContinuousClock.now - began, .seconds(3))
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var _value: Bool
        init(_ value: Bool) { _value = value }
        var value: Bool {
            get { lock.withLock { _value } }
            set { lock.withLock { _value = newValue } }
        }
    }

    private func settles(_ condition: () async -> Bool) async {
        for _ in 0..<400 {
            if await condition() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }
}
