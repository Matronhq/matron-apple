import Foundation
import os
import MatronModels
import MatronSearch
import MatronEvents

public enum JournalSyncError: Error, Equatable, Sendable {
    case offline
    case authRevoked
}

/// Surfaced verbatim in UI banners via `localizedDescription` — without
/// this, an offline send rendered as "MatronJournal.JournalSyncError
/// error 0.".
extension JournalSyncError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .offline: return "No connection to the server."
        case .authRevoked: return "This device was signed out by the server."
        }
    }
}

/// An agent's answer to `agentRequest` — either the method's result (raw
/// JSON bytes, caller decodes) or the bridge/server error code.
public enum RPCReply: Equatable, Sendable {
    case ok(resultData: Data)
    case failure(code: String, detail: String?)
}

public enum RPCRequestError: Error, Equatable, Sendable {
    /// No answer within the deadline. The relay is at-most-once and keeps no
    /// state, so the caller re-asks (for non-idempotent methods, only after
    /// the user acts again).
    case timeout
    /// No live journal connection to send on (or it died mid-request).
    case offline
}

extension RPCRequestError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .timeout: return "The agent didn't answer in time."
        case .offline: return "No connection to the server."
        }
    }
}

/// What `coordinatorUpdates()` carries (Coordinator redesign §3a).
/// `.snapshot` is the journal's whole answer (a `hello_ok` field);
/// `.assigned` / `.released` are live `coordinator` events, keyed by the
/// conversation they were appended to.
public enum CoordinatorUpdate: Equatable, Sendable {
    case snapshot(String?)
    case assigned(convoID: String)
    case released(convoID: String)
}

/// The single writer of the JournalStore and owner of the reconnect loop.
/// Any failure converges to "reconnect and resume from the store cursor" —
/// there is no other recovery path, so there is nothing to wedge.
///
/// Lifecycle: `beginSync()` starts the reconnect loop (a no-op when it is
/// already running), `endSync()` stops it.
public actor JournalSyncEngine {
    private static let logger = os.Logger(subsystem: "chat.matron", category: "journal-sync")
    private let api: JournalAPI
    /// The user's archived conversations, kept in step with the journal
    /// (`hello_ok.archive`, `archive` frames, `POST /archive`).
    public nonisolated let archive: ArchiveSync
    /// The user's marked-unread conversations, kept in step with the
    /// journal (`hello_ok.unread_marks`, `unread_marks` frames,
    /// `POST /unread-marks`).
    public nonisolated let unreadMarks: UnreadMarksSync
    private let store: JournalStore
    private let connector: any WebSocketConnecting
    private var token: String
    private let ownSender: String
    /// `var`, not `let`, purely so `attachSearch(_:)` can fill it in later —
    /// see there. Only ever goes nil → non-nil.
    private var search: (any SearchService)?
    /// Background store housekeeping for this session. Attached after
    /// construction (it is built from the same store) and poked when the
    /// first catch-up reaches the live cursor — the "whichever comes first"
    /// half of the first-run rule, with `JournalMaintenance.start()`'s 10 s
    /// timer as the other half.
    private var maintenance: JournalMaintenance?
    private let backoffBaseSeconds: Double

    private var runTask: Task<Void, Never>?
    /// Bumped by every `beginSync()` and `endSync()`. A run loop carries the
    /// value it started under and stops touching shared state (the live
    /// connection, the connection state, the RPC waiters) once it no longer
    /// matches: a stopped loop can still be mid-handshake, mid-replay or
    /// mid-teardown when the next one starts, and must not close the new
    /// socket or overwrite the new state.
    private var runGeneration = 0
    /// The generations whose run loop is inside a hello.
    /// `JournalConnection.establish` cannot observe cancellation (its receive
    /// only ends when the socket does, or after the handshake timeout), so
    /// `endSync()` does not wait for a loop that is inside one: that loop
    /// notices it is stale when the hello returns and drops the socket. Per
    /// generation, so a newer loop's hello never excuses waiting for an older
    /// loop that is somewhere else.
    private var handshakingGenerations: Set<Int> = []
    private var pathMonitor: (any NetworkPathMonitoring)?
    /// Builds the path monitor each `beginSync()` starts. The system monitor
    /// by default; a test swaps in one it controls.
    private let makePathMonitor: @Sendable () -> any NetworkPathMonitoring
    /// Status + sorted interface names of the last observed network path.
    /// macOS fires a burst of path callbacks at app startup (interface
    /// enumeration, VPN utuns coming up) that all describe the same usable
    /// path; comparing signatures lets us ignore those instead of tearing
    /// down a healthy connection per callback.
    private var lastPathSignature: String?
    /// Whether the last observed network path was usable. True until the
    /// monitor says otherwise (and while it is not running).
    private var pathSatisfied = true
    /// Identifies the running path monitor. Bumped by every
    /// `startPathMonitor()`; a callback from a monitor that has since been
    /// cancelled and replaced carries the old value and is dropped.
    private var pathMonitorEpoch = 0
    /// Set when the engine itself closes the socket because the network
    /// path changed. The run loop then goes straight back to `.connecting`
    /// (no `.offline` blip in the UI, no backoff sleep) — the network is
    /// there, we're just rebinding to it.
    private var pathChangeReconnect = false
    /// A `replayQueuedReads` pass is running: one at a time.
    private var replayingQueuedReads = false
    private var replayQueuedReadsAgain = false
    /// Sync stopped because the journal refused this device's token. A new
    /// token (an unlock) starts it again.
    private var stoppedByRejection = false
    /// Trailing-edge debounce for path-change rebinds. A flapping network
    /// (Wi-Fi↔cellular handoff, train travel) fires the monitor in bursts;
    /// each burst used to close the socket and start a zero-delay
    /// TCP+TLS+upgrade handshake immediately. Waiting out the burst rebinds
    /// once, on the path that actually sticks.
    private var pathDebounceTask: Task<Void, Never>?
    /// When the last debounced rebind happened. A second path change inside
    /// `pathRebindCooldown` means the network is flapping — skip the forced
    /// close entirely and let the ping watchdog (or a failed write) surface
    /// a genuinely dead socket through the normal backoff path.
    private var lastPathRebind: ContinuousClock.Instant?
    private static let pathDebounce: Duration = .seconds(1)
    private static let pathRebindCooldown: Duration = .seconds(10)
    /// This device's sync scope (protocol "Sync scope"), named in every
    /// hello. On `forYou` the socket carries the tracker, missions, the
    /// Coordinator conversation and conversation metadata, plus the
    /// conversations on screen; any other conversation is fetched when it
    /// is opened (`catchUpConversation`).
    private var syncScope: SyncScope
    /// `forYou`: conversations on screen fetched since the current socket
    /// came up. Only these are known to be complete up to the cursor.
    private var caughtUpViewed: Set<String> = []
    /// Conversation → the socket its running fetch belongs to. A fetch from
    /// a socket since replaced must not hold back the new socket's.
    private var catchUpsInFlight: [String: UUID] = [:]
    /// Conversation → the socket whose running fetch it fell out of the
    /// `viewing` set during. That fetch may predate events the socket never
    /// carried, so it must not mark the conversation complete; if it is
    /// carried again by the time the fetch ends, a fresh fetch follows.
    private var catchUpsGapped: [String: UUID] = [:]
    /// Whether the current `forYou` socket's replay is over (its `cursor`
    /// frame arrived). Until then the journal holds back the socket's live
    /// frames, so a conversation fetched then could miss what lands between
    /// the fetch and the end of the replay.
    private var scopedReplayDone = false
    /// The conversations the last `viewing` op named: what the socket
    /// carries. A chat on screen can fall outside it (the journal takes at
    /// most `maxViewedConvos`), and then its stored copy stops being kept.
    private var carriedConvoIDs: Set<String> = []
    /// One fetch of an opened conversation reads at most this many pages of
    /// this size. A gap longer than that is not filled: the stored events
    /// before it are dropped, and scrolling back fetches them again.
    static let conversationPageSize = 200
    static let conversationMaxPages = 3
    /// The head the current socket's replay is heading for, kept while the
    /// socket lives: how far behind a chat opened mid-replay still is.
    private var replayHead: (socket: UUID, seq: Int64)?
    /// Conversation → the socket whose replay its open-screen fetch is
    /// running ahead of. One at a time per conversation and socket.
    private var openScreenFetches: [String: UUID] = [:]
    /// A replay shorter than this many events is over before a fetch of the
    /// open chat would answer, so none is sent.
    static let openScreenFetchMinGap: Int64 = 500
    /// The fetch ahead of the replay reads at most this many pages. If they
    /// do not reach back to the stored events, nothing is stored.
    static let openScreenMaxPages = 5
    /// Per-day counts of sync work, shown in Settings.
    public nonisolated let stats: SyncStatsRecorder?
    /// Times the current catch-up for `stats`, leaving out one the process
    /// was frozen in.
    private var catchUpTimer: CatchUpTimer?
    private var catchUpTick: Duration = .seconds(1)
    private var catchUpFreezeLimit: Duration = .seconds(3)
    private var liveConnection: JournalConnection?
    /// Every timeline currently on screen, in registration order (a Mac
    /// window's main chat + its Coordinator panel, an iOS sheet over a
    /// chat). The journal fans ephemerals out only to viewed convos, so
    /// this is a refcounted multiset keyed by a per-subscription token —
    /// one teardown must never blank the others (final review C1).
    private var viewers: [(token: UUID, convoID: String)] = []
    /// The viewers that are item threads following a conversation
    /// (`followConversation`), not chats on screen. They come last when the
    /// viewing set is capped, so they never push out a chat the user sees.
    private var followTokens: Set<UUID> = []
    /// Tokens unregistered before their (fire-and-forget) register landed.
    private var retiredViewerTokens: Set<UUID> = []
    private var backoffSleeper: Task<Void, Never>?
    private var attempt = 0
    /// Whether the host has suspended this process's databases (iOS
    /// `DatabaseSuspensionController`). While it reads `true` the reconnect
    /// loop parks instead of connecting — see `parkWhileDatabasesSuspended`.
    private let databasesSuspended: @Sendable () -> Bool
    /// The parked loop's sleep; `databasesResumed()` / `nudge()` cancel it.
    private var suspensionParker: Task<Void, Never>?
    /// Safety-net re-check while parked, in case a resume wake is missed.
    static let suspensionParkRecheck: Duration = .seconds(30)
    /// How long the watchdog or a send-confirmation check waits for one pong.
    private static let watchdogPingTimeout: Duration = .seconds(10)
    /// How long `probeUnconfirmedSends` waits for its one pong. Short: it
    /// is only asked once sends have already gone unanswered for a while.
    private static let unconfirmedSendPingTimeout: Duration = .seconds(5)
    private var refreshSummariesTask: Task<Void, Never>?
    /// Bumped each time the mirror is replaced; in-flight refreshSummaries
    /// results from before are discarded (pull-to-refresh racing
    /// snapshot_required).
    private var storeEpoch = 0
    /// The journal answered `snapshot_required`: the mirror is replaced
    /// from a fresh snapshot before the next hello (`rebuildMirrorIfOwed`).
    /// Until that succeeds the old mirror stays as it is.
    private var mirrorRebuildOwed = false

    private var state: SyncConnectionState = .connecting
    private var stateContinuations: [UUID: AsyncStream<SyncConnectionState>.Continuation] = [:]
    private var itemMarkerContinuations: [UUID: AsyncStream<(convoID: String, marker: ItemMarkerEvent)>.Continuation] = [:]
    private var missionMarkerContinuations: [UUID: AsyncStream<(convoID: String, marker: MissionMarker)>.Continuation] = [:]
    private var memoryMarkerContinuations: [UUID: AsyncStream<MemoryMarkerEvent>.Continuation] = [:]
    private var routineMarkerContinuations: [UUID: AsyncStream<RoutineMarkerEvent>.Continuation] = [:]
    private var coordinatorContinuations: [UUID: AsyncStream<CoordinatorUpdate>.Continuation] = [:]
    private var boxStatusContinuations: [UUID: AsyncStream<(deviceID: Int64, status: BoxStatus)>.Continuation] = [:]
    private var boxLockContinuations: [UUID: AsyncStream<(deviceID: Int64, lock: BoxLock?)>.Continuation] = [:]
    private var notifyContinuations: [UUID: AsyncStream<NotifySettings>.Continuation] = [:]
    private var pinsContinuations: [UUID: AsyncStream<[ConvoPin]>.Continuation] = [:]
    private var defaultsContinuations: [UUID: AsyncStream<NewChatDefaults>.Continuation] = [:]
    private var boxDefaultsContinuations: [UUID: AsyncStream<BoxDefaultsUpdate>.Continuation] = [:]
    private var userSettingsContinuations: [UUID: AsyncStream<UserSettings>.Continuation] = [:]
    private var sharedMissionContinuations: [UUID: AsyncStream<SharedMissionSignal>.Continuation] = [:]
    /// The latest known whole answer, replayed to a late subscriber: the
    /// hello arrives during the handshake, before any subscriber can exist.
    private var lastCoordinatorSnapshot: CoordinatorUpdate?
    /// The journal's head `seq` as of the most recent `hello_ok`. A
    /// reconnect's fresh hello already reflects everything up to this seq,
    /// so a `coordinator` journal event at or below it — reached via the
    /// catch-up replay, not a live write — is old news the snapshot above
    /// already carries; publishing it too would flicker (or, if the replay
    /// buffer is truncated, permanently misstate) the cache away from that
    /// snapshot. `nil` until the first hello lands, so nothing is dropped
    /// before we actually know a head seq to compare against.
    private var lastHelloHeadSeq: Int64?
    private var ephemeralContinuations: [UUID: (convoID: String, continuation: AsyncStream<EphemeralUpdate>.Continuation)] = [:]
    private var activityContinuations: [UUID: (convoID: String, continuation: AsyncStream<ActivityUpdate>.Continuation)] = [:]
    private var historyResetContinuations: [UUID: (convoID: String, continuation: AsyncStream<Void>.Continuation)] = [:]
    private var toolStreamContinuations: [UUID: (convoID: String, continuation: AsyncStream<ToolStreamUpdate>.Continuation)] = [:]
    private var sessionStatusContinuations: [UUID: (convoID: String, continuation: AsyncStream<SessionStatusUpdate>.Continuation)] = [:]
    /// Merged session-status per convo, so a subscriber that registers
    /// after a frame already arrived (e.g. `viewing` replay landed in the
    /// gap before `sessionStatus(convoID:)`'s registration task ran) still
    /// gets a populated header immediately instead of waiting for the next
    /// turn-end frame. Frames use absent-means-unchanged semantics, so the
    /// cache merges each incoming frame over the held one (a part replaces
    /// only when present) rather than storing the last frame verbatim —
    /// a partial frame must not erase parts an earlier frame carried.
    private var lastSessionStatus: [String: SessionStatusUpdate] = [:]
    private var newConvoContinuations: [UUID: AsyncStream<NewConversation>.Continuation] = [:]
    /// Live-born top-level convos whose auto-open verdict is still waiting
    /// on their title: the first frame was neither the `convo_meta` that
    /// carries it nor a message (see `considerAutoOpen`).
    private var pendingAutoOpen: Set<String> = []
    /// Live frames waiting to be written together (`bufferLiveFrame`).
    private var liveBuffer: [JournalEvent] = []
    /// Writes `liveBuffer` once its first frame has waited `liveFlushDelay`.
    private var liveFlushTask: Task<Void, Never>?
    /// A batch write failed part-way (a timed write of `liveBuffer`, or a
    /// salvage in `applyReplayBatch`). Set before anything awaits, and
    /// checked before every write: no later frame may move the cursor past
    /// the frames that did not land. The frame loop throws it; the next
    /// socket clears it.
    private var writeFailure: (any Error)?
    /// Session starts this device asked for and has not yet seen born —
    /// the only thing that lets a live-born conversation open itself.
    private var localStartIntents: LocalStartIntents
    private var readyWaiters: [CheckedContinuation<Void, Error>] = []

    /// One in-flight agent RPC. The verbatim op is kept because `not_ready`
    /// means "nothing was forwarded — re-send the identical frame".
    private struct PendingRPC {
        let op: ClientOp
        let notReadyBackoff: Duration
        var resendsRemaining: Int
        let continuation: CheckedContinuation<RPCReply, Error>
    }
    private var rpcPending: [String: PendingRPC] = [:]

    /// Liveness-probe cadence. 60s (not the original 20s): a 20s ping is
    /// the worst case for cellular battery — the radio never reaches its
    /// idle state between wakes — and the server runs its own 20s ws-level
    /// heartbeat that terminates dead clients regardless. The client ping
    /// only exists so WE notice a black-holed socket; the path monitor
    /// covers the common cause (interface change) far faster than any ping.
    private let pingInterval: Duration
    /// How long sends may sit written to a socket, with nothing confirming
    /// them and no frame arriving, before the socket is asked to prove it
    /// is alive (`probeUnconfirmedSends`).
    private let unconfirmedSendProbeAfter: Duration
    /// When the last server frame arrived on the live socket. A frame is
    /// proof of liveness — the watchdog skips its ping (and the radio wake
    /// it costs) whenever one arrived within the last interval.
    private var lastFrameAt: ContinuousClock.Instant?
    /// Told whether each handshake's token was accepted or refused, so the
    /// owner can sign out when this device has been signed out elsewhere
    /// (see `CredentialRevocationMonitor`). Passed at init, not set later,
    /// so a rejection on the very first connect after launch is never
    /// missed.
    private let credentialSignals: (@Sendable (CredentialSignal) -> Void)?

    public init(
        api: JournalAPI, store: JournalStore, connector: any WebSocketConnecting,
        token: String, ownSender: String, search: (any SearchService)?,
        backoffBaseSeconds: Double = 1.0, pingInterval: Duration = .seconds(60),
        startIntentWindow: Duration = .seconds(60),
        sendConfirmationTimeout: Duration = .seconds(60),
        unconfirmedSendProbeAfter: Duration = .seconds(15),
        unreadMarksWriter: (any UnreadMarksWriting)? = nil,
        databasesSuspended: @escaping @Sendable () -> Bool = { false },
        credentialSignals: (@Sendable (CredentialSignal) -> Void)? = nil,
        syncScope: SyncScope = .everything,
        stats: SyncStatsRecorder? = nil,
        pathMonitorFactory: @escaping @Sendable () -> any NetworkPathMonitoring = { SystemNetworkPathMonitor() },
        activity: AppActivity = .shared,
        mediaUploader: (@Sendable (_ file: URL, _ contentType: String) async throws -> String)? = nil,
        mediaUploadRetryBase: Duration = .seconds(5)
    ) {
        if let mediaUploader {
            self.uploadMediaFile = mediaUploader
        } else {
            self.uploadMediaFile = { file, contentType in
                try await api.uploadMedia(fileAt: file, contentType: contentType, progress: nil)
            }
        }
        self.mediaUploadRetryBase = mediaUploadRetryBase
        self.activity = activity
        self.makePathMonitor = pathMonitorFactory
        self.credentialSignals = credentialSignals
        self.syncScope = syncScope
        self.stats = stats
        self.localStartIntents = LocalStartIntents(window: startIntentWindow)
        self.databasesSuspended = databasesSuspended
        self.api = api
        self.archive = ArchiveSync(store: store, writer: api)
        self.unreadMarks = UnreadMarksSync(store: store, writer: unreadMarksWriter ?? api)
        self.store = store
        self.connector = connector
        self.token = token
        self.ownSender = ownSender
        self.search = search
        self.backoffBaseSeconds = backoffBaseSeconds
        self.pingInterval = pingInterval
        self.sendConfirmationTimeout = sendConfirmationTimeout
        self.unconfirmedSendProbeAfter = unconfirmedSendProbeAfter
    }

    /// Hands the engine a search index it was built without.
    ///
    /// On iOS the index is only opened while protected data is available
    /// — and the app is launched locked, by push
    /// wake and background refresh. An engine built during one of those
    /// launches captured `nil` and stopped indexing for the entire life of the
    /// process, even though the index became available the moment the user
    /// unlocked. Since the engine outlives the session and nothing rebuilds
    /// it, the only way out is to attach the index once it opens.
    ///
    /// No-op once a search service is set: the index is a process-wide
    /// singleton, so a second attach would be the same object, and swapping
    /// one mid-flight would strand writes queued against the first.
    public func attachSearch(_ service: any SearchService) {
        guard search == nil else { return }
        search = service
    }

    /// Whether an index is currently attached. Lets the owner decide whether a
    /// core still needs `attachSearch(_:)` without tracking that separately.
    public var hasSearch: Bool { search != nil }

    /// Clears the local index's backfill bookkeeping. Nothing walks history
    /// into the index any more (see `SearchIndexing.swift`), so this only
    /// keeps old bookkeeping from outliving the store it described. Returns
    /// whether the delete succeeded (`true` with no index to reset).
    @discardableResult
    public func resetSearchBackfill() async -> Bool {
        guard let search else { return true }
        return (try? await search.resetBackfill()) != nil
    }

    public func attachMaintenance(_ sweeper: JournalMaintenance) {
        guard maintenance == nil else { return }
        maintenance = sweeper
    }

    /// App-target hook for the launch timeline (R7 — `LaunchTimeline` is
    /// driven only from the app targets, so this actor must not import or
    /// call it directly). Fired exactly once, on the first replay that
    /// reaches the live cursor; `setState` clears it immediately after
    /// invoking it, so a later reconnect's `.running` transition — which
    /// also happens here — never re-fires it.
    private var catchUpCompleteHandler: (@Sendable () -> Void)?

    /// M11: `core(for:)` spawns the task that calls this on an unstructured
    /// `Task`, racing the `.task` that calls `start()` — if the engine has
    /// already reached `.running` (and so already cleared/fired any
    /// previously-installed handler) by the time this lands, storing the
    /// handler here would leave it waiting for a `.running` transition that
    /// already happened and, absent a reconnect, never happens again. Fire
    /// immediately in that case instead of storing it.
    public func setCatchUpCompleteHandler(_ handler: @escaping @Sendable () -> Void) {
        if case .running = state {
            handler()
            return
        }
        catchUpCompleteHandler = handler
    }

    // MARK: Lifecycle

    public func beginSync() {
        guard runTask == nil else { return }
        stoppedByRejection = false
        attempt = 0
        runGeneration &+= 1
        let generation = runGeneration
        runTask = Task { await runLoop(generation: generation) }
        startPathMonitor()
    }

    /// Stops sync and returns once the run loop that was running has ended,
    /// so a `beginSync()` that follows never overlaps the old loop's
    /// teardown. The generation bump below makes the old loop inert from
    /// here on even while it unwinds.
    public func endSync() async {
        stoppedByRejection = false
        let stoppedTask = runTask
        let stoppedGeneration = runGeneration
        runGeneration &+= 1
        runTask?.cancel()
        runTask = nil
        pathMonitor?.cancel()
        pathMonitor = nil
        lastPathSignature = nil
        pathSatisfied = true
        pathChangeReconnect = false
        pathDebounceTask?.cancel()
        pathDebounceTask = nil
        failReadyWaiters(JournalSyncError.offline)
        failAllRPC(RPCRequestError.offline)
        // Drop the status replay cache with the connection: values cached
        // here are only as fresh as the live stream, and a future
        // beginSync()'s `viewing` replay repopulates it.
        lastSessionStatus.removeAll()
        liveConnection?.close()
        liveConnection = nil
        backoffSleeper?.cancel()
        suspensionParker?.cancel()
        refreshSummariesTask?.cancel()
        refreshSummariesTask = nil
        mediaUploadRetry?.cancel()
        mediaUploadRetry = nil
        flushRetry?.cancel()
        flushRetry = nil
        // Don't clobber a terminal offline reason (e.g. auth revocation) that
        // was already set before endSync() was called.
        if case .offline = state {} else {
            setState(.offline(reason: nil))
        }
        if !handshakingGenerations.contains(stoppedGeneration) { await stoppedTask?.value }
    }

    private func isCurrent(_ generation: Int) -> Bool { generation == runGeneration }

    /// `setState` for the run loop: a stopped loop's late transitions are
    /// dropped.
    private func setState(_ new: SyncConnectionState, generation: Int) {
        guard isCurrent(generation) else { return }
        setState(new)
    }

    public var isRunning: Bool { runTask != nil }

    /// True when the socket is up AND caught up (`.running`). Read by the
    /// iOS background-refresh path to decide whether the post-catch-up
    /// settle sleep is owed at all.
    public var isConnectedAndCaughtUp: Bool {
        if case .running = state { return true }
        return false
    }

    /// How many journal events this engine has written since it started.
    /// A background wake compares it before and after to tell iOS whether
    /// it brought news: on "For you only" the cursor also moves for events
    /// the socket never carried, so the cursor cannot say.
    public private(set) var appliedEventCount = 0

    public func waitUntilReady() async throws {
        if case .running = state { return }
        guard runTask != nil else { throw JournalSyncError.offline }
        try await withCheckedThrowingContinuation { continuation in
            readyWaiters.append(continuation)
        }
    }

    /// Replaces this device's token (an unlock of a locked account gave it
    /// a new one) and starts over on a new socket with it: the old socket,
    /// and every request waiting on it, belong to the old token.
    public func replaceToken(_ newToken: String) {
        token = newToken
        failAllRPC(RPCRequestError.offline)
        if stoppedByRejection {
            // The old token was refused while the unlock's answer was on
            // its way: sync stopped, and starts again with the new one.
            beginSync()
            return
        }
        if let connection = liveConnection {
            pathChangeReconnect = true
            setState(.connecting)
            connection.close()
        }
        nudge()
    }

    public func nudge() {
        backoffSleeper?.cancel()
        // A parked loop re-checks suspension and parks again if it still
        // holds, so waking it here is always safe.
        suspensionParker?.cancel()
    }

    /// Replaces the socket if it can't prove it is alive.
    ///
    /// iOS can suspend the process with the socket open, and the network may
    /// drop it meanwhile without either end hearing. On resuming, the engine
    /// still reads `.running`, and nothing would notice until the watchdog's
    /// next pings, a minute or more later: the app sits showing old data with
    /// no sign of it. So when the app regains the CPU (a return to the
    /// foreground, a background wake) it asks here. A frame in the last few
    /// seconds is proof enough; otherwise one short ping decides.
    ///
    /// Leaves the state at `.connecting` when it replaces the socket, so a
    /// caller waiting for `.running` waits for the new one's catch-up.
    public func verifyConnection(timeout: Duration = .seconds(3), frameProofWindow: Duration = .seconds(5)) async {
        guard let connection = liveConnection else { return }
        if let last = lastFrameAt, ContinuousClock.now - last < frameProofWindow { return }
        do {
            try await connection.ping(timeout: timeout)
        } catch {
            // Only the socket that was probed: a reconnect may have replaced
            // it during the wait. `lastFrameAt` belongs to the current socket,
            // so a frame during the wait also counts as proof.
            guard let current = liveConnection, current.id == connection.id else { return }
            if let last = lastFrameAt, ContinuousClock.now - last < frameProofWindow { return }
            Self.logger.info("socket failed its liveness check; reconnecting")
            pathChangeReconnect = true
            setState(.connecting)
            current.close()
        }
    }

    /// Test hook: how often the catch-up timer ticks, and the gap between
    /// ticks it takes for a freeze.
    func setCatchUpTimer(tick: Duration, freezeLimit: Duration) {
        catchUpTick = tick
        catchUpFreezeLimit = freezeLimit
    }

    /// Host hook: the databases were resumed. Wakes a reconnect loop parked
    /// by `parkWhileDatabasesSuspended`.
    public func databasesResumed() {
        suspensionParker?.cancel()
    }

    /// Holds the reconnect loop while the databases are suspended.
    ///
    /// Without this, suspension turned the loop into a reconnect storm: every
    /// connect resets `attempt`, the first replayed frame's write is refused
    /// (`SQLITE_ABORT`), the loop tears down, backs off ~1 s and reconnects —
    /// a WebSocket handshake, a replay and a round of App Group WAL reads
    /// (cursor, cold-start check) every second, for as long as the app stays
    /// backgrounded with a suspension in force (e.g. recording a voice note).
    /// Those reads are exactly what must not be in flight when iOS suspends
    /// the process (`0xdead10cc`). Parked, the loop touches neither the
    /// network nor the store until the host resumes the databases.
    private func parkWhileDatabasesSuspended() async {
        while !Task.isCancelled, databasesSuspended() {
            let parker = Task { _ = try? await Task.sleep(for: Self.suspensionParkRecheck) }
            suspensionParker = parker
            await parker.value
            suspensionParker = nil
        }
    }

    /// Reconnect promptly when the network path changes instead of waiting
    /// on the 2×20s ping watchdog. A socket that survived sleep/wake or a
    /// Wi-Fi↔Ethernet hop is bound to the old path and almost always dead
    /// but doesn't error until written to — the classic "Mac wakes up,
    /// chat list sits stale" failure. Closing it (with `pathChangeReconnect`
    /// set) routes the run loop straight back to `.connecting`, skipping
    /// the offline banner and the backoff sleep.
    private func startPathMonitor() {
        guard pathMonitor == nil else { return }
        let monitor = makePathMonitor()
        pathMonitorEpoch &+= 1
        let epoch = pathMonitorEpoch
        monitor.start { [weak self] satisfied, signature in
            Task { await self?.handlePathUpdate(satisfied: satisfied, signature: signature, epoch: epoch) }
        }
        pathMonitor = monitor
    }

    /// True while the engine is not connected and the network path is down:
    /// nothing it does can succeed until the path returns, and the monitor
    /// then wakes it (`nudge()` below), so a host may stop holding the
    /// process awake for it. Never true while running or after `endSync()`.
    public var isWaitingForNetwork: Bool { !pathSatisfied && !isConnectedAndCaughtUp }

    func handlePathUpdate(satisfied: Bool, signature: String, epoch: Int) {
        // A callback that was in flight when its monitor was cancelled (and
        // maybe replaced by a restart's) says nothing about this run.
        guard pathMonitor != nil, epoch == pathMonitorEpoch else { return }
        pathSatisfied = satisfied
        let previous = lastPathSignature
        lastPathSignature = signature
        // First callback reports the current path (not a change), and
        // repeated callbacks with an identical signature are noise —
        // reacting to either would tear down a healthy connection.
        guard let previous, signature != previous else { return }
        guard satisfied else { return } // loss surfaces via the run loop itself
        guard liveConnection != nil else {
            nudge() // mid-backoff: retry now on the fresh path
            return
        }
        // Debounce (trailing edge): rebind once the burst settles, not once
        // per callback. Each new change restarts the wait.
        pathDebounceTask?.cancel()
        pathDebounceTask = Task {
            try? await Task.sleep(for: Self.pathDebounce)
            guard !Task.isCancelled else { return }
            self.performPathRebind()
        }
    }

    private func performPathRebind() {
        guard liveConnection != nil else { return }
        let now = ContinuousClock.now
        if let last = lastPathRebind, now - last < Self.pathRebindCooldown {
            // Still flapping. Don't force another handshake — if the socket
            // really died with the old path, the watchdog ping or the next
            // write notices and the normal backoff paces the reconnects.
            return
        }
        lastPathRebind = now
        pathChangeReconnect = true
        liveConnection?.close()
    }

    // MARK: Public surface

    /// Mark as Read from a list: a `read_marker` up to each conversation's
    /// newest event, the same op opening a chat sends, after which the
    /// journal also clears any unread mark. Sent even when the newest event
    /// is already read, since a marked conversation's count comes only from
    /// its mark. Each conversation sent drops its local mark at once
    /// (`UnreadMarksSync.noteRead`). A conversation with no event yet has
    /// no seq to send: its mark is taken off with `POST /unread-marks`
    /// instead.
    ///
    /// With no socket, or one that fails the write, nothing is lost: the
    /// conversations still read as read at once, and their markers are kept
    /// and sent when the next socket has caught up (`replayQueuedReads`).
    public func markRead(_ convoIDs: [String]) async throws {
        // A Mark as Unread chosen while the markers go out stands, and is
        // sent once the journal has them.
        let read = await unreadMarks.readStarting(convoIDs)
        var sent: [String: Int64] = [:]
        var queued: [String: Int64] = [:]
        var empty: [String] = []
        var failure: Error?
        for id in convoIDs {
            let upTo: Int64
            do {
                let lastSeq = try store.conversation(id: id)?.lastSeq ?? 0
                upTo = max(try store.maxSeq(convoID: id) ?? 0, lastSeq)
            } catch {
                failure = error
                break
            }
            guard upTo > 0 else {
                empty.append(id)
                continue
            }
            // Once one marker could not go out, the rest wait with it.
            guard queued.isEmpty else {
                queued[id] = upTo
                continue
            }
            do {
                try await sendOp(.readMarker(convoID: id, upToSeq: upTo))
                sent[id] = upTo
            } catch {
                queued[id] = upTo
            }
        }
        await unreadMarks.noteRead(Array(sent.keys), upTo: sent, since: read)
        await unreadMarks.queueRead(queued, since: read)
        // No event to mark read up to: take the mark off directly.
        await unreadMarks.clearWithoutMarker(empty, since: read)
        let marks = unreadMarks
        if sent.isEmpty {
            await marks.readSettled(read)
        } else {
            // In the background, so the caller is not held up: anything
            // chosen for these conversations until the journal has the
            // markers waits for them, also a choice made after this returns.
            Task {
                await self.awaitSentOps()
                await marks.readSettled(read)
            }
        }
        if let failure { throw failure }
    }

    /// Whether anything written to the current socket is still waiting for
    /// its confirmation: a queued message whose journal frame has not come,
    /// or a media send whose frame has not.
    private func hasUnconfirmedSends() -> Bool {
        if !mediaSendsThisConnection.isEmpty { return true }
        guard !sentOnThisConnection.isEmpty else { return false }
        let queued = (try? store.outboxPending()) ?? []
        return queued.contains { sentOnThisConnection.contains($0.localID) }
    }

    /// Notices a socket that takes sends and answers nothing.
    ///
    /// On Wi-Fi that needs a sign-in page, or that has lost its way out,
    /// the path still reads as satisfied and the socket as open: writes
    /// succeed and nothing comes back. The watchdog would find out within
    /// a minute or two; a person who has just sent a message should not
    /// wait that long. So when sends have been unconfirmed for
    /// `unconfirmedSendProbeAfter` with no frame arriving either, one ping
    /// decides: answered, the journal is only slow and the sends keep
    /// waiting; unanswered, the socket is closed and the reconnect loop
    /// starts a new one, which sends them again (the journal drops a send
    /// it already has).
    private func probeUnconfirmedSends(on connection: JournalConnection) async {
        let window = unconfirmedSendProbeAfter
        var waitingSince: ContinuousClock.Instant?
        while !Task.isCancelled {
            try? await Task.sleep(for: window / 5)
            guard !Task.isCancelled, liveConnection?.id == connection.id else { return }
            guard hasUnconfirmedSends() else {
                waitingSince = nil
                continue
            }
            let now = ContinuousClock.now
            guard let since = waitingSince else {
                waitingSince = now
                continue
            }
            guard now - since >= window else { continue }
            // A frame in the window is proof enough that the socket lives.
            if let last = lastFrameAt, now - last < window { continue }
            do {
                try await connection.ping(timeout: Self.unconfirmedSendPingTimeout)
                // Alive: ask again only after another quiet window.
                waitingSince = ContinuousClock.now
            } catch {
                guard !Task.isCancelled, let current = liveConnection, current.id == connection.id else { return }
                // A frame during the ping's wait also counts.
                if let last = lastFrameAt, ContinuousClock.now - last < window {
                    waitingSince = ContinuousClock.now
                    continue
                }
                Self.logger.info("sends unconfirmed and the socket answers no ping; reconnecting")
                pathChangeReconnect = true
                setState(.connecting)
                current.close()
                return
            }
        }
    }

    /// Sends the `read_marker`s of reads made with no connection
    /// (`UnreadMarksSync.queueRead`), once this socket has caught up. By
    /// then the mirror knows what other devices read meanwhile: a marker
    /// they have passed is dropped unsent, since the journal counts unread
    /// from the last marker it gets and an older one would bring read
    /// messages back. A marker stays queued until a ping shows the journal
    /// has handled it, so a socket that dies under it only means it is
    /// sent again.
    private func replayQueuedReads() async {
        guard !replayingQueuedReads else {
            // A pass is out on an earlier socket: it goes round again on
            // this one once it is done.
            replayQueuedReadsAgain = true
            return
        }
        replayingQueuedReads = true
        defer { replayingQueuedReads = false }
        repeat {
            replayQueuedReadsAgain = false
            await replayQueuedReadsOnce()
        } while replayQueuedReadsAgain
    }

    private func replayQueuedReadsOnce() async {
        // The whole pass belongs to this socket. One that replaces it meanwhile
        // may still be catching up on what other devices read, and starts a
        // pass of its own when it has.
        guard case .running = state, let connection = liveConnection else { return }
        let all = await unreadMarks.queuedReadMarkers()
        guard !all.isEmpty else { return }
        let unproven = await readsStillUnproven(all)
        let before = all.filter { !unproven.contains($0.key) }
        guard !before.isEmpty, liveConnection?.id == connection.id else { return }
        let read = await unreadMarks.readStarting(Array(before.keys))
        // Read again now that the read is announced: a Mark as Unread made
        // in between took its marker out of the queue, and sending the
        // marker anyway would undo that mark. One made from here on waits
        // for `readSettled`.
        let queued = await unreadMarks.queuedReadMarkers().filter { before[$0.key] != nil }
        var sent: [String: Int64] = [:]
        var passed: [String: Int64] = [:]
        for (id, upTo) in queued.sorted(by: { $0.key < $1.key }) {
            let known = (try? store.conversation(id: id))?.readUpToSeq ?? 0
            if known > upTo {
                passed[id] = upTo
                continue
            }
            // Read further since, and that marker went out before the row
            // moved on. This one waits: dropped once the row has.
            if let newer = readMarkersThisConnection[id], newer > upTo { continue }
            do {
                try await connection.send(.readMarker(convoID: id, upToSeq: upTo))
                sent[id] = upTo
            } catch {
                break
            }
        }
        await unreadMarks.queuedReadMarkersHandled(passed)
        if !sent.isEmpty {
            do {
                try await connection.ping(timeout: Self.watchdogPingTimeout)
                await unreadMarks.queuedReadMarkersHandled(sent)
            } catch {
                Self.logger.info("queued reads not confirmed on this socket; kept for the next")
            }
        }
        await unreadMarks.readSettled(read)
    }

    /// The furthest `read_marker` `sendOp` wrote to the current socket, per
    /// conversation. The row's own read position moves only after the write.
    private var readMarkersThisConnection: [String: Int64] = [:]

    /// The queued reads that can't be sent on this pass. A rebuilt mirror no
    /// longer knows how far those chats were read elsewhere
    /// (`JournalStore.unprovenReads`), so the journal's history is asked
    /// first. Where it can't be, the read stays queued for the next socket.
    private func readsStillUnproven(_ queued: [String: Int64]) async -> Set<String> {
        guard var unproven = try? store.unprovenReads() else { return Set(queued.keys) }
        let epoch = storeEpoch
        for convoID in unproven.sorted() {
            if let upTo = queued[convoID] {
                // Put back before the journal is asked, not after: a read
                // another device makes meanwhile moves the row on from here.
                guard (try? store.setReadPosition(convoID: convoID, upTo: upTo)) != nil,
                      let furthest = await furthestRead(convoID: convoID, after: upTo),
                      epoch == storeEpoch,
                      (try? store.advanceReadPosition(convoID: convoID, to: furthest)) != nil else { return unproven }
            }
            unproven.remove(convoID)
            guard (try? store.setUnprovenReads(unproven)) != nil else { return unproven.union([convoID]) }
        }
        return unproven
    }

    /// The furthest `read_marker` the journal has for `convoID`, 0 when none
    /// comes after `upTo`; nil when it could not be asked. More messages
    /// after `upTo` than `conversationMaxPages` holds count as read further:
    /// the chat keeps the journal's own unread count, which is better than
    /// bringing back messages another device has read.
    private func furthestRead(convoID: String, after upTo: Int64) async -> Int64? {
        var before: Int64?
        var furthest: Int64 = 0
        for _ in 0..<Self.conversationMaxPages {
            guard let page = try? await api.messages(convoID: convoID, beforeSeq: before,
                                                     limit: Self.conversationPageSize) else { return nil }
            for event in page where event.type == JournalEventType.readMarker {
                furthest = max(furthest, (event.payload["up_to_seq"] as? NSNumber)?.int64Value ?? 0)
            }
            guard furthest <= upTo, let oldest = page.first, page.count >= Self.conversationPageSize,
                  oldest.seq > upTo else { return furthest }
            before = oldest.seq
        }
        return .max
    }

    /// Returns once the journal has handled what this socket sent so far:
    /// one ping round-trip, whose pong the journal sends only after the
    /// frames before it. No time limit, since a stalled journal may still
    /// store them: it also returns when the ping fails or the connection
    /// closes (a drop, or the watchdog replacing a dead socket), or at once
    /// with no socket.
    public func awaitSentOps() async {
        guard let connection = liveConnection else { return }
        await connection.awaitPong()
    }

    public func sendOp(_ op: ClientOp) async throws {
        guard let connection = liveConnection else { throw JournalSyncError.offline }
        // Before the write: `replayQueuedReads` can run while it is out.
        if case let .readMarker(convoID, upToSeq) = op {
            readMarkersThisConnection[convoID] = max(readMarkersThisConnection[convoID] ?? 0, upToSeq)
        }
        try await connection.send(op)
        // A media send occupies a rejection-FIFO slot like any other
        // `op:"send"` — see `mediaSendsThisConnection`.
        if case let .sendMedia(_, _, blobRef, _, _, _, _, _, _, localID) = op {
            mediaSendsThisConnection[localID] = blobRef
            sendOrderThisConnection.append(localID)
        }
    }

    // MARK: Offline outbox

    /// Rows already written to the CURRENT socket. A row stays in the
    /// outbox until its journal frame confirms delivery, so without this
    /// set every extra flush pass on the same connection would resend it.
    /// Cleared on each new connection: the server's idem key (folded from
    /// `local_id`) dedups the once-per-connection resend of anything that
    /// actually landed but wasn't confirmed before the socket died.
    private var sentOnThisConnection: Set<String> = []
    /// FIFO of the same localIDs, in write order. A server rejection frame
    /// (`op:'error', ref:'send'`) names only the op, not the row — but the
    /// socket is processed in order on both ends, so the rejection belongs
    /// to the oldest write that hasn't been confirmed or failed yet.
    private var sendOrderThisConnection: [String] = []
    /// Media sends in flight on the current socket, `localID → blobRef`.
    /// `sendMedia` goes over the wire as `op:"send"` too, so a rejected
    /// media op consumes a FIFO slot exactly like a text send — without a
    /// slot of its own it would fail an innocent queued TEXT row instead
    /// ("media rejection misattributed", ported from matron-android #14).
    /// There is no durable outbox row for media, so a media slot absorbs
    /// its own rejection, and delivery retires it when the own-sender
    /// file/image journal frame echoes the blobRef back
    /// (`confirmMediaSend`) — a delivered media slot left in the FIFO
    /// would swallow the NEXT text rejection.
    private var mediaSendsThisConnection: [String: String] = [:]
    /// Single-flight latch for `flushOutbox()`.
    private var flushingOutbox = false
    /// Set when a flush is requested while one is running: the running
    /// flush re-drains before releasing the latch, so a row enqueued after
    /// the in-flight flush's last outbox read can't strand until the next
    /// reconnect (bugbot "Concurrent flush task dropped").
    private var flushRequestedWhileBusy = false
    /// How long a row written to a live socket may go without its journal
    /// frame before it stops being treated as in flight. The frame normally
    /// comes back within milliseconds.
    private let sendConfirmationTimeout: Duration
    /// The current confirmation wait for each row written to this socket. A
    /// wait whose token has been replaced (a retry) or dropped (a new
    /// connection) has nothing left to decide.
    private var confirmationWaits: [String: UUID] = [:]

    /// Queue-and-flush text send — the offline-tolerant replacement for
    /// `sendOp(.send(...))`. The message is durably enqueued first (it
    /// survives relaunch and renders as a queued/sending echo via
    /// `JournalStore.outboxStream`), then flushed immediately when a
    /// connection is live. Never throws for being offline; only a store
    /// write failure (disk) escapes, so the composer can keep the text.
    public func sendMessage(convoID: String, body: String, localID: String) throws {
        try store.outboxInsert(localID: localID, convoID: convoID, body: body)
        // A `/start` typed here asks the box that owns this conversation
        // for a session: the one conversation allowed to open itself.
        if LocalStartIntents.isStartCommand(body) {
            localStartIntents.note(agentDeviceID: startAskBox(convoID: convoID), localID: localID)
        }
        if liveConnection != nil {
            Task { await self.flushOutbox() }
        } else {
            announceQueuedWithoutConnection()
        }
    }

    /// Fires each time a row is queued (a new send, or a retry) while no
    /// connection is live, so a host that closes the socket when idle can
    /// open it again to deliver the row. Nothing is sent for a row queued
    /// with a live connection: the engine flushes that itself. A host that
    /// has not asked is not affected.
    public nonisolated func queuedWithoutConnectionStream() -> AsyncStream<Void> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let id = UUID()
            Task { await self.registerQueuedWithoutConnection(id: id, continuation: continuation) }
            continuation.onTermination = { _ in
                Task { await self.unregisterQueuedWithoutConnection(id: id) }
            }
        }
    }

    private var queuedWithoutConnectionContinuations: [UUID: AsyncStream<Void>.Continuation] = [:]

    /// Observers currently registered on `queuedWithoutConnectionStream()`.
    var queuedWithoutConnectionObserverCount: Int { queuedWithoutConnectionContinuations.count }

    private func registerQueuedWithoutConnection(id: UUID, continuation: AsyncStream<Void>.Continuation) {
        queuedWithoutConnectionContinuations[id] = continuation
    }

    private func unregisterQueuedWithoutConnection(id: UUID) {
        queuedWithoutConnectionContinuations.removeValue(forKey: id)
    }

    private func announceQueuedWithoutConnection() {
        for continuation in queuedWithoutConnectionContinuations.values { continuation.yield() }
    }

    /// The box a `/start` sent in `convoID` asks: the one that owns it.
    private func startAskBox(convoID: String) -> Int64? {
        (try? store.conversation(id: convoID))?.agentDeviceID
    }

    /// A queued `/start` that will not reach its box (rejected by the
    /// server, or discarded by the user) is no longer an ask: without this
    /// the next session born on that box, whoever started it, would open.
    private func withdrawStartAsk(for row: OutboxRecord) {
        guard LocalStartIntents.isStartCommand(row.body) else { return }
        localStartIntents.drop(localID: row.localID)
    }

    /// Tap-to-retry for a failed (or stuck-queued) outbox row: requeues it,
    /// clears its sent-marker so it's eligible on this connection again,
    /// and kicks a flush — or, when offline, cancels any backoff sleep so
    /// the reconnect (and its connect-flush) happens now.
    public func retryOutboxItem(localID: String) {
        if ((try? store.mediaOutboxRow(localID: localID)) ?? nil) != nil {
            retryMediaOutboxItem(localID: localID)
            return
        }
        try? store.outboxRequeue(localID: localID)
        sentOnThisConnection.remove(localID)
        // Retrying a failed `/start` asks again.
        if let row = (try? store.outboxRow(localID: localID)) ?? nil, LocalStartIntents.isStartCommand(row.body) {
            localStartIntents.note(agentDeviceID: startAskBox(convoID: row.convoID), localID: localID)
        }
        if liveConnection != nil {
            Task { await self.flushOutbox() }
        } else {
            announceQueuedWithoutConnection()
            nudge()
        }
    }

    /// Removes an unsent message the user chose to discard.
    public func discardOutboxItem(localID: String) {
        if let row = (try? store.outboxRow(localID: localID)) ?? nil { withdrawStartAsk(for: row) }
        try? store.outboxDelete(localID: localID)
        // A queued attachment's row, and its file, when that is what it is,
        // with the attachments sent in the same message.
        let message = mediaMessage(localID)
        try? store.mediaOutboxDelete(localID: localID)
        forgetSent(message)
        // What waited behind it in its conversation can go now.
        if liveConnection != nil { Task { await self.flushOutbox() } }
    }

    /// The queued attachment and the ones sent with it as one message;
    /// just the id itself when it is not a queued attachment.
    private func mediaMessage(_ localID: String) -> [String] {
        let ids = (try? store.mediaOutboxMessageIDs(localID: localID)) ?? []
        return ids.isEmpty ? [localID] : ids
    }

    /// Clears what this connection remembers of writes that no longer
    /// stand: the rows are free to be written again, and an earlier wait
    /// for their confirmation can't fail a later attempt.
    private func forgetSent(_ localIDs: [String]) {
        for localID in localIDs {
            sentOnThisConnection.remove(localID)
            confirmationWaits[localID] = nil
        }
    }

    /// A post-hello `{op:'error', ref:'send'}` frame: the server REJECTED a
    /// send op (validation), so retrying it unchanged can never succeed —
    /// flip the row to `.failed` (surfacing "Not delivered — tap to retry")
    /// instead of leaving it silently re-flushing on every reconnect
    /// forever (bugbot "Send rejections never mark rows failed"). The frame
    /// carries no row id; FIFO ordering picks the victim (see
    /// `sendOrderThisConnection`). Exactly ONE slot is consumed per error
    /// frame, dispatched on what the slot actually is:
    ///   - a media slot absorbs the rejection (no durable row to fail);
    ///   - a deleted row means that write was already confirmed — its slot
    ///     is stale, skip to the next;
    ///   - an already-failed row means this is the rejection of a
    ///     DUPLICATE write of the same row (a same-connection retry puts
    ///     two writes in flight, one FIFO slot each) — absorb it, or it
    ///     would fall through and fail the next innocent in-flight send;
    ///   - a queued row is the victim: mark it failed.
    private func handleSendRejected(code: String, detail: String?) {
        while !sendOrderThisConnection.isEmpty {
            let localID = sendOrderThisConnection.removeFirst()
            let wasMedia = mediaSendsThisConnection.removeValue(forKey: localID) != nil
            // A queued attachment has a row to fail, like a text send. A row
            // that has already failed is the rejection of a second write of
            // it (a retry on this connection): absorbed, as for text.
            if let media = (try? store.mediaOutboxRow(localID: localID)) ?? nil {
                Self.logger.warning("server rejected queued media send \(localID, privacy: .public): \(code, privacy: .public) \(detail ?? "", privacy: .public)")
                if media.state == .queued {
                    // The attachments sent with it fail too. The ones already
                    // written keep their slots: each still gets its own frame
                    // or rejection.
                    try? store.mediaOutboxMarkFailed(localID: localID, error: detail ?? code)
                    forgetSent(mediaMessage(localID))
                    // What waited behind it in its conversation can go now.
                    Task { await self.flushOutbox() }
                }
                return
            }
            if wasMedia {
                Self.logger.warning("server rejected media send \(localID, privacy: .public): \(code, privacy: .public) \(detail ?? "", privacy: .public)")
                return
            }
            guard let row = (try? store.outboxRow(localID: localID)) ?? nil else {
                continue // confirmed-deleted (or discarded): this write succeeded
            }
            if row.state == .failed {
                Self.logger.warning("server rejected duplicate write of failed send \(localID, privacy: .public): \(code, privacy: .public)")
                return
            }
            Self.logger.warning("server rejected send \(localID, privacy: .public): \(code, privacy: .public) \(detail ?? "", privacy: .public)")
            try? store.outboxMarkFailed(localID: localID, error: detail ?? code)
            sentOnThisConnection.remove(localID)
            withdrawStartAsk(for: row)
            return
        }
    }

    /// The own-sender file/image journal frame carrying `blobRef` landed:
    /// that media send was delivered, so retire its rejection-FIFO slot.
    /// In-order socket delivery makes this sound — a confirmation for a
    /// media send can only arrive after every rejection that precedes it.
    private func confirmMediaSend(blobRef: String) {
        guard let localID = sendOrderThisConnection.first(where: { mediaSendsThisConnection[$0] == blobRef })
        else { return }
        if let index = sendOrderThisConnection.firstIndex(of: localID) {
            sendOrderThisConnection.remove(at: index)
        }
        mediaSendsThisConnection.removeValue(forKey: localID)
    }

    /// Whether any queued sends are still awaiting delivery confirmation.
    /// The iOS host polls this from its background-task grace window so a
    /// send-then-pocket flush can finish before the process suspends.
    public var hasPendingOutbox: Bool {
        !((try? store.outboxPending())?.isEmpty ?? true)
            || !((try? store.mediaOutboxPending())?.isEmpty ?? true)
    }

    /// Sends every queued outbox row not yet written to the current
    /// connection, oldest first. Stops on the first transport failure —
    /// the rows stay queued and the next connection's flush retries them.
    /// `outboxMarkAttempt` runs BEFORE the write: delivery-confirmation
    /// deletes only attempted rows, and marking after a successful write
    /// would race the journal frame (a frame applied before the mark
    /// would skip the delete, and the dedup'd resend gets no fresh frame,
    /// so the row would never clear).
    private func flushOutbox() async {
        guard !flushingOutbox else {
            // A flush is mid-flight and may already have taken its last
            // outbox read; flag it to re-drain so the row that prompted
            // this call can't be skipped until the next reconnect.
            flushRequestedWhileBusy = true
            return
        }
        flushingOutbox = true
        defer { flushingOutbox = false }
        repeat {
            flushRequestedWhileBusy = false
            await drainOutbox()
        } while flushRequestedWhileBusy
    }

    /// One drain pass: sends every eligible queued row FIFO, stopping on
    /// the first transport failure (rows stay queued for the next
    /// connection's flush). Text and uploaded attachments go in the order
    /// they were queued (`nextQueuedSend`).
    private func drainOutbox() async {
        while let connection = liveConnection {
            guard let next = nextQueuedSend() else { return }
            switch next {
            case .text(let row):
                do {
                    try store.outboxMarkAttempt(localID: row.localID)
                } catch {
                    // A send whose attempt mark didn't persist can never be
                    // confirmed (delivery-delete and echo suppression both
                    // require attempts > 0) — sending it anyway would leave a
                    // permanent ghost "queued" echo beside the delivered
                    // message. Stop the drain; the row stays queued for a
                    // flush whose mark does persist.
                    Self.logger.warning("outbox flush stopped — markAttempt write failed for \(row.localID, privacy: .public): \(error.localizedDescription, privacy: .public)")
                    return
                }
                do {
                    try await connection.send(.send(convoID: row.convoID, body: row.body,
                                                    localID: row.localID))
                    sentOnThisConnection.insert(row.localID)
                    sendOrderThisConnection.append(row.localID)
                    awaitConfirmation(of: row.localID, on: connection)
                } catch {
                    Self.logger.warning("outbox flush stopped — socket write failed: \(error.localizedDescription, privacy: .public)")
                    return
                }
            case .media(let row, let blobRef):
                // Marked before the write, for the same reason as text:
                // only an attempted row is confirmed by its journal frame.
                do {
                    try store.mediaOutboxMarkAttempt(localID: row.localID)
                } catch {
                    Self.logger.warning("outbox flush stopped — markAttempt write failed for media \(row.localID, privacy: .public): \(error.localizedDescription, privacy: .public)")
                    return
                }
                do {
                    try await connection.send(.sendMedia(
                        convoID: row.convoID, type: row.type, blobRef: blobRef, name: row.name,
                        contentType: row.contentType, size: row.size, caption: row.caption,
                        batch: row.batch, asFile: row.asFile, localID: row.localID))
                    sentOnThisConnection.insert(row.localID)
                    // Its rejection-FIFO slot, as for any media send.
                    mediaSendsThisConnection[row.localID] = blobRef
                    sendOrderThisConnection.append(row.localID)
                    awaitConfirmation(of: row.localID, on: connection)
                } catch {
                    Self.logger.warning("outbox flush stopped — socket write of media failed: \(error.localizedDescription, privacy: .public)")
                    return
                }
            }
        }
    }

    // MARK: Offline media outbox

    private enum QueuedSend {
        case text(OutboxRecord)
        case media(MediaOutboxRecord, blobRef: String)
    }

    /// The oldest queued row, text or attachment, not yet written to this
    /// connection. An attachment still waiting for its upload holds back
    /// everything queued after it in the same conversation, so a message
    /// typed after a voice note never arrives ahead of it; other
    /// conversations are not held. A failed row holds nothing.
    private func nextQueuedSend() -> QueuedSend? {
        // A queue that cannot be read is not an empty one: with only half
        // the picture a later message could go out ahead of an earlier
        // one. Nothing is sent this pass; a flush soon after reads again.
        guard let texts = try? store.outboxPending(), let media = try? store.mediaOutboxPending() else {
            scheduleFlushRetry()
            return nil
        }
        var text = texts[...]
        var attachment = media[...]
        var held: Set<String> = []
        // Attachments sent together go together: none is written until
        // every one of them has uploaded.
        let uploading = Set(media.filter { $0.blobRef == nil }.map(\.message))
        while true {
            let takesAttachment: Bool
            if let nextAttachment = attachment.first {
                if let nextText = text.first {
                    takesAttachment = nextAttachment.createdAt <= nextText.createdAt
                } else {
                    takesAttachment = true
                }
            } else if text.first != nil {
                takesAttachment = false
            } else {
                return nil
            }
            if takesAttachment {
                let row = attachment.removeFirst()
                if sentOnThisConnection.contains(row.localID) || held.contains(row.convoID) { continue }
                guard let blobRef = row.blobRef, !uploading.contains(row.message) else {
                    held.insert(row.convoID)
                    continue
                }
                return .media(row, blobRef: blobRef)
            } else {
                let row = text.removeFirst()
                if sentOnThisConnection.contains(row.localID) || held.contains(row.convoID) { continue }
                return .text(row)
            }
        }
    }

    private var flushRetry: Task<Void, Never>?

    /// One more flush, shortly: the queue could not be read, and nothing
    /// else is coming to ask for it.
    private func scheduleFlushRetry() {
        guard flushRetry == nil else { return }
        let delay = mediaUploadRetryBase
        flushRetry = Task { [weak self] in
            try? await Task.sleep(for: delay)
            await self?.retryFlush()
        }
    }

    private func retryFlush() async {
        // Called off by `endSync()`, which has let go of this task: one
        // pending now is a later run's.
        guard !Task.isCancelled else { return }
        flushRetry = nil
        await flushOutbox()
    }

    /// Uploads a queued attachment's bytes. Injected in tests.
    private let uploadMediaFile: @Sendable (_ file: URL, _ contentType: String) async throws -> String
    /// Single-flight latch for `uploadQueuedMedia()`, and its re-run flag,
    /// as for `flushOutbox()`.
    private var uploadingMedia = false
    private var mediaUploadRequestedWhileBusy = false
    /// The wait before uploads are tried again after one failed on a live
    /// connection (a flaky link): `mediaUploadRetryBase`, doubled per
    /// failure in a row, at most a minute. A new connection starts over.
    private var mediaUploadRetry: Task<Void, Never>?
    private var mediaUploadFailures = 0
    private let mediaUploadRetryBase: Duration

    /// Queue-and-send for attachments: the media twin of `sendMessage`.
    /// The files are moved into the queue's folder and one row each is
    /// written before anything touches the network, so the message is kept
    /// across relaunches, draws as a waiting bubble, and goes out when
    /// there is a connection, in order, once (each row's id is its
    /// idempotency key on every attempt).
    ///
    /// `caption` rides on the first attachment. Several attachments are
    /// tagged as one batch unless they carry a tag already.
    ///
    /// Never throws for being offline. A file that can't be moved or a
    /// store write that fails throws, with the files the caller passed
    /// left where they were, so the caller can keep the message.
    /// Returns the rows' ids, in order.
    @discardableResult
    public func sendMedia(convoID: String, attachments: [QueuedMediaAttachment], caption: String?,
                          now: Date = Date()) throws -> [String] {
        guard !attachments.isEmpty else { return [] }
        let untagged = attachments.filter { $0.batch == nil }.count
        let freshBatchID = untagged > 1 ? UUID().uuidString : nil
        var freshIndex = 0
        var rows: [MediaOutboxRecord] = []
        var moved: [(file: String, from: URL)] = []
        func putBack() {
            for entry in moved {
                try? FileManager.default.moveItem(at: MediaOutboxFiles.url(for: entry.file), to: entry.from)
            }
        }
        do {
            for (position, attachment) in attachments.enumerated() {
                let localID = UUID().uuidString
                let file = try MediaOutboxFiles.adopt(attachment.fileURL, localID: localID)
                moved.append((file, attachment.fileURL))
                let size = (try? FileManager.default.attributesOfItem(
                    atPath: MediaOutboxFiles.url(for: file).path)[.size] as? Int) ?? 0
                var batch = attachment.batch
                if batch == nil, let freshBatchID {
                    freshIndex += 1
                    batch = AttachmentBatchTag(id: freshBatchID, index: freshIndex, total: untagged)
                }
                let trimmed = position == 0 ? caption.flatMap { $0.isEmpty ? nil : $0 } : nil
                rows.append(MediaOutboxRecord(
                    localID: localID, convoID: convoID, createdAt: 0, position: position,
                    file: file, type: attachment.type, name: attachment.name,
                    contentType: attachment.contentType, size: size, caption: trimmed,
                    batch: batch, asFile: attachment.asFile, blobRef: attachment.blobRef))
            }
            try store.mediaOutboxEnqueue(rows, now: now)
        } catch {
            putBack()
            throw error
        }
        if liveConnection != nil {
            Task { await self.uploadQueuedMedia() }
            // One that came already uploaded has nothing to wait for.
            if rows.contains(where: { $0.blobRef != nil }) { Task { await self.flushOutbox() } }
        } else {
            announceQueuedWithoutConnection()
        }
        return rows.map(\.localID)
    }

    /// Uploads every queued attachment that has no upload yet, oldest
    /// first, then lets the flush send them. One that the server refuses
    /// (too large, over quota) fails with Retry; anything else (no route,
    /// a timeout, a server error) leaves it queued and tries again later.
    private func uploadQueuedMedia() async {
        guard !uploadingMedia else {
            mediaUploadRequestedWhileBusy = true
            return
        }
        uploadingMedia = true
        defer { uploadingMedia = false }
        mediaUploadRetry?.cancel()
        mediaUploadRetry = nil
        repeat {
            mediaUploadRequestedWhileBusy = false
            await uploadQueuedMediaPass()
        } while mediaUploadRequestedWhileBusy
    }

    /// One upload at a time. One that doesn't get through holds back only
    /// its own conversation: the pass goes on to the others, and comes back
    /// to it after a wait.
    private func uploadQueuedMediaPass() async {
        var waiting: Set<String> = []
        while liveConnection != nil {
            guard let rows = try? store.mediaOutboxPending() else {
                // The queue could not be read: not the same as empty.
                scheduleMediaUploadRetry()
                return
            }
            guard let next = rows.first(where: { $0.blobRef == nil && !waiting.contains($0.convoID) }) else { break }
            do {
                let blobRef = try await uploadMediaFile(next.fileURL, next.contentType)
                // Discarded, or signed out, while it uploaded: nothing to record.
                guard let row = (try? store.mediaOutboxRow(localID: next.localID)) ?? nil,
                      row.state == .queued else { continue }
                try store.mediaOutboxSetBlobRef(localID: next.localID, blobRef: blobRef)
                mediaUploadFailures = 0
                Task { await self.flushOutbox() }
            } catch {
                let fileGone = !FileManager.default.fileExists(atPath: next.fileURL.path)
                if fileGone || Self.isRefusedUpload(error) {
                    let reason = fileGone ? "The file is no longer on this device" : error.localizedDescription
                    Self.logger.warning("queued media \(next.localID, privacy: .public) failed: \(reason, privacy: .public)")
                    do {
                        try store.mediaOutboxMarkFailed(localID: next.localID, error: reason)
                    } catch {
                        // Still queued: come back to it rather than spin on it.
                        scheduleMediaUploadRetry()
                        return
                    }
                    // It no longer holds back what was queued after it.
                    Task { await self.flushOutbox() }
                    continue
                }
                Self.logger.warning("queued media \(next.localID, privacy: .public) upload didn't get through, will retry: \(error.localizedDescription, privacy: .public)")
                waiting.insert(next.convoID)
            }
        }
        if !waiting.isEmpty { scheduleMediaUploadRetry() }
    }

    /// Whether an upload error is the server's refusal of this file, which
    /// sending again unchanged can't fix, rather than a connection that
    /// didn't carry it.
    static func isRefusedUpload(_ error: Error) -> Bool {
        guard let error = error as? JournalAPIError else { return false }
        switch error {
        case .http(let status, _):
            return (400..<500).contains(status) && status != 408 && status != 429
        case .forbidden, .notFound, .conflict, .approvalRequired, .approvalInvalid, .badCredentials:
            return true
        // A locked account says nothing about the file: it waits, and
        // uploads once the lock is cleared.
        case .transport, .rateLimited, .lockedOut, .unauthenticated, .accountLocked:
            return false
        }
    }

    private func scheduleMediaUploadRetry() {
        mediaUploadFailures += 1
        let doublings = min(mediaUploadFailures - 1, 4)
        let delay = min(mediaUploadRetryBase * (1 << doublings), .seconds(60))
        mediaUploadRetry?.cancel()
        mediaUploadRetry = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            await self?.retryMediaUpload()
        }
    }

    /// The wait is over, and this task is not the pending retry any more: the
    /// upload pass cancels that, and an upload in a cancelled task fails at
    /// once.
    private func retryMediaUpload() async {
        mediaUploadRetry = nil
        await uploadQueuedMedia()
    }

    /// The user's retry of a failed (or waiting) queued attachment.
    private func retryMediaOutboxItem(localID: String) {
        try? store.mediaOutboxRequeue(localID: localID)
        // The whole message goes again. The server drops repeats of the
        // parts it already has.
        forgetSent(mediaMessage(localID))
        mediaUploadFailures = 0
        if liveConnection != nil {
            Task {
                await self.uploadQueuedMedia()
                await self.flushOutbox()
            }
        } else {
            announceQueuedWithoutConnection()
            nudge()
        }
    }

    /// Gives up on a written row that gets no journal frame, so a send this
    /// client can't see confirmed doesn't stay on "Sending…" and re-send on
    /// every reconnect. The server dedups the resend, so no new frame comes
    /// for it either. The suspending clock doesn't count time asleep, when
    /// the socket can be dead without anyone having noticed yet.
    private func awaitConfirmation(of localID: String, on connection: JournalConnection) {
        let token = UUID()
        confirmationWaits[localID] = token
        let timeout = sendConfirmationTimeout
        Task { [weak self] in
            var keepWaiting = true
            while keepWaiting {
                try? await Task.sleep(for: timeout, clock: .suspending)
                keepWaiting = await self?.confirmationWaitElapsed(localID: localID, token: token,
                                                                  connection: connection) ?? false
            }
        }
    }

    /// Returns whether to wait another round. The row fails only on a socket
    /// that has finished catching up and still answers a ping: by then the
    /// frame isn't merely behind the backlog and the write didn't just go
    /// down a dead socket, which the next connection would re-send. A row
    /// that fails here is still deleted if its frame does turn up.
    private func confirmationWaitElapsed(localID: String, token: UUID, connection: JournalConnection) async -> Bool {
        func stillOwed() -> OutboxRecord? {
            guard confirmationWaits[localID] == token,
                  let row = (try? store.outboxRow(localID: localID)) ?? nil, row.state == .queued
            else { return nil }
            return row
        }
        // A queued attachment waits the same way; it has its own table.
        func attachmentStillOwed() -> Bool {
            guard confirmationWaits[localID] == token,
                  let row = (try? store.mediaOutboxRow(localID: localID)) ?? nil
            else { return false }
            return row.state == .queued
        }
        guard stillOwed() != nil || attachmentStillOwed() else {
            if confirmationWaits[localID] == token { confirmationWaits[localID] = nil }
            return false
        }
        switch state {
        case .running: break
        case .catchingUp: return true
        // The socket it was written to has gone, and the next one re-sends it.
        default: return false
        }
        do {
            try await connection.ping(timeout: Self.watchdogPingTimeout)
        } catch {
            return true
        }
        if attachmentStillOwed() {
            Self.logger.warning("outbox attachment \(localID, privacy: .public) unconfirmed after \(self.sendConfirmationTimeout, privacy: .public)")
            let message = mediaMessage(localID)
            try? store.mediaOutboxMarkFailed(localID: localID, error: "No delivery confirmation")
            forgetSent(message)
            for id in message { mediaSendsThisConnection[id] = nil }
            sendOrderThisConnection.removeAll { message.contains($0) }
            // What waited behind it in its conversation can go now.
            Task { await self.flushOutbox() }
            return false
        }
        guard let row = stillOwed() else { return false }
        Self.logger.warning("outbox send \(localID, privacy: .public) unconfirmed after \(self.sendConfirmationTimeout, privacy: .public), attempts=\(row.attempts, privacy: .public)")
        try? store.outboxMarkFailed(localID: localID, error: "No delivery confirmation")
        sentOnThisConnection.remove(localID)
        // Its rejection would have come ahead of the pong, so a slot left
        // here would only absorb the next send's rejection.
        sendOrderThisConnection.removeAll { $0 == localID }
        confirmationWaits[localID] = nil
        withdrawStartAsk(for: row)
        return false
    }

    /// A timeline started showing `convoID`. Sends the whole viewing set.
    public func registerViewer(_ token: UUID, convoID: String) async {
        if retiredViewerTokens.remove(token) != nil { return }
        viewers.removeAll { $0.token == token }
        viewers.append((token, convoID))
        // Its frames from now on are written as they arrive; the ones
        // already waiting for the next group are written now, so the chat
        // that just opened (an auto-open included) shows them at once.
        if liveBuffer.contains(where: { $0.convoID == convoID }) { await flushLiveBufferOffLoop() }
        await sendViewing()
        startConversationCatchUp(convoID)
        startOpenScreenFetch(convoID)
    }

    /// The conversations open on screen right now: maintenance leaves
    /// their stored history alone.
    public func viewedConversationIDs() -> Set<String> {
        Set(viewers.map(\.convoID))
    }

    /// The timeline behind `token` went away. Other viewers stay viewed.
    public func unregisterViewer(_ token: UUID) async {
        guard let leaving = viewers.first(where: { $0.token == token }) else {
            retiredViewerTokens.insert(token)
            return
        }
        viewers.removeAll { $0.token == token }
        noteConversationLeft(leaving.convoID)
        await sendViewing()
    }

    /// Whether this device's stored `session_state` for `convoID` follows
    /// the journal as it changes. On `everything` the socket carries every
    /// conversation's `session_status`. On `forYou` it carries only the
    /// Coordinator conversation's (protocol "Sync scope"); any other
    /// conversation's state is whatever the last `/snapshot` said, which
    /// may be long out of date. A chat on screen is left out too: its
    /// socket carries what changes from now on, but the state it opened
    /// with came from that same snapshot.
    public func followsSessionStateLive(convoID: String) -> Bool {
        guard syncScope == .forYou else { return true }
        if case .snapshot(let coordinator)? = lastCoordinatorSnapshot, coordinator == convoID { return true }
        return false
    }

    /// `forYou`: keeps `convoID`'s events coming to this device while
    /// `token` holds it, the way an open chat does, for a screen that needs
    /// them without showing the chat. An item thread uses it for the
    /// conversation its replies are queued in: the bridge's queued cards
    /// and their releases are ordinary events of that conversation, which
    /// a `forYou` socket carries only while it is viewed, so without this
    /// the thread could say the agent is busy but never offer Send now.
    ///
    /// Returns whether `token` now views `convoID`. It does not when the
    /// socket already carries the conversation (`everything`, or the
    /// Coordinator's on `forYou`): then nothing changes, and the caller
    /// must not `unfollowConversation` a token it was refused.
    public func followConversation(_ token: UUID, convoID: String) async -> Bool {
        guard !convoID.isEmpty, !followsSessionStateLive(convoID: convoID) else { return false }
        followTokens.insert(token)
        await registerViewer(token, convoID: convoID)
        return true
    }

    /// Lets go of a conversation `followConversation` took for `token`.
    public func unfollowConversation(_ token: UUID) async {
        followTokens.remove(token)
        await unregisterViewer(token)
    }

    // MARK: Sync scope

    /// Switches this device's sync scope and reconnects under it.
    ///
    /// To `forYou`: the mirror stays as it is, and the switch point is
    /// recorded, since every conversation is complete up to it. Back to
    /// `everything`: the mirror is missing whatever the `forYou` socket
    /// never carried, and nothing can tell which events those were, so the
    /// next connect rebuilds it from the snapshot, as after
    /// `snapshot_required`.
    public func setSyncScope(_ scope: SyncScope) {
        guard scope != syncScope else { return }
        // `everything`: the next connect sees the `forYou` marker and
        // rebuilds the mirror.
        if scope == .forYou { try? store.markForYouStart() }
        syncScope = scope
        guard let liveConnection else { return }
        // A deliberate reconnect: straight back to `.connecting`, no
        // offline banner (same path as a network-path rebind).
        pathChangeReconnect = true
        liveConnection.close()
    }

    /// Replaces the mirror with a fresh snapshot when a re-sync is owed: the
    /// journal answered `snapshot_required`, or the sync scope is back on
    /// `everything` with a mirror that was `forYou` (it lacks whatever that
    /// socket never carried). Read from the store rather than remembered
    /// for the scope switch, so one made offline, or just before the app
    /// was killed, still takes effect.
    ///
    /// The snapshot is fetched FIRST. Only once it is in hand is the old
    /// mirror dropped, in the same transaction that stores the new one
    /// (`JournalStore.replaceMirror`). A failed fetch or write throws with
    /// the old mirror untouched and still on screen; the run loop backs off
    /// and tries again, and nothing connects on the stale cursor meanwhile.
    private func rebuildMirrorIfOwed(generation: Int) async throws {
        let scopeWidened = syncScope == .everything && (try? store.forYouSince()) != nil
        guard mirrorRebuildOwed || scopeWidened else { return }
        if scopeWidened {
            Self.logger.info("sync scope back to everything — rebuilding the local mirror")
        }
        let snapshot = try await api.snapshot(since: "")
        // `endSync()` (or a restart) landed during the fetch: a stopped
        // loop must not write, least of all after a sign-out.
        guard !Task.isCancelled, isCurrent(generation) else { return }
        // An in-flight refresh's answer predates the new mirror: landing it
        // after would put the old conversations back.
        refreshSummariesTask?.cancel()
        // Frames from before must never land on the new mirror.
        dropLiveBuffer()
        let replacedCursor = store.cursor
        try store.replaceMirror(with: snapshot.conversations, headSeq: snapshot.seq, listVersion: snapshot.listVersion)
        mirrorRebuildOwed = false
        storeEpoch += 1
        // The status replay cache mirrors journal state; the new mirror
        // must not replay the old one's meters to new subscribers.
        lastSessionStatus.removeAll()
        caughtUpViewed.removeAll()
        try? store.replaceAgents(snapshot.agents)
        // The replay gap was unbridgeable: events between the local search
        // index's last look at each conversation and the snapshot head
        // were never indexed. Its backfill bookkeeping is cleared so it
        // never claims coverage it does not have. Best-effort.
        await resetSearchBackfill()
        await confirmSendsAfterRebuild(generation: generation, replacedCursor: replacedCursor)
    }

    /// At most this many conversations are checked for delivered sends
    /// after a mirror rebuild: one request each, before the socket comes up.
    static let rebuildConfirmationConvoLimit = 8

    /// A rebuild moves the cursor past the frames that would have confirmed
    /// a send written just before it. The journal dedups the re-send and
    /// answers with no new frame, so such a row would wait out the
    /// confirmation timeout and then show as failed although it was
    /// delivered. Fetches the newest events of each conversation that has a
    /// written-but-unconfirmed row and stores them as history, which
    /// confirms the rows they carry (`JournalStore.insertHistoryRows`). The
    /// confirming frame is newer than `replacedCursor`, the cursor of the
    /// mirror that was replaced, so paging stops once it reaches that (or
    /// after `conversationMaxPages` pages). Best-effort: a failed fetch
    /// leaves the row to the re-send, as before.
    private func confirmSendsAfterRebuild(generation: Int, replacedCursor: Int64) async {
        let owed = ((try? store.outboxPending()) ?? []).filter { $0.attempts > 0 }.map(\.convoID)
        var seen: Set<String> = []
        let convoIDs = owed.filter { seen.insert($0).inserted }.prefix(Self.rebuildConfirmationConvoLimit)
        let epoch = storeEpoch
        for convoID in convoIDs {
            var before: Int64?
            for _ in 0..<Self.conversationMaxPages {
                guard let page = try? await api.messages(convoID: convoID, beforeSeq: before,
                                                         limit: Self.conversationPageSize) else { break }
                guard !Task.isCancelled, isCurrent(generation), epoch == storeEpoch else { return }
                // Nothing past the snapshot head: the socket brings those.
                let head = store.cursor
                // A page that could not be stored ends this conversation's
                // check: an older page under it would leave a hole.
                guard (try? store.insertHistory(page.filter { $0.seq <= head })) != nil else { break }
                guard let oldest = page.first, page.count >= Self.conversationPageSize,
                      oldest.seq > replacedCursor else { break }
                before = oldest.seq
            }
        }
    }

    /// `forYou`: fetches what `convoID` is missing, unless a fetch is
    /// already running or it was fetched since this socket came up.
    /// `attempt` counts the retries after a failed fetch.
    private func startConversationCatchUp(_ convoID: String, attempt: Int = 0) {
        guard syncScope == .forYou, let connection = liveConnection, scopedReplayDone,
              connection.syncHello == .forYou, viewers.contains(where: { $0.convoID == convoID }),
              catchUpsInFlight[convoID] != connection.id, !caughtUpViewed.contains(convoID) else { return }
        catchUpsInFlight[convoID] = connection.id
        Task { await self.catchUpConversation(convoID, on: connection, attempt: attempt) }
    }

    /// Fetch attempts per open, while the socket stays up. A reconnect's
    /// `cursor` frame starts afresh for whatever is still on screen.
    static let conversationCatchUpAttempts = 4

    /// Fetches an opened conversation's newest events until they reach what
    /// the mirror already holds (`JournalStore.syncedSeq`), or for at most
    /// `conversationMaxPages` pages.
    ///
    /// The `viewing` op has gone out before this runs, and the ping proves
    /// the journal applied it: it handles a socket's frames in order. From
    /// then on the socket carries this conversation's new events, so the
    /// fetch only has to cover what came before.
    private func catchUpConversation(_ convoID: String, on connection: JournalConnection, attempt: Int) async {
        // Set when the socket stopped carrying this conversation while the
        // fetch ran and carries it again now: fetch it once more.
        var refetch = false
        defer {
            if catchUpsGapped[convoID] == connection.id { catchUpsGapped[convoID] = nil }
            if catchUpsInFlight[convoID] == connection.id { catchUpsInFlight[convoID] = nil }
            if refetch { startConversationCatchUp(convoID) }
        }
        do {
            try await connection.ping(timeout: Self.watchdogPingTimeout)
            let floor = try store.syncedSeq(convoID: convoID)
            var fetched: [JournalEvent] = []
            var before: Int64?
            var reaches = false
            for _ in 0..<Self.conversationMaxPages {
                let page = try await api.messages(convoID: convoID, beforeSeq: before,
                                                  limit: Self.conversationPageSize)
                fetched.insert(contentsOf: page, at: 0)
                guard let oldest = page.first, page.count >= Self.conversationPageSize,
                      oldest.seq > floor + 1 else {
                    reaches = true
                    break
                }
                before = oldest.seq
            }
            // A wipe or a newer socket since: these rows answer an older
            // question.
            guard liveConnection?.id == connection.id else { return }
            let dropped = try store.insertConversationTail(fetched, convoID: convoID, reachesSyncedSeq: reaches)
            if !dropped.isEmpty {
                for (_, entry) in historyResetContinuations where entry.convoID == convoID { entry.continuation.yield() }
            }
            if let search {
                // The dropped events leave search with the store: a hit on
                // one would open a timeline that no longer holds it.
                let indexedAt = Date()
                let entries = fetched.compactMap { $0.searchIndexEntry(now: indexedAt) }
                let removed = dropped.map(String.init)
                if !entries.isEmpty || !removed.isEmpty {
                    Task {
                        if !removed.isEmpty { try? await search.removeAll(eventIDs: removed) }
                        if !entries.isEmpty { try? await search.indexBatch(entries) }
                    }
                }
            }
            stats?.noteConversationFetch()
            // Kept current from here only while the socket carries it, and
            // only if it carried it throughout: a gap during the fetch may
            // hold events the fetch was too early to see.
            let carried = viewers.contains(where: { $0.convoID == convoID }) && carriedConvoIDs.contains(convoID)
            if catchUpsGapped[convoID] == connection.id {
                refetch = carried
            } else if carried {
                caughtUpViewed.insert(convoID)
            }
        } catch {
            Self.logger.info("conversation catch-up failed: \(String(describing: error), privacy: .public)")
            // A dropped socket: the reconnect's `cursor` frame runs this
            // again for whatever is still on screen. A failed request on a
            // live socket would otherwise leave the chat on its old copy
            // until it is reopened, so try again, backing off.
            let next = attempt + 1
            guard next < Self.conversationCatchUpAttempts, liveConnection?.id == connection.id else { return }
            let delay = min(backoffBaseSeconds * pow(2, Double(attempt)), 30)
            Task {
                try? await Task.sleep(for: .seconds(delay))
                await self.retryConversationCatchUp(convoID, attempt: next, on: connection)
            }
        }
    }

    private func retryConversationCatchUp(_ convoID: String, attempt: Int, on connection: JournalConnection) {
        guard liveConnection?.id == connection.id else { return }
        startConversationCatchUp(convoID, attempt: attempt)
    }

    /// The socket is replaying what this device missed and `convoID` is on
    /// screen: fetches its newest events now, so the chat is current while
    /// the rest of the replay is still arriving. Does nothing for a short
    /// replay, or when a fetch for this socket is already running.
    private func startOpenScreenFetch(_ convoID: String) {
        guard let connection = liveConnection, case .catchingUp = state,
              let head = replayHead, head.socket == connection.id,
              head.seq - store.cursor >= Self.openScreenFetchMinGap,
              openScreenFetches[convoID] != connection.id,
              viewers.contains(where: { $0.convoID == convoID }) else { return }
        openScreenFetches[convoID] = connection.id
        Task { await self.fetchOpenScreen(convoID, on: connection) }
    }

    /// Fetches `convoID`'s newest events back to what the mirror already
    /// holds, and stores them ahead of the replay.
    ///
    /// The rows are written as history: the cursor stays where the replay
    /// has reached, so the replay still brings every event, these included
    /// (`JournalStore.applyJournal` writes over them without counting them
    /// again). On `forYou` the replay never carries the chat, and its own
    /// fetch after the replay (`catchUpConversation`) settles how far the
    /// conversation is complete; this one only shows it sooner.
    ///
    /// Nothing is stored when `openScreenMaxPages` pages do not reach back
    /// to the stored events: the newest ones would sit right under the old
    /// ones in the timeline, as if nothing came between. The chat then
    /// waits for the replay (or that fetch), as it did before.
    private func fetchOpenScreen(_ convoID: String, on connection: JournalConnection) async {
        defer { if openScreenFetches[convoID] == connection.id { openScreenFetches[convoID] = nil } }
        let epoch = storeEpoch
        do {
            let floor = syncScope == .forYou ? try store.syncedSeq(convoID: convoID) : store.cursor
            var fetched: [JournalEvent] = []
            var before: Int64?
            var reaches = false
            for _ in 0..<Self.openScreenMaxPages {
                let page = try await api.messages(convoID: convoID, beforeSeq: before,
                                                  limit: Self.conversationPageSize)
                fetched.insert(contentsOf: page, at: 0)
                guard let oldest = page.first, page.count >= Self.conversationPageSize,
                      oldest.seq > floor + 1 else {
                    reaches = true
                    break
                }
                before = oldest.seq
            }
            guard reaches else { return }
            // A wipe or a newer socket since: these rows answer an older
            // question.
            guard epoch == storeEpoch, liveConnection?.id == connection.id else { return }
            // `forYou`, and the replay ended while this ran: the fetch that
            // follows it decides what is stored from here, and may already
            // have dropped events these rows would put back.
            if syncScope == .forYou, scopedReplayDone { return }
            let ahead = fetched.filter { $0.seq > floor }
            guard !ahead.isEmpty else { return }
            // Not indexed for search here: the replay indexes these events
            // when it brings them (on `forYou`, the fetch that follows it
            // does), and an index write from here could land after that
            // fetch dropped an event, or after a sign-out.
            try store.insertHistory(ahead)
        } catch {
            // The replay brings the same events; nothing is owed.
            Self.logger.info("open-screen fetch failed: \(String(describing: error), privacy: .public)")
        }
    }

    /// `forYou`: the last timeline showing `convoID` closed. Everything the
    /// socket carried for it up to the cursor is stored, so the next open
    /// fetches only what came after.
    private func noteConversationLeft(_ convoID: String) {
        guard syncScope == .forYou, !viewers.contains(where: { $0.convoID == convoID }),
              caughtUpViewed.remove(convoID) != nil else { return }
        try? store.setSyncedSeq(store.cursor, convoID: convoID)
    }

    /// Re-sends the unchanged set with `convo_id` = `convoID`: the journal
    /// replays catch-up (buffered tool-stream output, cached status) for
    /// `convo_id` even when it is already viewed — the tool-stream resync.
    public func resendViewing(for convoID: String) async {
        guard viewers.contains(where: { $0.convoID == convoID }) else { return }
        await send(viewing: viewingOp(focus: convoID))
    }

    /// The frame for the current set: `convo_ids` = every viewed convo
    /// (distinct, registration order, capped at the journal's 4 — chats on
    /// screen before followed conversations, the most recent winning within
    /// each); `convo_id` = `focus` when given, else the most recently
    /// registered chat on screen — all a journal predating `convo_ids` reads.
    func viewingOp(focus: String? = nil) -> ClientOp {
        var recentFirst: [String] = []
        for viewer in viewers.reversed() where !recentFirst.contains(viewer.convoID) {
            recentFirst.append(viewer.convoID)
        }
        let onScreen = Set(viewers.filter { !followTokens.contains($0.token) }.map(\.convoID))
        let current = focus ?? recentFirst.first(where: onScreen.contains) ?? recentFirst.first
        let others = recentFirst.filter { $0 != current }
        let priority: [String] = (current.map { [$0] } ?? [])
            + others.filter(onScreen.contains) + others.filter { !onScreen.contains($0) }
        let kept = Set(priority.prefix(Self.maxViewedConvos))
        return .viewing(convoID: current, convoIDs: recentFirst.reversed().filter { kept.contains($0) })
    }

    private static let maxViewedConvos = 4

    /// The empty `seen` sent on every connect. The journal needs a
    /// `convo_id` but doesn't look it up for an empty `ranges`, so any id
    /// will do; a real one is used when there is one to hand.
    static func seenRegistrationOp(viewedConvoID: String?, coordinator: HelloCoordinator) -> ClientOp {
        var coordinatorID: String?
        if case .known(let id) = coordinator { coordinatorID = id }
        return .seen(convoID: viewedConvoID ?? coordinatorID ?? "-", ranges: [])
    }

    private func sendViewing() async {
        await send(viewing: viewingOp())
    }

    private func send(viewing op: ClientOp) async {
        guard case .viewing(_, let ids) = op else { return }
        let carried = Set(ids)
        let previous = carriedConvoIDs
        carriedConvoIDs = carried
        // `forYou`: a chat still on screen but no longer carried misses
        // what comes next, so it must not be marked complete when it
        // closes; one carried again is fetched again once the op is out.
        for convoID in previous.subtracting(carried) {
            // A fetch already running cannot start again (one per
            // conversation and socket): it must not mark this one complete,
            // and fetches again when it ends if it is carried by then. This
            // holds for a chat closed and reopened while it runs, too.
            if let running = catchUpsInFlight[convoID], running == liveConnection?.id {
                catchUpsGapped[convoID] = running
            }
            if viewers.contains(where: { $0.convoID == convoID }) { caughtUpViewed.remove(convoID) }
        }
        try? await liveConnection?.send(op)
        for convoID in carried.subtracting(previous) { startConversationCatchUp(convoID) }
    }

    /// Sends a structured request to one of the user's agent devices and
    /// awaits the correlated answer (protocol.md §Agent RPC). At-most-once:
    /// on `.timeout` nothing is retried here — re-asking is the caller's
    /// decision. `not_ready` (we raced our own hello replay) is retried
    /// internally with the identical frame, which the server documents as
    /// always safe.
    public func agentRequest(
        agentDeviceID: Int64, method: String, paramsData: Data,
        timeout: Duration = .seconds(15),
        notReadyBackoff: Duration = .seconds(1)
    ) async throws -> RPCReply {
        guard let connection = liveConnection else { throw RPCRequestError.offline }
        // New Chat's `start`: the session it creates is the user's own.
        // An answer names that session; a refusal, or a frame that never
        // went out, means none is coming. Each settles the ask. A timeout
        // keeps it: the frame was sent and may have been delivered, and a
        // session that then turns up inside the window is the user's.
        let isStart = method == Self.startRPCMethod
        if isStart { localStartIntents.note(agentDeviceID: agentDeviceID) }
        let requestID = UUID().uuidString
        let op = ClientOp.agentRequest(requestID: requestID, agentDeviceID: agentDeviceID,
                                       method: method, paramsData: paramsData)
        let deadline = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled else { return }
            await self?.expireRPC(requestID: requestID)
        }
        defer { deadline.cancel() }
        let reply: RPCReply
        do {
            reply = try await withCheckedThrowingContinuation { continuation in
                rpcPending[requestID] = PendingRPC(op: op, notReadyBackoff: notReadyBackoff,
                                                   resendsRemaining: 2, continuation: continuation)
                Task { [weak self] in
                    do { try await connection.send(op) }
                    catch { await self?.dropRPC(requestID: requestID, error: RPCRequestError.offline) }
                }
            }
        } catch {
            // Offline: the socket is gone, so a session that was started
            // anyway comes back in the reconnect backlog, which announces
            // nothing. The ask has nothing left to answer.
            if isStart, error as? RPCRequestError == .offline {
                localStartIntents.drop(agentDeviceID: agentDeviceID)
            }
            throw error
        }
        if isStart {
            // Remembered by id only while its announcement is still to
            // come: not yet born, or born and waiting on its title. One
            // already announced took the ask with it.
            if case .ok(let data) = reply,
               let answer = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
               let convoID = answer["convo_id"] as? String, !convoID.isEmpty,
               (try? store.conversationExists(convoID)) != true || pendingAutoOpen.contains(convoID) {
                localStartIntents.noteStarted(convoID: convoID, agentDeviceID: agentDeviceID)
            } else {
                localStartIntents.drop(agentDeviceID: agentDeviceID)
            }
        }
        return reply
    }

    /// The agent RPC that starts a session (matron-bridge lib/journal-rpc.js).
    private static let startRPCMethod = "start"

    /// Inserts a placeholder conversation row for a convo id learned
    /// out-of-band (a `start` RPC answer that beat the convo's first journal
    /// frame). Routed through the engine so the store keeps a single
    /// writer; an existing row is never touched.
    public func ensurePlaceholderConversation(id: String, title: String) {
        try? store.ensureConversation(id: id, title: title)
        // With a row in place its first frame is no longer a birth, so no
        // announcement is coming to claim this; the host that asked for
        // the placeholder is navigating to it itself.
        _ = localStartIntents.claimStarted(convoID: id)
    }

    // MARK: RPC correlator internals

    /// Every resume path funnels through a removal-first take, so a
    /// duplicate response (multicast), a response racing the timeout, or a
    /// timeout racing teardown can never double-resume a continuation.
    private func takeRPC(_ requestID: String) -> PendingRPC? {
        rpcPending.removeValue(forKey: requestID)
    }

    private func resumeRPC(_ response: RPCResponse) {
        guard let pending = takeRPC(response.requestID) else { return } // duplicate or expired
        if response.ok {
            pending.continuation.resume(returning: .ok(resultData: response.resultData ?? Data("null".utf8)))
        } else {
            pending.continuation.resume(returning: .failure(
                code: response.errorCode ?? "unknown", detail: response.errorDetail))
        }
    }

    private func failRPC(requestID: String, code: String, detail: String?) {
        // not_ready = our own hello replay hasn't finished; nothing was
        // forwarded, so the identical frame re-sends safely after a beat.
        if code == "not_ready", var pending = rpcPending[requestID], pending.resendsRemaining > 0 {
            pending.resendsRemaining -= 1
            let op = pending.op
            let backoff = pending.notReadyBackoff
            rpcPending[requestID] = pending
            Task { [weak self] in
                try? await Task.sleep(for: backoff)
                await self?.resendRPC(requestID: requestID, op: op)
            }
            return
        }
        guard let pending = takeRPC(requestID) else { return }
        pending.continuation.resume(returning: .failure(code: code, detail: detail))
    }

    private func resendRPC(requestID: String, op: ClientOp) {
        guard rpcPending[requestID] != nil else { return } // timed out meanwhile
        guard let connection = liveConnection else {
            dropRPC(requestID: requestID, error: RPCRequestError.offline)
            return
        }
        Task { [weak self] in
            do { try await connection.send(op) }
            catch { await self?.dropRPC(requestID: requestID, error: RPCRequestError.offline) }
        }
    }

    private func expireRPC(requestID: String) {
        dropRPC(requestID: requestID, error: RPCRequestError.timeout)
    }

    private func dropRPC(requestID: String, error: Error) {
        guard let pending = takeRPC(requestID) else { return }
        pending.continuation.resume(throwing: error)
    }

    /// Connection teardown: every in-flight RPC fails now — the relay keeps
    /// no state, so an answer can never arrive on the next socket.
    private func failAllRPC(_ error: Error) {
        let pending = rpcPending
        rpcPending.removeAll()
        for (_, entry) in pending { entry.continuation.resume(throwing: error) }
    }

    /// When `refreshSummaries` last landed, for `refreshSummariesForList`.
    private var lastSummaryRefresh: ContinuousClock.Instant?
    /// Counts the connects that left the summaries behind (they cleared
    /// `lastSummaryRefresh`). A fetch that started before one of them does
    /// not mark the summaries current when it lands.
    private var summaryInvalidations = 0
    private static let listRefreshInterval: Duration = .seconds(60)

    /// The chat lists on screen now, by the token each passed to
    /// `chatListAppeared`. A set rather than a flag, so a list that leaves
    /// and comes back can report the two in either order.
    private var chatListsOnScreen: Set<UUID> = []
    /// Whether the app is in front (`refreshesSummariesOnConnect`).
    private let activity: AppActivity

    /// A chat list came on screen: refreshes its summaries if they are due
    /// (`refreshSummariesForList`), and makes every connect refresh them
    /// until `chatListDisappeared` with the same token.
    public func chatListAppeared(_ token: UUID) async {
        chatListsOnScreen.insert(token)
        await refreshSummariesForList()
    }

    public func chatListDisappeared(_ token: UUID) {
        chatListsOnScreen.remove(token)
    }

    /// Whether a new socket fetches `/snapshot` as soon as it is up. On
    /// `everything` it always does. On `forYou` the snapshot can be the whole
    /// conversation list (every sub-chat included, megabytes for a busy
    /// account; see `refreshSummaries`), and only the chat list reads what
    /// it brings, so a phone
    /// that reconnects each time it is opened or woken fetches it only
    /// while a chat list is on screen and the app is in front (a list left
    /// on screen when the app went to the background must not make every
    /// silent push's wake fetch it). The list fetches it when it comes back
    /// on screen otherwise.
    var refreshesSummariesOnConnect: Bool {
        syncScope == .everything || (!chatListsOnScreen.isEmpty && activity.isActive)
    }

    /// The chat list came on screen. On `forYou` most messages never reach
    /// this device, so the list's unread counts and snippets come from the
    /// journal's summary: refreshed here, at most once a minute. On
    /// `everything` the live stream keeps them current, so nothing to do.
    public func refreshSummariesForList() async {
        guard syncScope == .forYou else { return }
        if let last = lastSummaryRefresh, ContinuousClock.now - last < Self.listRefreshInterval { return }
        await refreshSummaries()
    }

    /// Brings the stored chat list up to the journal's: only the
    /// conversations that changed since the list stored here, or all of them
    /// when there is none or the journal can't tell.
    ///
    /// Two can run at once, and which answer is newer can't be told from
    /// them. So the one that comes back second is dropped, and asks again
    /// from the list the first stored.
    public func refreshSummaries() async {
        var tries = 0
        while tries < 3, await !fetchSummaries() { tries += 1 }
    }

    /// How many lists `refreshSummaries` has stored.
    private var summariesStored = 0

    /// One fetch for `refreshSummaries`. False when another one's list was
    /// stored while this one was out.
    private func fetchSummaries() async -> Bool {
        let epoch = storeEpoch
        let storedBefore = summariesStored
        let invalidations = summaryInvalidations
        let since = store.listVersion ?? ""
        guard let snapshot = try? await api.snapshot(since: since) else { return true }
        guard epoch == storeEpoch else { return true } // store wiped mid-flight; stale
        // A connect since this fetch started left the summaries behind, and a
        // fetch started after it may already have written newer ones: this
        // answer is dropped, and the list's next appearance fetches again.
        guard invalidations == summaryInvalidations else { return true }
        // (A journal that gives no version would only send it all again.)
        if snapshot.listVersion != nil, storedBefore != summariesStored {
            // Due until the next answer is stored, in case asking again fails.
            lastSummaryRefresh = nil
            return false
        }
        let stored = try? store.refreshSummaries(snapshot.conversations, adoptUnread: syncScope == .forYou,
                                                 listVersion: snapshot.listVersion,
                                                 changesSince: snapshot.isPartial ? since : nil)
        // A write that failed (the databases are suspended) leaves the list
        // due, so its next appearance asks again.
        if stored == true {
            lastSummaryRefresh = .now
            summariesStored += 1
        }
        try? store.replaceAgents(snapshot.agents)
        return stored != false
    }

    public nonisolated func stateStream() -> AsyncStream<SyncConnectionState> {
        AsyncStream { continuation in
            let id = UUID()
            Task { await self.registerState(id: id, continuation: continuation) }
            continuation.onTermination = { _ in
                Task { await self.unregisterState(id: id) }
            }
        }
    }

    public nonisolated func ephemerals(convoID: String) -> AsyncStream<EphemeralUpdate> {
        AsyncStream { continuation in
            let id = UUID()
            Task { await self.registerEphemeral(id: id, convoID: convoID, continuation: continuation) }
            continuation.onTermination = { _ in
                Task { await self.unregisterEphemeral(id: id) }
            }
        }
    }

    /// Per-conversation stream of activity indicators (typing / tool-use).
    /// Mirrors `ephemerals(convoID:)` — the timeline subscribes while it's
    /// the viewed conversation and renders a trailing indicator row until
    /// an `.idle` update (or staleness) clears it.
    public nonisolated func activities(convoID: String) -> AsyncStream<ActivityUpdate> {
        AsyncStream { continuation in
            let id = UUID()
            Task { await self.registerActivity(id: id, convoID: convoID, continuation: continuation) }
            continuation.onTermination = { _ in
                Task { await self.unregisterActivity(id: id) }
            }
        }
    }

    /// Fires when a `forYou` fetch dropped `convoID`'s older stored events
    /// (`JournalStore.insertConversationTail`): an open timeline drops the
    /// older rows it holds in memory, which may now sit across a gap.
    public nonisolated func historyResets(convoID: String) -> AsyncStream<Void> {
        AsyncStream { continuation in
            let id = UUID()
            Task { await self.registerHistoryReset(id: id, convoID: convoID, continuation: continuation) }
            continuation.onTermination = { _ in
                Task { await self.unregisterHistoryReset(id: id) }
            }
        }
    }

    private func registerHistoryReset(id: UUID, convoID: String, continuation: AsyncStream<Void>.Continuation) {
        historyResetContinuations[id] = (convoID, continuation)
    }

    private func unregisterHistoryReset(id: UUID) {
        historyResetContinuations.removeValue(forKey: id)
    }

    /// Per-conversation stream of live tool-output frames (`tool_stream`
    /// ephemerals). Mirrors `activities(convoID:)`; all offset bookkeeping
    /// lives in the subscriber (JournalTimelineService.OverlayState).
    public nonisolated func toolStreams(convoID: String) -> AsyncStream<ToolStreamUpdate> {
        AsyncStream { continuation in
            let id = UUID()
            Task { await self.registerToolStream(id: id, convoID: convoID, continuation: continuation) }
            continuation.onTermination = { _ in
                Task { await self.unregisterToolStream(id: id) }
            }
        }
    }

    /// Emits each top-level conversation created live — one whose
    /// first-ever frame arrives while we're connected and caught up
    /// (`.running`) — saying whether this device asked for it
    /// (`startedHere`: New Chat, or a `/start` sent from here). Hosts open
    /// those so the user doesn't have to hunt for the session they just
    /// started, and only mark the rest as new: a session an agent, the
    /// Coordinator or a routine started must never take the selection.
    /// A reconnect backlog does NOT replay through here: only convos born
    /// after the client reached `.running` fire, so resuming after a long
    /// offline stretch can't yank the user through a pile of old sessions.
    /// Agent-chat rooms and subagent children never appear at all.
    public nonisolated func newConversations() -> AsyncStream<NewConversation> {
        AsyncStream { continuation in
            let id = UUID()
            Task { await self.registerNewConvo(id: id, continuation: continuation) }
            continuation.onTermination = { _ in
                Task { await self.unregisterNewConvo(id: id) }
            }
        }
    }

    /// Tracker markers (`item` events) as they are applied — the
    /// invalidation feed for `ItemsSync`. Mirrors `newConversations()`.
    public nonisolated func itemMarkers() -> AsyncStream<(convoID: String, marker: ItemMarkerEvent)> {
        AsyncStream { continuation in
            let id = UUID()
            Task { await self.registerItemMarkers(id: id, continuation: continuation) }
            continuation.onTermination = { _ in Task { await self.unregisterItemMarkers(id: id) } }
        }
    }
    private func registerItemMarkers(id: UUID, continuation: AsyncStream<(convoID: String, marker: ItemMarkerEvent)>.Continuation) { itemMarkerContinuations[id] = continuation }
    private func unregisterItemMarkers(id: UUID) { itemMarkerContinuations.removeValue(forKey: id) }
    private func publishItemMarker(_ event: JournalEvent) {
        guard event.type == JournalEventType.item, let marker = ItemMarkerEvent.parse(payload: event.payload) else { return }
        for c in itemMarkerContinuations.values { c.yield((convoID: event.convoID, marker: marker)) }
    }

    /// Mission markers (`mission` and `milestone` events) as they are
    /// applied — the invalidation feed for `MissionsSync`. One stream for
    /// both types: the actor's reaction to either is the same, refetch that
    /// mission. Mirrors `itemMarkers()`.
    public nonisolated func missionMarkers() -> AsyncStream<(convoID: String, marker: MissionMarker)> {
        AsyncStream { continuation in
            let id = UUID()
            Task { await self.registerMissionMarkers(id: id, continuation: continuation) }
            continuation.onTermination = { _ in Task { await self.unregisterMissionMarkers(id: id) } }
        }
    }
    private func registerMissionMarkers(id: UUID, continuation: AsyncStream<(convoID: String, marker: MissionMarker)>.Continuation) { missionMarkerContinuations[id] = continuation }
    private func unregisterMissionMarkers(id: UUID) { missionMarkerContinuations.removeValue(forKey: id) }
    private func publishMissionMarker(_ event: JournalEvent) {
        let marker: MissionMarker
        switch event.type {
        case JournalEventType.milestone:
            guard let m = MilestoneMarkerEvent.parse(payload: event.payload) else { return }
            marker = .milestone(m)
        case JournalEventType.mission:
            guard let m = MissionMarkerEvent.parse(payload: event.payload) else { return }
            marker = .mission(m)
        default:
            return
        }
        for c in missionMarkerContinuations.values { c.yield((convoID: event.convoID, marker: marker)) }
    }

    /// Memory markers (`memory` events) as they are applied — the
    /// invalidation feed for the Memories screen, which refetches the list
    /// (coalesced: one change can land on two conversations). Mirrors
    /// `itemMarkers()`.
    public nonisolated func memoryMarkers() -> AsyncStream<MemoryMarkerEvent> {
        AsyncStream { continuation in
            let id = UUID()
            Task { await self.registerMemoryMarkers(id: id, continuation: continuation) }
            continuation.onTermination = { _ in Task { await self.unregisterMemoryMarkers(id: id) } }
        }
    }
    private func registerMemoryMarkers(id: UUID, continuation: AsyncStream<MemoryMarkerEvent>.Continuation) { memoryMarkerContinuations[id] = continuation }
    private func unregisterMemoryMarkers(id: UUID) { memoryMarkerContinuations.removeValue(forKey: id) }
    private func publishMemoryMarker(_ event: JournalEvent) {
        guard event.type == JournalEventType.memory, !memoryMarkerContinuations.isEmpty,
              let marker = MemoryMarkerEvent.parse(payload: event.payload) else { return }
        for c in memoryMarkerContinuations.values { c.yield(marker) }
    }

    /// Routine markers (`routine` events in the Coordinator conversation)
    /// as they are applied — the invalidation feed for the Routines screen,
    /// which refetches `GET /routines`. Mirrors `memoryMarkers()`.
    public nonisolated func routineMarkers() -> AsyncStream<RoutineMarkerEvent> {
        AsyncStream { continuation in
            let id = UUID()
            Task { await self.registerRoutineMarkers(id: id, continuation: continuation) }
            continuation.onTermination = { _ in Task { await self.unregisterRoutineMarkers(id: id) } }
        }
    }
    private func registerRoutineMarkers(id: UUID, continuation: AsyncStream<RoutineMarkerEvent>.Continuation) { routineMarkerContinuations[id] = continuation }
    private func unregisterRoutineMarkers(id: UUID) { routineMarkerContinuations.removeValue(forKey: id) }
    private func publishRoutineMarker(_ event: JournalEvent) {
        guard event.type == JournalEventType.routine, !routineMarkerContinuations.isEmpty,
              let marker = RoutineMarkerEvent.parse(payload: event.payload) else { return }
        for c in routineMarkerContinuations.values { c.yield(marker) }
    }

    /// Live `box_status` frames (journal PR #82): a box's own capacity
    /// report as it lands — New Chat subscribes while its chooser is open.
    /// No replay: a subscriber seeds from `GET /devices` and this only
    /// carries what changes after that. Mirrors `newConversations()`.
    public nonisolated func boxStatusUpdates() -> AsyncStream<(deviceID: Int64, status: BoxStatus)> {
        AsyncStream { continuation in
            let id = UUID()
            Task { await self.registerBoxStatus(id: id, continuation: continuation) }
            continuation.onTermination = { _ in Task { await self.unregisterBoxStatus(id: id) } }
        }
    }
    private func registerBoxStatus(id: UUID, continuation: AsyncStream<(deviceID: Int64, status: BoxStatus)>.Continuation) {
        boxStatusContinuations[id] = continuation
    }
    private func unregisterBoxStatus(id: UUID) { boxStatusContinuations.removeValue(forKey: id) }

    /// A box's lock state each time it changes (the `locked` key of a live
    /// `device_meta` frame). No replay: a subscriber seeds from `GET
    /// /devices`. Mirrors `boxStatusUpdates()`.
    public nonisolated func boxLockUpdates() -> AsyncStream<(deviceID: Int64, lock: BoxLock?)> {
        AsyncStream { continuation in
            let id = UUID()
            Task { await self.registerBoxLock(id: id, continuation: continuation) }
            continuation.onTermination = { _ in Task { await self.unregisterBoxLock(id: id) } }
        }
    }
    private func registerBoxLock(id: UUID, continuation: AsyncStream<(deviceID: Int64, lock: BoxLock?)>.Continuation) {
        boxLockContinuations[id] = continuation
    }
    private func unregisterBoxLock(id: UUID) { boxLockContinuations.removeValue(forKey: id) }

    /// Live `notify` frames (journal spec 2026-10-01 notification settings):
    /// another device (or this one) changed what may push.
    /// `NotifySettingsStore` subscribes. No replay: the store reads `GET
    /// /notify` on every connect. Mirrors `boxStatusUpdates()`.
    public nonisolated func notifyUpdates() -> AsyncStream<NotifySettings> {
        AsyncStream { continuation in
            let id = UUID()
            Task { await self.registerNotify(id: id, continuation: continuation) }
            continuation.onTermination = { _ in Task { await self.unregisterNotify(id: id) } }
        }
    }
    private func registerNotify(id: UUID, continuation: AsyncStream<NotifySettings>.Continuation) {
        notifyContinuations[id] = continuation
    }
    private func unregisterNotify(id: UUID) { notifyContinuations.removeValue(forKey: id) }

    /// Live `pins` frames (journal "Pinned desk chats"): the whole list, in
    /// order. `PinsStore` subscribes. No replay: the store reads `GET /pins`
    /// on every connect. Mirrors `notifyUpdates()`.
    public nonisolated func pinsUpdates() -> AsyncStream<[ConvoPin]> {
        AsyncStream { continuation in
            let id = UUID()
            Task { await self.registerPins(id: id, continuation: continuation) }
            continuation.onTermination = { _ in Task { await self.unregisterPins(id: id) } }
        }
    }
    private func registerPins(id: UUID, continuation: AsyncStream<[ConvoPin]>.Continuation) {
        pinsContinuations[id] = continuation
    }
    private func unregisterPins(id: UUID) { pinsContinuations.removeValue(forKey: id) }

    /// Live `defaults` frames: the user's default model and effort for new
    /// chats changed (from any device, or an agent). `NewChatDefaultsStore`
    /// subscribes. No replay: the store reads `GET /defaults` on every
    /// connect. Mirrors `notifyUpdates()`.
    public nonisolated func defaultsUpdates() -> AsyncStream<NewChatDefaults> {
        AsyncStream { continuation in
            let id = UUID()
            Task { await self.registerDefaults(id: id, continuation: continuation) }
            continuation.onTermination = { _ in Task { await self.unregisterDefaults(id: id) } }
        }
    }
    private func registerDefaults(id: UUID, continuation: AsyncStream<NewChatDefaults>.Continuation) {
        defaultsContinuations[id] = continuation
    }
    private func unregisterDefaults(id: UUID) { defaultsContinuations.removeValue(forKey: id) }
    /// Live `settings` control frames: the user's journal settings changed
    /// on some device. `UserSettingsStore` subscribes. No replay: the store
    /// reads `GET /settings` on every connect. Mirrors `notifyUpdates()`.
    public nonisolated func userSettingsUpdates() -> AsyncStream<UserSettings> {
        AsyncStream { continuation in
            let id = UUID()
            Task { await self.registerUserSettings(id: id, continuation: continuation) }
            continuation.onTermination = { _ in Task { await self.unregisterUserSettings(id: id) } }
        }
    }
    private func registerUserSettings(id: UUID, continuation: AsyncStream<UserSettings>.Continuation) {
        userSettingsContinuations[id] = continuation
    }
    private func unregisterUserSettings(id: UUID) { userSettingsContinuations.removeValue(forKey: id) }

    /// Live `box_defaults` frames: one agent box's defaults for new sessions
    /// changed. The Devices screen subscribes while it is open. No replay:
    /// it reads `GET /devices` on appear. Mirrors `defaultsUpdates()`.
    public nonisolated func boxDefaultsUpdates() -> AsyncStream<BoxDefaultsUpdate> {
        AsyncStream { continuation in
            let id = UUID()
            Task { await self.registerBoxDefaults(id: id, continuation: continuation) }
            continuation.onTermination = { _ in Task { await self.unregisterBoxDefaults(id: id) } }
        }
    }
    private func registerBoxDefaults(id: UUID, continuation: AsyncStream<BoxDefaultsUpdate>.Continuation) {
        boxDefaultsContinuations[id] = continuation
    }
    private func unregisterBoxDefaults(id: UUID) { boxDefaultsContinuations.removeValue(forKey: id) }

    /// Live `shared` frames: a mission another person shares with this
    /// user was added, changed or removed. `ItemsSync` subscribes and
    /// reconciles its cache on a removal. No replay: it also reconciles on
    /// every launch and sign-in. Mirrors `notifyUpdates()`.
    public nonisolated func sharedMissionUpdates() -> AsyncStream<SharedMissionSignal> {
        AsyncStream { continuation in
            let id = UUID()
            Task { await self.registerSharedMission(id: id, continuation: continuation) }
            continuation.onTermination = { _ in Task { await self.unregisterSharedMission(id: id) } }
        }
    }
    private func registerSharedMission(id: UUID, continuation: AsyncStream<SharedMissionSignal>.Continuation) {
        sharedMissionContinuations[id] = continuation
    }
    private func unregisterSharedMission(id: UUID) { sharedMissionContinuations.removeValue(forKey: id) }

    /// The Coordinator setting's live feed — `CoordinatorSync` subscribes.
    /// Mirrors `missionMarkers()`, plus a replay of the latest snapshot.
    public nonisolated func coordinatorUpdates() -> AsyncStream<CoordinatorUpdate> {
        AsyncStream { continuation in
            let id = UUID()
            Task { await self.registerCoordinatorUpdates(id: id, continuation: continuation) }
            continuation.onTermination = { _ in Task { await self.unregisterCoordinatorUpdates(id: id) } }
        }
    }
    private func registerCoordinatorUpdates(id: UUID, continuation: AsyncStream<CoordinatorUpdate>.Continuation) {
        coordinatorContinuations[id] = continuation
        if let lastCoordinatorSnapshot { continuation.yield(lastCoordinatorSnapshot) }
    }
    private func unregisterCoordinatorUpdates(id: UUID) { coordinatorContinuations.removeValue(forKey: id) }

    private func publishCoordinatorHello(_ hello: HelloCoordinator, headSeq: Int64) {
        lastHelloHeadSeq = headSeq
        guard case .known(let convoID) = hello else { return }
        let update = CoordinatorUpdate.snapshot(convoID)
        lastCoordinatorSnapshot = update
        for c in coordinatorContinuations.values { c.yield(update) }
    }

    private func publishCoordinatorEvent(_ event: JournalEvent) {
        guard event.type == JournalEventType.coordinator,
              let marker = CoordinatorMarkerEvent.parse(payload: event.payload) else { return }
        // Reconnect ordering: the hello's `.snapshot` publishes before the
        // backlog replay reaches this event, so anything at or below that
        // hello's head seq is already reflected in it — drop it rather than
        // reapplying old news over fresh truth. `lastHelloHeadSeq == nil`
        // (no hello recorded yet) always publishes: never drop a live event
        // for lack of something to compare it against.
        if let lastHelloHeadSeq, event.seq <= lastHelloHeadSeq { return }
        let update: CoordinatorUpdate
        switch marker.role {
        case .assigned:
            update = .assigned(convoID: event.convoID)
            lastCoordinatorSnapshot = .snapshot(event.convoID)
        case .released:
            update = .released(convoID: event.convoID)
            if lastCoordinatorSnapshot == .snapshot(event.convoID) { lastCoordinatorSnapshot = .snapshot(nil) }
        }
        for c in coordinatorContinuations.values { c.yield(update) }
    }

    /// Per-conversation stream of session-status updates (journal `status`
    /// ephemerals). Mirrors `activities(convoID:)`. The journal replays the
    /// last cached status when the client sends `viewing`, and the engine
    /// itself also caches the latest frame per convo and replays it on
    /// subscribe (`registerSessionStatus`), so a subscriber that attaches on
    /// convo-open gets a populated header immediately regardless of whether
    /// the `viewing` replay lands before or after registration.
    public nonisolated func sessionStatus(convoID: String) -> AsyncStream<SessionStatusUpdate> {
        AsyncStream { continuation in
            let id = UUID()
            Task { await self.registerSessionStatus(id: id, convoID: convoID, continuation: continuation) }
            continuation.onTermination = { _ in
                Task { await self.unregisterSessionStatus(id: id) }
            }
        }
    }

    // MARK: Registry plumbing

    private func registerState(id: UUID, continuation: AsyncStream<SyncConnectionState>.Continuation) {
        stateContinuations[id] = continuation
        continuation.yield(state)
    }

    private func unregisterState(id: UUID) {
        stateContinuations.removeValue(forKey: id)
    }

    private func registerEphemeral(id: UUID, convoID: String, continuation: AsyncStream<EphemeralUpdate>.Continuation) {
        ephemeralContinuations[id] = (convoID, continuation)
    }

    private func unregisterEphemeral(id: UUID) {
        ephemeralContinuations.removeValue(forKey: id)
    }

    private func registerActivity(id: UUID, convoID: String, continuation: AsyncStream<ActivityUpdate>.Continuation) {
        activityContinuations[id] = (convoID, continuation)
    }

    private func unregisterActivity(id: UUID) {
        activityContinuations.removeValue(forKey: id)
    }

    private func registerToolStream(id: UUID, convoID: String, continuation: AsyncStream<ToolStreamUpdate>.Continuation) {
        toolStreamContinuations[id] = (convoID, continuation)
    }

    private func unregisterToolStream(id: UUID) {
        toolStreamContinuations.removeValue(forKey: id)
    }

    /// How many live-frame streams are registered. A stream registers a
    /// moment after it is made and a frame served before that is dropped,
    /// so a test waits for this before it serves one.
    var ephemeralSubscriberCount: Int { ephemeralContinuations.count }
    var toolStreamSubscriberCount: Int { toolStreamContinuations.count }

    private func registerSessionStatus(id: UUID, convoID: String, continuation: AsyncStream<SessionStatusUpdate>.Continuation) {
        sessionStatusContinuations[id] = (convoID, continuation)
        if let cached = lastSessionStatus[convoID] {
            continuation.yield(cached)
        }
    }

    private func unregisterSessionStatus(id: UUID) {
        sessionStatusContinuations.removeValue(forKey: id)
    }

    private func registerNewConvo(id: UUID, continuation: AsyncStream<NewConversation>.Continuation) {
        newConvoContinuations[id] = continuation
    }

    private func unregisterNewConvo(id: UUID) {
        newConvoContinuations.removeValue(forKey: id)
    }

    private func publishNewConversation(_ convoID: String, startedHere: Bool) {
        let born = NewConversation(id: convoID, startedHere: startedHere)
        for continuation in newConvoContinuations.values { continuation.yield(born) }
    }

    /// Announces a live-born top-level conversation, on whichever of its
    /// frames is in hand, and decides whether it may open itself:
    /// - a `convo_meta` that CARRIES a title settles it: a title led by an
    ///   agent-chat room marker means a room (never announced). Anything
    ///   else is a session, announced now. A meta without a title proves
    ///   nothing — the journal fans one on every membership change
    ///   (`payload: { participants }` only), and for a room that can land
    ///   ahead of the title-bearing meta — so it parks like any other frame
    ///   instead of passing as "not a room".
    /// - a message frame before any titled meta announces it too — the
    ///   pre-title behaviour, kept so a bridge that never sends a meta
    ///   still gets the /start UX. The one exception: while a start is
    ///   waiting for a session on a particular box, a conversation that
    ///   has not named its box parks until its title does.
    /// - any other frame (session_status, read_marker…) parks the id in
    ///   `pendingAutoOpen` until one of the above arrives.
    /// A verdict, either way, retires the id from the pending set.
    ///
    /// The session opens (`startedHere`) only when it answers a start this
    /// device asked for (`localStartIntents`): the conversation a `start`
    /// RPC named, or the first one born on the box a start was sent to. A
    /// session born with nothing asked for here was started by an agent,
    /// the Coordinator, a routine or another device, and is announced
    /// quietly. A title already wearing the spawned-session marker never
    /// answers a `/start`, whatever was asked for.
    private func considerAutoOpen(_ event: JournalEvent, firstFrame: Bool) {
        if event.type == JournalEventType.convoMeta, let title = event.payload["title"] as? String {
            pendingAutoOpen.remove(event.convoID)
            guard !JournalEventType.isAgentRoomTitle(title) else { return }
            let box = (event.payload["agent_device_id"] as? NSNumber)?.int64Value
            let startedHere = localStartIntents.claimStarted(convoID: event.convoID)
                || (!JournalEventType.isSpawnedSessionTitle(title) && localStartIntents.claim(agentDeviceID: box))
            publishNewConversation(event.convoID, startedHere: startedHere)
        } else if JournalEventType.messageTypes.contains(event.type) {
            let box = (try? store.conversation(id: event.convoID))?.agentDeviceID
            if localStartIntents.claimStarted(convoID: event.convoID) {
                pendingAutoOpen.remove(event.convoID)
                publishNewConversation(event.convoID, startedHere: true)
            } else if box == nil, localStartIntents.awaitsKnownBox() {
                // It has not said which box it is on, and a start is
                // waiting for a session on a particular one: guessing
                // would either open another agent's session or spend the
                // ask the user's own needs. Its title settles it.
                pendingAutoOpen.insert(event.convoID)
            } else {
                pendingAutoOpen.remove(event.convoID)
                publishNewConversation(event.convoID, startedHere: localStartIntents.claim(agentDeviceID: box))
            }
        } else if firstFrame {
            pendingAutoOpen.insert(event.convoID)
        }
    }

    private func setState(_ new: SyncConnectionState) {
        guard new != state else { return }
        if case .catchingUp = new {
            catchUpTimer?.cancel()
            catchUpTimer = stats == nil ? nil : CatchUpTimer(tick: catchUpTick, freezeLimit: catchUpFreezeLimit)
        } else if case .running = new, let timer = catchUpTimer {
            catchUpTimer = nil
            if let seconds = timer.finish() {
                stats?.noteCatchUp(seconds: seconds)
            } else {
                Self.logger.info("catch-up spanned a freeze; left out of the sync stats")
            }
        } else if case .catchingUp = state {
            // Dropped before reaching the head: not a finished catch-up.
            catchUpTimer?.cancel()
            catchUpTimer = nil
        }
        state = new
        for continuation in stateContinuations.values { continuation.yield(new) }
        if case .running = new {
            readyWaiters.forEach { $0.resume() }
            readyWaiters = []
            // Reads made while there was no connection.
            Task { await self.replayQueuedReads() }
            // First time the replay reaches the live cursor. Cleared right
            // after firing so a later reconnect's `.running` transition
            // does not re-invoke the app target's handler.
            if let handler = catchUpCompleteHandler {
                catchUpCompleteHandler = nil
                handler()
            }
            // Caught up with the live cursor: the disk is free again, so the
            // sweeper may run. `runIfDue` is watermark-gated, so the
            // reconnects that also land here cost one `meta` read.
            //
            // R14: this is the replay REACHING the live cursor, which is
            // spec §3.6's `catchUpComplete` rather than literally §3.4's
            // "first catch-up batch applied". Benign — `start()`'s 10 s
            // timer normally fires first, and whichever wins, the other is a
            // no-op against the same watermark.
            if let maintenance {
                Task(priority: .utility) { await maintenance.runIfDue() }
            }
        }
    }

    private func failReadyWaiters(_ error: Error) {
        readyWaiters.forEach { $0.resume(throwing: error) }
        readyWaiters = []
    }

    // MARK: Run loop

    private func runLoop(generation: Int) async {
        while !Task.isCancelled, isCurrent(generation) {
            // Catch-up replay buffer: while `.catchingUp`, frames accumulate
            // here and land via `applyJournalBatch` — one transaction + one
            // observation fire per batch instead of per frame (see that
            // method's doc for why per-frame was slow). Declared outside the
            // `do` so every teardown path (stream end, thrown error) can
            // flush it: the buffered frames are real journal rows, and a
            // link that dies early in every replay would otherwise re-buffer
            // the same head-of-backlog forever without ever advancing the
            // cursor (livelock).
            var replayBuffer: [JournalEvent] = []
            // The token this pass says hello with. A refusal of it means
            // nothing once it has been replaced (an unlock gave this device
            // a new one while the hello was out): the next pass uses the new.
            var helloToken = token
            await parkWhileDatabasesSuspended()
            if Task.isCancelled || !isCurrent(generation) { break }
            do {
                setState(.connecting, generation: generation)
                // A re-sync that is owed comes first: the new snapshot is
                // fetched, then swapped in for the old mirror in one
                // transaction. A failure throws to the backoff below with
                // the old mirror still in place.
                try await rebuildMirrorIfOwed(generation: generation)
                guard !Task.isCancelled, isCurrent(generation) else { return }
                try await coldStartIfNeeded()
                // `endSync()` (or a restart) may have landed during the
                // bootstrap; do not start a hello nobody will use.
                guard !Task.isCancelled, isCurrent(generation) else { return }
                // Every conversation is complete up to here. Idempotent, and
                // also covers a scope that came from settings at launch.
                if syncScope == .forYou { try? store.markForYouStart() }
                let cursor = store.cursor
                helloToken = token
                handshakingGenerations.insert(generation)
                let established: (connection: JournalConnection, headSeq: Int64)
                do {
                    established = try await JournalConnection.establish(
                        connector: connector, wsURL: api.wsURL, token: helloToken, cursor: cursor,
                        archiveSince: archive.helloArchiveSince(), sync: syncScope,
                        unreadMarksSince: unreadMarks.helloUnreadMarksSince())
                } catch {
                    handshakingGenerations.remove(generation)
                    throw error
                }
                handshakingGenerations.remove(generation)
                let (connection, headSeq) = established
                guard helloToken == token else {
                    // Accepted with a token that has since been replaced:
                    // start again with the new one.
                    connection.close()
                    continue
                }
                // `endSync()` cancelled this loop while the handshake ran (it
                // cannot observe cancellation): drop the socket instead of
                // publishing it over the stopped state. Hosts that stop and
                // restart sync as windows come and go can land here.
                if Task.isCancelled || !isCurrent(generation) {
                    connection.close()
                    return
                }
                liveConnection = connection
                writeFailure = nil
                // Fetched over the last socket; this one starts behind them.
                caughtUpViewed.removeAll()
                // Nothing is carried until this socket's own `viewing` op.
                carriedConvoIDs.removeAll()
                scopedReplayDone = false
                credentialSignals?(.accepted)
                // Before the replay: a message the replay brings back is
                // then judged against the archive as the journal has it.
                await archive.applyHello(connection.archiveHello)
                // Also before the replay: the replay's messages then count
                // on top of the marks as the journal has them now.
                await unreadMarks.applyHello(connection.unreadMarksHello)
                // Stopped (and maybe restarted) while the hello was applied:
                // `endSync()` already closed this socket, and the loop that
                // owns the live one is another.
                guard isCurrent(generation) else { connection.close(); return }
                publishCoordinatorHello(connection.coordinatorHello, headSeq: headSeq)
                attempt = 0
                // Read state: register this device as a seen-range reporter
                // before anything else on the socket, so the journal stops
                // counting this device's `read_marker` (sent when a chat
                // opens) as "seen everything". An older journal answers an
                // advisory error, which is ignored.
                try? await connection.send(Self.seenRegistrationOp(
                    viewedConvoID: viewers.last?.convoID, coordinator: connection.coordinatorHello))
                if !viewers.isEmpty {
                    await send(viewing: viewingOp())
                }
                // Ack cursor progress on every connect: a dead socket can't
                // take a final flush, so the only place to guarantee the
                // server's stored device cursor isn't stale by more than one
                // reconnect's worth of frames is right after establishing
                // the next one.
                if store.cursor > 0 {
                    try? await connection.send(.ack(cursor: store.cursor))
                }
                // Stopped (and maybe restarted) during the sends above: the
                // state below belongs to the loop that owns the live socket.
                guard isCurrent(generation) else { connection.close(); return }
                refreshSummariesTask?.cancel()
                if refreshesSummariesOnConnect {
                    refreshSummariesTask = Task { await self.refreshSummaries() } // title/state stopgap (spec §7 ask 4)
                } else {
                    // Whatever this socket missed is not in the summaries:
                    // the list's next appearance must fetch them, however
                    // recently the last fetch was.
                    lastSummaryRefresh = nil
                    summaryInvalidations += 1
                }
                // Fresh socket: everything unconfirmed is eligible to resend
                // once (idem-dedup'd server-side), including messages queued
                // while offline. Kicked as a child task so the frame loop
                // below starts consuming immediately.
                readMarkersThisConnection.removeAll()
                sentOnThisConnection.removeAll()
                sendOrderThisConnection.removeAll()
                mediaSendsThisConnection.removeAll()
                confirmationWaits.removeAll()
                Task { await self.flushOutbox() }
                // Queued attachments not uploaded yet start now; the ones
                // already uploaded go out with the flush above.
                mediaUploadFailures = 0
                Task { await self.uploadQueuedMedia() }
                // Socket is up: either we're already caught up, or the
                // server is about to replay the backlog. The latter is
                // "loading history", not "connecting" — the distinction
                // matters after a long offline stretch, where the replay
                // can take visible seconds and a "Connecting…" banner
                // reads as a connection that never completes.
                setState(store.cursor >= headSeq ? .running : .catchingUp, generation: generation)
                // Behind: the chats on screen first, over HTTP, while the
                // replay below brings everything else.
                replayHead = (connection.id, headSeq)
                for convoID in Set(viewers.map(\.convoID)) { startOpenScreenFetch(convoID) }

                lastFrameAt = ContinuousClock.now
                let watchdog = Task {
                    var misses = 0
                    while !Task.isCancelled {
                        try? await Task.sleep(for: pingInterval)
                        if Task.isCancelled { return }
                        // A frame within the last interval already proves
                        // the socket is alive — don't wake the radio just
                        // to hear a pong we effectively already have.
                        if let last = lastFrameAt, ContinuousClock.now - last < pingInterval {
                            misses = 0
                            continue
                        }
                        do {
                            try await connection.ping(timeout: Self.watchdogPingTimeout)
                            misses = 0
                        } catch {
                            misses += 1
                            if misses >= 2 { connection.close(); return }
                        }
                    }
                }
                defer { watchdog.cancel() }
                let sendProbe = Task { await self.probeUnconfirmedSends(on: connection) }
                defer { sendProbe.cancel() }

                var appliedSinceAck: Int64 = 0
                // Batches flush by size OR elapsed time, so a slow link
                // still renders progressively instead of stalling on a
                // half-full buffer.
                var lastReplayFlush = ContinuousClock.now
                frameLoop: for try await frame in connection.frames() {
                    lastFrameAt = ContinuousClock.now
                    // Kept set: the teardown must not write later frames
                    // either. The next socket clears it.
                    if let failure = writeFailure { throw failure }
                    switch frame {
                    case .journal(let event):
                        // Backlog frame mid-catch-up: buffer it. The
                        // publish-new-conversation path below is gated on
                        // `.running` anyway, so batching these frames skips
                        // no behavior — only the per-frame commit.
                        if case .catchingUp = state, event.seq < headSeq {
                            replayBuffer.append(event)
                            if replayBuffer.count < Self.replayBatchSize,
                               ContinuousClock.now - lastReplayFlush < Self.replayFlushInterval {
                                continue
                            }
                            appliedSinceAck += try await applyReplayBatch(replayBuffer, connection: connection)
                            replayBuffer.removeAll(keepingCapacity: true)
                            lastReplayFlush = ContinuousClock.now
                            if appliedSinceAck >= 50 {
                                try? await connection.send(.ack(cursor: store.cursor))
                                appliedSinceAck = 0
                            }
                            continue
                        }
                        // First frame at/past headSeq (or a state change)
                        // while frames are still buffered: flush the buffer
                        // together with this frame, then promote to
                        // `.running` — the same boundary the single-frame
                        // path hits below.
                        if !replayBuffer.isEmpty {
                            replayBuffer.append(event)
                            appliedSinceAck += try await applyReplayBatch(replayBuffer, connection: connection)
                            replayBuffer.removeAll(keepingCapacity: true)
                            lastReplayFlush = ContinuousClock.now
                            if appliedSinceAck >= 50 {
                                try? await connection.send(.ack(cursor: store.cursor))
                                appliedSinceAck = 0
                            }
                            if store.cursor >= headSeq { setState(.running, generation: generation) }
                            continue
                        }
                        // Propagate a throw (disk full, sqlite I/O error) rather than
                        // swallowing it: the cursor is only advanced inside the same
                        // transaction as a successful write (JournalStore.applyJournal),
                        // so on failure it's untouched, and letting the error escape
                        // this loop routes to the catch below → close → backoff →
                        // reconnect from that unchanged cursor. Swallowing it here
                        // instead would leave the loop discarding frames on a live
                        // socket forever (silent wedge in .connecting), and — worse —
                        // if a later frame then applied successfully, the cursor would
                        // jump past the failed seq and the server would never resend
                        // it (it only replays above the acked cursor).
                        //
                        // `false` (duplicate, seq <= cursor) is a legitimate no-op:
                        // it must not count toward the ack batch.
                        // Whether this convo had no row before this frame —
                        // read before applyJournal creates one. Only the
                        // first-ever frame of a convo sees `false`, so this
                        // is true exactly once per new conversation.
                        let isNewConvo = (try? store.conversationExists(event.convoID)) == false
                        if case .running = state, !isNewConvo, !appliesLiveFrameAtOnce(event) {
                            try await bufferLiveFrame(event, connection: connection)
                            continue
                        }
                        // Whatever is applied on its own lands after the
                        // frames buffered before it, in journal order.
                        try await flushLiveBuffer(connection: connection)
                        // A timed write may have failed while that flush
                        // waited on its ack.
                        if let failure = writeFailure { throw failure }
                        // Note: delivery-confirmed outbox deletion happens
                        // INSIDE applyJournal's transaction (atomic with the
                        // row insert) — see JournalStore.applyJournal.
                        if try store.applyJournal(event) {
                            didApply(event)
                            stats?.noteEvents(1)
                            appliedSinceAck += 1
                            if appliedSinceAck >= 50 {
                                try? await connection.send(.ack(cursor: store.cursor))
                                appliedSinceAck = 0
                            }
                            // Surface a conversation the bridge just created
                            // while we're live (e.g. the user sent /start).
                            // Gated on `.running`: during the initial
                            // catch-up burst state is still `.connecting`, so
                            // a reconnect that replays new-since-offline convos
                            // announces nothing — only ones born while the
                            // user is actively connected are, and of those
                            // only one this device asked for opens itself
                            // (`considerAutoOpen`).
                            // Subagent children are silent (spec §6): they
                            // must never yank the user into a sub-chat via
                            // auto-open. Two guards, because the parent
                            // linkage is learned ONLY from the child's
                            // convo_meta and that frame can be applied AFTER
                            // a routed text/tool/status frame for the same
                            // child (the ordering hole that shipped the bug —
                            // the row then exists with parent_convo_id still
                            // NULL and the Mac yanked selection into the
                            // just-started sub-chat):
                            //   1. structural — a child convo id is always
                            //      `<parent>:sub:<agentId>` (the bridge's
                            //      CHILD_CONVO_INFIX). This holds no matter
                            //      which of the child's frames arrives first,
                            //      so it closes the race by construction.
                            //   2. semantic — the learned parent linkage,
                            //      kept as the forward-compatible filter.
                            //   3. agent-chat rooms — born by an agent's
                            //      `agent_chat_start`, never by the user, and
                            //      recognisable only by the room marker on the
                            //      title their `convo_meta` carries (which is
                            //      not always the first frame: the bridge's
                            //      session_status can land ahead of it). So
                            //      the verdict waits for the title — see
                            //      `considerAutoOpen`. Auto-opening a room
                            //      yanked the Mac into it the instant it
                            //      existed and marked its consent card read
                            //      before the user had seen it (2026-09-06).
                            if isNewConvo, case .running = state,
                               !event.convoID.contains(JournalEventType.childConvoInfix),
                               (try? store.parentConvoID(of: event.convoID)) == nil {
                                considerAutoOpen(event, firstFrame: true)
                            } else if !isNewConvo, pendingAutoOpen.contains(event.convoID) {
                                considerAutoOpen(event, firstFrame: false)
                            }
                        }
                        if store.cursor >= headSeq { setState(.running, generation: generation) }
                    case .ephemeral(let update):
                        for (_, entry) in ephemeralContinuations where entry.convoID == update.convoID {
                            entry.continuation.yield(update)
                        }
                    case .activity(let update):
                        for (_, entry) in activityContinuations where entry.convoID == update.convoID {
                            entry.continuation.yield(update)
                        }
                    case .snapshotRequired:
                        // Gap too large to replay (server valve): the mirror
                        // has to be rebuilt from `/snapshot`. It is NOT
                        // wiped here. The old conversations stay on screen
                        // until the new snapshot has been fetched, and are
                        // then replaced in one transaction
                        // (`rebuildMirrorIfOwed`): on a poor connection the
                        // fetch can fail many times, and an app emptied
                        // first would stay empty until one succeeded.
                        //
                        // Killed before the rebuild: the next launch says
                        // hello with the same cursor and is told
                        // `snapshot_required` again.
                        Self.logger.warning("snapshot_required: replay gap too large — rebuilding the local mirror (cursor \(self.store.cursor, privacy: .public))")
                        // The server sends snapshot_required instead of a
                        // replay, so these should already be empty; nothing
                        // from this socket is worth landing on a mirror
                        // about to be replaced.
                        replayBuffer.removeAll()
                        dropLiveBuffer()
                        mirrorRebuildOwed = true
                        // Force the reconnect rather than relying on the
                        // server closing the socket right after this frame:
                        // later journal frames must not apply on top of the
                        // stale cursor. Breaking here falls through to the
                        // same close/backoff/reconnect path as every other
                        // exit from this loop, and the next pass rebuilds
                        // before it says hello.
                        break frameLoop
                    case .toolStream(let update):
                        for (_, entry) in toolStreamContinuations where entry.convoID == update.convoID {
                            entry.continuation.yield(update)
                        }
                    case .sessionStatus(let update):
                        if let held = lastSessionStatus[update.convoID] {
                            lastSessionStatus[update.convoID] = SessionStatusUpdate(
                                convoID: update.convoID,
                                model: update.model ?? held.model,
                                context: update.context ?? held.context,
                                limits: update.limits ?? held.limits,
                                email: update.email ?? held.email,
                                taskRef: update.taskRef ?? held.taskRef,
                                workdir: update.workdir ?? held.workdir,
                                vitals: update.vitals ?? held.vitals,
                                modelOptions: update.modelOptions ?? held.modelOptions,
                                effortLevels: update.effortLevels ?? held.effortLevels,
                                // `.cleared` is a value, not nil, so this
                                // `??` carries the clear into the cache
                                // rather than skipping it as an absent
                                // field — a client attaching after a
                                // restart must not be replayed the level
                                // the bridge just disowned.
                                effort: update.effort ?? held.effort
                            )
                        } else {
                            lastSessionStatus[update.convoID] = update
                        }
                        for (_, entry) in sessionStatusContinuations where entry.convoID == update.convoID {
                            entry.continuation.yield(update)
                        }
                    case .rpcResponse(let response):
                        resumeRPC(response)
                    case .error(let code, let ref, let requestID, let detail):
                        // Correlated RPC errors resume their waiter; a
                        // rejected send op fails its outbox row; other
                        // post-hello control frames are advisory.
                        if let requestID {
                            failRPC(requestID: requestID, code: code, detail: detail)
                        } else if ref == "send" {
                            handleSendRejected(code: code, detail: detail)
                        }
                    case .deviceMeta(let id, let name, let tagChar, let tagCharKnown):
                        // A device's name or tag character changed elsewhere
                        // — patch the local roster so open chat lists
                        // relabel without waiting for the next snapshot.
                        try? store.applyDeviceMeta(id: id, name: name, tagChar: tagChar,
                                                   tagCharKnown: tagCharKnown)
                    case .boxStatus(let deviceID, let status):
                        for c in boxStatusContinuations.values { c.yield((deviceID: deviceID, status: status)) }
                    case .boxLock(let deviceID, let lock):
                        for c in boxLockContinuations.values { c.yield((deviceID: deviceID, lock: lock)) }
                    case .accountPanic(let on, let lock):
                        // The journal closes the socket next: with a
                        // "revoked" error when it signed this device out
                        // (the app must say the account is locked, not
                        // that the device was signed out elsewhere), an
                        // ordinary close when it froze it.
                        if on { credentialSignals?(.accountLocked(lock)) }
                    case .notify(let settings):
                        for c in notifyContinuations.values { c.yield(settings) }
                    case .defaults(let defaults):
                        for c in defaultsContinuations.values { c.yield(defaults) }
                    case .boxDefaults(let update):
                        for c in boxDefaultsContinuations.values { c.yield(update) }
                    case .settings(let settings):
                        for c in userSettingsContinuations.values { c.yield(settings) }
                    case .pins(let pins):
                        for c in pinsContinuations.values { c.yield(pins) }
                    case .archive(let delta):
                        await archive.apply(delta)
                    case .unreadMarks(let delta):
                        await unreadMarks.apply(delta)
                    case .sharedMission(let signal):
                        for c in sharedMissionContinuations.values { c.yield(signal) }
                    case .cursor(let seq):
                        guard connection.syncHello == .forYou else { break }
                        // A `forYou` replay is over. Its frames skip most
                        // seqs, so land what it buffered, then take the head
                        // it reached as the cursor.
                        if !replayBuffer.isEmpty {
                            appliedSinceAck += try await applyReplayBatch(replayBuffer, connection: connection)
                            replayBuffer.removeAll(keepingCapacity: true)
                            lastReplayFlush = ContinuousClock.now
                        }
                        // The head can be past `headSeq` (the bridge wrote
                        // while the replay ran), so frames after `headSeq`
                        // may be waiting as live ones: land them before the
                        // cursor passes them, or they would read as already
                        // written and be lost.
                        try await flushLiveBuffer(connection: connection)
                        if let failure = writeFailure { throw failure }
                        try store.advanceCursor(to: seq)
                        scopedReplayDone = true
                        try? await connection.send(.ack(cursor: store.cursor))
                        appliedSinceAck = 0
                        if store.cursor >= headSeq { setState(.running, generation: generation) }
                        // The replay never carries the chats on screen.
                        for convoID in Set(viewers.map(\.convoID)) { startConversationCatchUp(convoID) }
                    case .helloOK, .unknownControl:
                        break // post-hello control frames are advisory
                    }
                }
                // Stream ended (server closed the socket): land whatever the
                // replay buffered before the cut. The next connect's hello
                // acks the advanced cursor, so the server resumes past it.
                flushReplayBufferOnTeardown(&replayBuffer)
                guard isCurrent(generation) else { return }
            } catch JournalConnectionError.authRejected where helloToken != token {
                // The old token was refused after it was replaced: say
                // hello again at once with the new one.
                flushReplayBufferOnTeardown(&replayBuffer)
                guard isCurrent(generation) else { return }
                liveConnection = nil
                continue
            } catch JournalConnectionError.authRejected {
                flushReplayBufferOnTeardown(&replayBuffer)
                guard isCurrent(generation) else { return }
                Self.logger.warning("server rejected auth — stopping sync (signed out by server)")
                liveConnection = nil
                setState(.offline(reason: "Signed out by server"))
                failReadyWaiters(JournalSyncError.authRevoked)
                failAllRPC(RPCRequestError.offline)
                runTask = nil
                stoppedByRejection = true
                credentialSignals?(.rejected)
                return
            } catch JournalConnectionError.accountLocked where helloToken != token {
                flushReplayBufferOnTeardown(&replayBuffer)
                guard isCurrent(generation) else { return }
                liveConnection = nil
                continue
            } catch JournalConnectionError.accountLocked(let lock) {
                flushReplayBufferOnTeardown(&replayBuffer)
                guard isCurrent(generation) else { return }
                // The token still exists but the account is locked. The
                // journal does not say when the lock is cleared, so keep
                // trying at the backoff's pace.
                Self.logger.warning("server refused the hello: account locked")
                credentialSignals?(.accountLocked(lock))
            } catch {
                flushReplayBufferOnTeardown(&replayBuffer)
                guard isCurrent(generation) else { return }
                // Fall through to backoff — but never silently: the
                // 2026-07-13 phone incident sat in this loop for 90
                // minutes (proxy refusing the ws upgrade) with nothing in
                // the persisted log. Backoff paces this to at most ~1
                // line/min at steady state.
                Self.logger.warning("connect/stream failed (attempt \(self.attempt + 1, privacy: .public)): \(String(describing: error), privacy: .public)")
            }
            // A stopped loop must not close the connection a newer one now
            // owns, fail its RPCs or flip its state.
            guard isCurrent(generation) else { return }
            liveConnection?.close()
            liveConnection = nil
            // The relay is stateless — an in-flight request's answer cannot
            // arrive on the next socket, so fail the waiters now rather
            // than leaving them to their timeouts.
            failAllRPC(RPCRequestError.offline)
            if Task.isCancelled { return }
            if pathChangeReconnect {
                // Engine-initiated rebind after a network-path change: the
                // network is usable (the monitor said so), so reconnect
                // immediately and stay in `.connecting` — flashing the red
                // offline banner for a deliberate sub-second reconnect
                // reads as the app being broken. If the reconnect then
                // genuinely fails, the next loop iteration lands in the
                // normal offline/backoff path (the flag is already cleared).
                pathChangeReconnect = false
                setState(.connecting, generation: generation)
                continue
            }
            setState(.offline(reason: nil), generation: generation)
            await backoff()
        }
    }

    private func coldStartIfNeeded() async throws {
        guard store.cursor == 0, (try? store.conversations().isEmpty) != false else { return }
        let snapshot = try await api.snapshot(since: "")
        try store.applyColdSnapshot(snapshot.conversations, headSeq: snapshot.seq, listVersion: snapshot.listVersion)
        try store.replaceAgents(snapshot.agents)
        // A cold bootstrap means the replay gap (if any) was unbridgeable —
        // events between the local index's last look at each conversation
        // and the snapshot head were never live-indexed. The server covers
        // search now; the index's old backfill bookkeeping is cleared so it
        // never claims coverage the index does not have. Best-effort.
        await resetSearchBackfill()
    }

    private func backoff() async {
        attempt += 1
        let capped = min(backoffBaseSeconds * pow(2, Double(attempt - 1)), 60)
        let jittered = capped * Double.random(in: 0.8...1.2)
        let sleeper = Task { _ = try? await Task.sleep(for: .seconds(jittered)) }
        backoffSleeper = sleeper
        await sleeper.value // nudge() cancels this → immediate retry
        backoffSleeper = nil
    }

    /// Max frames per catch-up batch. Big enough that a multi-thousand-frame
    /// backlog costs tens of commits instead of thousands; small enough that
    /// each observation re-fire (full chat-list + open-timeline re-query)
    /// stays a visible-progress heartbeat rather than one monolithic pause.
    private static let replayBatchSize = 250
    /// Max time a buffered frame waits before being flushed — on a slow link
    /// the batch fills slowly, and without this bound the UI would sit on
    /// "Loading messages…" showing nothing until 250 frames trickled in.
    private static let replayFlushInterval: Duration = .milliseconds(200)

    /// Applies a buffered catch-up batch in one store transaction, then runs
    /// the per-event side effects for the frames that actually wrote.
    /// Returns the applied count (duplicates excluded — they must not count
    /// toward the ack batch, same as the single-frame path).
    ///
    /// On a thrown batch (all-or-nothing, fully rolled back) this salvages
    /// the prefix one-by-one via `applyJournal`, preserving the single-frame
    /// path's exactly-once shape: everything before the failing seq lands
    /// and is acked-able, the cursor stops right before the failure, and the
    /// throw still escapes to the reconnect path.
    private func applyReplayBatch(_ batch: [JournalEvent], connection: JournalConnection) async throws -> Int64 {
        if let writeFailure { throw writeFailure }
        var applied: [JournalEvent]
        do {
            applied = try store.applyJournalBatch(batch)
        } catch {
            applied = []
            do {
                for event in batch {
                    if try store.applyJournal(event) { applied.append(event) }
                }
            } catch let salvageError {
                // Recorded before the ack suspends: a write that runs
                // meanwhile (a frame written at once, a timed write) must
                // not land past the frame that failed.
                writeFailure = salvageError
                didApplyBatch(applied)
                try? await connection.send(.ack(cursor: store.cursor))
                throw salvageError
            }
            // Whole batch salvaged one-by-one (the batch throw was
            // transient): fall through to the normal side-effect pass.
        }
        didApplyBatch(applied)
        stats?.noteEvents(applied.count)
        return Int64(applied.count)
    }

    /// Teardown-path flush (stream end, thrown error): best-effort batch
    /// apply with no salvage and no ack — the connection is gone or going,
    /// and the next connect's hello acks whatever cursor this landed. A
    /// failed apply here just leaves the cursor where it was; the reconnect
    /// replays the same frames.
    private func flushReplayBufferOnTeardown(_ buffer: inout [JournalEvent]) {
        if !buffer.isEmpty {
            if let applied = try? store.applyJournalBatch(buffer) {
                didApplyBatch(applied)
            }
            buffer.removeAll()
        }
        // Live frames come after the replay's, so they land second, unless
        // a timed write of earlier ones failed: then none may land, or the
        // cursor would pass the lost ones. The journal replays them all.
        let live = liveBuffer
        dropLiveBuffer()
        if writeFailure == nil, !live.isEmpty, let applied = try? store.applyJournalBatch(live) {
            didApplyBatch(applied)
            stats?.noteEvents(applied.count)
        }
    }

    // MARK: Live frames written together

    /// How long a live frame may wait to be written with the ones after it.
    /// A phone that only follows the tracker takes in thousands of frames a
    /// day while it is open; written one transaction each, every frame cost
    /// over ten times the disk writes of the same frames written together.
    static let liveFlushDelay: Duration = .seconds(1)
    /// A buffer this full is written at once.
    static let liveBatchMax = 200

    /// Whether a live frame is written as it arrives rather than with the
    /// next group: one the user is looking at (an open conversation), one
    /// this device sent (its echo confirms the send and clears the outbox),
    /// and one a pending auto-open is waiting on. The rest (tracker and
    /// mission markers, status and titles of conversations not on screen)
    /// shows nowhere a second's delay can be seen.
    private func appliesLiveFrameAtOnce(_ event: JournalEvent) -> Bool {
        event.sender == ownSender
            || viewers.contains(where: { $0.convoID == event.convoID })
            || pendingAutoOpen.contains(event.convoID)
    }

    private func bufferLiveFrame(_ event: JournalEvent, connection: JournalConnection) async throws {
        liveBuffer.append(event)
        if liveBuffer.count >= Self.liveBatchMax {
            try await flushLiveBuffer(connection: connection)
            return
        }
        guard liveFlushTask == nil else { return }
        liveFlushTask = Task { [weak self] in
            try? await Task.sleep(for: Self.liveFlushDelay)
            guard !Task.isCancelled else { return }
            await self?.flushLiveBufferOnTimer()
        }
    }

    /// The timer's flush, on the socket that is live now (a teardown writes
    /// or drops the buffer and cancels the timer, so a buffer is always the
    /// live socket's). A failed write closes the socket: the frame loop
    /// then takes the same reconnect path as a failed single write, and the
    /// journal replays the frames from the unchanged cursor.
    private func flushLiveBufferOnTimer() async {
        liveFlushTask = nil
        await flushLiveBufferOffLoop()
    }

    /// Writes the buffer outside the frame loop (the timer, a chat coming
    /// on screen) on the socket that is live now.
    private func flushLiveBufferOffLoop() async {
        guard let connection = liveConnection else { return }
        do {
            try await flushLiveBuffer(connection: connection)
        } catch {
            // The salvage's ack can outlast the socket: once the next one is
            // up, its replay starts from the unchanged cursor, and a failure
            // recorded now would refuse it.
            guard liveConnection?.id == connection.id else { return }
            Self.logger.warning("live batch write failed, reconnecting: \(error.localizedDescription, privacy: .public)")
            writeFailure = error
            connection.close()
        }
    }

    /// Writes the buffered live frames in one transaction, runs their side
    /// effects, and acks the cursor they reached.
    private func flushLiveBuffer(connection: JournalConnection) async throws {
        guard !liveBuffer.isEmpty else { return }
        let batch = liveBuffer
        dropLiveBuffer()
        let applied = try await applyReplayBatch(batch, connection: connection)
        if applied > 0 {
            try? await connection.send(.ack(cursor: store.cursor))
        }
    }

    private func dropLiveBuffer() {
        liveBuffer.removeAll()
        liveFlushTask?.cancel()
        liveFlushTask = nil
    }

    /// Side effects owed to every frame that actually wrote (apply returned
    /// `true`). Kept out of the duplicate path on purpose: a REPLAYED frame
    /// (seq <= cursor, apply no-ops) must not retire a live media-send slot
    /// whose blobRef collides with the replayed one (bugbot "Media confirm
    /// ignores duplicate guard").
    private func didApply(_ event: JournalEvent) {
        appliedEventCount += 1
        publishItemMarker(event)
        publishMissionMarker(event)
        publishMemoryMarker(event)
        publishRoutineMarker(event)
        publishCoordinatorEvent(event)
        confirmMediaSendIfNeeded(event)
        indexForSearch(event)
    }

    /// Batch form of `didApply` for the replay paths: media confirms run
    /// per-event as before, but search indexing collapses into a single
    /// `indexBatch` call — one write transaction and one Task for the whole
    /// batch instead of one of each per frame.
    private func didApplyBatch(_ events: [JournalEvent]) {
        guard !events.isEmpty else { return }
        appliedEventCount += events.count
        for event in events {
            publishItemMarker(event); publishMissionMarker(event); publishMemoryMarker(event)
            publishRoutineMarker(event); publishCoordinatorEvent(event); confirmMediaSendIfNeeded(event)
        }
        guard let search else { return }
        let indexedAt = Date()
        let entries = events.compactMap { $0.searchIndexEntry(now: indexedAt) }
        guard !entries.isEmpty else { return }
        Task { try? await search.indexBatch(entries) }
    }

    /// A delivered media send retires its rejection-FIFO slot the moment
    /// its own-sender file/image frame echoes the blobRef back — see
    /// confirmMediaSend.
    private func confirmMediaSendIfNeeded(_ event: JournalEvent) {
        if event.sender == ownSender,
           event.type == JournalEventType.file || event.type == JournalEventType.image,
           let blobRef = event.payload["blob_ref"] as? String {
            confirmMediaSend(blobRef: blobRef)
        }
    }

    private func indexForSearch(_ event: JournalEvent) {
        guard let search else { return }
        // What gets indexed lives in `JournalEvent.searchIndexEntry(now:)`
        // (shared with paginateBackward) so the feeders can't drift — see
        // SearchIndexing.swift.
        guard let entry = event.searchIndexEntry() else { return }
        Task { try? await search.indexBatch([entry]) }
    }
}
