#if os(macOS)
import XCTest
import SwiftUI
import UniformTypeIdentifiers
@testable import MatronMac
import MatronChat
import MatronDesignSystem
import MatronEvents
import MatronModels
import MatronViewModels

/// Local fake mirroring `FakeTimelineService` from
/// `MatronShared/Tests/ViewModelTests/`. The Mac test target is
/// self-contained — it doesn't pull the shared test fakes (those live in
/// the test target, not the shipped library).
private final class FakeTimelineForChat: TimelineService, @unchecked Sendable {
    var sentImages: [(filename: String, mime: String, sizeBytes: Int)] = []
    var sentFiles: [(filename: String, mime: String, sizeBytes: Int)] = []

    func items() -> AsyncThrowingStream<[TimelineItem], Error> {
        AsyncThrowingStream { $0.finish() }
    }
    func sendText(_ body: String, inReplyTo: String?) async throws {}
    func sendButtonResponse(selectedValues: [String], inReplyTo promptEventID: String) async throws {}
    func sendImage(_ data: Data, filename: String, mimeType: String, caption: String?) async throws {
        sentImages.append((filename, mimeType, data.count))
    }
    func sendFile(_ data: Data, filename: String, mimeType: String, caption: String?) async throws {
        sentFiles.append((filename, mimeType, data.count))
    }
    func paginateBackward(requestSize: UInt16) async throws -> Bool { false }
    func markAsRead() async throws {}
}

private final class FakeMediaForChat: MediaService, @unchecked Sendable {
    func image(for mxc: URL) async -> Data? { nil }
}

/// Minimal `ChatService` fake for building a `SubChatStripViewModel` in the
/// view-construction test. Only `children(of:)` is exercised; the rest are
/// inert stubs.
private final class FakeChatForSubStrip: ChatService, @unchecked Sendable {
    func chatSummaries() -> AsyncThrowingStream<[ChatSummary], Error> {
        AsyncThrowingStream { $0.finish() }
    }
    func children(of parentConvoID: String) -> AsyncStream<[SubChatSummary]> {
        AsyncStream { $0.finish() }
    }
    func forceSnapshot() async throws {}
}

@MainActor
final class MacChatViewTests: XCTestCase {

    /// SwiftUI's `DropInfo` is a struct with no public init, so we can't
    /// drive `performDrop(info:)` from a unit test. Instead we cover the
    /// URL-handling logic the delegate factors out:
    /// `ComposerDropDelegate.loadURL(from:)`. That's the only branch with
    /// real logic — the `performDrop` body itself is `getProviders →
    /// loadURL × N → composer.attachFiles`.
    func test_loadURL_returnsURL_fromItemProvider() async {
        let url = URL(fileURLWithPath: "/tmp/test.png")
        let provider = NSItemProvider()
        provider.registerObject(url as NSURL, visibility: .all)
        let resolved = await ComposerDropDelegate.loadURL(from: provider)
        if case .success(let resolvedURL) = resolved {
            XCTAssertEqual(resolvedURL.lastPathComponent, "test.png")
        } else {
            XCTFail("Expected .success(URL), got \(resolved)")
        }
    }

    /// Empty provider → failure (QA finding #9). Previously the helper
    /// silently returned nil for both "no URL" and "load failed", so the
    /// composer banner never surfaced when a drop failed. Now an empty
    /// provider routes through the typed `ComposerDropError`.
    func test_loadURL_returnsFailure_forEmptyProvider() async {
        let provider = NSItemProvider()
        let resolved = await ComposerDropDelegate.loadURL(from: provider)
        if case .failure = resolved {
            // expected
        } else {
            XCTFail("Expected .failure, got \(resolved)")
        }
    }

    /// The classification rule behind `ComposerTextView`'s drag-type
    /// filtering: file/image/media flavors fall through to the chat
    /// column's drop target ("Drop here to add"), text flavors stay with
    /// the text view so dragging text into the composer keeps working.
    func test_isAttachmentDragType_classifiesFileAndImageFlavors() {
        // Must fall through to the attachment drop target.
        XCTAssertTrue(ComposerTextView.isAttachmentDragType(.fileURL))
        XCTAssertTrue(ComposerTextView.isAttachmentDragType(.tiff))
        XCTAssertTrue(ComposerTextView.isAttachmentDragType(.png))
        XCTAssertTrue(ComposerTextView.isAttachmentDragType(
            .init("NSFilenamesPboardType")))
        XCTAssertTrue(ComposerTextView.isAttachmentDragType(
            .init("com.apple.pasteboard.promised-file-url")))
        XCTAssertTrue(ComposerTextView.isAttachmentDragType(
            .init("Apple PNG pasteboard type")))
        XCTAssertTrue(ComposerTextView.isAttachmentDragType(
            .init(UTType.mpeg4Movie.identifier)))
        XCTAssertTrue(ComposerTextView.isAttachmentDragType(
            .init(UTType.pdf.identifier)))
        // Must stay with the text view.
        XCTAssertFalse(ComposerTextView.isAttachmentDragType(.string))
        XCTAssertFalse(ComposerTextView.isAttachmentDragType(.rtf))
        XCTAssertFalse(ComposerTextView.isAttachmentDragType(
            .init(UTType.utf8PlainText.identifier)))
    }

    /// Pins the invariant behind bugbot's PR #86 finding: any modern
    /// flavor the input field declines must be one the chat column
    /// accepts — a flavor declined by `ComposerTextView` and rejected by
    /// `ComposerDropDelegate.acceptedTypes` would make the drag go dead
    /// (no insertion, no attachment, no overlay).
    func test_columnAcceptsEverythingTheComposerDeclines() {
        let modernFlavors: [UTType] = [
            .fileURL, .png, .tiff, .jpeg, .gif, .heic, .webP,
            .mpeg4Movie, .quickTimeMovie, .avi,
            .mp3, .wav, .mpeg4Audio,
            // The modern identities of the legacy flavors the composer
            // strips ("Apple PDF pasteboard type", "Apple PICT pasteboard
            // type", QuickTime 'moov') — legacy raw strings have no
            // UTType, so their modern equivalents stand in here.
            .pdf, .init("com.apple.pict")!, .init("com.apple.quicktime-movie")!,
        ]
        for flavor in modernFlavors {
            guard ComposerTextView.isAttachmentDragType(.init(flavor.identifier)) else { continue }
            XCTAssertTrue(
                ComposerDropDelegate.acceptedTypes.contains { flavor.conforms(to: $0) },
                "\(flavor.identifier) is declined by the composer but not accepted by the chat column")
        }
    }

    /// A provider with no URL representation — an image dragged off a web
    /// page arrives as raw data — must resolve through the
    /// `PastedAttachment.stage` fallback to a readable temp file rather
    /// than failing (bugbot, PR #86: the input field declines these
    /// flavors now, so the column has to land them).
    func test_loadURL_stagesDataOnlyProvider() async throws {
        let payload = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        let provider = NSItemProvider()
        provider.registerDataRepresentation(
            forTypeIdentifier: UTType.png.identifier, visibility: .all
        ) { completion in
            completion(payload, nil)
            return nil
        }
        let resolved = await ComposerDropDelegate.loadURL(from: provider)
        switch resolved {
        case .success(let url):
            XCTAssertEqual(try Data(contentsOf: url), payload)
            try? FileManager.default.removeItem(at: url)
        case .failure(let error):
            XCTFail("Expected staged temp URL, got \(error)")
        }
    }

    /// A live `ComposerTextView` must not declare file/image drag
    /// flavors — any it declares get handled as a text insertion,
    /// swallowing drops over the input field before the chat column's
    /// `.onDrop` (and its "Drop here to add" overlay) could react.
    /// `acceptableDragTypes` is the surface AppKit's drag registration
    /// derives from (the modern text system leaves
    /// `registeredDraggedTypes` empty, so that's not assertable). Text
    /// flavors must survive so text drags still insert.
    func test_composerTextView_acceptsTextButNotFileDragTypes() {
        let textView = ComposerTextView()
        textView.isEditable = true
        let acceptable = textView.acceptableDragTypes
        XCTAssertFalse(acceptable.isEmpty,
                       "Text drags should still be accepted")
        let leaked = acceptable.filter { ComposerTextView.isAttachmentDragType($0) }
        XCTAssertTrue(leaked.isEmpty,
                      "File/image drag flavors leaked into acceptance: \(leaked)")
        XCTAssertTrue(
            acceptable.contains { $0.rawValue.contains("String")
                || UTType($0.rawValue)?.conforms(to: .text) == true },
            "Plain-text drags must keep working in the composer, got: \(acceptable)")
    }

    /// `⇧⌘K` toggles the slash palette open without typing `/`. The view
    /// wires `palettePinnedOpen.toggle()` to a hidden button with
    /// `.keyboardShortcut("k", modifiers: [.command, .shift])`; here we verify the
    /// model surface honours the toggle as `MacChatView` expects.
    func test_palettePinnedOpen_togglesPalette() {
        let composer = ComposerViewModel(roomID: "!test:s", timeline: FakeTimelineForChat(),
                                          commands: BotCommandCatalog.claudeBridge)
        XCTAssertFalse(composer.showPalette)
        composer.palettePinnedOpen = true
        XCTAssertTrue(composer.showPalette)
        composer.palettePinnedOpen = false
        XCTAssertFalse(composer.showPalette)
    }

    /// Constructing the view exercises the @State + binding wiring at
    /// compile time; the body itself isn't rendered in this unit test
    /// (no host scene).
    func test_view_compiles_withChatViewModel_andComposerViewModel() {
        let timeline = FakeTimelineForChat()
        let chatVM = ChatViewModel(roomID: "!r:s", timeline: timeline, media: FakeMediaForChat())
        let composerVM = ComposerViewModel(roomID: "!test:s", timeline: timeline, commands: [])
        let stripVM = SubChatStripViewModel(chat: FakeChatForSubStrip(), parentConvoID: "!r:s")
        let view = MacChatView(
            viewModel: chatVM,
            composerVM: composerVM,
            stripViewModel: stripVM,
            subChatProvider: { _ in (chatVM, stripVM) },
            chatTitle: "Hello"
        )
        XCTAssertEqual(view.chatTitle, "Hello")
    }

    /// Spec §3, shell → local: a restored route lands on the chat view's
    /// local states; a route the local states already describe changes
    /// nothing (so the local → shell echo cannot loop).
    func test_localState_appliesARouteFromTheShell() {
        let pushed = MacChatView.localState(applying: .items(path: ["it_9"]), path: [])
        XCTAssertTrue(pushed.itemsOpen)
        XCTAssertEqual(pushed.path, ["it_9"])
        XCTAssertNil(pushed.subChatID, "the items pane and a sub-chat share one slot")

        let child = MacChatView.localState(applying: .subChat(id: "s2"), path: ["it_9"])
        XCTAssertFalse(child.itemsOpen, "a sub-chat closes the pane")
        XCTAssertEqual(child.subChatID, "s2")
        XCTAssertEqual(child.path, ["it_9"], "closing the pane keeps its stack for a later reopen, as today")

        let closed = MacChatView.localState(applying: nil, path: ["it_9"])
        XCTAssertFalse(closed.itemsOpen)
        XCTAssertNil(closed.subChatID)
        XCTAssertEqual(closed.path, ["it_9"])
    }

    /// Every route survives the round trip through the local states, so
    /// the local → shell mirror of an applied route is the route itself
    /// and the echo is a no-op (PR #233 review C1).
    func test_localState_roundTripsThroughFrom() {
        let routes: [MacChatPaneRoute?] = [nil, .items(path: []), .items(path: ["a", "b"]), .subChat(id: "s1"),
                                           .room(id: "r1")]
        for route in routes {
            let local = MacChatView.localState(applying: route, path: ["kept"])
            XCTAssertEqual(MacChatPaneRoute.from(itemsOpen: local.itemsOpen, path: local.path, subChatID: local.subChatID,
                                                 roomID: local.roomID),
                           route)
        }
    }

    /// A room route opens that room in the side pane's one slot: the
    /// items pane closes (keeping its stack) and no sub-chat stays open.
    func test_localState_aRoomRouteTakesTheSidePaneSlot() {
        let room = MacChatView.localState(applying: .room(id: "r1"), path: ["it_9"])
        XCTAssertEqual(room.roomID, "r1")
        XCTAssertFalse(room.itemsOpen)
        XCTAssertNil(room.subChatID)
        XCTAssertEqual(room.path, ["it_9"])
        XCTAssertNil(MacChatView.localState(applying: .subChat(id: "s1"), path: []).roomID)
        XCTAssertNil(MacChatView.localState(applying: .items(path: []), path: []).roomID)
        XCTAssertNil(MacChatView.localState(applying: nil, path: []).roomID)
    }

    /// The binding replaces the old `itemsPaneOpen` Bool and defaults to
    /// "no pane", so previews and tests build without a route.
    func test_view_defaultsToNoPaneRoute() {
        let timeline = FakeTimelineForChat()
        let chatVM = ChatViewModel(roomID: "!r:s", timeline: timeline, media: FakeMediaForChat())
        let composerVM = ComposerViewModel(roomID: "!test:s", timeline: timeline, commands: [])
        let stripVM = SubChatStripViewModel(chat: FakeChatForSubStrip(), parentConvoID: "!r:s")
        let view = MacChatView(
            viewModel: chatVM, composerVM: composerVM, stripViewModel: stripVM,
            subChatProvider: { _ in (chatVM, stripVM) }, chatTitle: "Hello")
        XCTAssertNil(view.paneRoute.wrappedValue)
    }
}
/// The bridge from controller spans to transcript text — pure, so it is
/// pinned here without a window or a drag.
final class MacChatViewTranscriptTests: XCTestCase {

    private let gb = Locale(identifier: "en_GB")
    private let utc = TimeZone(identifier: "UTC")!
    private let t = Date(timeIntervalSince1970: 1_788_618_780) // 2026-09-05 14:33 UTC

    /// `sender` carries the already-stripped display form the journal
    /// mapper produces (`"claude"`, `"alice"`), NOT a full `agent:claude`
    /// id — `TimelineItemView.displayName(for:)` splits on ":" and
    /// would render the latter as "agent".
    private func item(_ id: String, _ kind: TimelineItem.Kind, own: Bool) -> TimelineItem {
        TimelineItem(id: id, sender: own ? "alice" : "claude", timestamp: t, kind: kind, isOwn: own)
    }

    func test_textSpans_partialFirstAndLast_namesAndOrder() {
        let items = [
            item("1", .text(body: "first message body", formattedHTML: nil), own: true),
            item("2", .text(body: "middle", formattedHTML: nil), own: false),
            item("3", .text(body: "last message body", formattedHTML: nil), own: true),
        ]
        let spans = [
            SelectedSpan(id: "1", text: "message body"),
            SelectedSpan(id: "2", text: "middle"),
            SelectedSpan(id: "3", text: "last"),
        ]
        let out = MacChatView.transcript(from: items, spans: spans, locale: gb, timeZone: utc)
        XCTAssertEqual(out.messageCount, 3)
        XCTAssertEqual(out.text, """
        [05/09/2026, 14:33] Me: message body
        [05/09/2026, 14:33] claude: middle
        [05/09/2026, 14:33] Me: last
        """)
    }

    func test_emptySpan_andNonTextKinds_areSkipped() {
        let items = [
            item("1", .text(body: "a", formattedHTML: nil), own: true),
            item("tool", .toolCall(eventID: "e", ToolCallEvent(
                tool: "Bash", argsJSON: "{}", status: .ok, resultText: nil,
                resultTruncated: false, startedAt: t, endedAt: nil)), own: false),
            item("2", .text(body: "b", formattedHTML: nil), own: false),
        ]
        let spans = [
            SelectedSpan(id: "1", text: "a"),
            SelectedSpan(id: "tool", text: nil),
            SelectedSpan(id: "2", text: ""),
        ]
        let out = MacChatView.transcript(from: items, spans: spans, locale: gb, timeZone: utc)
        XCTAssertEqual(out.messageCount, 1)
        XCTAssertEqual(out.text, "[05/09/2026, 14:33] Me: a")
    }

    func test_imageAndFile_markersWithAndWithoutCaption() {
        let items = [
            item("img", .image(url: nil, caption: "sunset", sizeBytes: nil, expired: false), own: false),
            item("img2", .image(url: nil, caption: nil, sizeBytes: nil, expired: false), own: false),
            item("f", .file(url: nil, filename: "notes.pdf", caption: nil, sizeBytes: nil, expired: false), own: true),
        ]
        let spans = [
            SelectedSpan(id: "img", text: "sunset"),
            SelectedSpan(id: "img2", text: nil),
            SelectedSpan(id: "f", text: nil),
        ]
        let out = MacChatView.transcript(from: items, spans: spans, locale: gb, timeZone: utc)
        XCTAssertEqual(out.messageCount, 3)
        XCTAssertEqual(out.text, """
        [05/09/2026, 14:33] claude: [Photo] sunset
        [05/09/2026, 14:33] claude: [Photo]
        [05/09/2026, 14:33] Me: [File: notes.pdf]
        """)
    }

    func test_captionedImage_withEmptySelectedCaption_isSkipped() {
        let items = [item("img", .image(url: nil, caption: "sunset", sizeBytes: nil, expired: false), own: false)]
        let out = MacChatView.transcript(from: items, spans: [SelectedSpan(id: "img", text: "")], locale: gb, timeZone: utc)
        XCTAssertEqual(out.messageCount, 0)
        XCTAssertEqual(out.text, "")
    }

    /// A `.text` row with NO text view at all (`text == nil`) contributes
    /// nothing — there is no body to have selected, and unlike an image
    /// there is no marker to stand in for one.
    func test_textItem_withNilSpanText_isSkipped() {
        let items = [
            item("1", .text(body: "a", formattedHTML: nil), own: true),
            item("2", .text(body: "b", formattedHTML: nil), own: false),
        ]
        let spans = [
            SelectedSpan(id: "1", text: nil),
            SelectedSpan(id: "2", text: "b"),
        ]
        let out = MacChatView.transcript(from: items, spans: spans, locale: gb, timeZone: utc)
        XCTAssertEqual(out.messageCount, 1)
        XCTAssertEqual(out.text, "[05/09/2026, 14:33] claude: b")
    }

    /// A file whose caption IS partly selected copies the marker AND the
    /// selected caption text.
    func test_fileWithSelectedCaption_keepsMarkerAndCaption() {
        let items = [
            item("f", .file(url: nil, filename: "notes.pdf", caption: "the meeting notes",
                            sizeBytes: nil, expired: false), own: true),
        ]
        let out = MacChatView.transcript(
            from: items, spans: [SelectedSpan(id: "f", text: "meeting notes")],
            locale: gb, timeZone: utc)
        XCTAssertEqual(out.messageCount, 1)
        XCTAssertEqual(out.text, "[05/09/2026, 14:33] Me: [File: notes.pdf] meeting notes")
    }

    // MARK: Voice notes

    private func voiceNote(_ id: String, _ note: VoiceNoteTranscript, caption: String? = nil) -> TimelineItem {
        TimelineItem(id: id, sender: "alice", timestamp: t,
                     kind: .file(url: nil, filename: "voice.m4a", caption: caption, sizeBytes: nil, expired: false),
                     isOwn: true, voiceNote: note)
    }

    /// A voice note's words take a place of their own in the drag order,
    /// above the note's own id (its typed text); a note without words, and
    /// any other row, has one id.
    func test_selectionOrder_putsAVoiceNotesWordsBeforeTheNote() {
        let rows: [TimelineRow] = [
            .message(item("1", .text(body: "a", formattedHTML: nil), own: false)),
            .message(voiceNote("v", .words("spoken words"))),
            .message(voiceNote("pending", .transcribing)),
            .message(voiceNote("silent", VoiceNoteTranscript.none)),
            .message(item("2", .text(body: "b", formattedHTML: nil), own: false)),
        ]
        XCTAssertEqual(MacChatView.selectionOrder(for: rows), ["1", "v:voice", "v", "pending", "silent", "2"])
    }

    /// The words and the typed text make one entry, however much of each
    /// the drag took.
    func test_voiceNote_wordsAndTypedText_areOneEntry() {
        let items = [voiceNote("v", .words("spoken words here"), caption: "typed with it")]
        let spans = [SelectedSpan(id: "v:voice", text: "words here"), SelectedSpan(id: "v", text: "typed")]
        let out = MacChatView.transcript(from: items, spans: spans, locale: gb, timeZone: utc)
        XCTAssertEqual(out.messageCount, 1)
        XCTAssertEqual(out.text, "[05/09/2026, 14:33] Me: [Voice note] words here\ntyped")
    }

    /// A drag that ends in the words never reaches the note's own id.
    func test_voiceNote_selectionEndingInTheWords_copiesThem() {
        let items = [
            item("1", .text(body: "before", formattedHTML: nil), own: false),
            voiceNote("v", .words("spoken words here"), caption: "typed with it"),
        ]
        let spans = [SelectedSpan(id: "1", text: "before"), SelectedSpan(id: "v:voice", text: "spoken")]
        let out = MacChatView.transcript(from: items, spans: spans, locale: gb, timeZone: utc)
        XCTAssertEqual(out.text, """
        [05/09/2026, 14:33] claude: before
        [05/09/2026, 14:33] Me: [Voice note] spoken
        """)
    }

    /// A drag up from below that stops in the typed text takes none of the
    /// words: the entry is the typed text alone.
    func test_voiceNote_selectionOfTypedTextOnly_leavesTheWordsOut() {
        let items = [voiceNote("v", .words("spoken words here"), caption: "typed with it")]
        let out = MacChatView.transcript(
            from: items, spans: [SelectedSpan(id: "v", text: "with it")], locale: gb, timeZone: utc)
        XCTAssertEqual(out.text, "[05/09/2026, 14:33] Me: with it")
    }

    /// The table timeline copies rows that are not mounted from this: a
    /// voice note's words under their own id, captions under the row's.
    func test_hostedSelectionText_holdsWordsAndCaptions() {
        let rows: [TimelineRow] = [
            .message(item("1", .text(body: "a", formattedHTML: nil), own: false)),
            .message(voiceNote("v", .words("spoken words"), caption: "typed with it")),
            .message(voiceNote("pending", .transcribing)),
            .message(item("img", .image(url: nil, caption: "sunset", sizeBytes: nil, expired: false), own: false)),
            .message(item("bare", .image(url: nil, caption: "", sizeBytes: nil, expired: false), own: false)),
        ]
        XCTAssertEqual(MacChatView.hostedSelectionText(for: rows),
                       ["v:voice": "spoken words", "v": "typed with it", "img": "sunset"])
    }

    /// No text for either span (nothing of an unmounted row is selected):
    /// the note is left out, never copied whole.
    func test_voiceNote_spansWithoutText_areSkipped() {
        let items = [voiceNote("v", .words("spoken words here"), caption: "typed with it")]
        let spans = [SelectedSpan(id: "v:voice", text: nil), SelectedSpan(id: "v", text: nil)]
        let out = MacChatView.transcript(from: items, spans: spans, locale: gb, timeZone: utc)
        XCTAssertEqual(out.messageCount, 0)
    }

    /// Words on screen with nothing of them selected (the pointer sat in
    /// the gap above them) contribute nothing.
    func test_voiceNote_nothingSelected_isSkipped() {
        let items = [voiceNote("v", .words("spoken words here"))]
        let spans = [SelectedSpan(id: "v:voice", text: ""), SelectedSpan(id: "v", text: nil)]
        let out = MacChatView.transcript(from: items, spans: spans, locale: gb, timeZone: utc)
        XCTAssertEqual(out.messageCount, 0)
    }

    /// A note with no words yet is a file like any other.
    func test_voiceNote_withoutWords_copiesAsAFile() {
        let items = [voiceNote("v", .transcribing)]
        let out = MacChatView.transcript(
            from: items, spans: [SelectedSpan(id: "v", text: nil)], locale: gb, timeZone: utc)
        XCTAssertEqual(out.text, "[05/09/2026, 14:33] Me: [File: voice.m4a]")
    }

    func test_spanWithUnknownID_isIgnored() {
        let out = MacChatView.transcript(from: [], spans: [SelectedSpan(id: "ghost", text: "x")], locale: gb, timeZone: utc)
        XCTAssertEqual(out.messageCount, 0)
    }
}

/// Perf follow-ups S2: with the table timeline, per-commit observation of
/// `items` lives in `MacPersistAnswersOnItemsChange`, not `MacChatView.body`.
@MainActor final class MacChatViewAnswerPersistenceTests: XCTestCase {
    /// An items change still folds a cross-device answer into the
    /// persisted set, through the child view alone.
    func test_itemsChangePersistsAnswersThroughTheChildView() async throws {
        let roomID = "!persist-\(UUID().uuidString):test"
        let defaultsKey = "matron.answeredPrompts.\(roomID)"
        defer { MatronDefaults.memory.removeObject(forKey: defaultsKey) }
        let ask = TimelineItem(id: "$1", sender: "@bot:s", timestamp: .now,
                               kind: .askUser(eventID: "$1", AskUserEvent(prompt: "Q?", kind: .text, expiresAt: nil)),
                               isOwn: false)
        let answer = TimelineItem(id: "$2", sender: "@me:s", timestamp: .now,
                                  kind: .askUserAnswer(promptEventID: "$1", selectedValues: ["yes"]), isOwn: true)
        let service = LiveTimelineFixture()
        let viewModel = TimelineFixtures.viewModel(service, roomID: roomID)
        service.emit([ask])
        _ = await viewModel.start()

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: MacPersistAnswersOnItemsChange(viewModel: viewModel))
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertNil(MatronDefaults.memory.stringArray(forKey: defaultsKey))

        service.emit([ask, answer])
        try await waitUntil { MatronDefaults.memory.stringArray(forKey: defaultsKey) == ["$1"] }
        viewModel.stop()
    }
}

#endif
