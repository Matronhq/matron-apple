import SwiftUI
import MatronModels
import MatronViewModels

/// Settings → Device → Coordinator (app shell, spec §5b): shows the current
/// coordinator chat's title with Change and Clear, and the Routines screen.
/// Reads and writes the per-user key through `@AppStorage`, so the shell's
/// tab updates live.
struct CoordinatorSettingRow: View {
    let session: UserSession
    let deps: AppDependencies
    @AppStorage private var convoID: String?
    @State private var showingChooser = false
    @State private var saveError: String?
    @State private var consent: CoordinatorConsentStore
    /// The coordinator chat's stored title, loaded by the `.task` below.
    /// Never read from the store in `body`: a read on the main thread
    /// waits behind whatever else holds the database, and the screen
    /// cannot scroll meanwhile.
    @State private var storedTitle: (convoID: String, title: String?)?

    init(session: UserSession, deps: AppDependencies) {
        self.session = session
        self.deps = deps
        _convoID = AppStorage(CoordinatorSetting.defaultsKey(for: session.userID))
        _consent = State(initialValue: CoordinatorConsentStore(api: deps.coordinatorConsentService(for: session)))
    }

    /// The title once loaded, the conversation id until then.
    private var title: String? {
        guard let convoID else { return nil }
        guard let storedTitle, storedTitle.convoID == convoID else { return convoID }
        return storedTitle.title ?? convoID
    }

    private func save(_ id: String?) {
        Task { @MainActor in saveError = await deps.setCoordinator(id, for: session) }
    }

    var body: some View {
        Section("Coordinator") {
            if let title {
                LabeledContent("Conversation", value: title)
                Button("Change…") { showingChooser = true }
                    .disabled(locked)
                Button("Clear", role: .destructive) { save(nil) }
                    .disabled(locked)
            } else {
                Text("No coordinator conversation yet.").foregroundStyle(.matronSecondary)
                Button("Choose…") { showingChooser = true }
                    .disabled(locked)
            }
            consentToggle
            NavigationLink {
                RoutinesScreen(viewModel: deps.makeRoutinesViewModel(for: session))
            } label: {
                Label("Routines", systemImage: "clock.arrow.circlepath")
            }
            .accessibilityIdentifier("settings.routines")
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
        .task(id: convoID) {
            guard let convoID else { return }
            let title = try? await deps.journalStore(for: session).conversationTitle(id: convoID)
            // A read for a conversation the user has since changed away
            // from finishes anyway; its title must not land.
            guard !Task.isCancelled else { return }
            storedTitle = (convoID, title.flatMap { $0.isEmpty ? nil : $0 })
        }
        .sheet(isPresented: $showingChooser) {
            CoordinatorChooserSheet(deps: deps, session: session) { id in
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
