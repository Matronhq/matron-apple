import SwiftUI
import MatronViewModels

/// The Coordinator's approval switches in Settings, the same on iPhone and
/// Mac. First the journal's consent switch (`/coordinator`): on, the
/// Coordinator may answer chat and spawn cards for the user, and each card
/// then says so, with its reason. Under it, the auto-approve switch
/// (`/settings`): on, the journal approves the spawns and chat invites the
/// Coordinator makes on the user's own word without asking. The journal
/// only acts on the second while the first is on, so it is greyed out
/// with the first off. Last, the file-transfers switch (`/coordinator`
/// `transfer_consent`): on, the Coordinator may approve files it had
/// another session send. It stands on its own, as on the web. Each is
/// hidden until the journal answers, and on a journal without it.
struct CoordinatorApprovalSwitches: View {
    let consent: CoordinatorConsentStore
    let userSettings: UserSettingsStore

    static let transfersTitle = "Let the Coordinator approve file transfers"
    static let transfersHelp = "Files it had another session send. Flagged files, user-only boxes and its own sends stay yours."

    var body: some View {
        if let enabled = consent.isEnabled {
            Toggle("Let the Coordinator approve chats and spawns", isOn: Binding(
                get: { enabled },
                set: { value in Task { await consent.set(value) } }))
            if let message = consent.errorMessage {
                Text(message).font(.caption).foregroundStyle(.red)
            }
            if userSettings.showsAutoApprove {
                Toggle(UserSettingsStore.autoApproveTitle, isOn: Binding(
                    get: { userSettings.settings?.autoApproveCoordinatorAsks ?? false },
                    set: { on in Task { await userSettings.setAutoApproveCoordinatorAsks(on) } }))
                    .disabled(!enabled)
                if let message = userSettings.autoApproveErrorMessage {
                    Text(message).font(.caption).foregroundStyle(.red)
                }
            }
        }
        if let transfers = consent.transfersEnabled {
            Toggle(isOn: Binding(
                get: { transfers },
                set: { value in Task { await consent.setTransfers(value) } })) {
                Text(Self.transfersTitle)
                Text(Self.transfersHelp)
            }
            if let message = consent.transfersErrorMessage {
                Text(message).font(.caption).foregroundStyle(.red)
            }
        }
    }
}
