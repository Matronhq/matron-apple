import Foundation
import os

/// One change in the journal's marked-unread feed (protocol "Marked
/// unread"): the conversation is now marked unread or not, and
/// `unreadCount` is its unread count after the change.
public struct UnreadMarkChange: Equatable, Sendable {
    public var convoID: String
    public var markedUnread: Bool
    public var unreadCount: Int

    public init(convoID: String, markedUnread: Bool, unreadCount: Int) {
        self.convoID = convoID
        self.markedUnread = markedUnread
        self.unreadCount = unreadCount
    }

    /// One `{convo_id, marked_unread, unread_count}` object, or `nil` when
    /// it lacks an id or a boolean `marked_unread`. A missing or bad
    /// `unread_count` reads as 0.
    static func decode(_ raw: Any) -> UnreadMarkChange? {
        guard let obj = raw as? [String: Any], let id = obj["convo_id"] as? String, !id.isEmpty,
              let number = obj["marked_unread"] as? NSNumber,
              number === kCFBooleanTrue || number === kCFBooleanFalse else { return nil }
        var count = 0
        if let n = obj["unread_count"] as? NSNumber, !(n === kCFBooleanTrue || n === kCFBooleanFalse) {
            count = max(0, n.intValue)
        }
        return UnreadMarkChange(convoID: id, markedUnread: number.boolValue, unreadCount: count)
    }
}

/// `{changes, at}`: what `hello_ok.unread_marks`, an `unread_marks` frame
/// and `GET /unread-marks` carry. `at` is the value to send as
/// `unread_marks_since` next time.
public struct UnreadMarksDelta: Equatable, Sendable {
    public var changes: [UnreadMarkChange]
    public var at: Int64

    public init(changes: [UnreadMarkChange], at: Int64) {
        self.changes = changes
        self.at = at
    }

    /// `nil` when `raw` is not an object with a `changes` array: a journal
    /// without marks sends no `unread_marks` key at all. Malformed changes
    /// are dropped; a missing or bad `at` reads as 0.
    public static func decode(_ raw: Any?) -> UnreadMarksDelta? {
        guard let obj = raw as? [String: Any], let changes = obj["changes"] as? [Any] else { return nil }
        let at = (obj["at"] as? NSNumber).map(\.int64Value).flatMap { $0 >= 0 ? $0 : nil } ?? 0
        return UnreadMarksDelta(changes: changes.compactMap(UnreadMarkChange.decode), at: at)
    }

    /// The `changes` array of a `POST /unread-marks` answer, which has no
    /// `at`.
    static func decodeChanges(_ raw: Any?) -> [UnreadMarkChange] {
        guard let obj = raw as? [String: Any], let changes = obj["changes"] as? [Any] else { return [] }
        return changes.compactMap(UnreadMarkChange.decode)
    }
}

/// `POST /unread-marks`. A protocol so `UnreadMarksSync` tests fake the
/// journal.
public protocol UnreadMarksWriting: Sendable {
    /// Marks (or unmarks) up to `UnreadMarksSync.batchLimit` ids at once,
    /// and returns what changed.
    func setMarkedUnread(_ convoIDs: [String], unread: Bool) async throws -> [UnreadMarkChange]
}

extension JournalAPI: UnreadMarksWriting {
    public func setMarkedUnread(_ convoIDs: [String], unread: Bool) async throws -> [UnreadMarkChange] {
        let answer = try await request(path: "/unread-marks", method: "POST",
                                       body: ["convo_ids": convoIDs, "unread": unread])
        return UnreadMarksDelta.decodeChanges(answer)
    }
}

/// The user's marked-unread conversations, kept in step with the journal.
///
/// The local mirror's `marked_unread` column is a cache of the journal's
/// marks, kept current by `hello_ok.unread_marks` and live `unread_marks`
/// frames; every Mark as Unread is also sent with `POST /unread-marks`. A
/// row that is marked counts as unread (`ConversationRecord.displayUnreadCount`),
/// so the list shows it unread and the badge counts it at once.
///
/// The cursor is the store's `unread_marks_since` meta value, moved only by
/// the hello and live frames. A `POST` answer is not applied to the rows:
/// it is the journal's state when it took the write, which newer messages
/// and feed changes may already have passed, and the feed carries the same
/// change in order with the rest. It only tells whether a mark changed the
/// journal, and so whether its change on the feed is still to come. Without a cursor the hello asks for
/// every mark.
///
/// Mark as Read is not sent here: it is the conversation's `read_marker`,
/// after which the journal clears the mark itself. `noteRead` drops the
/// local mark as soon as that marker is on its way.
///
/// One rule orders a read against the user's other choices: a choice made
/// after a read started (`readStarting`) wins over the read and over any
/// feed change until then, and is held back until the journal has the
/// read's `read_marker` (`readSettled`), so that marker cannot clear it.
///
/// Every choice the user makes for a conversation (mark, unmark, read)
/// gets the next number of one counter, its generation. Writes go out one
/// `POST` at a time, always with the latest choice for each conversation,
/// and what a `POST` settles or rolls back is only the choice with the
/// generation it was sent for: a newer choice, even one with the same
/// value, is left alone. A refused write puts the row back, unless the
/// journal is known to be there already. A journal that does not answer
/// `unread_marks_since` keeps the marks on this device.
///
/// A read made with no connection (`queueRead`) shows at once, like any
/// read, and its `read_marker` is kept, in the store, until the engine has
/// a socket to send it on (`queuedReadMarkers`, `queuedReadMarkersHandled`).
/// The marker is the same op whenever it is sent, so sending it twice is
/// harmless. A Mark as Unread chosen after it is the later choice, and
/// drops it.
public actor UnreadMarksSync {
    /// The journal takes at most this many ids per `POST /unread-marks`.
    public static let batchLimit = 500

    /// Where a read began in the order of the user's choices
    /// (`readStarting`): a choice made after it is newer than the read.
    public struct ReadToken: Sendable {
        let generation: UInt64
    }

    /// A choice of the user's still to be sent, or out now.
    private struct Want {
        var state: Bool
        var generation: UInt64
        /// Put the row back if the journal refuses it. Not for an unmark
        /// after a `read_marker` (the journal clears the mark on that
        /// anyway), nor once the journal's feed has reported this state.
        var rollsBack = true
        /// An unmark that follows a read while a mark was going out: only
        /// it can take off a mark the journal took after the read, so a
        /// refused one is sent again, after a short wait and on each
        /// `hello_ok`, also after a relaunch (`JournalStore.unmarkRetries`).
        var retries = false
        /// Out now as a mark, and the feed has reported it marked since.
        var echoed = false
    }

    private let store: JournalStore
    private let writer: any UnreadMarksWriting
    /// Whether this journal syncs marks: learnt from each `hello_ok`, and
    /// assumed from a stored cursor until the first one.
    public private(set) var syncsWithJournal: Bool
    /// The last generation handed out.
    private var clock: UInt64 = 0
    /// The generation of each conversation's latest choice.
    private var lastChoice: [String: UInt64] = [:]
    /// The latest choice for each conversation whose write has not landed.
    private var wanted: [String: Want] = [:]
    /// The batch whose `POST` is out now, as it was sent.
    private var inFlight: [String: Want] = [:]
    /// The reads under way, by their token, and their conversations: no
    /// write for them goes out until the read is settled.
    private var reads: [UInt64: Set<String>] = [:]
    /// Refused unmarks waiting to be sent again, by their generation. Any
    /// newer choice for the conversation drops its entry.
    private var retries: [String: UInt64] = [:]
    /// Conversations owing an unmark after a read whose mark from this
    /// device landed or may have (its `POST` was not refused) and has not
    /// come back on the feed yet: the next marked change for them is that
    /// mark's. Any other marked change for a conversation owing an unmark
    /// is another device's, and its choice stands. Kept in the store with
    /// the owed unmarks, so a hello after a relaunch tells them apart too.
    private var ownMarkEchoDue: Set<String> = []
    private var storedEchoes: Set<String>
    /// What the store holds of `retries` and the retrying unmarks still
    /// going out.
    private var storedRetries: Set<String>
    /// The last apply's write failed, so the stored cursor is behind:
    /// the owed unmarks wait to be saved with it by the next apply.
    private var applyFailed = false
    /// Reads made with no connection: the seq each conversation was read up
    /// to, its `read_marker` still to be sent. Mirrored in the store.
    private var queuedReads: [String: Int64]
    private let retryDelay: Duration
    private var nextRetryDelay: Duration
    private var retryTask: Task<Void, Never>?
    /// The one task that sends, so no two `POST`s for a conversation race.
    private var worker: Task<Void, Never>?
    private static let logger = Logger(subsystem: "chat.matron", category: "unread-marks-sync")
    private static let maxRetryDelay: Duration = .seconds(300)

    /// `retryDelay` is the first wait before a refused unmark after a read
    /// is sent again; it doubles while it keeps failing.
    public init(store: JournalStore, writer: any UnreadMarksWriting, retryDelay: Duration = .seconds(5)) {
        self.store = store
        self.writer = writer
        self.retryDelay = retryDelay
        nextRetryDelay = retryDelay
        syncsWithJournal = (try? store.unreadMarksSince()) != nil
        queuedReads = (try? store.queuedReads()) ?? [:]
        // Unmarks owed from before a relaunch go out with the first hello.
        let owed = (try? store.unmarkRetries()) ?? []
        storedRetries = owed
        let echoes = ((try? store.unmarkRetryEchoes()) ?? []).intersection(owed)
        storedEchoes = echoes
        ownMarkEchoDue = echoes
        for id in owed.sorted() {
            clock += 1
            lastChoice[id] = clock
            retries[id] = clock
        }
    }

    /// The `unread_marks_since` to send in `hello`: the stored cursor, or 0
    /// for every mark.
    public nonisolated func helloUnreadMarksSince() -> Int64 {
        (try? store.unreadMarksSince()) ?? 0
    }

    /// Mark as Unread (`unread: true`) or take the mark off, from the user.
    /// Shown at once; sent to the journal when it syncs marks. Sub-chats
    /// are never marked. A newer mark drops an unmark waiting to be sent
    /// again, also while the journal does not sync marks.
    public func setMarkedUnread(_ convoIDs: [String], unread: Bool) {
        guard !convoIDs.isEmpty else { return }
        let changed: [String]
        do {
            changed = try store.setMarkedUnread(convoIDs, unread: unread)
        } catch {
            Self.logger.error("unread mark write failed: \(error.localizedDescription, privacy: .public)")
            return
        }
        let generation = choose(changed)
        defer { persistRetries() }
        // Marked unread after a read that is still waiting to be sent: the
        // mark is the later choice, and that marker would clear it.
        if unread { dropQueuedReads(changed) }
        guard syncsWithJournal, !changed.isEmpty else { return }
        for id in changed { wanted[id] = Want(state: unread, generation: generation) }
        startWorker()
    }

    /// A read whose `read_marker` could not be sent (no connection), up to
    /// `upTo[id]`: the rows stop showing as unread now, as for a marker
    /// that went out (`noteRead`), and the marker waits for the next
    /// socket. A conversation the user marked unread after `since` keeps
    /// its mark, and no marker is kept for it.
    public func queueRead(_ upTo: [String: Int64], since read: ReadToken? = nil) {
        guard !upTo.isEmpty else { return }
        let ids = Array(upTo.keys)
        let keep = markedSince(read, in: ids)
        noteRead(ids, upTo: upTo, since: read)
        for (id, seq) in upTo where !keep.contains(id) {
            queuedReads[id] = max(queuedReads[id] ?? 0, seq)
        }
        persistQueuedReads()
    }

    /// The `read_marker`s still to be sent: conversation id to seq.
    public func queuedReadMarkers() -> [String: Int64] { queuedReads }

    /// The journal has these markers, or no longer needs them. A read
    /// queued again since, further on, stays.
    public func queuedReadMarkersHandled(_ handled: [String: Int64]) {
        var changed = false
        for (id, seq) in handled where queuedReads[id] == seq {
            queuedReads[id] = nil
            changed = true
        }
        if changed { persistQueuedReads() }
    }

    private func dropQueuedReads(_ ids: [String]) {
        var changed = false
        for id in ids where queuedReads.removeValue(forKey: id) != nil { changed = true }
        if changed { persistQueuedReads() }
    }

    private func persistQueuedReads() {
        do {
            try store.setQueuedReads(queuedReads)
        } catch {
            Self.logger.error("queued reads not saved: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Call before sending the conversations' `read_marker`s, pass the
    /// token to `noteRead` or `clearWithoutMarker`, and end with
    /// `readSettled` once the journal has the markers. A choice the user
    /// makes in between is newer than the read and stands; no write for
    /// these conversations goes out until then.
    public func readStarting(_ convoIDs: [String]) -> ReadToken {
        clock += 1
        reads[clock] = Set(convoIDs)
        return ReadToken(generation: clock)
    }

    /// The journal has the read's markers (or the read was given up): the
    /// writes held for it go out.
    public func readSettled(_ read: ReadToken) {
        guard reads.removeValue(forKey: read.generation) != nil else { return }
        if !wanted.isEmpty { startWorker() }
    }

    /// The conversations of `ids` the user marked unread after `read`
    /// started: they keep the mark.
    private func markedSince(_ read: ReadToken?, in ids: [String]) -> Set<String> {
        guard let read else { return [] }
        return Set(ids.filter { id in
            (lastChoice[id] ?? 0) > read.generation
                && (wanted[id]?.state ?? ((try? store.conversation(id: id))?.markedUnread == true))
        })
    }

    private var held: Set<String> {
        reads.values.reduce(into: Set<String>()) { $0.formUnion($1) }
    }

    /// The conversations' `read_marker` was sent, up to `upTo[id]`: the
    /// journal clears their marks, so the rows stop showing as unread now
    /// rather than when its frame arrives, and their counts are worked out
    /// again from that seq (`JournalStore.noteRead`).
    ///
    /// A mark not sent yet is dropped. A mark whose `POST` is already out
    /// is followed by `unread: false`: the `read_marker` travels on the
    /// socket and the `POST` over HTTP, so the journal may take the read
    /// first and the older mark after it, and that unmark is sent until
    /// the journal takes it. An unmark still going out is no longer rolled
    /// back if it is refused.
    ///
    /// A conversation the user marked unread after `since` keeps its mark.
    public func noteRead(_ convoIDs: [String], upTo: [String: Int64], since read: ReadToken? = nil) {
        guard !convoIDs.isEmpty else { return }
        defer { persistRetries() }
        let keep = markedSince(read, in: convoIDs)
        let reads = convoIDs.filter { !keep.contains($0) }
        let generation = choose(reads)
        var send = false
        for id in reads {
            if inFlight[id]?.state == true {
                wanted[id] = Want(state: false, generation: generation, rollsBack: false, retries: true)
                send = true
            } else if wanted[id]?.state == true {
                wanted[id] = nil
            } else if wanted[id] != nil {
                wanted[id]?.rollsBack = false
            }
        }
        do {
            try store.noteRead(convoIDs, upTo: upTo, keepingMarkOn: keep)
        } catch {
            Self.logger.error("unread mark clear failed: \(error.localizedDescription, privacy: .public)")
        }
        if send { startWorker() }
    }

    /// Mark as Read, or opening the chat, for conversations with no event
    /// yet: there is no seq for a `read_marker`, so a mark comes off with
    /// `POST /unread-marks` instead, and the count goes with it (it can
    /// only be the mark's: there is no message).
    /// A conversation the user marked unread after `since` keeps its mark.
    public func clearWithoutMarker(_ convoIDs: [String], since read: ReadToken? = nil) {
        guard !convoIDs.isEmpty else { return }
        defer { persistRetries() }
        let keep = markedSince(read, in: convoIDs)
        let clears = convoIDs.filter { !keep.contains($0) }
        let marked = clears.filter { id in
            (try? store.conversation(id: id))?.markedUnread == true
                || wanted[id]?.state == true || inFlight[id]?.state == true
        }
        do {
            try store.noteRead(convoIDs, upTo: Dictionary(uniqueKeysWithValues: convoIDs.map { ($0, 0) }),
                               keepingMarkOn: keep)
        } catch {
            Self.logger.error("unread mark clear failed: \(error.localizedDescription, privacy: .public)")
        }
        let generation = choose(clears)
        guard syncsWithJournal, !marked.isEmpty else { return }
        for id in marked { wanted[id] = Want(state: false, generation: generation) }
        startWorker()
    }

    /// `hello_ok`'s `unread_marks`, or `nil` when the journal sent none (it
    /// does not sync marks: they stay on this device).
    public func applyHello(_ delta: UnreadMarksDelta?) {
        guard let delta else {
            syncsWithJournal = false
            return
        }
        // Without a cursor the hello lists every mark the journal holds, in
        // no order: none of them shows another device acted since.
        let fullList = (try? store.unreadMarksSince()) == nil
        syncsWithJournal = true
        // Before the hello's changes, so a mark the journal still holds
        // does not come back here while its unmark is sent again.
        nextRetryDelay = retryDelay
        queueRetries()
        apply(delta, fullList: fullList)
        if !wanted.isEmpty { startWorker() }
    }

    /// An `unread_marks` frame, or `hello_ok`'s changes since the cursor.
    ///
    /// A conversation with a choice of the user's still going out keeps
    /// it: that write is what the journal will end on. A change that
    /// agrees with it is applied (its count too), and a refused `POST`
    /// then does not roll the row back; when it agrees with the very write
    /// out now, that write is settled and later changes apply as they
    /// come. An unmark after a read still goes out and is still retried:
    /// the change may be from before the mark it follows landed. An unmark
    /// waiting to be sent again is settled by the journal's own unmark.
    public func apply(_ delta: UnreadMarksDelta) {
        apply(delta, fullList: false)
    }

    private func apply(_ delta: UnreadMarksDelta, fullList: Bool) {
        syncsWithJournal = true
        defer { persistRetries() }
        var applied: [UnreadMarkChange] = []
        for change in delta.changes {
            let id = change.convoID
            let owesUnmark = retries[id] != nil || wanted[id]?.retries == true
            if change.markedUnread, inFlight[id]?.state == true {
                // This device's own mark, out now: its change is in.
                inFlight[id]?.echoed = true
                if owesUnmark { continue }
            } else if change.markedUnread, owesUnmark {
                if ownMarkEchoDue.remove(id) != nil || fullList { continue }
                // Another device marked it: its choice stands.
                if inFlight[id] == nil {
                    retries[id] = nil
                    wanted[id] = nil
                    applied.append(change)
                } else {
                    // The unmark is out: the journal ends on it. Refused,
                    // the row goes back to the other device's mark.
                    wanted[id]?.retries = false
                    wanted[id]?.rollsBack = true
                }
                continue
            }
            if !change.markedUnread, ownMarkEchoDue.contains(id) {
                // This device's mark is still to come back, and the feed is
                // in order: this unmark is older than that mark, and so
                // older than the unmark after it. It settles nothing.
                applied.append(change)
                continue
            }
            // The journal's unmark settles one waiting to be sent again.
            if !change.markedUnread { retries[id] = nil }
            guard var want = wanted[id] else {
                applied.append(change)
                continue
            }
            guard want.state == change.markedUnread else { continue }
            applied.append(change)
            if inFlight[id]?.generation == want.generation {
                wanted[id] = nil
            } else {
                want.rollsBack = false
                wanted[id] = want
            }
        }
        // What these changes settled is saved with them and the cursor, so
        // a stop in between never leaves the cursor past a change whose
        // settled state comes back on relaunch.
        let (owed, echoes) = owedRetries()
        do {
            try store.applyUnreadMarkChanges(applied, advancingSinceTo: delta.at,
                                             unmarkRetries: owed == storedRetries ? nil : owed,
                                             unmarkRetryEchoes: echoes == storedEchoes ? nil : echoes)
            storedRetries = owed
            storedEchoes = echoes
            applyFailed = false
        } catch {
            applyFailed = true
            Self.logger.error("unread marks not applied: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// A new generation for a choice on `ids`. It supersedes everything
    /// older for them, an unmark waiting to be sent again included.
    private func choose(_ ids: [String]) -> UInt64 {
        clock += 1
        for id in ids {
            lastChoice[id] = clock
            retries[id] = nil
            wanted[id]?.retries = false
            ownMarkEchoDue.remove(id)
        }
        return clock
    }

    /// Refused unmarks after a read, back in the queue when no newer
    /// choice has come since.
    private func queueRetries() {
        retryTask?.cancel()
        retryTask = nil
        for (id, generation) in retries where lastChoice[id] == generation && wanted[id] == nil {
            wanted[id] = Want(state: false, generation: generation, rollsBack: false, retries: true)
        }
        retries.removeAll()
    }

    private func scheduleRetry() {
        guard retryTask == nil else { return }
        let delay = nextRetryDelay
        nextRetryDelay = min(nextRetryDelay * 2, Self.maxRetryDelay)
        retryTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            await self?.retryNow()
        }
    }

    private func retryNow() {
        retryTask = nil
        guard syncsWithJournal, !retries.isEmpty else { return }
        queueRetries()
        startWorker()
    }

    /// The unmarks owed now, and the owed ones whose mark's change is
    /// still to come. Drops the expectations no unmark is owed for.
    private func owedRetries() -> (owed: Set<String>, echoes: Set<String>) {
        let owed = Set(retries.keys).union(wanted.filter { $0.value.retries }.keys)
        ownMarkEchoDue.formIntersection(owed)
        return (owed, ownMarkEchoDue)
    }

    /// Keeps the store's list of owed unmarks in step: refused ones
    /// waiting, and retrying ones still going out.
    private func persistRetries() {
        let (owed, echoes) = owedRetries()
        guard !applyFailed else { return }
        do {
            if owed != storedRetries {
                try store.setUnmarkRetries(owed)
                storedRetries = owed
            }
            if echoes != storedEchoes {
                try store.setUnmarkRetryEchoes(echoes)
                storedEchoes = echoes
            }
        } catch {
            Self.logger.error("unmark retries not saved: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func startWorker() {
        if worker == nil { worker = Task { await self.drain() } }
    }

    /// Sends the pending choices, one batch of conversations wanting the
    /// same state at a time, until none is left.
    private func drain() async {
        defer { worker = nil }
        while true {
            // Once per batch, not per conversation looked at.
            let held = held
            guard let next = wanted.first(where: { !held.contains($0.key) }) else { return }
            await send(state: next.value.state)
        }
    }

    private func send(state: Bool) async {
        let held = held
        let picked = wanted.filter { $0.value.state == state && !held.contains($0.key) }.sorted { $0.key < $1.key }.prefix(Self.batchLimit)
        let batch = Dictionary(uniqueKeysWithValues: picked.map { ($0.key, $0.value) })
        inFlight = batch
        defer {
            inFlight = [:]
            persistRetries()
        }
        // What lands or is refused is only the choice this batch carries:
        // a newer one stays queued.
        do {
            let changes = try await writer.setMarkedUnread(batch.keys.sorted(), unread: state)
            for (id, sent) in batch where wanted[id]?.generation == sent.generation { wanted[id] = nil }
            if state {
                // A mark that changed the journal (its answer lists only
                // what changed), with an unmark after a read waiting behind
                // it: its change on the feed is still to come.
                let landed = Set(changes.filter(\.markedUnread).map(\.convoID))
                for id in batch.keys where landed.contains(id) && inFlight[id]?.echoed != true
                    && (retries[id] != nil || wanted[id]?.retries == true) {
                    ownMarkEchoDue.insert(id)
                }
            }
            if batch.values.contains(where: \.retries) { nextRetryDelay = retryDelay }
        } catch {
            Self.logger.warning("POST /unread-marks failed: \(error.localizedDescription, privacy: .public)")
            if state, !Self.refused(error) {
                // A mark whose answer was lost may still have landed: with
                // an unmark after a read behind it, its change may still
                // come. If it never landed, the entry goes once the unmark
                // does.
                for id in batch.keys where inFlight[id]?.echoed != true
                    && (retries[id] != nil || wanted[id]?.retries == true) {
                    ownMarkEchoDue.insert(id)
                }
            }
            var rollBack: [String] = []
            for (id, sent) in batch {
                guard let want = wanted[id], want.generation == sent.generation else { continue }
                wanted[id] = nil
                if want.retries, lastChoice[id] == want.generation {
                    retries[id] = want.generation
                } else if want.rollsBack {
                    rollBack.append(id)
                }
            }
            _ = try? store.setMarkedUnread(rollBack, unread: !state)
            if !retries.isEmpty { scheduleRetry() }
        }
    }

    /// The journal answered 4xx, which it does before it writes the mark:
    /// it never landed. No answer, a 5xx (which can come after the write)
    /// or an answer that is not JSON may follow a mark that did.
    private static func refused(_ error: any Error) -> Bool {
        switch error as? JournalAPIError {
        case .badCredentials, .lockedOut, .rateLimited, .unauthenticated, .forbidden, .notFound, .conflict,
             .approvalRequired, .approvalInvalid, .accountLocked:
            return true
        case .http(let status, _):
            return (400..<500).contains(status)
        case .transport, nil:
            return false
        }
    }

    /// Returns once every write already chosen has been sent or refused.
    /// For tests.
    func waitUntilIdle() async {
        while let task = worker { await task.value }
    }
}
