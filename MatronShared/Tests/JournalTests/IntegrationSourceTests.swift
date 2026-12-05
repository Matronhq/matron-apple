import XCTest
import MatronModels
import MatronEvents
@testable import MatronJournal

/// Integration identities: an item, comment or feed message an
/// integration wrote carries `source: {type: "integration", …}`, and the
/// apps name the integration ("from GitHub") instead of a box. Everything
/// stays as before while the switch is off.
final class IntegrationSourceTests: XCTestCase {
    private let itemJSON: [String: Any] = [
        "id": "it_1", "num": 12, "kind": "question", "state": "open", "title": "Deploy to staging?",
        "origin_convo_id": "feed1", "created_by": "agent", "awaiting": "user",
        "created_at": 1_700_000_000_000, "updated_at": 1_700_000_001_000,
        "source": ["type": "integration", "slug": "github", "display_name": "GitHub"],
    ]
    private let commentJSON: [String: Any] = [
        "id": "cm_1", "item_id": "it_1", "author": "agent", "kind": "comment", "body": "Build 41 passed",
        "device_id": 77, "created_at": 1_700_000_002_000,
        "source": ["type": "integration", "slug": "github", "display_name": "GitHub"],
    ]
    private var wasEnabled = false

    override func setUp() {
        super.setUp()
        wasEnabled = IntegrationIdentities.isEnabled
        IntegrationIdentities.isEnabled = true
    }

    override func tearDown() {
        IntegrationIdentities.isEnabled = wasEnabled
        super.tearDown()
    }

    func testAnIntegrationsItemIsFromIt() throws {
        let item = try XCTUnwrap(TrackerItem(json: itemJSON))
        XCTAssertEqual(item.integrationSource, IntegrationSource(slug: "github", displayName: "GitHub"))
        XCTAssertEqual(item.integrationSource?.fromLabel, "from GitHub")
        XCTAssertEqual(item.filerName, "GitHub")
        XCTAssertFalse(item.isMine)
    }

    func testOtherSourcesAreNotIntegrations() throws {
        var inbound = itemJSON
        inbound["source"] = ["slug": "alerts", "display_name": "Alerts"]  // an Inbound tag has no type
        XCTAssertNil(try XCTUnwrap(TrackerItem(json: inbound)).integrationSource)
        var none = itemJSON
        none["source"] = nil
        XCTAssertNil(try XCTUnwrap(TrackerItem(json: none)).integrationSource)
    }

    func testSwitchedOffNothingChanges() throws {
        IntegrationIdentities.isEnabled = false
        var json = itemJSON
        json["device_name"] = "box-2"
        json["pending_owner"] = true
        let item = try XCTUnwrap(TrackerItem(json: json))
        XCTAssertNil(item.integrationSource)
        XCTAssertFalse(item.pendingOwner)
        XCTAssertEqual(item.filerName, "box-2")
        let comment = try XCTUnwrap(TrackerComment(json: commentJSON))
        XCTAssertNil(comment.integrationSource)
        XCTAssertEqual(comment.authorName, "Agent")
        XCTAssertFalse(IntegrationIdentities.isIntegrationSender("integration:GitHub"))
        XCTAssertFalse(IntegrationIdentities.isFeed(system: "integration:77"))
    }

    func testPendingOwner() throws {
        var json = itemJSON
        json["pending_owner"] = true
        XCTAssertTrue(try XCTUnwrap(TrackerItem(json: json)).pendingOwner)
        XCTAssertFalse(try XCTUnwrap(TrackerItem(json: itemJSON)).pendingOwner)
    }

    func testAnIntegrationsCommentIsHeadedWithItsName() throws {
        let comment = try XCTUnwrap(TrackerComment(json: commentJSON))
        XCTAssertEqual(comment.authorName, "GitHub")
        XCTAssertNil(comment.authorConversation)
    }

    func testTheUsersTapOnAnIntegrationsButtonStaysTheirs() throws {
        var tap = commentJSON
        tap["author"] = "user"
        tap["action"] = "Deploy"
        let comment = try XCTUnwrap(TrackerComment(json: tap))
        XCTAssertNil(comment.integrationSource)
        XCTAssertEqual(comment.authorName, "You")
    }

    func testTheCacheKeepsTheSource() throws {
        let store = try JournalStore(databaseURL: nil, ownSender: "user:alice")
        var json = itemJSON
        json["pending_owner"] = true
        try store.upsertItems([try XCTUnwrap(TrackerItem(json: json))])
        let cached = try XCTUnwrap(store.item(id: "it_1"))
        XCTAssertEqual(cached.integrationSource?.displayName, "GitHub")
        XCTAssertTrue(cached.pendingOwner)
        try store.insertComments([try XCTUnwrap(TrackerComment(json: commentJSON))])
        XCTAssertEqual(try store.comments(itemID: "it_1").first?.authorName, "GitHub")
    }

    func testNamesAreCleanedLikeTheBridgesFrames() {
        XCTAssertEqual(IntegrationSource.cleanDisplayName("  Git   Hub\n CI "), "Git Hub CI")
        XCTAssertEqual(IntegrationSource.cleanDisplayName("[item filed by \"x\"]"), "item filed by x")
        XCTAssertEqual(IntegrationSource.cleanDisplayName("Disk @ box/a #2 & co: it's +1"), "Disk @ box/a #2 & co: it's +1")
        XCTAssertEqual(IntegrationSource.cleanDisplayName(String(repeating: "a", count: 100)).count, 80)
        XCTAssertEqual(IntegrationSource.cleanDisplayName("Zürich 監視"), "Zürich 監視")
    }

    func testFeedSenders() {
        XCTAssertTrue(IntegrationIdentities.isIntegrationSender("integration:GitHub"))
        XCTAssertEqual(IntegrationIdentities.displayName(fromSender: "integration:GitHub"), "GitHub")
        XCTAssertNil(IntegrationIdentities.displayName(fromSender: "agent:box-a"))
        XCTAssertTrue(IntegrationIdentities.isFeed(system: "integration:77"))
        XCTAssertFalse(IntegrationIdentities.isFeed(system: "inbound:alerts"))
        XCTAssertFalse(IntegrationIdentities.isFeed(system: nil))
    }
}

final class IntegrationMarkerTests: XCTestCase {
    func testAMarkerNamesTheIntegrationThatWroteIt() throws {
        let was = IntegrationIdentities.isEnabled
        IntegrationIdentities.isEnabled = true
        defer { IntegrationIdentities.isEnabled = was }
        let source: [String: Any] = ["type": "integration", "slug": "github", "display_name": "GitHub"]
        let commented = try XCTUnwrap(ItemMarkerEvent.parse(payload: [
            "item_id": "it_1", "num": 4, "kind": "question", "title": "Deploy?", "action": "commented", "by": "agent",
            "source": source, "comment": ["id": "cm_1", "body": "Staging is free", "source": source],
        ]))
        XCTAssertEqual(commented.integration?.displayName, "GitHub")
        // The user's own reply on an integration's item stays theirs.
        let reply = try XCTUnwrap(ItemMarkerEvent.parse(payload: [
            "item_id": "it_1", "num": 4, "kind": "question", "title": "Deploy?", "action": "commented", "by": "user",
            "source": source, "comment": ["id": "cm_2", "body": "Yes"],
        ]))
        XCTAssertNil(reply.integration)
        let filed = try XCTUnwrap(ItemMarkerEvent.parse(payload: [
            "item_id": "it_1", "num": 4, "kind": "question", "title": "Deploy?", "action": "created", "by": "agent",
            "source": source,
        ]))
        XCTAssertEqual(filed.integration?.displayName, "GitHub")
    }
}

final class IntegrationSwitchTests: XCTestCase {
    func testItemsCachedWhileOffShowTheirLabelsOnceOn() throws {
        let was = IntegrationIdentities.isEnabled
        defer { IntegrationIdentities.isEnabled = was }
        IntegrationIdentities.isEnabled = false
        let store = try JournalStore(databaseURL: nil, ownSender: "user:alice")
        let json: [String: Any] = [
            "id": "it_1", "num": 12, "kind": "question", "state": "open", "title": "Deploy?",
            "origin_convo_id": "feed1", "created_by": "agent", "pending_owner": true,
            "created_at": 1_700_000_000_000, "updated_at": 1_700_000_001_000,
            "source": ["type": "integration", "slug": "github", "display_name": "GitHub"],
        ]
        try store.upsertItems([try XCTUnwrap(TrackerItem(json: json))])
        XCTAssertNil(try store.item(id: "it_1")?.integrationSource)
        IntegrationIdentities.isEnabled = true
        let cached = try XCTUnwrap(store.item(id: "it_1"))
        XCTAssertEqual(cached.integrationSource?.displayName, "GitHub")
        XCTAssertTrue(cached.pendingOwner)
    }
}

final class IntegrationsErrorTests: XCTestCase {
    func testA404IsTheFeatureOffOnlyOnTheList() {
        let data = Data("{}".utf8)
        XCTAssertEqual(JournalAPI.integrationError(status: 404, data: data, listRoute: true) as? IntegrationError, .disabled)
        XCTAssertNil(JournalAPI.integrationError(status: 404, data: data) as? IntegrationError)
        let off = Data(#"{"error":"integrations_disabled"}"#.utf8)
        XCTAssertEqual(JournalAPI.integrationError(status: 403, data: off) as? IntegrationError, .disabled)
        let live = Data(#"{"error":"integration_live"}"#.utf8)
        XCTAssertEqual(JournalAPI.integrationError(status: 409, data: live) as? IntegrationError, .live)
    }
}
