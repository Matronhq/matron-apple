import Foundation
import os

/// Times one catch-up for the Sync screen, and leaves out a catch-up the
/// process was frozen in.
///
/// iOS freezes a backgrounded app between wakes. A catch-up that starts in
/// one wake and ends in the next would count the whole gap, and no clock
/// shows a freeze while the device stays awake. So a ticker notes the time
/// every `tick`. It runs off the engine's actor, so a busy replay cannot
/// hold it up. A gap longer than `freezeLimit` since the last tick means
/// the process did not run for that long. A slow but live catch-up keeps
/// ticking, so it still counts.
final class CatchUpTimer: Sendable {
    private struct State {
        var lastTick: ContinuousClock.Instant
        var froze = false
    }

    private let startedAt: ContinuousClock.Instant
    private let freezeLimit: Duration
    private let state: OSAllocatedUnfairLock<State>
    private let ticker = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)

    init(tick: Duration = .seconds(1), freezeLimit: Duration = .seconds(3),
         startedAt: ContinuousClock.Instant = .now, runsTicker: Bool = true) {
        self.startedAt = startedAt
        self.freezeLimit = freezeLimit
        state = OSAllocatedUnfairLock(initialState: State(lastTick: startedAt))
        guard runsTicker else { return }
        let task = Task.detached { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: tick)
                guard !Task.isCancelled, let self else { return }
                self.noteTick(at: .now)
            }
        }
        ticker.withLock { $0 = task }
    }

    deinit { cancel() }

    func noteTick(at now: ContinuousClock.Instant) {
        state.withLock { state in
            if now - state.lastTick > freezeLimit { state.froze = true }
            state.lastTick = now
        }
    }

    /// Ends the timing. Returns the catch-up's length in seconds, or nil
    /// when the process was frozen during it. The check includes the time
    /// since the last tick: after a wake, the catch-up can finish before the
    /// ticker runs again.
    func finish(at now: ContinuousClock.Instant = .now) -> Double? {
        cancel()
        let froze = state.withLock { $0.froze || now - $0.lastTick > freezeLimit }
        guard !froze else { return nil }
        let elapsed = now - startedAt
        return Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
    }

    func cancel() {
        ticker.withLock { task in
            task?.cancel()
            task = nil
        }
    }
}
