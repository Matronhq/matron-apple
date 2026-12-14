import XCTest
@testable import MatronJournal
import MatronModels

/// The app's side of a shared secret's View card: which items count, and
/// the JSON it exchanges with the viewer. No real secret appears here: the
/// value is a fixed dummy string.
final class SecretViewClientTests: XCTestCase {
    private let dummy = "dummy-value-not-a-secret"
    private let url = URL(string: "https://viewer.example.com/sensitive?token=abc.def")!
    private var link: SecretViewLink { SecretViewLink(url: url, itemID: "it_1") }

    private func client(status: Int, body: Data) -> SecretViewClient {
        ItemsStubURLProtocol.status = status
        ItemsStubURLProtocol.body = body
        ItemsStubURLProtocol.lastRequest = nil
        ItemsStubURLProtocol.lastBody = nil
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ItemsStubURLProtocol.self]
        return SecretViewClient(session: URLSession(configuration: config))
    }

    private func json(_ object: [String: Any]) -> Data { try! JSONSerialization.data(withJSONObject: object) }

    private func item(state: ItemState = .open, kind: ItemKind = .question, createdBy: ItemAuthor = .agent,
                      labels: [String] = ["secret-view"], links: [TrackerLink]? = nil, originConvoID: String = "c1",
                      contributor: Contributor? = nil, stepUp: Bool = true,
                      subject: [String: String]? = ["op": "view_secret", "box": "box-a", "secret": "s1"],
                      actions: [String] = ["View"]) -> TrackerItem {
        TrackerItem(id: "it_1", num: 7, kind: kind, state: state, title: "🔐 View secret: Deploy key",
                    labels: labels, links: links ?? [TrackerLink(url: url.absoluteString, title: "View secret")],
                    originConvoID: originConvoID, createdBy: createdBy, actions: actions, contributor: contributor,
                    stepUp: stepUp, subject: subject)
    }

    // MARK: - Which items are View cards

    func testAnOpenViewCardWithItsLinkCounts() {
        XCTAssertEqual(SecretViewLink(item: item()), link)
        XCTAssertEqual(SecretViewLink(item: item())?.host, "viewer.example.com")
    }

    func testAnythingElseDoesNot() {
        XCTAssertNil(SecretViewLink(item: item(state: .closed)), "viewed or expired")
        XCTAssertNil(SecretViewLink(item: item(kind: .task)))
        XCTAssertNil(SecretViewLink(item: item(createdBy: .user)))
        XCTAssertNil(SecretViewLink(item: item(labels: ["secret"])), "the label is what the bridge reserves")
        XCTAssertNil(SecretViewLink(item: item(originConvoID: "")), "an item another person shares")
        XCTAssertNil(SecretViewLink(item: item(contributor: Contributor(name: "bob"))))
        XCTAssertNil(SecretViewLink(item: item(stepUp: false)), "nothing would be signed")
        XCTAssertNil(SecretViewLink(item: item(subject: ["op": "deploy"])))
        XCTAssertNil(SecretViewLink(item: item(actions: ["Approve"])))
        XCTAssertNil(SecretViewLink(item: item(links: [])))
        XCTAssertNil(SecretViewLink(item: item(links: [TrackerLink(url: url.absoluteString, title: "Docs")])))
        XCTAssertNil(SecretViewLink(item: item(links: [TrackerLink(url: "http://viewer.example.com/sensitive?token=x", title: "View secret")])),
                     "never in the clear")
    }

    func testTheRevealGoesBesideTheLink() {
        XCTAssertEqual(link.revealURL?.absoluteString, "https://viewer.example.com/sensitive/reveal")
        let download = SecretViewLink(url: URL(string: "https://viewer.example.com/sensitive-download?token=x")!, itemID: "it_1")
        XCTAssertEqual(download.revealURL?.absoluteString, "https://viewer.example.com/sensitive/reveal")
        let prefixed = SecretViewLink(url: URL(string: "https://example.com/viewer/sensitive?token=x")!, itemID: "it_1")
        XCTAssertEqual(prefixed.revealURL?.absoluteString, "https://example.com/viewer/sensitive/reveal")
    }

    // MARK: - Reading the share

    func testReadsTheShareAsJSON() async throws {
        let c = client(status: 200, body: json([
            "token": "tok", "label": "Deploy key", "approval_required": true, "one_time": true,
            "expires_at": 1_800_000_000_000.0,
        ]))
        let details = try await c.details(for: link)
        XCTAssertEqual(details, SecretViewDetails(label: "Deploy key", token: "tok", approvalRequired: true, oneTime: true,
                                                  expiresAt: Date(timeIntervalSince1970: 1_800_000_000)))
        let request = try XCTUnwrap(ItemsStubURLProtocol.lastRequest)
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.url, url)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/json")
    }

    func testAnExpiredLinkIsExpired() async {
        let c = client(status: 403, body: json(["code": "expired", "error": "This link has expired or is not valid"]))
        await XCTAssertThrowsViewError(.expired) { _ = try await c.details(for: self.link) }
    }

    func testAnOlderViewerThatAnswersWithItsPageSaysSo() async {
        let c = client(status: 200, body: Data("<!DOCTYPE html><p></p>".utf8))
        do {
            _ = try await c.details(for: link)
            XCTFail("expected an error")
        } catch let error as SecretViewError {
            guard case .failed = error else { return XCTFail("got \(error)") }
        } catch { XCTFail("got \(error)") }
    }

    // MARK: - Revealing

    private let details = SecretViewDetails(label: "Deploy key", token: "tok", approvalRequired: true, oneTime: true, expiresAt: nil)
    private let approval = SignedApproval(statement: "{\"type\":\"item_tap\"}", signature: "sig")

    func testPostsTheTokenAndTheSignedTapAsJSON() async throws {
        let c = client(status: 200, body: json(["label": "Deploy key", "content": dummy, "filename": "deploy.key"]))
        let value = try await c.reveal(details: details, approval: approval, from: link)
        XCTAssertEqual(value, SecretViewValue(label: "Deploy key", content: dummy, filename: "deploy.key"))
        let request = try XCTUnwrap(ItemsStubURLProtocol.lastRequest)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.absoluteString, "https://viewer.example.com/sensitive/reveal")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        let body = try XCTUnwrap(ItemsStubURLProtocol.lastBody.flatMap { try JSONSerialization.jsonObject(with: $0) as? [String: Any] })
        XCTAssertEqual(body["token"] as? String, "tok")
        XCTAssertEqual(body["approval"] as? [String: String], ["statement": approval.statement, "signature": "sig"])
        XCTAssertEqual(body.count, 2)
    }

    func testNoFilenameIsNoFilename() async throws {
        let c = client(status: 200, body: json(["label": "Deploy key", "content": dummy, "filename": ""]))
        let value = try await c.reveal(details: details, approval: approval, from: link)
        XCTAssertNil(value.filename)
    }

    func testTheViewersRefusalsAreNamed() async {
        let cases: [(Int, [String: Any], SecretViewError)] = [
            (403, ["code": "approval_refused", "error": "did not check out"], .approvalRefused),
            (403, ["code": "viewed", "error": "already viewed"], .viewed),
            (410, ["code": "expired", "error": "expired"], .expired),
            (502, ["code": "unreachable", "error": "Failed to reach bridge API"], .unreachable),
            (404, [:], .viewed),
            (503, [:], .unreachable),
        ]
        for (status, body, expected) in cases {
            let c = client(status: status, body: json(body))
            await XCTAssertThrowsViewError(expected) { _ = try await c.reveal(details: self.details, approval: self.approval, from: self.link) }
        }
    }

    func testTheValueNeverShowsInADescription() {
        let value = SecretViewValue(label: "Deploy key", content: dummy, filename: nil)
        XCTAssertFalse(String(describing: value).contains(dummy))
        XCTAssertFalse(String(reflecting: value).contains(dummy))
    }
}

private func XCTAssertThrowsViewError(_ expected: SecretViewError, file: StaticString = #filePath, line: UInt = #line,
                                      _ body: @escaping () async throws -> Void) async {
    do {
        try await body()
        XCTFail("expected \(expected)", file: file, line: line)
    } catch let error as SecretViewError {
        XCTAssertEqual(error, expected, file: file, line: line)
    } catch {
        XCTFail("got \(error)", file: file, line: line)
    }
}
