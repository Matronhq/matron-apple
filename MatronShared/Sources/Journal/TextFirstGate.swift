import Foundation

/// Lets the text of a thread or a chat go ahead of pictures and whole
/// lists.
///
/// Every request to the journal shares one connection. A thread's replies
/// are a few kilobytes, a picture or a whole list hundreds of times that,
/// and on a slow connection the small answer arrives only once the large
/// one has made room. So a large read that has not started yet waits while
/// text is being read. One already running is left alone.
///
/// The wait has a limit, so a read that stalls cannot keep pictures away.
final class TextFirstGate: @unchecked Sendable {
    /// The longest a large read waits. Text normally takes a fraction of a
    /// second.
    static let waitLimit: Duration = .seconds(3)

    enum Kind: Equatable {
        /// The words on a screen: a thread, or a chat's messages.
        case text
        /// A file, a picture, or a list the journal only sends whole.
        case large
        case other
    }

    private let lock = NSLock()
    private var reading = 0
    private var waiting: [UUID: CheckedContinuation<Void, Never>] = [:]
    private let waitLimit: Duration

    init(waitLimit: Duration = TextFirstGate.waitLimit) {
        self.waitLimit = waitLimit
    }

    var waitingCount: Int { lock.withLock { waiting.count } }

    static func kind(method: String, path: String) -> Kind {
        guard method == "GET" else { return .other }
        let parts = path.split(separator: "/")
        switch (parts.first, parts.count) {
        case ("items", 2): return .text
        case ("convo", 3) where parts[2] == "messages": return .text
        case ("media", 2): return .large
        case ("media", 3) where parts[2] == "preview": return .large
        case ("missions", 1), ("projects", 1), ("roster", 1), ("snapshot", 1): return .large
        default: return .other
        }
    }

    /// Runs `read`, in its turn.
    func run<T>(_ kind: Kind, _ read: () async throws -> T) async throws -> T {
        switch kind {
        case .text:
            lock.withLock { reading += 1 }
            defer { textEnded() }
            return try await read()
        case .large:
            await waitForText()
            try Task.checkCancellation()
            return try await read()
        case .other:
            return try await read()
        }
    }

    private func textEnded() {
        let free: [CheckedContinuation<Void, Never>] = lock.withLock {
            reading -= 1
            guard reading == 0 else { return [] }
            defer { waiting.removeAll() }
            return Array(waiting.values)
        }
        for continuation in free { continuation.resume() }
    }

    private func waitForText() async {
        guard lock.withLock({ reading > 0 }) else { return }
        let id = UUID()
        let limit = Task { [waitLimit] in
            try? await Task.sleep(for: waitLimit)
            self.stopWaiting(id)
        }
        defer { limit.cancel() }
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let waits = lock.withLock {
                    // Checked again under the lock: the text may have
                    // arrived, or this read been cancelled, since.
                    guard reading > 0, !Task.isCancelled else { return false }
                    waiting[id] = continuation
                    return true
                }
                if !waits { continuation.resume() }
            }
        } onCancel: {
            stopWaiting(id)
        }
    }

    private func stopWaiting(_ id: UUID) {
        lock.withLock { waiting.removeValue(forKey: id) }?.resume()
    }
}
