import XCTest
import MatronAuth
import MatronStorage
@testable import MatronJournal
@testable import MatronModels
@testable import MatronViewModels

@MainActor
final class ApprovalKeyPromptModelTests: XCTestCase {
    private var api: FakeApprovalKeysAPI!
    private var store: ApprovalKeyStore!
    private var defaults: UserDefaults!
    private var suite: String!
    private var clock = Date(timeIntervalSince1970: 1_794_000_000)

    override func setUp() async throws {
        api = FakeApprovalKeysAPI()
        store = ApprovalKeyStore(store: MemorySessionStore(), host: "journal.example", user: "alice")
        suite = "ApprovalKeyPromptModelTests." + UUID().uuidString
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
    }

    private func prompt(provider: any ApprovalKeyProviding = SoftwareKeyProvider()) async -> ApprovalKeyPromptModel {
        let center = ApprovalCenter(api: api, keys: provider, store: store, user: "alice", deviceID: 3,
                                    deviceName: "alice's iPhone")
        await center.refresh()
        let defaults = self.defaults!
        return ApprovalKeyPromptModel(center: center,
                                      snooze: ApprovalKeyPromptSnooze(user: "alice", host: "journal.example",
                                                                      defaults: { defaults }),
                                      deviceNoun: "iPhone", now: { [unowned self] in clock })
    }

    func test_noKeyOnTheAccount_invitesAFirstKey() async {
        let card = await prompt().card
        XCTAssertEqual(card?.title, "Approve with Face ID")
        XCTAssertEqual(card?.isFirstKey, true)
        XCTAssertEqual(card?.message.contains("on this iPhone"), true)
    }

    func test_keyOnAnotherDevice_invitesThisDevicesKey() async {
        await api.set(keys: [ApprovalKeyDTO(keyID: "aa", name: "alice's Mac", deviceID: 8, enrolledVia: .device)])
        let card = await prompt().card
        XCTAssertEqual(card?.title, "Add this iPhone's approval key")
        XCTAssertEqual(card?.isFirstKey, false)
    }

    func test_readyDevice_showsNoCard() async throws {
        let stored = try SoftwareKeyProvider().create()
        try store.save(stored)
        await api.set(keys: [ApprovalKeyDTO(keyID: stored.keyID, name: "alice's iPhone", deviceID: 3)])
        let card = await prompt().card
        XCTAssertNil(card)
    }

    func test_deviceThatCannotHoldAKey_showsNoCard() async {
        let card = await prompt(provider: SoftwareKeyProvider(availability: .unavailable(advice: "No Face ID."))).card
        XCTAssertNil(card)
    }

    func test_notNow_hidesForTwoWeeks_andRemembersIt() async {
        let first = await prompt()
        first.notNow()
        XCTAssertNil(first.card)

        clock = clock.addingTimeInterval(13 * 24 * 60 * 60)
        let again = await prompt()
        XCTAssertNil(again.card, "a new launch remembers Not Now")

        clock = clock.addingTimeInterval(2 * 24 * 60 * 60)
        XCTAssertNotNil(again.card, "back after two weeks")
    }

    func test_notNowInOneWindow_hidesTheOtherAfterAReload() async {
        let one = await prompt()
        let other = await prompt()
        XCTAssertNotNil(other.card)
        let posted = expectation(forNotification: ApprovalKeyPromptSnooze.didChange, object: nil)
        one.notNow()
        await fulfillment(of: [posted], timeout: 1)
        other.reloadSnooze()
        XCTAssertNil(other.card)
    }

    func test_removedKeyWithNoOtherKey_isAFirstKeyAgain() {
        let card = ApprovalKeyPromptModel.card(status: .revoked, accountHasKey: false, method: "Touch ID", deviceNoun: "Mac")
        XCTAssertEqual(card?.title, "Approve with Touch ID")
        XCTAssertNil(ApprovalKeyPromptModel.card(status: .waitingForApproval, accountHasKey: true,
                                                 method: "Touch ID", deviceNoun: "Mac"))
        XCTAssertNil(ApprovalKeyPromptModel.card(status: .needsAttach, accountHasKey: true,
                                                 method: "Touch ID", deviceNoun: "Mac"))
    }
}

/// Answers the first read of the keys only when released, and every later
/// read at once, so a test can make an older answer arrive last.
private actor GatedApprovalKeysAPI: ApprovalKeysProviding {
    private var calls = 0
    private var gate: CheckedContinuation<Void, Never>?
    private let first: ApprovalKeysState
    private let later: ApprovalKeysState

    init(first: ApprovalKeysState, later: ApprovalKeysState) { self.first = first; self.later = later }

    func release() { gate?.resume(); gate = nil }
    var waiting: Bool { gate != nil }

    func approvalKeys() async throws -> ApprovalKeysState {
        calls += 1
        guard calls == 1 else { return later }
        await withCheckedContinuation { gate = $0 }
        return first
    }

    func approvalNonce() async throws -> ApprovalNonce { throw CancellationError() }
    func enrolApprovalKey(publicKey: String, name: String, password: String, code: String) async throws -> ApprovalKeyDTO { throw CancellationError() }
    func requestApprovalKey(publicKey: String, name: String) async throws -> String { throw CancellationError() }
    func approveApprovalKeyRequest(id: String, approval: SignedApproval) async throws -> ApprovalKeyDTO { throw CancellationError() }
    func revokeApprovalKey(keyID: String, approval: SignedApproval) async throws {}
    func revokeApprovalKey(keyID: String, password: String, code: String) async throws {}
    func attachApprovalKey(approval: SignedApproval) async throws -> ApprovalKeyDTO { throw CancellationError() }
    func approveAttachRequest(id: String, approval: SignedApproval) async throws -> ApprovalKeyDTO? { throw CancellationError() }
    func confirmApprovalKey(keyID: String, approval: SignedApproval) async throws { throw CancellationError() }
}

@MainActor
final class ApprovalCenterReadOrderTests: XCTestCase {
    /// A read that started before a newer one, but answers after it, is
    /// dropped: the card and the Settings row keep the newer state.
    func test_aLateAnswerToAnOlderRead_doesNotOverwriteANewerOne() async throws {
        let api = GatedApprovalKeysAPI(
            first: ApprovalKeysState(enabled: true, journal: "journal.example", keys: []),
            later: ApprovalKeysState(enabled: true, journal: "journal.example",
                                     keys: [ApprovalKeyDTO(keyID: "aa", name: "alice's Mac", deviceID: 8)]))
        let center = ApprovalCenter(api: api, keys: SoftwareKeyProvider(),
                                    store: ApprovalKeyStore(store: MemorySessionStore(), host: "journal.example", user: "alice"),
                                    user: "alice", deviceID: 3, deviceName: "alice's iPhone")
        let older = Task { await center.refresh() }
        while !(await api.waiting) { await Task.yield() }
        await center.refresh()
        XCTAssertEqual(center.status, .noDeviceKey)
        await api.release()
        await older.value
        XCTAssertEqual(center.status, .noDeviceKey, "the older answer said no key at all")
    }
}
