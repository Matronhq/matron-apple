import SwiftUI
import MatronJournal
import MatronViewModels

/// Settings → Display mode (`/settings` `display_mode`): Quiet, Standard
/// or Developer. Synced per user, so a change here shows on the Mac at
/// once. For now it sets where the Coordinator chat starts: Quiet in
/// Quiet, Everything otherwise. Hidden on a journal without the setting,
/// and until the first read answers.
struct DisplayModeSettingsSection: View {
    let store: UserSettingsStore

    var body: some View {
        if store.showsDisplayMode {
            Section {
                Picker(UserSettingsStore.displayModeTitle, selection: Binding(
                    get: { store.displayMode },
                    set: { mode in Task { await store.setDisplayMode(mode) } }
                )) {
                    ForEach(DisplayMode.allCases, id: \.self) { mode in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(mode.title)
                            Text(mode.summary)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        .tag(mode)
                        .accessibilityIdentifier("settings.displayMode.\(mode.rawValue)")
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
                if let error = store.displayModeErrorMessage {
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
            } header: {
                Text(UserSettingsStore.displayModeTitle)
            } footer: {
                Text(UserSettingsStore.displayModeFooter)
            }
        }
    }
}
