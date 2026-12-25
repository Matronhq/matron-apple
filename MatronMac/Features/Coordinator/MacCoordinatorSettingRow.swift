import SwiftUI
import MatronModels
import MatronViewModels

/// Settings → General → Coordinator (app shell, spec §5b): current chat's
/// title with Change and Clear, through `@AppStorage` on the per-user key,
/// and the Routines sheet.
struct MacCoordinatorSettingRow: View {
    let session: UserSession
    let deps: AppDependencies
    @AppStorage private var convoID: String?
    @State private var showingChooser = false
    @State private var showingRoutines = false
    @State private var saveError: String?
    @State private var consent: CoordinatorConsentStore

    init(session: UserSession, deps: AppDependencies) {
        self.session = session
        self.deps = deps
        _convoID = AppStorage(CoordinatorSetting.defaultsKey(for: session.userID))
        _consent = State(initialValue: CoordinatorConsentStore(api: deps.coordinatorConsentService(for: session)))
    }

    private var title: String? {
        guard let convoID else { return nil }
        let stored = (try? deps.journalStore(for: session).conversation(id: convoID))?.title
        return (stored?.isEmpty == false) ? stored : convoID
    }

    private func save(_ id: String?) {
        Task { @MainActor in saveError = await deps.setCoordinator(id, for: session) }
    }

    var body: some View {
        Section("Coordinator") {
            if let title {
                LabeledContent("Conversation", value: title)
                HStack {
                    Button("Change…") { showingChooser = true }
                    Button("Clear", role: .destructive) { save(nil) }
                }
                .disabled(locked)
            } else {
                Text("No coordinator conversation yet.").foregroundStyle(.matronSecondary)
                Button("Choose…") { showingChooser = true }
                    .disabled(locked)
            }
            consentToggle
            LabeledContent("Routines") {
                Button("Routines…") { showingRoutines = true }
                    .accessibilityIdentifier("settings.routines")
            }
        }
        .task {
            async let settings: Void = userSettings.refresh()
            // Whether this device can sign for the account's key, read again
            // each time, as a key added or removed elsewhere changes it.
            async let keys: Void = approvals.refresh()
            await consent.load()
            await settings
            await keys
        }
        .sheet(isPresented: $showingRoutines) {
            MacRoutinesSheet(viewModel: deps.makeRoutinesViewModel(for: session)) { showingRoutines = false }
        }
        .sheet(isPresented: $showingChooser) {
            MacCoordinatorChooserSheet(deps: deps, session: session) { id in
                showingChooser = false
                // A pick that lands as the lock comes on could only fail.
                guard !locked else { return }
                save(id)
            }
        }
        // A chooser opened before the keys were read closes when they turn
        // out to lock the setting: a pick there could only fail.
        .onChange(of: locked) { _, locked in
            if locked { showingChooser = false }
        }
        .alert("Coordinator", isPresented: Binding(get: { saveError != nil }, set: { if !$0 { saveError = nil } })) {
            Button("OK") { saveError = nil }
        } message: {
            Text(saveError ?? "")
        }
    }

    /// The approval switches under the picker (`CoordinatorApprovalSwitches`).
    private var consentToggle: some View {
        CoordinatorApprovalSwitches(consent: consent, userSettings: userSettings, locked: locked,
                                    keysUnread: approvals.loadError != nil, retry: { await approvals.refresh() })
    }

    private var userSettings: UserSettingsStore { deps.userSettings(for: session) }

    private var approvals: ApprovalCenter { deps.approvals(for: session) }

    /// The account's approval key protects the Coordinator settings and
    /// this device can't sign with it: changing them could only fail.
    private var locked: Bool { approvals.locksCoordinatorSettings }
}
