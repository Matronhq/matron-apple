#if DEBUG
import Foundation
import MatronJournal
import MatronModels
import MatronViewModels

/// Made-up journal answers for the Coordinator approval switches, for the
/// render harnesses.
enum CoordinatorApprovalFixtures {
    struct Consent: CoordinatorConsentProviding {
        let enabled: Bool
        func coordinatorConsent() async throws -> Bool? { enabled }
        func setCoordinatorConsent(_ enabled: Bool) async throws -> Bool? { enabled }
    }

    struct Settings: UserSettingsProviding {
        let stored: UserSettings
        func userSettings() async throws -> UserSettings { stored }
        func updateUserSettings(notices: Bool) async throws -> UserSettings { stored }
    }

    /// The two stores as the Settings screen holds them once the journal
    /// has answered. `autoApprove: nil` is a journal without the setting:
    /// the screen as it was before the switch.
    @MainActor
    static func stores(consent: Bool, autoApprove: Bool?) async -> (CoordinatorConsentStore, UserSettingsStore) {
        let consentStore = CoordinatorConsentStore(api: Consent(enabled: consent))
        await consentStore.load()
        let settings = UserSettingsStore(
            api: Settings(stored: UserSettings(notices: true, autoApproveCoordinatorAsks: autoApprove)),
            updates: { AsyncStream { $0.finish() } },
            connectionStates: { AsyncStream { $0.finish() } })
        await settings.refresh()
        return (consentStore, settings)
    }

    /// The renders: name, consent switch, auto-approve switch.
    static let cases: [(name: String, consent: Bool, autoApprove: Bool?)] = [
        ("coordinator-before", true, nil),
        ("coordinator-after-off", true, false),
        ("coordinator-after-on", true, true),
        ("coordinator-after-consent-off", false, false),
    ]
}
#endif
