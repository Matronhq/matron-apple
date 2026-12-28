import MatronPushContent
import SwiftUI
import UIKit
import MatronAuth
import MatronJournal
import MatronModels
import MatronStorage
import MatronViewModels
import MatronDesignSystem

/// What lives for the whole process, whichever scene connects first: the
/// iPhone's window, or the car's display with the phone locked.
@MainActor
enum AppRoot {
    static let dependencies = AppDependencies()
    /// The app lock, for every scene: the car's display obeys the same
    /// lock as the iPhone's window. Made on first use, so a launch by the
    /// car with the iPhone never unlocked starts locked like any other
    /// cold launch.
    static let appLock = AppLockController(auth: LocalBiometricAuthenticator(),
                                           defaults: AppLockSettings.preparedDefaults())
}

@main
struct MatronApp: App {
    /// APNs token capture lives on the `UIApplicationDelegate`, not on the
    /// SwiftUI scene. The adaptor keeps a single delegate instance alive
    /// for the process lifetime so the system can hand
    /// `didRegisterForRemoteNotificationsWithDeviceToken` back to the same
    /// object every push registration cycle. Task 11 wires the delegate's
    /// `registerDeviceToken` callback directly to the journal
    /// `JournalPushService` — see the push `.task` below.
    @UIApplicationDelegateAdaptor(MatronAppDelegate.self) private var appDelegate

    @State private var dependencies = AppRoot.dependencies
    @State private var session: UserSession?
    @State private var bootstrapDone = false
    /// The session the server revoked, while the sign-in screen it led to is
    /// showing: drives that screen's notice and prefilled fields.
    @State private var revokedSession: UserSession?
    /// Drives the scenePhase reconnect nudge below.
    @Environment(\.scenePhase) private var scenePhase
    /// In-app appearance override (System/Light/Dark). Written by the
    /// AppearancePicker in Settings → Device; applied here at the root so
    /// it covers the sign-in view and every sheet, not just the chat UI.
    @AppStorage(MatronAppearance.storageKey) private var appearanceRaw =
        MatronAppearance.system.rawValue
    /// Biometric app lock. Lives at the host (not per-session) because the
    /// lock guards the whole UI surface and must engage before any session
    /// content renders on a cold launch. Shared with the car's scene.
    @State private var appLock = AppRoot.appLock
    /// One automatic Face ID prompt per foreground stay — the prompt's own
    /// dismissal re-fires `.active`, so prompting from every `.active`
    /// transition would nag a user who cancelled in an endless loop.
    @State private var lockAutoPrompted = false

    init() {
        MatronDarkAppearance.install()
        // Once per install: drop what the Matrix-based builds left behind.
        LegacyMatrixDataCleanup.runOnceAtLaunch()
    }

    var body: some Scene {
        WindowGroup {
            Group {
                if !bootstrapDone {
                    ProgressView("Loading…")
                        .task { await bootstrap() }
                } else if let session {
                    AppShellView(session: session, deps: dependencies, onSignOut: { signOut() })
                        .accountLocked(dependencies, session: session, onSignOut: { signOut() })
                    // Settings (a sheet off the chat list) reads this to
                    // render the Privacy section — sheets inherit the
                    // presenting hierarchy's environment.
                    .environment(\.appLockController, appLock)
                    .task { await dependencies.syncEngine(for: session).beginSync() }
                    // Push pipeline: request permission, register for
                    // remote notifications, and wire the delegate's device-
                    // token callback straight to the journal server's
                    // `/push/register` endpoint.
                    .task(id: session.userID) {
                        let pushService = dependencies.pushService(for: session)
                        appDelegate.registerDeviceToken = { token in
                            Task { try? await pushService.registerToken(token, pusherBaseURL: session.homeserverURL) }
                        }
                        #if DEBUG || MATRON_PERF_PROBE
                        // Timing rigs: the permission alert would keep the
                        // scene inactive, and a return to the foreground
                        // would never register.
                        if ProcessInfo.processInfo.environment["MATRON_PERF_NO_PUSH_PROMPT"] != nil { return }
                        #endif
                        _ = await pushService.requestPermission()
                        UIApplication.shared.registerForRemoteNotifications()
                    }
                    // Reconnect nudge: when the app returns to the
                    // foreground, cancel the sync engine's backoff sleep so
                    // a stale connection retries immediately instead of
                    // waiting out whatever backoff interval it landed on
                    // while backgrounded, and replace a socket that died
                    // while the app was suspended. On the way OUT, schedule the
                    // periodic background refresh and — if sends are still
                    // awaiting confirmation — hold a short background grace
                    // so a send-then-pocket actually delivers.
                    .onAppear {
                        // A cold launch is often already active by the time
                        // the session is restored, so no change arrives.
                        if scenePhase == .active { QueuedSendsNotice.shared.clear() }
                    }
                    .onChange(of: scenePhase) { _, phase in
                        if phase == .active {
                            // In front, every waiting send says so itself.
                            QueuedSendsNotice.shared.clear()
                            Task {
                                let engine = dependencies.syncEngine(for: session)
                                await engine.nudge()
                                // Half the default wait: the user is
                                // looking at the screen, and a socket that
                                // died while the app was suspended answers
                                // nothing. Replacing a slow but live one
                                // costs one reconnect.
                                await engine.verifyConnection(timeout: .milliseconds(1500))
                            }
                            // For you first: one request for what changed in
                            // the tracker, sent now rather than once the
                            // socket has been checked, replaced and caught
                            // up. It needs the network, not the socket.
                            MatronFileLog.append("foreground")
                            dependencies.refreshForYou(for: session)
                            // Foreground sweep (spec §3.4): a process that
                            // has been backgrounded past the hour sweeps now
                            // rather than waiting out the in-process timer,
                            // which does not tick while suspended.
                            Task(priority: .utility) {
                                await dependencies.journalMaintenance(for: session).runIfDue()
                            }
                            appLock.noteBecameActive()
                            if appLock.isLocked, !lockAutoPrompted {
                                lockAutoPrompted = true
                                Task { await appLock.unlock() }
                            }
                        } else if phase == .background {
                            MatronAppDelegate.scheduleBackgroundRefresh()
                            // The outbox grace hold and the database
                            // suspension are driven from the app-level phase
                            // handler at the root of this window's content —
                            // see `DatabaseLifecycle`.
                            // .background, not .inactive: a Control Center
                            // peek or the Face ID prompt itself briefly
                            // passes through .inactive and must not start
                            // the lock countdown.
                            // With the car's display still showing
                            // Matron it is still in use: the countdown
                            // starts when that goes too.
                            CarPlayLockGate.phoneLeft(appLock, carInFront: CarPlayLink.shared.carInFront)
                            lockAutoPrompted = false
                        }
                        AppLockOverlay.update(controller: appLock, shield: appLock.isEnabled && phase != .active)
                        // Read state: rows only dwell toward "seen" while
                        // the app is in front and unlocked; leaving flushes.
                        dependencies.seenTracker(for: session).setActive(phase == .active && !appLock.isLocked)
                    }
                    // The lock flips outside scenePhase changes too (unlock
                    // succeeds, settings toggles it) — keep the overlay
                    // window in step. Recompute the shield from the CURRENT
                    // phase: an unlock completes while the scene is still
                    // .inactive (the system auth UI holds it there), and
                    // hardcoding shield: false would strip the cover the
                    // app-switcher snapshot still needs (bugbot "Lock
                    // change drops inactive shield").
                    .onChange(of: appLock.isLocked) { _, locked in
                        AppLockOverlay.update(
                            controller: appLock,
                            shield: appLock.isEnabled && scenePhase != .active)
                        dependencies.seenTracker(for: session).setActive(scenePhase == .active && !locked)
                    }
                    // Cold launch while enabled starts locked before any
                    // scenePhase change fires; the overlay window mounts
                    // synchronously in bootstrap() (before the session
                    // publishes) so chat never paints a first frame. The
                    // mount here is the safety net for launches where
                    // bootstrap found no attached window scene yet (e.g. a
                    // background launch) — this view appearing proves a
                    // scene exists now (bugbot "Lock overlay mount fails
                    // silently"). Then the one automatic prompt.
                    .task {
                        // A cold launch can start locked, before any phase
                        // or lock change has told the tracker.
                        dependencies.seenTracker(for: session).setActive(scenePhase == .active && !appLock.isLocked)
                        guard appLock.isLocked else { return }
                        AppLockOverlay.update(
                            controller: appLock,
                            shield: appLock.isEnabled && scenePhase != .active)
                        if !lockAutoPrompted {
                            lockAutoPrompted = true
                            await appLock.unlock()
                        }
                    }
                } else {
                    let linkViewModel = LinkSignInViewModel(auth: dependencies.auth, deviceDisplayName: "Matron iOS")
                    SignInView(
                        viewModel: revokedSession.map {
                            SignInViewModel(auth: dependencies.auth, deviceDisplayName: "Matron iOS", signedOutRemotely: $0,
                                            accountLocked: dependencies.accountLock.isLocked,
                                            unlockAnswerLost: AppDependencies.pendingUnlock(for: $0).isPending)
                        } ?? SignInViewModel(auth: dependencies.auth, deviceDisplayName: "Matron iOS"),
                        linkViewModel: linkViewModel,
                        rendezvousViewModel: RendezvousSignInViewModel(relay: RelayClient(), link: linkViewModel),
                        onSignedIn: { session in
                            // Gate the new session on any in-flight sign-out
                            // teardown: publishing it earlier would build a
                            // second journal core against the same SQLite
                            // file the old engine is still wiping (bugbot
                            // "Sign-out races fast re-login"). Then clear any
                            // mirror + search index a process death left on
                            // disk before the background wipe finished
                            // (bugbot "Sign-out leaves local mirror") — a
                            // fresh login resyncs from a server snapshot, so
                            // the clean slate costs nothing. Restore (see
                            // `bootstrap()`) deliberately skips this.
                            Task {
                                await dependencies.awaitPendingTeardown()
                                await dependencies.wipeLocalDataForFreshLogin()
                                self.revokedSession = nil
                                dependencies.accountLock.cleared()
                                AppDependencies.pendingUnlock(for: session).clear()
                                self.session = session
                                CarPlayLink.shared.publish(session: session)
                            }
                        }
                    )
                }
            }
            // App-level lifecycle, whatever branch is showing: suspend the
            // App Group databases whenever the app is backgrounded with no
            // background work in flight (0xdead10cc). With a session, the
            // outbox grace hold claims its activity first, so a
            // send-then-pocket still delivers.
            // Kept for the car's scene: whether the iPhone's window is in
            // front decides when the app lock's idle countdown starts.
            .onChange(of: scenePhase, initial: true) { _, phase in
                CarPlayLink.shared.phoneInFront = phase != .background
                // Main-thread stalls of 250 ms or more go to the unified log
                // (subsystem `chat.matron`, category `main-stall`), as on the
                // Mac. Only while the app is on screen: the monitor's 10 Hz
                // ping has no business waking a phone in the background.
                if phase == .active {
                    MainThreadStallMonitor.shared.start()
                } else {
                    MainThreadStallMonitor.shared.stop()
                }
            }
            .onChange(of: scenePhase) { _, phase in
                // App level, so the sign-in screen gets it too: a fresh-login
                // wipe waiting for protected data resumes as soon as the
                // scene is active (see ProtectedDataMonitor.resolve).
                dependencies.refreshProtectedDataState(sceneIsActive: phase == .active)
                DatabaseLifecycle.sceneDidChange(to: phase) {
                    guard let session else { return }
                    OutboxBackgroundGrace.holdIfNeeded(
                        engine: dependencies.syncEngine(for: session),
                        queued: dependencies.queuedSends(for: session))
                }
            }
            // Shareable tracker links opened from outside the app
            // (universal links): kept until the signed-in shell takes them.
            .onOpenURL { url in
                // An invite link for a contact on another Matron opens its
                // sheet; anything else may be a shareable tracker link.
                if !IncomingInviteLinks.shared.receive(url) { IncomingTrackerLinks.shared.receive(url) }
            }
            // Any link tapped in SwiftUI text below goes through the app's
            // link policy, even where a view forgot `inAppLinks()`: only web
            // and email links reach the OS.
            .inAppLinks()
            .preferredColorScheme(MatronAppearance(storedValue: appearanceRaw).colorScheme)
        }
    }

    /// Restores any persisted journal session (Keychain-backed, keyed
    /// `"matron.journal.session"`); a first launch finds no session and
    /// falls through to the SignInView.
    private func bootstrap() async {
        dependencies.installLifecycleHooks()
        // Before any session is published: a restored session whose device
        // was signed out elsewhere is refused on its first connect.
        dependencies.onCredentialsRevoked = { revoked in signOutRemotely(revoked) }
        let restored = try? await dependencies.auth.restoreSession()
        // Mount the lock window BEFORE publishing the session: SwiftUI
        // would otherwise paint the chat list for at least a frame ahead
        // of the signed-in branch's async .task (bugbot "Cold launch
        // shows chat first"). Gated on a restored session — over the
        // sign-in view a lock would just strand the user.
        if restored != nil, revokedSession == nil, appLock.isLocked {
            AppLockOverlay.update(controller: appLock, shield: false)
        }
        // Never publish an account a revoke has just signed out.
        let wasRevoked = restored.map { restored in revokedSession.map { restored.isSameSignIn(as: $0) } ?? false } ?? false
        let live = wasRevoked ? nil : restored
        session = live
        CarPlayLink.shared.publish(session: live)
        bootstrapDone = true
    }

    /// Sign-out path. Drops the in-memory session state and clears the
    /// persisted session + per-session journal caches via
    /// `AppDependencies.signOut()` — the resulting `session == nil` branch
    /// re-mounts the SignInView.
    private func signOut() {
        // Defense-in-depth parity with the Mac host: no UI path reaches
        // sign-out under the lock window, but if the overlay ever failed
        // to mount this still stops a session (and queued-outbox) wipe
        // without authentication. Unlock first, then sign out.
        guard !appLock.isLocked else { return }
        revokedSession = nil
        tearDownSession()
    }

    /// The server revoked this device's credentials (signed out from another
    /// device): run the same sign-out as the Settings button and land on the
    /// sign-in screen with the reason. Unlike the user's own sign-out this
    /// does not wait for the app lock — the session is already gone
    /// server-side, and what the wipe removes is exactly what the lock was
    /// guarding. Ignores a revoke for any other account; a second report of
    /// the same one never gets here (see `AppDependencies.credentialsRevoked(for:)`).
    /// It may also arrive while `bootstrap()` is still restoring (another
    /// scene restored the session and found the revoke first), before
    /// `session` is published — so a missing `session` does not stop it.
    private func signOutRemotely(_ revoked: UserSession) {
        // The same sign-in, not just the same account: a late revoke for
        // the sign-in before this one must not sign this one out.
        if let session, !session.isSameSignIn(as: revoked) { return }
        revokedSession = revoked
        if session == nil {
            // Nothing published yet, so the teardown's `publish(session:
            // nil)` is not a change the car's display hears about — yet it
            // may have restored the account on its own. Tell it directly.
            CarPlayLink.shared.onSignedOut?()
        }
        tearDownSession()
        // The lock cover is for session content; with the session gone it
        // would only hide the sign-in screen. The lock state itself is left
        // alone, so the next session still opens behind it.
        AppLockOverlay.dismiss()
    }

    /// The sign-out teardown both paths share.
    private func tearDownSession() {
        // First, so voice mode on a car's display lets go of the session
        // before its journal is torn down.
        CarPlayLink.shared.publish(session: nil)
        dependencies.signOut()
        session = nil
        // Detach APNs from the dead session: the token callback captured
        // its push service, so a late registration callback would post the
        // device token against the signed-out account (bugbot "Push
        // callback survives sign-out"). The next session's push .task
        // installs a fresh one.
        appDelegate.registerDeviceToken = nil
        // The key for sealed notification content belongs to the session
        // that registered it: the next sign-in makes and registers a new
        // one, and nothing sealed for this account opens after it.
        PushKeyStore.live().delete()
        // Drop any buffered cold-start tap so the next sign-in's task
        // doesn't drain a stale room ID from the prior account.
        NotificationDelegate.shared.clearPendingRoomID()
    }
}
