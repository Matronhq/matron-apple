import SwiftUI
import PhotosUI
import UniformTypeIdentifiers
import MatronChat
import MatronJournal
import MatronModels
import MatronViewModels
import MatronDesignSystem

/// iOS host for a single tracker item: owns an `ItemDetailViewModel` and
/// wires the leaf `ItemDetailView` to the app's media service, the
/// composer's attach flow, `VoiceRecorder`, and the shared attachment
/// viewers. Pushed from `ItemsDrawer`'s `NavigationStack`.
struct ItemDetailHost: View {
    let itemID: String
    let session: UserSession
    /// The chat this drawer was opened from (`ItemsPanelViewModel.convoID`)
    /// — used to hide the "opened from…" origin link when it would just
    /// point back at the chat already underneath the drawer. Optional
    /// since the app shell's Decisions instance has no home conversation
    /// (spec §1): with `nil` every origin link is shown.
    let currentConvoID: String?
    let onOpenConversation: (String) -> Void
    /// Opens ANOTHER tracker item — a `[#12](matron://item/12)` link inside
    /// this item's body or one of its comments — by PUSHING it
    /// onto the same stack this host sits on, so Back returns to the item
    /// the link was tapped in. `nil` leaves item links inert (never handed
    /// to the OS either way).
    var onOpenItem: ((String) -> Void)? = nil

    @Environment(\.appDependencies) private var deps
    @Environment(\.openURL) private var openURL
    @State private var viewModel: ItemDetailViewModel?
    /// Resolved image attachments, keyed by `blobRef` — `ItemDetailView`'s
    /// `image` closure is a synchronous lookup, so this is populated ahead
    /// of render by a `.task(id:)` below rather than fetched on demand. A
    /// store rather than a dictionary in `@State`, so an image arriving
    /// redraws that image and does not rebuild the thread (`ItemImageStore`).
    @State private var imageCache = ItemImageStore()
    @State private var attachmentPreview: AttachmentPreview?
    /// The native secret entry sheet, while one is open.
    @State private var secretEntry: SecretEntryModel?
    /// The View secret sheet, while one is open.
    @State private var secretViewer: SecretViewModel?
    /// Settings ▸ Approval keys, from the notice a box files when it had
    /// to share a secret as a plain link.
    @State private var approvalKeysSheet: ApprovalKeysSheetRequest?
    @State private var photoItem: PhotosPickerItem?
    @State private var showPhotosPicker = false
    @State private var showFileImporter = false
    /// `ItemCommentComposer` (DesignSystem) only forwards intents — the
    /// app's one recording (`VoiceNoteSession`) carries the
    /// note, so it survives this item leaving the screen and is still
    /// posted here. Falls back to a private session outside the shell.
    @Environment(VoiceNoteSession.self) private var injectedVoiceNotes: VoiceNoteSession?
    @State private var fallbackVoiceNotes = VoiceNoteSession()
    @State private var voiceSurfaceID = UUID()
    private var voiceNotes: VoiceNoteSession { injectedVoiceNotes ?? fallbackVoiceNotes }

    /// The paperclip's menu, the chat composer's own two rows. Each only
    /// raises its picker's flag: `PhotosPicker` presented from inside a
    /// menu row never shows (the menu takes its presentation context with
    /// it), so the pickers are sibling modifiers. A menu rather than a
    /// confirmation dialog so it opens from the paperclip, not from the
    /// top of the page the dialog was attached to.
    private var attachOptions: [ItemCommentAttachOption] {
        [ItemCommentAttachOption(title: "Photo", systemImage: "photo") { showPhotosPicker = true },
         ItemCommentAttachOption(title: "File", systemImage: "doc") { showFileImporter = true }]
    }
    /// blobRefs with an in-flight `open(_:)` fetch — a second tap on the
    /// same attachment while its bytes are still downloading is a no-op
    /// instead of a redundant fetch, and drives the `fetchingBar` overlay
    /// (fix wave part 2, C2/I9).
    @State private var fetchingBlobRefs: Set<String> = []
    /// `ItemReadMemory.wasAtBottom(itemID:)`, read once in the `.task`
    /// below (not on every render) and handed to `ItemDetailView` as
    /// `startsAtBottom`. A fresh push of this destination per item id
    /// (see `ItemsDrawer`'s `navigationDestination`) gives this `@State`
    /// a fresh identity per item, unlike the Mac host, which swaps items
    /// in place and hoists the equivalent state onto `MacItemsPaneState`.
    @State private var startsAtBottom = false
    /// Latest bottom-visibility the comment thread reported
    /// (`ItemDetailView.onBottomVisibilityChange`), persisted to
    /// `ItemReadMemory` in `.onDisappear`.
    @State private var isAtBottom = false
    /// `[#12](matron://item/12)` taps inside the body or a comment. Stable
    /// closure identity for the environment; navigation happens in the
    /// `onChange` below (see `TrackerItemLinkRelay`).
    @State private var itemLinkRelay = TrackerItemLinkRelay()

    /// A tapped `matron://item/<n>` link in this item's body or a comment.
    /// Same rule as the chat timeline (`TrackerItemLinkResolver`): a known
    /// number pushes that item over this one; a number this device doesn't
    /// have leaves this item on screen and explains itself in the tracker
    /// alert (the old fallback replaced the whole
    /// stack with a list).
    @MainActor private func openTrackerItem(num: Int) async -> TrackerItemLinkOutcome {
        await ItemDetailHostHelpers.trackerItemLinkOutcome(num: num, shownItemID: itemID, deps: deps, session: session)
    }

    /// In-app conversation opener for a `matron://convo/<id>` chip.
    @Environment(\.openConversation) private var openConversationLink
    /// In-app opener for a `matron://mission/<n>` / `matron://project/<n>` chip.
    @Environment(\.openPageLink) private var openPageLink
    /// In-app opener for the user's own shareable link chip.
    @Environment(\.trackerNumberLinks) private var trackerNumberLinks

    /// A tapped link chip (`item.links`). Routed through the same policy as
    /// message bodies so an item link works here too — and so no `matron://`
    /// URL is ever handed to the OS, which has no handler for the scheme.
    private func openLink(_ url: URL) {
        // Item links go through the relay, not straight to `openTrackerItem`:
        // a chip tap is a tap like any other and must share the body's
        // staleness gate. Conversation links go through the window/shell's
        // conversation-link host, like a body link: it checks the
        // conversation is known before navigating.
        LinkTapRouter(openTrackerItem: itemLinkRelay.action, openConversation: openConversationLink,
                      openPageLink: openPageLink, openConsent: openConsent,
                      trackerNumberLinks: trackerNumberLinks,
                      openExternally: { openURL($0) })
            .route(url)
    }

    /// A consent chip: a spawn ask's card lives in this item's
    /// origin conversation (the card itself is already drawn inline above
    /// the body — the chip is the way to the timeline around it); a chat
    /// ask's card lives in the room it is about. A person-to-person ask's
    /// card sits beside its mirror, in the item's origin conversation.
    private func openConsent(_ consent: ConsentLink) {
        ItemDetailHostHelpers.openConsent(consent, originConvoID: viewModel?.item?.originConvoID,
                                          openConversation: onOpenConversation)
    }

    private enum AttachmentPreview: Identifiable {
        case image(id: UUID = UUID(), ImageGallery)
        case file(id: UUID = UUID(), URL, filename: String)
        /// A markdown attachment → the in-app markdown preview.
        case markdown(id: UUID = UUID(), MarkdownPreviewRequest)
        /// A file chip's Save or Share → the system share sheet, whose
        /// Save to Files keeps a copy.
        case share(id: UUID = UUID(), URL)
        var id: UUID {
            switch self {
            case .image(let id, _): return id
            case .file(let id, _, _): return id
            case .markdown(let id, _): return id
            case .share(let id, _): return id
            }
        }
    }

    var body: some View {
        Group {
            if let vm = viewModel, let item = vm.item {
                // Bugbot: the preload previously only walked `item.attachments`
                // — a comment's own image attachments never resolved, so
                // `image:` below returned `nil` for every reply photo. This
                // covers item + every comment, de-duplicated by `blobRef`,
                // and its `.task(id:)` re-runs whenever `vm.comments` gains a
                // new attachment-bearing reply.
                let images = Self.imageAttachments(item: item, comments: vm.threadComments)
                let detail = ItemDetailView(
                    model: .init(
                        item: item,
                        comments: vm.threadComments,
                        pending: vm.pendingComments.map(Self.pending) + ItemDetailHostHelpers.sending(vm),
                        // The mission and owner conversation.
                        // `currentConvoID` drops a row that would just point
                        // back at the chat underneath the drawer — tapping it
                        // would silently no-op the push (see ChatView's
                        // `onOpenConversation` dedup), so hiding it is the
                        // honest UI (Bugbot).
                        context: vm.context(currentConvoID: currentConvoID),
                        availableResolutions: vm.availableResolutions,
                        isBusy: vm.isBusy,
                        loadedCommentCount: vm.threadLoadedCommentCount,
                        spawnConsent: vm.spawnConsent,
                        actions: vm.offeredActions,
                        selectedAction: vm.selectedAction,
                        stagedAttachments: vm.stagedAttachments,
                        queuedReplies: vm.queuedReplies,
                        selectedCommentActions: vm.selectedCommentActions,
                        openableConvoIDs: vm.openableCommentConvoIDs,
                        working: vm.workingIndicator,
                        editableQueuedReplies: vm.editableQueuedReplies,
                        editingQueuedReplyID: vm.editingQueuedReplyID,
                        multiSelect: vm.itemMultiSelect,
                        commentMultiSelects: vm.commentMultiSelects
                    ),
                    draft: ItemReplyDraft(get: { vm.draft }, set: { vm.draft = $0 }),
                    image: { imageCache[$0.blobRef] },
                    animation: { imageCache.animation($0.blobRef) },
                    expired: { isGone($0) },
                    onOpenAttachment: { open($0) },
                    onOpenLink: { openLink($0) },
                    onOpenConversation: onOpenConversation,
                    // Send: the typed text plus everything in the tray,
                    // as ONE comment — and the voice note too, while one
                    // records for this item.
                    onSubmit: { sendReply(vm) },
                    // The paperclip opens `attachOptions` instead.
                    onAttach: {},
                    onVoiceNote: { Task { await startRecording(vm) } },
                    onClose: { resolution in Task { await vm.close(resolution: resolution, comment: nil) } },
                    onReopen: { Task { await vm.reopen() } },
                    startsAtBottom: startsAtBottom,
                    onBottomVisibilityChange: { isAtBottom = $0 },
                    onAnswerSpawn: { approve in Task { await vm.answerSpawn(approve: approve) } },
                    // "Open" on a started spawn: `prepareConversation` first,
                    // as the timeline card does — the room may have no
                    // journal frames yet, and the destination needs a row.
                    onOpenRoom: { roomID in
                        Task { @MainActor in
                            await deps?.prepareConversation(for: session, id: roomID)
                            onOpenConversation(roomID)
                        }
                    },
                    onAction: { label in Task { await vm.chooseAction(label) } },
                    onRemoveAttachment: { vm.removeAttachment(id: $0) },
                    replyDelivery: ItemDetailHostHelpers.replyDelivery(vm),
                    onCommentAction: { commentID, label in Task { await vm.chooseCommentAction(commentID: commentID, label: label) } },
                    // The shell's mission opener, as a `matron://mission/N`
                    // link in the body would use.
                    onOpenMission: openPageLink.map { open in { open(.mission($0)) } },
                    // A file chip's Save or Share (button and context
                    // menu): straight to the share sheet.
                    attachmentActions: .init(download: { download($0, share: true) }),
                    multiSelectActions: ItemDetailHostHelpers.multiSelectActions(vm),
                    onEnterSecret: { secretEntry = .started(for: $0) },
                    onViewSecret: { secretViewer = .started(vm.secretViewer(for: $0)) },
                    onSetUpApprovalKey: { approvalKeysSheet = ApprovalKeysSheetRequest() }
                )
                // The thread recycles its rows; `detail` draws the pieces
                // it hosts.
                ItemNativeThreadView(detail: detail) {
                    // Above the composer rather than over it, so the
                    // words going out with the note stay in view.
                    if voiceNotes.isRecording(for: .item(itemID)), let start = voiceNotes.recordingStart {
                        recordingBar(start: start)
                    } else if voiceNotes.isStarting(for: .item(itemID)) {
                        recordingBar(start: nil)
                    }
                }
                    .environment(\.itemCommentField, Self.replyField(stagingInto: vm))
                    .environment(\.itemCommentVoiceNote, replyVoiceNote)
                    .environment(\.itemCommentAttachOptions, attachOptions)
                    // Resolve/reopen lives in the navigation bar's top-right
                    // corner, out of the composer's way (see the control's
                    // own doc comment).
                    .toolbar {
                        ToolbarItem(placement: .primaryAction) {
                            ItemResolveControl(isOpen: item.state == .open, resolutions: vm.availableResolutions, isBusy: vm.isBusy, canReopen: !item.isConsentAsk,
                                               copyLink: trackerNumberLinks?.origin.url(for: item.num),
                                               onClose: { resolution in Task { await vm.close(resolution: resolution, comment: nil) } },
                                               onReopen: { Task { await vm.reopen() } })
                        }
                    }
                    .overlay(alignment: .bottom) {
                        if !fetchingBlobRefs.isEmpty {
                            fetchingBar
                        }
                    }
                    .task(id: images) { await loadImages(images) }
                    // The reply composer rides the keyboard's own
                    // notifications, as the chat's does, not SwiftUI's
                    // keyboard safe area, which can be left laid out around
                    // a keyboard that has gone, so the composer sits raised
                    // with nothing to drag down. Outside the fetching bar's
                    // overlay, so that stays above the keyboard too.
                    .chatKeyboardAvoidance()
                    .background(MatronTimelineBackground())
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        // Item links inside the body / comments — one install
        // for this whole host, shadowing whatever container it was pushed
        // from so a link pushes onto THIS stack.
        .trackerItemLinks(itemLinkRelay, resolve: { await openTrackerItem(num: $0) },
                          open: { onOpenItem?($0) })
        .alert("Tracker", isPresented: Binding(get: { viewModel?.error != nil }, set: { if !$0 { viewModel?.error = nil } })) {
            Button("OK") { viewModel?.error = nil }
        } message: {
            Text(viewModel?.error ?? "")
        }
        .task {
            startsAtBottom = ItemReadMemory().wasAtBottom(itemID: itemID)
            // Seed from memory (Bugbot, PR #198): a pop before the thread
            // reports visibility must not overwrite a read-to-end as unread.
            isAtBottom = startsAtBottom
            guard let deps else { return }
            let vm = deps.makeItemDetailViewModel(for: session, itemID: itemID)
            viewModel = vm
            vm.start()
            vm.setOnScreen(true)
        }
        .onDisappear {
            ItemReadMemory().store(itemID: itemID, atBottom: isAtBottom)
            viewModel?.stop()
            voiceNotes.ownerDisappeared(voiceSurfaceID)
        }
        .onAppear { voiceNotes.ownerAppeared(voiceSurfaceID, kind: .item(itemID)) }
        // iPad drag-and-drop from Files/Photos, mirroring the Mac detail
        // pane's `.onDrop`: the drop joins the reply's tray, read inside
        // its security scope by the chat composer's own staging path.
        .dropDestination(for: URL.self) { urls, _ in
            guard let vm = viewModel, !urls.isEmpty else { return false }
            Task { await Self.stagePicked(urls, into: vm) }
            return true
        }
        .onChange(of: photoItem) { _, newItem in
            guard let newItem, let vm = viewModel else { return }
            Task { await attachPickedPhoto(newItem, vm: vm) }
        }
        .photosPicker(
            isPresented: $showPhotosPicker,
            selection: $photoItem,
            matching: .any(of: [.images, .videos]),
            photoLibrary: .shared()
        )
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: [.data],
            allowsMultipleSelection: false
        ) { result in
            guard let vm = viewModel else { return }
            switch result {
            case .success(let urls):
                Task { await Self.stagePicked(urls, into: vm) }
            case .failure(let error):
                vm.error = error.localizedDescription
            }
        }
        .sheet(item: $attachmentPreview) { preview in
            switch preview {
            case .image(_, let gallery):
                AttachmentFullscreenViewer(gallery: gallery, onDismiss: { attachmentPreview = nil })
            case .file(_, let url, let filename):
                FilePreviewSheet(url: url, filename: filename, onDone: { attachmentPreview = nil })
            case .share(_, let url):
                FileShareSheet(url: url)
                    .presentationDetents([.medium, .large])
            case .markdown(_, let request):
                if let deps {
                    MarkdownPreviewSheet(
                        request: request, media: deps.mediaService(for: session),
                        onDownload: { downloadMarkdown(request) },
                        onClose: { attachmentPreview = nil })
                }
            }
        }
        .secretEntrySheet($secretEntry, openLink: { openURL($0) })
        .secretViewSheet($secretViewer)
        .approvalKeysSheet($approvalKeysSheet, session: session)
        // App shell (spec §3): the tab bar shows only at a tab's root.
        .tabBarFollowsTheSelectedTab(otherwise: .hidden)
    }

    /// Every image attachment worth preloading: the item's own, plus every
    /// comment's (including pending/queued ones stay out — those resolve
    /// through the local temp files the composer already staged, not the
    /// server media path). De-duplicated by `blobRef` since the same image
    /// could in principle appear twice.
    /// An image a body places inline (`![caption](attachment:ref)`) is one
    /// of these same attachments — a ref only resolves against its own
    /// body's list — so inline images load here exactly as trailing ones.
    private static func imageAttachments(item: TrackerItem, comments: [TrackerComment]) -> [TrackerAttachment] {
        var seen = Set<String>()
        var result: [TrackerAttachment] = []
        for a in item.attachments where a.isImage && seen.insert(a.blobRef).inserted { result.append(a) }
        for c in comments {
            for a in c.attachments where a.isImage && seen.insert(a.blobRef).inserted { result.append(a) }
        }
        return result
    }

    /// The reply field this host installs in `ItemCommentComposer`: the
    /// standard field with the chat composer's paste support behind it, so
    /// a pasted photo or file joins `stager`'s tray (UIKit otherwise offers
    /// no Paste at all for an image — see `ComposerPasteSupport`).
    static func replyField(stagingInto stager: any AttachmentStaging) -> ItemCommentFieldFactory {
        ItemCommentFieldFactory { field in
            AnyView(ItemCommentTextField(configuration: field)
                .background(ComposerPasteSupport(viewModel: stager)))
        }
    }

    /// Picked or dropped files into the reply's tray, through the chat
    /// composer's security-scoped staging — with the tracker's size cap
    /// checked before a byte is read.
    static func stagePicked(_ urls: [URL], into vm: any AttachmentStaging) async {
        await ComposerView.stageAndAttach(urls, into: vm, maxBytes: ItemDetailViewModel.maxAttachmentBytes,
                                          oversizeMessage: { ItemDetailViewModel.oversizeMessage(filename: $0) })
    }

    private static func pending(_ r: ItemOutboxRecord) -> ItemDetailView.PendingComment {
        struct Payload: Decodable { var body: String; var attachments: [TrackerAttachment] }
        let decoded = r.payloadJSON.data(using: .utf8).flatMap { try? JSONDecoder().decode(Payload.self, from: $0) }
        return .init(id: r.localID, body: decoded?.body ?? "", attachmentCount: decoded?.attachments.count ?? 0,
                     attempts: r.attempts, lastError: r.lastError, attachmentNames: decoded?.attachments.map(\.name) ?? [])
    }

    private func mediaURL(for blobRef: String) -> URL {
        session.homeserverURL.appendingPathComponent("media").appendingPathComponent(blobRef)
    }

    /// The longest side a thread image is decoded at: `AttachmentImage`'s
    /// box at the densest screen scale.
    static let threadImageMaxPixel: CGFloat = AttachmentImage.maxSide * 3
    /// A thread's images load side by side, this many at once.
    static let maxConcurrentImageLoads = 4

    private func loadImages(_ attachments: [TrackerAttachment]) async {
        guard let deps else { return }
        let media = deps.mediaService(for: session)
        var seen: Set<String> = []
        let blobRefs = attachments
            .filter { $0.isImage && (!$0.isExpired || $0.hasKeptPreview) && imageCache[$0.blobRef] == nil && !imageCache.isUnavailable($0.blobRef)
                && seen.insert($0.blobRef).inserted }
            .map(\.blobRef)
        let urls = Dictionary(uniqueKeysWithValues: blobRefs.map { ($0, mediaURL(for: $0)) })
        let store = imageCache
        // A picture that fails (offline for a moment, the journal
        // restarting) is tried again a few times, not left a grey box.
        await RetryingLoads.run(blobRefs, maxConcurrent: Self.maxConcurrentImageLoads) { blobRef in
            // The journal's small copy, at the size the thread draws it, not
            // the file: a full-size screenshot is megabytes to download,
            // tens of megabytes decoded, and a main-thread decode as it
            // scrolls in. A tap fetches the original for the viewer.
            guard let url = urls[blobRef] else { return true }
            switch await media.thumbnailOutcome(for: url, maxPixel: Self.threadImageMaxPixel) {
            case .data(let thumbnail):
                await MainActor.run { store.store(blobRef, image: thumbnail.image, animation: thumbnail.animation) }
                return true
            case .notFound:
                // Deleted to free space since this thread synced.
                await MainActor.run { store.markUnavailable(blobRef) }
                return true
            case .failure:
                return false
            }
        }
    }

    /// Nothing of the file is left: marked expired with no preview kept,
    /// or a 404 seen here.
    private func isGone(_ attachment: TrackerAttachment) -> Bool {
        (attachment.isExpired && !attachment.hasKeptPreview) || imageCache.isUnavailable(attachment.blobRef)
    }

    private func open(_ attachment: TrackerAttachment) {
        guard let deps else { return }
        let blobRef = attachment.blobRef
        // A second tap while the first fetch is still in flight is a
        // no-op, not a redundant download (fix wave part 2, C2/I9).
        guard !fetchingBlobRefs.contains(blobRef) else { return }
        let url = mediaURL(for: blobRef)
        let media = deps.mediaService(for: session)
        if attachment.isPreviewableMarkdown {
            attachmentPreview = .markdown(MarkdownPreviewRequest(
                mediaURL: url, name: attachment.name, size: attachment.size > 0 ? attachment.size : nil,
                blobRef: blobRef))
        } else if attachment.isImage {
            guard !isGone(attachment) else { return }
            // Every image in the thread, so a sideways swipe steps to the
            // next one — the same list and order the Mac viewer's ←/→ keys
            // walk.
            let images = viewModel?.item?.threadImageAttachments(comments: viewModel?.threadComments ?? []) ?? []
            let all = images.contains(where: { $0.blobRef == blobRef }) ? images : [attachment]
            // The thread already shows the small copy: open on it at once,
            // and the viewer swaps in the original when it arrives.
            if let shown = imageCache[blobRef] {
                attachmentPreview = .image(ImageGalleries.urls(
                    all.map { mediaURL(for: $0.blobRef) }, names: all.map(\.name), expired: all.map(isGone),
                    previewOnly: all.map(\.hasKeptPreview), tapped: url,
                    // A stand-in either way: the viewer swaps in the
                    // original, or for a kept preview the preview decoded
                    // at its own size rather than the thread's.
                    initial: ViewerImage(image: shown, pixelSize: attachment.pixelSize,
                                         animation: imageCache.animation(blobRef), isPreview: true),
                    deps: deps, session: session))
                return
            }
            fetchingBlobRefs.insert(blobRef)
            Task {
                defer { fetchingBlobRefs.remove(blobRef) }
                let sized: SizedImage
                if attachment.hasKeptPreview {
                    guard case .data(let small) = await media.thumbnailOutcome(for: url, maxPixel: ImageGalleries.previewMaxPixel) else { return }
                    sized = small
                } else {
                    guard let original = await media.sizedImage(for: url) else { return }
                    sized = original
                }
                // A thread image that never loaded shows once it has been
                // fetched for the viewer.
                if imageCache[blobRef] == nil {
                    imageCache.store(blobRef, image: sized.image, animation: sized.animation)
                }
                attachmentPreview = .image(ImageGalleries.urls(
                    all.map { mediaURL(for: $0.blobRef) }, names: all.map(\.name), expired: all.map(isGone),
                    previewOnly: all.map(\.hasKeptPreview), tapped: url,
                    initial: ViewerImage(image: sized.image, pixelSize: sized.pixelSize, animation: sized.animation),
                    deps: deps, session: session))
            }
        } else {
            download(attachment)
        }
    }

    /// The markdown preview's Download: the file path a tap on it took
    /// before the preview existed.
    private func downloadMarkdown(_ request: MarkdownPreviewRequest) {
        let all = (viewModel?.item?.attachments ?? []) + (viewModel?.threadComments.flatMap(\.attachments) ?? [])
        guard let attachment = all.first(where: { $0.blobRef == request.blobRef }) else { return }
        download(attachment)
    }

    /// Fetches a non-image attachment to a temp file and presents it in
    /// the file preview sheet, or with `share` in the share sheet.
    private func download(_ attachment: TrackerAttachment, share: Bool = false) {
        guard let deps else { return }
        let blobRef = attachment.blobRef
        guard !fetchingBlobRefs.contains(blobRef) else { return }
        let url = mediaURL(for: blobRef)
        let media = deps.mediaService(for: session)
        let name = attachment.name.isEmpty ? attachment.blobRef : attachment.name
        // Reuse a temp file already written for this blobRef instead of
        // spending a network round trip re-fetching bytes we already
        // have on disk (fix wave part 2, C2/I9) — checked BEFORE
        // starting the fetch, so a cache hit never touches the network.
        if let cached = AttachmentTempFiles.existingFile(name: name, blobRef: blobRef) {
            attachmentPreview = share ? .share(cached) : .file(cached, filename: name)
            return
        }
        fetchingBlobRefs.insert(blobRef)
        Task {
            defer { fetchingBlobRefs.remove(blobRef) }
            guard let data = await media.fetchBytes(mxcURL: url) else { return }
            // `AttachmentTempFiles.write` (fix wave, item H) — the
            // shared path-traversal-safe, collision-safe temp-file
            // writer `ChatViewModel` itself now delegates to, instead
            // of a hand-rolled `appendingPathComponent(name)` that
            // trusted a server-supplied filename raw. do/catch: a
            // write failure surfaces via `vm.error` and never presents
            // a preview over a file that doesn't exist.
            do {
                let dest = try AttachmentTempFiles.write(data, name: name, blobRef: blobRef)
                attachmentPreview = share ? .share(dest) : .file(dest, filename: name)
            } catch {
                viewModel?.error = error.localizedDescription
            }
        }
    }

    /// The chat composer's photo path (`ComposerView`'s `photoItem`
    /// handler): resolve the picker's transferable data, pick a real
    /// extension from `supportedContentTypes` (never trust the abstract
    /// PHAsset identifier), and stage it in the reply's tray — it leaves
    /// with the reply on Send, not on its own.
    private func attachPickedPhoto(_ item: PhotosPickerItem, vm: ItemDetailViewModel) async {
        defer { photoItem = nil }
        do {
            guard let data = try await item.loadTransferable(type: Data.self) else {
                vm.reportAttachmentError("Couldn't load that item. If it's stored in iCloud, try downloading it first.")
                return
            }
            let ext = ComposerView.pickedExtension(for: item.supportedContentTypes)
            await ComposerView.stagePhotoData(data, to: ComposerView.photoTempURL(ext: ext), viewModel: vm)
        } catch {
            vm.reportAttachmentError(error.localizedDescription)
        }
    }

    /// The mic stays on screen while recording, so a second press finishes
    /// and sends the note (`press`) rather than starting another.
    /// The delivery closure holds the view model, so the note is posted to
    /// this item even after its page has gone. It takes the reply's typed
    /// text and tray with it, as one comment (`sendVoiceNote`).
    private func startRecording(_ vm: ItemDetailViewModel) async {
        let target = VoiceNoteSession.Target(kind: .item(itemID), title: vm.item?.title ?? "this item")
        do {
            try await voiceNotes.press(target) { [vm] url, _ in await vm.sendVoiceNote(url: url) }
        } catch {
            vm.error = error.localizedDescription
        }
    }

    /// The composer's send: while this item's note records, it finishes
    /// the note, which goes out with the typed text and the tray as one
    /// comment (`sendVoiceNote`); it never sends the text alone and leaves
    /// the note running.
    private func sendReply(_ vm: ItemDetailViewModel) {
        switch voiceNotes.composerSend(for: .item(itemID)) {
        case .note: voiceNotes.stopAndSend()
        case .wait: break
        case .draft: Task { await vm.submitComment() }
        }
    }

    /// The note recording for this item, as the reply composer shows it.
    private var replyVoiceNote: ItemCommentVoiceNoteState {
        switch voiceNotes.composerSend(for: .item(itemID)) {
        case .note: .recording
        case .wait: .starting
        case .draft: .none
        }
    }

    /// Which microphone the note records from, and the pick.
    private var microphoneMenu: some View {
        MicrophoneMenu(current: voiceNotes.recorder.microphone,
                       available: voiceNotes.recorder.availableMicrophones(),
                       preferredID: voiceNotes.recorder.preferredMicrophoneID,
                       defaultTitle: nil,
                       onSelect: { voiceNotes.recorder.selectMicrophone($0) })
    }

    private func recordingBar(start: Date?) -> some View {
        ItemVoiceNoteBar(start: start, onCancel: { voiceNotes.cancel() }) { microphoneMenu }
    }

    /// Small fetch-in-progress banner for a file-attachment tap (fix wave
    /// part 2, C2/I9). `AttachmentFile`/`AttachmentImage` are DesignSystem
    /// leaf views with no per-row loading state to wire up — this is a
    /// standalone overlay, same slot as `recordingBar`, rather than a
    /// disabled/spinner state on the tapped row itself.
    private var fetchingBar: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text("Opening attachment…").font(.footnote).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.bar, in: Capsule())
        .padding(.bottom, 8)
    }
}

/// Minimal press-to-record UI — `ComposerView`'s own recording bar is
/// entangled with its composer state (draft text, staged-attachment tray)
/// closely enough that reusing it directly would drag that coupling into
/// the tracker; this is a standalone bar over the same `VoiceRecorder` seam
/// instead. With no `start` the microphone is still coming up. It has no
/// send of its own: the composer's send, just below, sends the note with the
/// text, so there is one send rather than two that did different things.
struct ItemVoiceNoteBar<MicrophonePicker: View>: View {
    let start: Date?
    let onCancel: () -> Void
    @ViewBuilder let microphone: () -> MicrophonePicker

    var body: some View {
        HStack(spacing: 12) {
            Circle().fill(start == nil ? Color.secondary : Color.red).frame(width: 10, height: 10)
            VStack(alignment: .leading, spacing: 2) {
                if let start {
                    Text(start, style: .timer).monospacedDigit().foregroundStyle(.primary)
                } else {
                    Text("Starting microphone…").foregroundStyle(.secondary)
                }
                microphone()
            }
            Spacer()
            Button("Cancel", action: onCancel).foregroundStyle(.secondary)
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(.bar)
    }
}
