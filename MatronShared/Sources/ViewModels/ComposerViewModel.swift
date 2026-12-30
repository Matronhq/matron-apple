import Foundation
import MatronChat
import MatronJournal
import MatronModels
import UniformTypeIdentifiers

/// One row of the palette's argument-completion mode — a static argument
/// suggestion (flag or enumerated value) or a recent folder. Ordered
/// arguments-first by `ComposerViewModel.paletteSuggestions`; the palette
/// views render each case with its own row style.
public enum PaletteSuggestion: Equatable, Hashable, Sendable {
    case argument(ArgSuggestion)
    case folder(String)
}

/// Drives the message composer: text input, slash-command palette, and the
/// send / attach actions. Both iOS (`ComposerView`) and macOS
/// (`MacChatView` / `ComposerDropDelegate`) bind against the same instance.
///
/// On Mac, `palettePinnedOpen` is toggled by the `⌘K` keyboard shortcut.
/// On iOS the palette appears purely from typing `/` or `!`.
@Observable
@MainActor
public final class ComposerViewModel {
    /// Whether the attachment (photo/file) and voice-note controls are
    /// available. `true` now that the server's send whitelist accepts
    /// `file`/`image` sends backed by a `POST /media` upload (media DISPLAY
    /// was already live). Views gate the attach/mic buttons on this flag,
    /// so the surfaces are one flip away from being hidden again.
    ///
    /// Deployed-server dependency: this requires the matron-journal server
    /// that whitelists `file`/`image` client sends and serves `POST /media`;
    /// against an older server the send round-trips to a whitelist rejection.
    public static let mediaAvailable = true

    public var input: String = "" { didSet { saveBox() } }
    /// True while a send — the send button's or a voice note's — is in
    /// flight. A count, not a flag: a note stopped from the app-wide
    /// indicator can go out while a typed send is still uploading, and the
    /// first to finish must not report the other as done.
    public var isSending: Bool { sendsInFlight > 0 }
    private var sendsInFlight = 0
    public private(set) var sendError: String?

    /// Live state of an in-flight attachment upload, or nil when none. On a
    /// slow uplink a multi-MB screenshot takes long enough that a bare
    /// spinner reads as "frozen" — the views render this as a labelled
    /// progress bar ("Uploading photo 1 of 2…") above the composer.
    public struct UploadProgress: Equatable, Sendable {
        public var filename: String
        /// 1-based position within this send's batch.
        public var index: Int
        public var count: Int
        /// Uploaded fraction of the current attachment (0…1).
        public var fraction: Double

        /// Display label — batch position when sending several, filename
        /// when sending one.
        public var label: String {
            count > 1 ? "Uploading \(index) of \(count)…" : "Uploading \(filename)…"
        }
    }
    public var uploadProgress: UploadProgress? { activeUploads.last?.progress }
    /// Each in-flight send's own progress, oldest first. A voice note
    /// stopped from the app-wide indicator can upload while a typed send
    /// still is: the bar shows the newest, and when that one finishes it
    /// goes back to the other rather than vanishing under it.
    private var activeUploads: [(owner: UUID, progress: UploadProgress)] = []

    /// Attachments picked/pasted/dropped but not yet sent, in the order the
    /// user added them. Both shells render these as a tray above the input;
    /// `send()` uploads them with the composer text as their caption.
    ///
    /// Order is load-bearing, not cosmetic: the caption rides on the first
    /// one, so what the user sees at the left of the tray is what carries
    /// their words.
    public private(set) var stagedAttachments: [StagedAttachment] = [] { didSet { saveBox() } }

    /// Whether `send()` would do anything — the views' send-button gate.
    /// An attachment alone is a perfectly good message, so this is not
    /// simply "is there text".
    public var canSend: Bool {
        !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !stagedAttachments.isEmpty
            || !quotes.isEmpty
    }

    /// Where this chat's quotes wait (reply with a quote). The app's one
    /// store unless a test gives its own.
    public var quoteStore: ChatQuoteStore = .shared

    /// The quotes waiting above the message bar, oldest first. A send puts
    /// them in front of the typed text (`ChatQuote.join`).
    public var quotes: [ChatQuote] { quoteStore.quotes(in: roomID) }

    /// Removes one quote (its chip's ✕).
    public func removeQuote(_ quote: ChatQuote) {
        quoteStore.remove(quote)
        quoteNotice = nil
    }

    /// Why the last Reply added no chip ("3 quotes at most…"), shown under
    /// the chips until the next change to them.
    public private(set) var quoteNotice: String?

    /// Set by every Reply, added or not, until the message field takes the
    /// caret (`fieldFocusTaken`): a Reply made while the field is away (a
    /// voice note recording) still lands the caret when it comes back.
    public private(set) var wantsFieldFocus = false

    /// The message field has the caret a Reply asked for.
    public func fieldFocusTaken() { wantsFieldFocus = false }

    /// Reply with a quote: adds a chip above the message bar, unless the
    /// chat already holds the most a message carries.
    public func addQuote(_ quote: ChatQuote) {
        switch quoteStore.add(quote) {
        case .added, .duplicate: quoteNotice = nil
        case .full: quoteNotice = "\(ChatQuote.maxPerMessage) quotes at most. Remove one first."
        }
        wantsFieldFocus = true
    }

    /// Esc in the message field: the newest chip goes. False when there is
    /// none, so the key does its usual job.
    @discardableResult
    public func removeLastQuote() -> Bool {
        quoteNotice = nil
        return quoteStore.removeLast(in: roomID)
    }

    /// Mac slash palette is also openable via `⌘K`; iOS toggles purely via `/` typing.
    public var palettePinnedOpen: Bool = false

    /// True while the user is walking sent-message history via Up/Down.
    /// The Mac composer reads this to decide whether Up should recall
    /// (empty field or already navigating) or move the caret through a
    /// multi-line draft. iOS doesn't drive history recall, so it stays
    /// `false` there.
    public private(set) var isNavigatingHistory: Bool = false

    /// Terminal-style recall of previously-sent messages, keyed by room.
    /// Owned here (not injected) so the sole instance's lifetime tracks the
    /// view model — the same "used directly, not passed in" shape as
    /// `ComposerDraftMemory`. The cursor state lives inside the history
    /// object; this view model only mirrors the `isNavigatingHistory` flag
    /// for the view.
    private let history = SentMessageHistory()

    /// Persistent recent-folder store powering `/start` / `/workdir`
    /// completion. Injected (defaulting to the `.standard`-backed store)
    /// so tests can point it at a throwaway UserDefaults suite. Unlike
    /// `history`, this survives app relaunches — folders are worth
    /// remembering across sessions.
    private let recentFolders: RecentStartFolders

    /// The last value `recallOlder`/`recallNewer` wrote into `input`. The
    /// view's `onChange(of: input)` can't tell a programmatic recall write
    /// from a user keystroke by timing (SwiftUI defers `onChange` past the
    /// synchronous set), so `handleInputChange()` compares against this
    /// instead: an `input` that still equals the recalled value is our own
    /// write and must not exit navigation; anything else is a real edit.
    private var lastRecalledValue: String?

    /// Room this composer is bound to. Used by the View layer to key
    /// per-room draft persistence (`ComposerDraftMemory`) — the VM
    /// itself doesn't read or write the cache so it stays a pure input
    /// model. Empty string is acceptable for non-room composer surfaces
    /// (none today, but the future-proof seam mirrors Slack's cross-
    /// surface composer model).
    public let roomID: String

    private let timeline: TimelineService
    private let commands: [BotCommand]

    /// The conversation's last-known session status, read on demand from
    /// the `ChatViewModel` that owns it. A closure rather than a stored
    /// copy: the two view models are built as a pair by the chat list's VM
    /// cache but are otherwise independent, and reading through means the
    /// palette sees the newest lists with nothing having to push them
    /// across — and that SwiftUI registers the read while evaluating the
    /// palette's own body, so a later status frame repaints it.
    ///
    /// Defaults to "no status", which is what a composer with no chat half
    /// (tests, any future non-conversation surface) should offer: nothing.
    private let sessionStatus: @MainActor () -> SessionStatus?

    public init(
        roomID: String,
        timeline: TimelineService,
        commands: [BotCommand],
        recentFolders: RecentStartFolders = RecentStartFolders(),
        sessionStatus: @escaping @MainActor () -> SessionStatus? = { nil },
        unsentReplies: UnsentReplyStore? = nil,
        isStandIn: Bool = false
    ) {
        self.roomID = roomID
        self.timeline = timeline
        self.commands = commands
        self.recentFolders = recentFolders
        self.sessionStatus = sessionStatus
        self.unsentReplies = unsentReplies
        self.unsentEpoch = unsentReplies?.epoch ?? 0
        self.isStandIn = isStandIn
        if let unsentReplies, !isStandIn {
            let saved = unsentReplies.reply(for: .conversation(roomID))
            input = saved.text
            stagedAttachments = saved.attachments
            unsentReplies.register(self, for: .conversation(roomID))
        }
        loadedBox = true
    }

    // MARK: Unsent message

    /// Another composer is the conversation's box now (this one was made
    /// to retry a voice note, and the chat has been opened since). That
    /// one owns the saved message: this one neither saves over it nor
    /// keeps a failed send, which goes to it instead (`handBack`).
    /// Made only to send a voice note again after a restart, while the
    /// chat isn't open: it starts empty, never saves the message, and a
    /// failure goes back to the chat's saved message (`handBack`), so the
    /// note never carries or duplicates what is waiting there.
    private let isStandIn: Bool

    private var anotherComposerIsShowing: Bool {
        guard let live = unsentReplies?.box(for: .conversation(roomID)) else { return false }
        return live !== self
    }

    /// Gives what a failed send didn't deliver to the composer showing
    /// this conversation, when that isn't this one. Returns whether it did.
    /// `ending`: the send it came from, as `putBack`.
    private func handBack(_ attachments: [StagedAttachment], text: String, ending sendID: String? = nil) -> Bool {
        guard isStandIn || anotherComposerIsShowing, let unsentReplies else { return false }
        unsentReplies.giveBack(UnsentReply(text: text, attachments: attachments),
                               to: .conversation(roomID), epoch: unsentEpoch, ending: sendID)
        return true
    }

    /// A send that failed goes back in the box (this one, or the one
    /// showing the conversation now). The box is saved once, whole, and in
    /// the same write the send `beginSaved` recorded is forgotten, so a
    /// launch after a crash here never finds the message in both places.
    private func putBack(_ attachments: [StagedAttachment], text: String?, ending sendID: String?) {
        if handBack(attachments, text: text ?? "", ending: sendID) { return }
        savesHeld = true
        stagedAttachments = attachments + stagedAttachments
        if let text { restoreInput(text) }
        savesHeld = false
        saveBox(ending: sendID)
    }

    /// Keeps the composer's text and tray on disk, so a message that
    /// hasn't been sent (a voice note whose upload failed is put back in
    /// the tray) survives this view model being evicted from the chat
    /// cache and the app restarting. `nil` in tests and previews.
    private let unsentReplies: UnsentReplyStore?
    private let unsentEpoch: Int
    private var loadedBox = false
    /// The text and the tray are changing together: `saveBox` waits for
    /// both.
    private var savesHeld = false

    /// Saves the composer after every change. While Up/Down shows a
    /// recalled sent line in the field, the draft that walk began from is
    /// saved as the text, with the tray as it is.
    private func saveBox(ending sendID: String? = nil) {
        guard loadedBox, !savesHeld, !isStandIn, let unsentReplies, !anotherComposerIsShowing else { return }
        unsentReplies.save(UnsentReply(text: history.draftBeforeRecall ?? input, attachments: stagedAttachments),
                           for: .conversation(roomID), epoch: unsentEpoch, ending: sendID)
    }

    /// Saves what is being sent beside the box, which is cleared at the tap,
    /// until `endSaved` (`UnsentReplyStore.beginSend`).
    private func beginSaved(_ id: String, text: String, attachments: [StagedAttachment]) {
        unsentReplies?.beginSend(id, UnsentReply(text: text, attachments: attachments),
                                 for: .conversation(roomID), epoch: unsentEpoch)
    }

    private func endSaved(_ id: String) {
        unsentReplies?.endSend(id, for: .conversation(roomID), epoch: unsentEpoch)
    }

    /// Whether the slash palette should be visible. True when the input is
    /// a single token that starts with `/` or `!`, or when the palette is
    /// pinned open via the Mac shortcut.
    ///
    /// We deliberately do *not* trim trailing whitespace before checking —
    /// `selectCommand(_:)` sets input to `"/start "` (note the trailing
    /// space) to position the caret for arguments. Trimming would collapse
    /// this back to a single token and re-open the palette immediately
    /// after selection. A trailing space means "command chosen, ready for
    /// arguments" → palette closed.
    public var showPalette: Bool {
        if palettePinnedOpen { return true }
        // Suggestion mode: a fully-typed command followed by a partial
        // argument, with at least one argument or folder row to offer.
        // Takes priority over the command list (which only shows for
        // single-token input, so the two never both qualify).
        if !paletteSuggestions.isEmpty { return true }
        let leading = input.drop(while: { $0 == " " || $0 == "\t" })
        guard leading.hasPrefix("/") || leading.hasPrefix("!") else { return false }
        return leading.split(separator: " ", omittingEmptySubsequences: false).count == 1
    }

    /// Filtered command list driven by the current `input`. Leading
    /// whitespace is stripped before filtering so `"  /sta"` matches the
    /// same set as `"/sta"` — `showPalette` already ignores leading spaces
    /// when deciding whether to *show* the palette, so the filter must
    /// agree, otherwise the palette shows but is empty.
    public var filteredCommands: [BotCommand] {
        let leading = String(input.drop(while: { $0 == " " || $0 == "\t" }))
        return BotCommandCatalog.filter(commands, byPrefix: leading)
    }

    /// Replaces the current input with the chosen command's trigger plus a
    /// trailing space, ready for arguments. Closes the pinned palette.
    public func selectCommand(_ command: BotCommand) {
        input = command.trigger + " "
        palettePinnedOpen = false
    }

    /// Index of the keyboard-highlighted palette row, or `nil` when no row
    /// is highlighted. Arrow keys drive it (Mac composer); `nil` means
    /// Return falls through to `send()` instead of picking a row. Any user
    /// edit clears it (`handleInputChange`) — the row list just changed
    /// under the highlight, so a stale index would pick the wrong row.
    public private(set) var paletteSelection: Int?

    /// Number of rows the palette is showing: the unified suggestion list
    /// when in argument/folder-completion mode, filtered commands
    /// otherwise. Must mirror the palette view's "suggestions win" display
    /// rule so the keyboard highlight and the rendered rows agree.
    public var paletteItemCount: Int {
        let suggestions = paletteSuggestions
        return suggestions.isEmpty ? filteredCommands.count : suggestions.count
    }

    /// Down-arrow while the palette shows: highlight the first row, or
    /// step the highlight down, stopping at the last row. No-op during a
    /// history walk — a recalled single-token slash line (e.g. "/start")
    /// pops the palette open, and the arrows must keep walking history,
    /// not get captured by the palette (bugbot, PR #41). The view routes
    /// the keys the same way; this guard pins the policy model-side.
    public func paletteMoveDown() {
        let count = paletteItemCount
        guard showPalette, !isNavigatingHistory, count > 0 else { return }
        paletteSelection = min(paletteSelection.map { $0 + 1 } ?? 0, count - 1)
    }

    /// Up-arrow while the palette shows: step the highlight up, stopping
    /// at the first row; with no highlight yet, start from the last row.
    /// No-op during a history walk — see `paletteMoveDown()`.
    public func paletteMoveUp() {
        let count = paletteItemCount
        guard showPalette, !isNavigatingHistory, count > 0 else { return }
        paletteSelection = max(paletteSelection.map { $0 - 1 } ?? (count - 1), 0)
    }

    /// Return-key handler: picks the highlighted palette row. Returns
    /// `true` when a row was picked (the caller must not send), `false`
    /// when nothing is highlighted — Return then means "send the input".
    public func confirmPaletteSelection() -> Bool {
        guard showPalette, let index = paletteSelection else { return false }
        paletteSelection = nil
        let suggestions = paletteSuggestions
        if !suggestions.isEmpty {
            guard suggestions.indices.contains(index) else { return false }
            selectSuggestion(suggestions[index])
            return true
        }
        let commands = filteredCommands
        guard commands.indices.contains(index) else { return false }
        selectCommand(commands[index])
        return true
    }

    /// The palette's second mode: the matched command's argument
    /// suggestions — static ones from the catalog, session-derived ones
    /// (`/model`, `/effort`) from the bridge's status frame — then any
    /// recent-folder matches. Arguments first: they're few and short, and
    /// the folder list can run to eight rows.
    public var paletteSuggestions: [PaletteSuggestion] {
        BotCommandCatalog
            .argSuggestions(for: input, in: commands, status: sessionStatus())
            .map { .argument($0) }
            + folderSuggestions.map { .folder($0) }
    }

    /// Row-tap / Return dispatch for the unified suggestion list.
    public func selectSuggestion(_ suggestion: PaletteSuggestion) {
        switch suggestion {
        case .argument(let argument): selectArgument(argument)
        case .folder(let path): selectFolder(path)
        }
    }

    /// Replaces the trailing partial token with the chosen argument plus a
    /// trailing space — mirroring `selectCommand(_:)` — so the palette
    /// immediately offers whatever the command still accepts (`/restart
    /// --force ` goes on to offer `--browser`), and dismisses itself once
    /// nothing is left.
    public func selectArgument(_ argument: ArgSuggestion) {
        if let range = input.range(of: "\\S*$", options: .regularExpression) {
            input.replaceSubrange(range, with: argument.value + " ")
        } else {
            input = argument.value + " "
        }
        palettePinnedOpen = false
    }

    /// Recent-folder suggestions for the current input, limited to a
    /// palette-friendly count. Non-empty only in folder-completion mode:
    /// a `/start` or `/workdir` command followed by a single (possibly
    /// empty) partial path token. Empty otherwise.
    public var folderSuggestions: [String] {
        guard input != folderSuggestionsSuppressedFor,
              let partial = folderCompletionPartial else { return [] }
        // A suggestion identical to what's already typed offers nothing —
        // filtering it also keeps the palette from lingering over the
        // composer once a path is complete (picked or fully typed).
        let matches = recentFolders.matches(prefix: partial)
            .filter { $0.caseInsensitiveCompare(partial) != .orderedSame }
        return Array(matches.prefix(8))
    }

    /// Input string for which folder suggestions are suppressed — set by
    /// `selectFolder` so the palette closes on pick instead of re-matching
    /// the completed path. Cleared on any differing edit
    /// (`handleInputChange`) and on a successful `send()`, so a later
    /// re-type of the identical command line completes normally.
    private var folderSuggestionsSuppressedFor: String?

    /// Rewrites the input so the trailing partial path token is replaced by
    /// the chosen folder, keeping everything typed before it (the command
    /// and any flags). No trailing space is appended — the caret sits at
    /// the end of the path so the user can send or keep editing.
    public func selectFolder(_ path: String) {
        if let range = input.range(of: "\\S*$", options: .regularExpression) {
            input.replaceSubrange(range, with: path)
        } else {
            input = path
        }
        folderSuggestionsSuppressedFor = input
        palettePinnedOpen = false
    }

    /// The partial path token when the input is in folder-completion mode:
    /// a `/start`/`/workdir` command (either `/` or `!` prefix) followed by
    /// whitespace, optional `--flag` tokens, and a trailing (possibly
    /// empty) partial token. Returns the partial, or `nil` when the input
    /// isn't such a command line. The bridge's grammar is `[flags] [path]`,
    /// so flags ahead of the partial are fine, but a completed non-flag
    /// token means the path slot is already taken.
    private var folderCompletionPartial: String? {
        let leading = Substring(input.drop(while: { $0 == " " || $0 == "\t" }))
        guard let first = leading.first, first == "/" || first == "!" else { return nil }
        let body = leading.dropFirst()
        // The command name runs up to the first whitespace; there must be
        // whitespace after it for the command to be complete.
        guard let commandEnd = body.firstIndex(where: { $0.isWhitespace }) else { return nil }
        // Case-insensitive, matching the command palette's filter and the
        // argument resolver — one input, one case rule.
        let command = body[body.startIndex..<commandEnd].lowercased()
        guard command == "start" || command == "workdir" else { return nil }
        // The trailing token (after the last whitespace) is the partial;
        // every completed token between it and the command must be a flag
        // (smart-dashed forms included — the bridge normalizes them).
        let args = body[commandEnd...]
        let partialStart = args.lastIndex(where: { $0.isWhitespace })
            .map(args.index(after:)) ?? args.startIndex
        let earlier = args[..<partialStart].split(whereSeparator: { $0.isWhitespace })
        guard earlier.allSatisfy({ BotCommandCatalog.normalizeLeadingDashes($0).hasPrefix("--") })
        else { return nil }
        return String(args[partialStart...])
    }

    /// Extracts the folder-path argument to record from a sent `/start` or
    /// `/workdir` command line (either `/` or `!` prefix), or `nil` when the
    /// line isn't such a command or carries no path. Leading `--flag`
    /// tokens (e.g. `--claude`, `--codex`, `--browser`) are skipped; the
    /// first non-flag token is the path. Returns `nil` when only flags
    /// follow the command. A pure function so it unit-tests directly.
    static func recentFolderArgument(from text: String) -> String? {
        let trimmed = Substring(text.trimmingCharacters(in: .whitespacesAndNewlines))
        guard let first = trimmed.first, first == "/" || first == "!" else { return nil }
        let tokens = trimmed.dropFirst().split(whereSeparator: { $0.isWhitespace })
        // Case-insensitive, agreeing with folderCompletionPartial and the
        // palette — one input, one case rule.
        guard let command = tokens.first?.lowercased(), command == "start" || command == "workdir" else { return nil }
        // Smart-dashed flags ("—browser") are flags, not folders — the
        // bridge normalizes them, and recording one would poison recents.
        for token in tokens.dropFirst()
        where !BotCommandCatalog.normalizeLeadingDashes(token).hasPrefix("--") {
            return String(token)
        }
        return nil
    }

    /// Sends the composer's contents: any staged attachments (carrying the
    /// text as their caption) or, with nothing attached, the text on its
    /// own. No-op when there's neither.
    ///
    /// On failure, records `sendError` and preserves whatever didn't go out
    /// so the user can retry. On success, also drops the per-room draft
    /// entry so a subsequent open of this room lands on an empty composer
    /// instead of restoring the just-sent text.
    public func send() async {
        guard canSend else { return }
        if let failure = await sendComposer(leading: nil) {
            sendError = failure.message
        }
    }

    /// What a failed `sendComposer` left behind, for its caller to report:
    /// the send button through the composer's banner, a voice note through
    /// `VoiceNoteSession`'s app-wide row (or the banner, when the note
    /// itself got through and only something after it didn't).
    private struct ComposerSendFailure {
        let message: String
        /// Whether the leading attachment (the voice note) is among what
        /// didn't go out — it is back in the tray.
        let leadingUnsent: Bool
    }

    /// The send itself, shared by the send button and voice notes: the text,
    /// then the tray, with `leading` (a staged voice note) as the FIRST
    /// attachment when given. The text rides on the first attachment as
    /// its caption and everything goes out as one batch, so the agent gets
    /// the typed text, the transcript and the attachments as one turn.
    ///
    /// Where the conversation can keep attachments to send later
    /// (`TimelineService.queuesMedia`), a message with attachments is
    /// queued on the device instead of uploaded here: success then means
    /// it is stored, and the only failure is that it couldn't be.
    ///
    /// Returns `nil` on success. On failure, whatever didn't go out is
    /// already back in the composer — the tray restored ahead of anything
    /// attached meanwhile, the text unless it was delivered — and the
    /// caller decides where to report it.
    private func sendComposer(leading: StagedAttachment?) async -> ComposerSendFailure? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let attachments = (leading.map { [$0] } ?? []) + stagedAttachments
        // The waiting quotes go in front of the typed text, and on the
        // caption when files go with it. A voice note never carries them:
        // its chips stay for the next typed message, as does a slash
        // command's.
        let carriesVoiceNote = leading != nil || attachments.contains(where: Self.isVoiceNote)
        let quoted = carriesVoiceNote ? QuotedSend(text: trimmed, sent: []) : quoteStore.send(trimmed, in: roomID)
        let quoteGeneration = quoteStore.generation
        let outgoing = quoted.text
        sendsInFlight += 1
        defer { sendsInFlight -= 1 }

        // Clear in the SAME tick as the tap, before the round-trip — not
        // after it. Clearing post-await left a window the length of the
        // network call in which the focused TextField still held the text
        // and could write its cached value back over the late clear: the
        // message sent, but the text stayed sitting in the composer (iOS —
        // rare, because it needs a slow enough send).
        let pending = input
        // Kept on disk until the queue has it or it is back in the box: if
        // the app stops in between, the next launch puts it back.
        let queues = !attachments.isEmpty && timeline.queuesMedia
        let sendID = UUID().uuidString
        if queues { beginSaved(sendID, text: pending, attachments: attachments) }
        defer { if queues { endSaved(sendID) } }
        clearComposerAfterSend()
        onSend?()

        do {
            if attachments.isEmpty {
                try await timeline.sendText(outgoing)
            } else if queues {
                try await queueAttachments(attachments, caption: outgoing)
            } else {
                try await sendAttachments(attachments, caption: outgoing)
            }
            quoteStore.clear(quoted.sent, in: roomID, generation: quoteGeneration)
            if !quoted.sent.isEmpty { quoteNotice = nil }
            // Record the sent line for Up/Down recall. `record` also ends
            // any in-progress walk. An empty caption isn't a sent line.
            if !trimmed.isEmpty { history.record(trimmed, room: roomID) }
            // If this was a `/start`/`/workdir` with a folder argument,
            // remember the folder for future completion.
            if let folder = Self.recentFolderArgument(from: trimmed) {
                recentFolders.record(folder)
            }
            sendError = nil
            return nil
        } catch let failure as AttachmentSendFailure {
            // Whatever didn't go out goes back in the tray, ahead of
            // anything the user attached while the send was in flight.
            // If the caption's own attachment made it, the text HAS been
            // delivered — restoring it would leave the user staring at
            // words they already sent, and re-sending would duplicate them.
            // The quotes rode on the caption: delivered with it, they go.
            if failure.captionDelivered { quoteStore.clear(quoted.sent, in: roomID, generation: quoteGeneration) }
            putBack(failure.unsent, text: failure.captionDelivered ? nil : pending, ending: queues ? sendID : nil)
            return ComposerSendFailure(
                message: failure.underlying.localizedDescription,
                leadingUnsent: leading.map { note in failure.unsent.contains { $0.id == note.id } } ?? false
            )
        } catch {
            putBack([], text: pending, ending: queues ? sendID : nil)
            return ComposerSendFailure(message: error.localizedDescription, leadingUnsent: false)
        }
    }

    /// Puts the user's text back after a failed send — the optimistic clear
    /// must never eat a message that didn't actually go out.
    ///
    /// Unless they've moved on: a send is slow enough to type through
    /// (that's why the clear is optimistic in the first place), so a late
    /// failure must not overwrite the next message mid-keystroke. Restoring
    /// then would just trade one lost message for another, and the error
    /// banner still reports the failure either way (bugbot, PR #55).
    private func restoreInput(_ pending: String) {
        guard input.isEmpty else { return }
        input = pending
        ComposerDraftMemory.store(roomID: roomID, text: pending)
    }

    /// The optimistic post-send clear: wipes the text, the tray, and the
    /// history/palette bookkeeping that goes with a fresh composer, and
    /// forgets the per-room draft. Callers snapshot whatever they still
    /// need (the pending text for `restoreInput`, the staged attachments
    /// to delete their temp copies) BEFORE calling this — it clears both.
    private func clearComposerAfterSend() {
        // A recalled line being sent: the walk ends first, so the cleared
        // composer is what is saved, not the draft the walk began from.
        if history.isNavigating { history.endRecall() }
        input = ""
        stagedAttachments = []
        lastRecalledValue = nil
        isNavigatingHistory = false
        folderSuggestionsSuppressedFor = nil
        ComposerDraftMemory.forget(roomID: roomID)
    }

    /// Queues staged attachments as one message kept on the device until
    /// it is sent (`TimelineService.queueMedia`), the caption on the first.
    /// From then on the timeline shows it (waiting, sending, or failed with
    /// Retry) and the queue delivers it, once, in order, across relaunches:
    /// having no connection is not a failure here.
    ///
    /// The files move into the queue. If the message can't be stored (a
    /// full disk) they are all where they were, and the failure names
    /// every one as unsent so the caller puts the tray and text back.
    private func queueAttachments(_ attachments: [StagedAttachment], caption: String) async throws {
        let queued = attachments.map { attachment in
            QueuedMediaAttachment(fileURL: attachment.url, type: attachment.isImage ? "image" : "file",
                                  name: attachment.filename, contentType: attachment.mimeType,
                                  asFile: attachment.sendsAsFile, batch: attachment.batchTag)
        }
        do {
            try await timeline.queueMedia(queued, caption: caption)
        } catch {
            throw AttachmentSendFailure(underlying: error, unsent: attachments, captionDelivered: false)
        }
        // The files have moved into the queue; their staging folders go.
        for attachment in attachments { attachment.deleteStagedCopy() }
    }

    /// Uploads staged attachments in order, hanging the caption on the
    /// first. The direct send, used where the conversation has no queue
    /// (`TimelineService.queuesMedia` is false).
    ///
    /// The caption goes on ONE attachment because the bridge injects each
    /// media event as its own prompt (or, when the frames carry a batch
    /// tag, folds them into one prompt — either way a repeated caption
    /// would make claude read the same sentence once per photo). First
    /// rather than last matches every other chat client, and means claude
    /// has the context before it sees the pictures.
    ///
    /// Stops at the first failure instead of pressing on. The attachments
    /// left behind are the ones the user chose to send together, and
    /// sending a later one without the earlier one it referred to ("compare
    /// these two") would arrive at claude as a non-sequitur.
    private func sendAttachments(_ attachments: [StagedAttachment], caption: String) async throws {
        var captionDelivered = false
        let progressOwner = UUID()
        defer { activeUploads.removeAll { $0.owner == progressOwner } }
        // One batch id for the whole send, but only when there IS a batch:
        // a single attachment goes untagged, so its journal frame is
        // byte-identical to what an older bridge already understands. The
        // bridge uses the tag to gather these sequential uploads back into
        // the one message the user wrote, instead of starting a turn on the
        // first image and busy-queueing the rest.
        //
        // An attachment that failed out of an earlier send arrives here
        // already carrying its tag (stamped in the catch below) and keeps
        // it verbatim. Fresh tags are minted only across the untagged
        // attachments, so a retry neither re-brands the members of the old
        // batch nor takes a place in a new one.
        let untagged = attachments.filter { $0.batchTag == nil }
        let freshBatchID = untagged.count > 1 ? UUID().uuidString : nil
        var freshIndex = 0
        let plan: [(attachment: StagedAttachment, batch: AttachmentBatchTag?)] = attachments.map {
            if let carried = $0.batchTag { return ($0, carried) }
            guard let freshBatchID else { return ($0, nil) }
            freshIndex += 1
            return ($0, AttachmentBatchTag(id: freshBatchID, index: freshIndex, total: untagged.count))
        }
        for (index, (attachment, batch)) in plan.enumerated() {
            let itemCaption = (index == 0 && !caption.isEmpty) ? caption : nil
            let progress = UploadProgress(
                filename: attachment.filename, index: index + 1,
                count: attachments.count, fraction: 0)
            if let slot = activeUploads.firstIndex(where: { $0.owner == progressOwner }) {
                activeUploads[slot].progress = progress
            } else {
                activeUploads.append((progressOwner, progress))
            }
            // Fraction updates arrive on a URLSession queue; hop to the
            // main actor and drop stale hops that land after this
            // attachment (or the whole batch) has moved on.
            let batchIndex = index + 1
            let onProgress: @Sendable (Double) -> Void = { [weak self] fraction in
                Task { @MainActor [weak self] in
                    guard let self,
                          let slot = self.activeUploads.firstIndex(where: { $0.owner == progressOwner }),
                          self.activeUploads[slot].progress.index == batchIndex else { return }
                    self.activeUploads[slot].progress.fraction = fraction
                }
            }
            do {
                // Off-main file read: a multi-MB staged screenshot loaded
                // with a synchronous Data(contentsOf:) on the main actor
                // froze the composer for visible fractions of a second.
                let url = attachment.url
                let data = try await Task.detached(priority: .userInitiated) {
                    try Data(contentsOf: url)
                }.value
                if attachment.isImage {
                    try await timeline.sendImage(
                        data, filename: attachment.filename,
                        mimeType: attachment.mimeType, caption: itemCaption,
                        batch: batch, progress: onProgress
                    )
                } else {
                    try await timeline.sendFile(
                        data, filename: attachment.filename,
                        mimeType: attachment.mimeType, caption: itemCaption,
                        asFile: attachment.sendsAsFile, batch: batch, progress: onProgress
                    )
                }
            } catch {
                // Each unsent attachment goes back to the tray stamped with
                // the tag its frame was about to carry, so the retry
                // re-emits it under the ORIGINAL batch_id/index/total. The
                // bridge gathers frames by batch id: under the original id
                // a retried frame either deposits into the still-open
                // gather — completing the batch — or, if the batch already
                // finalized without it, gets routed down the immediate
                // per-frame path. A freshly minted id could do neither: the
                // frame would wait forever for siblings that already went
                // out, and the user's one message would arrive fractured.
                throw AttachmentSendFailure(
                    underlying: error,
                    unsent: plan[index...].map { attachment, batch in
                        var kept = attachment
                        kept.batchTag = batch
                        return kept
                    },
                    captionDelivered: captionDelivered
                )
            }
            attachment.deleteStagedCopy()
            if itemCaption != nil { captionDelivered = true }
        }
    }

    /// Carries enough context out of `sendAttachments` for `send()` to
    /// restore exactly what didn't go out — which attachments are still
    /// owed, and whether the text left with the one that succeeded.
    private struct AttachmentSendFailure: Error {
        let underlying: Error
        let unsent: [StagedAttachment]
        let captionDelivered: Bool
    }

    /// Up-arrow handler: recalls an older sent message into `input`,
    /// terminal-style. The first call stashes the current draft (restored by
    /// walking back down past the newest). No-op when there's no older entry
    /// to show, so the caller can safely swallow the key. Enters navigation
    /// mode on success.
    public func recallOlder() {
        guard let text = history.recallOlder(room: roomID, currentDraft: input) else { return }
        applyRecalled(text)
        isNavigatingHistory = true
    }

    /// Down-arrow handler: walks forward toward newer sent messages, and
    /// finally restores the stashed draft (exiting navigation) on stepping
    /// past the newest. No-op unless a walk is already active.
    public func recallNewer() {
        guard isNavigatingHistory, let text = history.recallNewer(room: roomID) else { return }
        applyRecalled(text)
        isNavigatingHistory = history.isNavigating
    }

    /// Called by the composer view's `onChange(of: input)` on every input
    /// mutation. A user edit — any `input` that isn't our own recall write —
    /// exits history navigation, matching terminals where typing abandons
    /// the recalled line.
    public func handleInputChange() {
        // Any input mutation invalidates the keyboard highlight — the row
        // list it indexed into has changed shape.
        paletteSelection = nil
        // Any differing edit lifts the post-pick folder suppression so the
        // suppressed string doesn't linger and block a later identical
        // command line (e.g. re-typed after a send).
        if let suppressed = folderSuggestionsSuppressedFor, input != suppressed {
            folderSuggestionsSuppressedFor = nil
        }
        if input == lastRecalledValue { return }
        lastRecalledValue = nil
        if isNavigatingHistory {
            isNavigatingHistory = false
            history.endRecall()
            // The edited line is the draft now.
            saveBox()
        }
    }

    /// Exits an active history walk, restoring the stashed in-progress
    /// draft into `input`. The composer view calls this on disappear BEFORE
    /// persisting the draft — mid-walk, `input` holds a recalled sent line,
    /// and persisting that would overwrite the user's real draft. No-op
    /// outside navigation.
    public func exitHistoryNavigation() {
        guard isNavigatingHistory else { return }
        isNavigatingHistory = false
        guard let draft = history.cancelRecall() else { return }
        applyRecalled(draft)
    }

    /// Writes a recalled value into `input` and remembers it so the view's
    /// deferred `onChange` doesn't mistake the programmatic write for a user
    /// edit (see `lastRecalledValue`).
    private func applyRecalled(_ text: String) {
        lastRecalledValue = text
        input = text
    }

    /// The single entry point every attach route funnels through: iOS
    /// PhotosPicker, iOS `fileImporter`, iOS paste, Mac paste, Mac
    /// `fileImporter`, and Mac drag-and-drop (`ComposerDropDelegate`).
    ///
    /// Stages each URL into the tray rather than sending it. It used to send
    /// immediately, which is why a photo reached claude alone, before the
    /// user had said anything about it. Because all six routes converge
    /// here, they all gained the tray at once — and can't drift apart.
    ///
    /// URLs that can't be read are reported via `sendError` and staged
    /// nothing; the previous behaviour silently dropped read failures via
    /// `try?`, which masked iOS security-scoped-URL permission errors.
    ///
    /// Security-scoped wrap policy: `attachFiles(_:)` is *only* reached
    /// with URLs the caller has already prepared for unscoped reading.
    /// - iOS `fileImporter`: the View's `stageAndAttach` wraps the
    ///   original URL with `start/stopAccessingSecurityScopedResource()`,
    ///   reads its bytes inside that window, and writes them to a temp
    ///   URL — temp URLs are not security-scoped, so no wrap needed here.
    /// - iOS `PhotosPicker` / both paste paths: data is staged to a temp
    ///   URL before the call — same as above.
    /// - Mac `ComposerDropDelegate` / `fileImporter`: those URLs are granted
    ///   transparent read access by the
    ///   `com.apple.security.files.user-selected.read-only` entitlement
    ///   (see `MacChatView.swift` comment on `.onDrop`).
    ///
    /// The copy `StagedAttachment.stage(copying:)` makes is what lets the
    /// send happen minutes later: several of those grants are scoped to the
    /// callback that produced them, not to whenever the user finishes typing.
    public func attachFiles(_ urls: [URL]) async {
        for url in urls {
            do {
                stagedAttachments.append(try StagedAttachment.stage(copying: url))
            } catch {
                sendError = error.localizedDescription
            }
        }
    }

    /// Drops one attachment from the tray (the tray's per-item ✕).
    public func removeAttachment(id: UUID) {
        guard let index = stagedAttachments.firstIndex(where: { $0.id == id }) else { return }
        stagedAttachments.remove(at: index).deleteStagedCopy()
    }

    /// Drops every staged attachment and deletes their copies. For a
    /// composer being torn down with attachments still in the tray — the
    /// files are ours, so nobody else will clean them up.
    public func discardAttachments() {
        stagedAttachments.forEach { $0.deleteStagedCopy() }
        stagedAttachments = []
    }

    /// Called at the tap on Send, before anything goes out: the chat's
    /// timeline keeps a reader's place for a send made from further up.
    @ObservationIgnored
    public var onSend: (() -> Void)?

    /// What a voice note travels as, whatever the recorder named its file.
    static let voiceNoteFilename = "voice-note.m4a"

    /// Puts attachments in the tray as a failed send leaves them, for tests.
    func restoreStagedForTesting(_ attachments: [StagedAttachment]) { stagedAttachments = attachments }

    /// A voice note back in the tray after a failed send: its retry, like
    /// the note itself, carries no quotes.
    static func isVoiceNote(_ attachment: StagedAttachment) -> Bool {
        attachment.filename == voiceNoteFilename && attachment.mimeType == voiceNoteMimeType && !attachment.sendsAsFile
    }
    static let voiceNoteMimeType = "audio/mp4"

    /// Moves a finished recording into the staging directory as a voice
    /// note. A seam so a test can make staging fail (a full disk).
    @ObservationIgnored
    var stageVoiceNote: (URL) throws -> StagedAttachment = { url in
        try StagedAttachment.stage(moving: url, filename: ComposerViewModel.voiceNoteFilename,
                                   mimeType: ComposerViewModel.voiceNoteMimeType)
    }

    /// Sends a recorded voice note (a temp `.m4a` file produced by
    /// `VoiceRecorder`) as a `file` attachment with an `audio/*` content
    /// type — the bridge transcribes audio sends — together with whatever
    /// the composer holds. The typed text rides as the
    /// note's caption and the tray's attachments follow it in the same
    /// batch, so the agent gets the text, the transcript and the
    /// attachments as one turn. With nothing typed or attached it is the
    /// one untagged frame it always was. `duration` is informational.
    ///
    /// Where the conversation can keep attachments to send later
    /// (`TimelineService.queuesMedia`), the note and whatever the composer
    /// holds are queued on the device instead (`queueVoiceNote`): the
    /// message shows in the timeline as waiting and goes out by itself
    /// when there is a connection, so recording with no connection is not
    /// a failure. What follows describes the direct send, used where
    /// there is no queue.
    ///
    /// The recording is staged (moved into the tray's directory) and sent
    /// through the send button's path, so the field and tray clear as the
    /// send starts and a failure restores them the same way. A note that
    /// doesn't go out goes back to the head of the tray — the whole
    /// message is back as it was composed, and the send button re-sends it
    /// as one. The failure is returned for `VoiceNoteSession`'s app-wide
    /// row (the note may have been recorded while this chat was off
    /// screen); the session's file has moved, so that row offers Dismiss,
    /// not a second Retry. When the note landed but a later attachment
    /// didn't, the note's job is done (`nil`) and the composer's own
    /// banner reports the rest, as for the send button.
    ///
    /// If staging fails, the recording goes out on its own straight from
    /// the recorder's file, leaving the draft and tray alone; a failure
    /// there leaves the file for `VoiceNoteSession`'s Retry.
    @discardableResult
    public func sendVoiceNote(url: URL, duration: TimeInterval) async -> String? {
        if timeline.queuesMedia { return await queueVoiceNote(url: url) }
        let note: StagedAttachment
        do {
            note = try stageVoiceNote(url)
        } catch {
            return await sendUnstagedVoiceNote(url: url)
        }
        guard let failure = await sendComposer(leading: note) else { return nil }
        guard failure.leadingUnsent else {
            sendError = failure.message
            return nil
        }
        return "\(failure.message) — it's back in the composer."
    }

    /// Queues the note, with the typed text as its caption and the tray's
    /// attachments after it, as one message kept on the device until it
    /// is sent. Returns `nil` once it is stored: from then on the
    /// timeline shows it (waiting, sending, or failed with Retry) and the
    /// queue owns delivering it, once, in order, across relaunches.
    ///
    /// The field and tray clear in the same tick, as for the send button.
    /// The recording is staged first, so what is kept on disk until the
    /// queue has the message is the whole of it: after a crash the note
    /// comes back with its caption, and one that was queued in time is
    /// known by its files having gone, as for the send button. If the
    /// message can't be stored (a full disk) it is all back in the
    /// composer, the note at the head of the tray, as after a failed
    /// direct send. A note that couldn't be staged stays where it was,
    /// for `VoiceNoteSession`'s Retry.
    private func queueVoiceNote(url: URL) async -> String? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let tray = stagedAttachments
        let pending = input
        sendsInFlight += 1
        defer { sendsInFlight -= 1 }
        let sendID = UUID().uuidString
        // Not staged (a full disk): the queue takes the recorder's file.
        let staged = try? stageVoiceNote(url)
        let attachments = (staged.map { [$0] } ?? []) + tray
        beginSaved(sendID, text: pending, attachments: attachments)
        defer { endSaved(sendID) }
        clearComposerAfterSend()
        onSend?()
        let note = QueuedMediaAttachment(fileURL: staged?.url ?? url, type: "file", name: Self.voiceNoteFilename,
                                         contentType: Self.voiceNoteMimeType)
        let rest = tray.map { attachment in
            QueuedMediaAttachment(fileURL: attachment.url, type: attachment.isImage ? "image" : "file",
                                  name: attachment.filename, contentType: attachment.mimeType,
                                  asFile: attachment.sendsAsFile, batch: attachment.batchTag)
        }
        do {
            try await timeline.queueMedia([note] + rest, caption: trimmed)
        } catch {
            // Nothing was queued and every file is where it was.
            putBack(attachments, text: pending, ending: sendID)
            return staged == nil ? error.localizedDescription : "\(error.localizedDescription) — it's back in the composer."
        }
        // The files have moved into the queue; their staging folders go.
        for attachment in attachments { attachment.deleteStagedCopy() }
        if !trimmed.isEmpty { history.record(trimmed, room: roomID) }
        sendError = nil
        return nil
    }

    /// The note alone, read from the recorder's own file, which is left
    /// in place either way — `VoiceNoteSession` deletes it once sent and
    /// keeps it for Retry when the send fails.
    private func sendUnstagedVoiceNote(url: URL) async -> String? {
        sendsInFlight += 1
        defer { sendsInFlight -= 1 }
        do {
            let data = try Data(contentsOf: url)
            try await timeline.sendFile(
                data, filename: Self.voiceNoteFilename, mimeType: Self.voiceNoteMimeType, caption: nil
            )
            // A successful send clears any prior composer error, same as
            // `send()` — a stale failure line must not outlive a voice note
            // that actually went through.
            sendError = nil
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// Allows views to surface attachment-staging errors that occur
    /// outside `attachFiles(_:)` itself — e.g. iOS `fileImporter` failure
    /// or security-scoped resource read errors. Using a method instead of
    /// a public setter keeps the existing `private(set)` invariant
    /// honest.
    public func reportAttachmentError(_ message: String) {
        sendError = message
    }

    /// Clears a recorded `sendError`. Lets the composer's error banner
    /// offer a dismiss affordance without a public setter, keeping the
    /// existing `private(set)` invariant honest (mirrors
    /// `reportAttachmentError(_:)`'s write path).
    public func dismissSendError() {
        sendError = nil
    }
}

extension ComposerViewModel: UnsentReplyBox {
    /// A message a voice-note delivery for this conversation couldn't send
    /// from another composer, back in this one.
    public func takeBack(_ reply: UnsentReply) {
        // Up/Down shows a sent line: the message comes back to the draft
        // that walk began from, not to that line.
        // Nothing is saved until the message is in.
        savesHeld = true
        exitHistoryNavigation()
        let merged = UnsentReplyStore.merge(reply, into: UnsentReply(text: input, attachments: stagedAttachments))
        input = merged.text
        stagedAttachments = merged.attachments
        savesHeld = false
        saveBox()
    }
}
