import SwiftUI
import UserNotifications
import MatronViewModels

/// Mirrors the For you count onto the app icon: the number on the For you
/// tab, and the one the journal puts in its pushes. Its own view, so that a
/// change re-evaluates this alone and not the shell.
struct AppIconBadgeFeed: View {
    let items: ItemsPanelViewModel
    var setBadge: (Int) -> Void = { UNUserNotificationCenter.current().setBadgeCount($0) { _ in } }
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
            .onChange(of: items.appBadgeCount, initial: true) { _, _ in write() }
            // While the app was away the icon followed pushes, so coming
            // back ends on the app's own count even when that has not
            // changed since. If it is still catching up, its own change
            // writes it.
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { write() }
            }
    }

    private func write() {
        if let count = items.appBadgeCount { setBadge(count) }
    }
}
