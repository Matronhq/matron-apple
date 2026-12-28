import Foundation
import Observation
import MatronModels

/// Decides when a screen should say the connection is down.
///
/// A drop of a second or two (a network change, a planned reconnect) is
/// not worth a banner that moves the screen about, so the notice appears
/// only once the engine has been disconnected for `delay`, and goes the
/// moment it is connected again. While it is up it follows the engine's
/// state at once (connecting, offline and its reason).
@MainActor
@Observable
public final class ConnectionNoticeModel {
    public enum Notice: Equatable, Sendable {
        case none
        case connecting
        case offline(reason: String?)
    }

    public static let defaultDelay: Duration = .seconds(4)

    /// What to show now.
    public private(set) var notice: Notice = .none
    /// Whether a connection has been seen: "Reconnecting…" rather than
    /// "Connecting…".
    public private(set) var hasEverConnected = false

    @ObservationIgnored private let delay: Duration
    /// The disconnected state waiting out the delay.
    @ObservationIgnored private var waiting: Notice = .none
    @ObservationIgnored private var timer: Task<Void, Never>?

    public init(delay: Duration = ConnectionNoticeModel.defaultDelay) {
        self.delay = delay
    }

    /// Feeds every state of `states` to `note` until the stream ends or
    /// the task is cancelled.
    public func observe(_ states: AsyncStream<SyncConnectionState>) async {
        for await state in states {
            note(state)
        }
        timer?.cancel()
        timer = nil
    }

    public func note(_ state: SyncConnectionState) {
        switch state {
        case .running, .catchingUp:
            hasEverConnected = true
            timer?.cancel()
            timer = nil
            waiting = .none
            if notice != .none { notice = .none }
        case .connecting:
            disconnected(.connecting)
        case .offline(let reason):
            disconnected(.offline(reason: reason))
        }
    }

    private func disconnected(_ wanted: Notice) {
        guard notice == .none else {
            if notice != wanted { notice = wanted }
            return
        }
        waiting = wanted
        guard timer == nil else { return }
        timer = Task { [weak self, delay] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            self.timer = nil
            self.notice = self.waiting
        }
    }
}
