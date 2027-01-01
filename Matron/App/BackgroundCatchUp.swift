import Foundation
import MatronJournal

/// Whether a silent push should start a catch-up. The journal paces its wakes,
/// but a read on another device also sends one, and each wake iOS grants
/// counts against the app's budget, so one that would find nothing new ends
/// straight away.
enum SilentWakePolicy {
    static let minimumGap: TimeInterval = 5 * 60

    static func shouldCatchUp(inBackground: Bool, lastCatchUpEnded: Date?, now: Date) -> Bool {
        // In front, the live socket already has it.
        guard inBackground else { return false }
        guard let lastCatchUpEnded else { return true }
        return now.timeIntervalSince(lastCatchUpEnded) >= minimumGap
    }
}

/// One background catch-up: reconnect, let the journal replay what this device
/// missed (which also flushes queued sends), and stop in time for iOS.
///
/// Works from the process alone. iOS often relaunches a suspended app that it
/// has since evicted, straight into the background and with no window, so the
/// SwiftUI tree that normally restores the session and starts the sync engine
/// may not exist yet. It reads the session itself rather than relying on that
/// tree: a wake must do the same work on a cold launch as on a warm one. Signed
/// out, the stored session is gone and this does nothing.
@MainActor
enum BackgroundCatchUp {
    /// How long a silent push's run may last before reporting back, inside
    /// the 30 s iOS allows.
    static let silentPushDeadline: Duration = .seconds(27)
    /// How long to wait for the replay to reach the live cursor. Whatever
    /// lands before this is kept: the next wake or foreground resumes from
    /// the cursor it reached.
    private static let replayCap: Duration = .seconds(22)
    /// Lets in-flight journal frames and the outbox flush land.
    private static let settle: Duration = .seconds(2)
    /// How long the new replies of For you items may take after that. They
    /// are a few kilobytes each, and what is missing at the end is fetched
    /// when the app is opened.
    private static let threadCap: Duration = .seconds(5)

    /// Returns whether the run brought anything new: journal events, or
    /// sends delivered. `false` also when signed out.
    ///
    /// `drainWait` is how long to wait for queued sends to go out once the
    /// socket is up (the settle time when `nil`). A run that ends with some
    /// still queued asks iOS for another turn and tells the user once
    /// (`QueuedSendsNotice`); one that empties the queues takes that notice
    /// away.
    @discardableResult
    static func run(dependencies: AppDependencies, drainWait: Duration? = nil,
                    notice: QueuedSendsNotice = .shared) async -> Bool {
        // Installed by the window's bootstrap too; a cold background launch
        // has no window, and a parked engine needs this to hear of a resume.
        dependencies.installLifecycleHooks()
        // The phone may have locked (or unlocked) while this process was
        // suspended, with the notification missed: re-read before any search
        // write can happen.
        dependencies.refreshProtectedDataState(sceneIsActive: false)
        guard let restored = try? await dependencies.auth.restoreSession() else {
            // Signed out: nothing is queued, and a turn booked for queued
            // sends must not keep booking the next one.
            MatronAppDelegate.cancelQueuedSend()
            return false
        }
        let engine = dependencies.syncEngine(for: restored)
        let eventsBefore = await engine.appliedEventCount
        let queued = dependencies.queuedSends(for: restored)
        let queuedBefore = await queued.snapshot()
        // No-op when already running.
        await engine.beginSync()
        await engine.nudge()
        // Before reading the state: a socket that died during the suspension
        // still reads as `.running`, and the wake would end here having
        // fetched nothing.
        await engine.verifyConnection()
        let alreadyCaughtUp = await engine.isConnectedAndCaughtUp
        // The cap is a racing task (not a check inside the loop) because a
        // stream that never yields again would otherwise block the wait until
        // the grant expires.
        let wait = Task {
            for await state in engine.stateStream() {
                if case .running = state { return }
            }
        }
        let cap = Task {
            try? await Task.sleep(for: replayCap)
            wait.cancel()
        }
        await wait.value
        cap.cancel()
        // The item outbox retries on a timer that does not run while the
        // process is suspended: start it now rather than wait for one.
        // Owned by this run and stopped with it, so it never posts or
        // writes after the wake is reported done.
        let itemDrain = queuedBefore.pending ? dependencies.drainItemOutbox(for: restored) : nil
        defer { itemDrain?.cancel() }
        // Owed only when there was a catch-up or sends are still pending.
        var needsSettle = !alreadyCaughtUp
        if !needsSettle { needsSettle = await queued.hasPending }
        let settleStarted = ContinuousClock.now
        if needsSettle {
            try? await Task.sleep(for: settle)
        }
        // While the databases are still open: once the wake is reported
        // done they are suspended, and a reply fetched then is lost. Not
        // after a catch-up that did not finish: the list is as it was. A
        // socket that stayed up had no catch-up to wait for, so the change
        // behind this wake may not be here yet: ask for the list.
        if await engine.isConnectedAndCaughtUp {
            await dependencies.loadForYouThreads(for: restored, askAnyway: alreadyCaughtUp, atMost: threadCap)
        }
        var queuedAfter = await queued.snapshot()
        while queuedAfter.pending, !Task.isCancelled, ContinuousClock.now - settleStarted < (drainWait ?? settle) {
            try? await Task.sleep(for: .milliseconds(500))
            queuedAfter = await queued.snapshot()
        }
        let eventsAfter = await engine.appliedEventCount
        // Called off (iOS's time ran out): whoever cancelled reports the
        // run, and the queue's state is for the next one to judge.
        guard !Task.isCancelled else { return eventsAfter > eventsBefore }
        var offline = false
        if queuedAfter.pending {
            MatronAppDelegate.scheduleQueuedSend()
            offline = await engine.isWaitingForNetwork
        } else {
            MatronAppDelegate.cancelQueuedSend()
        }
        await notice.update(queuedAfter, stuck: queuedAfter.pending, offline: offline)
        return eventsAfter > eventsBefore || (queuedBefore.pending && !queuedAfter.pending)
    }
}
