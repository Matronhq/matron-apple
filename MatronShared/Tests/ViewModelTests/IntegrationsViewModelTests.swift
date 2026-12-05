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
}

