import XCTest
import MatronModels
@testable import MatronJournal
@testable import MatronViewModels

/// The View secret sheet's model: the share, then a signed tap on View that
/// goes to the box and never to the journal, then the value, wiped on
/// close. The value is a fixed dummy string, never a real secret.
@MainActor
final class SecretViewModelTests: XCTestCase {
    private let dummy = "dummy-value-not-a-secret"
    private let url = URL(string: "https://viewer.example.com/sensitive?token=abc.def")!
    private var link: SecretViewLink { SecretViewLink(url: url, itemID: "it_1") }
    private let details = SecretViewDetails(label: "Deploy key", token: "tok", approvalRequired: true, oneTime: true, expiresAt: nil)
    private let approval = SignedApproval(statement: "{}", signature: "sig")
    private let subject = ["op": "view_secret", "box": "box-a", "secret": "s1"]

    private func card(state: ItemState = .open, resolution: ItemResolution? = nil, body: String = "An agent shared it.") -> TrackerItem {
        TrackerItem(id: "it_1", num: 7, kind: .question, state: state, resolution: resolution, awaiting: .user,
                    title: "🔐 View secret: Deploy key", body: body, labels: ["secret-view"],
                    links: [TrackerLink(url: url.absoluteString, title: "View secret")], originConvoID: "c1",
                    actions: ["View"], stepUp: true, subject: subject)
    }

    private final class Box: SecretViewBox, @unchecked Sendable {
        var detailsResult: Result<SecretViewDetails, SecretViewError>
        var revealResult: Result<SecretViewValue, SecretViewError>
        var revealed: [SignedApproval] = []
        init(details: Result<SecretViewDetails, SecretViewError>, reveal: Result<SecretViewValue, SecretViewError>) {
            detailsResult = details; revealResult = reveal
        }
        func details(for link: SecretViewLink) async throws -> SecretViewDetails { try detailsResult.get() }
        func reveal(details: SecretViewDetails, approval: SignedApproval, from link: SecretViewLink) async throws -> SecretViewValue {
            revealed.append(approval)
            return try revealResult.get()
        }
    }

    private final class API: ItemsProviding, @unchecked Sendable {
        var current: TrackerItem
        var reads = 0
        var taps = 0
        init(_ item: TrackerItem) { current = item }
        func item(id: String) async throws -> (item: TrackerItem, comments: [TrackerComment]) { reads += 1; return (current, []) }
        func tapItem(id: String, action: String, replyTo: String?, approval: SignedApproval, idempotencyKey: String) async throws -> (item: TrackerItem, comment: TrackerComment?) {
            taps += 1
            return (current, nil)
        }
        func uploadMedia(_ data: Data, contentType: String) async throws -> String { fatalError() }
        func closeItem(id: String, resolution: ItemResolution, comment: String?) async throws -> TrackerItem { fatalError() }
        func reopenItem(id: String, comment: String?) async throws -> TrackerItem { fatalError() }
        func listItems(_ query: ItemsListQuery) async throws -> ItemsPage { fatalError() }
        func createItem(_ new: NewItem, idempotencyKey: String?) async throws -> TrackerItem { fatalError() }
        func updateItem(id: String, _ patch: ItemPatch) async throws -> TrackerItem { fatalError() }
        func commentItem(id: String, body: String, attachments: [TrackerAttachment], action: String?, replyTo: String?, idempotencyKey: String?) async throws -> (item: TrackerItem, comment: TrackerComment?) { fatalError() }
        func rankItem(id: String, _ change: ItemRankChange) async throws -> TrackerItem { fatalError() }
    }

    private actor Signed {
        var requests: [ApprovalRequest] = []
        func add(_ r: ApprovalRequest) { requests.append(r) }
    }

    private func model(api: API, box: Box, signed: Signed = Signed(),
                       sign: @escaping @Sendable () throws -> SignedApproval? = { SignedApproval(statement: "{}", signature: "sig") })
        -> SecretViewModel {
        SecretViewModel(link: link, api: api, signer: { request in
            await signed.add(request)
            return try sign()
        }, box: box)
    }

    private var value: SecretViewValue { SecretViewValue(label: "Deploy key", content: dummy, filename: nil) }

    func testSignsAViewTapOnTheStoredCardAndShowsTheValue() async {
        let api = API(card(body: "The card as stored, with ![a picture](blob:1)"))
        let box = Box(details: .success(details), reveal: .success(value))
        let signed = Signed()
        let model = model(api: api, box: box, signed: signed)
        await model.start()
        XCTAssertEqual(model.phase, .shown(value))
        XCTAssertEqual(model.value?.content, dummy)
        XCTAssertEqual(api.reads, 1, "the card is read as stored before it is signed")
        XCTAssertEqual(api.taps, 0, "the tap never goes to the journal")
        XCTAssertEqual(box.revealed, [approval])
        let requests = await signed.requests
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests.first?.kind, .itemTap(itemID: "it_1", num: 7, replyTo: nil, action: "View",
                                                      promptDigest: PromptDigest.item(title: "🔐 View secret: Deploy key",
                                                                                      body: "The card as stored, with ![a picture](blob:1)")))
        XCTAssertEqual(requests.first?.subject, subject)
    }

    func testAViewedShareSaysSoBeforeFaceID() async {
        let api = API(card())
        let signed = Signed()
        let model = model(api: api, box: Box(details: .failure(.viewed), reveal: .success(value)), signed: signed)
        await model.start()
        XCTAssertEqual(model.phase, .failed(.viewed))
        let requests = await signed.requests
        XCTAssertTrue(requests.isEmpty)
    }

    func testAClosedCardIsNotSigned() async {
        let signed = Signed()
        let viewed = model(api: API(card(state: .closed, resolution: .done)), box: Box(details: .success(details), reveal: .success(value)), signed: signed)
        await viewed.start()
        XCTAssertEqual(viewed.phase, .failed(.viewed))
        let expired = model(api: API(card(state: .closed, resolution: .cancelled)), box: Box(details: .success(details), reveal: .success(value)), signed: signed)
        await expired.start()
        XCTAssertEqual(expired.phase, .failed(.expired))
        let requests = await signed.requests
        XCTAssertTrue(requests.isEmpty)
    }

    func testALinkThatAsksForNoApprovalIsRefused() async {
        let plain = SecretViewDetails(label: "Deploy key", token: "tok", approvalRequired: false, oneTime: true, expiresAt: nil)
        let box = Box(details: .success(plain), reveal: .success(value))
        let model = model(api: API(card()), box: box)
        await model.start()
        guard case .failed(.mismatch) = model.phase else { return XCTFail("got \(model.phase)") }
        XCTAssertTrue(box.revealed.isEmpty)
    }

    func testCancellingFaceIDSendsNothing() async {
        let box = Box(details: .success(details), reveal: .success(value))
        let model = model(api: API(card()), box: box, sign: { throw ApprovalKeyFailure.cancelled })
        await model.start()
        XCTAssertEqual(model.phase, .cancelled)
        XCTAssertTrue(box.revealed.isEmpty)
    }

    func testNoApprovalKeySendsNothing() async {
        let box = Box(details: .success(details), reveal: .success(value))
        let model = model(api: API(card()), box: box, sign: { nil })
        await model.start()
        guard case .failed(.noKey) = model.phase else { return XCTFail("got \(model.phase)") }
        XCTAssertTrue(box.revealed.isEmpty)
        let noSigner = SecretViewModel(link: link, api: API(card()), signer: nil, box: box)
        await noSigner.start()
        guard case .failed(.noKey) = noSigner.phase else { return XCTFail("got \(noSigner.phase)") }
    }

    func testTheBoxsRefusalIsShownAndCanBeTriedAgain() async {
        let box = Box(details: .success(details), reveal: .failure(.approvalRefused))
        let model = model(api: API(card()), box: box)
        await model.start()
        XCTAssertEqual(model.phase, .failed(.approvalRefused))
        XCTAssertFalse(SecretViewError.approvalRefused.isFinal)
        box.revealResult = .success(value)
        await model.start()
        XCTAssertEqual(model.phase, .shown(value))
    }

    func testUnreachableAndExpiredAreShown() async {
        for error in [SecretViewError.unreachable, .expired] {
            let model = model(api: API(card()), box: Box(details: .success(details), reveal: .failure(error)))
            await model.start()
            XCTAssertEqual(model.phase, .failed(error))
        }
    }

    func testClearWipesTheValue() async {
        let model = model(api: API(card()), box: Box(details: .success(details), reveal: .success(value)))
        await model.start()
        model.clear()
        XCTAssertEqual(model.phase, .cleared(oneTime: true))
        XCTAssertNil(model.value)
        XCTAssertFalse(String(describing: model.phase).contains(dummy))
    }

    /// A reveal that waits until the test lets it answer.
    private final class SlowBox: SecretViewBox, @unchecked Sendable {
        let value: SecretViewValue
        let details: SecretViewDetails
        var reveals = 0
        private var waiting: CheckedContinuation<Void, Never>?
        init(details: SecretViewDetails, value: SecretViewValue) { self.details = details; self.value = value }
        func details(for link: SecretViewLink) async throws -> SecretViewDetails { details }
        func reveal(details: SecretViewDetails, approval: SignedApproval, from link: SecretViewLink) async throws -> SecretViewValue {
            reveals += 1
            await withCheckedContinuation { waiting = $0 }
            return value
        }
        var isWaiting: Bool { waiting != nil }
        func answer() { waiting?.resume(); waiting = nil }
    }

    private func waitFor(_ condition: @escaping () -> Bool) async {
        for _ in 0..<200 where !condition() { try? await Task.sleep(nanoseconds: 5_000_000) }
    }

    func testClosingDuringTheRevealDropsTheValue() async {
        let box = SlowBox(details: details, value: value)
        let model = SecretViewModel(link: link, api: API(card()), signer: { _ in SignedApproval(statement: "{}", signature: "sig") }, box: box)
        let run = Task { await model.start() }
        await waitFor { box.isWaiting }
        model.clear()
        box.answer()
        await run.value
        XCTAssertEqual(model.phase, .cleared(oneTime: true))
        XCTAssertNil(model.value, "the answer that came after closing is never stored")
    }

    func testASecondTapWhileOneIsRunningSendsNothing() async {
        let box = SlowBox(details: details, value: value)
        let model = SecretViewModel(link: link, api: API(card()), signer: { _ in SignedApproval(statement: "{}", signature: "sig") }, box: box)
        model.begin()
        await waitFor { box.isWaiting }
        XCTAssertTrue(model.isRunning)
        model.begin()
        await model.start()
        box.answer()
        await waitFor { !model.isRunning }
        XCTAssertEqual(box.reveals, 1)
        XCTAssertEqual(model.phase, .shown(value))
    }

    func testClosingBeforeTheRequestWentOutSaysNothingWasOpened() async {
        let signed = Signed()
        let model = model(api: API(card()), box: Box(details: .success(details), reveal: .success(value)), signed: signed)
        model.begin()
        model.clear()
        await waitFor { !model.isRunning }
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(model.phase, .cancelled, "nothing went out, so the sheet offers View secret again")
        XCTAssertNil(model.value)
        let requests = await signed.requests
        XCTAssertTrue(requests.isEmpty, "a run cancelled before it began asks for no approval")
    }

    func testHidingAShownOneTimeSecretSaysItIsSpent() async {
        let model = model(api: API(card()), box: Box(details: .success(details), reveal: .success(value)))
        await model.start()
        model.clear()
        XCTAssertEqual(model.phase, .cleared(oneTime: true), "shown, then hidden: a one-time secret is spent")
    }

    func testARetryWaitsForAnApprovalPromptTheClosedRunLeftOpen() async {
        let gate = PromptGate()
        let box = Box(details: .success(details), reveal: .success(value))
        let model = SecretViewModel(link: link, api: API(card()), signer: { _ in
            await gate.wait()
            return SignedApproval(statement: "{}", signature: "sig")
        }, box: box)
        model.begin()
        await waitFor { gate.isWaiting }
        model.clear()
        XCTAssertEqual(model.phase, .cancelled)
        model.begin()
        XCTAssertTrue(model.isRunning, "the old prompt still holds the turn")
        gate.answer()
        await waitFor { !model.isRunning }
        XCTAssertTrue(box.revealed.isEmpty, "the closed run's approval is thrown away")
        XCTAssertEqual(model.phase, .cancelled)
        model.begin()
        await waitFor { gate.isWaiting }
        gate.answer()
        await waitFor { !model.isRunning }
        XCTAssertEqual(model.phase, .shown(value))
    }

    func testAnOrdinaryTapOnTheViewButtonIsNeverSentToTheJournal() async {
        let api = API(card())
        let outcome = await StepUpTap.send(item: card(), comment: nil, label: "View", api: api, sync: NoSync(),
                                           signer: { _ in SignedApproval(statement: "{}", signature: "sig") })
        guard case .failed = outcome else { return XCTFail("got \(outcome)") }
        XCTAssertEqual(api.taps, 0)
    }
}

private final class NoSync: ItemsSyncing, @unchecked Sendable {
    func refresh(scope: ItemsScope) async -> ItemsRefreshOutcome { .succeeded }
    func refreshItem(id: String) async {}
    func enqueueComment(itemID: String, localID: String, body: String, attachments: [TrackerAttachment], action: String?, replyTo: String?) async {}
    func queueComment(itemID: String, localID: String, body: String, attachments: [TrackerAttachment]) async -> Bool { true }
    func enqueueCreate(localID: String, _ new: NewItem) async -> Bool { true }
    func supportedStream() async -> AsyncStream<Bool> { AsyncStream { $0.yield(true) } }
}

/// An approval prompt that stays up until the test answers it, ignoring
/// cancellation, as the real confirm sheet does.
private final class PromptGate: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: CheckedContinuation<Void, Never>?
    var isWaiting: Bool { lock.withLock { waiting != nil } }
    func wait() async { await withCheckedContinuation { c in lock.withLock { waiting = c } } }
    func answer() { lock.withLock { waiting?.resume(); waiting = nil } }
}
