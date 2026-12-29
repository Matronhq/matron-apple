import Foundation

/// The time limit of a background wake that iOS gives no expiry callback for.
public enum BackgroundDeadline {
    /// Calls `expire` once `delay` has passed, on a thread of its own.
    ///
    /// Not a `Task` on the main actor: a wake can find the main thread busy
    /// for seconds (a list laying itself out on a cold cache), and a limit
    /// that has to wait its turn there passes unnoticed. iOS then suspends
    /// the process with the wake's databases still open, and kills it for
    /// the lock (`0xdead10cc`). Not a detached one either: the cooperative
    /// pool has a thread per core, and synchronous database calls can hold
    /// them all.
    public static func arm(_ delay: Duration, expire: @escaping @Sendable () -> Void) {
        let (seconds, attoseconds) = delay.components
        DispatchQueue.global(qos: .userInitiated)
            .asyncAfter(deadline: .now() + Double(seconds) + Double(attoseconds) / 1e18, execute: expire)
    }
}
