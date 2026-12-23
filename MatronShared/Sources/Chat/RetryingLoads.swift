import Foundation

/// Loads a list of things (an item thread's pictures), a few at once, and
/// tries the ones that failed again after a wait, then a longer one.
///
/// A picture fails to load when the device is briefly offline (a phone
/// hotspot losing DNS, a train tunnel) or the journal is restarting. Without
/// a retry it stays a grey box until the user leaves the thread and comes
/// back. Each round runs only the ids that failed in the one before, so a
/// picture that keeps failing never holds a slot the others need. The loop
/// ends when everything has loaded, the waits run out, or the task is
/// cancelled (the thread went off screen).
public enum RetryingLoads {
    /// The waits between rounds: about four minutes in all.
    public static let threadImageDelays: [Duration] = [.seconds(2), .seconds(5), .seconds(15), .seconds(30), .seconds(60), .seconds(120)]

    /// - Parameters:
    ///   - attempt: loads one id; true when it is settled (loaded, or gone
    ///     for good), false for a failure worth trying again.
    ///   - sleep: the wait, replaceable in tests.
    public static func run(
        _ ids: [String],
        maxConcurrent: Int,
        delays: [Duration] = threadImageDelays,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        _ attempt: @escaping @Sendable (String) async -> Bool
    ) async {
        var pending = ids
        var waits = delays.makeIterator()
        while !pending.isEmpty, !Task.isCancelled {
            let failed = await round(pending, maxConcurrent: max(1, maxConcurrent), attempt)
            guard !failed.isEmpty, !Task.isCancelled, let wait = waits.next() else { return }
            do { try await sleep(wait) } catch { return }
            // In the caller's order, so the top of the thread comes first.
            pending = pending.filter(failed.contains)
        }
    }

    private static func round(_ ids: [String], maxConcurrent: Int,
                              _ attempt: @escaping @Sendable (String) async -> Bool) async -> Set<String> {
        await withTaskGroup(of: (String, Bool).self) { group in
            var next = ids.makeIterator()
            var failed: Set<String> = []
            for _ in 0..<maxConcurrent {
                guard let id = next.next() else { break }
                group.addTask { (id, await attempt(id)) }
            }
            while let (id, settled) = await group.next() {
                if !settled { failed.insert(id) }
                guard !Task.isCancelled else { group.cancelAll(); continue }
                if let id = next.next() { group.addTask { (id, await attempt(id)) } }
            }
            return failed
        }
    }
}
