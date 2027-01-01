import Foundation
import MatronModels
import os

/// Brings the threads of For you items to this device before they are
/// opened, then the small previews of their pictures, so a thread shows its
/// latest replies and its pictures the moment it opens, even on a slow or
/// patchy connection.
///
/// Whenever the For you list changes, it walks the items in list order. An
/// item's row arrives with the list, its replies do not: for an item with
/// replies the app has not stored yet, it fetches the thread. Once every
/// thread is here and the list has settled, it asks for each picture's
/// preview, which lands in the on-disk media cache the thread reads from
/// and stays across launches.
///
/// A push that wakes the iPhone app in the background does the first half
/// too (`loadThreadsNow`): that reply is the one most likely to be opened
/// next.
///
/// It is deliberately light:
/// - previews only: the caller's `prefetch` never downloads an original
///   the journal has a preview for;
/// - at most `Limits.items` items, `Limits.picturesPerItem` pictures each
///   and `Limits.pictures` in all per pass; a GIF or any format the
///   journal does not shrink is skipped when it is over `Limits.otherBytes`,
///   since its "preview" is the file itself;
/// - nothing offline. Low Data Mode does not stop it: a phone hotspot is
///   often in Low Data Mode, and that is where the prefetch helps most, so
///   the limits above are its only cap (previews are about 50–150 KB each);
/// - nothing while the answer could not be stored (`canStore`): the iPhone
///   app suspends its databases in the background;
/// - an item is done once its thread is here and all its pictures settled,
///   until it changes. When the network comes back or the databases resume
///   (`retry()`), the last list is tried again.
public actor ItemPreviewPrefetcher {
    private static let logger = Logger(subsystem: "chat.matron", category: "preview-prefetch")
    public struct Limits: Sendable {
        public var items = 25
        public var picturesPerItem = 6
        public var pictures = 60
        public var otherBytes: Int64 = 1_000_000
        public init() {}
        public init(items: Int, picturesPerItem: Int, pictures: Int, otherBytes: Int64 = 1_000_000) {
            self.items = items; self.picturesPerItem = picturesPerItem; self.pictures = pictures; self.otherBytes = otherBytes
        }
    }

    /// What the network allows right now.
    public enum Network: Sendable { case offline, online }

    /// The formats the journal shrinks to a WebP preview.
    static let shrunkTypes: Set<String> = ["image/png", "image/jpeg", "image/jpg", "image/webp", "image/avif"]

    private let forYou: @Sendable () -> AsyncStream<[TrackerItem]>
    private let storedComments: @Sendable (String) async -> [TrackerComment]
    private let refreshItem: @Sendable (String) async -> Bool
    private let prefetch: @Sendable (TrackerAttachment) async -> Bool
    private let network: @Sendable () -> Network
    private let canStore: @Sendable () -> Bool
    private let threadSettle: Duration
    private let settle: Duration
    private let sleep: @Sendable (Duration) async throws -> Void
    private let limits: Limits
    /// The list the last pass was for, tried again by `retry()`.
    private var lastItems: [TrackerItem] = []

    /// Threads read at once: they are small, and one slow answer must not
    /// hold up the rest.
    static let threadsAtOnce = 3

    /// Items whose thread is stored, by the `updatedAt` they had then.
    private var threadsHere: [String: Date] = [:]
    /// Items whose pictures all settled, by the `updatedAt` they had then.
    private var done: [String: Date] = [:]
    private var watcher: Task<Void, Never>?
    private var pass: Task<Void, Never>?

    /// - Parameters:
    ///   - forYou: the For you items, in list order, each time they change.
    ///   - storedComments: the thread the app has stored for an item
    ///     (empty when it has none).
    ///   - refreshItem: fetches an item's thread into the store; false when
    ///     the fetch failed, so the item is tried again on a later pass.
    ///   - prefetch: caches one picture's preview; true when settled.
    ///   - network: offline or online, right now.
    ///   - canStore: whether what is fetched now could be written down.
    ///   - threadSettle: how long the list must stay still before its
    ///     threads are read. Short: the item may be opened next.
    ///   - settle: how long after that before the pictures.
    public init(forYou: @escaping @Sendable () -> AsyncStream<[TrackerItem]>,
                storedComments: @escaping @Sendable (String) async -> [TrackerComment],
                refreshItem: @escaping @Sendable (String) async -> Bool,
                prefetch: @escaping @Sendable (TrackerAttachment) async -> Bool,
                network: @escaping @Sendable () -> Network,
                canStore: @escaping @Sendable () -> Bool = { true },
                threadSettle: Duration = .milliseconds(300),
                settle: Duration = .seconds(3),
                sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
                limits: Limits = Limits()) {
        self.forYou = forYou
        self.storedComments = storedComments
        self.refreshItem = refreshItem
        self.prefetch = prefetch
        self.network = network
        self.canStore = canStore
        self.threadSettle = threadSettle
        self.settle = settle
        self.sleep = sleep
        self.limits = limits
    }

    public func start() {
        guard watcher == nil else { return }
        let stream = forYou()
        Self.logger.info("started")
        watcher = Task { [weak self] in
            for await items in stream {
                guard let self, !Task.isCancelled else { return }
                await self.schedule(items)
            }
        }
    }

    public func stop() {
        watcher?.cancel()
        watcher = nil
        pass?.cancel()
        pass = nil
    }

    /// The network came back, or the databases can be written again: try the
    /// last list again (done items are skipped, so this costs nothing when
    /// all is here).
    public func retry() {
        guard !lastItems.isEmpty, watcher != nil else { return }
        schedule(lastItems)
    }

    /// Fetches the threads missing replies from the For you list as it is
    /// now, without waiting for it to settle, and no pictures: for a push
    /// that woke the app in the background, whose time is short. `listRead`
    /// returns once the list is as new as it will get. Returns after `limit`
    /// whatever the network does; a read still out then is left to end on
    /// its own.
    public func loadThreadsNow(atMost limit: Duration, after listRead: @escaping @Sendable () async -> Void = {}) async {
        let (ended, end) = AsyncStream.makeStream(of: Void.self)
        let load = Task {
            await listRead()
            for await items in forYou() {
                await loadThreads(items)
                break
            }
            end.finish()
        }
        let cap = Task {
            try? await Task.sleep(for: limit)
            end.finish()
        }
        // Ends early too when the caller is cancelled: its time ran out.
        for await _ in ended {}
        load.cancel()
        cap.cancel()
    }

    /// A new list cancels the pass in progress; the next one starts after
    /// `threadSettle`, so a burst of updates costs one pass.
    private func schedule(_ items: [TrackerItem]) {
        lastItems = items
        pass?.cancel()
        let threadSettle = threadSettle, settle = settle, sleep = sleep
        pass = Task { [weak self] in
            do {
                try await sleep(threadSettle)
                await self?.loadThreads(items)
                try await sleep(settle)
            } catch { return }
            await self?.loadPreviews(items)
        }
    }

    /// One whole pass over `items`, without the waits. Internal for tests.
    func run(_ items: [TrackerItem]) async {
        await loadThreads(items)
        await loadPreviews(items)
    }

    private var canFetch: Bool { network() == .online && canStore() && !Task.isCancelled }

    /// Fetches each thread with replies this device does not have, a few at
    /// a time, in list order.
    private func loadThreads(_ items: [TrackerItem]) async {
        guard canFetch else {
            Self.logger.info("threads skipped: offline, or nothing can be stored now")
            return
        }
        var behind: [TrackerItem] = []
        for item in items.prefix(limits.items) {
            if let stamp = threadsHere[item.id], stamp >= item.updatedAt { continue }
            if Self.isBehind(item, stored: await storedComments(item.id)) {
                behind.append(item)
            } else {
                threadsHere[item.id] = item.updatedAt
            }
        }
        guard !behind.isEmpty else { return }
        Self.logger.info("fetching \(behind.count, privacy: .public) For you thread(s)")
        let refreshItem = refreshItem
        await withTaskGroup(of: (TrackerItem, Bool).self) { group in
            var next = behind.makeIterator()
            func add() {
                guard canFetch, let item = next.next() else { return }
                group.addTask { (item, await refreshItem(item.id)) }
            }
            for _ in 0..<Self.threadsAtOnce { add() }
            for await (item, arrived) in group {
                if arrived { threadsHere[item.id] = item.updatedAt }
                add()
            }
        }
    }

    /// Whether `item` has replies that `stored` lacks. The count is compared
    /// as well as the time: the user's own reply is stored as it is sent,
    /// and can be newer than one from an agent that is still missing.
    static func isBehind(_ item: TrackerItem, stored: [TrackerComment]) -> Bool {
        if stored.isEmpty { return true }
        let replies = stored.filter { $0.kind == .comment }
        if replies.count < item.commentCount { return true }
        guard let last = item.lastCommentAt else { return false }
        return replies.allSatisfy { $0.createdAt < last }
    }

    /// Asks for the previews of `items`' pictures. An item whose thread did
    /// not arrive is not done: its pictures are not all known.
    private func loadPreviews(_ items: [TrackerItem]) async {
        guard canFetch else {
            Self.logger.info("previews skipped: offline, or nothing can be stored now")
            return
        }
        let limits = self.limits
        var budget = limits.pictures
        Self.logger.info("pass over \(items.count, privacy: .public) For you item(s)")
        defer { Self.logger.info("pass done, \(limits.pictures - budget, privacy: .public) preview(s) asked for") }
        for item in items.prefix(limits.items) {
            guard budget > 0, canFetch else { return }
            if let stamp = done[item.id], stamp >= item.updatedAt { continue }
            var settled = threadsHere[item.id].map { $0 >= item.updatedAt } ?? false
            let comments = await storedComments(item.id)
            let pictures = item.threadImageAttachments(comments: comments)
                .filter(wanted)
                .prefix(limits.picturesPerItem)
            for picture in pictures {
                guard budget > 0, canFetch else { return }
                budget -= 1
                if await !prefetch(picture) { settled = false }
            }
            if settled { done[item.id] = item.updatedAt }
        }
    }

    /// A picture whose preview is worth having: not gone, and small either
    /// way when the journal serves the file itself.
    nonisolated func wanted(_ a: TrackerAttachment) -> Bool {
        guard a.isImage, !a.isExpired || a.hasKeptPreview else { return false }
        if Self.shrunkTypes.contains(a.mime.lowercased()) { return true }
        return a.size > 0 && a.size <= limits.otherBytes
    }
}
