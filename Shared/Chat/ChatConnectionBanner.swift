import SwiftUI
import MatronDesignSystem
import MatronModels
import MatronViewModels

/// The connection banner, inside a chat: the same strip the chat list
/// shows, here because a chat can stay open for a long time with the list
/// out of sight, and without it nothing says why a reply is not arriving.
///
/// It appears only once the connection has been down for a few seconds
/// (`ConnectionNoticeModel`), and takes no space otherwise. Compiled into
/// both apps (each has its own `AppDependencies` type).
struct ChatConnectionBanner: View {
    @Environment(\.appDependencies) private var deps
    @Environment(\.currentSession) private var session
    /// The host knows the connection is down on purpose (the Mac drops it
    /// while nothing is visible): say nothing.
    var suppressed = false
    /// How the host frames a banner at the top of its chat column (the Mac
    /// insets and rounds it; the phone runs it edge to edge).
    var framed: (ConnectionStatusBanner) -> AnyView = { AnyView($0) }
    @State private var model = ConnectionNoticeModel()

    private var bannerState: SyncBannerState? {
        guard !suppressed else { return nil }
        switch model.notice {
        case .none: return nil
        case .connecting: return .connecting
        case .offline(let reason): return .offline(reason: reason)
        }
    }

    var body: some View {
        // A stack, not a `Group`: with nothing to show it is still a view,
        // so the task below runs.
        VStack(spacing: 0) {
            if let bannerState {
                framed(ConnectionStatusBanner(state: bannerState, hasEverConnected: model.hasEverConnected))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: bannerState)
        .task(id: session?.userID) {
            guard let deps, let session else { return }
            await model.observe(deps.syncEngine(for: session).stateStream())
        }
    }
}
