import SwiftUI
import MatronModels
import MatronDesignSystem
import MatronViewModels
import MatronJournal
import MatronVoice

/// Settings account summary (userID, deviceID, and server host).
/// Account and Devices both offer the same pairing screen;
/// `devicesAPI`, `linkAPI`, and `onSignOut` are all optional
/// so previews / tests keep rendering the summary without a live API or
/// sign-out wiring.
struct DeviceSettingsView: View {
    let session: UserSession
    let devicesAPI: (any DevicesProviding)?
    let linkAPI: (any DeviceLinking)?
    /// Agent-chat consent surface. Optional like the others so previews and
    /// tests render the summary without a live API.
    let agentChatAPI: (any AgentChatProviding)?
    let onSignOut: (() -> Void)?
    let onGetStarted: (() -> Void)?
    /// App shell (spec §5b): the Coordinator row needs the chat service
    /// (chooser) and the store (title). Optional so previews/tests render
    /// without it.
    let deps: AppDependencies?
    /// Injected by MatronApp; nil in previews/tests hides the section.
    @Environment(\.appLockController) private var appLock
    /// Injected by `AppShellView`; nil in previews/tests hides the section.
    @Environment(VoiceSettings.self) private var voiceSettings: VoiceSettings?
    /// Filled by the `.task` below; `nil` while the read is in flight, which
    /// is what `StorageSettingsRows` renders as a spinner.
    @State private var storage: StorageSettingsRows.Model?
    /// Settings → Security, held here so its sheets present from the
    /// `Form` (see `securitySettingsSheet(_:)`); nil without `deps`.
    @State private var security: SecuritySettingsModel?
    /// Settings → Approval keys; nil without `deps`.
    @State private var approvalKeys: ApprovalKeysScreenModel?

    init(session: UserSession, devicesAPI: (any DevicesProviding)? = nil, linkAPI: (any DeviceLinking)? = nil,
         agentChatAPI: (any AgentChatProviding)? = nil, onSignOut: (() -> Void)? = nil,
         deps: AppDependencies? = nil, onGetStarted: (() -> Void)? = nil) {
        self.session = session
        self.devicesAPI = devicesAPI
        self.linkAPI = linkAPI
        self.agentChatAPI = agentChatAPI
        self.onSignOut = onSignOut
        self.onGetStarted = onGetStarted
        self.deps = deps
        _security = State(initialValue: deps.map {
            SecuritySettingsModel(twoFactorAPI: $0.twoFactorSettingsService(for: session),
                                  passwordAPI: $0.passwordService(for: session),
                                  emailAPI: $0.accountEmailService(for: session))
        })
        _approvalKeys = State(initialValue: deps.map { ApprovalKeysScreenModel(center: $0.approvals(for: session)) })
    }

    var body: some View {
        Form {
            MatronGroupedRows {
            if let onGetStarted {
                Section {
                    Button(action: onGetStarted) {
                        Label("Get started", systemImage: "sparkles")
                    }.accessibilityIdentifier("settings.getStarted")
                }
            }
            Section("Account") {
                LabeledContent("User ID", value: session.userID)
                LabeledContent("Device ID", value: session.deviceID)
                LabeledContent(
                    "Server",
                    value: session.homeserverURL.host ?? session.homeserverURL.absoluteString
                )
                if let linkAPI {
                    linkDeviceRow(api: linkAPI)
                        .accessibilityIdentifier("settings.account.linkDevice")
                }
                if let onSignOut {
                    Button("Sign Out", role: .destructive, action: onSignOut)
                        .accessibilityIdentifier("settings.signOut")
                }
            }
            if let security {
                TwoFactorSettingsSection(security: security)
            }
            if let approvalKeys {
                Section {
                    NavigationLink {
                        ApprovalKeysScreen(model: approvalKeys)
                    } label: {
                        ApprovalKeysRowLabel(model: approvalKeys)
                    }
                    .accessibilityIdentifier("settings.approvalKeys")
                }
            }
            if devicesAPI != nil || linkAPI != nil {
                Section("Devices") {
                    if let devicesAPI {
                        NavigationLink {
                            DevicesView(api: devicesAPI,
                                        boxDefaultsUpdates: deps?.boxDefaultsUpdates(for: session),
                                        onSelfRevoked: { onSignOut?() })
                        } label: {
                            Label("Manage Devices", systemImage: "laptopcomputer.and.iphone")
                        }
                    }
                    if let linkAPI {
                        linkDeviceRow(api: linkAPI)
                            .accessibilityIdentifier("settings.devices.linkDevice")
                    }
                    if let agentChatAPI {
                        NavigationLink {
                            AgentChatView(api: agentChatAPI)
                        } label: {
                            Label("Agent Chats", systemImage: "person.2.wave.2")
                        }
                    }
                }
            }
            if let deps {
                Section {
                    NavigationLink {
                        PeopleView(api: deps.contactsService(for: session))
                    } label: {
                        Label("People", systemImage: "person.2.circle")
                    }
                    .accessibilityIdentifier("settings.people")
                    if IntegrationIdentities.isEnabled {
                        NavigationLink {
                            IntegrationsScreen(model: deps.makeIntegrationsViewModel(for: session))
                        } label: {
                            Label("Integrations", systemImage: IntegrationIdentities.symbol)
                        }
                        .accessibilityIdentifier("settings.integrations")
                    }
                }
                CoordinatorSettingRow(session: session, deps: deps)
                Section {
                    NavigationLink {
                        PinnedChatsSettingsView(store: deps.pinsStore(for: session))
                    } label: {
                        Label("Pinned chats", systemImage: "pin")
                    }
                }
                Section {
                    NavigationLink {
                        NotificationSettingsView(store: deps.notifySettings(for: session)) { id in
                            let stored = (try? deps.journalStore(for: session).conversation(id: id))?.title ?? ""
                            return stored.isEmpty ? id : stored
                        }
                    } label: {
                        Label("Notifications", systemImage: "bell.badge")
                    }
                }
                NewChatDefaultsSection(store: deps.newChatDefaults(for: session))
                DisplayModeSettingsSection(store: deps.userSettings(for: session))
                ForYouSettingsSection(store: deps.userSettings(for: session))
                SyncScopeSettingsSection(engine: deps.syncEngine(for: session))
                AutoArchiveSettingsSection(store: deps.userSettings(for: session))

            }
            if let voiceSettings {
                VoiceSettingsSection(settings: voiceSettings, synth: deps?.speechSynthesiser(for: session))
            }
            if let deps {
                Section("Storage") {
                    StorageSettingsRows(model: storage)
                }
            }
            // Only offered when the device can actually authenticate —
            // a toggle that can never unlock again would lock the user
            // out of their own chats.
            if let appLock, let method = appLock.methodName {
                Section("Privacy") {
                    Toggle("Require \(method)", isOn: Binding(
                        get: { appLock.isEnabled },
                        set: { enabled in Task { await appLock.setEnabled(enabled) } }
                    ))
                    if appLock.isEnabled {
                        Picker("Lock", selection: Binding(
                            get: { appLock.timeout },
                            set: { appLock.timeout = $0 }
                        )) {
                            ForEach(AppLockTimeout.allCases) { timeout in
                                Text(timeout.title).tag(timeout)
                            }
                        }
                    }
                    if let error = appLock.unlockError {
                        Text(error)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }
            }
            Section("Appearance") {
                // Writes MatronAppearance.storageKey; MatronApp's root
                // @AppStorage observes the same key and applies it via
                // .preferredColorScheme, so the switch is live.
                AppearancePicker()
            }
            }
        }
        .securitySettingsSheet(security)
        // The Settings tab's root (it used to be a sheet titled "Device").
        .navigationTitle("Settings")
        // On screen entry as well as on every connect: a `defaults` frame
        // missed while the socket was down is caught here.
        .task { await deps?.newChatDefaults(for: session).refresh() }
        .task {
            // On demand only: two file stats and two COUNT(*)s, off the
            // main actor, when the user opens this screen. Attached to the
            // `Form`, not the `Storage` `Section` — there is no precedent
            // elsewhere in the app for `.task` on a `Section`, and this way
            // the read starts as soon as the screen appears regardless of
            // scroll position.
            guard let deps else { return }
            let sizes = await StoreDiagnostics.sizes(
                store: deps.journalStore(for: session), searchURL: deps.searchStoreURL)
            storage = StorageSettingsRows.Model(
                journalBytes: sizes.journalBytes,
                searchBytes: sizes.searchBytes,
                events: sizes.eventCount,
                conversations: sizes.conversationCount,
                launchText: LaunchTimeline.summary(LaunchTimeline.currentLaunch()),
                maintenanceText: StoreDiagnostics.lastMaintenanceText(
                    sizes.lastMaintenance, now: Date()))
        }
    }

    private func linkDeviceRow(api: any DeviceLinking) -> some View {
        NavigationLink {
            DeviceLinkView(api: api, serverURL: session.homeserverURL, relay: RelayClient())
        } label: {
            Label("Link a Device", systemImage: "qrcode")
        }
    }
}
