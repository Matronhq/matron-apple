import Foundation
import os
import SwiftUI
import UserNotifications
import MatronAuth
import MatronChat
import MatronDesignSystem
import MatronJournal
import MatronModels
import MatronPush
import MatronPushContent
import MatronSearch
import MatronStorage
import MatronViewModels
import MatronVoice

/// Wires the iOS app onto the journal stack. One `JournalCore` (API client
/// + local SQLite mirror + sync engine) is built per signed-in session;
/// every per-session / per-room service factory below is a thin wrapper
/// over the same core so the sync engine, the store, and the API client
/// stay singletons for the session's lifetime.
@MainActor
final class AppDependencies {
    let auth: AuthService
    /// Every reply box's unsent text and files, kept on disk per item and
    /// conversation until sent or cleared; wiped on sign-out.
    let unsentReplies: UnsentReplyStore
    /// Phase 6 (Search): the local FTS index. Optional — `nil` while the
    /// SQLite store can't be opened; the journal services all treat search as
    /// optional, so the app degrades to "search disabled" rather than failing
    /// to launch.
    ///
    /// Resolved on demand and RE-attempted after a failure, rather than opened
    /// once in `init`. It is only opened while protected data is available
    /// (and the file cannot be read at all before the first unlock after a
    /// reboot), and this app gets launched in the background while locked,
    /// by push wake and background refresh. A one-shot `try?` in
    /// `init` therefore left this nil for the entire life of such a process,
    /// which silently removed the chat list's search button (it renders only
    /// when this is non-nil) until the app was force-quit. Retrying means the
    /// first render after unlock picks the index up.
    ///
    /// What callers get is the index behind a `LockAwareSearchService`, which
    /// keeps index access to the times protected data is available (see
    /// there; the index's protection class no longer needs it after the
    /// first unlock — `SearchSchema.indexFileProtection` — but a store still
    /// on the old class until its first unlocked open does). While the device is locked the open isn't even attempted — it
    /// does a real write — and this stays nil until the next access after
    /// unlock.
    var search: SearchService? {
        if let openedSearch { return openedSearch }
        guard protectedData.isAvailable else { return nil }
        do {
            let protectedData = self.protectedData
            // The same protected-data flag the gate reads, re-checked on the
            // index's own queue (see `SearchServiceLive.admit`).
            let live = try SearchServiceLive.open(databaseURL: searchDatabaseURL,
                                                  admission: { protectedData.isAvailable })
            // A database opened after the last suspension post starts
            // unsuspended; re-assert so it can't carry a lock into one. Later
            // suspensions wait for its writes to end.
            DatabaseSuspensionController.shared.databaseDidOpen(live, named: "search") { $0.waitForWriter() }
            let service = LockAwareSearchService(
                base: live,
                isProtectedDataAvailable: { protectedData.isAvailable },
                interruptInFlight: { live.interrupt() }
                // No overflow recovery: entries dropped at the buffer cap
                // are simply absent from the local index, and the server
                // (which search asks first) still has them.
            )
            lockAwareSearch = service
            openedSearch = service
            // Anything built while the index was shut has to be told about it
            // now — see `adoptSearch`. Retrying the open is only half a fix if
            // the session that came up locked keeps indexing into nothing.
            adoptSearch(service)
            return service
        } catch {
            // Never swallowed silently again: a missing search button is
            // otherwise indistinguishable from a build without the feature.
            Self.logger.error("search index unavailable: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// Attaches a just-opened index to every session core that was built
    /// without one.
    ///
    /// `core(for:)` reads `search` once, at construction, and the core it
    /// builds is cached for the process's life. A background launch while the
    /// device is locked therefore produced a session whose sync engine never
    /// indexed anything: the local index (search's offline fallback) stayed
    /// empty for the session. Live indexing from now on goes through the
    /// engine's `attachSearch`, and the maintenance sweep's through its own.
    /// Events applied in between are in the store but not the index; the
    /// server, which search asks first, has them.
    private func adoptSearch(_ service: SearchService) {
        for core in cores.values {
            // Only the engine (an actor, hence Sendable) crosses into the
            // task; `core` itself stays on the main actor.
            let engine = core.engine
            Task { await engine.attachSearch(service) }
            // Same late-attach hazard for maintenance (Bugbot High, PR
            // #212): `JournalMaintenance(store:search:)` was constructed
            // with a `nil` search whenever the app launched locked, and
            // nothing ever told it search opened later — its search
            // retirement watermark would have advanced past rows without
            // ever removing them from an index it never had a reference
            // to. `attachSearch` lets the next sweep resolve the index at
            // pass time instead.
            let maintenance = core.maintenance
            Task { await maintenance.attachSearch(service) }
        }
    }

    private static let logger = os.Logger(subsystem: "chat.matron", category: "app-dependencies")
    private var openedSearch: SearchService?
    /// The same object as `openedSearch`, typed for the lock/resume hooks.
    private var lockAwareSearch: LockAwareSearchService?
    /// Whether the search index is currently open — tests only.
    var isSearchIndexOpen: Bool { openedSearch != nil }
    /// Protected-data state for the search gate — see `ProtectedDataMonitor`.
    private let protectedData = ProtectedDataMonitor()
    /// Settings' sync counts. One recorder, since they share one defaults
    /// key: a silent push counts itself before any session is restored.
    let syncStats = SyncStatsRecorder()

    private let searchDatabaseURL: URL

    private let sessionsDirectory: URL
    private let journalDirectory: URL

    /// One journal stack per sign-in, keyed by `UserSession.signInKey`
    /// (user, journal and device id), never by the user id alone: after a
    /// sign-out and a new sign-in to the same account, a late call for the
    /// old sign-in must not hand the new one the old token's stack.
    private var cores: [String: JournalCore] = [:]

    /// Sign-ins this object has signed out of. `core(for:)` refuses them:
    /// a view that still holds the old session after sign-out gets an inert
    /// stack (see `refusedCore(for:)`) instead of a new live one on the
    /// revoked token.
    private var retiredSignIns: Set<String> = []

    /// The inert stacks handed to retired sign-ins, one each, so repeated
    /// late calls don't build one per call.
    private var refusedCores: [String: JournalCore] = [:]

    /// Whether `core` is still the signed-in session's: a sign-out removes
    /// it, and a new sign-in has its own. Never creates one.
    func isCurrent(_ core: JournalCore, session: UserSession) -> Bool {
        cores[session.signInKey] === core
    }
    /// `isCurrent(_:session:)` for a closure that must not hold the stack.
    func isCurrent(stack: ObjectIdentifier, session: UserSession) -> Bool {
        cores[session.signInKey].map { ObjectIdentifier($0) } == stack
    }
    /// Read-state reporter per session (`SeenTracker`), created on first use
    /// and dropped with the cores on sign-out.
    private var seenTrackers: [String: SeenTracker] = [:]

    /// What this session's timelines and item details report as seen.
    func seenTracker(for session: UserSession) -> SeenTracker {
        if let existing = seenTrackers[session.signInKey] { return existing }
        let engine = core(for: session).engine
        let tracker = SeenTracker(isActive: UIApplication.shared.applicationState == .active) { op in try await engine.sendOp(op) }
        seenTrackers[session.signInKey] = tracker
        return tracker
    }
    /// Per-session `MediaService` cache. Task 11's journal swap dropped the
    /// old `mediaCache` when `MediaServiceLive`'s NSCache-backed instance
    /// was replaced by `JournalMediaService` — `mediaService(for:)` briefly
    /// returned a fresh instance (and a fresh empty image cache) on every
    /// call. Mirrors `cores`/`timelineCache`: one instance per signed-in
    /// session, cleared on sign-out.
    private var mediaServices: [String: any MediaService] = [:]
    /// Each account's on-disk media cache, kept so sign-out can close and
    /// wipe it.
    private var mediaCaches: [String: MediaDiskCache] = [:]
    /// Each account's last good answers to a few list requests (shown with
    /// no connection), kept so sign-out can close and wipe them.
    private var lastGoodCaches: [String: LastGoodResponseCache] = [:]
    /// Per-room `TimelineService` cache, bounded LRU so a long session that
    /// visits many rooms doesn't accumulate one journal timeline handle per
    /// room forever. Mirrors the pre-journal `timelineCache` — see
    /// `timelineCacheLimit`.
    /// Not `private`: the shared factories (`Shared/App`) fill it.
    var timelineCache = LRUCache<TimelineCacheKey, JournalTimelineService>(limit: AppDependencies.timelineCacheLimit)

    init() {
        // iOS shares its journal store + search DB with the NSE via the App
        // Group container. Falls back to a tmp dir only when running outside
        // an entitlement (test runner / Previews).
        let container = StoragePaths.groupContainer
            ?? FileManager.default.temporaryDirectory.appendingPathComponent("matron-dev")
        // Split the container into two sibling directories so a fresh-login
        // wipe of the journal store can never take out a persisted session.
        // - `journal-store` : the per-user SQLite mirror. Wiped on sign-out.
        // - `sessions`       : the session's legacy / fallback file. The
        //                      session itself lives in the Keychain (see
        //                      `SessionStores.live`); a file here is moved
        //                      into it on first read. Never wiped.
        unsentReplies = UnsentStorage.makeStore()
        sessionsDirectory = container.appendingPathComponent("sessions")
        journalDirectory = container.appendingPathComponent("journal-store")
        try? FileManager.default.createDirectory(at: sessionsDirectory, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: journalDirectory, withIntermediateDirectories: true)

        auth = JournalAuthService(sessionStore: SessionStores.live(directory: sessionsDirectory))
        // Phase 6 (Search): the FTS index lives in the App Group container,
        // alongside the journal store, so the NSE/host share it. Only the
        // path is resolved here — the open itself is deferred to `search`,
        // which retries (see there: a locked device can't open the index, and
        // init runs on background launches too).
        // Without the group entitlement (test runner / Previews) the index
        // sits beside the fallback journal container instead of being
        // silently disabled (bugbot "iOS search path mismatch").
        searchDatabaseURL = StoragePaths.searchDBPath ?? StoragePaths.searchDB(in: container)
        protectedData.onWillBecomeUnavailable = { [weak self] in
            // The monitor already reads unavailable, so nothing new reaches
            // the index; this stops the write that may be mid-flight.
            self?.lockAwareSearch?.protectedDataWillBecomeUnavailable()
        }
        protectedData.onDidBecomeAvailable = { [weak self] in
            self?.flushSearchBuffer()
        }
    }

    /// Process-wide lifecycle hooks, installed once by `MatronApp` (not in
    /// `init`: tests build many of these, and the suspension controller is
    /// a singleton). After every database resume, search writes and
    /// mission/project fetches that were refused while suspended are retried.
    func installLifecycleHooks() {
        DatabaseSuspensionController.shared.setResumeHandler { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.flushSearchBuffer()
                // Reconnect loops parked while suspended (see
                // `JournalSyncEngine.parkWhileDatabasesSuspended`).
                for core in self.cores.values {
                    let engine = core.engine
                    Task { await engine.databasesResumed() }
                    // Mission/project fetches whose cache write was refused
                    // while suspended (the Projects tab's "Database is
                    // suspended" alert): fetched again now.
                    let missions = core.missions, projects = core.projects
                    Task { await missions.databasesResumed() }
                    Task { await projects.databasesResumed() }
                    // For you threads that could not be stored meanwhile.
                    let prefetcher = core.previewPrefetcher
                    Task { await prefetcher?.retry() }
                }
            }
        }
    }

    /// Re-reads protected-data state at a point the app regains control —
    /// see `ProtectedDataMonitor.refresh(sceneIsActive:)`.
    func refreshProtectedDataState(sceneIsActive: Bool) {
        protectedData.refresh(sceneIsActive: sceneIsActive)
    }

    /// Writes whatever the search gate buffered while the index was
    /// unreachable (locked device, suspended databases).
    private func flushSearchBuffer() {
        guard let lockAwareSearch else { return }
        Task { await lockAwareSearch.flushPending() }
    }

    /// Which APNs environment this install's tokens belong to, read from the
    /// signed provisioning profile rather than assumed from the build
    /// configuration — see `PushEnvironmentResolver` for why the `#if DEBUG`
    /// rule this replaces was silently wrong for every locally installed
    /// Release build.
    private var pushEnvironment: JournalAPI.PushEnvironment {
        PushEnvironmentResolver.resolve()
    }

    /// Builds (or returns the cached) journal stack for `session`. A store
    /// that fails to open is unrecoverable dev-time config; crashing loudly
    /// here is preferable to limping along with a `nil` store that every
    /// caller would have to null-check. Not `private`: the shared factories
    /// (`Shared/App`) call it.
    func core(for session: UserSession) -> JournalCore {
        let key = session.signInKey
        if let existing = cores[key] { return existing }
        // A sign-in this object already signed out of: never a live stack
        // again. Building one here used to reopen the account's database and
        // reconnect on the revoked token, and a new sign-in to the same
        // account then picked that stack up, was refused, and signed out.
        if retiredSignIns.contains(key) { return refusedCore(for: session) }
        let core = buildCore(for: session, databaseURL: adoptLegacyStoreFile(for: session), live: true)
        cores[key] = core
        return core
    }

    /// An inert stack for a sign-in that has been signed out: its database
    /// is in memory, nothing in it is started, and its revocation check is
    /// off, so it can neither touch the next sign-in's files nor sign it
    /// out. Views that outlive their session read empty data from it until
    /// they go away.
    private func refusedCore(for session: UserSession) -> JournalCore {
        if let existing = refusedCores[session.signInKey] { return existing }
        Self.logger.notice("refused a journal stack for a signed-out session")
        let core = buildCore(for: session, databaseURL: nil, live: false)
        refusedCores[session.signInKey] = core
        return core
    }

    /// This sign-in's local journal mirror, named per sign-in (see
    /// `UserSession.journalStoreFileName`).
    func journalStoreURL(for session: UserSession) -> URL {
        journalDirectory.appendingPathComponent(session.journalStoreFileName)
    }

    /// Moves the mirror an older build kept as `<user>.sqlite` to this
    /// sign-in's name, once. Only a restored session can find one: a fresh
    /// sign-in empties the directory first.
    /// Returns the file to open: the old one, for now, if the move could
    /// not finish, or nil (an in-memory database for this launch) if the
    /// old one could not be made whole (see `LegacyStoreFileMove`).
    private func adoptLegacyStoreFile(for session: UserSession) -> URL? {
        LegacyStoreFileMove.adopt(
            legacy: journalDirectory.appendingPathComponent(session.legacyJournalStoreFileName),
            target: journalStoreURL(for: session)
        )
    }

    /// Builds a journal stack. `live: false` is the refused stack: no
    /// revocation check, no account-lock reports, no search, no launch
    /// timings, and nothing started.
    private func buildCore(for session: UserSession, databaseURL dbURL: URL?, live: Bool) -> JournalCore {
        // Built first so the API client and the engine report to it from
        // their very first request — a revoke discovered while a restored
        // session is still connecting at launch counts too.
        let revocation = CredentialRevocationMonitor { [weak self] in
            Task { @MainActor in self?.credentialsRevoked(for: session) }
        }
        if !live { revocation.cancel() }
        let accountLock = self.accountLock
        // The refused stack of a signed-out session keeps nothing: a late
        // answer must not put that account's lists back after the wipe.
        var lastGood: LastGoodResponseCache?
        if live {
            lastGood = lastGoodCaches[session.signInKey]
                ?? LastGoodResponseCache(directory: LastGoodResponseCache.directory(forAccount: session.userID))
            lastGoodCaches[session.signInKey] = lastGood
        }
        let api = JournalAPI(serverURL: session.homeserverURL, token: session.accessToken,
                             authResponses: { [revocation, accountLock] status in
                                 revocation.noteResponse(status: status)
                                 if live { accountLock.note(status: status) }
                             },
                             accountLocks: { [accountLock] lock in if live { accountLock.note(lock: lock) } },
                             lastGood: lastGood)
        if live { LaunchTimeline.shared.beginStoreOpen() }
        // The mirror opens as a `DatabasePool`, so reads stop waiting
        // behind sync writes and behind each other: on a queue, Settings'
        // storage count held a main-thread read for seconds. `store.pool`
        // (`-store.pool NO`) can still turn it off.
        let store = try! JournalStore(
            databaseURL: dbURL, ownSender: "user:\(session.userID)", ownDeviceID: Int64(session.deviceID),
            usesPool: JournalStore.usesPool(UserDefaults.standard, default: true))
        if live {
            LaunchTimeline.shared.endStoreOpen()
            // Un-gated, like MainThreadStallMonitor: a once-a-minute line per
            // store observation and hot write (category `store-observation`).
            StoreMetricsReporter.shared.start()
            // Same re-assert as the search open: a store opened while the
            // databases are suspended must not start out holding locks.
            DatabaseSuspensionController.shared.databaseDidOpen(store, named: "journal") { $0.waitForWriter() }
        }
        // Nested inside the store-open interval: present on the one launch
        // that ran v11, absent on every later one. That contrast is the
        // headline result of this whole plan, so it has to be visible.
        if live, let migration = store.lastMigrationDuration {
            LaunchTimeline.shared.recordMigration(migration)
        }
        // One read, used for both: on a locked background launch this is nil
        // and stays nil for this core until `adoptSearch` fills it in.
        let search = live ? self.search : nil
        let engine = JournalSyncEngine(
            api: api, store: store,
            connector: URLSessionWebSocketConnector(),
            token: session.accessToken,
            ownSender: "user:\(session.userID)", search: search,
            databasesSuspended: { DatabaseSuspensionController.shared.isSuspended },
            credentialSignals: { [revocation, accountLock] signal in
                revocation.handle(signal)
                switch signal {
                case .accountLocked(let lock): if live { accountLock.noteLockedBySocket(lock) }
                case .accepted: if live { accountLock.noteSocketAccepted() }
                case .rejected: break
                }
            },
            // Settings → Sync on this device. Per device, so it lives in
            // this phone's defaults, not on the journal.
            syncScope: SyncScope.stored(),
            stats: syncStats
        )
        // Task 9 (items tracker): the marker/reconnect streams come straight
        // off the sync engine (`nonisolated`, so safe to close over here).
        let items = ItemsSync(api: api, store: store, markers: { engine.itemMarkers() }, connectionStates: { engine.stateStream() },
                              sharedMissions: { engine.sharedMissionUpdates() }, ownDeviceID: Int64(session.deviceID))
        // Shared, so neither list is downloaded with no screen to draw it.
        let listScreens = ListScreens()
        let missions = MissionsSync(api: api, store: store, markers: { engine.missionMarkers() },
                                    connectionStates: { engine.stateStream() }, listScreens: listScreens)
        let projects = ProjectsSync(api: api, store: store, markers: { engine.missionMarkers() },
                                    connectionStates: { engine.stateStream() }, listScreens: listScreens)
        let coordinator = CoordinatorSync(api: api, setting: CoordinatorSetting(userID: session.userID),
                                          updates: { engine.coordinatorUpdates() })
        let notify = NotifySettingsStore(api: api, updates: { engine.notifyUpdates() },
                                         connectionStates: { engine.stateStream() })
        let defaults = NewChatDefaultsStore(api: api, updates: { engine.defaultsUpdates() },
                                            connectionStates: { engine.stateStream() })
        let userSettings = UserSettingsStore(api: api, updates: { engine.userSettingsUpdates() },
                                             connectionStates: { engine.stateStream() })
        let pins = PinsStore(api: api, updates: { engine.pinsUpdates() },
                             connectionStates: { engine.stateStream() },
                             boxNames: { store.agentNamesStream() })
        let maintenance = JournalMaintenance(store: store, search: search,
                                             openConversations: { await engine.viewedConversationIDs() })

        let core = JournalCore(api: api, store: store, engine: engine, items: items, missions: missions,
                                projects: projects, coordinator: coordinator, notify: notify,
                                defaults: defaults, userSettings: userSettings, pins: pins,
                                maintenance: maintenance, revocation: revocation)
        core.deviceID = Int64(session.deviceID)
        core.userID = session.userID
        guard live else { return core }
        installApprovals(on: core, session: session, directory: sessionsDirectory)
        core.itemsStartTask = Task {
            // Launch timings: when For you first matched the journal, and
            // how long each list refresh took (the diagnostic file keeps
            // the lines, so a slow one on a phone can be read afterwards).
            await items.setRefreshObserver { scope, outcome, took in
                guard scope == .all else { return }
                if outcome == .succeeded { LaunchTimeline.shared.mark(.forYouFresh) }
                let seconds = Double(took.components.seconds) + Double(took.components.attoseconds) * 1e-18
                MatronFileLog.append(String(format: "For you refresh %@ in %.3f s",
                                            outcome == .succeeded ? "ok" : "not ok", seconds))
            }
            // Spec 2026-09-28 dashboard §3.7: an item change on a mission
            // brings that mission's needs-you count up to date.
            await items.setMissionRefetcher { missionID in await missions.itemsChanged(inMission: missionID) }
            await items.start()
        }
        core.missionsStartTask = Task { await missions.start() }
        startPreviewPrefetch(core: core, session: session)
        core.projectsStartTask = Task { await projects.start() }
        core.coordinatorStartTask = Task { await coordinator.start() }
        // Launch timing: the socket answering its hello.
        core.connectedMarkTask = Task {
            for await state in engine.stateStream() {
                switch state {
                case .catchingUp, .running:
                    LaunchTimeline.shared.mark(.connected)
                    return
                case .connecting, .offline:
                    continue
                }
            }
        }
        notify.start()
        defaults.start()
        userSettings.start()
        pins.start()
        core.maintenanceStartTask = Task {
            await engine.attachMaintenance(maintenance)
            // The engine lives in MatronShared and must not call
            // LaunchTimeline itself (R7); this hook lets the app target
            // record the mark the first time the replay reaches the live
            // cursor. Also lets maintenance past its launch hold early
            // (Bugbot High): catch-up reaching the live cursor is the
            // signal the launch path is over, so a pass may run sooner
            // than `start()`'s `firstRunDelay` if catch-up itself took
            // longer.
            await engine.setCatchUpCompleteHandler {
                LaunchTimeline.shared.mark(.catchUpComplete)
                Task { await maintenance.runAfterCatchUp() }
            }
            await maintenance.start()
        }
        // One-time: box tag letters chosen before they were journal-held
        // move up to the server so they show on every device — and into
        // the local mirror first, so they keep painting while the push is
        // pending (or the journal predates the tag route). A Task keeps
        // itself alive; nil (no legacy overrides) is the steady state.
        _ = BoxLetterMigration.runIfNeeded(api: api, store: store, userID: session.userID)
        return core
    }

    /// Kicks off the background search-history backfill for a session's
    /// core: a low-priority sweep that walks every conversation's server
    /// history into the FTS index, so search covers messages this device
    /// never saw live (fresh installs and snapshot re-bootstraps start with
    /// an empty message index — the 'dev-z' gap). Retries with backoff while
    /// any conversation fails (offline launch, server error). Stays resident
    /// for the whole session even after a clean sweep: a mid-session
    /// `snapshot_required` bootstrap resets the backfill bookkeeping
    /// (`coldStartIfNeeded`) and only a later pass here re-walks the gap —
    /// exiting after the first clean sweep would leave that hole until the
    /// next launch (bugbot "Backfill never restarts after sweep"). An
    /// all-complete idle pass is pure local reads, so the long cadence
    /// costs no network. Shared with MatronMac via copy — keep in sync.
    ///
    /// `resetBookkeepingFirst` is for the late-attach path (`adoptSearch`):
    /// events applied while the index was shut are in the store but not in
    /// FTS, and they sit at each conversation's HEAD — precisely where the
    /// coordinator does not look, since it returns immediately for a room
    /// already flagged backfill-complete and otherwise resumes walking
    /// *downward* from its recorded oldest point. Clearing the bookkeeping
    /// re-walks every room from its newest page, which is the same remedy
    /// `coldStartIfNeeded` applies for the same reason (head-side holes
    /// hidden by stale complete flags). Indexed messages are untouched and
    /// re-indexing is idempotent, so the cost is re-paging history once.

    /// Settings → Sync on this device: the scope and the day's sync counts.
    func syncEngine(for session: UserSession) -> JournalSyncEngine { core(for: session).engine }

    /// Everything this account still has queued to send: the chat outbox
    /// and the item outbox.
    func queuedSends(for session: UserSession) -> QueuedSends {
        let core = core(for: session)
        return QueuedSends(engine: core.engine, store: core.store)
    }

    /// Brings the new replies of For you items to this phone, for at most
    /// `limit`: a push that wakes the app is often followed by opening the
    /// very item it was about. The list comes first, if anything in it
    /// changed or `askAnyway` (`ItemsSync.readChangesHeard`).
    func loadForYouThreads(for session: UserSession, askAnyway: Bool, atMost limit: Duration) async {
        let core = core(for: session)
        await core.previewStartTask?.value
        let items = core.items
        await core.previewPrefetcher?.loadThreadsNow(atMost: limit, after: { await items.readChangesHeard(askAnyway: askAnyway) })
    }

    /// Starts an item outbox pass now, without waiting for it. Cancel the
    /// task to stop the pass.
    @discardableResult
    func drainItemOutbox(for session: UserSession) -> Task<Void, Never> {
        let items = core(for: session).items
        return Task { await items.drainOutbox() }
    }

    func chatService(for session: UserSession) -> any ChatService {
        let core = core(for: session)
        return JournalChatService(store: core.store, engine: core.engine)
    }

    func mediaService(for session: UserSession) -> any MediaService {
        if let existing = mediaServices[session.signInKey] { return existing }
        let cache = MediaDiskCache(directory: MediaDiskCache.directory(forAccount: session.userID))
        let service = JournalMediaService(api: core(for: session).api, cache: cache)
        mediaServices[session.signInKey] = service
        mediaCaches[session.signInKey] = cache
        return service
    }

    /// The session's background sweeper — the app-foreground trigger calls
    /// `runIfDue()` on it.
    func journalMaintenance(for session: UserSession) -> JournalMaintenance {
        core(for: session).maintenance
    }

    /// Asks the journal what changed in the tracker, now: the app has come
    /// to the foreground, and For you should not wait for the socket to be
    /// checked, replaced and caught up. A refresh already running is
    /// joined, not repeated.
    func refreshForYou(for session: UserSession) {
        let items = core(for: session).items
        Task { await items.refreshOnReturn() }
    }

    /// The session's `MissionsSync` actor — marker refetches and the
    /// reconnect list refresh. One per session, same instance the view-model
    /// factories hand out.
    func missionsSync(for session: UserSession) -> MissionsSync {
        core(for: session).missions
    }

    /// The host for the signed-in user's own shareable links
    /// (`https://<journal>/u/<user>/<n>`), which open in-app: what the
    /// number names comes from the go-to-number resolver above. `nil` for
    /// a session whose server URL is not a web origin.
    func trackerNumberLinks(for session: UserSession) -> TrackerNumberLinks? {
        guard let origin = TrackerLinkOrigin(serverURL: session.homeserverURL, user: session.userID) else { return nil }
        let resolver = goToNumberResolver(for: session)
        return TrackerNumberLinks(origin: origin, find: { await resolver.linkTarget(num: $0) },
                                  titles: trackerLinkTitles(origin: origin, session: session))
    }

    /// The Search page's query over everything (`GET /search/all`).
    func globalSearcher(for session: UserSession) -> any GlobalSearching {
        core(for: session).api
    }

    /// The rooms one conversation takes part in — its chat header's
    /// "Rooms · n". Reads the store's rooms stream; one per mounted chat.
    @MainActor func makeConversationRoomsViewModel(for session: UserSession, convoID: String) -> ConversationRoomsViewModel {
        let store = core(for: session).store
        return ConversationRoomsViewModel(convoID: convoID, rooms: { store.roomsStream() })
    }

    /// Per-chat / cross-chat items panel (spec: Apps → Panel content).
    /// `convoID: nil` is the app-wide instance — see `makeDecisionsViewModel`.
    @MainActor func makeItemsPanelViewModel(for session: UserSession, convoID: String?) -> ItemsPanelViewModel {
        let c = core(for: session)
        let vm = ItemsPanelViewModel(convoID: convoID, store: c.store, api: c.api, sync: c.items)
        vm.approvalSigner = approvalSigner(for: session)
        vm.chatAsks = c.api
        return vm
    }

    /// The Missions dashboard's view model — one per signed-in session,
    /// created and started by the shell (its badge shows on every tab),
    /// stopped when the shell leaves. The Ask button sends through the
    /// engine's offline outbox, like any composed message.
    ///
    /// `summaries: { chat.chatSummaries() }` opens its own
    /// `conversationsStream()`/`agentRosterStream()`/`needsUserCountsStream()`
    /// pipeline, independent of `ChatListViewModel`'s — `JournalChatService
    /// .chatSummaries()` is not a shared broadcaster (each call subscribes
    /// fresh; only `ChatListViewModel` calls it today) and
    /// `ChatListViewModel` exposes no stream a second consumer could piggy-
    /// back on, only a synchronous `allSummaries` read. Sharing would mean
    /// adding one, which is out of scope here (`AppShellView` builds this
    /// VM in `init`, before `chatListVM` could be threaded through, and the
    /// controller ruling is explicit: don't restructure the chat list).
    /// What keeps the duplication to exactly one extra pipeline for the
    /// whole session is construction: `AppShellView` builds this VM once in
    /// `init`, the same as `chatListVM`, never per view appearance.
    @MainActor func makeMissionsDashboardViewModel(for session: UserSession) -> MissionsDashboardViewModel {
        let c = core(for: session)
        let api = c.api, engine = c.engine
        let chat = chatService(for: session)
        return MissionsDashboardViewModel(
            store: c.store, sync: c.missions,
            summaries: { chat.chatSummaries() },
            roster: { try await api.roster() },
            send: { convoID, body in
                // `sendMessage` is synchronous throws on the engine actor
                // (queue-and-flush, not a network round trip) — `await` is
                // for the actor hop, not for asynchronous work.
                try await engine.sendMessage(convoID: convoID, body: body, localID: UUID().uuidString)
            },
            projects: c.projects)
    }

    /// One mission page.
    @MainActor func makeMissionDetailViewModel(for session: UserSession, missionID: String) -> MissionDetailViewModel {
        let c = core(for: session)
        return MissionDetailViewModel(missionID: missionID, store: c.store, sync: c.missions,
                                      projectsStore: c.store, projects: c.projects)
    }

    /// Item detail sheet/screen.
    @MainActor func makeItemDetailViewModel(for session: UserSession, itemID: String,
                                            isStandIn: Bool = false) -> ItemDetailViewModel {
        let c = core(for: session)
        // `events` + `agentSpawn`: the consent card inside
        // item detail reads the origin conversation's card and outcome from
        // the same store the timeline does, and answers on the same API.
        let vm = ItemDetailViewModel(itemID: itemID, store: c.store, api: c.api, sync: c.items, events: c.store, agentSpawn: agentSpawnService(for: session),
                                   seen: seenTracker(for: session),
                                   // Queued replies: the origin conversation's
                                   // queue cards, answered on the same socket a card tap uses.
                                   queuedCards: c.store, queuedRelease: c.engine, queuedFollow: c.engine,
                                   // The header's mission and owner conversation;
                                   // a mission this device lacks is fetched once so the row can
                                   // name it.
                                   contextStore: c.store,
                                   refreshMission: { [missions = c.missions] id in await missions.refreshMission(id: id) },
                                   // Whether the owner's stored session state is
                                   // live: on "For you only" only the Coordinator's is.
                                   sessionLiveness: c.engine,
                                   // The reply box, kept on disk until sent.
                                   unsentReplies: unsentReplies, isStandIn: isStandIn)
        vm.approvalSigner = approvalSigner(for: session)
        vm.chatAsks = c.api
        return vm
    }

    // MARK: Voice mode (spec 2026-10-03)

    /// The journal's text-to-speech routes. The session's one `JournalAPI`
    /// conforms; the protocol is what `SpeechPlayer` tests against.
    func speechSynthesiser(for session: UserSession) -> any SpeechSynthesising {
        core(for: session).api
    }

    /// Voice mode's sends, on the same paths the composer and the item
    /// thread use.
    func voiceSender(for session: UserSession) -> JournalVoiceSender {
        let c = core(for: session)
        return JournalVoiceSender(api: c.api, engine: c.engine, items: c.items)
    }

    func pushService(for session: UserSession) -> JournalPushService {
        // With this device's key, so the journal can seal what each
        // notification says for the notification extension to open.
        JournalPushService(api: core(for: session).api, environment: pushEnvironment,
                           pushKey: { PushKeyStore.live().publicKeyForRegistration() })
    }

    /// A button tapped on an item's notification: the same answer a tap on
    /// the item's own button sends (the label as both the action and the
    /// comment's text). It may run with the app launched in the
    /// background and no session core built, so it uses the stored session
    /// and a plain API client.
    ///
    /// It reads the item first. A question that must be answered in the app
    /// (a consent card, a signed answer, several answers at once) or a
    /// button the item no longer offers is not sent (`NotificationAnswerCheck`).
    /// Nor is anything when the item can't be read (a notification left
    /// from another account, or no connection).
    func answerItem(fromNotification answer: PushNotificationActions.Answer) async -> NotificationAnswerOutcome {
        guard let session = try? await auth.restoreSession() else { return .openInApp }
        let api = JournalAPI(serverURL: session.homeserverURL, token: session.accessToken)
        let current: (item: TrackerItem, comments: [TrackerComment])
        do {
            current = try await api.item(id: answer.itemID)
        } catch {
            // Nothing was sent: whatever the reason (gone, another
            // account's item, no network), the item is answered in the app.
            return .openInApp
        }
        switch NotificationAnswerCheck.verdict(label: answer.label, replyTo: answer.replyTo,
                                               item: current.item, comments: current.comments) {
        case .send: break
        case .openInApp, .stale: return .openInApp
        }
        do {
            _ = try await api.commentItem(id: answer.itemID, body: answer.label, attachments: [], action: answer.label,
                                          replyTo: answer.replyTo, idempotencyKey: UUID().uuidString)
            return .sent
        } catch {
            return .unconfirmed
        }
    }

    /// Devices/pairing surface (Settings → Manage Devices). The session's
    /// one `JournalAPI` conforms directly; the protocol exists so the view
    /// models test against a fake.
    func devicesService(for session: UserSession) -> any DevicesProviding {
        core(for: session).api
    }

    /// The parent conversation id of `convoID`, or `nil` for a top-level
    /// conversation. Backs the navigation router's decision to render a
    /// read-only sub-chat viewer vs. the full chat screen without the view
    /// layer having to parse the (opaque) child id. Synchronous store read.
    func parentConvoID(of convoID: String, for session: UserSession) -> String? {
        try? core(for: session).store.parentConvoID(of: convoID)
    }

    /// Test seam: how many distinct rooms the timeline cache holds before
    /// LRU eviction begins. Visible to `AppDependenciesTests` so the
    /// eviction invariant is asserted against a stable bound.
    static let timelineCacheLimit = 16

    /// Called on the main actor when the server has revoked the signed-in
    /// device's credentials (signed out from another device). The host runs
    /// its normal sign-out from here and shows the sign-in screen with a
    /// reason. The host sets it in `bootstrap()`; a revoke found before that
    /// (another scene restored the session first) is handled here and handed
    /// over as soon as it is set — see `credentialsRevoked(for:)`.
    var onCredentialsRevoked: ((UserSession) -> Void)? {
        didSet {
            guard let onCredentialsRevoked, let pending = pendingRevokedSession else { return }
            pendingRevokedSession = nil
            onCredentialsRevoked(pending)
        }
    }

    /// A revoke this object already signed out for because no host was
    /// listening yet; delivered to `onCredentialsRevoked` once it is set, so
    /// the sign-in screen still says why.
    private var pendingRevokedSession: UserSession?

    /// Forwards a revoke to `onCredentialsRevoked` — only while the session
    /// it was found for is still live. A late report from a core that has
    /// already been torn down (the user signed out, or signed in again and
    /// got a new core) is dropped, so one revoke can sign out at most once.
    /// With no host listening yet, signs out right here (the wipe must not
    /// wait for a window that may never open) and keeps the session for the
    /// host's notice.
    func credentialsRevoked(for session: UserSession) {
        // `hasFired` tells this session's current core apart from one a
        // sign-out already replaced: a fresh core's monitor has not fired.
        guard let core = cores[session.signInKey], core.revocation.hasFired else { return }
        if let onCredentialsRevoked {
            onCredentialsRevoked(session)
            return
        }
        // The car's display can restore the account and start syncing on
        // its own, with no iPhone window (and so no host) up: it must let go
        // of the session before the journal is torn down.
        CarPlayLink.shared.onSignedOut?()
        signOut()
        pendingRevokedSession = session
    }

    /// Test seam: reports this session's handshake as refused, exactly as
    /// the sync engine does when the server rejects the device's token.
    func simulateConnectionAuthRejected(for session: UserSession) {
        core(for: session).revocation.handle(.rejected)
    }

    /// Test seam: reports a REST answer for this session, exactly as its
    /// API client does after a token-bearing request.
    func simulateRESTResponse(status: Int, for session: UserSession) {
        core(for: session).revocation.noteResponse(status: status)
    }

    /// Sign-out path. Ends every session's sync engine, wipes its local
    /// journal mirror, clears every per-session/per-room cache, wipes the
    /// search index, and drops the persisted auth session so a subsequent
    /// `restoreSession()` returns `nil` and a fresh login lands in a clean
    /// state. Callers (`MatronApp`) drop their `session` state regardless
    /// so the UI flips to the SignInView.
    ///
    /// Each core's teardown runs as one sequenced `Task` — best-effort push
    /// deregistration first (while the API still holds a valid token),
    /// then `endSync()` to stop the engine from writing to the store, and
    /// only then `store.wipe()` — so the wipe can never race a still-running
    /// sync write. The `Task` closes over its own `core` reference, so it's
    /// safe to clear `cores`/`timelineCache` synchronously right after.
    func signOut() {
        let oldCores = Array(cores.values)
        // Unsent replies go with the account, like its outbox: the next
        // account must not find them in its reply boxes.
        unsentReplies.wipeAll()
        UnsentStorage.removeFailedVoiceNotes()
        // Nothing of this account's is waiting to send any more.
        QueuedSendsNotice.shared.clear()
        MatronAppDelegate.cancelQueuedSend()
        // So do quotes waiting to be sent.
        ChatQuoteStore.shared.removeAll()
        // Disarm first: the teardown below still talks to the server with
        // the old token (push deregistration), and a revoked token's 401s
        // must not ask for a second sign-out.
        for core in oldCores { core.revocation.cancel() }
        // Captured before `cores.removeAll()` below.
        let oldUserIDs = Array(Set(cores.values.compactMap(\.userID)))
        // These sign-ins are over: a late `core(for:)` with one of them gets
        // an inert stack, never a live one on the old token.
        retiredSignIns.formUnion(cores.keys)
        refusedCores.removeAll()
        // Wiped inside the teardown. `removeAll()` also closes each cache,
        // so a fetch still in flight can't write the old account's image
        // back.
        let oldMediaCaches = Array(mediaCaches.values)
        let oldLastGoodCaches = Array(lastGoodCaches.values)
        // One awaitable teardown task instead of fire-and-forget per core:
        // a fast re-login used to open a new sync engine against the same
        // per-user SQLite file while the old engine was still writing, and
        // the late wipe could erase freshly-synced data (bugbot "Sign-out
        // races fast re-login"). The sign-in path awaits this via
        // `awaitPendingTeardown()` before the new session's services exist.
        //
        // Chain onto any previous teardown: `sign out A → re-login →
        // sign out B` overwrote `teardownTask` while A's endSync/wipe on
        // A's cores might still be running, and `awaitPendingTeardown()`
        // would then wait only for B — a new sign-in could race A's still-
        // running wipe on the same on-disk SQLite (bugbot "Sign-out drops
        // prior teardown job"). Awaiting `previous` first serialises every
        // teardown, so a wipe never overlaps an earlier one. The bumped
        // generation lets `awaitPendingTeardown()` notice a task chained
        // while it was suspended.
        let previous = teardownTask
        teardownGeneration &+= 1
        // Resolve the index FIRST: the getter can open it right here, and
        // the identity snapshot below has to see that open or the release
        // at the end of the task skips it (Bugbot "Sign-out may keep search
        // open").
        let search = self.search
        // The index this teardown wipes, released once the wipe has run —
        // see the end of the task.
        let closingSearch = lockAwareSearch
        teardownTask = Task { [weak self] in
            await previous?.value
            for core in oldCores {
                // Two separate hazards, both real:
                //  - a not-yet-run start would arm the hourly timer AFTER
                //    teardown, so await the kickoff first;
                //  - a pass already suspended in `search.removeAll(…)` would
                //    resume after the wipe below and re-stamp
                //    `maintenance_last_run` on an empty `meta`, so `stop()`
                //    awaits it (see `JournalMaintenance.stop`).
                core.connectedMarkTask?.cancel()
                await core.maintenanceStartTask?.value
                await core.maintenance.stop()
                // Best-effort server-side sign-out while the API still holds
                // a valid token (Finding 3): push deregistration, then this
                // device's own token revoked, so the journal stops pushing
                // to it even if the first call is lost. Bounded so a dead
                // network can't hold re-login hostage to a URLSession
                // timeout — the engine/store teardown below is what
                // correctness needs; this is just hygiene.
                await Self.withTimeout(seconds: 5) { await core.api.signOutThisDevice(deviceID: core.deviceID) }
                // Task 9 (items tracker): await the start kickoff BEFORE
                // stop() — a not-yet-run start could otherwise install its
                // marker/reconnect subscriptions after `stop()` already
                // returned, leaving them live into the wipe below. Then stop
                // the actor's tasks so nothing it triggers can write into
                // the store after it's been cleared.
                await stopPreviewPrefetch(core: core)
                await core.itemsStartTask?.value
                await core.items.stop()
                // Same discipline as `items`: await the start kickoff
                // before stop() so a not-yet-run start cannot install its
                // marker/reconnect subscriptions after the store is wiped.
                await core.missionsStartTask?.value
                await core.missions.stop()
                await core.projectsStartTask?.value
                await core.projects.stop()
                await core.coordinatorStartTask?.value
                await core.coordinator.stop()
                core.notify.stop()
                core.defaults.stop()
                core.userSettings.stop()
                core.pins.stop()
                await core.engine.endSync()          // stop the writer first…
                try? core.store.wipe()               // …then clear the mirror
                // The mirror wipe deliberately preserves the outbox (a
                // snapshot_required wipe must not eat unsent messages);
                // sign-out is the one place queued sends must NOT survive —
                // the next account on this db file must not inherit or
                // deliver them.
                try? core.store.wipeOutbox()
                // Belt-and-braces (`wipe()` already clears `item`/
                // `item_comment` and `wipeOutbox()` already clears
                // `item_outbox`): explicit so a future change to either of
                // those doesn't silently leave tracker rows behind.
                try? core.store.wipeItems()
            }
            // Phase 6 (Search): wipe the index so the next user can't search
            // the previous user's messages. Inside the awaited teardown so a
            // new session's indexing can't interleave with the wipe (bugbot
            // "Search wipe races indexing").
            try? await search?.wipe()
            // Images and files this account viewed, cached on disk by
            // blob id. Then the whole cache root, for directories an
            // earlier launch left, and the shared URL cache, which holds
            // the small responses the API client fetched.
            for cache in oldMediaCaches { await cache.removeAll() }
            MediaDiskCache.removeAllOnDisk()
            for cache in oldLastGoodCaches { cache.removeAll() }
            LastGoodResponseCache.removeAllOnDisk()
            URLCache.shared.removeAllCachedResponses()
            // Let the index go. Nothing on the sign-in screen needs it, and an
            // open App Group WAL connection is exactly what the 0xdead10cc
            // fix is about (Bugbot "Sign-in path skips database suspension").
            // With the old cores gone (above) and this task ending, the last
            // references drop and GRDB closes the connection; the next
            // `search` access reopens it. Identity-checked so a newer open
            // is never dropped.
            if let self, let closingSearch, self.lockAwareSearch === closingSearch {
                self.lockAwareSearch = nil
                self.openedSearch = nil
            }
            // Same data-separation contract: agent device ids repeat across
            // journals, so the next account on this device must not inherit
            // the last one's box capacities (account email included).
            for userID in oldUserIDs {
                UserDefaultsBoxCapacityCache.removeAll(for: userID)
            }
            // Again, now the server side is done: a notification can land
            // between the sign-out tap and the revocation.
            UNUserNotificationCenter.current().removeAllDeliveredNotifications()
        }
        cores.removeAll()
        seenTrackers.removeAll()
        mediaServices.removeAll()
        mediaCaches.removeAll()
        lastGoodCaches.removeAll()
        timelineCache = LRUCache(limit: AppDependencies.timelineCacheLimit)
        // The previous account's notifications stay in Notification Center
        // otherwise, previews and all.
        UNUserNotificationCenter.current().removeAllDeliveredNotifications()
        // The UIKit timeline's process-wide measurement memo holds rendered
        // copies of the previous account's messages.
        TimelineMeasureCache.shared.removeAll()
        try? auth.clearSession()
        ShareTargetsPublisher.clear()
    }

    /// Test-only: stops every still-live session's background maintenance
    /// sweeper — the `maintenanceStartTask` kickoff, then `stop()` — without
    /// ending sync or wiping the store/search index, unlike `signOut()`.
    /// MatronTests construct `AppDependencies()` directly and reach
    /// `core(for:)` (via `mediaService(for:)`, `timelineService(for:)`,
    /// etc.), which starts a real `JournalMaintenance` with its live 10 s
    /// `firstRunDelay` timer; without this, that timer outlives the test
    /// method (M1 — the identical Mac defect, `MatronMac/App/AppDependencies
    /// .swift:558-562`). `internal`, `@testable`-visible only — no
    /// production call site.
    internal func stopMaintenanceForTests() async {
        for core in cores.values {
            await core.maintenanceStartTask?.value
            await core.maintenance.stop()
        }
    }

    /// In-flight (or most-recent) sign-out teardown, if any. See `signOut()`.
    /// Deliberately held even after completion (never nilled out — see
    /// `awaitPendingTeardown()`); awaiting an already-finished task is
    /// instantly satisfied, so the retained value is not a leak.
    private var teardownTask: Task<Void, Never>?

    /// Monotonically increasing generation stamped each time `signOut()`
    /// stores a `teardownTask`. `awaitPendingTeardown()` reads it before and
    /// after its `await` to tell whether a newer teardown was chained on
    /// while it was suspended — `Task` is a value type, so identity can't be
    /// compared with `===`; a strictly-increasing counter is the identity.
    /// `AppDependencies` is `@MainActor`, so counter reads/writes are
    /// serialised; the only interleaving is across the `await` suspension.
    private var teardownGeneration = 0

    /// Blocks until any pending sign-out teardown finishes. The sign-in
    /// path calls this before publishing the new session, so no new
    /// journal core can race the old one's endSync/wipe.
    ///
    /// Loops so that a `signOut()` chaining a newer teardown *while this is
    /// suspended* is also waited for. The stored task is read-only here —
    /// nulling it after the `await` (as an earlier version did) could drop a
    /// just-chained teardown, letting a later sign-in skip its wipe (bugbot
    /// "Teardown await drops newer job").
    func awaitPendingTeardown() async {
        while true {
            let generation = teardownGeneration
            guard let task = teardownTask else { return }
            await task.value
            // No newer teardown was stored while we awaited → done.
            if teardownGeneration == generation { return }
        }
    }

    /// Removes every on-disk journal mirror plus the shared search index.
    /// Fresh interactive sign-in calls this (after `awaitPendingTeardown()`,
    /// before the first core opens): if the process died between
    /// `signOut()`'s synchronous `clearSession()` and its background wipe,
    /// the previous user's per-user SQLite mirror and the still-populated
    /// shared search index survive on disk — the next fresh sign-in would
    /// reopen them, and (worse) a different user could search the previous
    /// user's messages (bugbot "Sign-out leaves local mirror"). A fresh
    /// login resyncs from a server snapshot, so the clean slate costs
    /// nothing. Session *restore* at launch must NOT call this — a restored
    /// session keeps its mirror.
    ///
    /// File removal runs on the main actor on purpose: the set is tiny (a
    /// few SQLite files) and this runs once, before the UI publishes the
    /// session — matching the class's existing on-main file work.
    func wipeLocalDataForFreshLogin() async {
        let fm = FileManager.default
        // Never a file a live stack holds open: deleting it under an open
        // connection gives "disk I/O error" on its next query.
        let held = cores.values.compactMap { $0.store.databaseURL?.lastPathComponent }
        if let files = try? fm.contentsOfDirectory(at: journalDirectory, includingPropertiesForKeys: nil) {
            for file in files where !held.contains(where: { file.lastPathComponent.hasPrefix($0) }) {
                try? fm.removeItem(at: file)
            }
        }
        // Not a best-effort `try?`: the next account must never inherit the
        // previous one's searchable index. `FreshLoginSearchWipe` waits for
        // protected data, holds the databases open for the delete (the login
        // may complete in the background, where they are suspended) and
        // retries until it lands. The caller publishes the session only
        // after this returns. This also catches a sign-out teardown whose
        // own wipe was refused while locked or suspended.
        // An interrupted sign-out may have left the previous account's
        // cached media, and a fetch that finished after sign-out's purge
        // may have put a small response back in the shared URL cache.
        MediaDiskCache.removeAllOnDisk()
        LastGoodResponseCache.removeAllOnDisk()
        URLCache.shared.removeAllCachedResponses()
        let protectedData = self.protectedData
        await FreshLoginSearchWipe.run(
            waitForProtectedData: { await protectedData.waitUntilAvailable() },
            openSearch: { [weak self] in self?.search })
    }

    /// Test seam: the on-disk directory holding per-user journal SQLite
    /// mirrors. `wipeLocalDataForFreshLogin()` empties it; the test asserts
    /// a stray file placed here is gone afterwards.
    var journalStoreDirectory: URL { journalDirectory }

    /// Where the FTS index lives — the Storage section's second file group.
    /// Optional only to match the Mac accessor's shape: `searchDatabaseURL`
    /// is a non-optional `URL` (it falls back to the plain container when the
    /// App Group entitlement is missing), so this never actually returns nil
    /// on iOS.
    var searchStoreURL: URL? { searchDatabaseURL }

    /// Runs `operation`, abandoning the wait (not the work) after `seconds`.
    /// Used to bound best-effort network calls inside teardown.
    private static func withTimeout(seconds: Double, _ operation: @escaping @Sendable () async -> Void) async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await operation() }
            group.addTask { try? await Task.sleep(for: .seconds(seconds)) }
            await group.next()
            group.cancelAll()
        }
    }
}

// MARK: - SwiftUI Environment

/// Environment key carrying the app-wide `AppDependencies`. Defaulting to
/// `nil` keeps preview/test sites compile-clean without a fake stack;
/// production usage in `MatronApp` always injects a real instance.
struct AppDependenciesKey: EnvironmentKey {
    static let defaultValue: AppDependencies? = nil
}

/// Environment key carrying the current authenticated `UserSession`. Set
/// by `MatronApp` after sign-in succeeds; read by views that construct
/// per-session services (timeline, media, chat-actions).
struct CurrentSessionKey: EnvironmentKey {
    static let defaultValue: UserSession? = nil
}

/// Carries a binding to the chat `NavigationStack` path so descendants (the
/// running-subagent strip, the sub-chat switcher) can push a child chat or
/// switch siblings without threading a closure through every level. `nil`
/// outside the authenticated stack (previews / sign-in). The strip pushes
/// via a plain `NavigationLink`; the switcher uses this binding to REPLACE
/// the current sub-chat with a sibling (pop-then-push) so switching between
/// subagents doesn't grow the back stack.
struct ChatNavigationPathKey: EnvironmentKey {
    static let defaultValue: Binding<[String]>? = nil
}

/// Carries the app-wide biometric lock so Settings can offer the
/// enable/timeout controls. `nil` in previews/tests, which simply hides
/// the Privacy section.
struct AppLockControllerKey: EnvironmentKey {
    static let defaultValue: AppLockController? = nil
}

extension EnvironmentValues {
    var appDependencies: AppDependencies? {
        get { self[AppDependenciesKey.self] }
        set { self[AppDependenciesKey.self] = newValue }
    }
    var currentSession: UserSession? {
        get { self[CurrentSessionKey.self] }
        set { self[CurrentSessionKey.self] = newValue }
    }
    var chatNavigationPath: Binding<[String]>? {
        get { self[ChatNavigationPathKey.self] }
        set { self[ChatNavigationPathKey.self] = newValue }
    }
    var appLockController: AppLockController? {
        get { self[AppLockControllerKey.self] }
        set { self[AppLockControllerKey.self] = newValue }
    }
}
