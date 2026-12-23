import XCTest
import MatronModels
@testable import MatronViewModels

/// Reply with a quote, through the composer: the waiting quotes go in front
/// of the typed text and leave once sent; a failed send keeps them; a slash
/// command goes as typed.
@MainActor
final class ComposerQuoteTests: XCTestCase {
    private func make() -> (ComposerViewModel, FakeTimelineService, ChatQuoteStore) {
        let fake = FakeTimelineService()
        let vm = ComposerViewModel(roomID: "c1", timeline: fake, commands: [])
        let store = ChatQuoteStore()
        vm.quoteStore = store
        return (vm, fake, store)
    }

    private func quote(_ text: String, seq: Int64 = 5) -> ChatQuote {
        ChatQuote(convoID: "c1", seq: seq, author: "box-a", time: "2:02 PM", text: text)!
    }

    func testASendCarriesTheQuotesThenClearsThem() async {
        let (vm, fake, store) = make()
        store.add(quote("The build is ready."))
        vm.input = "Ship it."
        await vm.send()
        XCTAssertEqual(fake.sentText, [quote("The build is ready.").block + "\n\nShip it."])
        XCTAssertEqual(vm.quotes, [])
    }

    func testAQuoteAloneCanBeSent() async {
        let (vm, fake, store) = make()
        XCTAssertFalse(vm.canSend)
        store.add(quote("Noted."))
        XCTAssertTrue(vm.canSend)
        await vm.send()
        XCTAssertEqual(fake.sentText, [quote("Noted.").block])
    }

    func testAFailedSendKeepsTheQuotes() async {
        let (vm, fake, store) = make()
        store.add(quote("One"))
        fake.nextSendError = URLError(.notConnectedToInternet)
        vm.input = "Reply"
        await vm.send()
        XCTAssertEqual(vm.quotes.map(\.text), ["One"])
        XCTAssertEqual(vm.input, "Reply")
    }

    func testASlashCommandGoesAsTypedAndTheQuotesWait() async {
        let (vm, fake, store) = make()
        store.add(quote("One"))
        vm.input = "/compact"
        await vm.send()
        XCTAssertEqual(fake.sentText, ["/compact"])
        XCTAssertEqual(vm.quotes.count, 1)
    }

    func testAnotherChatsQuotesStayOut() async {
        let (vm, fake, store) = make()
        store.add(ChatQuote(convoID: "c2", seq: 1, author: "box-b", time: "9:00 AM", text: "Elsewhere")!)
        vm.input = "Hello"
        await vm.send()
        XCTAssertEqual(fake.sentText, ["Hello"])
        XCTAssertEqual(store.quotes(in: "c2").count, 1)
    }

    /// A send that started before a sign-out doesn't clear quotes added
    /// after it.
    func testALateSendAfterSignOutLeavesNewQuotes() {
        let store = ChatQuoteStore()
        let q = quote("One")
        store.add(q)
        let generation = store.generation
        store.removeAll()
        store.add(q)
        store.clear([q], in: "c1", generation: generation)
        XCTAssertEqual(store.quotes(in: "c1"), [q])
    }

    /// A voice note back in the tray after a failed send is retried
    /// without the quotes, as it was first sent; the quotes wait.
    func testARetriedVoiceNoteCarriesNoQuotes() async throws {
        let (vm, fake, store) = make()
        store.add(quote("One"))
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).m4a")
        try Data([0, 1, 2]).write(to: file)
        let note = try StagedAttachment.stage(moving: file, filename: ComposerViewModel.voiceNoteFilename,
                                              mimeType: ComposerViewModel.voiceNoteMimeType)
        XCTAssertTrue(ComposerViewModel.isVoiceNote(note))
        vm.restoreStagedForTesting([note])
        await vm.send()
        XCTAssertEqual(fake.sentFiles.count, 1, "the note was sent")
        XCTAssertEqual(fake.sentFiles.first?.caption ?? "", "", "the note goes without the quotes")
        XCTAssertEqual(vm.quotes.count, 1, "the quotes wait for the next message")
    }

    func testAReplyAsksForTheCaretUntilTheFieldTakesIt() {
        let (vm, _, _) = make()
        vm.addQuote(quote("One"))
        XCTAssertTrue(vm.wantsFieldFocus)
        vm.fieldFocusTaken()
        XCTAssertFalse(vm.wantsFieldFocus)
    }

    func testRemovingAChip() {
        let (vm, _, store) = make()
        let q = quote("One")
        store.add(q)
        vm.removeQuote(q)
        XCTAssertEqual(vm.quotes, [])
    }
}
