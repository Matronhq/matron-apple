import SwiftUI
import MatronJournal
import MatronViewModels

/// Mac twin of `DisplayModeSettingsSection`, on the Settings scene's
/// General tab: Quiet, Standard or Developer (`/settings` `display_mode`).
/// Hidden on a journal without the setting, and until the first read
/// answers.
struct MacDisplayModeSettingsSection: View {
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
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .tag(mode)
                    }
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
                if let error = store.displayModeErrorMessage {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            } header: {
                Text(UserSettingsStore.displayModeTitle)
            } footer: {
                Text(UserSettingsStore.displayModeFooter)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}
