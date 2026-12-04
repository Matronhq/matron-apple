import SwiftUI

/// Covers a view whenever the app is not in front, so the snapshot iOS
/// takes for the app switcher doesn't show it. For a two-factor setup key
/// and recovery codes, which must not sit in that snapshot even when app
/// lock (which shields the whole app) is off.
private struct HiddenWhenAppInactive: ViewModifier {
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        content
            .privacySensitive()
            .overlay {
                if scenePhase != .active {
                    Rectangle().fill(Color(uiColor: .secondarySystemGroupedBackground))
                }
            }
    }
}

extension View {
    /// See `HiddenWhenAppInactive`.
    func hiddenWhenAppInactive() -> some View {
        modifier(HiddenWhenAppInactive())
    }
}
