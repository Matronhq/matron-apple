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
}
