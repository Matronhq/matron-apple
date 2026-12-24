import Foundation
import os
import Observation
import MatronJournal
import MatronModels

/// The user's journal settings (`GET` / `PATCH /settings`): the "Send
/// things I need to read to For you" switch, auto-archive and the display
/// mode, which also sets where the Coordinator chat starts. Reads
/// `GET /settings` on reconnect and on return to the front, paced by `RefreshPacer` (the live frame has no replay, so one missed while offline
/// is caught there) and applies live `settings` control frames as they land.
/// A write shows at once; a failed `PATCH` puts the switch back. Mirrors
/// `NotifySettingsStore`, without its overlapping-writes replay: there is
/// one switch, so the newest write simply wins.
@Observable @MainActor
public final class UserSettingsStore {
    private static let logger = Logger(subsystem: "chat.matron", category: "user-settings")

    /// `nil` until the first `GET /settings` answers.
    public private(set) var settings: UserSettings? {
        didSet {
            // Only a real change: the first answer saying Quiet changes
            // nothing (the apps act on Quiet until the journal answers).
            if (settings?.effectiveDisplayMode ?? .quiet) != (oldValue?.effectiveDisplayMode ?? .quiet) {
                displayModeRevision += 1
            }
        }
    }
    /// Bumped each time the display mode changes, here or from another
    /// device: a chat that showed everything for a jump starts from the
    /// new mode (`ChatViewModel.startQuietView`).
    public private(set) var displayModeRevision = 0
    /// The journal's latest word (a read, a live frame or a write's
    /// answer), as opposed to `settings`, which also shows writes still on
    /// their way. A failed write goes back to this, not to what the screen
    /// showed when it started: that may have been another write that fails
    /// too.
    private var confirmed: UserSettings?
    /// `nil` until the journal answers; `false` once `GET /settings` 404s —
    /// a journal predating the route, where the settings screens hide the
    /// switch.
    public private(set) var isSupported: Bool?
    /// The last failed write, for the screen to show. Cleared by the next
    /// success.
    public private(set) var errorMessage: String?
    /// The last failed auto-archive write, shown under that choice.
    public private(set) var autoArchiveErrorMessage: String?

    /// The switch's words, in one place so the iPhone and the Mac say the
    /// same thing.
    public static let noticesTitle = "Send things I need to read to For you"
    public static let noticesFooter = "Agents file things you should read as items with a Seen button, instead of leaving them in chat."

    /// Whether the settings screens show the switch at all.
    public var showsNoticesSwitch: Bool { isSupported != false && settings != nil }

    /// The last failed display mode write, shown under that choice.
    public private(set) var displayModeErrorMessage: String?
    /// The last failed auto-approve write, shown under that switch.
    public private(set) var autoApproveErrorMessage: String?

    /// The auto-approve switch's words, shared by the iPhone and the Mac
    /// (and the web app).
    public static let autoApproveTitle = "Auto-approve spawns and chat invites I ask for"

    /// Whether the Coordinator settings show the auto-approve switch: only
    /// on a journal that reports it.
    public var showsAutoApprove: Bool { isSupported != false && settings?.autoApproveCoordinatorAsks != nil }

    /// The display mode to act on: Quiet until the journal answers, and on
    /// a journal that sends none.
    public var displayMode: DisplayMode { settings?.effectiveDisplayMode ?? .quiet }

    /// The display mode choice's words, shared by the iPhone and the Mac.
    public static let displayModeTitle = "Display mode"
    public static let displayModeFooter = "How much of each conversation the apps show, on all your devices. It changes only what is shown, never what an agent may do."

    /// Whether the settings screens offer the display mode choice: only on
    /// a journal that reports it.
    public var showsDisplayMode: Bool { isSupported != false && settings?.displayMode != nil }

    /// Whether the Coordinator chat starts in its quiet view: only in the
    /// Quiet display mode. Standard and Developer show every event.
    public var coordinatorStartsQuiet: Bool { displayMode.coordinatorStartsQuiet }

    /// The auto-archive choice's words, shared by the iPhone and the Mac.
    public static let autoArchiveTitle = "Archive idle conversations"
    public static let autoArchiveFooter = "Conversations with no messages for this long move to Archived. Pinned conversations, running sessions and anything with an open item or mission stay. Nothing is deleted, and a new message brings a conversation back."

    /// Whether the settings screens offer the auto-archive choice: only on a
    /// journal that reports it.
    public var showsAutoArchive: Bool { isSupported != false && settings?.autoArchiveDays != nil }

    /// The choices to offer: the standard ones, plus the stored value when
    /// it is not one of them (set on another device or by an agent).
    public var autoArchiveChoices: [Int] {
        let standard = UserSettings.autoArchiveChoices
        guard let current = settings?.autoArchiveDays, !standard.contains(current) else { return standard }
        return (standard + [current]).sorted()
    }

    private let api: any UserSettingsProviding
    private let updates: @Sendable () -> AsyncStream<UserSettings>
    private let connectionStates: @Sendable () -> AsyncStream<SyncConnectionState>
    /// Bumped whenever `settings` takes a newer answer: a live frame, a
    /// write, or `stop()`. A `GET` applies its answer — or its 404 — only
    /// when the epoch is unchanged since it started; otherwise it is older
    /// news and is dropped (the `NotifySettingsStore` epoch rule).
    private var epoch = 0
    /// `PATCH`es still in flight, and how many have landed (either way).
    /// A `GET` that answers while a write is out, or after one landed
    /// since it started, may predate that write on the journal, so it
    /// never replaces the switch the user just flipped.
    private var writesInFlight = 0
    private var writesLanded = 0
    private var updatesTask: Task<Void, Never>?
    private var statesTask: Task<Void, Never>?
    private var foregroundTask: Task<Void, Never>?
    /// Paces the re-reads on reconnect and on return to the front.
    private let pacer: RefreshPacer
    private let reader: PacedReader

    public init(api: any UserSettingsProviding,
                updates: @escaping @Sendable () -> AsyncStream<UserSettings>,
                connectionStates: @escaping @Sendable () -> AsyncStream<SyncConnectionState>,
                pacer: RefreshPacer = RefreshPacer()) {
        self.api = api
        self.updates = updates
        self.connectionStates = connectionStates
        self.pacer = pacer
        self.reader = PacedReader(pacer: pacer)
    }

    public func start() {
        guard updatesTask == nil else { return }
        let stream = updates()
        updatesTask = Task { [weak self] in
            for await settings in stream {
                guard !Task.isCancelled else { return }
                self?.applyLive(settings)
            }
        }
        // The state stream replays `.running` once caught up, cold start
        // included, so this is also the first read.
        let states = connectionStates()
        statesTask = Task { [weak self] in
            for await state in states {
                guard !Task.isCancelled else { return }
                // Paced: a phone reconnects each time it is opened or woken.
                if case .running = state { await self?.requestRead() }
            }
        }
        let foreground = pacer.foregroundSignals()
        foregroundTask = Task { [weak self] in
            for await _ in foreground {
                guard !Task.isCancelled else { return }
                await self?.requestRead()
            }
        }
    }

    public func stop() {
        updatesTask?.cancel()
        statesTask?.cancel()
        foregroundTask?.cancel()
        foregroundTask = nil
        reader.cancel()
        updatesTask = nil
        statesTask = nil
        // A `GET` still in flight must not land after this.
        epoch += 1
    }

    /// A reconnect or a return to the front asks for a re-read
    /// (`PacedReader`).
    private func requestRead() async {
        await reader.request { [weak self] in await self?.refresh() }
    }

    /// `GET /settings`. A transport failure keeps what is shown. The answer
    /// (or a 404) lands only if no write or live frame has come in since
    /// the request started and no write is still in flight.
    public func refresh() async {
        let start = (epoch: epoch, writesLanded: writesLanded)
        do {
            let answer = try await api.userSettings()
            guard isCurrent(since: start) else {
                Self.logger.debug("dropping a GET /settings answer superseded by a newer one")
                return
            }
            isSupported = true
            errorMessage = nil
            autoApproveSaved = nil
            settings = answer
            confirmed = answer
            journalWords += 1
        } catch JournalAPIError.notFound {
            guard isCurrent(since: start) else {
                Self.logger.debug("dropping a GET /settings 404 superseded by a newer answer")
                return
            }
            isSupported = false
        } catch {
            Self.logger.warning("GET /settings failed: \(error.localizedDescription, privacy: .public)")
            pacer.reset()
        }
    }

    /// The For you switch. Shows the change at once, then `PATCH`es it; a
    /// failure puts back what the journal last said.
    public func setNotices(_ on: Bool) async {
        let before = settings ?? .defaults
        guard before.notices != on else { return }
        var shown = before
        shown.notices = on
        await write(shown, before: before, error: \.errorMessage) { try await $0.updateUserSettings(notices: on) }
    }

    /// The auto-archive choice (days, 0 = off). Same optimistic shape as
    /// the For you switch.
    public func setAutoArchiveDays(_ days: Int) async {
        let before = settings ?? .defaults
        guard before.autoArchiveDays != days else { return }
        var shown = before
        shown.autoArchiveDays = days
        await write(shown, before: before, error: \.autoArchiveErrorMessage) {
            try await $0.updateUserSettings(autoArchiveDays: days)
        }
    }

    /// The display mode choice. Same optimistic shape as the For you
    /// switch.
    public func setDisplayMode(_ mode: DisplayMode) async {
        let before = settings ?? .defaults
        guard before.displayMode != mode else { return }
        var shown = before
        shown.displayMode = mode
        await write(shown, before: before, error: \.displayModeErrorMessage) {
            try await $0.updateUserSettings(displayMode: mode)
        }
    }

    /// The auto-approve switch. Same optimistic shape as the For you
    /// switch.
    public func setAutoApproveCoordinatorAsks(_ on: Bool) async {
        let before = settings ?? .defaults
        guard before.autoApproveCoordinatorAsks != on else { return }
        var shown = before
        shown.autoApproveCoordinatorAsks = on
        // Its PATCHes go one after the other, in tap order: two in flight
        // could land the other way round and leave the journal on the
        // earlier tap. The switch itself still moves at once.
        let prior = lastAutoApproveSend
        let request = Task { @MainActor [api] in
            await prior?.value
            return try await api.updateUserSettings(autoApproveCoordinatorAsks: on)
        }
        lastAutoApproveSend = Task { _ = try? await request.value }
        autoApproveTaps += 1
        let tap = autoApproveTaps
        pendingAutoApprove = on
        var answer: UserSettings?
        await write(shown, before: before, error: \.autoApproveErrorMessage) { _ in
            let saved = try await request.value
            answer = saved
            // These PATCHes run one at a time, so each answer is the
            // journal's newest word on this switch, even one a later tap
            // supersedes: a failed later tap rolls back to it.
            autoApproveSaved = (saved.autoApproveCoordinatorAsks, epoch)
            confirmed?.autoApproveCoordinatorAsks = saved.autoApproveCoordinatorAsks
            return saved
        }
        guard tap == autoApproveTaps else { return }
        pendingAutoApprove = nil
        // The last tap's answer is the journal's newest word on this switch,
        // even when a frame or another setting's save landed while it was
        // queued and moved the epoch on.
        if let answer {
            settings?.autoApproveCoordinatorAsks = answer.autoApproveCoordinatorAsks
            confirmed?.autoApproveCoordinatorAsks = answer.autoApproveCoordinatorAsks
        }
    }

    /// The last auto-approve PATCH: the next one waits for it.
    private var lastAutoApproveSend: Task<Void, Never>?
    /// Auto-approve taps so far, and the value of the newest one while its
    /// PATCH is still queued or on its way. Until it lands, a frame or a
    /// save of another setting carries an older value for this switch, so
    /// the switch keeps showing the tap.
    private var autoApproveTaps = 0
    private var pendingAutoApprove: Bool?

    /// The newest auto-approve answer, and the epoch when it landed. A
    /// save of another setting that started before then may answer with
    /// the older value, so it does not replace this one.
    private var autoApproveSaved: (value: Bool?, epoch: Int)?

    private func savedAutoApprove(since writeEpoch: Int) -> Bool?? {
        guard let saved = autoApproveSaved, writeEpoch <= saved.epoch else { return nil }
        return .some(saved.value)
    }

    private func keepPendingAutoApprove() {
        if let pendingAutoApprove { settings?.autoApproveCoordinatorAsks = pendingAutoApprove }
    }

    /// Shows `shown` at once, then sends it. A failure says why in `error`;
    /// once the last write in flight has finished, a batch with a failure
    /// in it shows the journal's latest word (`confirmed`, else `before`),
    /// so neither a failed write nor a rollback in the middle of the batch
    /// hides a write the journal did save.
    private func write(_ shown: UserSettings, before: UserSettings,
                       error errorKey: ReferenceWritableKeyPath<UserSettingsStore, String?>,
                       _ send: (any UserSettingsProviding) async throws -> UserSettings) async {
        settings = shown
        epoch += 1
        let writeEpoch = epoch
        let wordsAtStart = journalWords
        writesInFlight += 1
        defer {
            writesInFlight -= 1
            writesLanded += 1
            if writesInFlight == 0, batchFailed {
                batchFailed = false
                settings = confirmed ?? before
            }
        }
        do {
            let answer = try await send(api)
            isSupported = true
            // The journal's word, unless a read or live frame has given a
            // newer one since this write started.
            // Answers can arrive out of order: an older write's answer never
            // replaces a newer one's.
            if journalWords == wordsAtStart, writeEpoch > lastConfirmedWrite {
                confirmed = answer
                lastConfirmedWrite = writeEpoch
                if let saved = savedAutoApprove(since: writeEpoch) { confirmed?.autoApproveCoordinatorAsks = saved }
            }
            self[keyPath: errorKey] = nil
            // A newer write or frame landed meanwhile: it is the user's or
            // the journal's latest word, so this answer does not override it.
            guard epoch == writeEpoch else { return }
            settings = answer
            if let saved = savedAutoApprove(since: writeEpoch) { settings?.autoApproveCoordinatorAsks = saved }
            keepPendingAutoApprove()
        } catch {
            self[keyPath: errorKey] = "Couldn't save the setting — \(error.localizedDescription)"
            Self.logger.warning("PATCH /settings failed: \(error.localizedDescription, privacy: .public)")
            batchFailed = true
        }
    }

    /// Reads and live frames so far: a write's answer is the journal's
    /// latest word only if none came in while it was on its way.
    private var journalWords = 0
    /// A write in the current batch (writes overlapping in time) failed.
    private var batchFailed = false
    /// The newest write whose answer is in `confirmed`.
    private var lastConfirmedWrite = 0

    private func isCurrent(since start: (epoch: Int, writesLanded: Int)) -> Bool {
        epoch == start.epoch && writesLanded == start.writesLanded && writesInFlight == 0
    }

    private func applyLive(_ settings: UserSettings) {
        // The journal's own word: newer than any answer already in.
        autoApproveSaved = nil
        self.settings = settings
        keepPendingAutoApprove()
        confirmed = settings
        journalWords += 1
        epoch += 1
        isSupported = true
        // The journal's word is in: a failed write's message is stale now.
        errorMessage = nil
        autoArchiveErrorMessage = nil
        displayModeErrorMessage = nil
        autoApproveErrorMessage = nil
    }
}
