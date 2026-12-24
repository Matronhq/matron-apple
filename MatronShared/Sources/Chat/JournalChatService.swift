import Foundation
import MatronJournal
import MatronModels

public enum JournalChatError: Error, LocalizedError, Equatable {
    case mediaNotSupported
    case invalidPromptReference(String)

    public var errorDescription: String? {
        switch self {
        case .mediaNotSupported:
            return "Attachments need the server's /media endpoint — coming soon."
        case .invalidPromptReference(let id):
            return "Can't answer this prompt — its reference (\"\(id)\") isn't a journal row."
        }
    }
}

/// ChatService over the local journal mirror. The chat list is a pure
/// read of the store; freshness is the sync engine's job.
public final class JournalChatService: ChatService, @unchecked Sendable {
    private let store: JournalStore
    private let engine: JournalSyncEngine
    private let coalesceInterval: Duration

    public init(store: JournalStore, engine: JournalSyncEngine, coalesceInterval: Duration = .milliseconds(250)) {
        self.store = store
        self.engine = engine
        self.coalesceInterval = coalesceInterval
    }

    public func chatSummaries() -> AsyncThrowingStream<[ChatSummary], Error> {
        summaries(of: { store in store.conversationsStream() })
    }

    public func archivedChatSummaries() -> AsyncStream<[ChatSummary]> {
        let upstream = summaries(of: { store in store.archivedConversationsStream() })
        return AsyncStream { continuation in
            let task = Task {
                do {
                    for try await snapshot in upstream { continuation.yield(snapshot) }
                } catch {}
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public func setArchived(_ roomIDs: [String], archived: Bool) async {
        await engine.archive.setArchived(roomIDs, archived: archived)
    }

    public func markUnread(_ roomIDs: [String]) async {
        await engine.unreadMarks.setMarkedUnread(roomIDs, unread: true)
    }

    /// Best-effort, like opening a chat: offline, nothing is sent and the
    /// row stays unread.
    public func markRead(_ roomIDs: [String]) async {
        try? await engine.markRead(roomIDs)
    }

    /// Summaries of the rows `records` streams: the chat list's or the
    /// Archived list's, with their box chips and needs-you counts.
    private func summaries(
        of records: @escaping @Sendable (JournalStore) -> AsyncStream<[ConversationRecord]>
    ) -> AsyncThrowingStream<[ChatSummary], Error> {
        let store = store
        let interval = coalesceInterval
        return AsyncThrowingStream { continuation in
            // A reconnect replay applies each missed journal frame in its
            // own store transaction, so a catch-up burst yields one
            // conversations snapshot per frame — rendered raw, the chat
            // list visibly pops row by row. Coalesce: the first snapshot
            // goes out immediately (instant paint from the local mirror),
            // then at most one per `interval`, always the newest. The
            // signal stream is a one-slot doorbell (`bufferingNewest(1)`)
            // over `inputs`, so every ring that lands while the pacer
            // sleeps collapses into one wake-up on the newest state — and,
            // unlike buffering the snapshots themselves, a conversations
            // burst can never crowd out a pending roster change.
            let inputs = SummaryInputs()
            let (signal, signalCont) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let producer = Task {
                for await records in records(store) {
                    inputs.setRecords(records)
                    signalCont.yield(())
                }
                signalCont.finish()
            }
            // The roster is its own observation because a GRDB observation
            // only re-fires for the tables its fetch reads: a rename writes
            // `agent`, which the conversations fetch never touches, so
            // without this every open chip would keep the old label until
            // some unrelated conversation write happened to re-fire the
            // list. Roster-only, so it never `finish()`es the signal — the
            // conversations stream ending is what ends the summaries.
            let roster = Task {
                for await roster in store.agentRosterStream() {
                    inputs.setBoxRoster(names: roster.names, tagChars: roster.tagChars)
                    signalCont.yield(())
                }
            }
            // App-local: counts of open items awaiting the user, grouped by
            // origin conversation. Its own observation for the same reason
            // as `roster` above — a items write touches the `item` table,
            // which the conversations fetch never reads, so without this
            // the badge would only update on unrelated conversation churn.
            // Never `finish()`es the signal, same as `roster`. Ruling: the
            // FIRST summaries emission must not wait on this — an empty
            // dict (⇒ needsUserCount 0 everywhere) is fine until it lands.
            let needs = Task {
                for await counts in store.needsUserCountsStream() {
                    inputs.setNeedsUser(counts)
                    signalCont.yield(())
                }
            }
            let consumer = Task {
                // The last snapshot's summaries by id, so an unchanged row
                // goes out as the same instance; see `carryingOver`.
                var previous: [String: ChatSummary] = [:]
                for await _ in signal {
                    guard let records = inputs.records else { continue }
                    // The roster observation delivers its first value on a
                    // main-queue hop, which may land after the first
                    // conversations snapshot; read through so the very
                    // first paint still carries its chips. One read for
                    // both maps — names and tags from the same instant.
                    let roster = inputs.boxRoster
                        ?? (names: (try? store.agentNames()) ?? [:],
                            tagChars: (try? store.agentTagChars()) ?? [:])
                    let boxNames = roster.names
                    // Derived once per snapshot, not per row — the letters
                    // depend on the whole name set (common-prefix strip).
                    // Overrides are the journal-held tag characters, so the
                    // same letter shows on every one of the user's devices.
                    let boxLetters = SessionTag.boxLetters(
                        for: boxNames, overrides: roster.tagChars)
                    let needsUser = inputs.needsUser
                    let summaries = records.map {
                        Self.summary(from: $0, boxNames: boxNames, boxLetters: boxLetters,
                                     needsUser: needsUser[$0.id] ?? 0)
                    }
                    let carried = Self.carryingOver(summaries, from: previous)
                    previous = Dictionary(carried.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                    continuation.yield(carried)
                    try? await Task.sleep(for: interval)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in
                producer.cancel()
                roster.cancel()
                needs.cancel()
                consumer.cancel()
            }
        }
    }

    /// `summaries` with each one equal to its row in `previous` swapped for
    /// that earlier instance. Done here, off the main actor: the chat list
    /// compares every row of each snapshot with the last on the main
    /// actor, and a carried-over row compares as a pointer check instead
    /// of field by field.
    static func carryingOver(_ summaries: [ChatSummary], from previous: [String: ChatSummary]) -> [ChatSummary] {
        guard !previous.isEmpty else { return summaries }
        return summaries.map { summary in
            if let earlier = previous[summary.id], earlier == summary { return earlier }
            return summary
        }
    }

    /// `boxNames` is the id → name map of the user's agent boxes. The chip
    /// gate lives here: fewer than two boxes means no chip on any row.
    /// Public for the Mac's AppKit sidebar, which maps the chat-list
    /// index's rows itself.
    public static func summary(from record: ConversationRecord, boxNames: [Int64: String], boxLetters: [Int64: String] = [:], needsUser: Int = 0) -> ChatSummary {
        let activityMS = record.lastActivityTS ?? (record.createdAt > 0 ? record.createdAt : nil)
        // The bridge bakes a `[bc] ` session short into earned titles —
        // peel it off so rows show the clean title and restyle the short
        // as part of the leading `A:bc` tag.
        // An integration's feed is never a box's or a session's: no box,
        // room or session tag, in the list or the chat's header, whatever
        // the row last recorded. Its title is the integration's name.
        let isFeed = record.isIntegrationFeed
        let (sessionShort, cleanTitle) = isFeed ? (nil, record.title) : SessionTag.splitTitle(record.title)
        let boxName = isFeed ? nil : Self.boxName(for: record, boxNames: boxNames)
        let roomTags = isFeed ? [] : Self.roomTags(for: record, boxNames: boxNames, boxLetters: boxLetters)
        return ChatSummary(
            id: record.id,
            title: cleanTitle.isEmpty ? record.id : cleanTitle,
            bot: BotIdentity(matrixID: "agent:claude", displayName: "Claude", avatarURL: nil),
            lastActivity: activityMS.map { Date(timeIntervalSince1970: Double($0) / 1000) },
            unreadCount: record.displayUnreadCount,
            snippet: record.snippet,
            parentConvoID: record.parentConvoID,
            boxName: boxName,
            sessionShort: sessionShort,
            // Same gate as the chip: a letter only means something when
            // there is more than one box to tell apart.
            boxShort: boxName != nil ? record.agentDeviceID.flatMap { boxLetters[$0] } : nil,
            roomBoxNames: roomTags.map(\.name),
            roomBoxShorts: roomTags.map(\.letter),
            // Decoded only for a room (a non-room row's column is nil, so
            // the ~700-row list does no JSON work for it).
            roomConvoIDs: record.participantConvos == nil ? [] : record.participantConvoIDs,
            needsUserCount: needsUser,
            isIntegrationFeed: record.isIntegrationFeed
        )
    }

    /// The chip rule for a single conversation: named only when the user has
    /// two or more boxes AND this conversation's box resolves. Pure, so it
    /// is unit-testable without a live sync engine.
    static func boxName(for record: ConversationRecord?, boxNames: [Int64: String]) -> String? {
        guard boxNames.count >= 2, let id = record?.agentDeviceID else { return nil }
        return boxNames[id]
    }

    /// The tag for a multi-agent room: every participant id resolved to its
    /// box name AND display letter, deduped by name in journal order. Same
    /// two-box gate as `boxName(for:)` — one box means nothing to
    /// disambiguate. Empty unless at least two DISTINCT boxes resolve (a
    /// local room's two ends share one box, and a participant whose device
    /// was revoked resolves to nothing), so rows can fall back to the
    /// single-box tag.
    static func roomTags(
        for record: ConversationRecord?,
        boxNames: [Int64: String],
        boxLetters: [Int64: String]
    ) -> [(name: String, letter: String)] {
        guard boxNames.count >= 2, let ids = record?.participantIDs, ids.count >= 2 else { return [] }
        var seen = Set<String>()
        var tags: [(name: String, letter: String)] = []
        for id in ids {
            guard let name = boxNames[id], seen.insert(name).inserted else { continue }
            tags.append((name: name, letter: boxLetters[id] ?? "?"))
        }
        return tags.count >= 2 ? tags : []
    }

    static func childSummary(from record: ConversationRecord) -> SubChatSummary {
        SubChatSummary(
            id: record.id,
            title: record.title.isEmpty ? record.id : record.title,
            isRunning: record.sessionState == "running"
        )
    }

    public func children(of parentConvoID: String) -> AsyncStream<[SubChatSummary]> {
        let store = store
        return AsyncStream { continuation in
            let producer = Task {
                for await records in store.childrenStream(of: parentConvoID) {
                    continuation.yield(records.map(Self.childSummary(from:)))
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in producer.cancel() }
        }
    }

    public func forceSnapshot() async throws {
        await engine.refreshSummaries()
    }

    public func listDidAppear(_ token: UUID) async {
        await engine.chatListAppeared(token)
    }

    public func listDidDisappear(_ token: UUID) async {
        await engine.chatListDisappeared(token)
    }

}

/// Latest value from each of the two observations feeding `chatSummaries()`,
/// written by their producer tasks and read by the paced consumer. Holding
/// the state here (rather than buffering it in the signal stream) is what
/// lets the doorbell coalesce to one slot without a conversations burst
/// dropping a roster change, or vice versa. `nil` means "hasn't delivered
/// yet", which the consumer distinguishes from an empty roster.
private final class SummaryInputs: @unchecked Sendable {
    private let lock = NSLock()
    private var _records: [ConversationRecord]?
    private var _boxNames: [Int64: String]?
    private var _boxTagChars: [Int64: String]?
    /// Origin-convo-id → open-items-awaiting-user count. Empty (not nil)
    /// until the needs observation's first value lands — the consumer
    /// treats "hasn't arrived yet" the same as "nothing needs the user",
    /// so the first summaries emission never blocks on it.
    private var _needsUser: [String: Int] = [:]

    var records: [ConversationRecord]? {
        lock.withLock { _records }
    }

    var needsUser: [String: Int] {
        lock.withLock { _needsUser }
    }

    func setNeedsUser(_ counts: [String: Int]) {
        lock.withLock { _needsUser = counts }
    }

    /// Both roster maps under ONE lock acquisition — reading them through
    /// separate accessors would let the roster task write between the two
    /// reads, pairing an old name set with new tags (the exact tearing the
    /// combined observation exists to prevent).
    var boxRoster: (names: [Int64: String], tagChars: [Int64: String])? {
        lock.withLock { _boxNames.map { ($0, _boxTagChars ?? [:]) } }
    }

    func setRecords(_ records: [ConversationRecord]) {
        lock.withLock { _records = records }
    }

    /// One setter for both roster maps — they arrive from one observation
    /// and must be read in lockstep (letters derive from the name set, then
    /// the tags override).
    func setBoxRoster(names: [Int64: String], tagChars: [Int64: String]) {
        lock.withLock {
            _boxNames = names
            _boxTagChars = tagChars
        }
    }
}
