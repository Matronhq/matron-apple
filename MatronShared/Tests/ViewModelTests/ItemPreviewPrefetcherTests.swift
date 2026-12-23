import XCTest
import MatronModels
@testable import MatronViewModels

/// For you items' picture previews are fetched in the background, within
/// limits, and not while offline.
final class ItemPreviewPrefetcherTests: XCTestCase {
    private actor Log {
        var refreshed: [String] = []
        var fetched: [String] = []
        var stored: [String: [TrackerComment]] = [:]
        var failOnce: Set<String> = []
        var refreshFails = false
        func refresh(_ id: String, comments: [TrackerComment]) -> Bool {
            refreshed.append(id)
            if refreshFails { return false }
            stored[id] = comments
            return true
        }
        func setRefreshFails(_ v: Bool) { refreshFails = v }
        func comments(_ id: String) -> [TrackerComment] { stored[id] ?? [] }
        func fetch(_ ref: String) -> Bool {
            fetched.append(ref)
            return failOnce.remove(ref) == nil
        }
        func setStored(_ id: String, _ c: [TrackerComment]) { stored[id] = c }
        func setFailOnce(_ refs: Set<String>) { failOnce = refs }
    }

    private func png(_ ref: String, size: Int64 = 3_000_000, expired: Bool = false, kept: Bool = false, mime: String = "image/png") -> TrackerAttachment {
        TrackerAttachment(blobRef: ref, mime: mime, name: "\(ref).png", size: size, expired: expired, previewKept: kept)
    }

    private func item(_ id: String, updated: Date = Date(timeIntervalSince1970: 1000), attachments: [TrackerAttachment] = []) -> TrackerItem {
        TrackerItem(id: id, num: 1, kind: .question, title: id, attachments: attachments, originConvoID: "c1", updatedAt: updated)
    }

    private func comment(_ item: String, _ atts: [TrackerAttachment]) -> TrackerComment {
        TrackerComment(id: "\(item)-c", itemID: item, author: .agent, body: "", attachments: atts)
    }

    private func prefetcher(_ log: Log, threads: [String: [TrackerComment]] = [:], network: @escaping @Sendable () -> ItemPreviewPrefetcher.Network = { .online },
                            limits: ItemPreviewPrefetcher.Limits = .init()) -> ItemPreviewPrefetcher {
        ItemPreviewPrefetcher(
            forYou: { AsyncStream { $0.finish() } },
            storedComments: { await log.comments($0) },
            refreshItem: { id in await log.refresh(id, comments: threads[id] ?? []) },
            prefetch: { await log.fetch($0.blobRef) },
            network: network,
            settle: .zero, sleep: { _ in },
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
}
