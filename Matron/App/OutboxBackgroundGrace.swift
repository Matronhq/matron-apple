import UIKit
import MatronJournal

/// Send-then-pocket cover: when the app backgrounds with queued sends
/// still awaiting delivery confirmation, hold a `UIApplication`
/// background task open so the engine's flush (and, if the network just
/// came back, its reconnect) gets a real grace window instead of the
/// process suspending mid-send. Bounded well inside the ~30s the system
/// grants; ends early the moment every queue drains.
///
/// It watches every queue (`QueuedSends`): the chat outbox and the item
/// outbox. What is still waiting when the hold ends is left to a
/// background task (`MatronAppDelegate.scheduleQueuedSend`), and the user
/// is told once (`QueuedSendsNotice`). With no connection at all both
/// happen at the start of the hold, since iOS may cut it short.
///
/// The hold is also a `DatabaseSuspensionController` activity: the flush and
/// its delivery confirmations write the journal, so the databases stay
/// resumed for exactly as long as the background task is open, and are
/// suspended the moment it ends — normally or by expiration.
@MainActor
enum OutboxBackgroundGrace {
    private static let maxHold: TimeInterval = 20

    /// Must run BEFORE the caller reports the background transition to
    /// `DatabaseSuspensionController`, so the activity is already claimed
    /// when the controller decides whether to suspend.
    static func holdIfNeeded(engine: JournalSyncEngine?, queued: QueuedSends?,
                             notice: QueuedSendsNotice = .shared) {
        guard let engine, let queued else { return }
        // One mutable box per hold so the expiration handler and the
        // normal end can't double-end the task.
        final class Token {
            var id: UIBackgroundTaskIdentifier = .invalid
            var activity: DatabaseSuspensionController.Activity?

            func end() {
                // Databases first: once the task ends iOS may suspend at any
                // moment, and the locks have to be gone by then.
                activity?.end()
                activity = nil
                guard id != .invalid else { return }
                UIApplication.shared.endBackgroundTask(id)
                id = .invalid
            }
        }
        let token = Token()
        token.activity = DatabaseSuspensionController.shared.beginActivity(named: "outbox-grace")
        token.id = UIApplication.shared.beginBackgroundTask(withName: "chat.matron.outbox-flush") {
            // The system calls this synchronously on the main thread and
            // suspends right after it returns — so end here, not in a Task
            // hop that would run after the suspension it exists to prepare.
            MainActor.assumeIsolated { token.end() }
        }
        guard token.id != .invalid else {
            // No hold to be had, so nothing may keep the databases resumed:
            // let go first. What the engine still holds queued gets its
            // background task and its notice all the same (the count may
            // read as unknown once the databases are suspended).
            token.end()
            Task {
                let queue = await queued.snapshot()
                if queue.pending {
                    let offline = await engine.isWaitingForNetwork
                    await leftWaiting(queue, offline: offline, notice: notice)
                }
            }
            return
        }
        Task {
            var queue = await queued.snapshot()
            // Asked for now, not when the hold ends: iOS may cut the hold
            // short, and what is still queued then must already have its
            // turn booked. Taken back below if everything goes out.
            if queue.pending { MatronAppDelegate.scheduleQueuedSend() }
            if queue.pending, await engine.isWaitingForNetwork {
                await leftWaiting(queue, offline: true, notice: notice)
            }
            let deadline = Date().addingTimeInterval(maxHold)
            while Date() < deadline, queue.pending {
                try? await Task.sleep(for: .seconds(1))
                queue = await queued.snapshot()
            }
            if queue.pending {
                let offline = await engine.isWaitingForNetwork
                await leftWaiting(queue, offline: offline, notice: notice)
            } else {
                // Everything went out: nothing to tell, a notice put up at
                // the start of the hold comes down, and the background task
                // has nothing left to do.
                MatronAppDelegate.cancelQueuedSend()
                notice.clear()
            }
            token.end()
        }
    }

    /// Sends are still queued and the hold cannot get them out: ask iOS for
    /// time once there is a network, and say so once.
    private static func leftWaiting(_ queue: QueuedSends.Snapshot, offline: Bool,
                                    notice: QueuedSendsNotice) async {
        MatronAppDelegate.scheduleQueuedSend()
        await notice.update(queue, stuck: true, offline: offline)
    }
}
