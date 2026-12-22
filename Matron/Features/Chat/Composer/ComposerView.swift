import SwiftUI
import PhotosUI
import UniformTypeIdentifiers
import MatronChat
import MatronDesignSystem
import MatronModels
import MatronViewModels

/// iOS message composer. Stacks an optional `SlashCommandPalette` on top of
/// a single-line-but-growing `TextField`, with the `AttachmentPicker` and
/// the send button on either side. PhotosPicker selections and file-importer
/// URLs both route through `ComposerViewModel.attachFiles(_:)`, which
/// already dispatches to `sendImage` / `sendFile` based on MIME prefix
/// (`MatronShared/Sources/ViewModels/ComposerViewModel.swift`).
struct ComposerView: View {
    @State var viewModel: ComposerViewModel
    /// The message field's focus: a Reply puts the caret in it.
    @FocusState private var fieldFocused: Bool
    @State private var photoItem: PhotosPickerItem?
    @State private var showPhotosPicker = false
    @State private var showFileImporter = false
    /// What the app-wide recording indicator calls this conversation.
    var voiceNoteTitle: String = "this conversation"
    /// The app's one voice-note recording (`VoiceNoteSession`), injected by
    /// the shell so a note survives this composer leaving the screen.
    /// Composers built outside the shell (tests, previews) fall back to a
    /// private session.
    @Environment(VoiceNoteSession.self) private var injectedVoiceNotes: VoiceNoteSession?
    @State private var fallbackVoiceNotes = VoiceNoteSession()
    /// This composer's identity in `VoiceNoteSession.ownerAppeared`.
    @State private var voiceSurfaceID = UUID()

    private var voiceNotes: VoiceNoteSession { injectedVoiceNotes ?? fallbackVoiceNotes }
    private var voiceTarget: VoiceNoteSession.Target {
        .init(kind: .conversation(viewModel.roomID), title: voiceNoteTitle)
    }

    /// The text field's padding (all edges). Named so the single-line
    /// height below stays tied to it: if the padding changes, the
    /// accessory-button height follows.
    private static let inputPadding: CGFloat = 8

    /// Rendered height of a one-line input: the body font's line height
    /// plus the field's vertical padding top and bottom. The plus, mic,
    /// and send buttons pin their icon containers to this so they sit
    /// centred against a single-line field (the HStack stays `.bottom`
    /// aligned, so on a grown multi-line field they drop to the bottom
    /// edge). Mirrors `MacComposerView.singleLineInputHeight`.
    private static var singleLineInputHeight: CGFloat {
        let body = UIFont.preferredFont(forTextStyle: .body)
        return ceil(body.lineHeight) + inputPadding * 2
    }

    /// Mirrors `ComposerViewModel.send()`'s own no-op guard so the send
    /// button is never active for something `send()` would ignore.
    /// Delegates to `canSend` rather than re-deriving it: a staged
    /// attachment is a sendable message with no text at all, and having the
    /// view decide that separately is how the two drift apart.
    /// `internal` so `ComposerViewBindingTests` can assert this matches
    /// `send()`'s behaviour without scraping SwiftUI internals.
    var isSendable: Bool { viewModel.canSend }

    var body: some View {
        VStack(spacing: 0) {
            if viewModel.showPalette {
                SlashCommandPalette(
                    commands: viewModel.filteredCommands,
                    suggestions: viewModel.paletteSuggestions,
                    onSelect: { cmd in viewModel.selectCommand(cmd) },
                    onSelectSuggestion: { suggestion in viewModel.selectSuggestion(suggestion) }
                )
                .padding(.horizontal)
                .padding(.bottom, 4)
            }

            // Send / attachment / voice-note failures all funnel into
            // `sendError` (see `ComposerViewModel.reportAttachmentError`),
            // but until now nothing rendered it — a failed send left the
            // user staring at a composer that silently did nothing. Sits
            // above the input, same as the palette, so it doesn't shift
            // the rest of the chat.
            if let sendError = viewModel.sendError {
                ComposerErrorBanner(message: sendError) {
                    viewModel.dismissSendError()
                }
            }

            // Determinate upload feedback: on a slow uplink a multi-MB
            // screenshot otherwise spends many seconds behind a bare
            // disabled send button, which reads as the app hanging.
            if let upload = viewModel.uploadProgress {
                UploadProgressBar(label: upload.label, fraction: upload.fraction)
            }

            if voiceNotes.isRecording(for: voiceTarget.kind), let start = voiceNotes.recordingStart {
                recordingBar(start: start)
            } else if voiceNotes.isStarting(for: voiceTarget.kind) {
                recordingBar(start: nil)
            } else {
                composerBar
            }
        }
        .onChange(of: photoItem) { _, newItem in
            guard let newItem else { return }
            Task {
                // Photo path: the picker hands back transferable Data; we
                // materialise it to a temporary URL so we can reuse
                // `attachFiles(_:)` (which keys MIME off the path
                // extension). The previous impl tried to parse a filename
                // out of `itemIdentifier`, but that value is a PHAsset
                // local identifier (UUID-shaped) — never a URL — so the
                // fallback `"photo.jpg"` always won and HEIC / PNG
                // selections were sent as `image/jpeg`. We instead pick
                // the best file extension from the item's
                // `supportedContentTypes`, which the picker populates
                // accurately (HEIC for HEIC, PNG for PNG, …).
                // Surface load failures via `reportAttachmentError` instead
                // of silently dropping the selection — the previous `try?`
                // swallowed iCloud-not-downloaded / corrupt-asset / unsupported-
                // format errors and the user got no feedback (bugbot caught it).
                do {
                    if let data = try await newItem.loadTransferable(type: Data.self) {
                        let ext = ComposerView.pickedExtension(for: newItem.supportedContentTypes)
                        let tmp = ComposerView.photoTempURL(ext: ext)
                        await ComposerView.stagePhotoData(data, to: tmp, viewModel: viewModel)
                    } else {
                        viewModel.reportAttachmentError("Couldn't load that item. If it's stored in iCloud, try downloading it first.")
                    }
                } catch {
                    viewModel.reportAttachmentError(error.localizedDescription)
                }
                photoItem = nil
            }
        }
        // Presented HERE, not from the plus menu's row: a PhotosPicker
        // inside a Menu never appears (the menu's dismissal takes its
        // presentation context with it). `photoLibrary: .shared()` is
        // required for `PhotosPickerItem.supportedContentTypes` to be
        // populated — without it every selection falls back to jpg and
        // HEIC/PNG are mislabelled `image/jpeg`. Videos are included so
        // screen recordings (which land in the photo library) can be sent —
        // the bridge extracts timestamped key frames for claude; the same
        // supportedContentTypes flow labels them mov/mp4 → video/* mime.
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
            switch result {
            case .success(let urls):
                // URLs from `fileImporter` are security-scoped on physical
                // devices; reading them without
                // `startAccessingSecurityScopedResource()` returns
                // permission-denied errors that the previous `try?` was
                // silently swallowing. We materialise the bytes here, then
                // hand the staged temporary URL to `attachFiles(_:)`.
                Task { await ComposerView.stageAndAttach(urls, into: viewModel) }
            case .failure(let error):
                viewModel.reportAttachmentError(error.localizedDescription)
            }
        }
        // Restore any draft the user typed in this room earlier in the
        // session. `.task` runs on view appear; the per-room cache
        // survives navigation but resets on app quit (mirrors
        // `ChatScrollPositionMemory`). Only restores on a fresh, empty
        // composer so we don't clobber a slash-command selection that
        // already populated `input` synchronously above the timeline.
        .task {
            if viewModel.input.isEmpty,
               let draft = ComposerDraftMemory.retrieve(roomID: viewModel.roomID) {
                viewModel.input = draft
            }
        }
        // Capture whatever is in the composer when this view leaves the
        // hierarchy (back-nav to chat list, sheet dismiss, etc.). Empty
        // input clears the entry inside `store(roomID:text:)` so a sent
        // composer doesn't ghost text into the next visit.
        .onDisappear {
            ComposerDraftMemory.store(roomID: viewModel.roomID, text: viewModel.input)
            // Leaving the chat drops a Reply's wish for the caret (made while
            // a voice note had the field): it must not land on a later visit.
            viewModel.fieldFocusTaken()
            // A recording carries on without this composer:
            // the app-wide indicator takes over its controls.
            voiceNotes.ownerDisappeared(voiceSurfaceID)
        }
        .onAppear { voiceNotes.ownerAppeared(voiceSurfaceID, kind: voiceTarget.kind) }
    }

    /// The normal composer row: plus (attach) on the left, growing text
    /// field, then the mic and the send button (greyed out until there's
    /// something to send). The plus + mic are gated on `mediaAvailable` —
    /// the same one-flag gate the attach button already used — so both
    /// media surfaces disappear together if the server-side whitelist is
    /// ever turned back off.
    private var composerBar: some View {
        VStack(spacing: 0) {
            // Reply with a quote: the quotes this message will open with.
            QuoteChipTray(quotes: viewModel.quotes, lineLimit: 1) { viewModel.removeQuote($0) }
            if let notice = viewModel.quoteNotice {
                Text(notice)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.top, 4)
            }
            // Above the input, so what's about to be sent sits next to the
            // words being written about it.
            AttachmentTray(attachments: viewModel.stagedAttachments) { id in
                viewModel.removeAttachment(id: id)
            }
            inputRow
        }
        // Pull the composer down to hide the keyboard and get the screen
        // back for reading — the timeline's own interactive dismissal
        // covers the other gesture (dragging the chat down through it).
        .dragDownDismissesKeyboard()
    }

    private var inputRow: some View {
        HStack(alignment: .bottom, spacing: 4) {
            if ComposerViewModel.mediaAvailable {
                AttachmentPicker(showPhotosPicker: $showPhotosPicker,
                                 showFileImporter: $showFileImporter)
                    .frame(height: Self.singleLineInputHeight)
            }

            TextField("Message…", text: $viewModel.input, axis: .vertical)
                .lineLimit(1...8)
                .focused($fieldFocused)
                // A Reply puts the caret here, ready for the answer.
                .onChange(of: viewModel.wantsFieldFocus, initial: true) { _, wants in
                    guard wants else { return }
                    fieldFocused = true
                    viewModel.fieldFocusTaken()
                }
                .accessibilityIdentifier("composer.field")
                .padding(Self.inputPadding)
                .background(.regularMaterial)
                .clipShape(RoundedRectangle(cornerRadius: 16))
                // Lets the field accept pasted photos and files (it only
                // offers Paste for text on its own). Sits in a background so
                // it lands as a sibling of the field's backing text view,
                // which is what it goes looking for.
                .background(ComposerPasteSupport(viewModel: viewModel))

            // The mic stays beside a draft: a voice note
            // takes the typed text and the tray with it, as one message.
            // Send sits beside it throughout, greyed out until there's
            // something to send: swapping one for the other made the field
            // change width on the first typed character.
            if ComposerViewModel.mediaAvailable {
                Button {
                    Task { await startRecording() }
                } label: {
                    Image(systemName: "mic")
                        .font(.title2)
                        .foregroundStyle(.matronSecondary)
                        .frame(height: Self.singleLineInputHeight)
                }
                .disabled(viewModel.isSending)
                .accessibilityLabel("Record a voice note")
                .accessibilityIdentifier("composer.mic")
            }
            Button {
                Task { await viewModel.send() }
            } label: {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.title)
                    .foregroundStyle(isSendable ? Color.accentColor : Color.matronSecondaryLabel)
                    .frame(height: Self.singleLineInputHeight)
            }
            .disabled(!isSendable || viewModel.isSending)
            .accessibilityIdentifier("composer.send")
            .padding(.trailing, 4)
        }
        .padding()
    }

    /// Which microphone the note records from, and the pick.
    private var microphoneMenu: some View {
        MicrophoneMenu(current: voiceNotes.recorder.microphone,
                       available: voiceNotes.recorder.availableMicrophones(),
                       preferredID: voiceNotes.recorder.preferredMicrophoneID,
                       defaultTitle: nil,
                       onSelect: { voiceNotes.recorder.selectMicrophone($0) })
    }

    /// The recording pill shown in place of the composer while a voice note
    /// is being captured: a pulsing red dot, live elapsed time, a Cancel
    /// affordance, and a prominent stop-and-send button. With no `start`
    /// the microphone is still coming up: a grey dot and "Starting
    /// microphone…", nothing to send yet.
    private func recordingBar(start: Date?) -> some View {
        HStack(spacing: 12) {
            Circle()
                .fill(start == nil ? Color.secondary : Color.red)
                .frame(width: 10, height: 10)
            VStack(alignment: .leading, spacing: 2) {
                if let start {
                    Text(start, style: .timer)
                        .monospacedDigit()
                        .foregroundStyle(.primary)
                } else {
                    Text("Starting microphone…")
                        .foregroundStyle(.matronSecondary)
                }
                microphoneMenu
            }
            Spacer()
            Button("Cancel") { voiceNotes.cancel() }
                .foregroundStyle(.matronSecondary)
            Button {
                stopRecordingAndSend()
            } label: {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.title)
                    .foregroundStyle(start == nil ? Color.matronSecondaryLabel : Color.accentColor)
            }
            .disabled(start == nil)
        }
        .padding()
    }

    /// Starts a note for this conversation, surfacing permission / hardware
    /// failures — and a note already recording elsewhere — through the same
    /// `sendError` channel the composer already uses for send and
    /// attachment errors. The delivery closure holds the view model, so the
    /// note reaches this conversation however far the user has wandered.
    private func startRecording() async {
        do {
            try await voiceNotes.start(voiceTarget) { [viewModel] url, duration in
                await viewModel.sendVoiceNote(url: url, duration: duration)
            }
        } catch {
            viewModel.reportAttachmentError(error.localizedDescription)
        }
    }

    private func stopRecordingAndSend() {
        voiceNotes.stopAndSend()
    }

    /// Picks the best filename extension for a `PhotosPickerItem`'s
    /// `supportedContentTypes`. The first type whose preferred extension
    /// is concrete (heic / png / mov / …) wins, which keeps selections in
    /// their native format instead of always being relabelled JPEG. When
    /// only abstract types are declared (`public.movie` / `public.video`
    /// have no preferred extension), the fallback must still respect the
    /// item's class: a movie labelled `.jpg` would take the image route —
    /// `isImage`, `sendImage`, a main-thread full-file preview load — with
    /// video bytes. `static internal` so `ComposerViewBindingTests` can
    /// assert both fallbacks.
    static func pickedExtension(for types: [UTType]) -> String {
        for type in types {
            if let ext = type.preferredFilenameExtension { return ext }
        }
        let isMovie = types.contains { $0.conforms(to: .movie) || $0.conforms(to: .video) }
        return isMovie ? "mov" : "jpg"
    }

    /// Builds a unique temporary URL for a `PhotosPicker` selection. The
    /// previous fixed `"photo.\(ext)"` filename collided when the user
    /// picked two photos of the same type in quick succession — the
    /// second `data.write(to:)` clobbered the first file before
    /// `attachFiles(_:)` had finished reading it. Including a `UUID`
    /// guarantees each selection lands at its own URL. `static internal`
    /// so `ComposerViewBindingTests` can assert the uniqueness.
    static func photoTempURL(ext: String) -> URL {
        let filename = "photo-\(UUID().uuidString).\(ext)"
        return FileManager.default.temporaryDirectory.appendingPathComponent(filename)
    }

    /// Builds a unique temporary URL for a staged `fileImporter` selection.
    /// The previous impl appended `url.lastPathComponent` directly, so two
    /// source files with the same filename (different parent dirs) wrote
    /// to the same temp path — the second `data.write(to:)` clobbered the
    /// first before `attachFiles(_:)` had finished reading it. Embedding a
    /// `UUID` per selection guarantees distinct paths. `static internal`
    /// so `ComposerViewBindingTests` can assert the uniqueness directly.
    /// Mirrors `photoTempURL(ext:)` (round-2 fix #4). Forwards to
    /// `PastedAttachment.stagingURL(forName:)` so a staged pick and a staged
    /// paste can't drift apart on naming.
    static func stagedTempURL(for source: URL) -> URL {
        PastedAttachment.stagingURL(forName: source.lastPathComponent)
    }

    /// Writes `data` to `tmp` and hands the resulting URL to the tray
    /// (`AttachmentStaging.attachFiles(_:)` — the chat composer's, or a
    /// tracker item reply's, which shares this path). On write failure, surfaces the
    /// real error via `reportAttachmentError(_:)` and skips the attach
    /// call — the previous `try? data.write(to: tmp)` silently swallowed
    /// disk-full / quota / sandbox-denial failures, then proceeded to
    /// `attachFiles`, which `Data(contentsOf:)`-failed with a confusing
    /// "No such file" instead of the original cause. `@MainActor` because
    /// `ComposerViewModel.reportAttachmentError(_:)` is main-actor-isolated.
    /// `static internal` so `ComposerViewBindingTests` can exercise the
    /// success and failure branches without rendering the SwiftUI view.
    @MainActor
    static func stagePhotoData(
        _ data: Data,
        to tmp: URL,
        viewModel: any AttachmentStaging
    ) async {
        do {
            try data.write(to: tmp)
            // `tmp` is ours: the tray takes it over rather than copying it
            // and leaving it behind.
            await viewModel.attachTemporaryFiles([tmp])
        } catch {
            viewModel.reportAttachmentError(error.localizedDescription)
        }
    }

    /// Reads each security-scoped URL into a temporary file so
    /// `ComposerViewModel.attachFiles(_:)` can read it without needing the
    /// scope (which only the `fileImporter` callback owns). Surfaces read
    /// errors via the view model instead of dropping them.
    ///
    /// The View owns the security-scoped wrap because the `Data(contentsOf:)`
    /// of the *original* URL has to happen inside the start/stop window —
    /// this is the only call site that touches a security-scoped URL.
    /// `attachFiles(_:)` no longer wraps because everything reaching it
    /// from this path is a temp URL we wrote ourselves (not security-scoped),
    /// and the Mac drop-delegate path passes URLs the sandbox already
    /// grants transparent read access to. Avoiding the redundant inner
    /// wrap keeps the scope contract on a single owner per call.
    ///
    /// Static over `AttachmentStaging` so a tracker item's reply composer
    /// (`ItemDetailHost`) stages its picks and drops through this same path.
    ///
    /// `maxBytes` (the tracker's upload cap; chat has none) is checked
    /// inside the security scope BEFORE the read, so an oversized pick is
    /// refused without first pulling the whole file into memory on the
    /// main thread.
    @MainActor
    static func stageAndAttach(_ urls: [URL], into viewModel: any AttachmentStaging,
                               maxBytes: Int? = nil,
                               oversizeMessage: (String) -> String = { _ in "" }) async {
        var staged: [URL] = []
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            if let maxBytes,
               let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int,
               size > maxBytes {
                viewModel.reportAttachmentError(oversizeMessage(url.lastPathComponent))
                continue
            }
            do {
                let data = try Data(contentsOf: url)
                let tmp = ComposerView.stagedTempURL(for: url)
                try data.write(to: tmp)
                staged.append(tmp)
            } catch {
                viewModel.reportAttachmentError(error.localizedDescription)
            }
        }
        if !staged.isEmpty {
            // The temp copies are ours: the tray takes them over.
            await viewModel.attachTemporaryFiles(staged)
        }
    }
}

/// Dismissible strip for `ComposerViewModel.sendError`: surfaces send,
/// attachment, and voice-note failures that previously had a recording
/// spot (`sendError`) but nothing rendering it. Styled after the chat
/// timeline's own error banner (`ChatView`'s `viewModel.error` strip) so
/// the two read as the same "the app is telling you something" vocabulary,
/// but sits directly above the input rather than the timeline, and adds a
/// tap-to-dismiss control the timeline banner doesn't need (that one
/// clears itself when the stream recovers).
private struct ComposerErrorBanner: View {
    let message: String
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            // No `.accessibilityElement(children: .combine)` here: combining
            // would merge this text into the dismiss button's element,
            // leaving the button's own "Dismiss error" label unreachable
            // and dismiss unverifiable via VoiceOver. Each control stays an
            // independent accessibility element instead.
            Text(message)
                .font(.callout)
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityLabel("Composer error: \(message)")
            Button(action: onDismiss) {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.white)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss error")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.red.opacity(0.9))
    }
}
