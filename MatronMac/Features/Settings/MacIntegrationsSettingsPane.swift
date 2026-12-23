import SwiftUI
import MatronViewModels

/// Settings → Integrations on the Mac: the shared screen in its own
/// navigation stack, so an integration's detail pushes inside the tab.
/// The tab shows only while integration identities are switched on.
struct MacIntegrationsSettingsPane: View {
    let makeModel: @MainActor () -> IntegrationsViewModel

    var body: some View {
        NavigationStack {
            IntegrationsScreen(model: makeModel())
        }
        .frame(width: MacSettingsLayout.paneWidth, height: 560)
    }
}
