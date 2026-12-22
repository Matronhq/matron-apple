import SwiftUI
import MatronModels
import MatronDesignSystem
import MatronViewModels

/// Settings → General: how the app looks and behaves day to day —
/// appearance, the voice note key, the defaults for new chats and
/// auto-archive.
struct MacGeneralSettingsPane: View {
    @AppStorage(VoiceNoteHotkeyKey.storageKey) private var voiceHotkeyRaw = VoiceNoteHotkeyKey.default.rawValue
    @AppStorage(MacSyncLifecycle.stayConnectedKey) private var stayConnected = false
    let session: UserSession
    let deps: AppDependencies

    var body: some View {
        Form {
            Section("Appearance") {
                // Writes MatronAppearance.storageKey; MatronMacApp's root
                // @AppStorage observes the same key and applies it via
                // NSApp.appearance, so the switch is live app-wide.
                AppearancePicker()
            }
            Section {
                // Same pattern: MatronMacApp's root observes the key and
                // re-registers the Carbon hotkey live.
                Picker("Voice note key", selection: $voiceHotkeyRaw) {
                    ForEach(VoiceNoteHotkeyKey.allCases) { key in
                        Text(key.label).tag(key.rawValue)
                    }
                }
            } header: {
                Text("Voice notes")
            } footer: {
                Text("Press the key from any app to start a voice note in the open chat, and again to send it. On Apple keyboards F5 is the Dictation key: turn off the Dictation shortcut in System Settings → Keyboard, or pick another key.")
                    .font(.caption)
                    .foregroundStyle(.matronSecondary)
            }
            Section {
                Toggle("Stay connected in the background", isOn: $stayConnected)
            } header: {
                Text("Connection")
            } footer: {
                Text("When this is off, Matron disconnects a minute after its windows are hidden or covered, to save battery. Notifications and the Dock badge still update, though changes in muted chats can take a few minutes to show. Turn this on to stay connected all the time. This uses more battery.")
                    .font(.caption)
                    .foregroundStyle(.matronSecondary)
            }
            MacNewChatDefaultsSection(store: deps.newChatDefaults(for: session))
            MacDisplayModeSettingsSection(store: deps.userSettings(for: session))
            MacAutoArchiveSettingsSection(store: deps.userSettings(for: session))
        }
        .formStyle(.grouped)
        .frame(width: MacSettingsLayout.paneWidth, height: 600)
        // On opening as well as on every connect: a `defaults` frame missed
        // while the socket was down is caught here.
        .task { await deps.newChatDefaults(for: session).refresh() }
        // Display mode and Archive stay hidden until the settings store has
        // loaded; the For you section refreshes it on the Coordinator pane,
        // so this pane needs its own read to recover a missed connect-time
        // fetch.
        .task { await deps.userSettings(for: session).refresh() }
    }
}
