import XCTest
import MatronModels
import MatronJournal
@testable import MatronViewModels

@MainActor
final class IntegrationsViewModelTests: XCTestCase {
    private func model() -> IntegrationsViewModel {
        IntegrationsViewModel(api: IntegrationsDemoData(), serverURL: URL(string: "https://journal.example.com")!)
    }

    func testLoadListsLiveBeforeRevoked() async {
        let model = model()
        await model.load()
        XCTAssertEqual(model.live.map(\.slug), ["github", "backups", "uptime"])
        XCTAssertEqual(model.revoked.map(\.slug), ["old-relay"])
        XCTAssertEqual(model.removed.map(\.displayName), ["Staging deploys"])
    }

    func testARemovedIntegrationKeepsOnlyItsChanges() async throws {
        let model = model()
        await model.load()
        let removed = try XCTUnwrap(model.removed.first)
        await model.loadLogs(for: removed)
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.changes[removed.id]?.first?.title, "Removed")
        XCTAssertNil(model.writes[removed.id], "a removed integration's writes route answers 404")
    }

    func testCreateShowsTheTokenOnce() async throws {
        let model = model()
        await model.load()
        let ok = await model.create(name: "  Disk   watcher ", slug: "disk", scopes: Set(IntegrationScope.defaults))
        XCTAssertTrue(ok)
        let token = try XCTUnwrap(model.shownToken)
        XCTAssertTrue(token.token.hasPrefix("mti_"))
        XCTAssertEqual(token.integration.displayName, "Disk watcher")
        XCTAssertEqual(token.integration.scopes, [.messages, .notices, .updateOwn])
        model.dismissToken()
        XCTAssertNil(model.shownToken)
        XCTAssertTrue(model.live.contains { $0.slug == "disk" })
    }

    func testCreateRefusesABadSlugWithoutCallingTheJournal() async {
        let model = model()
        await model.load()
        let ok = await model.create(name: "Disk", slug: "Disk Watcher", scopes: [])
        XCTAssertFalse(ok)
        XCTAssertNotNil(model.errorMessage)
        XCTAssertNil(model.shownToken)
        let reserved = await model.create(name: "Journal", slug: "journal", scopes: [])
        XCTAssertFalse(reserved)
    }

    func testATakenSlugIsRefusedInWords() async {
        let model = model()
        await model.load()
        let ok = await model.create(name: "GitHub again", slug: "github", scopes: [])
        XCTAssertFalse(ok)
        XCTAssertEqual(model.errorMessage, IntegrationError.slugTaken.localizedDescription)
    }

    func testRevokeMovesItToRevoked() async throws {
        let model = model()
        await model.load()
        let github = try XCTUnwrap(model.live.first { $0.slug == "github" })
        await model.revoke(github)
        XCTAssertTrue(model.revoked.contains { $0.slug == "github" })
        XCTAssertFalse(model.live.contains { $0.slug == "github" })
    }

    func testQuietAndScopes() async throws {
        let model = model()
        await model.load()
        let uptime = try XCTUnwrap(model.live.first { $0.slug == "uptime" })
        await model.setQuiet(uptime, true)
        XCTAssertEqual(model.integration(id: uptime.id)?.pushLevel, .quiet)
        await model.setScopes(uptime, [.messages, .questions])
        XCTAssertEqual(model.integration(id: uptime.id)?.scopes, [.messages, .questions])
    }

    func testSlugSuggestions() {
        XCTAssertEqual(IntegrationSlug.suggested(from: "GitHub Actions"), "github-actions")
        XCTAssertEqual(IntegrationSlug.suggested(from: "  Nightly: backups! "), "nightly-backups")
        XCTAssertTrue(IntegrationSlug.isValid("ci-2"))
        XCTAssertFalse(IntegrationSlug.isValid("-ci"))
        XCTAssertFalse(IntegrationSlug.isValid(String(repeating: "a", count: 33)))
    }

    func testCurlExampleLeavesTheTokenOut() {
        let curl = IntegrationToken.curlExample(serverURL: URL(string: "https://journal.example.com/")!)
        XCTAssertTrue(curl.contains("https://journal.example.com/integration/v1/messages"))
        XCTAssertTrue(curl.contains("$MATRON_TOKEN"))
    }

    func testDecodesTheListRow() throws {
        let row: [String: Any] = [
            "id": 77, "slug": "github", "display_name": "GitHub", "scopes": ["messages", "questions", "bogus"],
            "push_level": "quiet", "last_write_at": 1_700_000_000_000, "writes_today": 4,
            "feed_convo_id": "c9",
        ]
        let integration = try XCTUnwrap(Integration(json: row))
        XCTAssertEqual(integration.scopes, [.messages, .questions])
        XCTAssertEqual(integration.pushLevel, .quiet)
        XCTAssertEqual(integration.writesToday, 4)
        XCTAssertFalse(integration.isRevoked)
    }

    func testDecodesARemovedRow() throws {
        let removed = try XCTUnwrap(Integration(json: [
            "id": 78, "slug": NSNull(), "display_name": "Staging deploys", "scopes": ["messages"],
            "revoked": true, "revoked_at": 1_700_000_000_000, "removed": true, "removed_at": 1_700_000_100_000,
        ]))
        XCTAssertTrue(removed.isRevoked)
        XCTAssertTrue(removed.isRemoved)
        XCTAssertEqual(removed.slug, "")
        // Flags without times still count.
        let flagged = try XCTUnwrap(Integration(json: [
            "id": 79, "display_name": "Old", "revoked": true, "removed": true,
        ]))
        XCTAssertTrue(flagged.isRevoked && flagged.isRemoved)
        // A live row still needs its slug.
        XCTAssertNil(Integration(json: ["id": 80, "display_name": "No slug"]))
    }

    func testRemovingALiveOneRevokesItFirst() async throws {
        let model = model()
        await model.load()
        let live = try XCTUnwrap(model.live.first)
        let done = await model.remove(live)
        XCTAssertTrue(done)
        XCTAssertNil(model.errorMessage)
        let removed = try XCTUnwrap(model.integration(id: live.id))
        XCTAssertTrue(removed.isRevoked && removed.isRemoved)
        XCTAssertFalse(model.live.contains { $0.id == live.id })
    }

    func testRemovingARevokedOneKeepsTheHistory() async throws {
        let model = model()
        await model.load()
        let revoked = try XCTUnwrap(model.revoked.first)
        let removed = await model.remove(revoked)
        XCTAssertTrue(removed)
        XCTAssertNil(model.errorMessage)
        XCTAssertTrue(model.revoked.isEmpty)
        XCTAssertTrue(model.removed.contains { $0.id == revoked.id && $0.slug.isEmpty })
        await model.loadLogs(for: try XCTUnwrap(model.integration(id: revoked.id)))
        XCTAssertNotNil(model.changes[revoked.id])
    }

    // MARK: Step-up

    func testReconfirmLiftsTheSuspension() async throws {
        let model = model()
        await model.load()
        let uptime = try XCTUnwrap(model.live.first { $0.slug == "uptime" })
        XCTAssertTrue(uptime.isSuspended)
        let done = await model.confirm(uptime)
        XCTAssertTrue(done)
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.integration(id: uptime.id)?.isSuspended, false)
    }

    func testCancellingFaceIDShowsNoError() async throws {
        let api = StepUpRecorder(failure: ApprovalKeyFailure.cancelled)
        let model = IntegrationsViewModel(api: api, serverURL: URL(string: "https://journal.example.com")!)
        await model.load()
        let ci = try XCTUnwrap(model.live.first)
        let rotated = await model.rotate(ci)
        let confirmed = await model.confirm(ci)
        let created = await model.create(name: "Disk", slug: "disk", scopes: [.messages])
        let widened = await model.setScopes(ci, [.messages, .questions])
        XCTAssertFalse(rotated || confirmed || created || widened)
        XCTAssertNil(model.errorMessage, "backing out of Face ID is not an error")
        XCTAssertNil(model.shownToken)
    }

    func testAnAccountWithNoKeyIsToldWhatToDo() async throws {
        let api = StepUpRecorder(failure: IntegrationError.approvalKeyNeeded)
        let model = IntegrationsViewModel(api: api, serverURL: URL(string: "https://journal.example.com")!)
        await model.load()
        let ok = await model.create(name: "Disk", slug: "disk", scopes: [.messages])
        XCTAssertFalse(ok)
        XCTAssertEqual(model.errorMessage, IntegrationError.approvalKeyNeeded.localizedDescription)
        XCTAssertTrue(model.errorMessage?.contains("approval key") == true)
    }

    func testStaleScopesThatTurnOutToWidenAreSentSigned() async throws {
        // Another device took questions away; this screen still shows them.
        // Turning notices off here looks like a narrowing, but the journal
        // sees questions being added back.
        let api = StepUpRecorder(failure: nil, journalScopes: [.messages, .notices])
        let model = IntegrationsViewModel(api: api, serverURL: URL(string: "https://journal.example.com")!)
        await model.load()
        let stale = Integration(id: 1, slug: "ci", displayName: "CI", scopes: [.messages, .notices, .questions])
        let ok = await model.setScopes(stale, [.messages, .questions])
        XCTAssertTrue(ok)
        XCTAssertNil(model.errorMessage)
        let calls = await api.calls
        XCTAssertEqual(calls, ["update refused", "widen messages,questions"])
    }

    func testOnlyAddingAScopeAsksForFaceID() async throws {
        let api = StepUpRecorder(failure: nil)
        let model = IntegrationsViewModel(api: api, serverURL: URL(string: "https://journal.example.com")!)
        await model.load()
        let ci = try XCTUnwrap(model.live.first)
        await model.setScopes(ci, [.messages])
        await model.setScopes(try XCTUnwrap(model.integration(id: ci.id)), [.messages, .questions])
        // Swapping one scope for another still adds one.
        await model.setScopes(try XCTUnwrap(model.integration(id: ci.id)), [.notices])
        let calls = await api.calls
        XCTAssertEqual(calls, ["update messages", "widen messages,questions", "widen notices"])
    }
}

/// One live integration with messages and notices; records which calls
/// were made, and fails every signed one with `failure` when given.
private actor StepUpRecorder: IntegrationsProviding {
    private var integration = Integration(id: 1, slug: "ci", displayName: "CI", scopes: [.messages, .notices],
                                          suspendedAt: Date())
    private let failure: Error?
    /// What the journal holds, when it differs from what the list showed:
    /// an unsigned change that adds to these is refused.
    private let journalScopes: [IntegrationScope]?
    private(set) var calls: [String] = []

    init(failure: Error?, journalScopes: [IntegrationScope]? = nil) {
        self.failure = failure; self.journalScopes = journalScopes
    }

    private func signed() throws { if let failure { throw failure } }
    private func names(_ scopes: [IntegrationScope]) -> String { scopes.map(\.rawValue).joined(separator: ",") }

    func listIntegrations() async throws -> [Integration] { [integration] }
    func createIntegration(slug: String, displayName: String, scopes: [IntegrationScope]) async throws -> IntegrationToken {
        try signed()
        return IntegrationToken(integration: integration, token: "mti_x")
    }
    func updateIntegration(id: Int64, displayName: String?, scopes: [IntegrationScope]?,
                           pushLevel: IntegrationPushLevel?) async throws -> Integration {
        if let journalScopes, let scopes, !Set(scopes).isSubset(of: Set(journalScopes)) {
            calls.append("update refused")
            throw IntegrationError.approvalKeyNeeded
        }
        calls.append("update " + names(scopes ?? []))
        integration = Integration(id: 1, slug: "ci", displayName: "CI", scopes: scopes ?? integration.scopes)
        return integration
    }
    func widenIntegrationScopes(id: Int64, name: String, scopes: [IntegrationScope]) async throws -> Integration {
        try signed()
        calls.append("widen " + names(scopes))
        integration = Integration(id: 1, slug: "ci", displayName: "CI", scopes: scopes)
        return integration
    }
    func rotateIntegrationToken(id: Int64, name: String) async throws -> IntegrationToken {
        try signed()
        return IntegrationToken(integration: integration, token: "mti_y")
    }
    func confirmIntegration(id: Int64, name: String) async throws -> Integration {
        try signed()
        return integration
    }
    func revokeIntegration(id: Int64) async throws -> Integration { integration }
    func removeIntegration(id: Int64) async throws -> Int { 0 }
    func integrationWrites(id: Int64, limit: Int) async throws -> [IntegrationWrite] { [] }
    func integrationChanges(id: Int64, limit: Int) async throws -> [IntegrationChange] { [] }
}
