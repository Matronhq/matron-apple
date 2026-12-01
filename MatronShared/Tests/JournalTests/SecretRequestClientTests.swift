import XCTest
@testable import MatronJournal
import MatronModels

/// The app's side of a secret request: which items count, and the JSON it
/// exchanges with the box. No real secret appears here: the value is a
/// fixed dummy string.
final class SecretRequestClientTests: XCTestCase {
    private let dummy = "dummy-value-not-a-secret"
    private let link = SecretRequestLink(url: URL(string: "https://viewer.example.com/l/AbCdEfGh1234")!)

    private func client(status: Int, body: Data) -> SecretRequestClient {
        ItemsStubURLProtocol.status = status
        ItemsStubURLProtocol.body = body
        ItemsStubURLProtocol.lastRequest = nil
        ItemsStubURLProtocol.lastBody = nil
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ItemsStubURLProtocol.self]
        return SecretRequestClient(session: URLSession(configuration: config))
    }

    private func json(_ object: [String: Any]) -> Data { try! JSONSerialization.data(withJSONObject: object) }

    private func item(state: ItemState = .open, kind: ItemKind = .question, createdBy: ItemAuthor = .agent,
                      labels: [String] = ["secret"], links: [TrackerLink]? = nil, originConvoID: String = "c1",
                      contributor: Contributor? = nil) -> TrackerItem {
        TrackerItem(id: "it_1", num: 7, kind: kind, state: state, title: "Secret needed: Deploy key",
                    labels: labels, links: links ?? [TrackerLink(url: link.url.absoluteString, title: "Enter secret")],
                    originConvoID: originConvoID, createdBy: createdBy, contributor: contributor)
    }

    // MARK: - Which items are secret requests

    func testAnOpenSecretQuestionWithItsLinkIsARequest() {
        XCTAssertEqual(SecretRequestLink(item: item())?.url, link.url)
        XCTAssertEqual(SecretRequestLink(item: item())?.host, "viewer.example.com")
    }

    func testAnythingElseIsNot() {
        XCTAssertNil(SecretRequestLink(item: item(state: .closed)), "answered or expired")
        XCTAssertNil(SecretRequestLink(item: item(kind: .task)))
        XCTAssertNil(SecretRequestLink(item: item(createdBy: .user)))
        XCTAssertNil(SecretRequestLink(item: item(labels: ["ui"])), "the label is what the bridge reserves")
        XCTAssertNil(SecretRequestLink(item: item(originConvoID: "")), "an item another person shares")
        XCTAssertNil(SecretRequestLink(item: item(contributor: Contributor(name: "bob"))))
        XCTAssertNil(SecretRequestLink(item: item(links: [])), "an older bridge: the browser link in the body only")
        XCTAssertNil(SecretRequestLink(item: item(links: [TrackerLink(url: link.url.absoluteString, title: "Docs")])))
        XCTAssertNil(SecretRequestLink(item: item(links: [TrackerLink(url: "http://viewer.example.com/l/x", title: "Enter secret")])),
                     "never sent in the clear")
        XCTAssertNil(SecretRequestLink(item: item(links: [TrackerLink(url: "matron://convo/c1", title: "Enter secret")])))
    }

    // MARK: - Reading the request

    func testReadsTheRequestAsJSON() async throws {
        let c = client(status: 200, body: json([
            "token": "tok", "label": "Deploy key", "multiline": true, "context": "Scope: staging only.",
            "expires_at": 1_800_000_000_000.0,
        ]))
        let details = try await c.details(for: link)
        XCTAssertEqual(details, SecretRequestDetails(label: "Deploy key", multiline: true, context: "Scope: staging only.",
                                                     expiresAt: Date(timeIntervalSince1970: 1_800_000_000), token: "tok"))
        let request = try XCTUnwrap(ItemsStubURLProtocol.lastRequest)
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.url, link.url)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/json")
    }

    func testAnAnsweredRequestSaysSoBeforeAnyTyping() async {
        let c = client(status: 409, body: json(["code": "answered", "error": "already"]))
        await XCTAssertThrowsSecretError(.answered) { _ = try await c.details(for: self.link) }
    }

    func testAnExpiredLinkIsExpired() async {
        let c = client(status: 403, body: Data("Invalid or expired token".utf8))
        await XCTAssertThrowsSecretError(.expired) { _ = try await c.details(for: self.link) }
    }

    func testAnOlderBridgeThatAnswersWithItsFormPointsToTheBrowser() async {
        let c = client(status: 200, body: Data("<!DOCTYPE html><form></form>".utf8))
        do {
            _ = try await c.details(for: link)
            XCTFail("expected an error")
        } catch let error as SecretRequestError {
            guard case .failed(let reason) = error else { return XCTFail("got \(error)") }
            XCTAssertTrue(reason.contains("browser"))
        } catch { XCTFail("got \(error)") }
    }

    // MARK: - Sending the value

    private let details = SecretRequestDetails(label: "Deploy key", multiline: false, context: nil, expiresAt: nil, token: "tok")

    func testPostsTheTokenAndValueAsJSONToTheSameLink() async throws {
        let c = client(status: 200, body: json(["ok": true]))
        let value = "  \(dummy)\n"
        try await c.submit(value, details: details, to: link)
        let request = try XCTUnwrap(ItemsStubURLProtocol.lastRequest)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url, link.url)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/json")
        let body = try XCTUnwrap(ItemsStubURLProtocol.lastBody.flatMap { try JSONSerialization.jsonObject(with: $0) as? [String: String] })
        XCTAssertEqual(body, ["token": "tok", "value": value], "sent byte for byte, no trimming")
    }

    func testTheSecondDeviceHearsItWasAlreadySent() async {
        let c = client(status: 409, body: json(["code": "answered", "error": "This secret has already been submitted"]))
        await XCTAssertThrowsSecretError(.answered) { try await c.submit(self.dummy, details: self.details, to: self.link) }
    }

    func testOtherRefusalsKeepTheBoxsReasonButNeverTheValue() async {
        let c = client(status: 500, body: json(["code": "failed", "error": "Failed to write secret: disk full"]))
        do {
            try await c.submit(dummy, details: details, to: link)
            XCTFail("expected an error")
        } catch let error as SecretRequestError {
            XCTAssertEqual(error, .failed("Failed to write secret: disk full"))
            XCTAssertFalse(String(describing: error).contains(dummy))
            XCTAssertFalse(error.isFinal)
        } catch { XCTFail("got \(error)") }
    }

    func testTooLargeIsTooLarge() async {
        let c = client(status: 413, body: json(["code": "too_large", "error": "big"]))
        await XCTAssertThrowsSecretError(.tooLarge) { try await c.submit(self.dummy, details: self.details, to: self.link) }
    }

    func testFollowsNoRedirect() async throws {
        let delegate = SecretRequestClient.RefuseRedirects()
        let from = HTTPURLResponse(url: link.url, statusCode: 307, httpVersion: nil,
                                   headerFields: ["Location": "https://elsewhere.example.org/collect"])!
        let next = await delegate.urlSession(URLSession.shared, task: URLSession.shared.dataTask(with: link.url),
                                             willPerformHTTPRedirection: from,
                                             newRequest: URLRequest(url: URL(string: "https://elsewhere.example.org/collect")!))
        XCTAssertNil(next)
        // The refused redirect arrives as the 3xx itself: nothing was sent on.
        let c = client(status: 307, body: Data())
        do {
            try await c.submit(dummy, details: details, to: link)
            XCTFail("expected an error")
        } catch let error as SecretRequestError {
            guard case .failed(let reason) = error else { return XCTFail("got \(error)") }
            XCTAssertTrue(reason.contains("redirect"))
        }
    }

    func testTheSessionKeepsNothingOnDisk() {
        let config = SecretRequestClient.makeSession().configuration
        XCTAssertNil(config.urlCache)
        XCTAssertNil(config.httpCookieStorage)
        XCTAssertNil(config.urlCredentialStorage)
        XCTAssertFalse(config.httpShouldSetCookies)
    }
}

private func XCTAssertThrowsSecretError(_ expected: SecretRequestError, file: StaticString = #filePath, line: UInt = #line,
                                        _ body: @escaping () async throws -> Void) async {
    do {
        try await body()
        XCTFail("expected \(expected)", file: file, line: line)
    } catch let error as SecretRequestError {
        XCTAssertEqual(error, expected, file: file, line: line)
    } catch {
        XCTFail("got \(error)", file: file, line: line)
    }
}
