import Foundation
import GRDB
import os

/// Decides when this process's SQLite databases must give up their file
/// locks, so iOS never suspends the app while it holds one.
///
/// Why this exists: both databases the iPhone app writes — the journal
/// mirror and the search index — live in the `group.chat.matron` App Group
/// container, and iOS terminates a process that is suspended while holding a
/// lock on a file there (RUNNINGBOARD `0xdead10cc`). Eight such kills were
/// pulled from a single phone across builds 1.0.4 → 1.2.0, each with a
/// `GRDB.DatabaseQueue` thread mid-`sqlite3_step` at suspension time.
///
/// The mechanism is GRDB's own: databases opened with
/// `Configuration.observesSuspensionNotifications` interrupt whatever they
/// are running when `Database.suspendNotification` is posted, roll back any
/// open transaction at their next locking statement, and refuse every new
/// write (and every read outside WAL mode) with `SQLITE_ABORT` /
/// `SQLITE_INTERRUPT` until `Database.resumeNotification`. Callers see those
/// as ordinary thrown write errors, and the ones that matter already treat a
/// thrown write as "nothing happened": the journal cursor advances inside the
/// same transaction as the event insert, so a refused frame is simply
/// replayed after the next reconnect.
///
/// What this type adds is WHEN. Suspending on every background transition
/// would break the work the app legitimately does in the background — the
/// BGAppRefresh catch-up and the outbox grace window both write the journal
/// with the app backgrounded. So the rule is: databases run while the app is
/// in the foreground or any background activity is in flight, and are
/// suspended the moment the app is in the background with none. Each
/// background entry point claims an `Activity` for its lifetime and ends it
/// in its normal AND its expiration path; the expiration path is the one that
/// matters, because iOS suspends the process right after it returns.
///
/// Thread-safe and synchronous on purpose: a background task's expiration
/// handler must have released the locks by the time it returns, and
/// `BGTask.expirationHandler` is not guaranteed to run on the main thread, so
/// an actor or main-actor hop would release them too late. Transitions are
/// applied inside the state lock so two racing callers can never post
/// suspend/resume out of order; the default `apply` only posts GRDB's
/// notifications, whose observers flip a flag and call `sqlite3_interrupt`
/// without ever calling back into this type.
///
/// Posting is not releasing. GRDB only asks: the write in progress gives its
/// lock up when its own thread reaches the next check and has rolled back,
/// which means more reads when the pages are not in memory. A phone was
/// killed with one thread telling iOS its background task was done and
/// another still inside `ROLLBACK`. So every call that leaves the databases
/// suspended also waits, outside the state lock, until the writers it knows
/// of (`databaseDidOpen(_:named:waitForWriter:)`) have let go, for at most
/// `writerWaitLimit`.
public final class DatabaseSuspensionController: @unchecked Sendable {
    /// The process-wide instance the iOS app drives. GRDB's suspension
    /// notifications are process-global too — one post suspends every
    /// database that observes them — so a single decision point mirrors the
    /// mechanism it controls. Tests build their own instances.
    public static let shared = DatabaseSuspensionController()

    /// A claim that background work which may touch a database is in flight.
    /// `end()` is idempotent, so a task's expiration handler and its normal
    /// completion can both call it without double-releasing.
    public final class Activity: @unchecked Sendable {
        fileprivate let id: Int
        public let name: String
        private weak var controller: DatabaseSuspensionController?

        fileprivate init(id: Int, name: String, controller: DatabaseSuspensionController) {
            self.id = id
            self.name = name
            self.controller = controller
        }

        public func end() {
            controller?.endActivity(id: id)
        }
    }

    private struct State {
        var inBackground = false
        var activities: [Int: String] = [:]
        var nextActivityID = 0
        /// Whether `apply(true)` was the last transition applied. Starts
        /// `false` because a freshly opened GRDB database is not suspended.
        var suspended = false

        var shouldSuspend: Bool { inBackground && activities.isEmpty }
    }

    private static let logger = os.Logger(subsystem: "chat.matron", category: "db-suspension")

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let apply: @Sendable (_ suspend: Bool) -> Void
    private let resumeHandler = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)

    /// A database whose writer has to let go before a suspension is over.
    /// Holds it weakly: signing out closes a store that this never hears of.
    private struct Writer: Sendable {
        let name: String
        let isOpen: @Sendable () -> Bool
        let waitUntilFree: @Sendable () -> Void
    }

    private let writers = OSAllocatedUnfairLock<[Writer]>(initialState: [])
    private let writerWaitLimit: TimeInterval
    /// Waiting blocks a thread per database, on a queue of the highest
    /// class: GRDB's writer queue takes on the class of whoever waits for
    /// it, so a write that was running at background priority is hurried.
    private let waitQueue = DispatchQueue(label: "chat.matron.db-suspension.wait",
                                          qos: .userInteractive, attributes: .concurrent)

    /// - Parameter writerWaitLimit: the longest a suspending call waits for
    ///   the writers, in seconds. Short, because the caller can be the main
    ///   thread on its way to the background, or an expiration handler.
    /// - Parameter apply: performs a transition — `true` suspends, `false`
    ///   resumes. Only ever called on an actual change (plus the explicit
    ///   re-assert in `databaseDidOpen()`). The default posts GRDB's
    ///   notifications; tests inject a recorder.
    public init(writerWaitLimit: TimeInterval = 1,
                apply: @escaping @Sendable (_ suspend: Bool) -> Void = DatabaseSuspensionController.postGRDBNotification) {
        self.writerWaitLimit = writerWaitLimit
        self.apply = apply
    }

    /// GRDB's own suspend/resume broadcast, received by every database
    /// opened with `observesSuspensionNotifications`.
    public static func postGRDBNotification(suspend: Bool) {
        NotificationCenter.default.post(
            name: suspend ? Database.suspendNotification : Database.resumeNotification, object: nil)
    }

    /// Installs a hook run after every resume — the iOS host flushes the
    /// search writes that were refused while suspended. Runs outside the
    /// state lock, on whichever thread caused the resume; it should only
    /// schedule work.
    public func setResumeHandler(_ handler: @escaping @Sendable () -> Void) {
        resumeHandler.withLock { $0 = handler }
    }

    /// Whether the databases are currently suspended.
    public var isSuspended: Bool {
        state.withLock { $0.suspended }
    }

    /// Names of the background activities currently holding the databases
    /// open — diagnostics only.
    public var activeActivityNames: [String] {
        state.withLock { $0.activities.values.sorted() }
    }

    /// Records a foreground/background transition. Entering the foreground
    /// resumes at once; entering the background suspends unless an activity
    /// is in flight — so a caller that starts background work in response to
    /// the same transition must `beginActivity` BEFORE calling this, or the
    /// work's first writes land in a suspend/resume blip.
    public func setInBackground(_ inBackground: Bool) {
        update { $0.inBackground = inBackground }
    }

    /// Claims the databases for a piece of background work. Resumes them if
    /// they were suspended (a BGAppRefresh wake arrives with them suspended
    /// from the previous background transition).
    public func beginActivity(named name: String) -> Activity {
        let id = update { state -> Int in
            let id = state.nextActivityID
            state.nextActivityID += 1
            state.activities[id] = name
            return id
        }
        return Activity(id: id, name: name, controller: self)
    }

    /// Re-asserts the current decision on a database that was just opened.
    /// GRDB suspension is per-connection state set when the notification is
    /// posted: a database opened AFTER the last `suspendNotification` starts
    /// unsuspended and would hold its locks straight into the next
    /// suspension. Posting again is harmless for the databases that were
    /// already suspended (GRDB's `suspend()` is idempotent).
    ///
    /// Posts under the state lock, like every transition — see `update`.
    public func databaseDidOpen() {
        state.withLockUnchecked { state in
            if state.suspended { apply(true) }
        }
    }

    /// `databaseDidOpen()` for a database that writes, which every
    /// suspension from now on also waits for.
    ///
    /// - Parameter waitForWriter: returns once the write in progress, if
    ///   any, has ended. It runs on a thread of its own and must not execute
    ///   a statement: a suspended database refuses those.
    public func databaseDidOpen<Owner: AnyObject & Sendable>(
        _ database: Owner, named name: String, waitForWriter: @escaping @Sendable (Owner) -> Void
    ) {
        let writer = Writer(name: name,
                            isOpen: { [weak database] in database != nil },
                            waitUntilFree: { [weak database] in
                                if let database { waitForWriter(database) }
                            })
        writers.withLock { writers in
            writers.removeAll { !$0.isOpen() }
            writers.append(writer)
        }
        databaseDidOpen()
    }

    /// Blocks until every open writer has let go of its lock, or
    /// `writerWaitLimit` has passed. The result goes in the log, where it
    /// tells apart the two ways a `0xdead10cc` can still happen: a lock held
    /// past the limit, or databases that were never suspended at all.
    private func waitForWriters() {
        let open = writers.withLock { writers in
            writers.removeAll { !$0.isOpen() }
            return writers
        }
        guard !open.isEmpty else { return }
        let clock = ContinuousClock()
        let start = clock.now
        let busy = OSAllocatedUnfairLock(initialState: open.map(\.name))
        let group = DispatchGroup()
        for writer in open {
            waitQueue.async(group: group) {
                writer.waitUntilFree()
                busy.withLock { names in
                    if let index = names.firstIndex(of: writer.name) { names.remove(at: index) }
                }
            }
        }
        let outcome = group.wait(timeout: .now() + writerWaitLimit)
        let elapsed = clock.now - start
        if outcome == .success {
            Self.logger.notice("writers free after \(elapsed, privacy: .public)")
        } else {
            Self.logger.error("still writing after \(elapsed, privacy: .public): \(busy.withLock { $0 }, privacy: .public)")
        }
    }

    private func endActivity(id: Int) {
        update { $0.activities.removeValue(forKey: id) }
    }

    /// Applies `mutate`, then performs the suspend/resume transition the new
    /// state calls for (if any) while still holding the lock. The resume
    /// hook runs after the lock is released, and so does the wait for the
    /// writers. That wait is for every call that leaves the databases
    /// suspended, not only the one that suspended them: an expiry can end an
    /// activity its normal completion is still ending, and must not return
    /// to iOS ahead of it.
    ///
    /// `apply` (GRDB's notification post) runs UNDER the unfair lock, which
    /// is what keeps suspend/resume posts in state order. The price: nothing
    /// observing `Database.suspendNotification` / `resumeNotification` may
    /// call back into this controller — `os_unfair_lock` is not recursive,
    /// so that would deadlock (or trap) on the spot. GRDB's own observers
    /// only flip a flag and call `sqlite3_interrupt`. Anything that must
    /// react to a resume belongs in `setResumeHandler`, which runs after
    /// the lock is released.
    @discardableResult
    private func update<R>(_ mutate: (inout State) -> R) -> R {
        let (result, resumed, suspended) = state.withLockUnchecked { state -> (R, Bool, Bool) in
            let result = mutate(&state)
            let target = state.shouldSuspend
            guard target != state.suspended else { return (result, false, target) }
            state.suspended = target
            let inBackground = state.inBackground
            let activities = state.activities.values.sorted()
            Self.logger.notice("databases \(target ? "suspended" : "resumed", privacy: .public); background=\(inBackground) activities=\(activities, privacy: .public)")
            apply(target)
            return (result, !target, target)
        }
        if suspended { waitForWriters() }
        if resumed, let handler = resumeHandler.withLock({ $0 }) { handler() }
        return result
    }
}
