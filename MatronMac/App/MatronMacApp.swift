import SwiftUI
import MatronJournal
import MatronModels
import MatronStorage
import MatronViewModels
import MatronDesignSystem

@main
struct MatronMacApp: App {
    /// Phase 4 Tasks 10/11 — APNs token capture + UN center delegate
    /// installation. The adaptor keeps a single delegate instance
    /// alive for the process lifetime; `applicationDidFinishLaunching`
    /// installs the shared `MacNotificationHandler` as the
    /// `UNUserNotificationCenter` delegate so taps surface from launch.
    /// Task 12 wires the delegate's `registerDeviceToken` callback
    /// directly to `JournalPushService` — see the push `.task`
    /// below and iOS `MatronApp` for the parallel wiring.
    @NSApplicationDelegateAdaptor(MatronMacAppDelegate.self) private var appDelegate
    /// Global voice-note hotkey (Settings → Device → Voice note key): the
    /// Carbon registration, the bus the composer listens on, and the
    /// floating "Recording" indicator. All three live at the root because
    /// the key must work with no chat window focused at all.
    @AppStorage(VoiceNoteHotkeyKey.storageKey) private var voiceHotkeyRaw = VoiceNoteHotkeyKey.default.rawValue
    @State private var voiceBus = VoiceNoteCommandBus()
    @State private var voiceHotkey: VoiceNoteHotkeyRegistrar?
    @State private var voicePanel = VoiceNoteRecordingPanel()
    /// The one voice-note recording: above every window and
    /// page, so a note carries on while the user browses conversations,
    /// items and projects, and is sent where it began.
    @State private var voiceNotes = UnsentStorage.makeVoiceNoteSession()

    @State private var dependencies = AppDependencies()
    @State private var session: UserSession?
    /// The socket lifecycle outlives any one window: closing the last window
    /// leaves the app running, and the socket must still close after the
    /// grace (it is dropped with the session, in `tearDownSession`).
    @State private var syncLifecycle: MacSyncLifecycle?
    @State private var bootstrapDone = false
    /// Set by the first `bootstrap()` call. The main window and the Settings
    /// scene both start it, since macOS may restore either one alone.
    @State private var bootstrapStarted = false
    /// The Settings pane shown; its label names it.
    #if DEBUG
    @State private var settingsTab = DebugSnapshot.settingsTab ?? "General"
    #else
    @State private var settingsTab = "General"
    #endif
    /// The session the server revoked, while the sign-in screen it led to is
    /// showing: drives that screen's notice and prefilled fields.
    @State private var revokedSession: UserSession?
    /// In-app appearance override (System/Light/Dark). Written by the
    /// AppearancePicker in Settings → Device; applied to `NSApp.appearance`
    /// (below) rather than per-window so the Settings scene, alerts, and
    /// menus all switch together.
    @AppStorage(MatronAppearance.storageKey) private var appearanceRaw =
        MatronAppearance.system.rawValue
    /// Biometric app lock (Touch ID with password fallback). Host-level
    /// because it guards every scene — the chat window and Settings both
    /// mount its overlay.
    @State private var appLock = AppLockController(auth: LocalBiometricAuthenticator())
    /// One automatic auth prompt per activation stay, mirroring iOS: a
    /// user who cancelled shouldn't be re-prompted until they leave and
    /// come back.
    @State private var lockAutoPrompted = false

    init() {
        // Opt out of macOS 26's floating glass sidebar and keep the
        // classic attached style (the floating pane's
        // big drop shadow leaks into the conversation, and there is no
        // public per-item API to tune it — NSSplitViewItem gained only
        // `automaticallyAdjustsSafeAreaInsets` in the 26 SDK). AppKit
        // reads this key through the app's standard defaults, so
        // registering it here scopes the override to Matron alone; it
        // must land before the first NSSplitViewItem is created, hence
        // App.init rather than applicationDidFinishLaunching. Unknown
        // (harmless) on macOS 15.
        UserDefaults.standard.register(defaults: [
            "NSSplitViewItemSidebarDefaultsToFloatingAppearance": false
        ])
        // Un-gated: every main-thread stall ≥250 ms lands in the unified log
        // (category `main-stall`) and the file log, so a "feels sluggish"
        // report can be read back instead of reproduced.
        MainThreadStallMonitor.shared.start()
        // Before the first window opens and before any `@AppStorage`
        // observes the domain: drop window frames saved under per-build
        // SwiftUI type names (see `StaleAutosaveKeys`).
        StaleAutosaveKeys.pruneAtLaunch()
        // Once per install: drop what the Matrix-based builds left behind.
        LegacyMatrixDataCleanup.runOnceAtLaunch()
        // Live updates to the window's lists wait while anything scrolls.
        MacLiveScrollHold.shared.install(gate: .shared)
        #if DEBUG
        DebugSnapshot.armIfRequested()
        MacTimelinePerfProbe.shared.armIfRequested()
        #endif
    }

    var body: some Scene {
        // The id names the window's saved frame ("main-AppWindow-1").
        // Without one, SwiftUI names it after the root view's type, which
        // changes with every build and left a 2.3 KB key behind each time.
        WindowGroup(id: "main") {
            Group {
                if !bootstrapDone {
                    ProgressView("Loading…")
                        .frame(width: 480, height: 360)
                        .task { await bootstrap() }
                } else if let session {
                    // Sign-Out closure (Wave 6 / live-test #1). Listener
                    // moved INTO `MacChatListView` because the prior
                    // WindowGroup-root `.onReceive(...)` on a
                    // type-switching `Group { … }` silently dropped
                    // notifications on macOS — so the menu item posted to
                    // the bus but nothing observed it. Anchoring the
                    // listener on this signed-in branch view is the
                    // reliable shape; the host still owns the side effect
                    // via this closure.
                    MacChatListView(
                        viewModel: ChatListViewModel(chat: dependencies.chatService(for: session), gate: .shared),
                        onSignOut: { signOut(activeSession: session) }
                    )
                    .accountLocked(dependencies, session: session, onSignOut: { signOut(activeSession: session) })
                    // Answers the window's size probes itself, so they do
                    // not measure the whole split view (WindowRootFrame).
                    .windowRootFrame(minSize: CGSize(width: 800, height: 600),
                                     idealSize: CGSize(width: 1280, height: 860))
                    .environment(\.appDependencies, dependencies)
                    .environment(\.currentSession, session)
                    // No `beginSync()` here: `MacSyncLifecycle` is the only
                    // thing that starts and stops sync on the Mac, so a
                    // window mounting cannot start a socket the lifecycle
                    // does not know about.
                    // Push pipeline: request permission, register for
                    // remote notifications, and wire the delegate's
                    // device-token callback straight to the journal
                    // server's `/push/register` endpoint. Mirrors iOS
                    // `MatronApp`'s push `.task`.
                    .task(id: session.userID) {
                        let pushService = dependencies.pushService(for: session)
                        appDelegate.registerDeviceToken = { token in
                            Task { try? await pushService.registerToken(token, pusherBaseURL: session.homeserverURL) }
                        }
                        _ = await pushService.requestPermission()
                        NSApplication.shared.registerForRemoteNotifications()
                    }
                    // Foreground reconnect nudge: when the app returns to
                    // active, cancel the sync engine's backoff sleep so a
                    // stale connection retries immediately instead of
                    // waiting out whatever backoff interval it landed on
                    // while inactive. `NSApplication.didBecomeActiveNotification`
                    // is the Mac equivalent of iOS's `scenePhase == .active`.
                    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                        Task { await dependencies.syncEngine(for: session).nudge() }
                        Task(priority: .utility) {
                            await dependencies.journalMaintenance(for: session).runIfDue()
                        }
                        appLock.noteBecameActive()
                        // Read state: rows only dwell toward "seen" while
                        // Matron is frontmost and unlocked.
                        dependencies.seenTracker(for: session).setActive(!appLock.isLocked)
                        // Foreground re-prompt parity with iOS: returning
                        // to a still-locked app offers auth again instead
                        // of stranding the user on the manual button
                        // (bugbot "Mac lacks foreground re-prompt").
                        if appLock.isLocked, !lockAutoPrompted {
                            lockAutoPrompted = true
                            Task { await appLock.unlock() }
                        }
                    }
                    // Cold-launch automatic prompt: at launch,
                    // didBecomeActive fires before this branch exists (the
                    // session restores asynchronously), so the .task owns
                    // the first prompt — same split as iOS.
                    .task {
                        // A cold launch can start locked, before any
                        // activation or lock change has told the tracker.
                        dependencies.seenTracker(for: session).setActive(NSApp.isActive && !appLock.isLocked)
                        guard appLock.isLocked, !lockAutoPrompted else { return }
                        lockAutoPrompted = true
                        await appLock.unlock()
                    }
                    // Lock countdown starts when Matron stops being the
                    // frontmost app. Anchored on this signed-in branch view
                    // (not the type-switching Group) — see the sign-out
                    // listener note above for why root-level onReceive
                    // silently drops notifications on macOS.
                    .onReceive(NotificationCenter.default.publisher(for: NSApplication.willResignActiveNotification)) { _ in
                        appLock.noteResignedActive()
                        dependencies.seenTracker(for: session).setActive(false)
                        // The system auth dialog deactivates the app when
                        // it appears (isUnlocking covers that) and can
                        // churn resign/activate once more as it tears
                        // down after a CANCEL — by then isUnlocking is
                        // already false, so also ignore resigns landing
                        // within a second of a still-locked attempt
                        // finishing (bugbot "Mac cancel re-triggers
                        // unlock prompts"). Scoped to isLocked: after a
                        // successful unlock the same window must not
                        // swallow a genuine quick departure, or the next
                        // locked return would skip its automatic prompt
                        // (bugbot "Mac skips auto unlock prompt") — and
                        // clearing the latch while unlocked is harmless,
                        // since prompts only ever fire when locked.
                        let dialogChurn = appLock.isUnlocking
                            || (appLock.isLocked
                                && (appLock.lastAuthEndedAt.map { Date().timeIntervalSince($0) < 1 } ?? false))
                        if !dialogChurn { lockAutoPrompted = false }
                    }
                    .onChange(of: appLock.isLocked) { _, locked in
                        dependencies.seenTracker(for: session).setActive(NSApp.isActive && !locked)
                    }
                    .environment(\.appLockController, appLock)
                    // Socket lifecycle: `MacSyncLifecycle` owns sync. The
                    // socket opens as the app starts to come forward and
                    // closes shortly after nothing can be seen (or at once on
                    // sleep); a voice note in flight keeps it open. While it
                    // is open with no window on screen, a scoped activity
                    // keeps App Nap off the engine's timers, so a dropped
                    // socket is still noticed; with it closed the Mac may idle.
                    .task(id: session.userID) { startSessionServices(for: session) }
                } else {
                    let linkViewModel = LinkSignInViewModel(auth: dependencies.auth, deviceDisplayName: "Matron Mac")
                    MacSignInView(
                        viewModel: revokedSession.map {
                            SignInViewModel(auth: dependencies.auth, deviceDisplayName: "Matron Mac", signedOutRemotely: $0,
                                            accountLocked: dependencies.accountLock.isLocked,
                                            unlockAnswerLost: AppDependencies.pendingUnlock(for: $0).isPending)
                        } ?? SignInViewModel(auth: dependencies.auth, deviceDisplayName: "Matron Mac"),
                        linkViewModel: linkViewModel,
                        rendezvousViewModel: RendezvousSignInViewModel(relay: RelayClient(), link: linkViewModel),
                        onSignedIn: { session in
                            // Gate the new session on any in-flight sign-out
                            // teardown so a fast re-login can't open a second
                            // writer against the old session's store (bugbot
                            // "Sign-out races fast re-login"). Then clear any
                            // mirror + search index a process death left on
                            // disk before the background wipe finished
                            // (bugbot "Sign-out leaves local mirror") — a
                            // fresh login resyncs from a server snapshot, so
                            // the clean slate costs nothing. Restore skips
                            // this. Mirrors iOS.
                            Task {
                                await dependencies.awaitPendingTeardown()
                                await dependencies.wipeLocalDataForFreshLogin()
                                self.revokedSession = nil
                                dependencies.accountLock.cleared()
                                AppDependencies.pendingUnlock(for: session).clear()
                                self.session = session
                            }
                        }
                    )
                }
            }
            // Applies the override at launch (`initial: true`) and live
            // whenever the Settings picker rewrites the stored value.
            .onChange(of: appearanceRaw, initial: true) { _, raw in
                NSApp.appearance = MatronAppearance(storedValue: raw).nsAppearance
            }
            .environment(voiceBus)
            .environment(voiceNotes)
            // Register the global key at launch and whenever the Device
            // settings picker changes it. A press with no composer on
            // screen (no chat open) is refused audibly here, since the
            // composer's own handler can't run when there is none.
            .onChange(of: voiceHotkeyRaw, initial: true) { _, raw in
                let registrar = voiceHotkey ?? VoiceNoteHotkeyRegistrar { [voiceBus, voiceNotes, appLock] in
                    // The lock is an overlay, so a composer is still
                    // mounted behind it: refuse here or a passer-by could
                    // record and send into the last chat. A live note
                    // stops here, from any page, and goes where it began.
                    switch VoiceNoteHotkeyRoute.resolve(isRecording: voiceNotes.isRecording,
                                                        isStarting: voiceNotes.isStarting,
                                                        hasComposer: voiceBus.hasActiveComposer,
                                                        isLocked: appLock.isLocked) {
                    case .stopAndSend:
                        voiceNotes.stopAndSend()
                        VoiceNoteCommandBus.playStopSound()
                    case .cancelStart:
                        voiceNotes.cancel()
                        VoiceNoteCommandBus.playCancelSound()
                    case .startInComposer:
                        voiceBus.press()
                    case .refuse:
                        VoiceNoteCommandBus.playRefuseSound()
                    }
                }
                voiceHotkey = registrar
                registrar.register(VoiceNoteHotkeyKey(rawValue: raw) ?? .default)
            }
            .onChange(of: voiceNotes.recordingStart) { _, start in
                if let start {
                    voicePanel.show(start: start, hotkey: VoiceNoteHotkeyKey(rawValue: voiceHotkeyRaw) ?? .default,
                                    microphone: voiceNotes.recorder.microphone?.name)
                } else {
                    voicePanel.hide()
                }
            }
            // A microphone picked mid-note: the panel names the new one.
            .onChange(of: voiceNotes.recorder.microphone?.name) { _, name in
                guard let start = voiceNotes.recordingStart else { return }
                voicePanel.show(start: start, hotkey: VoiceNoteHotkeyKey(rawValue: voiceHotkeyRaw) ?? .default,
                                microphone: name)
            }
            // Gated on a live session: pre-bootstrap and the sign-in view
            // hold nothing worth hiding, and a cold-launch lock would
            // otherwise sit over the sign-in form.
            .overlay {
                if appLock.isLocked, session != nil {
                    MacLockOverlay(controller: appLock)
                }
            }
            // Shareable tracker links opened from outside the app
            // (universal links): kept until a signed-in window takes them.
            // An open window takes the event rather than SwiftUI opening a
            // new one for it.
            .onOpenURL { url in
                // An invite link for a contact on another Matron opens its
                // sheet; anything else may be a shareable tracker link.
                if !IncomingInviteLinks.shared.receive(url) { IncomingTrackerLinks.shared.receive(url) }
            }
            // Any link tapped in SwiftUI text below goes through the app's
            // link policy, even where a view forgot `inAppLinks()`: only web
            // and email links reach the OS.
            .inAppLinks()
            .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
        }
        .windowResizability(.contentMinSize)
        // Fresh-install window size. macOS restores the user's own frame
        // on subsequent launches, so this only seeds the first one.
        .defaultSize(width: 1280, height: 860)
        // Hide the window title ("Matron", the app display name) in the
        // header — the toolbar's chat title is the header's real content.
        // The title still exists for Mission Control / the Window menu.
        .windowToolbarStyle(.unified(showsTitle: false))
        // Mac menu bar — File / Edit / View / Help shortcuts that post
        // to a `NotificationCenter` command bus. See `Commands.swift`
        // for the keyboard shortcuts and notification names.
        .commands { ChatCommands() }

        // Settings (⌘,), seven macOS-style panes. Each section keeps the name
        // it has on iOS and the web; the grouping follows iOS, where Devices
        // already holds Link a Device and Agent Chats sits beside it.
        // - General: appearance, the voice note key, the defaults for new
        //   chats and auto-archive.
        // - Account: the account summary, Security, Privacy (app lock) and
        //   Sign Out — see `MacAccountSettingsPane`.
        // - Coordinator: the Coordinator conversation, pinned chats, For you
        //   and the agent chat requests still waiting on a decision.
        // - Notifications: what may push (journal spec 2026-10-01) — the
        //   mode, the event switches, this Mac's own level, and the
        //   per-conversation overrides.
        // - Devices: the journal device roster + agent pairing (journal
        //   PR #19 spec), and "Link a Device…", the show-QR flow so a second
        //   device can sign in without retyping credentials. Self-revocation
        //   routes through the same `signOut` as the Account pane's button.
        // - People: contacts, and invite links for contacts on other
        //   journals (make one, withdraw it, open someone else's).
        // - Advanced: the AppKit view switches and the store's numbers.
        Settings {
            Group {
                if let session {
                    TabView(selection: $settingsTab) {
                        MacGeneralSettingsPane(session: session, deps: dependencies)
                            .tabItem { Label("General", systemImage: "gearshape") }.tag("General")
                        MacAccountSettingsPane(session: session, deps: dependencies,
                                               onSignOut: { signOut(activeSession: session) })
                            .tabItem { Label("Account", systemImage: "person.crop.circle") }.tag("Account")
                            .environment(\.appLockController, appLock)
                        MacCoordinatorSettingsPane(session: session, deps: dependencies)
                            .tabItem { Label("Coordinator", systemImage: "sparkles") }.tag("Coordinator")
                        MacNotificationSettingsView(store: dependencies.notifySettings(for: session)) { id in
                            let stored = (try? dependencies.journalStore(for: session).conversation(id: id))?.title ?? ""
                            return stored.isEmpty ? id : stored
                        }
                        .tabItem { Label("Notifications", systemImage: "bell.badge") }.tag("Notifications")
                        MacDevicesView(
                            api: dependencies.devicesService(for: session),
                            boxDefaultsUpdates: dependencies.boxDefaultsUpdates(for: session),
                            deviceLink: (dependencies.deviceLinkService(for: session), session.homeserverURL),
                            onSelfRevoked: { signOut(activeSession: session) }
                        )
                        .tabItem { Label("Devices", systemImage: "laptopcomputer.and.iphone") }.tag("Devices")
                        MacPeopleSettingsPane(api: dependencies.contactsService(for: session))
                            .tabItem { Label("People", systemImage: "person.2.circle") }.tag("People")
                        if IntegrationIdentities.isEnabled {
                            MacIntegrationsSettingsPane { dependencies.makeIntegrationsViewModel(for: session) }
                                .tabItem { Label("Integrations", systemImage: IntegrationIdentities.symbol) }
                                .tag("Integrations")
                        }
                        MacAdvancedSettingsPane(session: session, deps: dependencies)
                            .tabItem { Label("Advanced", systemImage: "gearshape.2") }.tag("Advanced")
                    }
                    // The lock's idle timeout, for when Settings is the only
                    // window (macOS can restore it alone). With the main
                    // window open too, both report: the second call of each
                    // does nothing. Anchored on this branch view, not the
                    // Group, for the reason given on the main window.
                    .onReceive(NotificationCenter.default.publisher(for: NSApplication.willResignActiveNotification)) { _ in
                        appLock.noteResignedActive()
                    }
                    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                        appLock.noteBecameActive()
                    }
                } else if !bootstrapDone {
                    // macOS can restore Settings as the only window at
                    // launch, with no main window to restore the session.
                    ProgressView("Loading…")
                        .frame(width: 420, height: 200)
                        .task { await bootstrap() }
                } else {
                    MacSettingsSignedOutView()
                }
            }
            // Settings can be the only window, so it starts sync too.
            .task(id: session?.userID) {
                if let session { startSessionServices(for: session) }
            }
            // Settings is a scene of its own: it needs the app's link
            // policy installed here too, like the main window.
            .inAppLinks()
            // Every sign-out path clears `session`; the window closes then
            // instead of lingering over the sign-in screen.
            .closesOnSignOut(isSignedIn: session != nil)
            // Settings is its own window: without this overlay, ⌘, while
            // locked would expose account details — and the Privacy toggle
            // that turns the lock off.
            .overlay {
                if appLock.isLocked, session != nil {
                    MacLockOverlay(controller: appLock)
                }
            }
        }
    }

    /// Restores any persisted journal session (Keychain-backed, keyed
    /// `"matron.journal.session"`); a first launch finds no session and
    /// falls through to the sign-in view.
    /// Safe to call from every scene: only the first call restores.
    private func bootstrap() async {
        guard !bootstrapStarted else { return }
        bootstrapStarted = true
        // Before any session is published: a restored session whose device
        // was signed out elsewhere is refused on its first connect.
        dependencies.onCredentialsRevoked = { revoked in signOutRemotely(revoked) }
        let restored = try? await dependencies.auth.restoreSession()
        // Never publish an account a revoke has just signed out.
        let wasRevoked = restored.map { restored in revokedSession.map { restored.isSameSignIn(as: $0) } ?? false } ?? false
        session = wasRevoked ? nil : restored
        bootstrapDone = true
    }

    /// What a signed-in session runs whatever window is open: the saved
    /// voice-note failures and the sync lifecycle. Each window that mounts
    /// with the session calls it; only the first starts anything.
    private func startSessionServices(for session: UserSession) {
        // Failed voice notes an earlier launch kept, with Retry.
        voiceNotes.restoreSavedFailures(resolveDeliver: dependencies.voiceNoteDeliverer(for: session))
        // One per session, whichever window mounts first.
        guard syncLifecycle?.userID != session.userID else { return }
        syncLifecycle?.stop()
        // The lifecycle watches the voice notes itself, so a note that ends
        // with no window open still releases the socket.
        let notes = voiceNotes
        let lifecycle = MacSyncLifecycle(
            userID: session.userID,
            engine: dependencies.syncEngine(for: session),
            voiceNoteBusy: { notes.isRecording || notes.isStarting || notes.isSending })
        syncLifecycle = lifecycle
        lifecycle.start()
    }

    /// Sign-out side effect, mirroring the iOS host's `signOut()`. Drops
    /// the in-memory session state and clears the persisted session +
    /// per-session journal caches via `AppDependencies.signOut()` — the
    /// resulting `session == nil` branch re-mounts the sign-in view.
    private func signOut(activeSession: UserSession) {
        // The File → Sign Out menu command routes here through the command
        // bus, which the in-window lock overlay can't intercept — without
        // this guard a passerby could wipe a locked app's session (and its
        // queued outbox) from the menu bar (bugbot "Menu sign-out bypasses
        // lock"). Unlock first, then sign out.
        guard !appLock.isLocked else { return }
        revokedSession = nil
        tearDownSession()
    }

    /// The server revoked this device's credentials (signed out from another
    /// device): run the same sign-out as the menu and Settings and land on
    /// the sign-in screen with the reason. Unlike the user's own sign-out
    /// this does not wait for the app lock — the session is already gone
    /// server-side, and what the wipe removes is exactly what the lock was
    /// guarding (the lock overlay only covers a live session). Ignores a revoke
    /// for any other account; a second report of the same one never gets
    /// here (see `AppDependencies.credentialsRevoked(for:)`).
    /// It may also arrive while `bootstrap()` is still restoring (another
    /// scene restored the session and found the revoke first), before
    /// `session` is published — so a missing `session` does not stop it.
    private func signOutRemotely(_ revoked: UserSession) {
        // The same sign-in, not just the same account: a late revoke for
        // the sign-in before this one must not sign this one out.
        if let session, !session.isSameSignIn(as: revoked) { return }
        revokedSession = revoked
        tearDownSession()
    }

    /// The sign-out teardown both paths share.
    private func tearDownSession() {
        syncLifecycle?.stop()
        syncLifecycle = nil
        dependencies.signOut()
        session = nil
        // The old account's note neither keeps recording nor sends.
        voiceNotes.reset()
        // Detach APNs from the dead session — a late token callback would
        // register against the signed-out account (bugbot "Push callback
        // survives sign-out"). The next session's push .task reinstalls it.
        appDelegate.registerDeviceToken = nil
        // Drop any buffered cold-start tap so the next sign-in's task
        // doesn't drain a stale room ID from the prior account.
        MacNotificationHandler.shared.clearPendingRoomID()
    }
}
