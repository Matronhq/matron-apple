import Foundation
import MatronModels
import os

/// Downloads the small previews of the pictures in For you items in the
/// background, so a thread shows its pictures the moment it opens, even on
/// a slow or patchy connection.
///
/// Whenever the For you list changes (and once it settles), it walks the
/// items in list order. For an item whose thread the app has not stored
/// yet, it fetches the thread first, which also makes the item open at
/// once. Then it asks for each picture's preview, which lands in the
/// on-disk media cache the thread reads from and stays across launches.
///
/// It is deliberately light:
/// - previews only: the caller's `prefetch` never downloads an original
///   the journal has a preview for;
/// - at most `Limits.items` items, `Limits.picturesPerItem` pictures each
///   and `Limits.pictures` in all per pass; a GIF or any format the
///   journal does not shrink is skipped when it is over `Limits.otherBytes`,
///   since its "preview" is the file itself;
/// - in Low Data Mode, the smaller `Limits.lowData`; nothing offline. A
///   phone hotspot is often in Low Data Mode, and is where the prefetch
///   helps most, so it is cut down there rather than off;
/// - an item is done once all its pictures settled, until it changes. When
///   the network comes back (`networkChanged()`), the last list is tried
///   again.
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
        /// Low Data Mode: the top few items only, about 1–2 MB.
        public static let lowData = Limits(items: 5, picturesPerItem: 4, pictures: 12)
    }

    /// What the network allows right now.
    public enum Network: Sendable { case offline, lowData, normal }

    /// The formats the journal shrinks to a WebP preview.
    static let shrunkTypes: Set<String> = ["image/png", "image/jpeg", "image/jpg", "image/webp", "image/avif"]

    private let forYou: @Sendable () -> AsyncStream<[TrackerItem]>
    private let storedComments: @Sendable (String) async -> [TrackerComment]
    private let refreshItem: @Sendable (String) async -> Void
    private let prefetch: @Sendable (TrackerAttachment) async -> Bool
    private let network: @Sendable () -> Network
    private let settle: Duration
    private let sleep: @Sendable (Duration) async throws -> Void
    private let limits: Limits
    private let lowDataLimits: Limits
    /// The list the last pass was for, tried again when the network changes.
    private var lastItems: [TrackerItem] = []

    /// Items whose pictures all settled, by the `updatedAt` they had then.
    private var done: [String: Date] = [:]
    private var watcher: Task<Void, Never>?
    private var pass: Task<Void, Never>?

    /// - Parameters:
    ///   - forYou: the For you items, in list order, each time they change.
    ///   - storedComments: the thread the app has stored for an item
    ///     (empty when it has none).
    ///   - refreshItem: fetches an item's thread into the store.
    ///   - prefetch: caches one picture's preview; true when settled.
    ///   - network: offline, Low Data Mode or normal, right now.
    ///   - settle: how long the list must stay still before a pass.
    public init(forYou: @escaping @Sendable () -> AsyncStream<[TrackerItem]>,
                storedComments: @escaping @Sendable (String) async -> [TrackerComment],
                refreshItem: @escaping @Sendable (String) async -> Void,
                prefetch: @escaping @Sendable (TrackerAttachment) async -> Bool,
                network: @escaping @Sendable () -> Network,
                settle: Duration = .seconds(3),
                sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
                limits: Limits = Limits(),
                lowDataLimits: Limits = .lowData) {
        self.forYou = forYou
        self.storedComments = storedComments
        self.refreshItem = refreshItem
        self.prefetch = prefetch
        self.network = network
        self.settle = settle
        self.sleep = sleep
        self.limits = limits
        self.lowDataLimits = lowDataLimits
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

    /// A new list cancels the pass in progress; the next one starts after
    /// `settle`, so a burst of updates costs one pass.
    /// The network came back or changed: try the last list again (done
    /// items are skipped, so this costs nothing when all is cached).
    public func networkChanged() {
        guard !lastItems.isEmpty, watcher != nil else { return }
        schedule(lastItems)
    }

    private func schedule(_ items: [TrackerItem]) {
        lastItems = items
        pass?.cancel()
        let settle = settle, sleep = sleep
        pass = Task { [weak self] in
            do { try await sleep(settle) } catch { return }
            await self?.run(items)
        }
    }

    /// One pass over `items`. Internal for tests.
    func run(_ items: [TrackerItem]) async {
        let mode = network()
        let limits: Limits
        switch mode {
        case .offline:
            Self.logger.info("skipped: offline")
            return
        case .lowData: limits = lowDataLimits
        case .normal: limits = self.limits
        }
        var budget = limits.pictures
        Self.logger.info("pass over \(items.count, privacy: .public) For you item(s)\(mode == .lowData ? " (Low Data Mode)" : "", privacy: .public)")
        defer { Self.logger.info("pass done, \(limits.pictures - budget, privacy: .public) preview(s) asked for") }
        for item in items.prefix(limits.items) {
            guard budget > 0, network() != .offline, !Task.isCancelled else { return }
            if let stamp = done[item.id], stamp >= item.updatedAt { continue }
            var comments = await storedComments(item.id)
            if comments.isEmpty {
                await refreshItem(item.id)
                comments = await storedComments(item.id)
            }
            let pictures = item.threadImageAttachments(comments: comments)
                .filter(wanted)
                .prefix(limits.picturesPerItem)
            var settled = true
            for picture in pictures {
                guard budget > 0, network() != .offline, !Task.isCancelled else { return }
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
