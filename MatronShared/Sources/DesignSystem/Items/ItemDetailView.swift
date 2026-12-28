import SwiftUI
import Foundation
import MatronEvents
import MatronModels

/// Full detail surface for a single tracker item: header, body, item-level
/// attachments, the comment thread (including in-flight pending comments),
/// the resolve menu, and the reply composer. A pure leaf view —
/// the host view model supplies everything through `Model` and the closure
/// bag, and this view never touches Journal/ViewModels directly (DesignSystem
/// may only depend on Models/Events/Search).
public struct ItemDetailView: View {
    public struct PendingComment: Equatable, Identifiable {
        public let id: String
        public let body: String
        public let attachmentCount: Int
        public let attempts: Int
        public let lastError: String?
        /// The attached files' names, so a reply that didn't send says
        /// which files are still waiting. Empty while a reply is uploading.
        public let attachmentNames: [String]
        /// Still being delivered: it has not been refused, so whatever its
        /// last attempt said (no connection, a server error) it is waiting
        /// to send, not failed. Hosts set it for every outbox row the
        /// journal has not refused.
        public let isWaiting: Bool
        /// Some of its files are still on this device, not uploaded yet.
        /// Nothing of the reply has been posted until they are, so it can
        /// be cancelled even on its first attempt.
        public let holdsFiles: Bool
        public init(id: String, body: String, attachmentCount: Int, attempts: Int, lastError: String?, attachmentNames: [String] = [],
                    isWaiting: Bool = false, holdsFiles: Bool = false) {
            self.id = id; self.body = body; self.attachmentCount = attachmentCount; self.attempts = attempts; self.lastError = lastError
            self.attachmentNames = attachmentNames
            self.isWaiting = isWaiting
            self.holdsFiles = holdsFiles
        }
    }

    public struct Model: Equatable {
        public var item: TrackerItem
        public var comments: [TrackerComment]
        public var pending: [PendingComment]
        /// The item's mission and owner conversation, drawn under the
        /// `#N · Kind` line — `ItemDetailViewModel.context(currentConvoID:)`.
        /// Defaulted to empty so call sites that have none stay simple.
        public var context: ItemContext
        public var availableResolutions: [ItemResolution]
        public var isBusy: Bool
        /// The comment count of the loaded thread, `nil` until the opening
        /// refetch has completed (`ItemDetailViewModel.loadedCommentCount`).
        /// Follow-tail only treats growth as a new reply when it starts
        /// from at least this many rows: a header-only thread is trivially
        /// "at the bottom", and treating the opening load — or a stale
        /// replay of it — as growth would jump an unread item to its end
        /// (Bugbot, PR #198). Defaulted to `nil` so existing call sites and
        /// snapshot tests stay source-compatible.
        public var loadedCommentCount: Int?
        /// The spawn consent ask this item mirrors, derived by
        /// `ItemDetailViewModel.spawnConsent`; `nil` for every other item.
        /// Defaulted so existing call sites and snapshot tests stay
        /// source-compatible.
        public var spawnConsent: ItemSpawnConsent?
        /// The one-tap answers to draw under the body card
        /// (`ItemDetailViewModel.offeredActions` — empty once the item is
        /// closed) and the one showing as chosen
        /// (`ItemDetailViewModel.selectedAction`). Defaulted so existing
        /// call sites and snapshot tests stay source-compatible.
        public var actions: [String]
        public var selectedAction: String?
        /// The reply's staged attachments (`ItemDetailViewModel.stagedAttachments`),
        /// shown in the composer's tray until Send. Defaulted so existing
        /// call sites and snapshot tests stay source-compatible.
        public var stagedAttachments: [StagedAttachment]
        /// Your replies the agent hasn't got yet, by comment id
        /// (`ItemDetailViewModel.queuedReplies`): queued behind its running
        /// turn, or cancelled / never delivered. Defaulted so existing call
        /// sites and snapshot tests stay source-compatible.
        public var queuedReplies: [String: QueuedReplyState]
        /// The label showing as chosen under each comment that offers its
        /// own buttons, by comment id
        /// (`ItemDetailViewModel.selectedCommentActions`). The buttons
        /// themselves are the comment's `actions`. Defaulted so existing
        /// call sites and snapshot tests stay source-compatible.
        public var selectedCommentActions: [String: String]
        /// The conversations a comment's caption may open
        /// (`ItemDetailViewModel.openableCommentConvoIDs`): the ones this
        /// device has. A caption naming any other shows it as plain text.
        /// Defaulted so existing call sites and snapshot tests stay
        /// source-compatible.
        public var openableConvoIDs: Set<String>
        /// The indicator at the foot of the thread while the agent that
        /// owns the item is busy (`ItemDetailViewModel.workingIndicator`);
        /// `nil` draws none. Defaulted so existing call sites and snapshot
        /// tests stay source-compatible.
        public var working: ItemWorkingIndicator?
        /// Queued replies whose card can be edited (held, then replaced by
        /// the edited reply) — `ItemDetailViewModel.editableQueuedReplies` —
        /// and the one being edited now, if any. Defaulted so existing call
        /// sites and snapshot tests stay source-compatible.
        public var editableQueuedReplies: Set<String>
        public var editingQueuedReplyID: String?
        /// The item's own multi-select question
        /// (`ItemDetailViewModel.itemMultiSelect`): drawn as tick rows and
        /// Send in place of `actions`' buttons. `nil` for a one-tap
        /// question. Defaulted so existing call sites stay source-compatible.
        public var multiSelect: ItemMultiSelectState?
        /// Each follow-up comment's multi-select question, by comment id
        /// (`ItemDetailViewModel.commentMultiSelects`).
        public var commentMultiSelects: [String: ItemMultiSelectState]
        public init(item: TrackerItem, comments: [TrackerComment], pending: [PendingComment], context: ItemContext = ItemContext(), availableResolutions: [ItemResolution], isBusy: Bool, loadedCommentCount: Int? = nil, spawnConsent: ItemSpawnConsent? = nil, actions: [String] = [], selectedAction: String? = nil, stagedAttachments: [StagedAttachment] = [], queuedReplies: [String: QueuedReplyState] = [:], selectedCommentActions: [String: String] = [:], openableConvoIDs: Set<String> = [], working: ItemWorkingIndicator? = nil, editableQueuedReplies: Set<String> = [], editingQueuedReplyID: String? = nil, multiSelect: ItemMultiSelectState? = nil, commentMultiSelects: [String: ItemMultiSelectState] = [:]) {
            self.multiSelect = multiSelect; self.commentMultiSelects = commentMultiSelects
            self.item = item; self.comments = comments; self.pending = pending; self.context = context
            self.availableResolutions = availableResolutions; self.isBusy = isBusy; self.loadedCommentCount = loadedCommentCount
            self.spawnConsent = spawnConsent; self.actions = actions; self.selectedAction = selectedAction
            self.stagedAttachments = stagedAttachments; self.queuedReplies = queuedReplies
            self.selectedCommentActions = selectedCommentActions
            self.openableConvoIDs = openableConvoIDs
            self.working = working
            self.editableQueuedReplies = editableQueuedReplies
            self.editingQueuedReplyID = editingQueuedReplyID
        }
    }

    let model: Model
    /// The reply's draft. Only `ReplyComposer` turns it into a `Binding`:
    /// `Binding(get:set:)` reads its getter when it is made,
    /// so a binding made in a host's or this view's body subscribes THAT
    /// body to the draft, and every keystroke rebuilt every comment row
    /// (17–21 ms a keystroke on a 113-comment thread on the Mac, ~39 ms on
    /// iPhone). `ItemDetailDraftIsolationTests`.
    let draft: ItemReplyDraft
    let image: (TrackerAttachment) -> Image?
    /// The frames of an image attachment whose file is animated (GIF,
    /// APNG, WebP), read next to `image`.
    let animation: (TrackerAttachment) -> AnimatedImageSource?
    /// Whether an attachment's file is gone from the journal: its own
    /// `expired` flag, or a 404 the host saw fetching it.
    let expired: (TrackerAttachment) -> Bool
    let onOpenAttachment: (TrackerAttachment) -> Void
    let onOpenLink: (URL) -> Void
    let onOpenConversation: (String) -> Void
    /// Opens a mission page by number — the context block's mission row.
    /// `nil` draws it as plain text: a row wired to nothing would look like
    /// it opens something.
    let onOpenMission: ((Int) -> Void)?
    let onSubmit: () -> Void
    let onAttach: () -> Void
    let onVoiceNote: () -> Void
    let onClose: (ItemResolution) -> Void
    /// Reference instant for relative comment-date captions ("5 min ago").
    /// Defaulted to `Date()` so existing/host call sites stay source-compatible;
    /// snapshot tests pass a fixed instant so the thread renders deterministically.
    private(set) var now: Date
    /// Whether the reader had previously scrolled to the bottom of this
    /// item's thread (`ItemReadMemory.wasAtBottom(itemID:)`, read once by
    /// the host) — mirrors the chat timeline opening at the tail when the
    /// reader was following it. Defaulted so existing call sites/snapshot
    /// tests stay source-compatible.
    let startsAtBottom: Bool
    /// Reports whether the comment thread's bottom is currently visible,
    /// so the host can persist it for next time. Defaulted to `nil` for
    /// the same reason.
    let onBottomVisibilityChange: ((Bool) -> Void)?
    /// Answers the spawn consent card: `true` approves, `false` declines —
    /// the same `POST /agent-spawn/answer` the timeline card uses, via the
    /// host's view model. `nil` (previews, tests, hosts without an
    /// answerer) draws whatever state the model carries; the model itself
    /// never offers buttons when nothing is wired to them.
    let onAnswerSpawn: ((Bool) -> Void)?
    /// Opens the room a started spawn talks in. `nil` omits the Open
    /// button, as on the timeline card.
    let onOpenRoom: ((String) -> Void)?
    /// Answers the item with one of its action buttons (the host's
    /// `ItemDetailViewModel.chooseAction`). `nil` draws no buttons: a
    /// button wired to nothing would look like an answer and send none.
    let onAction: ((String) -> Void)?
    /// Answers a follow-up question with one of its comment's buttons —
    /// the asking comment's id, then the label (the host's
    /// `ItemDetailViewModel.chooseCommentAction`). `nil` draws no buttons
    /// under comments, for the same reason.
    let onCommentAction: ((String, String) -> Void)?
    /// Ticks and Send on multi-select questions, wired to the host's view
    /// model. Each `nil` draws no list: rows wired to nothing would look
    /// like an answer and send none.
    let multiSelectActions: MultiSelectActions
    /// Opens the native secret entry sheet for a secret request
    /// (`SecretRequestLink(item:)`). `nil` draws no card: the request's
    /// link still opens the browser form.
    let onEnterSecret: ((SecretRequestLink) -> Void)?
    /// Opens the View secret sheet for a shared secret's View card
    /// (`SecretViewLink(item:)`). `nil` draws no card. The card's own View
    /// button is never drawn: its tap goes to the box, not the journal.
    let onViewSecret: ((SecretViewLink) -> Void)?
    /// Opens Settings ▸ Approval keys from the notice a box files when it
    /// had to share a secret as a plain link
    /// (`ApprovalKeySetupNotice.matches`). `nil` draws no button.
    let onSetUpApprovalKey: (() -> Void)?

    public struct MultiSelectActions {
        /// Ticks or unticks a label: the asking comment's id (`nil` for the
        /// item's own question), then the label — `toggleTick`.
        public var toggle: ((String?, String) -> Void)?
        /// Sends the ticked labels — `sendSelection`.
        public var send: ((String?) -> Void)?
        /// Ticks every label (`true`) or none (`false`) — `setAllTicked`.
        /// `nil` draws no Select all toggle.
        public var setAll: ((String?, Bool) -> Void)?
        public init(toggle: ((String?, String) -> Void)? = nil, send: ((String?) -> Void)? = nil,
                    setAll: ((String?, Bool) -> Void)? = nil) {
            self.toggle = toggle; self.send = send; self.setAll = setAll
        }
    }

    /// Removes a staged attachment from the reply's tray (its ✕).
    let onRemoveAttachment: (UUID) -> Void
    /// What the thread's not-yet-delivered replies offer.
    let replyDelivery: ReplyDeliveryActions

    /// The buttons on replies the agent hasn't got yet, wired to the host's
    /// `ItemDetailViewModel`. Each `nil` draws no button: a button wired to
    /// nothing would look like it acted and do nothing.
    public struct ReplyDeliveryActions {
        /// Send now on a reply queued behind the agent's turn, by comment
        /// id — `sendQueuedReplyNow`.
        public var sendQueuedNow: ((String) -> Void)?
        /// Cancel on a reply queued behind the agent's turn, by comment id
        /// — `cancelQueuedReply`.
        public var cancelQueued: ((String) -> Void)?
        /// Edit and resend on a reply that never reached the agent, by
        /// comment id — `editAndResend`.
        public var editAndResend: ((String) -> Void)?
        /// Send now on a reply still in this device's outbox —
        /// `sendPendingNow`.
        public var sendPendingNow: (() -> Void)?
        /// Cancel on a reply still in this device's outbox, by its local id
        /// — `cancelPendingReply`.
        public var cancelPending: ((String) -> Void)?
        /// Edit on a reply queued behind the agent's turn, by comment id —
        /// `editQueuedReply` — and Cancel edit on the one being edited —
        /// `cancelQueuedReplyEdit`.
        public var editQueued: ((String) -> Void)?
        public var cancelQueuedEdit: (() -> Void)?

        public init(sendQueuedNow: ((String) -> Void)? = nil, cancelQueued: ((String) -> Void)? = nil,
                    editAndResend: ((String) -> Void)? = nil, sendPendingNow: (() -> Void)? = nil,
                    cancelPending: ((String) -> Void)? = nil, editQueued: ((String) -> Void)? = nil,
                    cancelQueuedEdit: (() -> Void)? = nil) {
            self.sendQueuedNow = sendQueuedNow; self.cancelQueued = cancelQueued; self.editAndResend = editAndResend
            self.sendPendingNow = sendPendingNow; self.cancelPending = cancelPending
            self.editQueued = editQueued; self.cancelQueuedEdit = cancelQueuedEdit
        }
    }

    let attachmentActions: AttachmentActions

    /// What a file attachment's chip offers beyond opening it. Both `nil`
    /// (the default) draws the chip as tap-to-open only.
    public struct AttachmentActions {
        /// Download / save a copy of the attachment (the chip's button and
        /// its context menu).
        public var download: ((TrackerAttachment) -> Void)?
        /// The chip's drag item, e.g. a file promise Finder can drop.
        public var drag: ((TrackerAttachment) -> NSItemProvider)?
        /// A video's poster frame, once the host has one (Mac).
        public var poster: ((TrackerAttachment) -> Image?)?

        public init(download: ((TrackerAttachment) -> Void)? = nil,
                    drag: ((TrackerAttachment) -> NSItemProvider)? = nil,
                    poster: ((TrackerAttachment) -> Image?)? = nil) {
            self.download = download; self.drag = drag; self.poster = poster
        }
    }

    /// Whether the comment thread's bottom is currently visible — read by
    /// the follow-tail `.onChange(of: rowCount)` below, written by
    /// `.onScrollGeometryChange`'s `action`.
    @State private var isAtBottom = false
    /// Guards the initial `startsAtBottom` scroll to firing once per item
    /// (see `.onAppear`/`.onChange(of: item.id)` below) rather than on
    /// every body re-evaluation.
    @State private var hasScrolledToInitialBottom = false
    /// Whether the thread is taller than its viewport — reported by the
    /// same geometry callback as `isAtBottom`. Gates the jump-to-bottom
    /// button so a thread that fits on screen never offers a jump.
    @State private var isScrollable = false
    /// The item body size for plain `Text` that sits beside a markdown
    /// body (pending replies, voice transcripts): the same base and scale
    /// `Theme.matronItem` resolves to, and — because it is a
    /// `@ScaledMetric` relative to `.body`, exactly as MarkdownUI scales
    /// its own base — it grows and shrinks with Dynamic Type in step with
    /// the markdown next to it. A fixed `.system(size:)` would agree at
    /// the default size and diverge at every other.
    @ScaledMetric(relativeTo: .body) private var scaledBodySize: CGFloat = ItemTypography.baseSize * ItemTypography.bodyScale
    /// On the Mac the markdown bodies are `SelectableMessageText` at the
    /// fixed `Style.item` size, so the plain `Text` beside them takes that
    /// same size or the two drift apart under a non-default Dynamic Type
    /// (Bugbot, PR #232).
    private var bodySize: CGFloat {
        #if os(macOS)
        MarkdownAttributed.Style.item.baseFontSize
        #else
        scaledBodySize
        #endif
    }
    #if os(macOS)
    /// The thread's cross-card selection: the body card and
    /// every text comment render through the chat timeline's NSTextView
    /// (`SelectableMessageText`), and this controller — installed in the
    /// environment below, shadowing any chat timeline's own — lets one
    /// drag run from a card into the next, exactly as in a conversation.
    /// Owned here rather than by the host so the iOS view stays a pure leaf
    /// and the Mac hosts (pane, Decisions, Missions) need no wiring.
    @State fileprivate var cardSelection = MessageSelectionController()
    /// The host has no header of its own over the thread (the Mac Decisions
    /// page): the thread runs up under the window's clear title bar, and
    /// the host draws the resolve menu there instead of the pinned
    /// ⋯ row.
    @Environment(\.itemDetailFillsTitleBar) private var fillsTitleBar
    @Environment(\.trackerNumberLinks) private var trackerNumberLinks
    /// How far the header's top row stays clear of the trailing edge, so
    /// its status chip never sits under the title-bar menu: zero while the
    /// centred measure leaves a wide enough margin, more as the pane
    /// narrows (`titleBarMenuReserve`).
    @State private var titleBarReserve: CGFloat = 0
    #endif
    /// The owner pill's session tag takes its box hue from the scheme.
    @Environment(\.colorScheme) private var colorScheme

    /// For previews and tests: a `Binding` made in the caller's body
    /// subscribes that body to the draft, so hosts pass an `ItemReplyDraft`.
    public init(model: Model, draft: Binding<String>, image: @escaping (TrackerAttachment) -> Image?,
                animation: @escaping (TrackerAttachment) -> AnimatedImageSource? = { _ in nil },
                expired: @escaping (TrackerAttachment) -> Bool = { $0.isExpired && !$0.hasKeptPreview },
                onOpenAttachment: @escaping (TrackerAttachment) -> Void, onOpenLink: @escaping (URL) -> Void,
                onOpenConversation: @escaping (String) -> Void, onSubmit: @escaping () -> Void, onAttach: @escaping () -> Void,
                onVoiceNote: @escaping () -> Void, onClose: @escaping (ItemResolution) -> Void,
                now: Date = Date(), startsAtBottom: Bool = false, onBottomVisibilityChange: ((Bool) -> Void)? = nil,
                onAnswerSpawn: ((Bool) -> Void)? = nil, onOpenRoom: ((String) -> Void)? = nil,
                onAction: ((String) -> Void)? = nil, onRemoveAttachment: @escaping (UUID) -> Void = { _ in },
                replyDelivery: ReplyDeliveryActions = .init(),
                onCommentAction: ((String, String) -> Void)? = nil,
                onOpenMission: ((Int) -> Void)? = nil,
                attachmentActions: AttachmentActions = .init(),
                multiSelectActions: MultiSelectActions = .init(),
                onEnterSecret: ((SecretRequestLink) -> Void)? = nil,
                onViewSecret: ((SecretViewLink) -> Void)? = nil,
                onSetUpApprovalKey: (() -> Void)? = nil) {
        self.init(model: model, draft: ItemReplyDraft(draft), image: image, animation: animation, expired: expired,
                  onOpenAttachment: onOpenAttachment,
                  onOpenLink: onOpenLink, onOpenConversation: onOpenConversation, onSubmit: onSubmit, onAttach: onAttach,
                  onVoiceNote: onVoiceNote, onClose: onClose, now: now, startsAtBottom: startsAtBottom,
                  onBottomVisibilityChange: onBottomVisibilityChange, onAnswerSpawn: onAnswerSpawn, onOpenRoom: onOpenRoom,
                  onAction: onAction, onRemoveAttachment: onRemoveAttachment, replyDelivery: replyDelivery,
                  onCommentAction: onCommentAction, onOpenMission: onOpenMission,
                  attachmentActions: attachmentActions, multiSelectActions: multiSelectActions,
                  onEnterSecret: onEnterSecret, onViewSecret: onViewSecret,
                  onSetUpApprovalKey: onSetUpApprovalKey)
    }

    public init(model: Model, draft: ItemReplyDraft, image: @escaping (TrackerAttachment) -> Image?,
                animation: @escaping (TrackerAttachment) -> AnimatedImageSource? = { _ in nil },
                expired: @escaping (TrackerAttachment) -> Bool = { $0.isExpired && !$0.hasKeptPreview },
                onOpenAttachment: @escaping (TrackerAttachment) -> Void, onOpenLink: @escaping (URL) -> Void,
                onOpenConversation: @escaping (String) -> Void, onSubmit: @escaping () -> Void, onAttach: @escaping () -> Void,
                onVoiceNote: @escaping () -> Void, onClose: @escaping (ItemResolution) -> Void,
                now: Date = Date(), startsAtBottom: Bool = false, onBottomVisibilityChange: ((Bool) -> Void)? = nil,
                onAnswerSpawn: ((Bool) -> Void)? = nil, onOpenRoom: ((String) -> Void)? = nil,
                onAction: ((String) -> Void)? = nil, onRemoveAttachment: @escaping (UUID) -> Void = { _ in },
                replyDelivery: ReplyDeliveryActions = .init(),
                onCommentAction: ((String, String) -> Void)? = nil,
                onOpenMission: ((Int) -> Void)? = nil,
                attachmentActions: AttachmentActions = .init(),
                multiSelectActions: MultiSelectActions = .init(),
                onEnterSecret: ((SecretRequestLink) -> Void)? = nil,
                onViewSecret: ((SecretViewLink) -> Void)? = nil,
                onSetUpApprovalKey: (() -> Void)? = nil) {
        self.multiSelectActions = multiSelectActions
        self.onSetUpApprovalKey = onSetUpApprovalKey
        self.onEnterSecret = onEnterSecret
        self.onViewSecret = onViewSecret
        self.model = model; self.draft = draft; self.image = image; self.animation = animation
        self.expired = expired
        self.onOpenAttachment = onOpenAttachment
        self.onOpenLink = onOpenLink; self.onOpenConversation = onOpenConversation; self.onSubmit = onSubmit
        self.onAttach = onAttach; self.onVoiceNote = onVoiceNote; self.onClose = onClose
        self.now = now; self.startsAtBottom = startsAtBottom; self.onBottomVisibilityChange = onBottomVisibilityChange
        self.onAnswerSpawn = onAnswerSpawn; self.onOpenRoom = onOpenRoom; self.onAction = onAction
        self.onRemoveAttachment = onRemoveAttachment
        self.replyDelivery = replyDelivery
        self.onCommentAction = onCommentAction
        self.onOpenMission = onOpenMission
        self.attachmentActions = attachmentActions
    }

    private var item: TrackerItem { model.item }
    /// The item's number, for a host that builds its shareable link.
    public var itemNum: Int { model.item.num }

    /// One piece of the thread for a host that lays the thread out itself
    /// (a recycling list whose text is not SwiftUI's): a whole row, or one
    /// part of a card. See `showing(only:)`.
    public enum Piece: Hashable, Sendable {
        /// A row as the scrolling stack draws it, in the thread's column.
        case row(ItemThreadRow)
        /// The "who · when" caption of the body card or of a comment's.
        case caption(ItemThreadRow)
        /// One attachment of the body card or of a comment, by blob ref.
        case attachment(ItemThreadRow, blobRef: String)
        /// The delivery line under a reply the agent hasn't got yet.
        case delivery(commentID: String)
        /// A comment's own action buttons, drawn under its card.
        case commentActions(commentID: String)
        /// The centred line over a note left when closing or reopening
        /// ("Agent closed this as done").
        case statusLine(commentID: String)
    }

    private var piece: Piece?

    /// This view drawing `piece` and nothing else, at its natural size: no
    /// scroll view, no composer, no background. It is still an
    /// `ItemDetailView`, so the piece scales with Dynamic Type and reads
    /// the model and the closures exactly as it does inside the thread.
    public func showing(only piece: Piece) -> ItemDetailView {
        var copy = self
        copy.piece = piece
        return copy
    }

    /// The same view with its captions drawn against `clock` when that is
    /// later than the instant it was made at: a host that draws the thread
    /// itself ticks `clock` so "now" moves on to "1 min ago" while nothing
    /// else changes.
    public func captionsDrawn(at clock: Date) -> ItemDetailView {
        guard clock > now else { return self }
        var copy = self
        copy.now = clock
        return copy
    }

    /// The same view with its captions drawn against `clock`, whenever it
    /// was made: for a host whose clock ticks each time a caption is due.
    /// The view is made afresh on every update; without this each one would
    /// be drawn at an instant of its own, and no two would be the same.
    public func captionsDrawn(asOf clock: Date) -> ItemDetailView {
        var copy = self
        copy.now = clock
        return copy
    }

    /// What a host that draws the thread itself reads back: the model, the
    /// rows, and the scroll behaviour the scrolling stack would have had.
    public var threadModel: Model { model }
    public var threadRows: [ItemThreadRow] { Self.rows(for: model, offersActions: onAction != nil, offersSecret: onEnterSecret != nil,
                                                 offersSecretView: onViewSecret != nil,
                                                 offersApprovalKeySetup: onSetUpApprovalKey != nil) }
    public var answersCommentActions: Bool { onCommentAction != nil }
    public var threadStartsAtBottom: Bool { startsAtBottom }
    /// The instant the captions' relative dates are drawn against.
    public var threadNow: Date { now }
    public func reportBottomVisibility(_ atBottom: Bool) { onBottomVisibilityChange?(atBottom) }

    #if os(macOS)
    /// The pinned resolve row over the thread, for a host that draws
    /// the thread itself. The Decisions page draws the control in its
    /// title bar instead (`itemDetailFillsTitleBar`).
    public func resolveControlRow(copyLink: URL? = nil) -> some View {
        HStack {
            Spacer()
            ItemResolveControl(isOpen: item.state == .open, resolutions: model.availableResolutions, isBusy: model.isBusy,
                               copyLink: copyLink, onClose: onClose)
                .menuStyle(.borderlessButton).fixedSize()
        }
        .padding(.horizontal, 12).padding(.top, 8)
    }
    #endif

    /// The reply composer under the thread, for a host that draws the
    /// thread itself.
    public func replyComposer() -> some View {
        ReplyComposer(draft: draft, attachments: model.stagedAttachments, isBusy: model.isBusy,
                      onSubmit: onSubmit, onAttach: onAttach, onVoiceNote: onVoiceNote,
                      onRemoveAttachment: onRemoveAttachment)
    }

    @ViewBuilder
    private func pieceView(_ piece: Piece) -> some View {
        switch piece {
        case .row(let row):
            VStack(alignment: .leading, spacing: 0) { rowView(row) }
                .frame(maxWidth: ItemTypography.measure, alignment: .leading)
                .padding(.horizontal, ItemTypography.threadPadding)
                .frame(maxWidth: .infinity)
                #if os(macOS)
                // Hosted alone, the header row is as wide as the pane, so
                // it keeps clear of the title-bar menu exactly as the
                // whole thread's header does.
                .onGeometryChange(for: CGFloat.self) { proxy in
                    row == .header && fillsTitleBar ? Self.titleBarMenuReserve(paneWidth: proxy.size.width) : 0
                } action: { titleBarReserve = $0 }
                #endif
        case .caption(.comment(let id)):
            if let comment = model.comments.first(where: { $0.id == id }) {
                authorCaption(comment, tapped: comment.action != nil || !comment.selected.isEmpty)
            }
        case .caption:
            authorCaption(name: item.filerName, conversation: nil, date: item.createdAt, tapped: false,
                          integration: item.integrationSource != nil)
        case .attachment(let row, let blobRef):
            if let attachment = Self.attachments(of: row, in: model).first(where: { $0.blobRef == blobRef }) {
                attachmentView(attachment)
            }
        case .delivery(let id):
            if let comment = model.comments.first(where: { $0.id == id }), let delivery = model.queuedReplies[id] {
                deliveryLine(delivery, for: comment)
            }
        case .commentActions(let id):
            if let comment = model.comments.first(where: { $0.id == id }) { commentActions(comment) }
        case .statusLine(let id):
            if let comment = model.comments.first(where: { $0.id == id }), let line = Self.statusLine(comment) {
                statusLineText(line)
            }
        }
    }

    static func attachments(of row: ItemThreadRow, in model: Model) -> [TrackerAttachment] {
        switch row {
        case .body: return model.item.attachments
        case .comment(let id): return model.comments.first(where: { $0.id == id })?.attachments ?? []
        default: return []
        }
    }

    /// Stable id the `ScrollViewReader` scrolls to — an invisible spacer
    /// after the last comment/pending row, not a row's own id, so it
    /// stays valid even when the thread is empty.
    private static let bottomAnchorID = "bottom"

    /// Row count driving the follow-tail re-pin below: comments plus
    /// locally-queued pending ones, since either landing is "the thread
    /// grew" from the reader's point of view.
    private var rowCount: Int { model.comments.count + model.pending.count }

    @ViewBuilder
    public var body: some View {
        if let piece { pieceView(piece) } else { thread }
    }

    private var thread: some View {
        VStack(spacing: 0) {
            #if os(macOS)
            // The Mac pane has no navigation bar of its own to host the
            // resolve menu (its pushes share the window toolbar),
            // so a slim pinned row above the thread stands in — pinned,
            // not in the scrolling header, so it stays reachable after
            // reading to the tail (Bugbot). The iOS host puts the same
            // control in the navigation bar, and the Mac's Decisions page
            // in the window's title bar (`itemDetailFillsTitleBar`).
            if !fillsTitleBar { resolveControlRow(copyLink: trackerNumberLinks?.origin.url(for: item.num)) }
            #endif
            ScrollViewReader { proxy in
                ScrollView {
                    // Eager, not lazy: every row is laid out
                    // up front, so the thread's height is final from the
                    // first frame. A `LazyVStack` opened fast but, under
                    // load, re-estimated the rows above the reader and moved
                    // the thread by hundreds of points while scrolling up
                    // from the tail. What made the eager stack slow was an
                    // NSTextView per card, built at open; on the Mac
                    // `itemBody` defers each one until its card nears the
                    // screen, behind a box of the same measured size
                    // (`SelectableMessageText.defersTextView`).
                    // `ItemDetailDeferredThreadTests` pins both.
                    VStack(alignment: .leading, spacing: ItemTypography.threadSpacing) {
                        ForEach(Self.rows(for: model, offersActions: onAction != nil, offersSecret: onEnterSecret != nil,
                                                 offersSecretView: onViewSecret != nil,
                                                 offersApprovalKeySetup: onSetUpApprovalKey != nil)) { row in rowView(row) }
                        Color.clear.frame(height: 1).id(Self.bottomAnchorID)
                    }
                    // A reading measure, not a chat column: the thread caps
                    // at `ItemTypography.measure` and centres in whatever
                    // width the host gives it (a dragged-wide Mac pane, the
                    // narrow takeover, an iPad) instead of stretching every
                    // line across the window.
                    .frame(maxWidth: ItemTypography.measure, alignment: .leading)
                    .padding()
                    #if os(macOS)
                    .padding(.top, fillsTitleBar ? Self.titleBarClearance : 0)
                    #endif
                    .frame(maxWidth: .infinity)
                }
                // Answers its own minimum, ideal and maximum size, so a
                // container probing them never measures the thread. A
                // split view's per-column hosting view (Decisions'
                // `NavigationSplitView`, the chat's `HSplitView`) asks on
                // every layout pass, and a scroll view's ideal size is its
                // content's: every card measured again at a width it is
                // never shown at.
                .threadScrollFrame()
                #if os(macOS)
                .fillingTitleBar(fillsTitleBar)
                .onGeometryChange(for: CGFloat.self) { proxy in
                    Self.titleBarMenuReserve(paneWidth: proxy.size.width)
                } action: { titleBarReserve = $0 }
                #endif
                .onItemThreadGeometryChange { geometry in
                    isAtBottom = geometry.atBottom
                    isScrollable = geometry.scrollable
                    onBottomVisibilityChange?(geometry.atBottom)
                }
                // Dragging the thread down through the keyboard hides it,
                // as in the chat timeline — the composer row's own
                // pull-down (`dragDownDismissesKeyboard`) covers the
                // other place people reach for.
                .scrollDismissesKeyboard(.interactively)
                // Floating jump-to-latest, the chat timeline's own
                // affordance, shown once the reader has scrolled away from
                // the tail of a thread that actually overflows.
                .overlay(alignment: .bottomTrailing) {
                    if Self.showsJumpToBottom(placed: hasScrolledToInitialBottom, scrollable: isScrollable, atBottom: isAtBottom) {
                        JumpToBottomButton {
                            isAtBottom = true
                            withAnimation { proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom) }
                        }
                    }
                }
                .animation(.easeInOut(duration: 0.18), value: isAtBottom)
                .animation(.easeInOut(duration: 0.18), value: isScrollable)
                .onAppear {
                    guard !hasScrolledToInitialBottom else { return }
                    placeInitially(proxy)
                }
                // The Mac host swaps items in place — same `ItemDetailView`
                // call site, new `model.item` — which SwiftUI treats as the
                // SAME view identity, so `.onAppear` above only fires once
                // for the whole lifetime, not per item. This re-runs the
                // initial-scroll decision whenever the item underneath an
                // unchanged identity actually changes; on iOS, where each
                // item gets a fresh push (and so a fresh identity), this is
                // a harmless no-op duplicate of `.onAppear`.
                .onChange(of: item.id) { _, _ in
                    placeInitially(proxy)
                }
                // Follow-tail: once the reader has settled at the bottom, a
                // newly-arrived comment (or a locally-queued pending one)
                // re-pins the viewport there, mirroring the chat timeline.
                // `newCount > oldCount` (not just "changed") so a comment
                // being removed doesn't yank the viewport, and gating on
                // `hasScrolledToInitialBottom` means this never fires
                // before the initial placement above has had its say.
                .onChange(of: rowCount) { oldCount, newCount in
                    guard Self.shouldFollowTail(loadedCount: model.loadedCommentCount, startsAtBottom: startsAtBottom,
                                                placed: hasScrolledToInitialBottom, atBottom: isAtBottom,
                                                oldCount: oldCount, newCount: newCount) else { return }
                    proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
                }
                // The working indicator arriving is a row at the tail
                // too: a reader settled there keeps it in view.
                .onChange(of: WorkingFollow(showing: model.working != nil, loaded: model.loadedCommentCount != nil)) { old, new in
                    guard Self.shouldFollowWorking(appeared: new.showing && !old.showing, startsAtBottom: startsAtBottom,
                                                   placed: hasScrolledToInitialBottom, atBottom: isAtBottom,
                                                   wasLoaded: old.loaded) else { return }
                    proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
                }
                .cardSelection(self)
            }
            Divider()
            ReplyComposer(draft: draft, attachments: model.stagedAttachments, isBusy: model.isBusy,
                          onSubmit: onSubmit, onAttach: onAttach, onVoiceNote: onVoiceNote,
                          onRemoveAttachment: onRemoveAttachment)
        }
        // The chat timeline's cream ground (warm-dark in dark mode) under
        // thread, action bar and composer alike — an item thread used to
        // sit on the bare system background, solid black in dark mode,
        // unlike every other reading surface in the app.
        .background(MatronTimelineBackground())
    }

    /// Whether the thread draws the item's body card: when it has a body or
    /// attachments, and is not a consent item whose live request card is
    /// drawn. The journal writes a consent item's body as a plain-text copy
    /// of the request for places that cannot draw the card (notifications,
    /// the chat copy); under the card it would show the same request twice.
    /// While the card has not synced, the body stays as the only copy, and
    /// a body with attachments stays so they remain reachable.
    public static func drawsBody(_ model: Model) -> Bool {
        if model.spawnConsent?.request != nil, model.item.attachments.isEmpty { return false }
        return !model.item.body.isEmpty || !model.item.attachments.isEmpty
    }

    /// The thread's rows for `model`, top to bottom. `offersActions` is
    /// whether the host answers the item's action buttons (`onAction`), and
    /// `offersSecret` whether it opens the secret entry sheet
    /// (`onEnterSecret`), and `offersSecretView` the View secret sheet
    /// (`onViewSecret`), and `offersApprovalKeySetup` the approval keys
    /// screen (`onSetUpApprovalKey`).
    public static func rows(for model: Model, offersActions: Bool, offersSecret: Bool = false,
                            offersSecretView: Bool = false, offersApprovalKeySetup: Bool = false) -> [ItemThreadRow] {
        let item = model.item
        var rows: [ItemThreadRow] = [.header]
        // The phone's header carries the links and leaves the labels out.
        #if os(macOS)
        if !item.labels.isEmpty || !item.links.isEmpty { rows.append(.meta) }
        #endif
        if model.spawnConsent != nil { rows.append(.consent) }
        // Above the body: the bridge's body is long, and the button is what
        // the user came for.
        if offersSecret, SecretRequestLink(item: item) != nil { rows.append(.secret) }
        else if offersSecretView, SecretViewLink(item: item) != nil { rows.append(.secret) }
        else if offersApprovalKeySetup, ApprovalKeySetupNotice.matches(item) { rows.append(.secret) }
        if drawsBody(model) { rows.append(.body) }
        // A View card's View button is the card above, or nothing: as an
        // ordinary tap it would go to the journal and show no secret.
        if offersActions, showsActions(model.actions, isOpen: item.state == .open),
           !SecretViewLink.isViewCard(item) { rows.append(.actions) }
        rows.append(.divider)
        rows += model.comments.map { .comment($0.id) }
        rows += model.pending.map { .pending($0.id) }
        if model.working != nil { rows.append(.working) }
        return rows
    }

    /// One row of the thread, as the scrolling stack draws it. A host that
    /// lays the rows out itself (a recycling list) draws each through this,
    /// `ItemTypography.threadSpacing` apart, in a column
    /// `ItemTypography.measure` wide at most. A row that no longer exists
    /// in the model draws nothing.
    @ViewBuilder
    public func rowView(_ row: ItemThreadRow) -> some View {
        switch row {
        case .header: header
        case .meta: meta
        case .consent: if let consent = model.spawnConsent { spawnConsentCard(consent) }
        case .body: bodyCard
        case .secret:
            if let link = SecretRequestLink(item: item), let onEnterSecret {
                SecretRequestCard(host: link.host, onEnter: { onEnterSecret(link) }, onOpenInBrowser: { onOpenLink(link.url) })
            } else if let link = SecretViewLink(item: item), let onViewSecret {
                SecretViewCard(host: link.host, onView: { onViewSecret(link) })
            } else if ApprovalKeySetupNotice.matches(item), let onSetUpApprovalKey {
                ApprovalKeySetupNoticeButton(onSetUp: onSetUpApprovalKey)
            }
        case .actions:
            if let state = model.multiSelect {
                if let toggle = multiSelectActions.toggle, let send = multiSelectActions.send {
                    ItemMultiSelectList(state: state, isEnabled: !model.isBusy,
                                        onToggle: { toggle(nil, $0) }, onSend: { send(nil) },
                                        onSetAll: multiSelectActions.setAll.map { setAll in { setAll(nil, $0) } })
                }
            } else if let onAction {
                ItemActionButtons(actions: model.actions, selected: model.selectedAction,
                                  recommended: model.item.recommendedAction, reason: model.item.recommendedReason,
                                  isEnabled: !model.isBusy, onChoose: onAction)
            }
        case .divider: Divider()
        case .comment(let id):
            if let comment = model.comments.first(where: { $0.id == id }) {
                // A comment's card and its own buttons are two rows of the
                // stack; kept one row here, the same distance apart.
                VStack(alignment: .leading, spacing: ItemTypography.threadSpacing) { commentView(comment) }
            }
        case .pending(let id):
            if let pending = model.pending.first(where: { $0.id == id }) { pendingView(pending) }
        case .working:
            // The chat's own indicator, flush with the cards above it.
            if let working = model.working { ActivityIndicatorRow(label: working.label, isInset: false) }
        }
    }

    /// Whether the jump-to-bottom button is offered: only after the
    /// initial placement has run (so it can't flash during the opening
    /// scroll), only when the thread overflows its viewport (a short
    /// thread has nowhere to jump; before the first geometry callback
    /// `scrollable` is false, which keeps a freshly opened item quiet),
    /// and only while the reader is away from the bottom.
    public static func showsJumpToBottom(placed: Bool, scrollable: Bool, atBottom: Bool) -> Bool {
        placed && scrollable && !atBottom
    }

    /// Whether the jump-to-top button is offered: the same rule as
    /// `showsJumpToBottom`, for the other end of the thread.
    public static func showsJumpToTop(placed: Bool, scrollable: Bool, atTop: Bool) -> Bool {
        placed && scrollable && !atTop
    }

    /// The one-time placement decision for an item (Bugbot, PR #198): it
    /// is made whether or not we scroll — staying at the top still arms
    /// follow-tail — and a bottom placement also marks the reader as AT
    /// the bottom straight away, so comments that land after the first
    /// `scrollTo` (they arrive on their own stream) re-pin the tail before
    /// the first geometry callback has said anything.
    private func placeInitially(_ proxy: ScrollViewProxy) {
        hasScrolledToInitialBottom = true
        isAtBottom = startsAtBottom
        // `isScrollable` is deliberately NOT reset here. Geometry only
        // re-reports when the (atBottom, scrollable) pair actually changes,
        // so a Mac in-place swap between two overflowing threads would
        // never restore a cleared flag and the jump button would stay
        // hidden for good (Bugbot, round 2). Left alone, a swap onto a
        // thread with different overflow flips it as soon as the new
        // content is measured — a same-pass update, not a visible flash —
        // and a swap between like threads has nothing to correct.
        guard startsAtBottom else { return }
        proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
    }

    /// The follow-tail decision for a thread that just grew (Bugbot, PR
    /// #198, rounds 1–4). Only re-pins when the growth started from a
    /// thread that was already loaded — `oldCount` at or above
    /// `loadedCount` — so the opening refetch of an unread item is never
    /// mistaken for a new reply, whichever SwiftUI update the loaded count
    /// lands in (same update as the rows: old 0 < loaded 8; a later one:
    /// loaded still nil) and even if a stale pre-refetch snapshot replays
    /// afterwards (8→3 shrinks, 3→8 starts below 8). Also requires the
    /// initial placement to have run, the reader at the bottom, and real
    /// growth (a removed comment must not yank the viewport). A
    /// `startsAtBottom` reader is exempt from the load gate: they asked
    /// for the tail, `placeInitially` marked them at-bottom before any
    /// geometry callback, and the rows landing during the load are
    /// exactly what must keep them pinned there.
    public static func shouldFollowTail(loadedCount: Int?, startsAtBottom: Bool, placed: Bool, atBottom: Bool,
                                 oldCount: Int, newCount: Int) -> Bool {
        guard placed, atBottom, newCount > oldCount else { return false }
        if startsAtBottom { return true }
        guard let loadedCount else { return false }
        return oldCount >= loadedCount
    }

    /// What `shouldFollowWorking` is asked about on each change.
    private struct WorkingFollow: Equatable {
        var showing: Bool
        var loaded: Bool
    }

    /// Whether the working indicator appearing re-pins the viewport to the
    /// bottom: for a reader settled there, as a new reply does. An
    /// indicator that arrives with the opening load is part of that load,
    /// and must not drag an unread thread to its end: `wasLoaded` is
    /// whether the thread had loaded BEFORE the indicator appeared.
    public static func shouldFollowWorking(appeared: Bool, startsAtBottom: Bool, placed: Bool, atBottom: Bool,
                                           wasLoaded: Bool) -> Bool {
        appeared && placed && atBottom && (startsAtBottom || wasLoaded)
    }

    /// Whether the action-button row draws: only for an open item that
    /// has actions. The view model already offers none for a closed item;
    /// checking the item here too keeps a stale model from flashing
    /// buttons on an item that has just closed.
    static func showsActions(_ actions: [String], isOpen: Bool) -> Bool {
        isOpen && !actions.isEmpty
    }

    #if os(macOS)
    /// The trailing room the title-bar menu (`MacItemHeaderBar`) takes from
    /// the pane's edge, gap included: its 30 pt circle, the bar's 8 pt
    /// inset and a 6 pt gap.
    static let titleBarMenuWidth: CGFloat = 44

    /// Extra room above the header when the thread runs up under the clear
    /// title bar: with the thread's 16 pt padding the header starts 34 pt
    /// down, about halfway between none and the strip's full 52 pt
    /// (`MacChatHeaderAccessory.height`). The status chip can still reach
    /// the strip's ⋯ menu, so `titleBarMenuReserve` keeps them apart.
    public static let titleBarClearance: CGFloat = 18

    /// How much the header's top row must give up so the menu clears it,
    /// in a pane `paneWidth` wide: the thread is the measure plus its
    /// padding, centred, so only the part of the menu that reaches past
    /// the margin beside it.
    static func titleBarMenuReserve(paneWidth: CGFloat) -> CGFloat {
        let column = min(paneWidth, ItemTypography.measure + 2 * threadPadding)
        let margin = (paneWidth - column) / 2
        return max(0, titleBarMenuWidth - margin - threadPadding)
    }

    /// The `.padding()` round the thread column.
    static let threadPadding: CGFloat = 16
    #endif

    private var statusText: String {
        if item.needsUser { return "Needs you" }
        if item.state == .closed { return "Closed" + (item.resolution.map { " · \(ItemGlyph.label($0))" } ?? "") }
        return item.awaiting == .agent ? "With the agent" : "Open"
    }

    /// "Needs you", "With the agent", "Closed · Done" in a tinted capsule.
    private var statusPill: some View {
        Text(statusText).font(.caption.weight(.semibold))
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background((item.needsUser ? Color.orange : Color.secondary).opacity(0.18), in: Capsule())
    }

    #if os(macOS)
    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: ItemGlyph.symbol(item.kind)).foregroundStyle(ItemGlyph.tint(item.kind))
                // Verbatim: an interpolated number is formatted for the
                // locale, which put a comma in a five-digit number.
                // The number on its own, selectable, so it can be copied.
                HStack(spacing: 0) {
                    Text(verbatim: "#\(item.num)").textSelection(.enabled)
                    Text(verbatim: " · \(ItemGlyph.label(item.kind))")
                }
                .font(.caption).foregroundStyle(.matronSecondary)
                .fixedSize()
                if let owner = model.context.owner { ownerPill(owner) }
                Spacer(minLength: 8)
                statusPill
            }
            .padding(.trailing, fillsTitleBar ? titleBarReserve : 0)
            if hasContextRows(model.context) { contextBlock(model.context) }
            Text(item.title).font(ItemTypography.titleFont).textSelection(.enabled)
        }
    }
    #else
    /// The phone's header: the session that filed the item as a pill
    /// (`ownerPill`), then the title, right under the navigation bar, which
    /// carries the kind, number, status and mission (`navigationSummary`).
    /// Then the links, side by side wherever they fit. Labels are left out here: they sort
    /// items for agents and say little to someone reading the thread.
    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let owner = model.context.owner { ownerPill(owner) }
            Text(item.title).font(ItemTypography.titleFont).textSelection(.enabled)
            if !item.links.isEmpty || showsIntegrationContext {
                ItemHeaderFlow(spacing: 14, lineSpacing: 4) {
                    contextRows(model.context, includesMission: false)
                    linkList
                }
                .font(.caption)
                .foregroundStyle(.matronSecondary)
            }
            if let handover = model.context.handover {
                ItemHandoverCaption(handover: handover)
                    .font(.caption)
                    .foregroundStyle(.matronSecondary)
                    .padding(.leading, contextIconWidth + 6)
            }
        }
    }

    /// The kind, number and status, for the middle of the navigation bar,
    /// and the mission on a small line under them. Only the mission takes
    /// taps: the rest is left to the bar's tap-to-top.
    public var navigationSummary: some View {
        VStack(spacing: 1) {
            HStack(spacing: 6) {
                Image(systemName: ItemGlyph.symbol(item.kind)).foregroundStyle(ItemGlyph.tint(item.kind))
                    .accessibilityLabel(ItemGlyph.label(item.kind))
                Text(verbatim: "#\(item.num)").foregroundStyle(.matronSecondary)
                statusPill
            }
            .font(.footnote)
            .allowsHitTesting(false)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("item.summary")
            if let mission = model.context.mission {
                // Not a `Label`: the bar draws a label as its icon alone.
                let line = HStack(spacing: 4) {
                    Image(systemName: MissionGlyph.symbol()).imageScale(.small)
                    Text(verbatim: mission.label)
                }
                .font(.caption2).foregroundStyle(.matronSecondary)
                if let onOpenMission {
                    Button { onOpenMission(mission.num) } label: { line }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Mission: \(mission.label)")
                        .accessibilityHint("Opens the mission")
                } else {
                    line.allowsHitTesting(false)
                        .accessibilityElement(children: .ignore).accessibilityLabel("Mission: \(mission.label)")
                }
            }
        }
        .lineLimit(1)
    }

    #endif

    /// The context block's icon column — wide enough for the widest glyph
    /// it draws (the owner's two bubbles) at caption size.
    @ScaledMetric(relativeTo: .caption) private var contextIconWidth: CGFloat = 18

    /// Where the item lives: its mission and the
    /// conversation that owns it (filed it) — one caption line each, each
    /// a way there. Answers "which conversation is this connected to?"
    /// without leaving the item.
    /// Whether the header names the integration that filed the item, or
    /// says the user's answer waits for an agent.
    private var showsIntegrationContext: Bool {
        item.integrationSource != nil || (item.pendingOwner && item.state == .open)
    }

    private func contextBlock(_ context: ItemContext) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            contextRows(context)
            if let handover = context.handover {
                ItemHandoverCaption(handover: handover)
                    .padding(.leading, contextIconWidth + 6)
            }
        }
        .font(.caption)
        .foregroundStyle(.matronSecondary)
    }

    /// The mission row, then the owner row, for whichever stack holds them.
    /// The phone draws the mission in the navigation bar instead.
    @ViewBuilder
    private func contextRows(_ context: ItemContext, includesMission: Bool = true) -> some View {
        if includesMission, let mission = context.mission {
            contextRow(mission.label, systemImage: MissionGlyph.symbol(),
                       accessibility: "Mission: \(mission.label)", hint: "Opens the mission",
                       action: onOpenMission.map { open in { open(mission.num) } })
        }
        if let source = item.integrationSource {
            // Who filed it: an outside system, never a box. Nothing to open.
            HStack(spacing: 6) {
                Image(systemName: IntegrationIdentities.symbol).imageScale(.small).frame(width: contextIconWidth)
                Text(verbatim: source.fromLabel).lineLimit(1).truncationMode(.tail)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Filed by the integration \(source.displayName)")
        }
        if item.pendingOwner && item.state == .open {
            HStack(spacing: 6) {
                Image(systemName: "hourglass").imageScale(.small).frame(width: contextIconWidth)
                Text(verbatim: ItemRow.pendingOwnerLabel).lineLimit(1)
            }
            .accessibilityElement(children: .combine)
        }
    }

    /// Whether the context block has a row to draw: the owner is the
    /// header's pill, not a row.
    private func hasContextRows(_ context: ItemContext) -> Bool {
        context.mission != nil || context.handover != nil || showsIntegrationContext
    }

    /// The session that filed the item, as a pill: its coloured session
    /// tag (box letter and session short, as in the chat list) and its
    /// title, in a tinted capsule. It sits with the kind and number on the
    /// Mac and over the title on the phone, so the reader sees who is
    /// asking before the body. A tap opens the conversation, when this
    /// device has it.
    @ViewBuilder
    private func ownerPill(_ owner: ItemContext.OwnerRow) -> some View {
        let tagRun = owner.tag.flatMap { tag in
            SessionTagText.room(letters: tag.roomBoxShorts, names: tag.roomBoxNames,
                                sessionShort: tag.sessionShort, colorScheme: colorScheme)
                ?? SessionTagText.run(boxLetter: tag.boxLetter, boxName: tag.boxName,
                                      sessionShort: tag.sessionShort, colorScheme: colorScheme)
        }
        // One `Text`, so the title truncates and the tag keeps its colours
        // (a `.foregroundStyle` over the whole run would flatten them).
        let text = tagRun.map { $0 + Text(verbatim: " ") + Text(verbatim: owner.title).foregroundStyle(.primary) }
            ?? Text(verbatim: owner.title).foregroundStyle(.primary)
        let pill = HStack(spacing: 5) {
            Image(systemName: "bubble.left.and.bubble.right").imageScale(.small).foregroundStyle(.matronSecondary)
            text.lineLimit(1).truncationMode(.tail)
        }
        .font(.caption.weight(.medium))
        .padding(.horizontal, 8).padding(.vertical, 3)
        .background(Color.secondary.opacity(0.14), in: Capsule())
        .contentShape(Capsule())
        let spoken = "Asked from \(owner.label)"
            + (owner.tag.flatMap {
                SessionTagText.plainLabel(boxName: $0.boxName, sessionShort: $0.sessionShort, roomBoxNames: $0.roomBoxNames)
            }.map { ", \($0)" } ?? "")
        if owner.isOpenable {
            Button { onOpenConversation(owner.id) } label: { pill }
                .buttonStyle(.plain)
                .accessibilityLabel(spoken)
                .accessibilityHint("Opens the conversation")
                .accessibilityIdentifier("item.owner")
        } else {
            pill.accessibilityElement(children: .ignore)
                .accessibilityLabel(spoken + ", not on this device yet")
                .accessibilityIdentifier("item.owner")
        }
    }

    /// One context line: icon and label, truncated to a single line, a
    /// plain button when it has somewhere to go, lighter text when not.
    /// The icon sits in a fixed column so both labels start at the same
    /// edge, whatever their glyphs' widths.
    @ViewBuilder
    private func contextRow(_ text: String, systemImage: String, accessibility: String, hint: String,
                            action: (() -> Void)?) -> some View {
        let label = HStack(spacing: 6) {
            Image(systemName: systemImage).imageScale(.small).frame(width: contextIconWidth)
            Text(verbatim: text).lineLimit(1).truncationMode(.tail)
        }
        .contentShape(Rectangle())
        if let action {
            Button(action: action) { label }
                .buttonStyle(.plain)
                .accessibilityLabel(accessibility)
                .accessibilityHint(hint)
        } else {
            // Nothing to open: no button, so no pointer or hint. The same
            // ink as an openable one: a lighter one was under 2:1.
            label.foregroundStyle(.matronSecondary)
                .accessibilityElement(children: .ignore).accessibilityLabel(accessibility)
        }
    }

    /// The original post — body and item-level attachments — in the same
    /// card as a comment, captioned with who filed it and when, so the
    /// thread reads as one conversation instead of a bare body followed
    /// by carded replies. Tinted like a comment from the
    /// same author.
    private var bodyCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            authorCaption(name: item.filerName, conversation: nil, date: item.createdAt, tapped: false,
                          integration: item.integrationSource != nil)
            segmentedBody(item.body, attachments: item.attachments, selectionID: Self.bodySelectionID(for: item.id))
        }
        .itemCard(mine: item.isMine)
    }

    /// A markdown body at the item reading scale with the thread's leading
    /// — one call for the item body and every comment. On the Mac it is the
    /// chat timeline's selectable NSTextView at `MarkdownAttributed.Style
    /// .item`, so a drag selects across paragraphs, lists and code — and,
    /// through `cardSelection`, across cards — built only
    /// once the card nears the screen (`defersTextView`).
    /// MarkdownUI's per-block `Text`s (`Theme.matronItem`) stay on iOS,
    /// where selection is a long-press affair and cannot span blocks either
    /// way.
    @ViewBuilder
    private func itemBody(_ markdown: String, selectionID: String) -> some View {
        #if os(macOS)
        SelectableMessageText(markdown, itemID: selectionID, style: .item, defersTextView: true)
        #else
        MarkdownText(markdown, theme: .matronItem, lineSpacing: ItemTypography.lineSpacing)
        #endif
    }

    /// A body with its inline attachments (`![caption](attachment:ref)`,
    /// shared spec "inline images") drawn in place: each text segment
    /// through `itemBody`, each placed attachment through the same view a
    /// trailing one gets (image with its size and tap-to-full-screen, or
    /// the file row), and the attachments no ref placed after it all, as
    /// before. A body with no refs is one text segment — unchanged.
    /// `showsTrailing` is off for a status note, which never drew its
    /// attachments.
    @ViewBuilder
    private func segmentedBody(_ markdown: String, attachments list: [TrackerAttachment], selectionID: String,
                               showsTrailing: Bool = true) -> some View {
        #if DEBUG
        let _ = ItemDetailViewProbe.bodySplits += 1
        #endif
        let split = splitInlineAttachments(body: markdown, attachments: list)
        ForEach(Self.bodyParts(split, selectionID: selectionID)) { part in
            switch part.content {
            case .text(let text): itemBody(text, selectionID: part.id)
            case .attachment(let a): attachmentView(a)
            }
        }
        if showsTrailing { attachments(split.trailing) }
    }

    /// One drawn piece of a segmented body. A text part's id is its
    /// selection id (`segmentSelectionID`); an attachment's is its blob,
    /// which the splitter places at most once per body.
    struct BodyPart: Identifiable {
        let id: String
        let content: InlineSegment
    }

    static func bodyParts(_ split: InlineAttachmentSplit, selectionID: String) -> [BodyPart] {
        var textIndex = 0
        return split.segments.map { segment in
            switch segment {
            case .text:
                defer { textIndex += 1 }
                return BodyPart(id: segmentSelectionID(selectionID, textIndex: textIndex), content: segment)
            case .attachment(let a):
                return BodyPart(id: "attachment:" + a.blobRef, content: segment)
            }
        }
    }

    /// The selection id of a card's `textIndex`th text segment. The first
    /// keeps the card's own id, so a body without inline attachments
    /// selects and copies exactly as before; the rest are suffixed.
    public static func segmentSelectionID(_ cardID: String, textIndex: Int) -> String {
        textIndex == 0 ? cardID : cardID + segmentSeparator + String(textIndex)
    }

    public static let segmentSeparator = "#seg"

    /// The card a selection id belongs to — `segmentSelectionID` undone.
    public static func cardID(ofSelectionID id: String) -> String {
        guard let range = id.range(of: segmentSeparator, options: .backwards),
              id[range.upperBound...].allSatisfy(\.isNumber), Int(id[range.upperBound...]) != nil else { return id }
        return String(id[..<range.lowerBound])
    }

    /// Every selection id a card contributes, in reading order: its own id,
    /// then one per further text segment.
    public static func selectionIDs(cardID: String, body: String, attachments: [TrackerAttachment]) -> [String] {
        let texts = splitInlineAttachments(body: body, attachments: attachments).textSegmentCount
        return [cardID] + (1..<max(texts, 1)).map { segmentSelectionID(cardID, textIndex: $0) }
    }

    /// The selection id of the body card. Prefixed so it can never collide
    /// with a comment id — both are journal ids, and the selection
    /// controller keys its targets by id.
    public static func bodySelectionID(for itemID: String) -> String { "body:" + itemID }

    /// Row order for the cross-card selection: the body card first (when
    /// it renders at all — a body or attachments), then every comment
    /// that renders a card — every non-status comment, plus a status row
    /// that carries a closing/reopening note. A card with no text (a voice note, a
    /// file) has no text view to highlight, but it is still a row a drag
    /// passes THROUGH, and the transcript stands in a marker for it — the
    /// chat timeline's rule for an uncaptioned image (reviewer, PR #232).
    /// `cardIDs` answers one card's ids (`selectionIDs`); a host that keeps
    /// them per card passes its own. `showsBody` is false when the thread
    /// leaves the body card out (`drawsBody`).
    public static func selectionOrder(
        item: TrackerItem, comments: [TrackerComment], showsBody: Bool = true,
        cardIDs: (_ cardID: String, _ body: String, _ attachments: [TrackerAttachment]) -> [String] = selectionIDs
    ) -> [String] {
        var ids: [String] = []
        if showsBody, !item.body.isEmpty || !item.attachments.isEmpty {
            ids += cardIDs(bodySelectionID(for: item.id), item.body, item.attachments)
        }
        for c in comments where c.kind != .status || !c.body.isEmpty {
            ids += cardIDs(c.id, c.body, c.attachments)
        }
        return ids
    }

    /// "You · 5 min ago" / "Agent · 3 Sept" above a card's body. A reply
    /// that was an action-button tap leads with a small tap glyph.
    /// A comment's caption: an agent's is headed with the box that wrote it
    /// and, when the journal names it, the conversation — so a thread
    /// several sessions post in says which one wrote what. The conversation
    /// opens on a tap when this device has it (`Model.openableConvoIDs`;
    /// otherwise it is plain text, a step lighter) and is the part that
    /// truncates in a narrow card; the name and the time always show.
    private func authorCaption(_ comment: TrackerComment, tapped: Bool = false) -> some View {
        authorCaption(name: comment.authorName, conversation: comment.authorConversation, date: comment.createdAt, tapped: tapped,
                      integration: comment.integrationSource != nil)
    }

    /// `integration`: an integration wrote it, so its name carries the plug
    /// mark — it is neither the user nor one of their boxes.
    private func authorCaption(name: String, conversation: (id: String, title: String)?, date: Date,
                               tapped: Bool, integration: Bool = false) -> some View {
        HStack(spacing: 4) {
            if tapped {
                Image(systemName: "hand.tap")
                    .font(ItemTypography.captionDetailFont)
                    .foregroundStyle(.matronSecondary)
                    .accessibilityLabel("Tapped")
            }
            if integration {
                Image(systemName: IntegrationIdentities.symbol)
                    .font(ItemTypography.captionDetailFont)
                    .foregroundStyle(.matronSecondary)
                    .accessibilityLabel("Integration")
            }
            Text(verbatim: name).font(ItemTypography.captionFont.weight(.semibold)).lineLimit(1).layoutPriority(2)
            if let conversation {
                let title = Text(verbatim: "· \(conversation.title)").font(ItemTypography.captionDetailFont)
                    .lineLimit(1).truncationMode(.tail)
                if model.openableConvoIDs.contains(conversation.id) {
                    Button { onOpenConversation(conversation.id) } label: {
                        title.foregroundStyle(.matronSecondary).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Conversation: \(conversation.title)")
                    .accessibilityHint("Opens the conversation")
                } else {
                    title.foregroundStyle(.matronSecondary)
                        .accessibilityLabel("Conversation: \(conversation.title), not on this device yet")
                }
            }
            Text("· \(relativeDate(date))").font(ItemTypography.captionDetailFont).foregroundStyle(.matronSecondary)
                .lineLimit(1).layoutPriority(1)
        }
    }

    private var meta: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !item.labels.isEmpty {
                HStack(spacing: 6) {
                    ForEach(item.labels, id: \.self) { l in
                        Text(l).font(.caption2).padding(.horizontal, 6).padding(.vertical, 2).background(Color.secondary.opacity(0.15), in: Capsule())
                    }
                }
            }
            linkList
        }
    }

    /// The item's links, one tappable caption line each.
    private var linkList: some View {
        ForEach(item.links, id: \.url) { link in
            Button { if let u = URL(string: link.url) { onOpenLink(u) } } label: {
                Label(link.title ?? link.url, systemImage: "link").font(.caption).lineLimit(1)
            }.buttonStyle(.plain).foregroundStyle(Color.accentColor)
        }
    }

    /// The spawn consent card for a consent item, between the
    /// meta row and the body so the answer sits near the top of the thread.
    /// The full `AgentSpawnRequestCard` when the card's own event is in the
    /// local store — its task is then byte-for-byte what the timeline card
    /// shows. Without it there is nothing to approve: the id in the item's
    /// link is agent-written and could name an ask the user has never seen,
    /// so the placeholder says the card has not arrived and offers no
    /// buttons; the view model re-derives the moment it syncs. Once the
    /// card is drawn the body card is left out (`drawsBody`): it repeats
    /// the same request as text.
    /// The placeholder's sentence while the spawn card has not synced.
    /// When the item carries its own Approve and Decline, those answer it
    /// exactly as the card would, and it says so.
    static func spawnCardMissingText(answersBelow: Bool) -> String {
        "The request card hasn't reached this device yet. " + (answersBelow
            ? "Approve or Decline below answers it as the card would."
            : "It can be approved once it arrives, or from the conversation it was asked in.")
    }

    @ViewBuilder
    private func spawnConsentCard(_ consent: ItemSpawnConsent) -> some View {
        if let request = consent.request {
            AgentSpawnRequestCard(request: request, state: consent.state,
                                  onApprove: { onAnswerSpawn?(true) }, onDeny: { onAnswerSpawn?(false) },
                                  onOpen: onOpenRoom)
        } else {
            VStack(alignment: .leading, spacing: 10) {
                Label {
                    Text("Agent spawn request").font(.callout.weight(.semibold))
                } icon: {
                    Image(systemName: "sparkles.rectangle.stack").foregroundStyle(.tint)
                }
                let answersBelow = onAction != nil && Self.showsActions(model.actions, isOpen: model.item.state == .open)
                Text(Self.spawnCardMissingText(answersBelow: answersBelow))
                    .font(.subheadline)
                    .foregroundStyle(.matronSecondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
            .background(
                RoundedRectangle(cornerRadius: 12)
                    .fill(Color.matronBubbleBot)
                    .shadow(color: .matronBubbleShadow, radius: 2, y: 1)
            )
        }
    }

    /// Renders a list of attachments using the shared chat-timeline
    /// primitives (`AttachmentImage` / `AttachmentFile`) so items match the
    /// conversation surface. Audio gets a bespoke waveform + transcript
    /// treatment per the tracker spec — neither shared primitive covers
    /// audio playback yet.
    @ViewBuilder
    private func attachments(_ list: [TrackerAttachment]) -> some View {
        ForEach(list, id: \.blobRef) { a in
            attachmentView(a)
        }
    }

    /// One attachment, placed inline or trailing.
    @ViewBuilder
    private func attachmentView(_ a: TrackerAttachment) -> some View {
        if a.isImage {
            ThreadImage(attachment: a, image: image, animation: animation, expired: expired, onTap: { onOpenAttachment(a) })
        } else if a.isAudio {
            VStack(alignment: .leading, spacing: 4) {
                Button { onOpenAttachment(a) } label: { Label("Voice note", systemImage: "waveform") }.buttonStyle(.plain)
                if let transcript = a.transcript, !transcript.isEmpty {
                    Text(transcript).font(.system(size: bodySize)).lineSpacing(ItemTypography.lineSpacing).foregroundStyle(.matronSecondary)
                } else if a.transcriptionFailed {
                    Text("Couldn’t transcribe — tap to listen").font(.subheadline).foregroundStyle(.matronSecondary).italic()
                } else {
                    Text("Transcribing…").font(.subheadline).foregroundStyle(.matronSecondary).italic()
                }
            }
        } else {
            AttachmentFile(filename: a.name, sizeBytes: a.size, contentType: a.mime,
                           poster: attachmentActions.poster?(a), onTap: { onOpenAttachment(a) },
                           onDownload: attachmentActions.download.map { download in { download(a) } },
                           dragItem: attachmentActions.drag.map { drag in { drag(a) } })
        }
    }

    @ViewBuilder
    private func commentView(_ c: TrackerComment) -> some View {
        #if DEBUG
        let _ = ItemDetailViewProbe.commentRowBuilds += 1
        #endif
        if c.kind == .status {
            // The note an agent or the user leaves when closing or
            // reopening (item_close's `comment`) is a real message, often
            // with links (`matron://item/N`, a PR): it renders as an
            // ordinary card at body size, through the same markdown path as
            // any comment, so its links are tappable. Only the transition
            // itself stays a small centred caption.
            VStack(alignment: .leading, spacing: Self.statusNoteSpacing) {
                if let line = Self.statusLine(c) { statusLineText(line) }
                if !c.body.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        authorCaption(c)
                        segmentedBody(c.body, attachments: c.attachments, selectionID: c.id, showsTrailing: false)
                    }
                    .itemCard(mine: c.isMine)
                }
            }
        } else {
            let delivery = c.author == .user ? model.queuedReplies[c.id] : nil
            VStack(alignment: .leading, spacing: 6) {
                authorCaption(c, tapped: c.action != nil || !c.selected.isEmpty)
                segmentedBody(c.threadBody, attachments: c.attachments, selectionID: c.id)
                if let delivery { deliveryLine(delivery, for: c) }
            }
            .itemCard(mine: c.isMine)
            // Not yet with the agent: drawn like an outbox row, so it never
            // reads as delivered at a glance.
            .opacity(delivery == nil ? 1 : 0.85)
            // A follow-up question's own buttons (comment action buttons,
            // contract 2026-10-04), under the card that asks — the item's
            // row of buttons, one level down.
            commentActions(c)
        }
    }

    /// The line under a reply the agent hasn't got yet, with its buttons.
    private func deliveryLine(_ delivery: QueuedReplyState, for c: TrackerComment) -> some View {
        // Text only: the reply box can't take back an already-uploaded
        // attachment, and resending half a reply would read as the whole
        // of it.
        let textOnly = c.attachments.isEmpty && !c.body.isEmpty
        let isEditing = model.editingQueuedReplyID == c.id
        return ItemReplyDeliveryLine(state: delivery, onSendNow: replyDelivery.sendQueuedNow.map { send in { send(c.id) } },
                              onCancel: replyDelivery.cancelQueued.map { cancel in { cancel(c.id) } },
                              onEditAndResend: textOnly
                                  ? replyDelivery.editAndResend.map { resend in { resend(c.id) } } : nil,
                              // One edit at a time: the reply box holds one.
                              onEdit: textOnly && model.editableQueuedReplies.contains(c.id) && model.editingQueuedReplyID == nil
                                  ? replyDelivery.editQueued.map { edit in { edit(c.id) } } : nil,
                              isEditing: isEditing,
                              onCancelEdit: isEditing ? replyDelivery.cancelQueuedEdit : nil)
    }

    /// A follow-up question's own buttons, under the card that asks.
    @ViewBuilder
    private func commentActions(_ c: TrackerComment) -> some View {
        let offered = c.offeredActions(itemIsOpen: item.state == .open)
        if c.multiSelect {
            if let state = model.commentMultiSelects[c.id], !offered.isEmpty,
               let toggle = multiSelectActions.toggle, let send = multiSelectActions.send {
                ItemMultiSelectList(state: state, isEnabled: !model.isBusy, identifierPrefix: "comment-multi-\(c.id)",
                                    onToggle: { toggle(c.id, $0) }, onSend: { send(c.id) },
                                    onSetAll: multiSelectActions.setAll.map { setAll in { setAll(c.id, $0) } })
            }
        } else if let onCommentAction, !offered.isEmpty {
            ItemActionButtons(actions: offered, selected: model.selectedCommentActions[c.id],
                              recommended: c.recommendedAction, reason: c.recommendedReason, isEnabled: !model.isBusy,
                              identifierPrefix: "comment-action-\(c.id)", onChoose: { label in onCommentAction(c.id, label) })
        }
    }

    /// Whether a comment draws its own buttons under its card.
    public static func offersCommentActions(_ c: TrackerComment, in model: Model, answers: Bool) -> Bool {
        answers && !c.offeredActions(itemIsOpen: model.item.state == .open).isEmpty
    }

    private func relativeDate(_ date: Date) -> String { Self.relativeDate(date, now: now) }

    /// How far ahead of this device's clock a date may be and still read
    /// "now".
    static let clockSkewAllowance: TimeInterval = 5 * 60

    /// When a host that draws the thread itself should next redraw its
    /// captions: a minute after `now`, or sooner, when a caption that says
    /// "now" turns into "1 min ago".
    public static func nextCaptionRefresh(dates: [Date], now: Date) -> Date {
        let minute = now.addingTimeInterval(60)
        let turning = dates.lazy.map { $0.addingTimeInterval(60) }.filter { $0 > now && $0 < minute }
        return turning.min() ?? minute
    }

    /// The dates the thread's captions show: the item's and each comment's.
    public var captionDates: [Date] { [item.createdAt] + model.comments.map(\.createdAt) }

    /// Relative caption for a comment's timestamp ("5 min ago"), computed
    /// against `now` (not the ambient clock) so snapshot tests are
    /// deterministic. Under a minute it is "now", never a count of seconds;
    /// a date a few minutes ahead of `now`, from another device's clock, is
    /// "now" too, but one further ahead says so. Falls back to an absolute
    /// short date once the comment is more than 7 days older than `now` —
    /// "3 mo. ago" reads worse than an actual date once relative units stop
    /// being useful at that range.
    public static func relativeDate(_ date: Date, now: Date) -> String {
        let age = now.timeIntervalSince(date)
        if age < 60, age > -clockSkewAllowance { return "now" }
        let sevenDays: TimeInterval = 7 * 24 * 60 * 60
        if now.timeIntervalSince(date) > sevenDays {
            return date.formatted(date: .abbreviated, time: .omitted)
        }
        return RelativeDates.abbreviated.localizedString(for: date, relativeTo: now)
    }

    /// Derives the centred status line from `statusTo` (never the raw body,
    /// per the tracker spec — the raw body only renders as a secondary line
    /// beneath when non-empty, handled by the caller).
    ///
    /// Fix wave, item I: this used to say "reopened" for ANY status row
    /// whose `to.state` wasn't `.closed` — including a pure awaiting-only
    /// change (e.g. the agent handing an open item back to the user),
    /// which was never a reopen at all. "Reopened" now only fires on an
    /// actual closed→open transition; other non-closing changes describe
    /// the awaiting change instead, and a status row that changed neither
    /// (state nor awaiting) renders no line — `nil`, not empty-string, so
    /// the caller can skip the row instead of showing a blank line above
    /// a body it already renders separately.
    public static func statusLine(_ c: TrackerComment) -> String? {
        // Another person's close or reopen is named as theirs.
        let who = c.integrationSource?.displayName ?? c.personAttribution ?? (c.author == .user ? "You" : "Agent")
        guard let to = c.statusTo else { return "\(who) updated the item" }
        if to.state == .closed {
            return "\(who) closed this" + (to.resolution.map { " as \(ItemGlyph.label($0).lowercased())" } ?? "")
        }
        if c.statusFrom?.state == .closed, to.state == .open {
            return "\(who) reopened this"
        }
        if let toAwaiting = to.awaiting, toAwaiting != c.statusFrom?.awaiting {
            return toAwaiting == .agent ? "Now with the agent" : "Needs you"
        }
        return nil
    }

    private func statusLineText(_ line: String) -> some View {
        Text(line).font(.caption).foregroundStyle(.matronSecondary).frame(maxWidth: .infinity)
    }

    /// The gap between a status row's line and the note under it.
    public static let statusNoteSpacing: CGFloat = 8

    /// A comment queued locally (offline outbox / in-flight send) that
    /// hasn't landed in `comments` yet. Reuses `SendStateIndicator` so the
    /// caption matches the chat timeline's own queued/failed treatment
    /// instead of forking a bespoke label.
    private func pendingView(_ p: PendingComment) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("You").font(ItemTypography.captionFont.weight(.semibold))
            if !p.body.isEmpty { Text(p.body).font(.system(size: bodySize)).lineSpacing(ItemTypography.lineSpacing) }
            if p.attachmentCount > 0 { Label(Self.pendingAttachmentsLine(p), systemImage: "paperclip").font(.caption).lineLimit(6) }
            // Why it hasn't sent, in words: the glyph alone said only
            // "Failed", and a refused reply looked like one still trying.
            if let reason = p.lastError, !p.isWaiting {
                Text(reason).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                SendStateIndicator(state: pendingState(p), onRetry: replyDelivery.sendPendingNow)
                Spacer(minLength: 0)
                // Waiting out a retry backoff (or failed): Send now tries it
                // at once, Cancel withdraws it. A first attempt still in
                // flight has nothing to hurry and may already have landed,
                // unless its files are still uploading: nothing is posted
                // until they are, and a large upload can take a while.
                if Self.offersPendingControls(p) {
                    if let cancel = replyDelivery.cancelPending {
                        Button("Cancel") { cancel(p.id) }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .accessibilityHint(p.attachmentCount > 0
                                ? "Withdraws this reply if it hasn't reached the journal yet. Its text goes back in the reply box; its attachments are discarded"
                                : "Withdraws this reply if it hasn't reached the journal yet. Its text goes back in the reply box")
                    }
                    if let sendNow = replyDelivery.sendPendingNow {
                        Button("Send now", action: sendNow)
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                    }
                }
            }
        }
        .itemCard(mine: true)
        .opacity(0.85)
    }

    /// "3 attachments", or once a reply has failed, which ones:
    /// "3 attachments: a.csv, b.csv, c.csv".
    static func pendingAttachmentsLine(_ p: PendingComment) -> String {
        let count = "\(p.attachmentCount) attachment\(p.attachmentCount == 1 ? "" : "s")"
        let names = p.attachmentNames.filter { !$0.isEmpty }
        guard p.lastError != nil, !names.isEmpty else { return count }
        return count + ": " + names.joined(separator: ", ")
    }

    /// Maps outbox progress to the shared glyph: a fresh comment that
    /// hasn't attempted a send yet reads as "Sending…"; once at least one
    /// attempt has been made without an error it's genuinely waiting on
    /// connectivity ("Queued"); any recorded error wins and shows the
    /// retry affordance regardless of attempt count. A reply that is still
    /// being delivered (`isWaiting`) is never shown as failed: an attempt
    /// that didn't get through leaves it waiting.
    private func pendingState(_ p: PendingComment) -> SendStateGlyph { Self.pendingState(p) }

    /// Whether a pending reply shows Cancel and Send now.
    static func offersPendingControls(_ p: PendingComment) -> Bool {
        pendingState(p) != .sending || p.holdsFiles
    }

    static func pendingState(_ p: PendingComment) -> SendStateGlyph {
        if p.isWaiting { return p.attempts > 0 ? .queued : .sending }
        if let lastError = p.lastError { return .failed(reason: lastError) }
        if p.attempts > 0 { return .queued }
        return .sending
    }
}

#if os(macOS)
extension ItemDetailView {
    /// The pasteboard text for a finished cross-card selection — the chat
    /// timeline's own "[date] Name: text" shape (`TranscriptFormatter`),
    /// one entry per selected card in row order. The selected text comes
    /// first; each attachment follows on its own line as a marker
    /// (`attachmentMarker`), so a voice-note reply copies its transcript
    /// rather than vanishing. A card whose text view exists but has
    /// nothing selected (the pointer sat in the gap above it) and an id
    /// that no longer names a card contribute nothing. The reader is
    /// "Me", as in the timeline; the agent is its box's name, else "Agent", as in the captions.
    public static func transcript(item: TrackerItem, comments: [TrackerComment], spans: [SelectedSpan],
                           locale: Locale = .current, timeZone: TimeZone = .current) -> SelectionTranscript {
        // A card with inline attachments has one text view per text
        // segment (`segmentSelectionID`); its spans arrive together, in
        // row order, and copy as one entry.
        var groups: [(cardID: String, texts: [String?])] = []
        for span in spans {
            let card = cardID(ofSelectionID: span.id)
            if let last = groups.last, last.cardID == card {
                groups[groups.count - 1].texts.append(span.text)
            } else {
                groups.append((card, [span.text]))
            }
        }
        var entries: [TranscriptEntry] = []
        for group in groups {
            let mine: Bool
            let date: Date
            let attachments: [TrackerAttachment]
            // An agent's comment is named by its box, and another person's
            // writing by them, as its caption is.
            var agentName = "Agent"
            if group.cardID == bodySelectionID(for: item.id) {
                mine = item.isMine
                agentName = item.filerName
                date = item.createdAt
                attachments = item.attachments
            } else if let comment = comments.first(where: { $0.id == group.cardID }) {
                mine = comment.isMine
                agentName = comment.authorName
                date = comment.createdAt
                attachments = comment.attachments
            } else {
                continue
            }
            // `""` means a text view exists and none of it is selected —
            // skip the whole card, markers included, as the timeline does
            // for an image whose caption view has an empty selection.
            let viewed = group.texts.compactMap { $0 }
            if !viewed.isEmpty, viewed.allSatisfy(\.isEmpty) { continue }
            var lines = viewed.filter { !$0.isEmpty }
            lines += attachments.map(attachmentMarker)
            guard !lines.isEmpty else { continue }
            entries.append(TranscriptEntry(timestamp: date, name: mine ? "Me" : agentName,
                                           text: lines.joined(separator: "\n")))
        }
        return SelectionTranscript(text: TranscriptFormatter.format(entries, locale: locale, timeZone: timeZone),
                                   messageCount: entries.count)
    }

    /// What an attachment contributes to a copied transcript: a voice
    /// note carries its transcript (the words are what the reader wants),
    /// an image the timeline's `[Photo]`, anything else `[File: name]`.
    static func attachmentMarker(_ attachment: TrackerAttachment) -> String {
        if attachment.isAudio {
            if let transcript = attachment.transcript, !transcript.isEmpty { return "[Voice note] " + transcript }
            return "[Voice note]"
        }
        if attachment.isImage { return "[Photo]" }
        return "[File: \(attachment.name)]"
    }

    /// Row order as the controller wants it, recomputed from the model.
    fileprivate var selectionOrder: [String] { Self.selectionOrder(item: item, comments: model.comments, showsBody: Self.drawsBody(model)) }

    /// Installs the spans → transcript bridge for `model` — the value the
    /// `onChange` that calls this just received, captured by value:
    /// comments are immutable once posted and the provider is re-installed
    /// whenever the model changes, so what a finished selection copies is
    /// what the cards showed when it finished.
    fileprivate func installTranscriptProvider(for model: Model) {
        cardSelection.transcriptProvider = { [weak cardSelection] in
            guard let cardSelection else { return SelectionTranscript(text: "", messageCount: 0) }
            return Self.transcript(item: model.item, comments: model.comments, spans: cardSelection.selectedSpans())
        }
    }
}
#endif

extension View {
    /// See the call site in `ItemDetailView.body`.
    func threadScrollFrame() -> some View {
        ThreadScrollFrame { self }
    }
}

/// Answers every size question about the thread's scroll view itself and
/// lays the scroll view out only at the size it is finally given. A
/// `.frame(min…ideal…max)` was not enough: a flexible frame clamps a
/// below-minimum probe UP to its minimum and still asks its child, so a
/// split view's minimum-size probe measured every card of the thread a
/// second time at the minimum width — on a 99-comment thread, a full
/// TextKit layout of every card, every open. A scroll view
/// fills whatever it is offered, so the answer never needs the content:
/// the proposal on an axis that has one (raised to a small minimum), the
/// ideal on an axis that doesn't.
struct ThreadScrollFrame: Layout {
    static let minimum = CGSize(width: 240, height: 120)
    /// The ideal when a container asks without proposing — any fixed value:
    /// the thread scrolls, so its real height is whatever it is given.
    static let ideal = CGSize(width: ItemTypography.measure, height: 400)

    static func size(for proposal: ProposedViewSize) -> CGSize {
        CGSize(width: max(proposal.width ?? ideal.width, minimum.width),
               height: max(proposal.height ?? ideal.height, minimum.height))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        Self.size(for: proposal)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for subview in subviews { subview.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size)) }
    }

    // No alignment guides of its own. The default implementation answers by
    // placing the content at the probe's size — a full trial layout of the
    // thread at the split view's minimum width, every open.
    func explicitAlignment(of guide: HorizontalAlignment, in bounds: CGRect, proposal: ProposedViewSize,
                           subviews: Subviews, cache: inout ()) -> CGFloat? { nil }

    func explicitAlignment(of guide: VerticalAlignment, in bounds: CGRect, proposal: ProposedViewSize,
                           subviews: Subviews, cache: inout ()) -> CGFloat? { nil }
}

private extension View {
    /// The Mac cross-card selection plumbing on the thread's scroll view:
    /// the controller in the environment for every
    /// `SelectableMessageText` under it, the row order kept in step with
    /// the model, the transcript provider re-installed as comments land,
    /// and the selection dropped on the way out so its clear-monitor does
    /// not outlive the thread. No-op on iOS.
    @ViewBuilder
    func cardSelection(_ detail: ItemDetailView) -> some View {
        #if os(macOS)
        self
            .environment(detail.cardSelection)
            .onChange(of: detail.selectionOrder, initial: true) { _, order in
                detail.cardSelection.orderedIDs = order
            }
            .onChange(of: detail.model, initial: true) { _, model in
                detail.installTranscriptProvider(for: model)
            }
            .onDisappear { detail.cardSelection.clear() }
        #else
        self
        #endif
    }

    /// The thread's card chrome — the chat bubble surfaces on a rounded
    /// rectangle with the bubble shadow — shared by the body card, the
    /// comment cards and the pending rows so they read as one thread.
    func itemCard(mine: Bool) -> some View {
        self
            .padding(ItemTypography.cardPadding)
            .background(mine ? Color.matronBubbleMe : Color.matronBubbleBot, in: RoundedRectangle(cornerRadius: 10))
            .shadow(color: .matronBubbleShadow, radius: 2, y: 1)
    }

    /// Reports whether a `ScrollView`'s bottom is currently visible, via
    /// `onScrollGeometryChange`.
    func onItemThreadGeometryChange(action: @escaping (ItemThreadGeometry) -> Void) -> some View {
        onScrollGeometryChange(for: ItemThreadGeometry.self) { geometry in
            ItemThreadGeometry(
                atBottom: geometry.contentOffset.y + geometry.containerSize.height >= geometry.contentSize.height - 8,
                scrollable: geometry.contentSize.height > geometry.containerSize.height + 8
            )
        } action: { _, geometry in
            action(geometry)
        }
    }
}

/// One row of an item thread: `ItemDetailView.rows(for:offersActions:)`
/// lists them and `ItemDetailView.rowView(_:)` draws one. A comment and a
/// pending reply are named by id, so a row keeps its identity as the
/// thread grows round it.
public enum ItemThreadRow: Hashable, Identifiable, Sendable {
    case header
    case meta
    case consent
    case body
    /// The secret request card: Enter secret, or open the form in the browser.
    case secret
    case actions
    case divider
    case comment(String)
    case pending(String)
    /// The indicator at the foot of the thread while the agent is busy.
    case working

    public var id: String {
        switch self {
        case .header: return "header"
        case .meta: return "meta"
        case .consent: return "consent"
        case .body: return "body"
        case .secret: return "secret"
        case .actions: return "actions"
        case .divider: return "divider"
        case .comment(let id): return "comment:" + id
        case .pending(let id): return "pending:" + id
        case .working: return "working"
        }
    }
}

/// The two facts `ItemDetailView` needs from the thread's scroll geometry.
struct ItemThreadGeometry: Equatable {
    var atBottom: Bool
    var scrollable: Bool
}

extension EnvironmentValues {
    /// Set by a host with no header of its own over the thread — the Mac
    /// Decisions page. The thread then starts at the top of the window,
    /// under its clear title bar, and `ItemDetailView` leaves out its
    /// pinned ⋯ row: the host draws `ItemResolveControl` in the title bar.
    /// Mac only; iOS puts the control in the navigation bar.
    @Entry public var itemDetailFillsTitleBar = false
}

private extension View {
    /// See `EnvironmentValues.itemDetailFillsTitleBar`. The title bar over
    /// it is clear on every page (`MacChatHeaderAccessory.installed`).
    @ViewBuilder
    func fillingTitleBar(_ fills: Bool) -> some View {
        if fills { ignoresSafeArea(.container, edges: .top) } else { self }
    }
}

/// An item reply's draft as accessors, not a `Binding`.
/// `Binding(get:set:)` calls its getter as it is made, so a host that builds
/// one in its body re-runs that body — and the whole thread under it — on
/// every keystroke. Hosts hand these closures over instead; `ReplyComposer`
/// makes the binding inside its own small body.
public struct ItemReplyDraft {
    let get: () -> String
    let set: (String) -> Void

    public init(get: @escaping () -> String, set: @escaping (String) -> Void) {
        self.get = get; self.set = set
    }

    /// Wraps an existing binding (previews, tests). Reads it only when the
    /// composer does.
    public init(_ binding: Binding<String>) {
        self.init(get: { binding.wrappedValue }, set: { binding.wrappedValue = $0 })
    }
}

/// `ItemCommentComposer` behind the draft's binding: the one body that
/// re-runs as the reader types.
private struct ReplyComposer: View {
    let draft: ItemReplyDraft
    let attachments: [StagedAttachment]
    let isBusy: Bool
    let onSubmit: () -> Void
    let onAttach: () -> Void
    let onVoiceNote: () -> Void
    let onRemoveAttachment: (UUID) -> Void

    var body: some View {
        ItemCommentComposer(draft: Binding(get: draft.get, set: draft.set), attachments: attachments, isBusy: isBusy,
                            onSubmit: onSubmit, onAttach: onAttach, onVoiceNote: onVoiceNote,
                            onRemoveAttachment: onRemoveAttachment)
    }
}

/// One image attachment in a thread. The host's image is read here, in this
/// view's own body, so an image arriving re-runs this view and not the card
/// it sits in. `ItemDetailImageIsolationTests`.
private struct ThreadImage: View {
    let attachment: TrackerAttachment
    let image: (TrackerAttachment) -> Image?
    let animation: (TrackerAttachment) -> AnimatedImageSource?
    let expired: (TrackerAttachment) -> Bool
    let onTap: () -> Void

    var body: some View {
        #if DEBUG
        let _ = ItemDetailViewProbe.imageBuilds += 1
        #endif
        let size = ByteCountFormatter.string(fromByteCount: attachment.size, countStyle: .file)
        AttachmentImage(image: image(attachment), animation: animation(attachment),
                        filename: attachment.name,
                        // A kept preview: the picture shows, small; say why
                        // opening it shows no more.
                        meta: attachment.hasKeptPreview && !expired(attachment) ? "\(size) · original deleted" : size,
                        pixelSize: attachment.pixelSize, isExpired: expired(attachment), onTap: onTap)
    }
}

#if DEBUG
/// Test seam: counts comment rows built by `ItemDetailView`'s
/// body. Typing in the reply must build none — the thread does not depend on
/// the draft. Main-thread only.
public enum ItemDetailViewProbe {
    nonisolated(unsafe) public static var commentRowBuilds = 0
    /// Card bodies split into their text and attachment parts, and image
    /// views built. An image arriving must split no body and build one
    /// image view: its own.
    nonisolated(unsafe) public static var bodySplits = 0
    nonisolated(unsafe) public static var imageBuilds = 0
}
#endif

/// The pending handover offer below the owner row: "Offered to <target> ·
/// waiting for …". It wraps rather than truncating, so the waiting state
/// stays readable in a narrow pane, and it goes away by itself when the
/// offer lapses while the detail stays open.
struct ItemHandoverCaption: View {
    let handover: ItemHandover
    @State private var now = Date()

    var body: some View {
        Group {
            if let caption = handover.caption(at: now) {
                Text(verbatim: caption).fixedSize(horizontal: false, vertical: true)
            }
        }
        .task(id: handover) {
            now = Date()
            // Wake in steps of at most a day, so a far-off expiry cannot
            // overflow the sleep; a millisecond late so `now` is past it.
            while !Task.isCancelled, now < handover.expiresAt {
                let wait = min(handover.expiresAt.timeIntervalSince(now), 86_400) + 0.001
                try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                now = Date()
            }
        }
    }
}

#if os(iOS)
/// The phone header's caption rows, left to right in order, each as wide
/// as its text and starting a new line when the next one does not fit. A
/// row wider than the whole line gets the line and truncates.
struct ItemHeaderFlow: Layout {
    var spacing: CGFloat
    var lineSpacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        let frames = Self.frames(for: subviews.map { $0.sizeThatFits(.unspecified) }, width: width,
                                 spacing: spacing, lineSpacing: lineSpacing)
        let used = frames.map(\.maxX).max() ?? 0
        return CGSize(width: width.isFinite ? width : used, height: frames.map(\.maxY).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let frames = Self.frames(for: subviews.map { $0.sizeThatFits(.unspecified) }, width: bounds.width,
                                 spacing: spacing, lineSpacing: lineSpacing)
        for (subview, frame) in zip(subviews, frames) {
            subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                          proposal: ProposedViewSize(frame.size))
        }
    }

    /// Where each row goes, from the rows' ideal sizes: in order, a line
    /// at a time, each capped at the line's width.
    static func frames(for sizes: [CGSize], width: CGFloat, spacing: CGFloat, lineSpacing: CGFloat) -> [CGRect] {
        var frames: [CGRect] = []
        var x: CGFloat = 0, y: CGFloat = 0, lineHeight: CGFloat = 0
        for size in sizes {
            let w = min(size.width, width)
            if x > 0, x + spacing + w > width {
                x = 0; y += lineHeight + lineSpacing; lineHeight = 0
            }
            let originX = x > 0 ? x + spacing : 0
            frames.append(CGRect(x: originX, y: y, width: w, height: size.height))
            x = originX + w
            lineHeight = max(lineHeight, size.height)
        }
        return frames
    }
}
#endif
