import Foundation
import Network

/// The engine's view of the network path, behind a seam so a test can drive
/// it. The system implementation wraps `NWPathMonitor`; nothing else in the
/// engine touches the Network framework.
public protocol NetworkPathMonitoring: AnyObject, Sendable {
    /// Starts reporting. `onUpdate` receives whether the path is usable and a
    /// signature (status plus sorted interface names) that is equal for two
    /// callbacks describing the same path. The first callback reports the
    /// current path.
    func start(onUpdate: @escaping @Sendable (_ satisfied: Bool, _ signature: String) -> Void)
    func cancel()
}

/// The real monitor: an `NWPathMonitor` on its own queue.
public final class SystemNetworkPathMonitor: NetworkPathMonitoring, @unchecked Sendable {
    private let monitor = NWPathMonitor()

    public init() {}

    public func start(onUpdate: @escaping @Sendable (_ satisfied: Bool, _ signature: String) -> Void) {
        monitor.pathUpdateHandler = { path in
            let signature = "\(path.status)|\(path.availableInterfaces.map(\.name).sorted().joined(separator: ","))"
            onUpdate(path.status == .satisfied, signature)
        }
        monitor.start(queue: DispatchQueue(label: "chat.matron.journal.path-monitor"))
    }

    public func cancel() {
        monitor.cancel()
    }
}

/// Whether background downloads (picture previews fetched ahead of time)
/// can run now: the network is up. Low Data Mode is deliberately not a
/// stop (a phone hotspot is often in it, and that is where previews ahead
/// of time help most). `onChange` hears each change, to retry work skipped
/// offline.
public final class BackgroundDownloadPolicy: @unchecked Sendable {
    public enum State: Sendable, Equatable { case offline, online }

    private let monitor = NWPathMonitor()
    private let lock = NSLock()
    private var current: State = .offline
    private var handler: (@Sendable (State) -> Void)?

    public init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let state: State = path.status == .satisfied ? .online : .offline
            self?.set(state)
        }
        monitor.start(queue: DispatchQueue(label: "chat.matron.background-downloads"))
    }

    public var state: State {
        lock.lock(); defer { lock.unlock() }
        return current
    }

    public func onChange(_ handler: @escaping @Sendable (State) -> Void) {
        lock.lock(); self.handler = handler; lock.unlock()
    }

    public func cancel() {
        monitor.cancel()
        lock.lock(); handler = nil; lock.unlock()
    }

    private func set(_ value: State) {
        lock.lock()
        let changed = value != current
        current = value
        let h = handler
        lock.unlock()
        if changed { h?(value) }
    }
}
