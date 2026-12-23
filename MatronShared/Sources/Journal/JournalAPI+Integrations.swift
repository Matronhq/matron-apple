import Foundation
import MatronModels

/// Settings → Integrations: the user's integrations and the journal's two
/// logs about each (integration identities spec, "Management"). Every
/// route here is for client devices. The integration's own routes
/// (`/integration/v1/…`) are its token's, never the apps'.
public protocol IntegrationsProviding: Sendable {
    /// `GET /integrations`.
    func listIntegrations() async throws -> [Integration]
    /// `POST /integrations`: the token comes back this once. Signed with
    /// the user's approval key.
    func createIntegration(slug: String, displayName: String, scopes: [IntegrationScope]) async throws -> IntegrationToken
    /// `PATCH /integrations/:id`: only the fields given change. Never
    /// signed, so the journal refuses it when it adds a scope: use
    /// `widenIntegrationScopes` for that.
    func updateIntegration(id: Int64, displayName: String?, scopes: [IntegrationScope]?,
                           pushLevel: IntegrationPushLevel?) async throws -> Integration
    /// `PATCH /integrations/:id` with `scopes` that add at least one
    /// scope, signed with the user's approval key.
    func widenIntegrationScopes(id: Int64, name: String, scopes: [IntegrationScope]) async throws -> Integration
    /// `POST /integrations/:id/rotate`: the old token stops working at
    /// once. Signed with the user's approval key.
    func rotateIntegrationToken(id: Int64, name: String) async throws -> IntegrationToken
    /// `POST /integrations/:id/confirm`: lifts the suspension a panic lock
    /// put on it. Signed with the user's approval key.
    func confirmIntegration(id: Int64, name: String) async throws -> Integration
    /// `DELETE /integrations/:id`: revoke. Its feed and items stay.
    func revokeIntegration(id: Int64) async throws -> Integration
    /// `POST /integrations/:id/remove`, only after revoke: frees its slug,
    /// cancels its feed's open items and archives the feed. Its change
    /// history stays. Returns how many open items were cancelled.
    func removeIntegration(id: Int64) async throws -> Int
    /// `GET /integrations/:id/writes`: what its token did, newest first.
    func integrationWrites(id: Int64, limit: Int) async throws -> [IntegrationWrite]
    /// `GET /integrations/:id/admin-log`: what was done to it, newest first.
    func integrationChanges(id: Int64, limit: Int) async throws -> [IntegrationChange]
}

/// Why the journal refused a management call, in the words the apps show.
public enum IntegrationError: LocalizedError, Equatable {
    /// The journal has integrations switched off.
    case disabled
    case nameInvalid
    case slugTaken
    case revoked
    /// Remove was asked of an integration that is not revoked yet.
    case live
    /// A panic lock suspended it, and the user has not re-confirmed it.
    case suspended
    /// Re-confirm was asked of an integration that is not suspended.
    case notSuspended
    /// The call needs the user's approval key and the account has none.
    /// The journal never takes these calls unsigned.
    case approvalKeyNeeded
    case other(String)

    public var errorDescription: String? {
        switch self {
        case .disabled: "Integrations are switched off on your journal."
        case .nameInvalid: "Use letters, digits, spaces and . _ - + & : ' @ # / only, up to 80 characters."
        case .slugTaken: "Another integration already uses that slug."
        case .revoked: "This integration is revoked. Its token can't be changed."
        case .live: "Revoke this integration before you remove it."
        case .suspended: "This integration is suspended. Re-confirm it first."
        case .notSuspended: "This integration isn't suspended."
        case .approvalKeyNeeded:
            "Creating an integration, giving it more to do, rotating its token or re-confirming it needs Face ID or Touch ID. Set up an approval key in Settings ▸ Approval keys first."
        case .other(let message): message
        }
    }
}

extension JournalAPI: IntegrationsProviding {
    /// `listRoute`: the call is `GET /integrations`, where a 404 means the
    /// journal has no integrations routes at all. Anywhere else a 404 is
    /// that integration or its log missing.
    static func integrationError(status: Int, data: Data, listRoute: Bool = false) -> Error {
        let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        switch (status, obj?["error"] as? String) {
        case (403, "integrations_disabled"): return IntegrationError.disabled
        case (404, _) where listRoute: return IntegrationError.disabled
        case (400, "display_name_invalid"): return IntegrationError.nameInvalid
        case (409, "slug_taken"): return IntegrationError.slugTaken
        case (409, "integration_revoked"): return IntegrationError.revoked
        case (409, "integration_live"): return IntegrationError.live
        case (403, "integration_suspended"): return IntegrationError.suspended
        case (409, "integration_not_suspended"): return IntegrationError.notSuspended
        case (403, "approval_required"): return IntegrationError.approvalKeyNeeded
        default: return JournalAPI.error(status: status, data: data)
        }
    }

    private func integrationsRequest(_ path: String, method: String = "GET", body: [String: Any]? = nil,
                                     query: [URLQueryItem] = [], listRoute: Bool = false) async throws -> [String: Any] {
        let (data, response) = try await rawRequest(path: path, method: method, body: body, query: query)
        guard (200..<300).contains(response.statusCode) else {
            throw Self.integrationError(status: response.statusCode, data: data, listRoute: listRoute)
        }
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw JournalAPIError.transport("non-JSON response for \(path)")
        }
        return obj
    }

    private static func integration(in obj: [String: Any]) throws -> Integration {
        let row = (obj["integration"] as? [String: Any]) ?? obj
        guard let integration = Integration(json: row) else {
            throw JournalAPIError.transport("malformed integration")
        }
        return integration
    }

    private static func token(in obj: [String: Any]) throws -> IntegrationToken {
        guard let token = obj["token"] as? String, !token.isEmpty else {
            throw JournalAPIError.transport("no token in the answer")
        }
        return IntegrationToken(integration: try integration(in: obj), token: token)
    }

    /// `body` signed for `request`. Unlike other account actions these
    /// calls have no unsigned form: an account with no approval key is
    /// told it needs one, and nothing is sent.
    private func signed(_ body: [String: Any], _ request: ApprovalRequest) async throws -> [String: Any] {
        let signed = try await approved(body, request)
        guard signed["approval"] != nil else { throw IntegrationError.approvalKeyNeeded }
        return signed
    }

    public func listIntegrations() async throws -> [Integration] {
        let obj = try await integrationsRequest("/integrations", listRoute: true)
        return (obj["integrations"] as? [[String: Any]] ?? []).compactMap(Integration.init(json:))
    }

    public func createIntegration(slug: String, displayName: String,
                                  scopes: [IntegrationScope]) async throws -> IntegrationToken {
        let body = try await signed([
            "slug": slug, "display_name": displayName, "scopes": scopes.map(\.rawValue),
        ], ApprovalRequest(kind: .account, subject: ApprovalSubjects.integrationCreate(slug: slug, scopes: scopes),
                           headline: "Create the integration \(displayName)"))
        let obj = try await integrationsRequest("/integrations", method: "POST", body: body)
        return try Self.token(in: obj)
    }

    public func updateIntegration(id: Int64, displayName: String?, scopes: [IntegrationScope]?,
                                  pushLevel: IntegrationPushLevel?) async throws -> Integration {
        var body: [String: Any] = [:]
        if let displayName { body["display_name"] = displayName }
        if let scopes { body["scopes"] = scopes.map(\.rawValue) }
        if let pushLevel { body["push_level"] = pushLevel.rawValue }
        return try Self.integration(in: try await integrationsRequest("/integrations/\(id)", method: "PATCH", body: body))
    }

    public func widenIntegrationScopes(id: Int64, name: String, scopes: [IntegrationScope]) async throws -> Integration {
        let body = try await signed(["scopes": scopes.map(\.rawValue)], ApprovalRequest(
            kind: .account, subject: ApprovalSubjects.integrationScopes(id: id, scopes: scopes),
            headline: "Let \(name) do more"))
        return try Self.integration(in: try await integrationsRequest("/integrations/\(id)", method: "PATCH", body: body))
    }

    public func rotateIntegrationToken(id: Int64, name: String) async throws -> IntegrationToken {
        let body = try await signed([:], ApprovalRequest(
            kind: .account, subject: ApprovalSubjects.integrationRotate(id: id),
            headline: "Rotate the token of \(name)"))
        return try Self.token(in: try await integrationsRequest("/integrations/\(id)/rotate", method: "POST", body: body))
    }

    public func confirmIntegration(id: Int64, name: String) async throws -> Integration {
        let body = try await signed([:], ApprovalRequest(
            kind: .account, subject: ApprovalSubjects.integrationConfirm(id: id),
            headline: "Re-confirm \(name)",
            detail: "The panic lock suspended this integration. Re-confirming lets its token write again. Rotate the token as well if it may have leaked."))
        return try Self.integration(in: try await integrationsRequest("/integrations/\(id)/confirm", method: "POST", body: body))
    }

    public func revokeIntegration(id: Int64) async throws -> Integration {
        try Self.integration(in: try await integrationsRequest("/integrations/\(id)", method: "DELETE"))
    }

    public func removeIntegration(id: Int64) async throws -> Int {
        let obj = try await integrationsRequest("/integrations/\(id)/remove", method: "POST", body: [:])
        return (obj["closed"] as? NSNumber)?.intValue ?? 0
    }

    public func integrationWrites(id: Int64, limit: Int) async throws -> [IntegrationWrite] {
        let obj = try await integrationsRequest("/integrations/\(id)/writes",
                                                query: [URLQueryItem(name: "limit", value: String(limit))])
        return (obj["writes"] as? [[String: Any]] ?? []).compactMap(IntegrationWrite.init(json:))
    }

    public func integrationChanges(id: Int64, limit: Int) async throws -> [IntegrationChange] {
        let obj = try await integrationsRequest("/integrations/\(id)/admin-log",
                                                query: [URLQueryItem(name: "limit", value: String(limit))])
        return (obj["entries"] as? [[String: Any]] ?? obj["changes"] as? [[String: Any]] ?? [])
            .compactMap(IntegrationChange.init(json:))
    }
}
