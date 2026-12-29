import XCTest
import SwiftUI
import UIKit
import MatronModels
import MatronJournal
import MatronViewModels
@testable import Matron

private final class BadgeItemsStore: ItemsStoreReading, @unchecked Sendable {
    private var continuation: AsyncStream<ItemsIndexSections>.Continuation?
    func itemSectionsStream(scope: ItemsScope) -> AsyncStream<ItemsIndexSections> {
        let (stream, continuation) = AsyncStream<ItemsIndexSections>.makeStream()
        self.continuation = continuation
        return stream
    }
    func send(_ items: [TrackerItem]) {
        let s = ItemsPanelViewModel.sections(from: items)
        continuation?.yield(ItemsIndexSections(needsYou: s.needsYou, tasks: s.tasks, decisions: s.decisions, done: s.done, decided: s.decided))
    }
    var isSubscribed: Bool { continuation != nil }
    func itemStream(id: String) -> AsyncStream<TrackerItem?> { AsyncStream { _ in } }
    func commentsStream(itemID: String) -> AsyncStream<[TrackerComment]> { AsyncStream { _ in } }
    func comments(itemID: String) throws -> [TrackerComment] { [] }
    func item(id: String) throws -> TrackerItem? { nil }
    func itemOutboxRows(itemID: String) throws -> [ItemOutboxRecord] { [] }
    func itemOutboxStream(itemID: String) -> AsyncStream<[ItemOutboxRecord]> { AsyncStream { _ in } }
    func itemOutboxCreatesStream() -> AsyncStream<[ItemOutboxRecord]> { AsyncStream { _ in } }
}

private final class NoopItemsSync: ItemsSyncing, @unchecked Sendable {
    func refresh(scope: ItemsScope) async -> ItemsRefreshOutcome { .succeeded }
    func refreshItem(id: String) async {}
    func enqueueComment(itemID: String, localID: String, body: String, attachments: [TrackerAttachment], action: String?, replyTo: String?) async {}
    func queueComment(itemID: String, localID: String, body: String, attachments: [TrackerAttachment]) async -> Bool { true }
    func enqueueCreate(localID: String, _ new: NewItem) async -> Bool { true }
    func supportedStream() async -> AsyncStream<Bool> { AsyncStream { $0.finish() } }
}

private final class NoopItemsAPI: ItemsProviding, @unchecked Sendable {
    func listItems(_ query: ItemsListQuery) async throws -> ItemsPage { ItemsPage(items: [], nextCursor: nil) }
    func item(id: String) async throws -> (item: TrackerItem, comments: [TrackerComment]) { throw JournalAPIError.notFound }
    func createItem(_ new: NewItem, idempotencyKey: String?) async throws -> TrackerItem { throw JournalAPIError.notFound }
    func updateItem(id: String, _ patch: ItemPatch) async throws -> TrackerItem { throw JournalAPIError.notFound }
    func commentItem(id: String, body: String, attachments: [TrackerAttachment], action: String?, replyTo: String?, idempotencyKey: String?) async throws -> (item: TrackerItem, comment: TrackerComment?) { throw JournalAPIError.notFound }
    func closeItem(id: String, resolution: ItemResolution, comment: String?) async throws -> TrackerItem { throw JournalAPIError.notFound }
    func reopenItem(id: String, comment: String?) async throws -> TrackerItem { throw JournalAPIError.notFound }
    func rankItem(id: String, _ change: ItemRankChange) async throws -> TrackerItem { throw JournalAPIError.notFound }
    func uploadMedia(_ data: Data, contentType: String) async throws -> String { "b" }
}

/// The app icon's badge is the For you count. Unread chats are not an input
/// to the feed at all.
@MainActor
final class AppIconBadgeFeedTests: XCTestCase {
    func test_theIconBadgeFollowsTheForYouCount_andWaitsForTheFirstRead() async throws {
        let store = BadgeItemsStore()
        let vm = ItemsPanelViewModel(convoID: nil, store: store, api: NoopItemsAPI(), sync: NoopItemsSync())
        vm.start()
        defer { vm.stop() }
        var counts: [Int] = []
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: AppIconBadgeFeed(items: vm, setBadge: { counts.append($0) }))
        window.isHidden = false
        defer { window.isHidden = true }
        func wait(_ condition: () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(3)
            while !condition(), Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        }
        try await wait { store.isSubscribed }
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(counts, [], "not read yet: a badge a push set stays")

        func item(_ n: Int, _ awaiting: ItemAwaiting) -> TrackerItem {
            TrackerItem(id: "q\(n)", num: n, kind: .question, awaiting: awaiting, title: "Q", originConvoID: "c1")
        }
        store.send([item(1, .user), item(2, .user), item(3, .agent)])
        try await wait { counts.last == 2 }
        XCTAssertEqual(counts.last, 2)
        store.send([item(3, .agent)])
        try await wait { counts.last == 0 }
        XCTAssertEqual(counts.last, 0, "nothing waits: the badge clears")
    }
}
