import XCTest
import MatronModels
@testable import MatronJournal

/// Creating an integration, adding a scope, rotating its token and
/// re-confirming a suspended one are signed with the user's approval key,
/// and never sent unsigned.
final class IntegrationStepUpAPITests: XCTestCase {
    private let approval = SignedApproval(statement: "{\"v\":1}", signature: "sig")
    private static let row: [String: Any] = ["id": 7, "slug": "ci", "display_name": "CI", "scopes": ["messages"]]

    private func api(status: Int = 200, body: [String: Any]) -> JournalAPI {
        ItemsStubURLProtocol.status = status
        ItemsStubURLProtocol.body = try! JSONSerialization.data(withJSONObject: body)
        ItemsStubURLProtocol.lastRequest = nil
        ItemsStubURLProtocol.lastBody = nil
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ItemsStubURLProtocol.self]
        return JournalAPI(serverURL: URL(string: "https://journal.example")!,
                          urlSession: URLSession(configuration: config), token: "t")
    }

    private func signing(_ api: JournalAPI, _ seen: Requests) async -> JournalAPI {
        let approval = self.approval
        await api.setApprovalSigner { request in await seen.record(request); return approval }
        return api
    }

    private func sentBody() throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(ItemsStubURLProtocol.lastBody)) as? [String: Any])
    }

    private func sent() -> (method: String, path: String) {
        (ItemsStubURLProtocol.lastRequest?.httpMethod ?? "", ItemsStubURLProtocol.lastRequest?.url?.path ?? "")
    }

    func test_create_isSignedOverSlugAndScopesInProtocolOrder() async throws {
        let seen = Requests()
        let api = await signing(api(status: 201, body: ["integration": Self.row, "token": "mti_x"]), seen)
        _ = try await api.createIntegration(slug: "ci", displayName: "CI", scopes: [.updateOwn, .messages, .questions])
        let first = await seen.requests.first
        let request = try XCTUnwrap(first)
        XCTAssertEqual(request.kind, .account)
        XCTAssertEqual(request.subject, ["op": "integration_create", "slug": "ci", "scopes": "messages,questions,update_own"])
        XCTAssertEqual(request.headline, "Create the integration CI")
        XCTAssertEqual(try sentBody()["approval"] as? [String: String], ["statement": "{\"v\":1}", "signature": "sig"])
        XCTAssertEqual(try sentBody()["slug"] as? String, "ci")
        XCTAssertEqual(sent().path, "/integrations")
    }

    func test_widenRotateAndConfirm_subjects() async throws {
        let seen = Requests()
        _ = try await signing(api(body: ["integration": Self.row]), seen)
            .widenIntegrationScopes(id: 7, name: "CI", scopes: [.messages, .notices])
        XCTAssertEqual(sent().method, "PATCH")
        XCTAssertEqual(sent().path, "/integrations/7")
        XCTAssertEqual(try sentBody()["scopes"] as? [String], ["messages", "notices"])
        XCTAssertNotNil(try sentBody()["approval"])
        _ = try await signing(api(body: ["integration": Self.row, "token": "mti_y"]), seen).rotateIntegrationToken(id: 7, name: "CI")
        XCTAssertEqual(sent().path, "/integrations/7/rotate")
        XCTAssertNotNil(try sentBody()["approval"])
        _ = try await signing(api(body: ["integration": Self.row]), seen).confirmIntegration(id: 7, name: "CI")
        XCTAssertEqual(sent().method, "POST")
        XCTAssertEqual(sent().path, "/integrations/7/confirm")
        XCTAssertNotNil(try sentBody()["approval"])
        let subjects = await seen.requests.map(\.subject)
        XCTAssertEqual(subjects, [
            ["op": "integration_scopes", "integration": "7", "scopes": "messages,notices"],
            ["op": "integration_rotate", "integration": "7"],
            ["op": "integration_confirm", "integration": "7"],
        ])
    }

    func test_aPlainChangeIsNotSigned() async throws {
        let seen = Requests()
        _ = try await signing(api(body: ["integration": Self.row]), seen)
            .updateIntegration(id: 7, displayName: "CI 2", scopes: [.messages], pushLevel: nil)
        let count = await seen.requests.count
        XCTAssertEqual(count, 0)
        XCTAssertNil(try sentBody()["approval"])
    }

    func test_anAccountWithNoKeyIsToldItNeedsOne_andNothingIsSent() async {
        let api = api(status: 201, body: ["integration": Self.row, "token": "mti_x"])
        await api.setApprovalSigner { _ in nil }
        do {
            _ = try await api.createIntegration(slug: "ci", displayName: "CI", scopes: [.messages])
            XCTFail("expected a refusal")
        } catch {
            XCTAssertEqual(error as? IntegrationError, .approvalKeyNeeded)
        }
        XCTAssertNil(ItemsStubURLProtocol.lastRequest, "these calls are never sent unsigned")
    }

    func test_aCancelledApprovalSendsNothing() async {
        let api = api(body: ["integration": Self.row])
        await api.setApprovalSigner { _ in throw ApprovalKeyFailure.cancelled }
        do {
            _ = try await api.confirmIntegration(id: 7, name: "CI")
            XCTFail("expected cancel")
        } catch {
            XCTAssertEqual(error as? ApprovalKeyFailure, .cancelled)
        }
        XCTAssertNil(ItemsStubURLProtocol.lastRequest)
    }

    func test_refusalsReadInWords() {
        func error(_ status: Int, _ code: String) -> IntegrationError? {
            JournalAPI.integrationError(status: status, data: try! JSONSerialization.data(withJSONObject: ["error": code]))
                as? IntegrationError
        }
        XCTAssertEqual(error(403, "approval_required"), .approvalKeyNeeded)
        XCTAssertEqual(error(403, "integration_suspended"), .suspended)
        XCTAssertEqual(error(409, "integration_not_suspended"), .notSuspended)
    }

    func test_decodesASuspendedRow() throws {
        let suspended = try XCTUnwrap(Integration(json: [
            "id": 7, "slug": "ci", "display_name": "CI", "scopes": ["messages"],
            "suspended": true, "suspended_at": 1_700_000_000_000, "suspended_reason": "panic_lock",
        ]))
        XCTAssertTrue(suspended.isSuspended)
        XCTAssertEqual(suspended.suspendedAt, Date(timeIntervalSince1970: 1_700_000_000))
        let flagOnly = try XCTUnwrap(Integration(json: ["id": 8, "slug": "x", "display_name": "X", "suspended": true]))
        XCTAssertTrue(flagOnly.isSuspended)
        let plain = try XCTUnwrap(Integration(json: ["id": 9, "slug": "y", "display_name": "Y", "suspended": false,
                                                    "suspended_at": NSNull()]))
        XCTAssertFalse(plain.isSuspended)
        let revoked = Integration(id: 10, slug: "z", displayName: "Z", scopes: [], revokedAt: Date(), suspendedAt: Date())
        XCTAssertFalse(revoked.isSuspended, "a revoked integration is never suspended")
    }
}

private actor Requests {
    private(set) var requests: [ApprovalRequest] = []
    func record(_ request: ApprovalRequest) { requests.append(request) }
}
