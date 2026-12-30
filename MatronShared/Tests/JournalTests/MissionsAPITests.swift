import XCTest
import MatronModels
@testable import MatronJournal

final class MissionsAPITests: XCTestCase {
    /// Builds a `JournalAPI` wired to `ItemsStubURLProtocol` (defined in
    /// `ItemsAPITests.swift`, same target) — copied verbatim rather than
    /// invented anew, per the brief.
    private func makeStubbedAPI(status: Int, body: [String: Any]) -> (JournalAPI, ItemsStubURLProtocol.Type) {
        ItemsStubURLProtocol.status = status
        ItemsStubURLProtocol.body = try! JSONSerialization.data(withJSONObject: body)
        ItemsStubURLProtocol.lastRequest = nil
        ItemsStubURLProtocol.lastBody = nil
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ItemsStubURLProtocol.self]
        let api = JournalAPI(serverURL: URL(string: "https://chat.example.com")!,
                             urlSession: URLSession(configuration: config), token: "t")
        return (api, ItemsStubURLProtocol.self)
    }

    func testMissionsListQueryBuildsStateAndSince() {
        var q = MissionsListQuery()
        XCTAssertEqual(q.queryItems, [])
        q.state = .open
        q.since = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertEqual(q.queryItems, [
            URLQueryItem(name: "state", value: "open"),
            URLQueryItem(name: "since", value: "1700000000000"),
        ])
    }

    func testDecodeMissionsListDropsMalformedRowsButKeepsTheRest() throws {
        let obj: [String: Any] = ["missions": [
            MissionModelTests.missionJSON,
            ["id": "ms_broken"],                       // no num/state/title — skipped
        ]]
        let decoded = try JournalAPI.decodeMissions(obj)
        XCTAssertEqual(decoded.missions.map(\.id), ["ms_a1"])
        // Fix round 2, addendum: the dropped row's id is still reported
        // so the caller can protect it from an authoritative replace
        // reading a local decode failure as "the server removed it."
        XCTAssertEqual(decoded.droppedIDs, ["ms_broken"])
    }

    /// Fix round 2, L1: the TOP-LEVEL `missions` key missing (or not an
    /// array) is a malformed RESPONSE, not one bad row — an authoritative
    /// replace must not read that as "zero missions."
    func testDecodeMissionsListWithoutAMissionsArrayIsATransportError() {
        XCTAssertThrowsError(try JournalAPI.decodeMissions(["foo": "bar"])) { error in
            guard case JournalAPIError.transport = error else { return XCTFail("expected .transport, got \(error)") }
        }
        XCTAssertThrowsError(try JournalAPI.decodeMissions([:])) { error in
            guard case JournalAPIError.transport = error else { return XCTFail("expected .transport, got \(error)") }
        }
    }

    /// A present-but-empty array is a legitimate "no missions" answer,
    /// not a malformed response.
    func testDecodeMissionsListWithAnEmptyArrayDecodesToEmpty() throws {
        let decoded = try JournalAPI.decodeMissions(["missions": []])
        XCTAssertEqual(decoded.missions, [])
        XCTAssertEqual(decoded.droppedIDs, [])
    }

    func testDecodeMissionDetail() throws {
        let obj: [String: Any] = [
            "mission": MissionModelTests.missionJSON,
            "milestones": [MissionModelTests.milestoneJSON],
            "items": [ItemsAPITests.itemJSON],
            "conversations": [["id": "c1", "title": "Session", "box": "box-2", "state": "running"]],
        ]
        let detail = try JournalAPI.decodeMissionDetail(obj)
        XCTAssertEqual(detail.mission.id, "ms_a1")
        XCTAssertEqual(detail.milestones.map(\.id), ["ml_b2"])
        XCTAssertEqual(detail.items.map(\.id), ["it_1"])
        XCTAssertEqual(detail.conversations.map(\.id), ["c1"])
    }

    /// The detail names the owner of a shared mission once, on the mission.
    func testTheItemsOfAnotherPersonsMissionAreMarkedAsTheirs() throws {
        var mission = MissionModelTests.missionJSON
        var obj: [String: Any] = ["mission": mission, "items": [ItemsAPITests.itemJSON]]
        XCTAssertEqual(try JournalAPI.decodeMissionDetail(obj).items.map(\.sharedByAnother), [false])
        mission["owner"] = ["user_id": 2, "name": "bob"] as [String: Any]
        obj["mission"] = mission
        XCTAssertEqual(try JournalAPI.decodeMissionDetail(obj).items.map(\.sharedByAnother), [true])
    }

    func testDecodeMissionDetailWithoutAMissionIsATransportError() {
        XCTAssertThrowsError(try JournalAPI.decodeMissionDetail(["milestones": []])) { error in
            guard case JournalAPIError.transport = error else { return XCTFail("expected .transport, got \(error)") }
        }
    }

    func testMissionPathSegmentEncodesANumberReference() {
        // `:id` accepts `ms_…` or a bare number; a `#61` reference must be
        // percent-encoded or the `#` truncates the URL into a fragment.
        XCTAssertEqual(JournalAPI.pathSegment("#61"), "%2361")
        XCTAssertEqual(JournalAPI.pathSegment("ms_a1"), "ms_a1")
    }

    // MARK: - JournalAPI missions routes

    func testListMissionsBuildsQueryAndDecodes() async throws {
        let (api, recorder) = makeStubbedAPI(status: 200, body: ["missions": [MissionModelTests.missionJSON]])
        var q = MissionsListQuery(); q.state = .open
        let decoded = try await api.listMissions(q)
        XCTAssertEqual(decoded.missions.map(\.id), ["ms_a1"])
        let url = try XCTUnwrap(recorder.lastRequest?.url)
        XCTAssertEqual(url.path, "/missions")
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!
        XCTAssertTrue(items.contains(URLQueryItem(name: "state", value: "open")))
    }

    func testMissionDetailFetchesByEncodedID() async throws {
        let obj: [String: Any] = [
            "mission": MissionModelTests.missionJSON,
            "milestones": [MissionModelTests.milestoneJSON],
            "items": [ItemsAPITests.itemJSON],
            "conversations": [["id": "c1", "title": "Session", "box": "box-2", "state": "running"]],
        ]
        let (api, recorder) = makeStubbedAPI(status: 200, body: obj)
        let detail = try await api.mission(id: "#61")
        XCTAssertEqual(detail.mission.id, "ms_a1")
        let url = try XCTUnwrap(recorder.lastRequest?.url)
        XCTAssertTrue(url.absoluteString.contains("/missions/%2361?"))
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertTrue(query.contains(URLQueryItem(name: "subchats", value: "1")),
                      "the mission page folds sub-chats itself, so it asks for them")
        XCTAssertTrue(query.contains(URLQueryItem(name: "history", value: "1")),
                      "the journal lists only active links unless asked; Earlier needs the ended ones")
    }

    func testMilestonesFetchesByConvoQuery() async throws {
        let (api, recorder) = makeStubbedAPI(status: 200, body: ["milestones": [MissionModelTests.milestoneJSON]])
        let milestones = try await api.milestones(convoID: "c1")
        XCTAssertEqual(milestones.map(\.id), ["ml_b2"])
        let url = try XCTUnwrap(recorder.lastRequest?.url)
        XCTAssertEqual(url.path, "/milestones")
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!
        XCTAssertTrue(items.contains(URLQueryItem(name: "convo", value: "c1")))
    }

    func testCloseMissionPostsSummaryAndDecodesMission() async throws {
        let (api, recorder) = makeStubbedAPI(status: 200, body: ["mission": MissionModelTests.missionJSON])
        let mission = try await api.closeMission(id: "ms_a1", summary: "Done.")
        XCTAssertEqual(mission.id, "ms_a1")
        let req = try XCTUnwrap(recorder.lastRequest)
        XCTAssertEqual(req.httpMethod, "POST")
        XCTAssertTrue(req.url?.absoluteString.hasSuffix("/missions/ms_a1/close") == true)
        let sent = try JSONSerialization.jsonObject(with: recorder.lastBody!) as! [String: Any]
        XCTAssertEqual(sent["summary"] as? String, "Done.")
    }
}
