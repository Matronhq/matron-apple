import CryptoKit
import XCTest
import MatronAuth
import MatronStorage
@testable import MatronJournal
@testable import MatronViewModels

/// A journal that keeps approval keys in memory and records what it is sent.
actor FakeApprovalKeysAPI: ApprovalKeysProviding {
    var enabled = true
    var journal: String? = "journal.example"
    var keys: [ApprovalKeyDTO] = []
    var requests: [ApprovalKeyRequestDTO] = []
    var nonces = 0
    var attached: [SignedApproval] = []
    var approvedRequests: [(id: String, approval: SignedApproval)] = []
    var revoked: [(keyID: String, approval: SignedApproval?)] = []
    var attachRequests: [ApprovalKeyAttachRequestDTO] = []
    var approvedAttaches: [(id: String, approval: SignedApproval)] = []
    var confirmed: [(keyID: String, approval: SignedApproval)] = []
    var enrolError: Error?
    var keysError: Error?
    /// The next reads that fail once each, as a dropped connection would.
    var failingReads = 0
    /// The device the calling app is signed in as.
    var callerDeviceID: Int64 = 3

    func set(keys: [ApprovalKeyDTO]) { self.keys = keys }
    func set(requests: [ApprovalKeyRequestDTO]) { self.requests = requests }
    func set(attachRequests: [ApprovalKeyAttachRequestDTO]) { self.attachRequests = attachRequests }
    func add(key: ApprovalKeyDTO) { keys.append(key) }
    func set(enabled: Bool) { self.enabled = enabled; journal = enabled ? "journal.example" : nil }
    func set(enrolError: Error?) { self.enrolError = enrolError }
    func set(keysError: Error?) { self.keysError = keysError }
    func failNextRead() { failingReads += 1 }

    func approvalKeys() async throws -> ApprovalKeysState {
        if let keysError { throw keysError }
        if failingReads > 0 { failingReads -= 1; throw URLError(.timedOut) }
        return ApprovalKeysState(enabled: enabled, journal: journal, keys: keys, requests: requests,
                                 attachRequests: attachRequests, kinds: [.enclave, .passkey])
    }

    func approvalNonce() async throws -> ApprovalNonce {
        nonces += 1
        return ApprovalNonce(nonce: "nonce-\(nonces)", expiresAt: Date().addingTimeInterval(300))
    }

    func enrolApprovalKey(publicKey: String, name: String, password: String, code: String) async throws -> ApprovalKeyDTO {
        if let enrolError { throw enrolError }
        let raw = ApprovalKeyEncoding.data(base64URL: publicKey)!
        let key = ApprovalKeyDTO(keyID: ApprovalKeyEncoding.keyID(publicKey: raw), publicKey: publicKey, name: name,
                                 deviceID: callerDeviceID, enrolledVia: .password)
        keys.append(key)
        return key
    }

    func requestApprovalKey(publicKey: String, name: String) async throws -> String {
        let raw = ApprovalKeyEncoding.data(base64URL: publicKey)!
        requests.append(ApprovalKeyRequestDTO(id: "kr_1", keyID: ApprovalKeyEncoding.keyID(publicKey: raw), name: name))
        return "kr_1"
    }

    func approveApprovalKeyRequest(id: String, approval: SignedApproval) async throws -> ApprovalKeyDTO {
        approvedRequests.append((id, approval))
        let request = requests.first { $0.id == id }!
        requests.removeAll { $0.id == id }
        let key = ApprovalKeyDTO(keyID: request.keyID, name: request.name, deviceID: 9, enrolledVia: .device)
        keys.append(key)
        return key
    }

    func revokeApprovalKey(keyID: String, approval: SignedApproval) async throws {
        revoked.append((keyID, approval))
        markRevoked(keyID)
    }

    func revokeApprovalKey(keyID: String, password: String, code: String) async throws {
        revoked.append((keyID, nil))
        markRevoked(keyID)
    }

    private func markRevoked(_ keyID: String) {
        keys = keys.map {
            $0.keyID == keyID
                ? ApprovalKeyDTO(keyID: $0.keyID, publicKey: $0.publicKey, name: $0.name, deviceID: $0.deviceID,
                                 enrolledVia: $0.enrolledVia, createdAt: $0.createdAt, revokedAt: Date())
                : $0
        }
    }

    func approveAttachRequest(id: String, approval: SignedApproval) async throws -> ApprovalKeyDTO? {
        approvedAttaches.append((id, approval))
        attachRequests.removeAll { $0.id == id }
        return nil
    }

    func confirmApprovalKey(keyID: String, approval: SignedApproval) async throws {
        confirmed.append((keyID, approval))
    }

    func attachApprovalKey(approval: SignedApproval) async throws -> ApprovalKeyDTO {
        attached.append(approval)
        let obj = try JSONSerialization.jsonObject(with: Data(approval.statement.utf8)) as! [String: Any]
        let keyID = obj["key_id"] as! String
        keys = keys.map {
            $0.keyID == keyID
                ? ApprovalKeyDTO(keyID: $0.keyID, publicKey: $0.publicKey, name: $0.name, deviceID: callerDeviceID,
                                 enrolledVia: $0.enrolledVia, createdAt: $0.createdAt, revokedAt: $0.revokedAt)
                : $0
        }
        return keys.first { $0.keyID == keyID }!
    }
}

/// A key store in memory.
final class MemorySessionStore: SessionStore, @unchecked Sendable {
    private var values: [String: String] = [:]
    private let lock = NSLock()
    func set(_ value: String, forKey key: String) throws { lock.withLock { values[key] = value } }
    func get(key: String) throws -> String? { lock.withLock { values[key] } }
    func delete(key: String) throws { lock.withLock { values[key] = nil } }
}

@MainActor
final class ApprovalCenterTests: XCTestCase {
    private var api: FakeApprovalKeysAPI!
    private var store: ApprovalKeyStore!
    private var center: ApprovalCenter!
    private let now = Date(timeIntervalSince1970: 1_790_000_000)

    override func setUp() async throws {
        api = FakeApprovalKeysAPI()
        store = ApprovalKeyStore(store: MemorySessionStore(), host: "journal.example", user: "alice")
        center = makeCenter()
    }

    private func makeCenter(provider: any ApprovalKeyProviding = SoftwareKeyProvider()) -> ApprovalCenter {
        let now = self.now
        return ApprovalCenter(api: api, keys: provider, store: store, user: "alice", deviceID: 3,
                              deviceName: "alice's iPhone", now: { now })
    }

    /// This device holds a key the account has, attached to `deviceID`.
    @discardableResult
    private func giveDeviceAKey(attachedTo deviceID: Int64? = 3) async throws -> StoredApprovalKey {
        let stored = try SoftwareKeyProvider().create()
        try store.save(stored)
        await api.set(keys: [ApprovalKeyDTO(keyID: stored.keyID, publicKey: ApprovalKeyEncoding.base64URL(stored.publicKey),
                                            name: "alice's iPhone", deviceID: deviceID)])
        return stored
    }

    private let request = ApprovalRequest(kind: .account, subject: ["op": "change_password"], headline: "Change password")

    /// Runs `sign` and answers the confirm sheet as soon as it shows.
    private func sign(_ request: ApprovalRequest, confirm: Bool = true) async throws -> SignedApproval? {
        let center = self.center!
        let task = Task { try await center.sign(request) }
        for _ in 0..<200 where center.prompt == nil && !task.isCancelled {
            try await Task.sleep(nanoseconds: 2_000_000)
            if center.prompt != nil { break }
        }
        if center.prompt != nil {
            if confirm { center.confirm() } else { center.cancel() }
        }
        return try await task.value
    }

    private func statement(_ approval: SignedApproval) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(approval.statement.utf8)) as? [String: Any])
    }

    // MARK: Subjects that can't be shown as signed

    func test_subjectWithABidiOverride_isRefusedBeforeTheSheet() async throws {
        try await giveDeviceAKey()
        let tricky = ApprovalRequest(kind: .account, subject: ["op": "drop_table", "table": "orders\u{202E}stset"],
                                     headline: "Drop a table")
        do {
            _ = try await sign(tricky)
            XCTFail("expected a refusal")
        } catch ApprovalError.subjectMismatch {
            XCTAssertNil(center.prompt)
        }
    }

    func test_subjectOverTheJournalsLimits_isRefusedBeforeTheSheet() async throws {
        try await giveDeviceAKey()
        let long = ApprovalRequest(kind: .account, subject: ["op": String(repeating: "x", count: 500)], headline: "Long")
        do {
            _ = try await sign(long)
            XCTFail("expected a refusal")
        } catch ApprovalError.subjectMismatch {}
    }

    // MARK: When nothing is signed

    func test_accountWithNoKey_goesUnsigned_andShowsNoSheet() async throws {
        let approval = try await center.sign(request)
        XCTAssertNil(approval)
        XCTAssertNil(center.prompt)
        let nonces = await api.nonces
        XCTAssertEqual(nonces, 0)
        XCTAssertEqual(center.status, .noAccountKey)
    }

    func test_accountWithOnlyRevokedKeys_goesUnsigned() async throws {
        await api.set(keys: [ApprovalKeyDTO(keyID: "aa", name: "old", deviceID: nil, revokedAt: now)])
        let approval = try await center.sign(request)
        XCTAssertNil(approval)
    }

    func test_accountHasAKey_thisDeviceHasNone_isAClearError() async {
        await api.set(keys: [ApprovalKeyDTO(keyID: "aa", name: "alice's Mac", deviceID: 8)])
        do {
            _ = try await center.sign(request)
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error as? ApprovalError, .noKeyOnThisDevice)
        }
        XCTAssertEqual(center.status, .noDeviceKey)
    }

    // MARK: The Coordinator settings lock

    func test_coordinatorSettingsLock_onlyWhenTheAccountHasAKeyThisDeviceCantSignWith() async throws {
        XCTAssertFalse(center.locksCoordinatorSettings, "before the keys are read")

        await center.refresh()
        XCTAssertEqual(center.status, .noAccountKey)
        XCTAssertFalse(center.locksCoordinatorSettings, "no key on the account: nothing to sign")

        await api.set(keys: [ApprovalKeyDTO(keyID: "aa", name: "alice's Mac", deviceID: 8)])
        await center.refresh()
        XCTAssertEqual(center.status, .noDeviceKey)
        XCTAssertTrue(center.locksCoordinatorSettings, "the account has a key and this device has none")

        let stored = try await giveDeviceAKey()
        await center.refresh()
        XCTAssertEqual(center.status, .ready)
        XCTAssertFalse(center.locksCoordinatorSettings, "this device can sign")

        await api.set(keys: [ApprovalKeyDTO(keyID: stored.keyID, name: "alice's iPhone", deviceID: 3, revokedAt: now),
                             ApprovalKeyDTO(keyID: "bb", name: "alice's Mac", deviceID: 8)])
        await center.refresh()
        XCTAssertEqual(center.status, .revoked)
        XCTAssertTrue(center.locksCoordinatorSettings, "this device's key was removed")
    }

    /// A key set up here whose follow-up read fails leaves the lock on with
    /// a load error (Settings then offers Try again); the next good read
    /// clears both.
    func test_coordinatorSettingsLock_staleAfterAFailedRead_clearsOnTheNextGoodOne() async throws {
        await api.set(keys: [ApprovalKeyDTO(keyID: "aa", name: "alice's Mac", deviceID: 8)])
        await center.refresh()
        XCTAssertTrue(center.locksCoordinatorSettings)

        let stored = try await giveDeviceAKey()
        await api.failNextRead()
        await center.refresh()
        XCTAssertTrue(center.locksCoordinatorSettings, "the failed read left the old answer")
        XCTAssertNotNil(center.loadError, "Settings offers Try again")

        await center.refresh()
        XCTAssertEqual(center.status, .ready)
        XCTAssertFalse(center.locksCoordinatorSettings, "Try again read the new key")
        XCTAssertNil(center.loadError)
        XCTAssertEqual(stored.keyID, center.deviceKeyID)
    }

    /// Leaving Settings calls the read off: that is no failure, so it sets
    /// no load error and Settings offers no Try again.
    func test_aCancelledRead_setsNoLoadError() async throws {
        // What `JournalAPI` throws for a called-off request.
        await api.set(keysError: JournalAPIError.transport("cancelled"))
        await center.refresh()
        XCTAssertNil(center.loadError)
        await api.set(keysError: CancellationError())
        await center.refresh()
        XCTAssertNil(center.loadError)
        await api.set(keysError: JournalAPIError.transport("offline"))
        await center.refresh()
        XCTAssertNotNil(center.loadError, "a real failure still shows")
    }

    func test_coordinatorSettingsLock_notWhileTheKeyOnlyNeedsReattaching() async throws {
        try await giveDeviceAKey(attachedTo: 9)
        await center.refresh()
        XCTAssertEqual(center.status, .needsAttach)
        XCTAssertFalse(center.locksCoordinatorSettings, "signing re-attaches the key first")
    }

    func test_thisDevicesKeyWasRevoked_isAClearError() async throws {
        let stored = try await giveDeviceAKey()
        await api.set(keys: [ApprovalKeyDTO(keyID: stored.keyID, name: "alice's iPhone", deviceID: 3, revokedAt: now),
                             ApprovalKeyDTO(keyID: "bb", name: "alice's Mac", deviceID: 8)])
        do {
            _ = try await center.sign(request)
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error as? ApprovalError, .keyRevoked)
        }
        XCTAssertEqual(center.status, .revoked)
    }

    func test_serverWithoutApprovalKeys_goesUnsigned_evenWhenThisDeviceHoldsAKey() async throws {
        // The route does not exist on a server from before approval keys.
        try await giveDeviceAKey()
        await api.set(keysError: JournalAPIError.notFound)
        let approval = try await center.sign(request)
        XCTAssertNil(approval)
        XCTAssertNil(center.prompt)
        XCTAssertEqual(center.status, .disabled)
        XCTAssertNil(center.loadError)
    }

    func test_keysCannotBeRead_isNotSilentlyUnsigned() async throws {
        try await giveDeviceAKey()
        await api.set(keysError: JournalAPIError.transport("offline"))
        do {
            _ = try await center.sign(request)
            XCTFail("expected the read failure")
        } catch {
            XCTAssertEqual(error as? JournalAPIError, .transport("offline"))
        }
    }

    // MARK: Signing

    func test_sign_showsTheRequest_thenSignsAStatementTheKeyVerifies() async throws {
        let stored = try await giveDeviceAKey()
        let center = self.center!
        let task = Task { try await center.sign(self.request) }
        while center.prompt == nil { try await Task.sleep(nanoseconds: 2_000_000) }
        // The sheet is up and nothing has been fetched or signed yet.
        XCTAssertEqual(center.prompt?.request, request)
        XCTAssertEqual(center.prompt?.fingerprint, ApprovalKeyEncoding.fingerprint(keyID: stored.keyID))
        XCTAssertEqual(center.prompt?.method, "Face ID")
        let before = await api.nonces
        XCTAssertEqual(before, 0, "the nonce's five minutes start when the user confirms")
        center.confirm()
        let signedOrNil = try await task.value
        let approval = try XCTUnwrap(signedOrNil)
        XCTAssertNil(center.prompt)

        let s = try statement(approval)
        XCTAssertEqual(s["type"] as? String, "account")
        XCTAssertEqual(s["journal"] as? String, "journal.example")
        XCTAssertEqual(s["user"] as? String, "alice")
        XCTAssertEqual(s["key_id"] as? String, stored.keyID)
        XCTAssertEqual(s["nonce"] as? String, "nonce-1")
        XCTAssertEqual((s["signed_at"] as? NSNumber)?.int64Value, 1_790_000_000_000)
        XCTAssertEqual(s["subject"] as? [String: String], ["op": "change_password"])
        XCTAssertEqual(s["v"] as? Int, 1)
        XCTAssertEqual(s.count, 8)

        let der = try XCTUnwrap(ApprovalKeyEncoding.data(base64URL: approval.signature))
        let pub = try P256.Signing.PublicKey(x963Representation: stored.publicKey)
        XCTAssertTrue(pub.isValidSignature(try P256.Signing.ECDSASignature(derRepresentation: der),
                                           for: Data(approval.statement.utf8)))
    }

    func test_sign_itemTap_carriesItemActionAndDigest() async throws {
        try await giveDeviceAKey()
        let digest = PromptDigest.item(title: "Deploy box-a", body: "Roll out the new build?")
        let signedOrNil = try await sign(ApprovalRequest(
            kind: .itemTap(itemID: "it_abc123", num: 7, replyTo: nil, action: "Approve", promptDigest: digest),
            subject: ["box": "box-a"], headline: "Deploy box-a", reference: "#7", button: "Approve"))
        let approval = try XCTUnwrap(signedOrNil)
        let s = try statement(approval)
        XCTAssertEqual(s["type"] as? String, "item_tap")
        XCTAssertEqual(s["action"] as? String, "Approve")
        XCTAssertEqual(s["prompt_digest"] as? String, digest)
        let item = try XCTUnwrap(s["item"] as? [String: Any])
        XCTAssertEqual(item["id"] as? String, "it_abc123")
        XCTAssertEqual(item["num"] as? Int, 7)
        XCTAssertTrue(item["reply_to"] is NSNull)
    }

    func test_cancel_throwsCancelled_andNothingIsFetched() async throws {
        try await giveDeviceAKey()
        do {
            _ = try await sign(request, confirm: false)
            XCTFail("expected cancel")
        } catch {
            XCTAssertEqual(error as? ApprovalKeyFailure, .cancelled)
        }
        let nonces = await api.nonces
        XCTAssertEqual(nonces, 0)
        XCTAssertNil(center.prompt)
    }

    func test_twoRequests_areShownOneAfterTheOther() async throws {
        try await giveDeviceAKey()
        let center = self.center!
        let first = Task { try await center.sign(self.request) }
        while center.prompt == nil { try await Task.sleep(nanoseconds: 2_000_000) }
        let other = ApprovalRequest(kind: .account, subject: ["op": "link_device", "code": "BCDF2345"], headline: "Sign in a new device")
        let second = Task { try await center.sign(other) }
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(center.prompt?.request, request, "the second waits behind the first")
        center.confirm()
        _ = try await first.value
        while center.prompt?.request != other { try await Task.sleep(nanoseconds: 2_000_000) }
        center.confirm()
        let signedOrNil = try await second.value
        let approval = try XCTUnwrap(signedOrNil)
        XCTAssertEqual(try statement(approval)["subject"] as? [String: String], ["op": "link_device", "code": "BCDF2345"])
    }

    // MARK: Attach after signing in again

    func test_keyAttachedToNoDevice_isAttachedBeforeAnythingElseIsSigned() async throws {
        let stored = try await giveDeviceAKey(attachedTo: nil)
        await center.refresh()
        XCTAssertEqual(center.status, .needsAttach)
        let signedOrNil = try await sign(request)
        let approval = try XCTUnwrap(signedOrNil)
        let attached = await api.attached
        XCTAssertEqual(attached.count, 1)
        let attach = try statement(attached[0])
        XCTAssertEqual(attach["type"] as? String, "account")
        XCTAssertEqual(attach["subject"] as? [String: String], ["op": "attach_key", "key_id": stored.keyID])
        XCTAssertEqual(attach["nonce"] as? String, "nonce-1")
        // The request itself is signed after, with its own nonce.
        XCTAssertEqual(try statement(approval)["nonce"] as? String, "nonce-2")
        XCTAssertEqual(center.status, .ready)
    }

    func test_keyAttachedToAnOldSignIn_needsAttach() async throws {
        try await giveDeviceAKey(attachedTo: 1)
        await center.refresh()
        XCTAssertEqual(center.status, .needsAttach)
        try await center.attach()
        XCTAssertEqual(center.status, .ready)
        let attached = await api.attached
        XCTAssertEqual(attached.count, 1)
    }

    // MARK: Enrolment

    func test_enrolWithPasswordAndCode_createsAndKeepsTheKey() async throws {
        await center.refresh()
        XCTAssertEqual(center.status, .noAccountKey)
        try await center.enrol(password: "pw", code: "123456")
        XCTAssertEqual(center.status, .ready)
        let stored = try XCTUnwrap(store.load())
        let keys = await api.keys
        XCTAssertEqual(keys.map(\.keyID), [stored.keyID])
        XCTAssertEqual(keys.first?.name, "alice's iPhone")
        XCTAssertEqual(center.deviceFingerprint, ApprovalKeyEncoding.fingerprint(keyID: stored.keyID))
    }

    func test_enrolRefused_keepsNoKey() async throws {
        await api.set(enrolError: ApprovalKeyError.badCode)
        do {
            try await center.enrol(password: "pw", code: "000000")
            XCTFail("expected bad code")
        } catch {
            XCTAssertEqual(error as? ApprovalKeyError, .badCode)
        }
        // The key made for the attempt is kept for the next try (the same
        // key, so a retry after a typo does not litter the account), but
        // the account has none and nothing can be signed.
        XCTAssertEqual(center.status, .noAccountKey)
        let keys = await api.keys
        XCTAssertTrue(keys.isEmpty)
    }

    func test_askAnotherDevice_thenApprovedThere() async throws {
        await api.set(keys: [ApprovalKeyDTO(keyID: "aa", name: "alice's Mac", deviceID: 8)])
        await center.refresh()
        XCTAssertEqual(center.status, .noDeviceKey)
        try await center.requestFromAnotherDevice()
        XCTAssertEqual(center.status, .waitingForApproval)
        let stored = try XCTUnwrap(store.load())
        XCTAssertEqual(center.deviceFingerprint, ApprovalKeyEncoding.fingerprint(keyID: stored.keyID))
        // The other device approves: the key appears on the account.
        await api.set(keys: [ApprovalKeyDTO(keyID: "aa", name: "alice's Mac", deviceID: 8),
                             ApprovalKeyDTO(keyID: stored.keyID, name: "alice's iPhone", deviceID: 3, enrolledVia: .device)])
        await api.set(requests: [])
        await center.refresh()
        XCTAssertEqual(center.status, .ready)
    }

    func test_approveAnotherDevicesRequest_signsEnrolKeyForItsFingerprint() async throws {
        try await giveDeviceAKey()
        let newKeyID = String(repeating: "cd", count: 32)
        await api.set(requests: [ApprovalKeyRequestDTO(id: "kr_1", keyID: newKeyID, name: "alice's Mac")])
        await center.refresh()
        let request = try XCTUnwrap(center.state?.requests.first)
        let center = self.center!
        let task = Task { try await center.approve(request) }
        while center.prompt == nil { try await Task.sleep(nanoseconds: 2_000_000) }
        XCTAssertEqual(center.prompt?.request.subject, ["op": "enrol_key", "key_id": newKeyID])
        center.confirm()
        try await task.value
        let approved = await api.approvedRequests
        XCTAssertEqual(approved.first?.id, "kr_1")
        XCTAssertEqual(try statement(approved[0].approval)["subject"] as? [String: String],
                       ["op": "enrol_key", "key_id": newKeyID])
    }

    // MARK: Passkeys

    private let passkeyID = String(repeating: "ef", count: 32)
    private let credentialHash = String(repeating: "0a", count: 32)
    private let browser = ApprovalKeyDevice(id: 21, name: "Chrome", platform: "web",
                                            signedInAt: Date(timeIntervalSince1970: 1_790_000_000))

    private var passkeySubject: ApprovalSubject {
        ["op": "enrol_key", "key_id": passkeyID, "kind": "passkey", "rp_id": "chat.example",
         "origin": "https://chat.example", "credential_id_sha256": credentialHash, "name": "Work laptop",
         "synced": "true"]
    }

    private func passkeyRequest(subject: ApprovalSubject?) -> ApprovalKeyRequestDTO {
        ApprovalKeyRequestDTO(id: "kr_p", keyID: passkeyID, name: "Work laptop", kind: .passkey, device: browser,
                              subject: subject, origin: "https://chat.example", rpID: "chat.example", synced: true)
    }

    /// Starts `work`, waits for the confirm sheet and confirms it.
    private func confirming(_ work: @escaping @MainActor () async throws -> Void) async throws -> ApprovalRequest {
        let center = self.center!
        let task = Task { try await work() }
        while center.prompt == nil { try await Task.sleep(nanoseconds: 2_000_000) }
        let shown = try XCTUnwrap(center.prompt?.request)
        center.confirm()
        try await task.value
        return shown
    }

    func test_approvePasskeyRequest_signsThePublishedSubject_andShowsTheAskingDevice() async throws {
        try await giveDeviceAKey()
        await api.set(requests: [passkeyRequest(subject: passkeySubject)])
        await center.refresh()
        let request = try XCTUnwrap(center.state?.requests.first)
        let center = self.center!
        let shown = try await confirming { try await center.approve(request) }
        XCTAssertEqual(shown.subject, passkeySubject)
        let detail = try XCTUnwrap(shown.detail)
        XCTAssertTrue(detail.contains("Chrome · Web browser · signed in"), detail)
        XCTAssertTrue(detail.contains("https://chat.example"), detail)
        XCTAssertTrue(detail.contains("synced passkey") || detail.contains("A synced passkey"), detail)
        XCTAssertTrue(detail.contains(String(passkeyID.prefix(8))), detail)
        let approved = await api.approvedRequests
        XCTAssertEqual(try statement(approved[0].approval)["subject"] as? [String: String], passkeySubject)
    }

    func test_passkeyRequestWhoseSubjectSaysSomethingElse_isRefusedBeforeTheSheet() async throws {
        try await giveDeviceAKey()
        var forged = [String: ApprovalSubject]()
        forged["another key"] = passkeySubject.merging(["key_id": String(repeating: "12", count: 32)]) { $1 }
        forged["another origin"] = passkeySubject.merging(["origin": "https://evil.example"]) { $1 }
        forged["rp id not the origin's host"] = passkeySubject.merging(["rp_id": "example"]) { $1 }
        forged["another name"] = passkeySubject.merging(["name": "Phone"]) { $1 }
        forged["synced, where the card says so"] = passkeySubject.merging(["synced": "false"]) { $1 }
        forged["no synced member"] = passkeySubject.filter { $0.key != "synced" }
        forged["an extra member"] = passkeySubject.merging(["extra": "1"]) { $1 }
        forged["an enclave kind"] = passkeySubject.merging(["kind": "enclave"]) { $1 }
        forged["a short form"] = ["op": "enrol_key", "key_id": passkeyID]
        forged["a credential hash that is not one"] = passkeySubject.merging(["credential_id_sha256": "x"]) { $1 }
        for (label, subject) in forged {
            await api.set(requests: [passkeyRequest(subject: subject)])
            await center.refresh()
            let request = try XCTUnwrap(center.state?.requests.first)
            do {
                try await center.approve(request)
                XCTFail("\(label): signed")
            } catch ApprovalError.subjectMismatch {
                XCTAssertNil(center.prompt, label)
            }
        }
        // And none published at all.
        await api.set(requests: [passkeyRequest(subject: nil)])
        await center.refresh()
        do {
            try await center.approve(XCTUnwrap(center.state?.requests.first))
            XCTFail("signed with no subject")
        } catch ApprovalError.subjectMismatch {}
        let approved = await api.approvedRequests
        XCTAssertTrue(approved.isEmpty)
    }

    func test_enclaveRequest_withAPublishedSubjectThatDiffers_isRefused() async throws {
        try await giveDeviceAKey()
        let newKeyID = String(repeating: "cd", count: 32)
        await api.set(requests: [ApprovalKeyRequestDTO(id: "kr_1", keyID: newKeyID, name: "Mac", device: browser,
                                                       subject: ["op": "enrol_key", "key_id": passkeyID])])
        await center.refresh()
        do {
            try await center.approve(XCTUnwrap(center.state?.requests.first))
            XCTFail("signed")
        } catch ApprovalError.subjectMismatch {}
    }

    func test_approveAttachRequest_signsAttachKeyForTheDevice() async throws {
        try await giveDeviceAKey()
        await api.add(key: ApprovalKeyDTO(keyID: passkeyID, name: "Work laptop", deviceID: nil, kind: .passkey,
                                          origin: "https://chat.example", rpID: "chat.example"))
        let subject: ApprovalSubject = ["op": "attach_key", "key_id": passkeyID, "device": "21"]
        await api.set(attachRequests: [ApprovalKeyAttachRequestDTO(id: "ar_1", keyID: passkeyID, name: "Work laptop",
                                                                   origin: "https://chat.example", device: browser,
                                                                   subject: subject)])
        await center.refresh()
        let request = try XCTUnwrap(center.state?.attachRequests.first)
        let center = self.center!
        let shown = try await confirming { try await center.approveAttach(request) }
        XCTAssertEqual(shown.subject, subject)
        XCTAssertTrue(shown.detail?.contains("Chrome · Web browser") ?? false)
        let approved = await api.approvedAttaches
        XCTAssertEqual(approved.first?.id, "ar_1")
        XCTAssertEqual(try statement(approved[0].approval)["subject"] as? [String: String], subject)
        XCTAssertEqual(try statement(approved[0].approval)["type"] as? String, "account")
    }

    func test_attachRequestForAnotherDeviceOrKey_isRefused() async throws {
        try await giveDeviceAKey()
        await api.add(key: ApprovalKeyDTO(keyID: passkeyID, name: "Work laptop", deviceID: nil, kind: .passkey))
        for subject: ApprovalSubject in [["op": "attach_key", "key_id": passkeyID, "device": "22"],
                                         ["op": "attach_key", "key_id": passkeyID],
                                         ["op": "enrol_key", "key_id": passkeyID, "device": "21"]] {
            await api.set(attachRequests: [ApprovalKeyAttachRequestDTO(id: "ar_1", keyID: passkeyID, name: "Work laptop",
                                                                       device: browser, subject: subject)])
            await center.refresh()
            do {
                try await center.approveAttach(XCTUnwrap(center.state?.attachRequests.first))
                XCTFail("signed \(subject)")
            } catch ApprovalError.subjectMismatch {}
        }
        // An attach request for an app key (never a passkey) is refused too.
        let stored = try XCTUnwrap(store.load())
        await api.set(attachRequests: [ApprovalKeyAttachRequestDTO(
            id: "ar_2", keyID: stored.keyID, name: "iPhone", device: browser,
            subject: ["op": "attach_key", "key_id": stored.keyID, "device": "21"])])
        await center.refresh()
        do {
            try await center.approveAttach(XCTUnwrap(center.state?.attachRequests.first))
            XCTFail("signed an app key's move")
        } catch ApprovalError.subjectMismatch {}
        let approved = await api.approvedAttaches
        XCTAssertTrue(approved.isEmpty)
    }

    func test_confirmSuspendedPasskey_signsConfirmKey() async throws {
        try await giveDeviceAKey()
        await api.add(key: ApprovalKeyDTO(keyID: passkeyID, name: "Work laptop", deviceID: 21, kind: .passkey,
                                          suspendedAt: Date()))
        await center.refresh()
        let key = try XCTUnwrap(center.state?.key(passkeyID))
        let center = self.center!
        let shown = try await confirming { try await center.confirmPasskey(key) }
        XCTAssertEqual(shown.subject, ["op": "confirm_key", "key_id": passkeyID])
        let confirmed = await api.confirmed
        XCTAssertEqual(confirmed.first?.keyID, passkeyID)
    }

    func test_removingTheLastAppKey_namesThePasskeysThatGoWithIt() async throws {
        let stored = try await giveDeviceAKey()
        await api.set(keys: [ApprovalKeyDTO(keyID: stored.keyID, publicKey: ApprovalKeyEncoding.base64URL(stored.publicKey),
                                            name: "alice's iPhone", deviceID: 3, revokesPasskeys: [passkeyID]),
                             ApprovalKeyDTO(keyID: passkeyID, name: "Work laptop", deviceID: 21, kind: .passkey)])
        await center.refresh()
        let key = try XCTUnwrap(center.state?.key(stored.keyID))
        XCTAssertEqual(center.passkeysRemoved(with: key).map(\.name), ["Work laptop"])
        let center = self.center!
        let shown = try await confirming { try await center.revoke(key) }
        XCTAssertTrue(shown.detail?.contains("Work laptop (\(passkeyID.prefix(8)))") ?? false, shown.detail ?? "")
    }

    func test_passkeysRemovedWith_readsTheLatestState_notTheCopyGiven() async throws {
        let stored = try await giveDeviceAKey()
        await center.refresh()
        let before = try XCTUnwrap(center.state?.key(stored.keyID))
        XCTAssertTrue(center.passkeysRemoved(with: before).isEmpty)
        // Another app key went meanwhile: this one is now the last.
        await api.set(keys: [ApprovalKeyDTO(keyID: stored.keyID, publicKey: ApprovalKeyEncoding.base64URL(stored.publicKey),
                                            name: "alice's iPhone", deviceID: 3, revokesPasskeys: [passkeyID]),
                             ApprovalKeyDTO(keyID: passkeyID, name: "Work laptop", deviceID: 21, kind: .passkey)])
        await center.refresh()
        XCTAssertEqual(center.passkeysRemoved(with: before).map(\.name), ["Work laptop"])
        let center = self.center!
        let shown = try await confirming { try await center.revoke(before) }
        XCTAssertTrue(shown.detail?.contains("Work laptop") ?? false)
    }

    func test_removeWarning_comesFromTheReadItIsSignedAgainst() async throws {
        let stored = try await giveDeviceAKey()
        await center.refresh()
        let before = try XCTUnwrap(center.state?.key(stored.keyID))
        // This key became the last app key, and the next read fails: no
        // sheet may be shown that leaves out the passkeys going with it.
        await api.set(keys: [ApprovalKeyDTO(keyID: stored.keyID, publicKey: ApprovalKeyEncoding.base64URL(stored.publicKey),
                                            name: "alice's iPhone", deviceID: 3, revokesPasskeys: [passkeyID]),
                             ApprovalKeyDTO(keyID: passkeyID, name: "Work laptop", deviceID: 21, kind: .passkey)])
        await api.failNextRead()
        let center = self.center!
        let task = Task { try await center.revoke(before) }
        var finished = false
        Task { _ = try? await task.value; finished = true }
        while center.prompt == nil && !finished { try await Task.sleep(nanoseconds: 2_000_000) }
        if let shown = center.prompt?.request {
            XCTAssertTrue(shown.detail?.contains("Work laptop") ?? false, shown.detail ?? "")
            center.cancel()
        }
        _ = try? await task.value
        let revoked = await api.revoked
        XCTAssertTrue(revoked.isEmpty)
    }

    func test_aPasskeyAlone_neverCountsAsTheAccountHavingAKey() async throws {
        await api.set(keys: [ApprovalKeyDTO(keyID: passkeyID, name: "Work laptop", deviceID: 21, kind: .passkey)])
        await center.refresh()
        XCTAssertFalse(center.accountHasKey)
        XCTAssertEqual(center.status, .noAccountKey)
    }

    func test_removeThisDevicesKey_signsRevoke_andDeletesIt() async throws {
        let stored = try await giveDeviceAKey()
        await center.refresh()
        let key = try XCTUnwrap(center.state?.keys.first)
        let center = self.center!
        let task = Task { try await center.revoke(key) }
        while center.prompt == nil { try await Task.sleep(nanoseconds: 2_000_000) }
        center.confirm()
        try await task.value
        let revoked = await api.revoked
        XCTAssertEqual(revoked.first?.keyID, stored.keyID)
        XCTAssertNotNil(revoked.first?.approval)
        XCTAssertNil(store.load(), "a removed key can never be used again, so it is deleted")
        XCTAssertEqual(center.status, .noAccountKey)
    }

    func test_removeWithPasswordAndCode_whenThisDeviceCannotSign() async throws {
        await api.set(keys: [ApprovalKeyDTO(keyID: "aa", name: "lost phone", deviceID: 8)])
        await center.refresh()
        try await center.revoke(XCTUnwrap(center.state?.keys.first), password: "pw", code: "123456")
        let revoked = await api.revoked
        XCTAssertEqual(revoked.first?.keyID, "aa")
        XCTAssertNil(revoked.first?.approval)
    }

    // MARK: Status

    func test_status_disabledAndUnavailable() async throws {
        await api.set(enabled: false)
        await center.refresh()
        XCTAssertEqual(center.status, .disabled)

        await api.set(enabled: true)
        center = makeCenter(provider: SoftwareKeyProvider(availability: .unavailable(advice: "Do it on your iPhone.")))
        await center.refresh()
        XCTAssertEqual(center.status, .unavailable(advice: "Do it on your iPhone."))
    }

    func test_sign_onADeviceThatCannotHoldAKey_whenTheAccountHasOne() async {
        await api.set(keys: [ApprovalKeyDTO(keyID: "aa", name: "alice's iPhone", deviceID: 8)])
        center = makeCenter(provider: SoftwareKeyProvider(availability: .unavailable(advice: "Do it on your iPhone.")))
        do {
            _ = try await center.sign(request)
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error as? ApprovalError, .noKeyOnThisDevice)
        }
    }
}
