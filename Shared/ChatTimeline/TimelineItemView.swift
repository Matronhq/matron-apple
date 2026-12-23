import SwiftUI
import MatronChat
import MatronEvents
import MatronModels
import MatronDesignSystem
import MatronViewModels

/// Renders a single `TimelineItem` row. Text/image/file kinds are wrapped in
/// a `MessageBubble`; state changes and unknown events render as small
/// horizontal notices instead of full bubbles so they read as ambient
/// context (member joins, profile updates, unsupported event types).
///
/// Image attachments are resolved through the parent's `resolveImage`
/// closure (typically `ChatViewModel.image(for:)`). The closure returns
/// `nil` on first call (cache miss) and kicks off a background fetch;
/// once `ChatViewModel.resolvedImages` updates, SwiftUI re-evaluates the
/// row and the resolved `Image` is handed to `AttachmentImage`.
///
/// One view for both apps. What differs by platform — how message text is
/// drawn and how wide a tool card may grow — comes from each app's
/// `TimelineItemPlatform`; the Mac-only file-chip extras (video poster,
/// Download, drag out) are closures the iOS host leaves `nil`.
struct TimelineItemView: View {
    let item: TimelineItem
    /// Optional resolver for image attachment URLs. `nil` keeps the
    /// placeholder rendering for previews and tests that don't wire up a
    /// `ChatViewModel`. Production hosts always pass
    /// `viewModel.image(for:)`.
    var resolveImage: ((URL) -> Image?)? = nil
    /// The frames for an image whose file is animated (GIF, APNG, WebP),
    /// read alongside `resolveImage` — `nil` plays nothing.
    var resolveAnimation: ((URL) -> AnimatedImageSource?)? = nil
    /// Optional retry handler for own-messages whose send state is
    /// `.failed(reason:)`. Wired by the chat screen to
    /// `viewModel.retrySend(itemID:)`. `nil` for previews / tests.
    var onRetry: ((String) -> Void)? = nil
    /// Delete handler for the same rows, wired to `viewModel.discardSend(itemID:)`.
    var onDiscard: ((String) -> Void)? = nil
    /// Image-attachment tap handler — receives the row's resolved
    /// `Image` (already in memory via `resolveImage`) so the parent
    /// can present the fullscreen viewer without a second fetch.
    /// `nil` keeps existing test sites compiling unchanged.
    var onTapImage: ((URL, Image) -> Void)? = nil
    /// File-attachment tap handler — receives the attachment URL, the
    /// original filename and the MIME type, so the parent can stage the
    /// bytes to a temp file and present QuickLook (iOS) / open or play it
    /// (Mac).
    var onTapFile: ((URL, String, String?) -> Void)? = nil
    /// A video file's poster frame (`MacVideoThumbnails`): attachment URL,
    /// filename, content type, size. Mac only; `nil` draws no poster.
    var videoPoster: ((URL, String, String?, Int64?) -> Image?)? = nil
    /// A file the markdown preview can show (`MarkdownPreview.isPreviewable`)
    /// — URL, name and declared size. When set, a tap on such a file opens
    /// the preview (iOS) / side panel (Mac) instead of `onTapFile`.
    var onTapMarkdown: ((URL, String, Int64?) -> Void)? = nil
    /// A file chip's Download (button and context menu) — URL, name and
    /// MIME type. `nil` draws the chip as tap-to-open only (iOS).
    var onSaveFile: ((URL, String, String?) -> Void)? = nil
    /// A file chip's drag item, out to Finder — URL, name and MIME type.
    /// Mac only.
    var dragFile: ((URL, String, String?) -> NSItemProvider)? = nil
    /// Whether a file attachment's blob download is in flight — drives
    /// the chip's spinner (`ChatViewModel.isDownloadingFile(_:)`).
    /// Read inside the row body so Observation invalidates the row when
    /// the flag flips. `nil` keeps previews/tests compiling.
    var isDownloadingFile: ((URL) -> Bool)? = nil
    /// Whether a file attachment's blob came back 404 (reaped server-side)
    /// — same closure pattern as `isDownloadingFile`, same Observation
    /// invalidation channel.
    var isMediaUnavailable: ((URL) -> Bool)? = nil
    /// Inline ask-user: resolves the stable per-prompt `AskUserSheetViewModel`
    /// (nil for previews/tests without a `ChatViewModel`).
    var askViewModel: ((String) -> AskUserSheetViewModel?)? = nil
    /// Whether the prompt with this event ID has been answered.
    var isPromptAnswered: ((String) -> Bool)? = nil
    /// The chosen-answer summary for an answered prompt (nil = not answered).
    var answerSummary: ((String) -> String?)? = nil
    /// Render state for an agent-chat consent card. `nil` (previews, tests)
    /// renders the card read-only rather than offering buttons with nothing
    /// behind them.
    var agentChatState: ((String) -> AgentChatCardState)? = nil
    /// Answers a consent card: approve or decline, for this request only.
    /// Goes to `POST /agent-chat/answer`, not into the timeline.
    var onAnswerAgentChat: ((_ eventID: String, _ request: AgentChatRequest,
                             _ approve: Bool) -> Void)? = nil
    /// Render state for an agent-spawn consent card. `nil` (previews, tests)
    /// renders the card read-only, exactly as `agentChatState` does. Takes
    /// the request too: the card's resolved state is keyed on the journal's
    /// `request_id`, not on the row's seq.
    var agentSpawnState: ((_ eventID: String, _ request: AgentSpawnRequest)
                          -> AgentSpawnCardState)? = nil
    /// Answers a spawn consent card: approve or decline, for this request
    /// only. Goes to `POST /agent-spawn/answer`, not into the timeline.
    var onAnswerAgentSpawn: ((_ eventID: String, _ request: AgentSpawnRequest,
                              _ approve: Bool) -> Void)? = nil
    /// Render state for a hand-over card (`PersonConsentCard` of kind
    /// `mission_handover`). `nil` (previews, tests) draws it settled.
    var personHandoverState: ((_ eventID: String, _ card: PersonConsentCard)
                              -> PersonHandoverCardState)? = nil
    /// Answers a hand-over card on `POST /grants/:id/answer`: approve or
    /// decline, with the media ids the owner unticked.
    var onAnswerHandover: ((_ eventID: String, _ card: PersonConsentCard,
                            _ approve: Bool, _ excludeMedia: [String], _ keepContributing: Bool?) -> Void)? = nil
    /// The files the owner has unticked on a hand-over card, and where a
    /// toggle records them: held by the view model so a rebuilt row keeps
    /// them. `nil` (previews, tests) starts every file ticked.
    var personHandoverExcludedMedia: ((_ eventID: String) -> Set<String>)? = nil
    var onHandoverExcludedMediaChange: ((_ eventID: String, _ excluded: Set<String>) -> Void)? = nil
    /// The owner's keep-contributing switch, held the same way. `nil`
    /// (previews, tests) starts it from the ask.
    var personHandoverKeepContributing: ((_ eventID: String) -> Bool?)? = nil
    var onHandoverKeepContributingChange: ((_ eventID: String, _ keep: Bool) -> Void)? = nil
    /// The "Approved by the Coordinator" badge for a consent card, `nil`
    /// when the Coordinator did not answer it. The spawn request rides
    /// along for the spawn card's Stop session.
    var coordinatorBadge: ((_ eventID: String, _ spawnRequest: AgentSpawnRequest?)
                           -> CoordinatorConsentBadge?)? = nil
    /// The badge's Stop session: stops the named spawned conversation.
    var onStopSession: ((String) -> Void)? = nil
    /// Opens the room a started spawn talks in. `nil` where there is nowhere
    /// to navigate — the Open affordance is then omitted rather than drawn
    /// dead.
    var onOpenSpawnRoom: ((String) -> Void)? = nil
    /// Opens the tracker item pane/drawer to the tapped `.itemMarker`'s
    /// item — same "fixed per screen, `nil` where there's nowhere to
    /// navigate" convention as `onOpenSpawnRoom`. `nil` in previews/tests
    /// leaves the card tappable but inert rather than crashing.
    var onOpenItem: ((String) -> Void)? = nil
    /// Opens the mission page for a tapped `.milestoneMarker` /
    /// `.missionMarker` — same "fixed per screen, `nil` where there is
    /// nowhere to navigate" convention as `onOpenItem`.
    var onOpenMission: ((String) -> Void)? = nil
    /// The conversation this row belongs to — tags live-output sessions in
    /// the shared store so chat teardown can suspend only its own sockets
    /// (`suspendSessions(in:)`). `nil` keeps previews/tests compiling.
    var convoID: String? = nil
    /// `ChatViewModel.hasMultipleSenders` — whether this room has ≥2
    /// distinct non-own senders. Gates `avatarSender(for:)`: default
    /// `false` keeps every existing preview/test/1:1-chat call site
    /// rendering exactly as before (no avatar).
    var hasMultipleSenders: Bool = false

    var body: some View {
        // Note: `shouldRender(_:)` is the contract for "is this Kind
        // visible?" but the actual filtering happens in
        // `ChatViewModel.rows` BEFORE the ForEach builds the view
        // tree, so the dead branch that returned `EmptyView()` for
        // `!shouldRender(item)` was unreachable in practice — every
        // item that reaches `body` has already been filtered.
        // `shouldRender` stays as a public static helper because
        // `TimelineItemViewTests` exercises the contract; the views
        // themselves don't need to re-check.
        if item.isOwn && item.sendState != .sent {
            // Own-message with non-default send state: render the body
            // at reduced opacity (so the timeline visually distinguishes
            // pending / failed sends) plus a footer indicator carrying
            // the retry affordance. `.sent` is excluded explicitly so
            // the common case continues to bypass the wrapping VStack
            // (preserves the iOS snapshot test baselines).
            VStack(alignment: .trailing, spacing: 2) {
                renderedBody
                    .opacity(item.sendState == .sending ? 0.7 : 1.0)
                SendStateIndicator(
                    state: SendStateGlyph.from(item.sendState),
                    onRetry: onRetry.map { handler in { handler(item.id) } },
                    onDiscard: onDiscard.map { handler in { handler(item.id) } }
                )
                .padding(.horizontal)
            }
        } else {
            renderedBody
        }
    }

    /// A text message's bubble. VoiceOver previously announced the body
    /// text without sender context — `.combine` collapses the bubble +
    /// label into a single element with an explicit `"<sender>: <body>"`
    /// label so the listener knows who said it (QA finding #13).
    private func textBubble(_ body: String) -> some View {
        MessageBubble(
            style: item.isOwn ? .me : .bot,
            timestamp: item.timestamp,
            sender: Self.avatarSender(for: item, hasMultipleSenders: hasMultipleSenders)
        ) {
            TimelineItemPlatform.messageBody(body, itemID: item.id)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Self.accessibilityLabel(for: item, body: body))
    }

    @ViewBuilder
    private var renderedBody: some View {
        switch item.kind {
        case .text(let body, _):
            // Conversation links in the body get a pill row under the
            // bubble. A body without one — nearly every
            // row — keeps exactly the bubble, no wrapper.
            // Streaming overlay rows ("eph:") skip the memo, as MarkdownText does.
            let links = ConversationLinkRefs.extract(from: body, cache: !item.id.hasPrefix("eph:"))
            if links.isEmpty {
                textBubble(body)
            } else {
                VStack(spacing: 4) {
                    textBubble(body)
                    // Outside the bubble's combined accessibility element,
                    // so each pill stays its own button for VoiceOver.
                    ConversationLinkPillRow(
                        refs: links, style: item.isOwn ? .me : .bot,
                        hasAvatar: Self.avatarSender(for: item, hasMultipleSenders: hasMultipleSenders) != nil)
                }
            }

        case .image(let url, let caption, let sizeBytes, let expired):
            // Tombstone flag (fresh syncs) OR a 404 discovered at fetch time
            // (already-synced clients never re-fetch the rewritten event).
            let isExpired = expired || (url.map { isMediaUnavailable?($0) ?? false } ?? false)
            MessageBubble(
                style: item.isOwn ? .me : .bot,
                timestamp: item.timestamp,
                sender: Self.avatarSender(for: item, hasMultipleSenders: hasMultipleSenders)
            ) {
                // The caption renders OUTSIDE AttachmentImage as a normal
                // message body — it's the message, and the small gray
                // `.caption2` slot it used to squeeze through made it read
                // like metadata. The byte size only shows
                // when there's no caption, matching the old fallback.
                VStack(alignment: .leading, spacing: 6) {
                    AttachmentImage(
                        image: resolvedImage(for: url),
                        animation: url.flatMap { resolveAnimation?($0) },
                        // A reaped image never resolves — say so instead of
                        // showing a forever-loading placeholder.
                        placeholder: isExpired ? "Image expired" : "Image",
                        meta: caption == nil
                            ? sizeBytes.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
                            : nil,
                        // Forward tap to the parent only when we've got a
                        // resolved Image AND a registered handler. Tapping
                        // a still-loading placeholder is a no-op — opening
                        // the fullscreen viewer with no bytes would just
                        // show an empty black sheet.
                        onTap: {
                            if let url,
                               let img = resolvedImage(for: url),
                               let onTapImage {
                                onTapImage(url, img)
                            }
                        }
                    )
                    if let caption, !caption.isEmpty {
                        TimelineItemPlatform.caption(caption, itemID: item.id)
                    }
                }
            }
            .accessibilityElement(children: .combine)
            // Empty-string captions are hidden visually (see the `!caption.isEmpty`
            // gate above), so they must not become a blank VoiceOver body either
            // (bugbot, PR #88).
            .accessibilityLabel(Self.accessibilityLabel(
                for: item,
                body: {
                    // The caption must not swallow the expired state — a
                    // captioned expired image still needs VoiceOver to say
                    // so (Bugbot, PR #139).
                    let cap = caption.flatMap { $0.isEmpty ? nil : $0 }
                    let base = isExpired ? "Image attachment, expired" : "Image attachment"
                    return cap.map { isExpired ? "\(base). \($0)" : $0 } ?? base
                }()))

        case .file(let url, let filename, let caption, let sizeBytes, let expired, let contentType):
            let isExpired = expired || (url.map { isMediaUnavailable?($0) ?? false } ?? false)
            let isLoading = !isExpired && (url.map { isDownloadingFile?($0) ?? false } ?? false)
            MessageBubble(
                style: item.isOwn ? .me : .bot,
                timestamp: item.timestamp,
                sender: Self.avatarSender(for: item, hasMultipleSenders: hasMultipleSenders)
            ) {
                // Caption outside the tappable chip, as a normal message
                // body — see the `.image` case.
                VStack(alignment: .leading, spacing: 6) {
                    AttachmentFile(
                        filename: filename,
                        title: item.voiceNote == nil ? nil : "Voice note",
                        sizeBytes: sizeBytes,
                        contentType: contentType,
                        poster: isExpired ? nil : url.flatMap { videoPoster?($0, filename, contentType, sizeBytes) },
                        isLoading: isLoading,
                        isExpired: isExpired,
                        // Tap handler — only fires if we have both a URL
                        // and a registered handler. Without the URL there's
                        // nothing to fetch (`.file(url: nil, …)` is a
                        // theoretical state but possible per the model).
                        onTap: {
                            guard let url else { return }
                            if let onTapMarkdown,
                               MarkdownPreview.isPreviewable(mime: contentType, name: filename, size: sizeBytes) {
                                onTapMarkdown(url, filename, sizeBytes)
                            } else if let onTapFile {
                                onTapFile(url, filename, contentType)
                            }
                        },
                        onDownload: url.flatMap { url in onSaveFile.map { save in { save(url, filename, contentType) } } },
                        dragItem: url.flatMap { url in dragFile.map { drag in { drag(url, filename, contentType) } } }
                    )
                    // One width for every file bubble, as for pictures: the
                    // card's spacer would otherwise stretch it across the
                    // whole column.
                    .frame(maxWidth: AttachmentFile.cardWidth, alignment: .leading)
                    // A voice note's words sit under its player, above
                    // anything typed with it.
                    if let voiceNote = item.voiceNote {
                        voiceNoteWords(voiceNote)
                    }
                    if let caption, !caption.isEmpty {
                        TimelineItemPlatform.caption(caption, itemID: item.id)
                    }
                }
            }
            .accessibilityElement(children: .combine)
            // The caption is visible message text now — VoiceOver must speak
            // it too, not just the filename (bugbot, PR #88). The combined
            // element replaces the chip's own children, so the downloading
            // state must be restated here or VoiceOver never hears it
            // (CodeRabbit, PR #138).
            .accessibilityLabel(Self.accessibilityLabel(
                for: item,
                body: {
                    var base: String
                    let what = item.voiceNote == nil ? "File attachment: \(filename)" : "Voice note"
                    if isExpired {
                        base = "\(what), expired"
                    } else if isLoading {
                        base = "\(what), downloading"
                    } else {
                        base = what
                    }
                    switch item.voiceNote {
                    case .words(let words)?: base += ". \(words)"
                    case .transcribing?: base += ". Transcribing"
                    case .none?, nil: break
                    }
                    return caption.flatMap { $0.isEmpty ? nil : "\(base). \($0)" } ?? base
                }()))

        case .stateChange(let text):
            HStack {
                Spacer()
                Text(text).font(.caption2).foregroundStyle(.matronSecondary)
                Spacer()
            }
            .padding(.vertical, 4)

        case .toolCall(_, let evt):
            // Bot-aligned, at the platform's tool-card width
            // (`TimelineItemPlatform.toolCard`). The card hugs its content,
            // so small tool calls stay small.
            TimelineItemPlatform.toolCard {
                ToolCallCard(event: evt)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(Self.accessibilityLabel(for: item, body: "Tool call: \(evt.tool)"))

        case .diff(_, let evt):
            // File-edit diff snippet — bot-aligned, same width as the
            // tool cards. DiffCard hugs its content, so
            // a three-line fix stays small.
            TimelineItemPlatform.toolCard {
                DiffCard(event: evt)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(Self.accessibilityLabel(
                for: item, body: DiffCard.accessibilitySummary(for: evt)))

        case .toolStreamLive(_, let command, let text, let headTruncated):
            // Ephemeral live tile (journal tool_stream); terminal output
            // wants columns.
            TimelineItemPlatform.toolCard {
                ToolStreamCard(command: command, text: text, headTruncated: headTruncated)
            }

        case .askUser(let eventID, let evt):
            // Inline, non-blocking card (bot-aligned like .toolCall) — the
            // interactive surface lives in the timeline, not a sheet.
            HStack {
                // A reminder folds to one line as wide as the timeline's
                // notices; any other ask keeps the card width.
                askCard(eventID: eventID, event: evt)
                    .frame(maxWidth: evt.isReminderCard ? .infinity : 360, alignment: .leading)
                Spacer(minLength: 0)
            }
            .padding(.horizontal)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(Self.accessibilityLabel(for: item, body: "Question: \(evt.prompt)"))

        case .agentChatRequest(let eventID, let request):
            HStack {
                AgentChatRequestCard(
                    request: request,
                    state: agentChatState?(eventID) ?? .expired,
                    onApprove: { onAnswerAgentChat?(eventID, request, true) },
                    onDeny: { onAnswerAgentChat?(eventID, request, false) },
                    coordinatorBadge: coordinatorBadge?(eventID, nil),
                    foldsWhenSettled: true,
                    timestamp: item.timestamp
                )
                .frame(maxWidth: .infinity, alignment: .leading)
                Spacer(minLength: 0)
            }
            .padding(.horizontal)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(Self.accessibilityLabel(
                for: item, body: "Agent chat request. \(request.headline)"))

        case .agentSpawnRequest(let eventID, let request):
            HStack {
                AgentSpawnRequestCard(
                    request: request,
                    // No state resolver (previews, tests) → read-only, the
                    // same convention the agent-chat card uses.
                    state: agentSpawnState?(eventID, request)
                        ?? .resolved(.expired(requestID: request.requestID)),
                    onApprove: { onAnswerAgentSpawn?(eventID, request, true) },
                    onDeny: { onAnswerAgentSpawn?(eventID, request, false) },
                    onOpen: onOpenSpawnRoom,
                    coordinatorBadge: coordinatorBadge?(eventID, request),
                    onStopSession: onStopSession,
                    foldsWhenSettled: true,
                    timestamp: item.timestamp
                )
                .frame(maxWidth: .infinity, alignment: .leading)
                Spacer(minLength: 0)
            }
            .padding(.horizontal)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(Self.accessibilityLabel(
                for: item, body: "Agent spawn request. \(request.headline)"))

        case .personConsentCard(let eventID, let card):
            // A person-to-person ask: inert, answered only through its
            // tracker mirror, which the card links to when it was found —
            // except a hand-over, which answers itself.
            HStack {
                PersonConsentRequestCard(
                    card: card, onOpenItem: onOpenItem,
                    handoverState: personHandoverState?(eventID, card) ?? .settled,
                    onAnswerHandover: onAnswerHandover.map { answer in
                        { approve, exclude, keep in answer(eventID, card, approve, exclude, keep) }
                    },
                    excludedMedia: personHandoverExcludedMedia?(eventID) ?? [],
                    onExcludedMediaChange: onHandoverExcludedMediaChange.map { change in { change(eventID, $0) } },
                    keepContributing: personHandoverKeepContributing?(eventID),
                    onKeepContributingChange: onHandoverKeepContributingChange.map { change in { change(eventID, $0) } })
                    .frame(maxWidth: 360, alignment: .leading)
                Spacer(minLength: 0)
            }
            .padding(.horizontal)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(Self.accessibilityLabel(
                for: item, body: PersonConsentRequestCard.accessibilitySummary(for: card)))

        case .spawnOutcomeRow(_, let outcome):
            // How a spawn ended — a modest status line, not a card: the
            // decision it reports was already made, and on `started` the
            // only thing left to do is go there.
            HStack(spacing: 8) {
                Text(outcome.displayLine)
                    .font(.caption)
                    .foregroundStyle(.matronSecondary)
                if let roomID = outcome.openableRoomID, let onOpenSpawnRoom {
                    Button("Open") { onOpenSpawnRoom(roomID) }
                        .font(.caption)
                        .buttonStyle(.borderless)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal)
            .padding(.vertical, 2)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(Self.accessibilityLabel(for: item, body: outcome.displayLine))

        case .itemMarker(_, let marker):
            HStack {
                ItemInlineCard(marker: marker) { onOpenItem?(marker.itemID) }
                    .frame(maxWidth: 360, alignment: .leading)
                Spacer(minLength: 0)
            }
            .padding(.horizontal)

        case .milestoneMarker(_, let marker):
            HStack {
                MilestoneCard(marker: marker) { onOpenMission?(marker.missionID) }
                    .frame(maxWidth: 360, alignment: .leading)
                Spacer(minLength: 0)
            }
            .padding(.horizontal)

        case .missionMarker(_, let marker):
            HStack {
                MissionNotice(marker: marker) { onOpenMission?(marker.missionID) }
                Spacer(minLength: 0)
            }
            .padding(.horizontal)

        case .coordinatorMarker(_, let marker):
            HStack {
                CoordinatorNotice(marker: marker)
                Spacer(minLength: 0)
            }
            .padding(.horizontal)

        case .routineMarker(_, let marker):
            HStack {
                RoutineNotice(marker: marker)
                Spacer(minLength: 0)
            }
            .padding(.horizontal)

        case .consentDecision(_, let decision):
            HStack {
                ConsentDecisionNotice(decision: decision)
                Spacer(minLength: 0)
            }
            .padding(.horizontal)

        case .systemNotice(_, let notice):
            SystemNoticeRow(notice: notice, timestamp: item.timestamp)
                .padding(.horizontal)

        case .askUserAnswer:
            // `chat.matron.button_response` answers are bookkeeping for
            // `ChatViewModel.isPromptAnswered(_:)`, never rendered — Matron X
            // hides them too (own and others'). The user's choice is
            // visible through the answered prompt UI instead.
            EmptyView()

        case .activityIndicator(let label):
            ActivityIndicatorRow(label: label)

        case .unknown(let eventType):
            // A journal row type this build doesn't know (or a known one
            // whose payload didn't parse).
            HStack {
                Spacer()
                Text("[unsupported event: \(eventType)]")
                    .font(.caption2)
                    .foregroundStyle(.matronSecondary)
                Spacer()
            }
            .padding(.vertical, 4)
        }
    }

    /// Builds the inline ask-user card. Uses the cached per-prompt VM when the
    /// ask closures are wired (production); falls back to a static, non-
    /// interactive card for previews / tests without a `ChatViewModel`.
    @ViewBuilder
    private func askCard(eventID: String, event: AskUserEvent) -> some View {
        if let askViewModel, let isPromptAnswered, let answerSummary,
           let vm = askViewModel(eventID) {
            AskUserCardHost(
                viewModel: vm,
                isAnswered: isPromptAnswered(eventID),
                answerSummary: answerSummary(eventID),
                timestamp: item.timestamp
            )
        } else {
            AskUserCard(
                event: event, isAnswered: false, answerSummary: nil,
                textInput: .constant(""), selectedChoiceIDs: .constant([]),
                booleanAnswer: .constant(nil),
                isSending: false, isExpired: false, error: nil, onSend: {},
                foldsReminder: true, timestamp: item.timestamp
            )
        }
    }

    /// Composes the accessibility label for a row. "Me" rather than the
    /// raw sender id so VoiceOver doesn't leak the user's full handle on
    /// every own-message read-out (QA finding #13).
    /// A voice note's words, under its player: what was said, marked off
    /// by a bar at the leading edge so it reads apart from anything typed
    /// with it. Drawn as message text, so it selects and its links open.
    @ViewBuilder
    private func voiceNoteWords(_ voiceNote: VoiceNoteTranscript) -> some View {
        switch voiceNote {
        case .words(let words):
            TimelineItemPlatform.caption(words, itemID: VoiceNoteTranscript.selectionID(for: item.id))
                .padding(.leading, 10)
                .overlay(alignment: .leading) {
                    Capsule()
                        .fill(Color.accentColor.opacity(0.45))
                        .frame(width: 3)
                }
                .accessibilityIdentifier("voice-note-transcript")
        case .transcribing:
            Text("Transcribing…")
                .font(.subheadline)
                .italic()
                .foregroundStyle(.matronSecondary)
                .accessibilityIdentifier("voice-note-transcribing")
        case .none:
            EmptyView()
        }
    }

    static func accessibilityLabel(for item: TimelineItem, body: String) -> String {
        let senderName = item.isOwn ? "Me" : displayName(for: item.sender)
        return "\(senderName): \(body)"
    }

    /// Whether a `TimelineItem` should render at all. Returns `false` for
    /// `.stateChange(text: "")`, which `TimelineServiceLive.mapVirtual`
    /// emits for `dateDivider`, `readMarker`, and `timelineStart` virtual
    /// items — these have no Phase-2 visual treatment, and rendering an
    /// empty `.stateChange` produces a visible 8pt padded blank row. Phase
    /// 3+ can replace this with a `Kind`-level enum case + dedicated
    /// renderer; for now skipping them keeps the timeline tight without
    /// disturbing the existing snapshot baselines. `static internal` so
    /// `TimelineItemViewTests` can exercise the contract without rendering.
    static func shouldRender(_ item: TimelineItem) -> Bool {
        // Empty stateChange covers the virtual items
        // (`dateDivider` / `readMarker` / `timelineStart`) — see
        // `TimelineServiceLive.mapVirtual` — and falls under "no Phase-2
        // visual treatment, skip rather than render an 8pt blank row".
        //
        // Non-empty stateChange ("X joined", "Room state changed", profile
        // updates) is meta-noise for the bot-first chats Matron targets.
        // Hidden by default so the user sees the conversation tail
        // instead of a wall of "Room state changed" rows from joins,
        // power-level setup, encryption-on, etc. Phase 7 polish can
        // bring back a "show metadata events" toggle if anyone asks.
        if case .stateChange = item.kind {
            return false
        }
        // Button-response answers (`chat.matron.button_response`) are
        // answered-prompt bookkeeping, never visible — Matron X hides them
        // too. See the `.askUserAnswer` case doc in TimelineItem.swift.
        if case .askUserAnswer = item.kind {
            return false
        }
        return true
    }

    /// Sender name to pass into `MessageBubble`'s `sender:` param for this
    /// row, or `nil` for no avatar. Own messages never get one; non-own
    /// messages only get one in a multi-sender room
    /// (`ChatViewModel.hasMultipleSenders`) — 1:1 chats render unchanged.
    /// `item.sender` is already the clean display name by this point
    /// (`JournalTimelineMapper.displayName(fromSender:)` stripped the
    /// `agent:`/`user:` prefix), so no further processing is needed here.
    ///
    /// Also excludes the mid-turn streaming placeholder row
    /// (`TimelineItem.isEphemeralStreamingPlaceholder`) even when
    /// `hasMultipleSenders` is true — it hardcodes `sender: "agent"`,
    /// which is not a real sender identity, so drawing an avatar for it
    /// would flash the wrong-coloured circle on the in-flight bubble
    /// before the durable row lands and it jumps to the real one
    /// (Cursor Bugbot on PR #141 — the render-side twin of the
    /// `hasMultipleSenders` count fix; both read the same
    /// `TimelineItem` property so they can't drift apart again).
    static func avatarSender(for item: TimelineItem, hasMultipleSenders: Bool) -> String? {
        TimelineSenderLabels.avatarSender(for: item, hasMultipleSenders: hasMultipleSenders)
    }

    /// Display name for a sender id (see
    /// `TimelineSenderLabels.displayName(for:)`).
    /// `internal static` so unit tests in `MatronTests` can pin the
    /// formatting without instantiating the SwiftUI view.
    static func displayName(for senderID: String) -> String {
        TimelineSenderLabels.displayName(for: senderID)
    }

    private func displayName(for senderID: String) -> String {
        Self.displayName(for: senderID)
    }

    /// Resolves an image URL via the injected `resolveImage` closure if
    /// present. Returns `nil` for previews/tests, which falls through to
    /// `AttachmentImage`'s placeholder rendering.
    private func resolvedImage(for url: URL?) -> Image? {
        guard let url, let resolveImage else { return nil }
        return resolveImage(url)
    }
}

/// Binds a cached `AskUserSheetViewModel` to the shared `AskUserCard`. Separate
/// `@Bindable` view because property wrappers can't be declared inline in a
/// `@ViewBuilder` switch.
private struct AskUserCardHost: View {
    @Bindable var viewModel: AskUserSheetViewModel
    let isAnswered: Bool
    let answerSummary: String?
    let timestamp: Date?
    /// Toggled when the prompt's `expires_at` passes, forcing the card
    /// to re-render into its expired state. `isExpired` is computed from
    /// `Date.now`, so without a scheduled wake nothing re-evaluates it
    /// at the deadline — the card keeps showing active controls until an
    /// unrelated render, and only `send()` rejects (bugbot "Expiry timer
    /// no longer scheduled"). The old half-sheet drove this via a
    /// `.task(id:)` calling `awaitExpiry`; the inline card does the same.
    @State private var expiryTick = false

    /// Edit on a queued message, while the card offers it or its editor is
    /// open (`AskUserSheetViewModel.beginEdit`).
    private var editControls: AskUserCard.QueuedEditControls? {
        guard viewModel.offersEdit || viewModel.isEditing else { return nil }
        return AskUserCard.QueuedEditControls(
            text: $viewModel.editText, isEditing: viewModel.isEditing, isBusy: viewModel.isSendingEdit,
            canSave: viewModel.canSaveEdit, error: viewModel.editError,
            holdMinutes: max(1, (viewModel.event.queuedEdit?.holdSeconds ?? 600) / 60),
            onEdit: { Task { await viewModel.beginEdit() } },
            onSave: { Task { await viewModel.saveEdit() } },
            onCancel: { Task { await viewModel.cancelEdit() } })
    }

    var body: some View {
        AskUserCard(
            event: viewModel.event,
            isAnswered: isAnswered,
            answerSummary: answerSummary,
            textInput: $viewModel.textInput,
            selectedChoiceIDs: $viewModel.selectedChoiceIDs,
            booleanAnswer: $viewModel.booleanAnswer,
            isSending: viewModel.isSending,
            isExpired: viewModel.isExpired,
            error: viewModel.error,
            onSend: { Task { await viewModel.send() } },
            foldsReminder: true,
            timestamp: timestamp,
            edit: editControls
        )
        // Keyed on the prompt event ID so a recycled host (cells reuse)
        // restarts the timer for the new prompt.
        .task(id: viewModel.promptEventID) {
            await viewModel.awaitExpiry { expiryTick.toggle() }
        }
    }
}
