import Foundation

/// `GET` / `PUT /coordinator` (Coordinator redesign contract): the user's one
/// Coordinator conversation, `nil` for none. A protocol so `CoordinatorSync`
/// tests fake it.
public protocol CoordinatorProviding: Sendable {
    func coordinator() async throws -> String?
    /// Returns what the journal stored. Throws `.notFound` for a conversation
    /// the user does not own.
    func setCoordinator(_ convoID: String?) async throws -> String?
}

extension JournalAPI: CoordinatorProviding {
    public func coordinator() async throws -> String? {
        Self.decodeCoordinator(try await request(path: "/coordinator"))
    }

    public func setCoordinator(_ convoID: String?) async throws -> String? {
        // One change per request once the account has an approval key.
        let body = try await approved(["convo_id": convoID.map { $0 as Any } ?? NSNull()], ApprovalRequest(
            kind: .account, subject: ApprovalSubjects.setCoordinator(convoID: convoID),
            headline: convoID == nil ? "Remove the Coordinator" : "Change the Coordinator"))
        return Self.decodeCoordinator(try await request(path: "/coordinator", method: "PUT", body: body))
    }

    static func decodeCoordinator(_ obj: [String: Any]) -> String? {
        guard let id = obj["convo_id"] as? String, !id.isEmpty else { return nil }
        return id
    }
}

/// The Coordinator's consent-approval switch (protocol: "Coordinator →
/// Consent approval → Off switch"): `consent` on `GET` / `PUT /coordinator`,
/// on by default. Off, the Coordinator cannot answer chat or spawn cards;
/// the user's own taps are unaffected. Its own slice so the settings row
/// does not need the whole Coordinator contract.
public protocol CoordinatorConsentProviding: Sendable {
    /// `nil` from a journal that predates the switch (no `consent` key).
    func coordinatorConsent() async throws -> Bool?
    /// Returns what the journal stored.
    func setCoordinatorConsent(_ enabled: Bool) async throws -> Bool?
    /// "Let the Coordinator approve file transfers": `transfer_consent` on
    /// `/coordinator`, off by default. `nil` from a journal without it.
    func coordinatorTransferConsent() async throws -> Bool?
    /// Returns what the journal stored.
    func setCoordinatorTransferConsent(_ enabled: Bool) async throws -> Bool?
    /// Both switches from one read: one `GET /coordinator` answer carries
    /// `consent` and `transfer_consent`.
    func coordinatorConsents() async throws -> CoordinatorConsents
}

/// The two Coordinator approval switches as one `GET /coordinator` gives
/// them; each `nil` from a journal without that key.
public struct CoordinatorConsents: Equatable, Sendable {
    public var consent: Bool?
    public var transfers: Bool?
    public init(consent: Bool?, transfers: Bool?) {
        self.consent = consent
        self.transfers = transfers
    }
}

public extension CoordinatorConsentProviding {
    func coordinatorConsents() async throws -> CoordinatorConsents {
        CoordinatorConsents(consent: try await coordinatorConsent(), transfers: try await coordinatorTransferConsent())
    }
    func coordinatorTransferConsent() async throws -> Bool? { nil }
    func setCoordinatorTransferConsent(_ enabled: Bool) async throws -> Bool? { throw JournalAPIError.notFound }
}

extension JournalAPI: CoordinatorConsentProviding {
    public func coordinatorConsent() async throws -> Bool? {
        Self.decodeCoordinatorConsent(try await request(path: "/coordinator"))
    }

    public func setCoordinatorConsent(_ enabled: Bool) async throws -> Bool? {
        let body = try await approved(["consent": enabled], ApprovalRequest(
            kind: .account, subject: ApprovalSubjects.setConsent(which: .spawns, on: enabled),
            headline: enabled ? "Let the Coordinator approve requests" : "Stop the Coordinator approving requests"))
        return Self.decodeCoordinatorConsent(try await request(path: "/coordinator", method: "PUT", body: body))
    }

    public func coordinatorTransferConsent() async throws -> Bool? {
        Self.decodeCoordinatorTransferConsent(try await request(path: "/coordinator"))
    }

    public func coordinatorConsents() async throws -> CoordinatorConsents {
        let obj = try await request(path: "/coordinator")
        return CoordinatorConsents(consent: Self.decodeCoordinatorConsent(obj),
                                   transfers: Self.decodeCoordinatorTransferConsent(obj))
    }

    public func setCoordinatorTransferConsent(_ enabled: Bool) async throws -> Bool? {
        let body = try await approved(["transfer_consent": enabled], ApprovalRequest(
            kind: .account, subject: ApprovalSubjects.setConsent(which: .transfers, on: enabled),
            headline: enabled ? "Let the Coordinator approve file transfers"
                : "Stop the Coordinator approving file transfers"))
        return Self.decodeCoordinatorTransferConsent(try await request(path: "/coordinator", method: "PUT", body: body))
    }

    static func decodeCoordinatorConsent(_ obj: [String: Any]) -> Bool? {
        obj["consent"] as? Bool
    }

    static func decodeCoordinatorTransferConsent(_ obj: [String: Any]) -> Bool? {
        obj["transfer_consent"] as? Bool
    }
}
