import Foundation
import Observation
import MatronEvents
import MatronModels
import MatronJournal

/// Backs the item detail sheet: one item, its comments, and the local
/// outbox of comments/creates still in flight. Writes go through
/// `ItemsSyncing`, which owns the outbox and refetch coalescing — this view
/// model calls `refreshItem` after every mutating action without worrying
/// about de-duping concurrent calls.
@MainActor @Observable
public final class ItemDetailViewModel {
    public let itemID: String
    public private(set) var item: TrackerItem? { didSet { reportSeen(); scheduleWorkingLapse() } }
    public private(set) var comments: [TrackerComment] = [] { didSet { reportSeen(); subscribeCommentConversations() } }
    public private(set) var pendingComments: [ItemOutboxRecord] = [] {
        // A reply withdrawn here stays hidden even if a snapshot taken before
        // its row was deleted is delivered after (`cancelPendingReply`).
        didSet {
            if !withdrawnOutboxIDs.isEmpty, pendingComments.contains(where: { withdrawnOutboxIDs.contains($0.localID) }) {
                pendingComments.removeAll { withdrawnOutboxIDs.contains($0.localID) }
            }
        }
    }
    /// Outbox replies Cancel has withdrawn (or is withdrawing) on this view
    /// model, by local id.
    private var withdrawnOutboxIDs: Set<String> = []
    public var draft = "" { didSet { saveBox() } }
    /// Files dropped, pasted or picked into the reply composer but not yet
    /// sent, in the order they were added — the same tray the chat composer
    /// keeps (`ComposerViewModel.stagedAttachments`). They leave with the
    /// typed text as ONE comment on Send (`submitComment()`), rather than
    /// each posting on arrival as its own bodiless comment.
    public private(set) var stagedAttachments: [StagedAttachment] = [] { didSet { saveBox() } }
    public var error: String?
    /// Replies between Send and the thread showing them, oldest first. Send
    /// clears the field and tray at the tap (as chat does), and a reply
    /// is queued (after its uploads, where the sync keeps no files) before
    /// the outbox stream shows it — without these it would be visible
    /// nowhere in between.
    /// Hosts draw each as a "Sending…" row at the end of the thread. A list,
    /// not one slot: as in chat, the next reply can be sent while an
    /// earlier one is still settling, and each is settled by its own id.
    public private(set) var sendingReplies: [SendingReply] = []

    /// Hands each queued sending row over to whatever now shows its reply.
    /// Runs after queueing and on every outbox/comments stream delivery;
    /// each reply is judged by its OWN id:
    /// - the outbox stream has delivered its row → the pending row shows it;
    /// - the store still has its row but the stream hasn't caught up (or
    ///   delivered a stale, pre-insert snapshot) → keep showing it;
    /// - the store no longer has its row → the drain posted it (the row's
    ///   delete and the comment's insert are one transaction; a poison
    ///   drop writes nothing): show the store's thread and let the row go
    ///   in the same update, so the reply never vanishes or doubles.
    /// Replies still uploading are left alone.
    private func settleSendingReplies() {
        guard sendingReplies.contains(where: \.isQueued) else { return }
        let shown = Set(pendingComments.map(\.localID))
        let stored = (try? store.itemOutboxRows(itemID: itemID)).map { Set($0.map(\.localID)) }
        var posted = false
        sendingReplies.removeAll { reply in
            guard reply.isQueued else { return false }
            if shown.contains(reply.localID) { return true }
            if stored?.contains(reply.localID) == true { return false }
            posted = true
            return true
        }
        if posted, let fresh = try? store.comments(itemID: itemID) { comments = fresh }
    }

    private func removeSendingReply(_ localID: String) {
        sendingReplies.removeAll { $0.localID == localID }
    }

    public struct SendingReply: Equatable, Sendable {
        public let localID: String
        public let body: String
        public let attachmentCount: Int
        /// The cancelled reply this one stands in for, if it is an edit.
        public var replaces: String?
        /// In the outbox (not just uploading) — only then can it settle.
        public internal(set) var isQueued = false
    }
    /// True while a write is in flight. A count, not a flag: a voice note
    /// stopped from the app-wide indicator can go out while a typed reply
    /// is still uploading, and the first to finish must not report the
    /// other as done.
    public var isBusy: Bool { busyCount > 0 }
    private var busyCount = 0
    /// The size of the thread once the opening `refreshItem` has completed
    /// — `nil` until then (Bugbot, PR #198). `ItemDetailView` uses it to
    /// tell the opening load apart from a new reply: growth whose starting
    /// count is below this number is the load (or a stale replay of it)
    /// and must not drag an unread thread to its end. Set on completion
    /// whether or not the refetch succeeded: a failed refetch leaves the
    /// cached thread as the thread. The refetch is awaited to its end even
    /// when coalesced with one already in flight, `comments` is read
    /// straight from the store before this is set, and the comments stream
    /// is re-subscribed so a pre-refetch snapshot still in flight on the
    /// old subscription can never overwrite the loaded thread.
    public private(set) var loadedCommentCount: Int?
    /// The spawn consent ask this item mirrors — `nil` unless
    /// the item carries a `matron://consent/spawn/<id>` link. Re-derived
    /// whenever the item, its thread, or the origin conversation's consent
    /// rows change: the journal closes the item right after appending the
    /// ask's `spawn_outcome`, and the card itself may sync after the item
    /// was opened.
    public private(set) var spawnConsent: ItemSpawnConsent?

    private let store: any ItemsStoreReading
    private let api: any ItemsProviding
    private let sync: any ItemsSyncing
    /// Signs the taps that need an approval key (step-up items and
    /// follow-up questions). Set by the app; without it such a tap is
    /// refused with a sentence rather than sent unsigned.
    public var approvalSigner: ApprovalSigner?
    /// The chat asks still waiting on the user, where Approve on a chat
    /// ask aimed at a protected box finds the message it signs over. Set
    /// by the app; without it such an Approve sends the user to the card.
    public var chatAsks: (any AgentChatPendingReading)?
    /// The origin conversation's consent rows — the card's own payload and
    /// its outcome. Optional so existing call sites construct unchanged; a
    /// view model without it draws no card and so never answers.
    private let events: (any ConsentEventsReading)?
    /// The latest rows from `events` for `consentConvoID`, kept by the
    /// subscription below so every re-derivation reads the same snapshot.
    private var consentRows: [JournalEvent] = []
    private var consentConvoID: String?
    private var consentTask: Task<Void, Never>?
    /// Answers the ask. Optional for the same reason `ChatViewModel`'s is:
    /// with nothing wired, the card renders read-only rather than offering
    /// buttons that would do nothing.
    private let agentSpawn: (any AgentSpawnAnswering)?
    /// The in-flight answer's state (`.sending`, a `.failed` message, or the
    /// synthetic resolution a 409 settles the card with). In memory only,
    /// like `ChatViewModel.agentSpawnTransientStates`: an interrupted send
    /// must come back answerable, and a real resolution comes from the
    /// store, not from here.
    private var spawnTransient: AgentSpawnCardState?
    private var tasks: [Task<Void, Never>] = []
    private var commentsTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?

    public init(itemID: String, store: any ItemsStoreReading, api: any ItemsProviding, sync: any ItemsSyncing,
                events: (any ConsentEventsReading)? = nil, agentSpawn: (any AgentSpawnAnswering)? = nil,
                seen: SeenTracker? = nil,
                queuedCards: (any QueuedRepliesReading)? = nil, queuedRelease: (any QueuedReplySending)? = nil,
                queuedFollow: (any QueuedRepliesFollowing)? = nil,
                contextStore: (any ItemContextReading)? = nil,
                refreshMission: (@Sendable (String) async -> Void)? = nil,
                sessionLiveness: (any SessionStateLiveness)? = nil,
                unsentReplies: UnsentReplyStore? = nil,
                isStandIn: Bool = false,
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.itemID = itemID; self.store = store; self.api = api; self.sync = sync
        self.events = events; self.agentSpawn = agentSpawn; self.seen = seen
        self.queuedCards = queuedCards; self.queuedRelease = queuedRelease
        if let queuedFollow { self.originFollow = OriginConversationFollow(queuedFollow) } else { self.originFollow = nil }
        self.contextStore = contextStore; self.refreshMission = refreshMission
        self.sessionLiveness = sessionLiveness
        self.now = now
        self.unsentReplies = unsentReplies
        self.unsentEpoch = unsentReplies?.epoch ?? 0
        self.isStandIn = isStandIn
        if !isStandIn { loadSavedBox() }
        loadedBox = true
    }

    /// Reads the item's saved box into the reply.
    private func loadSavedBox() {
        guard let saved = unsentReplies?.reply(for: .item(itemID)) else { return }
        draft = saved.text
        stagedAttachments = saved.attachments
    }

    /// Made only to send a voice note again after a restart, while no page
    /// shows the item: it starts empty, never saves the box, and a failure
    /// goes back to the item's box (`giveBack`), so the note never carries
    /// or duplicates what is waiting there.
    private let isStandIn: Bool
    /// Set by `stop()`: a later `start()` reads the saved box again.
    private var hasStopped = false

    // MARK: Unsent reply

    /// Keeps the reply box on disk (text and staged files), so leaving the
    /// item, or the app restarting, never loses a reply that hasn't been
    /// sent. `nil` in tests and previews that don't need it: the box then
    /// lives in memory only and `stop()` deletes its files.
    private let unsentReplies: UnsentReplyStore?
    private let unsentEpoch: Int
    /// Set once `init` has read the saved box, so reading it doesn't
    /// write it straight back.
    private var loadedBox = false
    private var unsentPlace: UnsentReplyStore.Place { .item(itemID) }

    /// Saves the box after every change. While Edit has a queued reply's
    /// text in the box, what was typed before Edit is saved instead: that
    /// is what comes back if the edit is never sent.
    private func saveBox() {
        guard loadedBox, !isStopped, !isStandIn, let unsentReplies else { return }
        // Another page shows this item now: that page owns the saved box.
        if let live = unsentReplies.box(for: unsentPlace), live !== self { return }
        let text = editingQueuedReplyID != nil ? preEditDraft : draft
        let box = UnsentReplyStore.merge(heldDuringEdit, into: UnsentReply(text: text, attachments: stagedAttachments))
        unsentReplies.save(box, for: unsentPlace, epoch: unsentEpoch)
    }

    /// A reply that came back while the box held an edit (`isEditing`):
    /// kept aside, and saved with the box, so it is never sent as part of
    /// the edit. It joins the box as soon as the edit ends, however it
    /// ends: sent, cancelled, given up, or its queued reply gone.
    private var heldDuringEdit = UnsentReply() { didSet { saveBox() } }

    /// Edits `sendReply` is sending, each from before its original is
    /// withdrawn until its send has settled. A count: a voice note can go
    /// out while an edit is still being sent.
    private var editSendsInFlight = 0

    /// The box holds an edit of a queued or cancelled reply, or one is
    /// being sent.
    private var isEditing: Bool {
        editingQueuedReplyID != nil || replacingCommentID != nil || editSendsInFlight > 0
    }

    /// The edit has ended: what came back meanwhile joins the box.
    private func releaseHeldReply() {
        guard !isEditing, !heldDuringEdit.isEmpty else { return }
        let held = heldDuringEdit
        heldDuringEdit = UnsentReply()
        takeBack(held)
    }

    /// Whether this view model is the one showing its item's reply box now
    /// (started, and not stopped since). A reply that comes back to one
    /// that isn't goes to the store instead (`restoreUnsent`).
    private var isLiveBox: Bool {
        unsentReplies?.box(for: unsentPlace) === self
    }

    // MARK: Context

    /// The item's mission and its owner conversation (the one that filed
    /// it), for the detail's header — see `ItemContext.make`.
    /// `currentConvoID` is the conversation the detail is shown inside,
    /// whose row would only point back at it.
    public func context(currentConvoID: String?) -> ItemContext {
        guard let item else { return ItemContext() }
        let mission = contextMission?.id == item.missionID ? contextMission : nil
        let owner = ownerConvoID == item.originConvoID ? ownerState : .unknown
        return ItemContext.make(item: item, currentConvoID: currentConvoID, mission: mission,
                                ownerLabel: owner.label, ownerIsOpenable: owner.exists,
                                ownerTitle: owner.title,
                                ownerTag: ownerConvoID == item.originConvoID ? ownerTag : nil)
    }

    /// Reads for the context block. Optional so existing call sites
    /// construct unchanged; without it the block names the owner from the
    /// item alone and the mission by number.
    private let contextStore: (any ItemContextReading)?
    /// Fetches one mission's detail into the store (`MissionsSync
    /// .refreshMission`), kicked once when this device has no row for the
    /// item's mission, so the row can name it.
    private let refreshMission: (@Sendable (String) async -> Void)?
    private var contextMission: Mission?
    /// Whether this device has the owner conversation, and its local
    /// label, for `ownerConvoID` — checked against the item's origin like
    /// `contextMission` against its mission.
    private var ownerState: JournalStore.ConversationOrigin = .unknown
    /// The owner conversation's session tag, read with each `ownerState`.
    private var ownerTag: SessionTagInputs?
    private var ownerConvoID: String?
    /// The mission and owner the streams below follow, and whether the
    /// mission stream has started — so an item update that leaves both
    /// alone costs nothing.
    private var contextMissionID: String?
    private var contextSubscribed = false
    private var contextOriginID: String?
    private var contextTask: Task<Void, Never>?
    private var ownerTask: Task<Void, Never>?
    private var ownerRosterTask: Task<Void, Never>?

    /// Follows the item's mission, and kicks one detail fetch for it when
    /// this device lacks the mission row. Keyed on the mission, like
    /// `subscribeConsentRows` on the conversation.
    private func subscribeContext() {
        guard let item else { return }
        let originChanged = item.originConvoID != contextOriginID
        let missionChanged = item.missionID != contextMissionID
        contextOriginID = item.originConvoID
        if missionChanged {
            contextMissionID = item.missionID
            contextMission = nil
        }
        if originChanged { subscribeOwner(item.originConvoID) }
        guard missionChanged || !contextSubscribed else { return }
        contextTask?.cancel(); contextTask = nil
        contextSubscribed = true
        guard let missionID = item.missionID, let contextStore else { return }
        let refreshMission = refreshMission
        contextTask = Task { [weak self] in
            var fetched = false
            for await mission in contextStore.missionStream(id: missionID) {
                guard let self, !Task.isCancelled else { return }
                self.contextMission = mission
                if mission == nil, !fetched, let refreshMission {
                    fetched = true
                    Task { await refreshMission(missionID) }
                }
            }
        }
    }

    /// The conversations agents' comments were written from that this
    /// device has a row for: the ones a comment's caption may offer as a
    /// tap (the owner row's rule — never a tap onto a chat with nothing
    /// behind it).
    public private(set) var openableCommentConvoIDs: Set<String> = []
    private var commentConvoIDs: Set<String> = []
    private var commentConvosTask: Task<Void, Never>?

    /// Follows the rows of the conversations the thread's comments name.
    /// Keyed on that set, so a refetch that names the same ones costs
    /// nothing.
    private func subscribeCommentConversations() {
        let ids = Set(comments.compactMap { $0.authorConversation?.id })
        guard ids != commentConvoIDs else { return }
        commentConvoIDs = ids
        commentConvosTask?.cancel(); commentConvosTask = nil
        guard let contextStore, !ids.isEmpty else {
            if !openableCommentConvoIDs.isEmpty { openableCommentConvoIDs = [] }
            return
        }
        commentConvosTask = Task { [weak self] in
            for await known in contextStore.knownConversationIDsStream(among: ids) {
                guard let self, !Task.isCancelled else { return }
                if self.openableCommentConvoIDs != known { self.openableCommentConvoIDs = known }
            }
        }
    }

    /// Follows the owner conversation's row, so an owner that syncs after
    /// the item opened becomes a link with its own label. A granted item's
    /// owner is "": nothing to follow.
    private func subscribeOwner(_ convoID: String) {
        ownerTask?.cancel(); ownerTask = nil
        ownerRosterTask?.cancel(); ownerRosterTask = nil
        ownerSessionTask?.cancel(); ownerSessionTask = nil
        ownerLivenessTask?.cancel(); ownerLivenessTask = nil
        ownerSessionState = nil
        ownerStateLive = sessionLiveness == nil
        guard let contextStore, !convoID.isEmpty else { return }
        let itemID = itemID
        checkOwnerLiveness(convoID)
        ownerSessionTask = Task { [weak self] in
            for await state in contextStore.sessionStateStream(convoID: convoID) {
                guard let self, !Task.isCancelled else { return }
                let previous = self.ownerSessionState
                guard previous != state else { continue }
                self.ownerSessionState = state
                // The first value is the state the opening refetch already
                // read the item under; every later change is a turn
                // starting or ending, which changes `working` without
                // touching the item. A turn that started and ended between
                // two values (one batch, or coalesced on a pool) shows no
                // change, and the item's last read already holds its
                // latest `working`. Not awaited here: the next state must
                // not wait behind this one's read.
                if previous != nil {
                    let sync = self.sync
                    Task { await sync.refreshItem(id: itemID) }
                }
            }
        }
        ownerTask = Task { [weak self] in
            for await state in contextStore.conversationOriginStream(id: convoID) {
                guard let self, !Task.isCancelled else { return }
                if self.ownerConvoID != convoID { self.ownerConvoID = convoID }
                if self.ownerState != state { self.ownerState = state }
                // The tag follows the title (its session short) and the
                // room's participants, both of which re-emit the origin;
                // the box roster is watched below.
                self.refreshOwnerTag(convoID)
            }
        }
        ownerRosterTask = Task { [weak self] in
            for await _ in contextStore.agentRosterStream() {
                guard let self, !Task.isCancelled else { return }
                self.refreshOwnerTag(convoID)
            }
        }
    }

    /// Re-derives the owner pill's tag from the store: box letter, room
    /// tag and session short. Nil while this device has no row for it.
    private func refreshOwnerTag(_ convoID: String) {
        let tag = ownerState.exists ? contextStore?.sessionTag(convoID: convoID) : nil
        if ownerTag != tag { ownerTag = tag }
    }

    /// Asks whether `convoID`'s stored session state is live. Asked again
    /// on each re-read while the item shows its session busy, so a switch
    /// of sync scope or of the Coordinator role while the page is open is
    /// picked up within one re-read.
    private func checkOwnerLiveness(_ convoID: String) {
        guard let sessionLiveness, !convoID.isEmpty else { return }
        ownerLivenessTask?.cancel()
        ownerLivenessTask = Task { [weak self] in
            let live = await sessionLiveness.followsSessionStateLive(convoID: convoID)
            guard let self, !Task.isCancelled, self.contextOriginID == convoID else { return }
            if self.ownerStateLive != live { self.ownerStateLive = live }
        }
    }

    // MARK: Working indicator

    /// The indicator to draw at the foot of the thread while the agent
    /// that owns the item is busy, from the item's `working` state: `nil`
    /// when there is nothing to show.
    public var workingIndicator: ItemWorkingIndicator? {
        _ = workingLapses
        // Another person's item has no owner conversation here, and never
        // says whether its agent is busy.
        guard let item, !item.originConvoID.isEmpty,
              let working = item.working, working.isCurrent(at: now()) else { return nil }
        switch working.state {
        case .queued where working.behindTurn:
            // The session is mid-turn on something else: as fresh as a
            // `running` copy, so it is held to the same checks. It has no
            // `until` to lapse at.
            return runningIndicator.map { _ in .busyElsewhere }
        case .queued:
            return .starting
        case .running:
            // The bridge's own word on its queue: a reply of the user's on
            // this item still has a live queued card, so the turn running
            // is not about it. Said here too, for a journal that reports
            // every turn as `running`.
            return runningIndicator.map { $0 == .working && hasWaitingReply ? .busyElsewhere : $0 }
        }
    }

    /// `.working` while the owner session is mid-turn as far as this device
    /// can tell, before the queued cards have their say.
    private var runningIndicator: ItemWorkingIndicator? {
        guard let item else { return nil }
        // The stored copy is as old as its last fetch. A device that has
        // the owner conversation sets it against what it knows itself:
        // once it has seen the turn end, the copy is stale, and the refetch
        // that event started will say so. A device without the
        // conversation waits for the opening read before it claims any
        // work at all. So does one whose stored state is not kept current
        // (a phone on "For you only" hears no other session's turns start
        // or end): there the journal's copy is the fresher of the two, and
        // the re-read in `start()` keeps it so.
        if ownerStateLive, ownerConvoID == item.originConvoID, ownerState.exists, let ownerSessionState {
            return ownerSessionState == "running" ? .working : nil
        }
        return loadedCommentCount != nil ? .working : nil
    }

    /// Whether one of the user's replies on this item still waits on the
    /// agent's busy queue: its card has had no release. A Send now or
    /// Cancel tapped here is still waiting until the bridge's release
    /// arrives.
    private var hasWaitingReply: Bool {
        queuedReplies.values.contains { state in
            switch state {
            case .queued, .sendFailed, .sending, .cancelling: return true
            case .cancelled, .notDelivered: return false
            }
        }
    }

    private let now: @Sendable () -> Date
    /// The owner conversation's session state on this device, `nil` until
    /// its stream has delivered.
    private var ownerSessionState: String?
    private var ownerSessionTask: Task<Void, Never>?
    /// Whether `ownerSessionState` follows the journal as it changes
    /// (`SessionStateLiveness`). `false` until the answer arrives, so a
    /// stale state never hides the journal's copy in between; always
    /// `true` without a source to ask.
    private var ownerStateLive = true
    private let sessionLiveness: (any SessionStateLiveness)?
    private var ownerLivenessTask: Task<Void, Never>?
    /// Counts `queued` states that have run out, so `workingIndicator`
    /// is read again when one does.
    private var workingLapses = 0
    private var workingLapseTask: Task<Void, Never>?
    private var workingLapseDate: Date?

    /// A `queued` state stops showing at its `until` without the item
    /// being read again: wake then, once per deadline.
    private func scheduleWorkingLapse() {
        let until = item?.working?.until
        guard until != workingLapseDate else { return }
        workingLapseDate = until
        workingLapseTask?.cancel(); workingLapseTask = nil
        guard let until else { return }
        let delay = until.timeIntervalSince(now())
        guard delay > 0 else { return }
        workingLapseTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000) + 50_000_000)
            guard let self, !Task.isCancelled else { return }
            self.workingLapses += 1
        }
    }

    // MARK: Queued replies

    /// The user's replies the agent hasn't got yet, by comment id: parked on
    /// the session's busy queue (with the card's Send now), or cancelled /
    /// never delivered. A reply that isn't here reached the agent. See
    /// `QueuedReplyState`.
    public private(set) var queuedReplies: [String: QueuedReplyState] = [:]
    private let queuedCards: (any QueuedRepliesReading)?
    /// Keeps the origin conversation's cards coming while the thread is
    /// open, on a device that would not otherwise get them ("For you only").
    private let originFollow: OriginConversationFollow?
    private let queuedRelease: (any QueuedReplySending)?
    private var queuedRows: [JournalEvent] = []
    private var queuedConvoID: String?
    private var queuedTask: Task<Void, Never>?
    /// This device's Send now and Cancel taps in flight (`.sending`,
    /// `.cancelling`) or refused (`.sendFailed`), by comment id. In memory only: a tap that never
    /// reached the bridge must come back tappable, and the real outcome is
    /// the bridge's release row, which retires the entry.
    private var queuedTransient: [String: QueuedReplyState] = [:]
    /// How long a Send now or Cancel waits for the bridge's release before the reply
    /// goes back to tappable. A tap the bridge refuses (a card from before
    /// its restart, say) gets a notice in the conversation and no release,
    /// and "Sending now…" must not spin forever. Internal for tests.
    var sendNowConfirmTimeout: Duration = .seconds(20)
    /// The current Send now or Cancel attempt per comment: a timeout only
    /// fails the attempt that started it, never a later tap on the same reply.
    private var sendNowAttempts: [String: UUID] = [:]

    /// Queued replies whose card can be edited from here
    /// (`ItemQueuedReplies.editable`).
    public private(set) var editableQueuedReplies: Set<String> = []
    /// The queued reply being edited in the reply box, held on the agent's
    /// queue until the edited reply is sent or the edit is cancelled.
    public private(set) var editingQueuedReplyID: String? {
        didSet { saveBox(); if editingQueuedReplyID == nil { releaseHeldReply() } }
    }
    /// What the reply box held before Edit put the reply's text in it.
    private var preEditDraft = "" { didSet { saveBox() } }
    /// Whether Edit has put the reply's text in the box yet: not while its
    /// hold is still on its way.
    private var editTextInBox = false
    /// The cancelled reply the text in the reply box is an edit of: the
    /// next reply sent stands in for it (`replaces`), so the thread shows
    /// one reply, not the cancelled copy and its edit. Set once an edited
    /// reply's original is withdrawn, and by Edit and resend.
    public private(set) var replacingCommentID: String? {
        didSet { if replacingCommentID == nil { releaseHeldReply() } }
    }

    /// The cancelled replies an edit stands in for, whether that edit has
    /// reached the journal, waits in the outbox or is still being queued.
    public var replacedCommentIDs: Set<String> {
        Set(comments.compactMap(\.replaces) + pendingComments.compactMap(\.commentReplaces)
            + sendingReplies.compactMap(\.replaces))
    }

    /// `loadedCommentCount` in `threadComments`' terms, for the hosts that
    /// show that list.
    public var threadLoadedCommentCount: Int? {
        loadedCommentCount.map { max(0, $0 - (comments.count - threadComments.count)) }
    }

    /// The thread as it is shown: `comments` without the cancelled replies
    /// an edit replaced.
    public var threadComments: [TrackerComment] {
        ItemQueuedReplies.hidingReplaced(comments, replaced: replacedCommentIDs)
    }

    private func refreshQueuedReplies() {
        let editable = ItemQueuedReplies.editable(rows: queuedRows, itemID: itemID)
        if editable != editableQueuedReplies { editableQueuedReplies = editable }
        let derived = ItemQueuedReplies.derive(rows: queuedRows, itemID: itemID)
        // A release (or the card vanishing) settles any tap made here.
        queuedTransient = queuedTransient.filter { id, _ in
            if case .queued = derived[id] { return true }
            return false
        }
        let next = derived.merging(queuedTransient) { _, transient in transient }
        if next != queuedReplies { queuedReplies = next }
        // The reply being edited left the queue some other way (sent from
        // the conversation, or its hold timed out and it went): the edit
        // is now just text in the box, and sending it would be a new reply.
        if let editing = editingQueuedReplyID {
            switch next[editing] {
            case .queued, .sendFailed: break
            case .cancelled:
                // Cancelled from the conversation or another device: it was
                // withdrawn all the same, so the edit still takes its place.
                // Its text goes in the box in the same step when Edit had not
                // got that far, so a Send can never replace it with
                // whatever was typed before.
                let original = comments.first(where: { $0.id == editing })?.body ?? ""
                if !editTextInBox { restoreToDraft(original) }
                // A reply that was files alone has put nothing in the box,
                // so there is no edit to take its place. Set before the edit
                // ends, so a reply held aside stays apart from the edit.
                if editTextInBox || !original.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    replacingCommentID = editing
                }
                editingQueuedReplyID = nil
                error = "That reply was cancelled before the edit was sent. Your edit is still in the reply box."
            default:
                editingQueuedReplyID = nil
                error = "That reply left the queue before the edit was sent. Your edit is still in the reply box."
            }
        }
    }

    /// Edit on a reply waiting on the busy queue: hold it there, then put
    /// its text in the reply box (what was typed there comes back on
    /// Cancel edit). Sending the reply replaces the original.
    public func editQueuedReply(commentID: String) async {
        guard editingQueuedReplyID == nil, editableQueuedReplies.contains(commentID),
              let comment = comments.first(where: { $0.id == commentID }), let queuedRelease else { return }
        let target: (convoID: String, seq: Int64)
        switch queuedReplies[commentID] {
        case .queued(let c, let s, _), .sendFailed(let c, let s, _, _): target = (c, s)
        default: return
        }
        // Marked as being edited at the tap, so its Send now and Cancel go
        // away while the hold is on its way and can't send the original.
        editingQueuedReplyID = commentID
        editTextInBox = false
        preEditDraft = draft
        do {
            try await queuedRelease.sendQueuedRelease(convoID: target.convoID, targetSeq: target.seq,
                                                      choice: ItemQueuedReplies.editChoice)
        } catch {
            if editingQueuedReplyID == commentID { editingQueuedReplyID = nil }
            self.error = "Couldn't hold that reply for editing. Try again."
            return
        }
        // Released (or the edit cancelled) while the hold was on its way.
        // (A cancel from elsewhere has already put its text in the box.)
        guard editingQueuedReplyID == commentID else { return }
        switch queuedReplies[commentID] {
        case .queued, .sendFailed: break
        default:
            editingQueuedReplyID = nil
            return
        }
        draft = comment.body
        editTextInBox = true
    }

    /// Cancel edit: the held reply goes as it was, and the reply box gets
    /// back what was typed before Edit.
    public func cancelQueuedReplyEdit() async {
        guard let commentID = editingQueuedReplyID else { return }
        // What was typed before Edit first, so a reply held during the edit
        // joins that, not the edit text it replaces.
        draft = preEditDraft
        preEditDraft = ""
        editingQueuedReplyID = nil
        guard let queuedRelease else { return }
        let target: (convoID: String, seq: Int64)
        switch queuedReplies[commentID] {
        case .queued(let c, let s, _), .sendFailed(let c, let s, _, _): target = (c, s)
        default: return
        }
        do {
            try await queuedRelease.sendQueuedRelease(convoID: target.convoID, targetSeq: target.seq,
                                                      choice: ItemQueuedReplies.editCancelChoice)
        } catch {
            self.error = "Couldn't release that reply. It goes as it was within a few minutes."
        }
    }

    /// Sending an edited reply: cancel the held original first, and wait
    /// for the bridge's `cancel` release, which is what withdraws it, before
    /// the edit goes. Posting on the strength of the request alone could
    /// leave both replies to reach the agent if the cancel never lands.
    /// Returns a failure's message, leaving the edit in the reply box and
    /// the reply still being edited, so Send can be tried again.
    private func withdrawEditedOriginal() async -> String? {
        guard let commentID = editingQueuedReplyID else { return nil }
        let target: (convoID: String, seq: Int64, sendOne: Bool)
        switch queuedReplies[commentID] {
        case .queued(let c, let s, let o), .sendFailed(let c, let s, let o, _): target = (c, s, o)
        default:
            editingQueuedReplyID = nil
            return "That reply left the queue before the edit was sent. Your edit is still in the reply box."
        }
        guard let queuedRelease else { return "Couldn't replace the queued reply." }
        busyCount += 1
        defer { busyCount -= 1 }
        do {
            try await queuedRelease.sendQueuedRelease(convoID: target.convoID, targetSeq: target.seq,
                                                      choice: ItemQueuedReplies.cancelChoice)
        } catch {
            return "Couldn't replace the queued reply. Try again."
        }
        // Not "being edited" while the cancel settles: its release would
        // otherwise read as the reply leaving the queue mid-edit.
        editingQueuedReplyID = nil
        let attempt = UUID()
        sendNowAttempts[commentID] = attempt
        queuedTransient[commentID] = .cancelling
        refreshQueuedReplies()
        let deadline = ContinuousClock.now.advanced(by: sendNowConfirmTimeout)
        while true {
            switch ItemQueuedReplies.derive(rows: queuedRows, itemID: itemID)[commentID] {
            case .cancelled?:
                // Withdrawn: the edit replaces it, in the thread too.
                preEditDraft = ""
                replacingCommentID = commentID
                return nil
            case .notDelivered?:
                // Never going to be delivered, but not withdrawn: the edit
                // goes as a reply of its own.
                preEditDraft = ""
                return nil
            case nil:
                // Delivered after all (sent from the conversation first).
                return "That reply reached the agent before the edit was sent. Your edit is still in the reply box."
            default:
                break
            }
            if ContinuousClock.now >= deadline || sendNowAttempts[commentID] != attempt { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        // Unconfirmed: the original may still be queued (and held), so the
        // edit must not go yet.
        if queuedTransient[commentID] == .cancelling {
            queuedTransient[commentID] = .sendFailed(
                convoID: target.convoID, targetSeq: target.seq, offersSendOne: target.sendOne,
                reason: "The session hasn't confirmed the cancel. Try again, or check the conversation.")
        }
        editingQueuedReplyID = commentID
        refreshQueuedReplies()
        return "The session hasn't confirmed it replaced the queued reply. Your edit is still in the reply box; try again."
    }

    /// Follows the origin conversation's queue cards — the conversation the
    /// item's 📌 turns are delivered in. Keyed on the conversation, like the
    /// consent rows.
    private func subscribeQueuedRows() {
        let convoID = item?.originConvoID
        guard convoID != queuedConvoID else { return }
        queuedTask?.cancel(); queuedTask = nil
        queuedConvoID = convoID
        queuedRows = []
        refreshQueuedReplies()
        originFollow?.follow(convoID)
        guard let convoID, let queuedCards else { return }
        queuedTask = Task { [weak self] in
            for await rows in queuedCards.queuedReleaseEventsStream(convoID: convoID) {
                guard let self, !Task.isCancelled else { return }
                self.queuedRows = rows
                self.refreshQueuedReplies()
            }
        }
    }

    /// Send now on a reply waiting on the busy queue: answers its card
    /// exactly as a tap on the card in the conversation would.
    public func sendQueuedReplyNow(commentID: String) async {
        await answerQueuedCard(commentID: commentID, pending: .sending, choice: { ItemQueuedReplies.sendNowChoice(offersSendOne: $0) },
                               unconfirmed: "The session hasn't confirmed it. Try again, or check the conversation.")
    }

    /// Cancel on a reply waiting on the busy queue: the
    /// card's own ✕ Cancel, which withdraws just this reply. The comment
    /// stays in the thread, marked cancelled once the bridge's release lands.
    public func cancelQueuedReply(commentID: String) async {
        await answerQueuedCard(commentID: commentID, pending: .cancelling, choice: { _ in ItemQueuedReplies.cancelChoice },
                               unconfirmed: "The session hasn't confirmed the cancel. Try again, or check the conversation.")
    }

    /// Answers a queued reply's card with `choice` (given whether the card
    /// can release one reply alone), showing `pending` until the bridge's
    /// release row settles it — or, after `sendNowConfirmTimeout`, handing
    /// the reply back as still queued with `unconfirmed`.
    private func answerQueuedCard(commentID: String, pending: QueuedReplyState, choice: (Bool) -> String,
                                  unconfirmed: String) async {
        let target: (convoID: String, seq: Int64, sendOne: Bool)
        switch queuedReplies[commentID] {
        case .queued(let c, let s, let o), .sendFailed(let c, let s, let o, _): target = (c, s, o)
        default: return
        }
        guard let queuedRelease else { return }
        let attempt = UUID()
        sendNowAttempts[commentID] = attempt
        queuedTransient[commentID] = pending
        refreshQueuedReplies()
        let failed = { (reason: String) in
            QueuedReplyState.sendFailed(convoID: target.convoID, targetSeq: target.seq, offersSendOne: target.sendOne, reason: reason)
        }
        do {
            try await queuedRelease.sendQueuedRelease(convoID: target.convoID, targetSeq: target.seq, choice: choice(target.sendOne))
        } catch {
            guard sendNowAttempts[commentID] == attempt else { return }
            queuedTransient[commentID] = failed("Couldn't reach the journal. Try again.")
            refreshQueuedReplies()
            return
        }
        try? await Task.sleep(for: sendNowConfirmTimeout)
        // Still this attempt, and nothing settled it: a release, a later tap
        // or the item closing all leave it alone.
        guard sendNowAttempts[commentID] == attempt, queuedTransient[commentID] == pending else { return }
        queuedTransient[commentID] = failed(unconfirmed)
        refreshQueuedReplies()
    }

    /// Send now on a reply still in this device's outbox: try it now rather
    /// than waiting out the retry backoff. A reply the journal refused is
    /// tried again too — only this asks for that.
    public func sendPendingNow() async {
        await sync.retryComments(itemID: itemID)
    }

    /// Cancel on a reply still in this device's outbox: it leaves the outbox
    /// and is never posted, and a typed reply's text comes back to the reply
    /// box. A reply the drain is posting at this moment can't be withdrawn
    /// (the journal may already have it) and stays.
    public func cancelPendingReply(localID: String) async {
        guard let row = pendingComments.first(where: { $0.localID == localID }) else { return }
        // Hidden at the tap, with the later parts of a split reply that go
        // with it (`ItemsSync.cancelQueuedComment`), so a second tap (a Mac
        // double-click) finds nothing to cancel rather than racing the
        // first, and a stale outbox snapshot can't put them back.
        let part = row.replyPart
        let hidden = Set(pendingComments.filter {
            $0.localID == localID || ($0.replyPart.replyID == part.replyID && $0.replyPart.index > part.index)
        }.map(\.localID))
        withdrawnOutboxIDs.formUnion(hidden)
        pendingComments.removeAll { hidden.contains($0.localID) }
        let result = await sync.cancelQueuedComment(localID: localID)
        // Back as the store has it: whatever it still holds was not
        // withdrawn (a part being posted at that moment, a later part of a
        // reply whose tapped part had already gone, or a failed cancel)
        // and shows again; what was posted shows in the thread. A part the
        // cancel did withdraw stays hidden whatever a read says.
        let stored = (try? store.itemOutboxRows(itemID: itemID)).map { Set($0.map(\.localID)) }
        if let stored {
            var back = hidden.intersection(stored)
            if result == .cancelled { back.remove(localID) }
            withdrawnOutboxIDs.subtract(back)
            if let rows = try? store.itemOutboxRows(itemID: itemID) { pendingComments = rows }
        } else if result != .cancelled {
            withdrawnOutboxIDs.subtract(hidden)
        }
        guard result == .cancelled else {
            let later = hidden.subtracting([localID])
            let restWithdrawn = !later.isEmpty && stored.map { later.isDisjoint(with: $0) } == true
            error = result == .alreadySent
                ? (restWithdrawn ? "That part is already on its way and can't be cancelled; the rest of the reply was withdrawn."
                                 : "That reply is already on its way and can't be cancelled.")
                : "Couldn't cancel that reply. Try again."
            return
        }
        // A queued tap's body is just its button's label, and a queued
        // multi-select answer's just its labels: nothing to edit.
        if row.commentAction == nil, row.commentSelected == nil, let body = row.commentBody {
            restoreToDraft(body)
            // Still an edit of the reply it stood in for.
            if replacingCommentID == nil { replacingCommentID = row.commentReplaces }
        }
        // An earlier attempt that failed on this side may still have reached
        // the journal: refetch, so a reply that landed shows in the thread
        // now rather than whenever the item next refreshes.
        await sync.refreshItem(id: itemID)
    }

    /// Edit and resend on a reply that never reached the agent (cancelled,
    /// or its session ended first): its text goes into the reply box to
    /// edit and send. A cancelled reply's resend takes its place in the
    /// thread; one whose session ended stays, marked as not sent.
    public func editAndResend(commentID: String) {
        switch queuedReplies[commentID] {
        case .cancelled, .notDelivered: break
        default: return
        }
        guard let comment = comments.first(where: { $0.id == commentID }) else { return }
        restoreToDraft(comment.body)
        // A cancelled reply was withdrawn, so its resend can stand in for
        // it. One whose session ended is still the agent's to read.
        // Only with its text in the box to send: a reply that was files
        // alone puts nothing there, and must not be replaced by whatever
        // is typed next.
        let hasText = !comment.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if queuedReplies[commentID] == .cancelled, hasText { replacingCommentID = commentID }
    }

    /// Puts a withdrawn reply's text into the reply box — after whatever is
    /// already typed there, never over it, and not again if the box already
    /// ends with it (a second tap).
    private func restoreToDraft(_ text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let typed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !typed.hasSuffix(text) else { return }
        draft = typed.isEmpty ? text : typed + "\n\n" + text
    }

    // MARK: Read state (seen)

    /// Where the item reports being seen (`item_seen`); nil in tests and
    /// previews.
    private let seen: SeenTracker?
    /// The hosts showing this item right now. Distinct from started: a
    /// Mac pane keeps an item's view model running under the one pushed
    /// over it. A set, not a flag: a Mac width-crossing remount builds a
    /// new host for the same view model, and the old host's disappear can
    /// land after the new one's appear.
    private var onScreenHosts: Set<AnyHashable> = []
    private var isOnScreen: Bool { !onScreenHosts.isEmpty }

    /// `host` shows (or stops showing) this item. While any host shows it,
    /// the item and its newest comment count as seen, and each newer
    /// comment is reported as it renders.
    public func setOnScreen(_ onScreen: Bool, host: AnyHashable = "default") {
        let wasOnScreen = isOnScreen
        if onScreen { onScreenHosts.insert(host) } else { onScreenHosts.remove(host) }
        guard isOnScreen != wasOnScreen else { return }
        if isOnScreen { reportSeen() } else { seen?.removeItem(itemID) }
    }

    private func reportSeen() {
        guard isOnScreen, item != nil else { return }
        seen?.setItemOnScreen(itemID, newestComment: comments.map(\.createdAt).max())
    }

    public func start() {
        cancelSubscriptions()
        isStopped = false
        if unsentReplies != nil, hasStopped {
            // The box was saved when this stopped, and may have changed
            // since (a reply that failed meanwhile went there).
            loadedBox = false
            loadSavedBox()
            loadedBox = true
        }
        unsentReplies?.register(self, for: unsentPlace)
        let id = itemID
        tasks.append(Task { [weak self] in
            guard let s = self?.store.itemStream(id: id) else { return }
            for await v in s {
                guard let self, !Task.isCancelled else { return }
                self.item = v
                self.settleEnqueueingAction(with: v)
                self.settleEnqueueingSelections(item: v)
                self.subscribeConsentRows()
                self.subscribeQueuedRows()
                self.subscribeContext()
                self.refreshSpawnConsent()
            }
        })
        subscribeComments()
        // A change that reached this device only through a list read (a
        // catch-up, or the background) brought the item row, not its
        // thread: refetch it.
        tasks.append(Task { [weak self] in
            guard let deferred = await self?.sync.deferredItemsRead() else { return }
            for await ids in deferred where ids.contains(id) {
                guard let self, !Task.isCancelled else { return }
                await self.sync.refreshItem(id: id)
            }
        })
        // While the item shows its session working, re-read it now and
        // then: a phone on "For you only" does not hear the session start
        // and stop (`subscribeOwner`), so the indicator would otherwise
        // stay up until the item changes or the page is opened again.
        tasks.append(Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: self?.workingRecheckInterval ?? .seconds(30))
                guard let self, !Task.isCancelled else { return }
                guard self.item?.working != nil, AppActivity.shared.isActive else { continue }
                if let origin = self.contextOriginID { self.checkOwnerLiveness(origin) }
                // The sync scope or the Coordinator role may have changed
                // since the thread opened: take the hold if it is needed now.
                self.originFollow?.follow(self.queuedConvoID)
                await self.sync.refreshItem(id: id)
            }
        })
        tasks.append(Task { [weak self] in
            guard let s = self?.store.itemOutboxStream(itemID: id) else { return }
            for await v in s {
                guard let self, !Task.isCancelled else { return }
                self.pendingComments = v
                self.settleEnqueueingAction(outbox: v)
                self.settleEnqueueingCommentActions(outbox: v)
                self.settleEnqueueingSelections(outbox: v)
                self.settleSendingReplies()
            }
        })
        // Comments only reach the local cache through a refetch — opening
        // the detail sheet must trigger one, not just rely on whatever the
        // panel last fetched.
        refreshTask?.cancel()
        loadedCommentCount = nil
        refreshTask = Task { [weak self] in
            let arrived = await self?.sync.refreshItemSucceeded(id: id) ?? true
            guard let self, !Task.isCancelled else { return }
            // Drop the old subscription first: its `for await` guard sees
            // the cancellation, so a pre-refetch snapshot it still holds
            // can no longer land after the loaded thread. The fresh
            // subscription's first value is the store as it is now.
            self.subscribeComments()
            if let fresh = try? self.store.comments(itemID: id) { self.comments = fresh }
            self.loadedCommentCount = self.comments.count
            self.refreshSpawnConsent()
            if !arrived { self.retryOpeningRead() }
        }
    }

    /// The read that opening the item makes failed (a dropped request on a
    /// poor connection), and nothing else asks for the thread until the item
    /// changes or is opened again: try again, a little later each time.
    private func retryOpeningRead() {
        let id = itemID, delays = openingReadRetryDelays
        isOpeningReadMissing = true
        tasks.append(Task { [weak self] in
            for delay in delays {
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled, let sync = self?.sync else { return }
                guard await sync.refreshItemSucceeded(id: id) else { continue }
                guard let self, !Task.isCancelled else { return }
                if let fresh = try? self.store.comments(itemID: id) { self.show(fresh) }
                break
            }
            guard !Task.isCancelled else { return }
            self?.isOpeningReadMissing = false
        })
    }

    /// The opening read failed and is being tried again: comments that
    /// arrive now are the thread as it was, not new replies (`show`).
    private var isOpeningReadMissing = false

    /// Shows `thread`. The first that brings more after a failed opening
    /// read, whichever read it came from, also counts as loaded, in the same
    /// update, so the page does not follow it to the bottom as if someone
    /// had just replied (`shouldFollowTail`).
    private func show(_ thread: [TrackerComment]) {
        if isOpeningReadMissing, thread.count > comments.count {
            loadedCommentCount = thread.count
            isOpeningReadMissing = false
        }
        comments = thread
    }

    /// How long to wait before each new try of a failed opening read.
    var openingReadRetryDelays: [Duration] = [.seconds(1), .seconds(3), .seconds(8), .seconds(20)]

    /// How often an open item that shows its session working is re-read.
    var workingRecheckInterval: Duration = .seconds(30)

    /// The item is closing (its view went away, or the Mac pane released
    /// its slot): stop observing. With an `UnsentReplyStore` the reply box
    /// is already saved and stays for the next time the item opens;
    /// without one nothing will send the staged copies now, so they are
    /// deleted.
    public func stop() {
        onScreenHosts.removeAll()
        seen?.removeItem(itemID)
        cancelSubscriptions()
        isStopped = true
        hasStopped = true
        if let unsentReplies {
            unsentReplies.unregister(self, for: unsentPlace)
            // The box is on disk. Emptied here (unsaved: this has stopped)
            // so a voice note this page still sends goes alone, never
            // re-sends what waits in the box, and never stands in for a
            // queued reply this page was editing (that reply goes as it
            // was once its hold lapses).
            draft = ""
            stagedAttachments = []
            heldDuringEdit = UnsentReply()
            editingQueuedReplyID = nil
            editTextInBox = false
            preEditDraft = ""
            replacingCommentID = nil
        } else {
            discardAttachments()
        }
        // Safety: nothing will settle them once the streams are gone.
        sendingReplies = []
    }

    /// Set by `stop()`, cleared by `start()`. A send or an attach that was
    /// already in flight when the item closed finishes into a view model
    /// nobody will show again — it must delete what it would have put back
    /// in the tray rather than leave it on disk.
    private var isStopped = false

    private func cancelSubscriptions() {
        tasks.forEach { $0.cancel() }; tasks = []
        commentsTask?.cancel(); commentsTask = nil
        refreshTask?.cancel(); refreshTask = nil
        isOpeningReadMissing = false
        consentTask?.cancel(); consentTask = nil; consentConvoID = nil; consentRows = []
        queuedTask?.cancel(); queuedTask = nil; queuedRows = []; queuedTransient = [:]
        if queuedConvoID != nil { originFollow?.follow(nil) }
        queuedConvoID = nil
        sendNowAttempts = [:]
        // Keeps what it has, so a restart redraws no gap; the keys reset so
        // the next item delivery resubscribes to the mission and owner.
        contextTask?.cancel(); contextTask = nil
        ownerTask?.cancel(); ownerTask = nil
        ownerRosterTask?.cancel(); ownerRosterTask = nil
        ownerSessionTask?.cancel(); ownerSessionTask = nil; ownerSessionState = nil
        ownerLivenessTask?.cancel(); ownerLivenessTask = nil
        workingLapseTask?.cancel(); workingLapseTask = nil; workingLapseDate = nil
        contextSubscribed = false; contextOriginID = nil
        commentConvosTask?.cancel(); commentConvosTask = nil; commentConvoIDs = []
    }

    private func subscribeComments() {
        commentsTask?.cancel()
        let id = itemID
        commentsTask = Task { [weak self] in
            guard let s = self?.store.commentsStream(itemID: id) else { return }
            for await v in s {
                guard let self, !Task.isCancelled else { return }
                self.show(v)
                self.settleEnqueueingCommentActions(with: v)
                self.settleEnqueueingSelections(thread: v)
                self.refreshSpawnConsent()
                self.settleSendingReplies()
            }
        }
    }

    // MARK: Spawn consent

    /// Rebuilds `spawnConsent` from the item and the origin conversation's
    /// consent rows. The card's facts come from the ask's own
    /// `permission_request` payload (never reconstructed from the item's
    /// markdown: what the user approves must be the card's words or
    /// nothing); the resolved state from its `spawn_outcome`, the last one
    /// for the request id winning should there ever be two.
    private func refreshSpawnConsent() {
        guard let item, let requestID = item.spawnConsentRequestID else {
            if spawnConsent != nil { spawnConsent = nil }
            return
        }
        var request: AgentSpawnRequest?
        var outcome: SpawnOutcome?
        for row in consentRows {
            switch row.type {
            case JournalEventType.permissionRequest:
                guard request == nil, let parsed = AgentSpawnRequest.parse(payload: row.payload),
                      parsed.requestID == requestID else { continue }
                request = parsed
            case JournalEventType.spawnOutcome:
                guard let parsed = SpawnOutcome.parse(payload: row.payload), parsed.requestID == requestID else { continue }
                outcome = parsed
            default:
                continue
            }
        }
        let next = ItemSpawnConsent(
            requestID: requestID, request: request,
            state: Self.spawnState(requestID: requestID, outcome: outcome, itemIsOpen: item.state == .open,
                                   transient: spawnTransient, canAnswer: agentSpawn != nil))
        if next != spawnConsent { spawnConsent = next }
    }

    /// Follows the origin conversation's consent rows for as long as the
    /// item is a consent ask. Keyed on the conversation, not the item: an
    /// item update that leaves the origin alone keeps the subscription.
    private func subscribeConsentRows() {
        let convoID = item?.spawnConsentRequestID == nil ? nil : item?.originConvoID
        guard convoID != consentConvoID else { return }
        consentTask?.cancel(); consentTask = nil
        consentConvoID = convoID
        consentRows = []
        guard let convoID, let events else { return }
        consentTask = Task { [weak self] in
            for await rows in events.consentEventsStream(convoID: convoID) {
                guard let self, !Task.isCancelled else { return }
                self.consentRows = rows
                self.refreshSpawnConsent()
            }
        }
    }

    /// Where the ask is, in order of authority:
    ///
    /// 1. A `spawn_outcome` row for the request — the server's durable word,
    ///    outranking everything (answered on another device, expired by the
    ///    sweep: history here too).
    /// 2. A closed item with no local outcome — the row stopped awaiting an
    ///    answer. The journal closes the item the moment the ask is answered,
    ///    which for an approval is before the session has started (a sleeping
    ///    box is woken first), so the outcome row can be minutes behind. If
    ///    this device's own answer settled the card (its Approve was accepted,
    ///    or a 409 told it the ask was gone), that stands; otherwise the ask
    ///    was answered elsewhere and reads as "no longer waiting", the same
    ///    sentence a 409 earns. A `.sending` never survives a closed item, so
    ///    it cannot spin on after the item settled.
    /// 3. The in-flight transient.
    /// 4. Answerable when an answerer is wired; otherwise read-only, the
    ///    timeline card's own convention.
    static func spawnState(requestID: String, outcome: SpawnOutcome?, itemIsOpen: Bool,
                           transient: AgentSpawnCardState?, canAnswer: Bool) -> AgentSpawnCardState {
        if let outcome { return .resolved(outcome) }
        if !itemIsOpen {
            if let transient, transient.isResolved { return transient }
            return .resolved(.expired(requestID: requestID))
        }
        if let transient { return transient }
        return canAnswer ? .idle : .resolved(.expired(requestID: requestID))
    }

    /// Answers the spawn ask — `POST /agent-spawn/answer`, the one path that
    /// resolves it, exactly as the timeline card answers it. Only against
    /// the card's own payload: the request id comes from a link any agent
    /// can write into any item, so an item whose card has not synced could
    /// be an ask the user has never seen (another conversation's request id
    /// in a benign-looking body). No card, no answer. An accepted answer
    /// settles the card with what the user just did until the journal's
    /// outcome row lands: approved-and-starting (the journal closes the item
    /// at the approval, and approving is not "done" until the child has
    /// started, which the outcome row says), or declined (final at the
    /// answer). A 409 (answered elsewhere, or expired) settles the card as
    /// no longer waiting and refetches the item: the local copy that still
    /// offered the buttons was stale, and the refetch is what takes it out
    /// of the Decisions list. Any other error settles into the card and
    /// leaves it answerable again; cancellation just drops the in-flight
    /// state.
    public func answerSpawn(approve: Bool) async {
        guard let agentSpawn, let consent = spawnConsent, consent.request != nil else { return }
        switch consent.state {
        case .resolved, .sending: return
        case .idle, .failed: break
        }
        spawnTransient = .sending
        refreshSpawnConsent()
        do {
            let request = consent.request
            try await agentSpawn.answerAgentSpawn(
                SpawnAsk(requestID: consent.requestID, targetDeviceID: request?.targetDeviceID,
                         workdir: request?.workdir, task: request?.task, headline: request?.headline),
                decision: approve ? .approve : .deny)
            spawnTransient = .resolved(approve
                ? .approved(requestID: consent.requestID)
                : SpawnOutcome(requestID: consent.requestID, outcome: SpawnOutcome.Kind.declined.rawValue))
            await sync.refreshItem(id: itemID)
        } catch is CancellationError {
            spawnTransient = nil
        } catch ApprovalKeyFailure.cancelled {
            // Backed out of the approval: the card is answerable again.
            spawnTransient = nil
        } catch JournalAPIError.conflict {
            spawnTransient = .resolved(.expired(requestID: consent.requestID))
            await sync.refreshItem(id: itemID)
        } catch {
            spawnTransient = .failed(ChatViewModel.describeAgentSpawnError(error))
        }
        refreshSpawnConsent()
    }

    /// The resolutions the person can close this item with, primary
    /// first. Only outcomes they can honestly claim: a question is
    /// answered by *replying* (the journal hands it back to the agent,
    /// which closes it as answered once it has acted), so "Answered" is
    /// offered only once they have actually replied — before that the
    /// only honest close is to dismiss it. An open decision is already in
    /// force, so reversing it leads. A reply still in the outbox counts
    /// (Bugbot): it is the user's, and it will land.
    ///
    /// A consent ask still awaiting its answer offers none:
    /// Approve and Decline are its only honest closes. Cancelling the item
    /// would hide it while the spawn request stays parked on the journal
    /// for its full life — the journal closes the item itself on every
    /// terminal outcome. Only *awaiting*, though (Bugbot, PR #230): a
    /// user's comment on a closed item reopens it. Once the card has resolved — an outcome row, a 409
    /// answered elsewhere — there is nothing left to park unseen, and the
    /// reopened item closes like any other question. A card that has not
    /// synced yet (no request) still counts as awaiting.
    public var availableResolutions: [ItemResolution] {
        if let item, item.isConsentAsk, item.state == .open, !(spawnConsent?.state.isResolved ?? false) { return [] }
        return Self.resolutions(for: item?.kind,
                                userHasReplied: pendingComments.contains { !$0.isRejected } || comments.contains { $0.author == .user && $0.kind == .comment })
    }

    static func resolutions(for kind: ItemKind?, userHasReplied: Bool) -> [ItemResolution] {
        switch kind {
        case .task, .notice: return [.done, .cancelled]
        case .question: return userHasReplied ? [.answered, .cancelled] : [.cancelled]
        case .decision: return [.reversed, .decided, .cancelled]
        case nil: return []
        }
    }

    /// Whether `submitComment()` would do anything — the composer's send
    /// gate. A staged attachment on its own is a perfectly good reply, so
    /// this is not simply "is there text" (mirrors `ComposerViewModel.canSend`).
    public var canSubmit: Bool {
        !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !stagedAttachments.isEmpty
    }

    /// Sends the composer's contents — the typed text plus every staged
    /// attachment — as one comment. Uploads the attachments first, then
    /// enqueues the comment (localID is minted here, not by `ItemsSyncing`
    /// — the outbox record needs it before the enqueue call returns so the
    /// pending-comments stream can show it).
    ///
    /// Where the sync keeps a reply's files itself
    /// (`ItemsSyncing.queueReply`), nothing is uploaded here: the
    /// reply is queued with its files on the device, shows in the thread
    /// as waiting, and is uploaded and posted when there is a connection.
    /// The upload-first send described below is for a sync without that.
    ///
    /// Mirrors `ComposerViewModel.send()`: the field and tray clear in the
    /// same tick as the tap, so text typed while the uploads run (the Mac
    /// field stays editable) is the NEXT reply, never wiped by a late
    /// clear. An upload failure (offline, say) happens before anything is
    /// queued: the attachments go back at the front of the tray and the
    /// text comes back — unless the user has already typed something new,
    /// which a restore must not overwrite (the error still says what
    /// happened). Once the uploads land the comment is durable: the outbox
    /// holds the text and blob refs and retries on its own; `submitComment`
    /// returns as soon as the reply is queued, without awaiting delivery.
    public func submitComment() async {
        guard canSubmit, !isBusy else { return }
        if let failure = await sendReply(leading: nil) { error = failure }
    }

    /// A staged voice note leading a reply, and where the recorder wrote
    /// it — a note that can't go back to a closed item's tray is moved
    /// back there, so `VoiceNoteSession` can still offer Retry.
    private struct LeadingVoiceNote {
        let attachment: StagedAttachment
        let recording: URL
    }

    /// The send itself, shared by the send button and voice notes: the
    /// text as the body, then the tray, with `leading` (a staged voice
    /// note) as the FIRST attachment when given — one comment, so the
    /// agent gets the text, the transcript and the attachments in one 📌
    /// turn. Returns `nil` once queued, or the failure's message with
    /// everything already back in the composer for its caller to report.
    private func sendReply(leading note: LeadingVoiceNote?) async -> String? {
        // An edit being sent holds back any reply that comes back meanwhile
        // until the send has settled (`heldDuringEdit`).
        let sendsAnEdit = editingQueuedReplyID != nil || replacingCommentID != nil
        if sendsAnEdit { editSendsInFlight += 1 }
        defer {
            if sendsAnEdit { editSendsInFlight -= 1 }
            releaseHeldReply()
        }
        // An edited queued reply (typed or spoken) replaces the held
        // original, so the original is withdrawn first; if that fails the
        // reply stays here, the note back in the tray.
        if editingQueuedReplyID != nil, let failure = await withdrawEditedOriginal() {
            if let note { restoreUnsent([note.attachment], text: "", note: note, localID: "") }
            return failure
        }
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let attachments = (note.map { [$0.attachment] } ?? []) + stagedAttachments
        busyCount += 1
        defer { busyCount -= 1 }
        let pending = draft
        let localID = UUID().uuidString
        let replaces = replacingCommentID
        replacingCommentID = nil
        draft = ""
        stagedAttachments = []
        // Kept on disk until it is queued or back in a box: if the app
        // stops while it uploads, the next launch puts it back.
        unsentReplies?.beginSend(localID, UnsentReply(text: pending, attachments: attachments),
                                 for: unsentPlace, epoch: unsentEpoch)
        // The reply it stands in for leaves the thread, so its files go
        // with the edit: already uploaded, they are named again, not re-sent.
        let carried = replaces.flatMap { id in comments.first { $0.id == id } }?.attachments ?? []
        sendingReplies.append(SendingReply(localID: localID, body: text, attachmentCount: carried.count + attachments.count, replaces: replaces))
        if !attachments.isEmpty {
            // Queued with its files still on this device: nothing is
            // uploaded here, so having no connection is not a failure. The
            // thread shows the reply as waiting and the sync uploads the
            // files and posts it, once, when it can.
            let files = attachments.map { a in
                QueuedMediaAttachment(fileURL: a.url, type: a.isImage ? "image" : "file", name: a.filename,
                                      contentType: a.mimeType, asFile: a.sendsAsFile)
            }
            switch await sync.queueReply(itemID: itemID, localID: localID, body: text, attachments: carried,
                                         files: files, replaces: replaces) {
            case .queued:
                // The files have moved into the queue; their staging folders go.
                attachments.forEach { $0.deleteStagedCopy() }
                unsentReplies?.endSend(localID, for: unsentPlace, epoch: unsentEpoch)
                if let index = sendingReplies.firstIndex(where: { $0.localID == localID }) {
                    sendingReplies[index].isQueued = true
                }
                settleSendingReplies()
                return nil
            case .notQueued:
                // Nothing was queued and every file is where it was.
                restoreUnsent(attachments, text: pending, note: note, localID: localID)
                restoreReplacing(replaces, with: pending)
                return "Couldn't queue your reply."
            case .unavailable:
                // A sync that keeps no files: upload here, then queue.
                break
            }
        }
        var uploaded: [TrackerAttachment] = []
        do {
            for a in attachments {
                // Streamed from the staged file: a 100 MB video is never read into memory.
                let ref = try await api.uploadMedia(fileAt: a.url, contentType: a.mimeType)
                uploaded.append(TrackerAttachment(blobRef: ref, mime: a.mimeType, name: a.filename, size: Int64(a.sizeBytes)))
            }
        } catch {
            restoreUnsent(attachments, text: pending, note: note, localID: localID)
            restoreReplacing(replaces, with: pending)
            return "Couldn't upload an attachment: \(error.localizedDescription)"
        }
        // Returns once the outbox row is durable; delivery is the drain's.
        let queued = await sync.queueComment(itemID: itemID, localID: localID, body: text, attachments: carried + uploaded, replaces: replaces)
        guard queued else {
            // Nothing was queued (sync stopped, or the local write failed):
            // the reply comes back whole — text and tray, staged copies
            // intact — as on an upload failure. Its uploaded blobs are
            // orphaned; a retry uploads again.
            restoreUnsent(attachments, text: pending, note: note, localID: localID)
            restoreReplacing(replaces, with: pending)
            return "Couldn't queue your reply."
        }
        attachments.forEach { $0.deleteStagedCopy() }
        unsentReplies?.endSend(localID, for: unsentPlace, epoch: unsentEpoch)
        // The sending row stays until the thread can show the reply itself.
        if let index = sendingReplies.firstIndex(where: { $0.localID == localID }) {
            sendingReplies[index].isQueued = true
        }
        settleSendingReplies()
        return nil
    }

    /// An edit that didn't go out is an edit again only when its own text
    /// came back to the reply box: something typed meanwhile is a reply of
    /// its own and must not take the cancelled reply's place.
    private func restoreReplacing(_ replaces: String?, with pending: String) {
        guard let replaces, replacingCommentID == nil, draft == pending else { return }
        replacingCommentID = replaces
    }

    /// Puts a reply that didn't go out back in the composer: its
    /// attachments at the front of the tray, ahead of anything attached
    /// meanwhile, and its text unless something new has been typed.
    ///
    /// When this view model no longer shows the item (its page closed
    /// while the reply uploaded), the reply goes to the item's saved box
    /// instead (`UnsentReplyStore.giveBack`) — into the page showing the
    /// item now, if one is, or onto disk for the next time it opens.
    /// Without a store a closed item has no tray to go back to: its staged
    /// copies are deleted, and a leading voice note is moved back to the
    /// recorder's file instead, for `VoiceNoteSession`'s Retry.
    private func restoreUnsent(_ attachments: [StagedAttachment], text pending: String,
                               note: LeadingVoiceNote?, localID: String) {
        removeSendingReply(localID)
        if let unsentReplies {
            defer { unsentReplies.endSend(localID, for: unsentPlace, epoch: unsentEpoch) }
            if isStopped || isStandIn || (!isLiveBox && unsentReplies.box(for: unsentPlace) != nil) {
                unsentReplies.giveBack(UnsentReply(text: pending, attachments: attachments),
                                       to: unsentPlace, epoch: unsentEpoch)
                return
            }
        }
        if draft.isEmpty { draft = pending }
        guard isStopped else {
            stagedAttachments = attachments + stagedAttachments
            return
        }
        for attachment in attachments {
            if let note, attachment.id == note.attachment.id {
                try? FileManager.default.moveItem(at: attachment.url, to: note.recording)
            }
            attachment.deleteStagedCopy()
        }
    }

    /// The largest file the tray accepts. Tracker uploads have always been
    /// capped here (the Mac pane's old attach path enforced it); the check
    /// runs at attach time so an oversized file is refused while the user
    /// is still looking at what they picked, not at Send.
    public nonisolated static let maxAttachmentBytes = AttachmentLimits.maxBytes

    /// The refusal for a file over `maxAttachmentBytes`, shared with the
    /// iOS host's pre-read check so both say the same thing.
    public nonisolated static func oversizeMessage(filename: String) -> String {
        "\(filename) is larger than 100 MB and wasn't attached."
    }

    // MARK: Staged attachments

    /// Empties the tray and deletes every staged copy.
    public func discardAttachments() {
        stagedAttachments.forEach { $0.deleteStagedCopy() }
        stagedAttachments = []
    }

    /// Removes one attachment from the tray (its ✕) and deletes its copy.
    public func removeAttachment(id: UUID) {
        guard let index = stagedAttachments.firstIndex(where: { $0.id == id }) else { return }
        stagedAttachments.remove(at: index).deleteStagedCopy()
    }

    // MARK: Item action buttons (contract 2026-09-24)

    /// The tap being enqueued right now. Held until the enqueue has
    /// returned AND the view model holds the store's own answer (the
    /// queued row, or the item the posted tap updated) — the streams
    /// report both a hop later, and clearing any earlier let the button
    /// flicker back to unselected and take a duplicate second tap
    /// (review, PR #242).
    private var enqueueingAction: String?
    /// Whether the in-flight tap's row has been seen queued, by the outbox
    /// stream or by `chooseAction`'s own read once the enqueue returned —
    /// only then does the row's later absence mean it left the outbox.
    private var sawEnqueuedRow = false

    /// The action buttons to draw: the item's actions while it is open,
    /// none once it is closed. A spawn ask whose card is drawn answers on
    /// the card's own buttons; the item's Approve and Decline (the same
    /// answer on the journal) would only repeat them. Without the card the
    /// item's own buttons answer it.
    public var offeredActions: [String] {
        if spawnConsent?.request != nil { return [] }
        return item?.offeredActions ?? []
    }

    /// Which offered action shows as chosen: a tap still on its way (in
    /// flight, then the newest queued one) outranks the journal's
    /// `chosen_action`, since it is the user's latest word. A label the
    /// item no longer offers never shows — the agent may have replaced the
    /// actions, and the journal will reject a tap on a withdrawn one.
    public var selectedAction: String? {
        let offered = offeredActions
        guard !offered.isEmpty else { return nil }
        // A queued tap on a comment's buttons is that comment's answer,
        // never the item's — even when both offer the same label.
        let queued = pendingComments.last(where: { !$0.isRejected && $0.commentAction != nil && $0.commentReplyTo == nil })?.commentAction
        for candidate in [enqueueingAction, queued, item?.chosenAction] {
            if let candidate, offered.contains(candidate) { return candidate }
        }
        return nil
    }

    /// Answers the item with one of its actions: exactly as if the user
    /// had typed the label as a reply (the journal hands the item back to
    /// the agent), plus `action` so the journal records which button it
    /// was. Goes through the same offline-safe outbox as a typed reply and
    /// leaves `draft` alone. Ignored for a label the item does not offer
    /// (closed, or replaced meanwhile), for the one already chosen or on
    /// its way, and while another write is in flight (`isBusy` — a tap
    /// racing a close would reopen the item).
    public func chooseAction(_ label: String) async {
        // A multi-select question is answered with `sendSelection`.
        guard !isBusy, item?.multiSelect != true, offeredActions.contains(label), label != selectedAction else { return }
        enqueueingAction = label
        sawEnqueuedRow = false
        // A step-up item's tap is confirmed, signed and posted at once; it
        // never waits in the outbox.
        if let item, let sent = await sendSigned(item: item, comment: nil, label: label) {
            if let fresh = try? store.item(id: itemID) {
                self.item = fresh
                subscribeConsentRows()
                refreshSpawnConsent()
            }
            // Sent: the marker stays until the item stream shows the
            // choice, as for a queued tap (a snapshot from before the tap
            // can still arrive). Not sent: the button is free again.
            if !sent, enqueueingAction == label { enqueueingAction = nil }
            return
        }
        // An approval is posted now or not at all; with no connection it
        // comes back with the reason and the button is free again (the
        // reads below find no queued row and no recorded choice).
        if case .notSent(let reason) = await sync.sendTap(itemID: itemID, localID: UUID().uuidString, label: label, replyTo: nil) {
            error = reason
        }
        // Take the store's answer now rather than waiting on the streams:
        // the row still queued (offline) or the item the posted tap
        // updated. Only then does the in-flight marker give way.
        let rows = try? store.itemOutboxRows(itemID: itemID)
        if let rows { pendingComments = rows }
        let fresh = try? store.item(id: itemID)
        if let fresh {
            item = fresh
            subscribeConsentRows()
            refreshSpawnConsent()
        }
        // The marker outlives this read until the ITEM STREAM confirms the
        // choice: a snapshot the streams had already in flight (an empty
        // outbox, the item before the tap) can land after the read above,
        // and without the marker the button would drop to unselected and
        // take a duplicate tap (CodeRabbit, PR #242). Stream snapshots
        // arrive in order, so the first one that carries the choice is
        // newer than any stale one. Only a tap that landed nowhere — no
        // queued row, no recorded choice — clears it now.
        // A refused tap is not on its way: it lets go too.
        let queued = rows?.contains { !$0.isRejected && $0.commentAction == label && $0.commentReplyTo == nil } ?? false
        if queued, enqueueingAction == label { sawEnqueuedRow = true }
        if !queued, fresh?.chosenAction != label, enqueueingAction == label { enqueueingAction = nil }
    }

    /// Hands the in-flight tap over to the journal once the item stream
    /// reports it as the choice — or drops it when the item stops offering
    /// the label (the agent replaced the actions; the tap is re-sent as a
    /// typed reply).
    /// A queued tap leaves the outbox either posted — the item carrying
    /// the choice is written in the same transaction as the row's delete —
    /// or dropped as poison, which writes no item (Bugbot, PR #242). Once
    /// the row has been seen and a snapshot stops showing it, the store's
    /// item says which: confirmed, or gone, and the marker yields either way.
    /// The store is asked first whether the row has really gone: on a pool
    /// the stream coalesces commits, so the snapshot that first lacks the
    /// row may be one from before the enqueue, or may be the only one after
    /// a queue-and-drop the stream never showed the row for.
    private func settleEnqueueingAction(outbox rows: [ItemOutboxRecord]) {
        guard let pending = enqueueingAction else { return }
        // A refused row stays in the outbox but has left delivery: it
        // counts as gone, so the marker yields.
        let isTap: (ItemOutboxRecord) -> Bool = { !$0.isRejected && $0.commentAction == pending && $0.commentReplyTo == nil }
        if rows.contains(where: isTap) { sawEnqueuedRow = true; return }
        guard sawEnqueuedRow else { return }
        if let stored = try? store.itemOutboxRows(itemID: itemID), stored.contains(where: isTap) { return }
        if let fresh = try? store.item(id: itemID) { item = fresh }
        enqueueingAction = nil
        sawEnqueuedRow = false
    }

    private func settleEnqueueingAction(with fresh: TrackerItem?) {
        guard let pending = enqueueingAction else { return }
        if fresh?.chosenAction == pending || !(fresh?.offeredActions.contains(pending) ?? false) {
            enqueueingAction = nil
        }
    }

    // MARK: Comment action buttons (contract 2026-10-04)

    /// The taps on comments' buttons being enqueued right now, by asking
    /// comment id — `enqueueingAction`, one per question, held for the
    /// same reason and until the same kind of proof: the outbox row, or
    /// the asking comment carrying the choice.
    private var enqueueingCommentActions: [String: String] = [:]
    /// The asking comments whose in-flight tap has been seen queued, by the
    /// outbox stream or by `chooseCommentAction`'s own read.
    private var sawEnqueuedCommentRows: Set<String> = []

    /// Which label shows as chosen under each comment that offers buttons,
    /// by comment id. As for the item's own buttons, a tap still on its way
    /// (in flight, then the newest queued one for that comment) outranks
    /// the journal's `chosen_action`, and a label the comment doesn't offer
    /// never shows. Empty once the item is closed: no buttons draw then.
    public var selectedCommentActions: [String: String] {
        guard let item, item.state == .open else { return [:] }
        var selected: [String: String] = [:]
        for comment in comments where !comment.actions.isEmpty {
            let queued = pendingComments.last(where: { !$0.isRejected && $0.commentAction != nil && $0.commentReplyTo == comment.id })?.commentAction
            for candidate in [enqueueingCommentActions[comment.id], queued, comment.chosenAction] {
                if let candidate, comment.actions.contains(candidate) { selected[comment.id] = candidate; break }
            }
        }
        return selected
    }

    /// Answers a follow-up question with one of its comment's buttons:
    /// `chooseAction`, with `reply_to` naming the asking comment so the
    /// journal records the choice on that comment and leaves the item's
    /// own alone. Same outbox, same guards — ignored for a comment or a
    /// label the thread doesn't offer, for the one already chosen or on
    /// its way, on a closed item, and while another write is in flight.
    public func chooseCommentAction(commentID: String, label: String) async {
        guard !isBusy, let item, let asking = comments.first(where: { $0.id == commentID }), !asking.multiSelect,
              asking.offeredActions(itemIsOpen: item.state == .open).contains(label),
              label != selectedCommentActions[commentID] else { return }
        enqueueingCommentActions[commentID] = label
        sawEnqueuedCommentRows.remove(commentID)
        if let sent = await sendSigned(item: item, comment: asking, label: label) {
            if let fresh = try? store.item(id: itemID) { self.item = fresh }
            if let thread = try? store.comments(itemID: itemID) { comments = thread }
            // As above: a sent tap's marker waits for the comments stream.
            if !sent, enqueueingCommentActions[commentID] == label { clearEnqueueingCommentAction(commentID) }
            return
        }
        if case .notSent(let reason) = await sync.sendTap(itemID: itemID, localID: UUID().uuidString, label: label, replyTo: commentID) {
            error = reason
        }
        // The store's answer now, as in `chooseAction`: the row still
        // queued (offline), or the thread the posted tap updated — the
        // drain marks the asking comment in the transaction that removes
        // the row.
        let rows = try? store.itemOutboxRows(itemID: itemID)
        if let rows { pendingComments = rows }
        if let fresh = try? store.item(id: itemID) {
            self.item = fresh
            subscribeConsentRows()
            refreshSpawnConsent()
        }
        let thread = try? store.comments(itemID: itemID)
        if let thread { comments = thread }
        // Held until the COMMENTS STREAM confirms the choice, for the
        // reason `chooseAction` holds its own; only a tap that landed
        // nowhere — no queued row, no recorded choice — clears now.
        let queued = rows?.contains { !$0.isRejected && $0.commentAction == label && $0.commentReplyTo == commentID } ?? false
        let recorded = thread?.first { $0.id == commentID }?.chosenAction == label
        if queued, enqueueingCommentActions[commentID] == label { sawEnqueuedCommentRows.insert(commentID) }
        if !queued, !recorded, enqueueingCommentActions[commentID] == label { clearEnqueueingCommentAction(commentID) }
    }

    /// The View secret sheet's model for this item's View card: it signs
    /// the tap with this view model's signer and reads the card through
    /// the same journal.
    public func secretViewer(for link: SecretViewLink) -> SecretViewModel {
        SecretViewModel(link: link, api: api, signer: approvalSigner)
    }

    /// Sends a tap that needs a signature. `nil` when no signature applies
    /// and the outbox should take it; otherwise whether it was sent (not
    /// sent: cancelled, or refused with `error` saying why).
    private func sendSigned(item: TrackerItem, comment: TrackerComment?, label: String) async -> Bool? {
        // A spawn ask's task, as its card carries it: the only text a
        // consent approval for it may be signed over.
        let task = comment == nil ? spawnConsent?.request?.task : nil
        switch await StepUpTap.send(item: item, comment: comment, label: label, verifiedText: task, chatAsks: chatAsks, api: api, sync: sync,
                                    signer: approvalSigner) {
        case .unsigned: return nil
        case .sent: return true
        case .cancelled: return false
        case .failed(let message):
            error = message
            return false
        }
    }

    private func clearEnqueueingCommentAction(_ commentID: String) {
        enqueueingCommentActions[commentID] = nil
        sawEnqueuedCommentRows.remove(commentID)
    }

    /// `settleEnqueueingAction(outbox:)` for the comment taps: once a tap's
    /// row has been seen and a snapshot stops showing it (the store
    /// agreeing, for the same reason), the row was posted or dropped, and
    /// the store's thread says which.
    private func settleEnqueueingCommentActions(outbox rows: [ItemOutboxRecord]) {
        var left = false
        var stored: [ItemOutboxRecord]?
        for (commentID, pending) in enqueueingCommentActions {
            let isTap: (ItemOutboxRecord) -> Bool = { !$0.isRejected && $0.commentAction == pending && $0.commentReplyTo == commentID }
            if rows.contains(where: isTap) {
                sawEnqueuedCommentRows.insert(commentID)
            } else if sawEnqueuedCommentRows.contains(commentID) {
                if stored == nil { stored = (try? store.itemOutboxRows(itemID: itemID)) ?? [] }
                if stored?.contains(where: isTap) == true { continue }
                clearEnqueueingCommentAction(commentID)
                left = true
            }
        }
        if left, let thread = try? store.comments(itemID: itemID) { comments = thread }
    }

    /// Hands an in-flight tap over to the journal once the comments stream
    /// reports it as the asking comment's choice — or drops it when that
    /// comment stops offering the label. A snapshot without the comment
    /// proves neither (a stale one can predate the thread), so it waits.
    private func settleEnqueueingCommentActions(with thread: [TrackerComment]) {
        for (commentID, pending) in enqueueingCommentActions {
            guard let asking = thread.first(where: { $0.id == commentID }) else { continue }
            if asking.chosenAction == pending || !asking.actions.contains(pending) { clearEnqueueingCommentAction(commentID) }
        }
    }

    // MARK: Multi-select answers

    /// The labels ticked on each multi-select question but not sent yet,
    /// keyed by asking comment id (`""` for the item's own question). A
    /// question with no entry shows its latest answer ticked.
    private var tickDrafts: [String: Set<String>] = [:]
    /// The answers being enqueued right now, by question — held, as
    /// `enqueueingAction` is, until the outbox row or the journal's
    /// `chosen_actions` proves the answer, so the ticks never flick back.
    private var enqueueingSelections: [String: [String]] = [:]
    /// The questions whose in-flight answer has been seen queued.
    private var sawEnqueuedSelectionRows: Set<String> = []

    private static func selectionKey(_ commentID: String?) -> String { commentID ?? "" }
    private static func commentID(ofSelectionKey key: String) -> String? { key.isEmpty ? nil : key }

    /// The labels a multi-select question offers: the item's own when
    /// `commentID` is `nil`, else that comment's. Empty for a one-tap
    /// question, a closed item, and a spawn ask whose card answers it.
    public func multiSelectLabels(commentID: String?) -> [String] {
        guard let item else { return [] }
        guard let commentID else { return item.multiSelect ? offeredActions : [] }
        guard let asking = comments.first(where: { $0.id == commentID }), asking.multiSelect else { return [] }
        return asking.offeredActions(itemIsOpen: item.state == .open)
    }

    /// The labels of a multi-select question's latest answer, in offered
    /// order: one on its way (in flight, then the newest queued) outranks
    /// the journal's `chosen_actions`, as a tap does. Labels the question
    /// no longer offers are left out. Empty before any answer.
    public func answeredSelection(commentID: String?) -> [String] {
        let offered = multiSelectLabels(commentID: commentID)
        guard !offered.isEmpty else { return [] }
        let queued = pendingComments.last(where: { !$0.isRejected && $0.commentSelected != nil && $0.commentReplyTo == commentID })?
            .commentSelected
        let recorded = commentID == nil ? item?.chosenActions : comments.first(where: { $0.id == commentID })?.chosenActions
        for candidate in [enqueueingSelections[Self.selectionKey(commentID)], queued, recorded] {
            guard let candidate else { continue }
            let kept = offered.filter(candidate.contains)
            if !kept.isEmpty { return kept }
        }
        return []
    }

    /// What a multi-select question draws, or `nil` for any other.
    public func multiSelectState(commentID: String?) -> ItemMultiSelectState? {
        let offered = multiSelectLabels(commentID: commentID)
        guard !offered.isEmpty else { return nil }
        let answered = Set(answeredSelection(commentID: commentID))
        let ticked = (tickDrafts[Self.selectionKey(commentID)] ?? answered).intersection(offered)
        return ItemMultiSelectState(labels: offered, ticked: ticked, answered: answered,
                                    canSend: !isBusy && !ticked.isEmpty && ticked != answered)
    }

    /// The item's own multi-select question, or `nil`.
    public var itemMultiSelect: ItemMultiSelectState? { multiSelectState(commentID: nil) }

    /// Each follow-up comment's multi-select question, by comment id.
    public var commentMultiSelects: [String: ItemMultiSelectState] {
        var states: [String: ItemMultiSelectState] = [:]
        for comment in comments where comment.multiSelect {
            if let state = multiSelectState(commentID: comment.id) { states[comment.id] = state }
        }
        return states
    }

    /// Ticks or unticks one label of a multi-select question. Nothing is
    /// sent until `sendSelection`; ticking back to the latest answer drops
    /// the edit.
    public func toggleTick(_ label: String, commentID: String?) {
        guard let state = multiSelectState(commentID: commentID), state.labels.contains(label) else { return }
        var ticked = state.ticked
        if ticked.contains(label) { ticked.remove(label) } else { ticked.insert(label) }
        tickDrafts[Self.selectionKey(commentID)] = ticked == state.answered ? nil : ticked
    }

    /// Ticks every label of a multi-select question (`all` true), or
    /// unticks them all. Like `toggleTick`, nothing is sent, and landing on
    /// the latest answer drops the edit.
    public func setAllTicked(_ all: Bool, commentID: String?) {
        guard let state = multiSelectState(commentID: commentID) else { return }
        let ticked: Set<String> = all ? Set(state.labels) : []
        tickDrafts[Self.selectionKey(commentID)] = ticked == state.answered ? nil : ticked
    }

    /// Sends the ticked labels as the answer to a multi-select question —
    /// `selected`, with `reply_to` for a follow-up comment's — through the
    /// same offline-safe outbox as a tap. The labels go in offered order
    /// and, as the body, joined the way the journal joins them, so the
    /// answer reads the same while it waits. Ignored while Send is not
    /// live (nothing ticked, the answer unchanged, a write in flight).
    public func sendSelection(commentID: String?) async {
        guard let state = multiSelectState(commentID: commentID), state.canSend else { return }
        // The journal never pairs multi-select with step-up; should a
        // step-up question ever carry it, refuse rather than send an
        // answer unsigned.
        let asking = commentID.flatMap { id in comments.first { $0.id == id } }
        if item?.stepUp == true || asking?.stepUp == true {
            error = "This answer needs a signature from your approval key, which multi-select answers can't carry."
            return
        }
        let key = Self.selectionKey(commentID)
        let labels = state.labels.filter(state.ticked.contains)
        enqueueingSelections[key] = labels
        sawEnqueuedSelectionRows.remove(key)
        tickDrafts[key] = nil
        await sync.enqueueSelection(itemID: itemID, localID: UUID().uuidString, selected: labels,
                                    body: labels.joined(separator: ", "), replyTo: commentID)
        // The store's answer now, as after a tap: the row still queued, or
        // the item / thread the posted answer updated.
        let rows = try? store.itemOutboxRows(itemID: itemID)
        if let rows { pendingComments = rows }
        let fresh = try? store.item(id: itemID)
        if let fresh { item = fresh }
        let thread = try? store.comments(itemID: itemID)
        if let thread { comments = thread }
        let queued = rows?.contains(where: Self.isSelectionRow(labels, commentID: commentID)) ?? false
        let recorded = commentID == nil ? fresh?.chosenActions : thread?.first(where: { $0.id == commentID })?.chosenActions
        if queued, enqueueingSelections[key] == labels { sawEnqueuedSelectionRows.insert(key) }
        if !queued, Set(recorded ?? []) != Set(labels), enqueueingSelections[key] == labels { clearEnqueueingSelection(key) }
    }

    private static func isSelectionRow(_ labels: [String], commentID: String?) -> (ItemOutboxRecord) -> Bool {
        { !$0.isRejected && $0.commentSelected == labels && $0.commentReplyTo == commentID }
    }

    private func clearEnqueueingSelection(_ key: String) {
        enqueueingSelections[key] = nil
        sawEnqueuedSelectionRows.remove(key)
    }

    /// Once an in-flight answer's row has been seen and has left the
    /// outbox (the store agreeing), it was posted or dropped: the marker
    /// yields, and the store's item and thread say which.
    private func settleEnqueueingSelections(outbox rows: [ItemOutboxRecord]) {
        guard !enqueueingSelections.isEmpty else { return }
        var left = false
        var stored: [ItemOutboxRecord]?
        for (key, pending) in enqueueingSelections {
            let isRow = Self.isSelectionRow(pending, commentID: Self.commentID(ofSelectionKey: key))
            if rows.contains(where: isRow) {
                sawEnqueuedSelectionRows.insert(key)
            } else if sawEnqueuedSelectionRows.contains(key) {
                if stored == nil { stored = (try? store.itemOutboxRows(itemID: itemID)) ?? [] }
                if stored?.contains(where: isRow) == true { continue }
                clearEnqueueingSelection(key)
                left = true
            }
        }
        guard left else { return }
        if let fresh = try? store.item(id: itemID) { item = fresh }
        if let thread = try? store.comments(itemID: itemID) { comments = thread }
    }

    /// The item's own answer is handed over once the item stream records
    /// it, or dropped once the item stops offering one of its labels.
    private func settleEnqueueingSelections(item fresh: TrackerItem?) {
        guard let pending = enqueueingSelections[""] else { return }
        let offered = fresh?.offeredActions ?? []
        if Set(fresh?.chosenActions ?? []) == Set(pending) || !pending.allSatisfy(offered.contains) { clearEnqueueingSelection("") }
    }

    /// The same for each follow-up comment's answer, from the comments
    /// stream. A snapshot without the asking comment proves nothing.
    private func settleEnqueueingSelections(thread: [TrackerComment]) {
        for (key, pending) in enqueueingSelections where !key.isEmpty {
            guard let asking = thread.first(where: { $0.id == key }) else { continue }
            if Set(asking.chosenActions) == Set(pending) || !pending.allSatisfy(asking.actions.contains) { clearEnqueueingSelection(key) }
        }
    }

    /// Uploads and enqueues an attachment-only comment (body `""`) without
    /// ever reading or clearing `draft` or the tray. Only a voice note that
    /// couldn't be staged uses it (`sendUnstagedVoiceNote`): it goes out
    /// alone rather than not at all.
    func submitAttachments(_ attachments: [(data: Data, name: String, mime: String)]) async -> Bool {
        guard !attachments.isEmpty else { return true }
        busyCount += 1
        defer { busyCount -= 1 }
        var uploaded: [TrackerAttachment] = []
        do {
            for a in attachments {
                let ref = try await api.uploadMedia(a.data, contentType: a.mime)
                uploaded.append(TrackerAttachment(blobRef: ref, mime: a.mime, name: a.name, size: Int64(a.data.count)))
            }
        } catch {
            self.error = "Couldn't upload an attachment: \(error.localizedDescription)"
            return false
        }
        await sync.enqueueComment(itemID: itemID, localID: UUID().uuidString, body: "", attachments: uploaded, action: nil, replyTo: nil)
        return true
    }

    /// What a voice note travels as, whatever the recorder named its file.
    static let voiceNoteFilename = "voice-note.m4a"
    static let voiceNoteMimeType = "audio/mp4"

    /// Moves a finished recording into the staging directory as a voice
    /// note. A seam so a test can make staging fail (a full disk).
    @ObservationIgnored
    var stageVoiceNote: (URL) throws -> StagedAttachment = { url in
        try StagedAttachment.stage(moving: url, filename: ItemDetailViewModel.voiceNoteFilename,
                                   mimeType: ItemDetailViewModel.voiceNoteMimeType)
    }

    /// Sends a recorded voice note together with whatever the reply holds,
    /// as `ComposerViewModel.sendVoiceNote` does in
    /// chat: ONE comment, the typed text as its body, the note as the
    /// first attachment and the tray after it, so the agent gets the text,
    /// the transcript and the attachments in one 📌 turn. With nothing
    /// typed or staged it is the voice-only comment it always was.
    ///
    /// The recording is staged (moved into the tray's directory) and sent
    /// through the send button's path, so the field and tray clear as the
    /// send starts and a failure restores them the same way, the note at
    /// the head of the tray: the whole reply is back as it was composed and
    /// Send re-sends it as one. The session's file has moved, so its
    /// failure row offers Dismiss, not a second Retry. When the item has
    /// closed meanwhile there is no tray to go back to: the note is moved
    /// back to the recorder's file and the row keeps Retry.
    ///
    /// An empty or unreadable recording is deleted (it will read the same
    /// way again). If staging fails the note goes out on its own straight
    /// from the recorder's file, leaving the draft and tray alone.
    ///
    /// Returns `nil` once queued, or the failure's message for
    /// `VoiceNoteSession`, which reports it app-wide (the note may have been
    /// recorded while this item was off screen). Reported there ONLY: `error`
    /// is left clear, as the chat path does, so the item's own alert doesn't
    /// repeat it — or outlive a Retry that went through.
    @discardableResult
    public func sendVoiceNote(url: URL) async -> String? {
        guard let data = try? Data(contentsOf: url), !data.isEmpty else {
            try? FileManager.default.removeItem(at: url)
            return "Voice note was empty."
        }
        let staged: StagedAttachment
        do {
            staged = try stageVoiceNote(url)
        } catch {
            return await sendUnstagedVoiceNote(data, url: url)
        }
        guard let failure = await sendReply(leading: LeadingVoiceNote(attachment: staged, recording: url)) else {
            return nil
        }
        // With a store the note is always back in the item's reply box,
        // even when this page has closed.
        return isStopped && unsentReplies == nil ? failure : "\(failure) — it's back in the reply."
    }

    /// The note alone, from the recorder's own file, which is deleted once
    /// sent and kept for `VoiceNoteSession`'s Retry when the send fails.
    private func sendUnstagedVoiceNote(_ data: Data, url: URL) async -> String? {
        let ok = await submitAttachments([(data, Self.voiceNoteFilename, Self.voiceNoteMimeType)])
        if ok {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        let message = error ?? "Couldn't send the voice note."
        error = nil
        return message
    }

    public func close(resolution: ItemResolution, comment: String?) async {
        await run { _ = try await self.api.closeItem(id: self.itemID, resolution: resolution, comment: comment) }
    }

    public func reverse() async { await close(resolution: .reversed, comment: nil) }

    private func run(_ op: @escaping () async throws -> Void) async {
        busyCount += 1
        defer { busyCount -= 1 }
        do { try await op(); await sync.refreshItem(id: itemID) }
        catch { self.error = error.localizedDescription }
    }
}

extension ItemDetailViewModel: UnsentReplyBox {
    /// A reply an earlier page for this item couldn't send, back in this
    /// box: its files ahead of the tray, its text after what is typed.
    public func takeBack(_ reply: UnsentReply) {
        // While Edit has a queued reply's text in the box, the returned
        // reply is held aside, not sent with the edit (`heldDuringEdit`).
        if isEditing {
            heldDuringEdit = UnsentReplyStore.merge(reply, into: heldDuringEdit)
            return
        }
        let merged = UnsentReplyStore.merge(reply, into: UnsentReply(text: draft, attachments: stagedAttachments))
        draft = merged.text
        stagedAttachments = merged.attachments
    }
}

extension ItemDetailViewModel: AttachmentStaging {
    /// Stages each file into the reply's tray — the choke point every attach
    /// route (paperclip, photo picker, paste, drop) goes through, as
    /// `ComposerViewModel.attachFiles(_:)` is for chat. The caller keeps its
    /// file: ours is a copy, made off the main actor (a dropped video is not
    /// a main-thread read) and up front, because several routes hand over a
    /// URL that stops being readable once their callback returns. A file
    /// that can't be read, or is over `maxAttachmentBytes`, is reported and
    /// skipped; the rest are still staged.
    public func attachFiles(_ urls: [URL]) async {
        await stage(urls, moving: false)
    }

    /// Temporary files the app wrote itself (a paste, a picked photo, a
    /// file read out of its security scope): MOVED into the tray rather
    /// than copied, so each attachment exists once on disk instead of as a
    /// temp file plus a staged copy nobody deletes. A refused file is
    /// deleted too.
    public func attachTemporaryFiles(_ urls: [URL]) async {
        await stage(urls, moving: true)
        // The files have moved (or been refused and deleted): this clears
        // the per-item directories they waited in.
        for url in urls { PastedAttachment.removeStagingFile(url) }
    }

    public func reportAttachmentError(_ message: String) {
        error = message
    }

    private func stage(_ urls: [URL], moving: Bool) async {
        for url in urls {
            let staged = await Task.detached(priority: .userInitiated) { () -> Result<StagedAttachment, AttachmentStagingError> in
                let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int
                if let size, size > Self.maxAttachmentBytes {
                    if moving { try? FileManager.default.removeItem(at: url) }
                    return .failure(AttachmentStagingError(message: Self.oversizeMessage(filename: url.lastPathComponent)))
                }
                do {
                    return .success(moving ? try StagedAttachment.stage(moving: url) : try StagedAttachment.stage(copying: url))
                } catch {
                    return .failure(AttachmentStagingError(message: "Couldn't read \(url.lastPathComponent): \(error.localizedDescription)"))
                }
            }.value
            switch staged {
            case .success(let attachment):
                // The item closed (or another page took it over) while this
                // was copying: it goes to the item's box, or, without a
                // store, nothing will show or send it.
                if let unsentReplies, unsentReplies.epoch != unsentEpoch {
                    // Signed out while this was copying.
                    attachment.deleteStagedCopy()
                } else if !isStopped, !isStandIn,
                          unsentReplies?.box(for: unsentPlace).map({ $0 === self }) ?? true {
                    stagedAttachments.append(attachment)
                } else if let unsentReplies {
                    unsentReplies.giveBack(UnsentReply(attachments: [attachment]), to: unsentPlace, epoch: unsentEpoch)
                } else {
                    attachment.deleteStagedCopy()
                }
            case .failure(let failure):
                error = failure.message
            }
        }
    }
}

/// Why a file didn't make it into the reply tray, worded for the tracker alert.
struct AttachmentStagingError: Error {
    let message: String
}
