import XCTest
import MatronChat
import MatronModels
@testable import MatronViewModels

/// A voice note shows its words in its own bubble: the bridge's
/// "[Voice note transcription]: …" copy is folded into the note it repeats
/// (`VoiceNoteFold`), and the journal's words fill the gap until it lands.
final class VoiceNoteFoldTests: XCTestCase {
    private static let base = Date(timeIntervalSince1970: 1_800_000_000)
    private static let media = URL(string: "https://journal.example.com/media/")!

    private func note(_ seq: Int, at offset: TimeInterval? = nil, caption: String? = nil,
                      voiceNote: VoiceNoteTranscript = .none) -> TimelineItem {
        TimelineItem(id: String(seq), sender: "alice",
                     timestamp: Self.base.addingTimeInterval(offset ?? TimeInterval(seq)),
                     kind: .file(url: Self.media.appendingPathComponent("blob-\(seq)"), filename: "voice-note.m4a",
                                 caption: caption, sizeBytes: 1000, expired: false, contentType: "audio/mp4"),
                     isOwn: true, voiceNote: voiceNote)
    }

    private func text(_ seq: Int, _ body: String, own: Bool = false, at offset: TimeInterval? = nil) -> TimelineItem {
        TimelineItem(id: String(seq), sender: own ? "alice" : "box-a",
                     timestamp: Self.base.addingTimeInterval(offset ?? TimeInterval(seq)),
                     kind: .text(body: body, formattedHTML: nil), isOwn: own)
    }

    private func copy(_ seq: Int, _ words: String..., at offset: TimeInterval? = nil) -> TimelineItem {
        text(seq, words.map { "[Voice note transcription]: \($0)" }.joined(separator: "\n\n"), at: offset)
    }

    // MARK: The copy's words

    func testCopiedWordsReadsOneParagraphPerNote() {
        XCTAssertEqual(VoiceNoteTranscript.copiedWords("[Voice note transcription]: Ship it."), ["Ship it."])
        XCTAssertEqual(VoiceNoteTranscript.copiedWords(
            "[Voice note transcription]: One.\n\n[Voice note transcription]: Two."), ["One.", "Two."])
        // A blank line inside a transcript stays part of its words.
        XCTAssertEqual(VoiceNoteTranscript.copiedWords(
            "[Voice note transcription]: One.\n\nStill one.\n\n[Voice note transcription]: Two."),
            ["One.\n\nStill one.", "Two."])
    }

    func testCopiedWordsRefusesAnythingElse() {
        XCTAssertNil(VoiceNoteTranscript.copiedWords("Ship it."))
        XCTAssertNil(VoiceNoteTranscript.copiedWords("Quoting: [Voice note transcription]: Ship it."))
        XCTAssertNil(VoiceNoteTranscript.copiedWords("[Voice note transcription]:   "))
    }

    // MARK: Pairing

    func testACopyFoldsIntoTheNoteBeforeIt() {
        let fold = VoiceNoteFold.read([note(1), copy(2, "Ship the release tonight."), text(3, "On it.")])
        XCTAssertEqual(fold.words, ["1": "Ship the release tonight."])
        XCTAssertEqual(fold.hiddenCopyRows, ["2"])
    }

    /// The agent was busy: two notes waited for the end of its turn, and
    /// the bridge copied both in one message, in the order they were sent.
    func testAMergedCopyFoldsIntoEachQueuedNoteInOrder() {
        let fold = VoiceNoteFold.read([
            note(1), text(2, "Working on it…"), note(3), text(4, "a typed message", own: true),
            copy(5, "First.", "Second."),
        ])
        XCTAssertEqual(fold.words, ["1": "First.", "3": "Second."])
        XCTAssertEqual(fold.hiddenCopyRows, ["5"])
    }

    /// A note whose words never came (an empty recording) gets no copy;
    /// the next note's copy must not land on it.
    func testANoteWithNoCopyDoesNotTakeTheNextNotesWords() {
        let fold = VoiceNoteFold.read([note(1), text(2, "That voice note was empty."), note(3), copy(4, "Hello.")])
        XCTAssertEqual(fold.words, ["3": "Hello."])
    }

    /// Two notes sent close together, both copies arriving after the
    /// second: the order alone would swap them, the journal's words don't.
    func testTheJournalsWordsPairACopyWhateverTheOrder() {
        let items = [note(1), note(2), copy(3, "First."), copy(4, "Second.")]
        let fold = VoiceNoteFold.read(items, journalWords: ["1": "First.", "2": "Second."])
        XCTAssertEqual(fold.words, ["1": "First.", "2": "Second."])
        XCTAssertEqual(fold.hiddenCopyRows, ["3", "4"])
    }

    /// A note whose journal words differ from a copy never takes it by
    /// order: its own copy will match.
    func testANoteWithOtherWordsIsSkippedByTheOrderRule() {
        let fold = VoiceNoteFold.read([note(1), note(2), copy(3, "Whispered.")], journalWords: ["2": "Second."])
        XCTAssertEqual(fold.words, ["1": "Whispered."])
    }

    func testEachNoteTakesOneCopy() {
        let fold = VoiceNoteFold.read([note(1), copy(2, "One."), note(3), copy(4, "Two.")])
        XCTAssertEqual(fold.words, ["1": "One.", "3": "Two."])
        XCTAssertEqual(fold.hiddenCopyRows, ["2", "4"])
    }

    /// The note is above the loaded history: the copy stays a message of
    /// its own rather than landing on the wrong note.
    func testACopyWithoutItsNoteStaysOnItsOwn() {
        let alone = VoiceNoteFold.read([text(1, "Hi"), copy(2, "Hello.")])
        XCTAssertTrue(alone.hiddenCopyRows.isEmpty)
        let short = VoiceNoteFold.read([note(1), copy(2, "One.", "Two.")])
        XCTAssertTrue(short.hiddenCopyRows.isEmpty)
        XCTAssertTrue(short.words.isEmpty)
    }

    func testACopyADayLaterIsNotPaired() {
        let fold = VoiceNoteFold.read([note(1, at: 0), copy(2, "Late.", at: VoiceNoteFold.maxCopyDelay + 60)])
        XCTAssertTrue(fold.hiddenCopyRows.isEmpty)
    }

    /// Only the user's own voice notes and the bridge's copies take part.
    func testOtherRowsAreLeftAlone() {
        let picked = TimelineItem(id: "1", sender: "alice", timestamp: Self.base,
                                  kind: .file(url: nil, filename: "song.mp3", caption: nil, sizeBytes: 1,
                                              expired: false, contentType: "audio/mpeg"),
                                  isOwn: true)
        let typed = text(2, "[Voice note transcription]: typed by hand", own: true)
        let fold = VoiceNoteFold.read([picked, typed, copy(3, "Hello.")])
        XCTAssertTrue(fold.hiddenCopyRows.isEmpty)
    }
}

/// The journal's words, served by a fake: what each note's blob answers.
private final class TranscriptMedia: MediaService, @unchecked Sendable {
    private let lock = NSLock()
    private var answers: [String: [VoiceTranscriptAnswer]]
    private var _asked: [String] = []
    var asked: [String] { lock.withLock { _asked } }

    init(_ answers: [String: [VoiceTranscriptAnswer]]) { self.answers = answers }

    func image(for mxc: URL) async -> Data? { nil }

    func voiceTranscript(mxcURL: URL, waitSeconds: Int) async -> VoiceTranscriptAnswer {
        lock.withLock {
            let key = mxcURL.lastPathComponent
            _asked.append(key)
            guard var queue = answers[key], !queue.isEmpty else { return .none }
            let next = queue.removeFirst()
            answers[key] = queue
            return next
        }
    }
}

@MainActor
final class ChatViewModelVoiceNoteTests: XCTestCase {
    private static let base = Date(timeIntervalSince1970: 1_800_000_000)

    private func note(_ seq: Int) -> TimelineItem {
        TimelineItem(id: String(seq), sender: "alice", timestamp: Self.base.addingTimeInterval(TimeInterval(seq)),
                     kind: .file(url: URL(string: "https://journal.example.com/media/blob-\(seq)"),
                                 filename: "voice-note.m4a", caption: "see the link", sizeBytes: 1000,
                                 expired: false, contentType: "audio/mp4"),
                     isOwn: true, voiceNote: VoiceNoteTranscript.none)
    }

    private func copy(_ seq: Int, _ words: String) -> TimelineItem {
        TimelineItem(id: String(seq), sender: "box-a", timestamp: Self.base.addingTimeInterval(TimeInterval(seq)),
                     kind: .text(body: "[Voice note transcription]: \(words)", formattedHTML: nil), isOwn: false)
    }

    private func messages(_ vm: ChatViewModel) -> [TimelineItem] {
        vm.rows.compactMap { if case .message(let item) = $0 { return item } else { return nil } }
    }

    private func waitUntil(_ condition: @escaping () -> Bool) async {
        for _ in 0..<200 where !condition() { try? await Task.sleep(nanoseconds: 10_000_000) }
    }

    func testTheCopyShowsInTheNotesBubbleNotOnItsOwn() async {
        let fake = FakeTimelineService()
        fake.snapshotsToEmit = [[note(1), copy(2, "Ship it.")]]
        let media = TranscriptMedia([:])
        let vm = ChatViewModel(roomID: "r1", timeline: fake, media: media)
        vm.now = { Self.base.addingTimeInterval(3600) }
        let task = await vm.start()
        await task.value
        let rows = messages(vm)
        XCTAssertEqual(rows.map(\.id), ["1"])
        XCTAssertEqual(rows.first?.voiceNote, .words("Ship it."))
        XCTAssertTrue(media.asked.isEmpty, "an hour-old note with its copy: no need to ask the journal")
    }

    /// Two notes sent seconds apart, both copies after them: the order
    /// rule swaps them at first, then the journal's words put each copy
    /// with its own note.
    func testTheJournalsWordsCorrectTwoQuickNotes() async {
        let fake = FakeTimelineService()
        fake.snapshotsToEmit = [[note(1), note(2), copy(3, "First."), copy(4, "Second.")]]
        let media = TranscriptMedia(["blob-1": [.words("First.")], "blob-2": [.words("Second.")]])
        let vm = ChatViewModel(roomID: "r1", timeline: fake, media: media)
        vm.now = { Self.base.addingTimeInterval(30) }
        let task = await vm.start()
        await task.value
        await waitUntil { self.messages(vm).first?.voiceNote == .words("First.") }
        XCTAssertEqual(messages(vm).map(\.voiceNote), [.words("First."), .words("Second.")])
        XCTAssertEqual(messages(vm).map(\.id), ["1", "2"])
    }

    /// Before the copy lands (the agent is busy), the journal's words show.
    func testTheJournalsWordsShowUntilTheCopyLands() async {
        let fake = FakeTimelineService()
        fake.snapshotsToEmit = [[note(1)]]
        let media = TranscriptMedia(["blob-1": [.transcribing, .words("From the journal.")]])
        let vm = ChatViewModel(roomID: "r1", timeline: fake, media: media)
        vm.now = { Self.base.addingTimeInterval(30) }
        let task = await vm.start()
        await task.value
        await waitUntil { self.messages(vm).first?.voiceNote == .words("From the journal.") }
        XCTAssertEqual(messages(vm).first?.voiceNote, .words("From the journal."))
        XCTAssertEqual(media.asked, ["blob-1", "blob-1"])
    }

    /// A search hit on a folded copy lands on the note that shows its
    /// words, not on whatever row came before the copy.
    func testAJumpToAFoldedCopyLandsOnItsNote() async {
        let fake = FakeTimelineService()
        // The agent answers before the copy lands (it was busy).
        let answer = TimelineItem(id: "2", sender: "box-a", timestamp: Self.base.addingTimeInterval(2),
                                  kind: .text(body: "Done.", formattedHTML: nil), isOwn: false)
        fake.snapshotsToEmit = [[note(1), answer, copy(3, "Ship it.")]]
        let vm = ChatViewModel(roomID: "r1", timeline: fake, media: TranscriptMedia([:]))
        vm.now = { Self.base.addingTimeInterval(3600) }
        let task = await vm.start()
        await task.value
        XCTAssertEqual(messages(vm).map(\.id), ["1", "2"])
        await vm.jumpToMessage(seq: 3)
        await waitUntil { vm.pendingFocusID != nil }
        XCTAssertEqual(vm.pendingFocusID, "1")
    }

    /// More fresh notes than lookup slots: each finished lookup hands its
    /// slot on, with no new snapshot to prompt it.
    func testNotesBeyondTheLookupLimitAreAskedWhenASlotFrees() async {
        let fake = FakeTimelineService()
        fake.snapshotsToEmit = [[note(1), note(2), note(3), note(4), note(5)]]
        var answers: [String: [VoiceTranscriptAnswer]] = [:]
        for seq in 1...5 { answers["blob-\(seq)"] = [.words("Note \(seq).")] }
        let media = TranscriptMedia(answers)
        let vm = ChatViewModel(roomID: "r1", timeline: fake, media: media)
        vm.now = { Self.base.addingTimeInterval(30) }
        let task = await vm.start()
        await task.value
        await waitUntil { self.messages(vm).allSatisfy { if case .words = $0.voiceNote { true } else { false } } }
        XCTAssertEqual(messages(vm).map(\.voiceNote), (1...5).map { .words("Note \($0).") })
    }

    /// A fresh note reads "Transcribing…" while the journal is asked; an
    /// old one with no words anywhere shows just its player.
    func testAFreshNoteSaysTranscribingAndAnOldOneSaysNothing() async {
        let fake = FakeTimelineService()
        fake.snapshotsToEmit = [[note(1)]]
        let media = TranscriptMedia([:])
        let vm = ChatViewModel(roomID: "r1", timeline: fake, media: media)
        vm.now = { Self.base.addingTimeInterval(30) }
        let task = await vm.start()
        await task.value
        // The answer (none) may already be in; either way never words.
        let first = messages(vm).first?.voiceNote
        XCTAssertTrue(first == .transcribing || first == VoiceNoteTranscript.none)
        await waitUntil { self.messages(vm).first?.voiceNote == VoiceNoteTranscript.none }
        XCTAssertEqual(messages(vm).first?.voiceNote, VoiceNoteTranscript.none)
    }
}
