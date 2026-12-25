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
        let transfers: Bool?
        func coordinatorConsent() async throws -> Bool? { enabled }
        func setCoordinatorConsent(_ enabled: Bool) async throws -> Bool? { enabled }
        func coordinatorTransferConsent() async throws -> Bool? { transfers }
        func setCoordinatorTransferConsent(_ enabled: Bool) async throws -> Bool? { enabled }
    }

    struct Settings: UserSettingsProviding {
        let stored: UserSettings
        func userSettings() async throws -> UserSettings { stored }
        func updateUserSettings(notices: Bool) async throws -> UserSettings { stored }
    }

    /// The two stores as the Settings screen holds them once the journal
    /// has answered. `autoApprove: nil` and `transfers: nil` are a journal
    /// the app did not read them from: the screen as it was before the
    /// switches.
    @MainActor
    static func stores(consent: Bool, autoApprove: Bool?,
                       transfers: Bool?) async -> (CoordinatorConsentStore, UserSettingsStore) {
        let consentStore = CoordinatorConsentStore(api: Consent(enabled: consent, transfers: transfers))
        await consentStore.load()
        let settings = UserSettingsStore(
            api: Settings(stored: UserSettings(notices: true, autoApproveCoordinatorAsks: autoApprove)),
            updates: { AsyncStream { $0.finish() } },
            connectionStates: { AsyncStream { $0.finish() } })
        await settings.refresh()
        return (consentStore, settings)
    }

    /// The renders: name, consent switch, auto-approve switch, file
    /// transfers switch, whether this device can't sign for the account's
    /// approval key (`locked`), and whether the last read of the keys
    /// failed (`keysUnread`, which offers Try again). The "cant-sign" pair
    /// is the same account drawn as it was before the lock and with it.
    static let cases: [(name: String, consent: Bool, autoApprove: Bool?, transfers: Bool?, locked: Bool,
                        keysUnread: Bool)] = [
        ("coordinator-before", true, nil, nil, false, false),
        ("coordinator-after-off", true, false, false, false, false),
        ("coordinator-after-on", true, true, true, false, false),
        ("coordinator-after-consent-off", false, false, false, false, false),
        ("coordinator-cant-sign-before", true, false, true, false, false),
        ("coordinator-cant-sign-after", true, false, true, true, false),
        ("coordinator-cant-sign-retry", true, false, true, true, true),
    ]
}
#endif
