import Foundation

/// What kind of approval key: an app's key in secure hardware, or a
/// browser's passkey, a lower kind that only an `enclave` key can add and
/// that signs only the journal's own step-up taps.
public struct ApprovalKeyKind: RawRepresentable, Hashable, Sendable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    /// Held in an app's Secure Enclave: the root of trust for the account.
    public static let enclave = ApprovalKeyKind(rawValue: "enclave")
    /// A browser's WebAuthn credential.
    public static let passkey = ApprovalKeyKind(rawValue: "passkey")

    /// A journal from before kinds names none: every key is then an
    /// `enclave` one.
    static func from(_ raw: Any?) -> ApprovalKeyKind {
        (raw as? String).map(ApprovalKeyKind.init(rawValue:)) ?? .enclave
    }
}

/// The device that asked for a key or for a passkey to move to it, as the
/// journal knows it: its name and platform from its sign-in. The person
/// approving can tell their own new sign-in from one they don't know.
public struct ApprovalKeyDevice: Equatable, Sendable {
    public let id: Int64
    public let name: String
    /// `web`, `ios`, `macos`, `android`, `windows`, `linux`, or `nil` when
    /// the device did not say.
    public let platform: String?
    public let signedInAt: Date?

    public init(id: Int64, name: String, platform: String?, signedInAt: Date?) {
        self.id = id; self.name = name; self.platform = platform; self.signedInAt = signedInAt
    }

    /// The platform in words: "Web browser", "iOS", "macOS".
    public var platformName: String {
        switch platform {
        case "web": return "Web browser"
        case "ios": return "iOS"
        case "macos": return "macOS"
        case "android": return "Android"
        case "windows": return "Windows"
        case "linux": return "Linux"
        default: return "Unknown platform"
        }
    }

    /// "Chrome on laptop · Web browser · signed in 22 Dec 2026 at 10:02".
    public func line(dateStyle: Date.FormatStyle = .dateTime.day().month(.abbreviated).year().hour().minute()) -> String {
        var parts = [name.isEmpty ? "Unnamed device" : name, platformName]
        if let signedInAt { parts.append("signed in \(signedInAt.formatted(dateStyle))") }
        return parts.joined(separator: " · ")
    }

    init?(json: Any?) {
        guard let json = json as? [String: Any], let id = (json["id"] as? NSNumber)?.int64Value else { return nil }
        self.init(id: id, name: json["name"] as? String ?? "", platform: json["platform"] as? String,
                  signedInAt: ApprovalKeyDTO.date(json["signed_in_at"]))
    }
}

/// One approval key of the account, as `GET /approval-keys` lists it.
public struct ApprovalKeyDTO: Equatable, Sendable, Identifiable {
    public enum EnrolledVia: String, Sendable {
        /// With the password and a two-factor code.
        case password
        /// Approved from a device that already had a key.
        case device
    }

    public let keyID: String
    public let publicKey: String
    public let name: String
    /// The client device that may sign with it; `nil` while it is attached
    /// to none (its device signed out).
    public let deviceID: Int64?
    public let enrolledVia: EnrolledVia?
    public let createdAt: Date
    public let revokedAt: Date?
    public let kind: ApprovalKeyKind
    /// A passkey's exact web origin and relying-party id.
    public let origin: String?
    public let rpID: String?
    /// A passkey that can be backed up to a cloud account (iCloud
    /// Keychain, a password manager), rather than kept on one device.
    public let synced: Bool
    /// A passkey whose counter went backwards: it may have been copied, and
    /// it signs nothing until an app key confirms or removes it.
    public let suspendedAt: Date?
    /// On the account's last live enclave key: the passkeys removed with it.
    public let revokesPasskeys: [String]

    public var id: String { keyID }
    public var fingerprint: String { ApprovalKeyEncoding.fingerprint(keyID: keyID) }
    public var isLive: Bool { revokedAt == nil }
    public var isPasskey: Bool { kind == .passkey }
    public var isSuspended: Bool { suspendedAt != nil }

    public init(keyID: String, publicKey: String = "", name: String, deviceID: Int64?, enrolledVia: EnrolledVia? = .password,
                createdAt: Date = Date(), revokedAt: Date? = nil, kind: ApprovalKeyKind = .enclave,
                origin: String? = nil, rpID: String? = nil, synced: Bool = false, suspendedAt: Date? = nil,
                revokesPasskeys: [String] = []) {
        self.keyID = keyID; self.publicKey = publicKey; self.name = name; self.deviceID = deviceID
        self.enrolledVia = enrolledVia; self.createdAt = createdAt; self.revokedAt = revokedAt
        self.kind = kind; self.origin = origin; self.rpID = rpID; self.synced = synced
        self.suspendedAt = suspendedAt; self.revokesPasskeys = revokesPasskeys
    }

    init?(json: [String: Any]) {
        guard let keyID = json["key_id"] as? String else { return nil }
        self.init(keyID: keyID, publicKey: json["public_key"] as? String ?? "",
                  name: json["name"] as? String ?? "",
                  deviceID: (json["device_id"] as? NSNumber)?.int64Value,
                  enrolledVia: (json["enrolled_via"] as? String).flatMap(EnrolledVia.init(rawValue:)),
                  createdAt: Self.date(json["created_at"]) ?? Date(timeIntervalSince1970: 0),
                  revokedAt: Self.date(json["revoked_at"]),
                  kind: ApprovalKeyKind.from(json["kind"]),
                  origin: json["origin"] as? String, rpID: json["rp_id"] as? String,
                  synced: json["synced"] as? Bool ?? false,
                  suspendedAt: Self.date(json["suspended_at"]),
                  revokesPasskeys: json["revokes_passkeys"] as? [String] ?? [])
    }

    /// A subject as the journal publishes it: a flat object of strings.
    /// Anything else is no subject at all, and nothing is signed over it.
    static func subject(_ raw: Any?) -> ApprovalSubject? {
        guard let obj = raw as? [String: Any] else { return nil }
        var subject: ApprovalSubject = [:]
        for (key, value) in obj {
            guard let value = value as? String else { return nil }
            subject[key] = value
        }
        return subject
    }

    static func date(_ raw: Any?) -> Date? {
        (raw as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1000) }
    }
}

/// A new device's request to have its key added, waiting (for ten
/// minutes) for a device that already has a key to approve it.
public struct ApprovalKeyRequestDTO: Equatable, Sendable, Identifiable {
    public let id: String
    public let keyID: String
    public let name: String
    public let createdAt: Date
    public let kind: ApprovalKeyKind
    /// The device that asked; `nil` from a journal before kinds.
    public let device: ApprovalKeyDevice?
    /// The exact subject to sign to approve it; `nil` from a journal before
    /// kinds, or when what it published is not a flat object of strings.
    public let subject: ApprovalSubject?
    /// A passkey's web origin, relying-party id, and whether it can be
    /// backed up to a cloud account.
    public let origin: String?
    public let rpID: String?
    public let synced: Bool

    public var fingerprint: String { ApprovalKeyEncoding.fingerprint(keyID: keyID) }
    public var isPasskey: Bool { kind == .passkey }

    public init(id: String, keyID: String, name: String, createdAt: Date = Date(), kind: ApprovalKeyKind = .enclave,
                device: ApprovalKeyDevice? = nil, subject: ApprovalSubject? = nil, origin: String? = nil,
                rpID: String? = nil, synced: Bool = false) {
        self.id = id; self.keyID = keyID; self.name = name; self.createdAt = createdAt
        self.kind = kind; self.device = device; self.subject = subject
        self.origin = origin; self.rpID = rpID; self.synced = synced
    }

    init?(json: [String: Any]) {
        guard let id = json["id"] as? String, let keyID = json["key_id"] as? String else { return nil }
        self.init(id: id, keyID: keyID, name: json["name"] as? String ?? "",
                  createdAt: ApprovalKeyDTO.date(json["created_at"]) ?? Date(timeIntervalSince1970: 0),
                  kind: ApprovalKeyKind.from(json["kind"]),
                  device: ApprovalKeyDevice(json: json["device"]),
                  subject: ApprovalKeyDTO.subject(json["subject"]),
                  origin: json["origin"] as? String, rpID: json["rp_id"] as? String,
                  synced: json["synced"] as? Bool ?? false)
    }
}

/// A browser's request to move one of the account's passkeys to its new
/// sign-in. A passkey's own signature proves the authenticator is there,
/// not what the person saw, so an app key must approve the move.
public struct ApprovalKeyAttachRequestDTO: Equatable, Sendable, Identifiable {
    public let id: String
    public let keyID: String
    public let name: String
    public let origin: String?
    public let createdAt: Date
    public let device: ApprovalKeyDevice
    public let subject: ApprovalSubject?

    public var fingerprint: String { ApprovalKeyEncoding.fingerprint(keyID: keyID) }

    public init(id: String, keyID: String, name: String, origin: String? = nil, createdAt: Date = Date(),
                device: ApprovalKeyDevice, subject: ApprovalSubject?) {
        self.id = id; self.keyID = keyID; self.name = name; self.origin = origin
        self.createdAt = createdAt; self.device = device; self.subject = subject
    }

    init?(json: [String: Any]) {
        guard let id = json["id"] as? String, let keyID = json["key_id"] as? String,
              let device = ApprovalKeyDevice(json: json["device"]) else { return nil }
        self.init(id: id, keyID: keyID, name: json["name"] as? String ?? "", origin: json["origin"] as? String,
                  createdAt: ApprovalKeyDTO.date(json["created_at"]) ?? Date(timeIntervalSince1970: 0),
                  device: device, subject: ApprovalKeyDTO.subject(json["subject"]))
    }
}

/// `GET /approval-keys`.
public struct ApprovalKeysState: Equatable, Sendable {
    /// False while the journal has no public URL: keys cannot be used.
    public let enabled: Bool
    /// The host every statement must name; `nil` while not enabled.
    public let journal: String?
    /// Every key of the account, revoked ones included, oldest first.
    public let keys: [ApprovalKeyDTO]
    public let requests: [ApprovalKeyRequestDTO]
    /// Browsers asking for one of the account's passkeys to move to them.
    public let attachRequests: [ApprovalKeyAttachRequestDTO]
    /// The kinds this journal can enrol.
    public let kinds: [ApprovalKeyKind]

    public init(enabled: Bool, journal: String?, keys: [ApprovalKeyDTO], requests: [ApprovalKeyRequestDTO] = [],
                attachRequests: [ApprovalKeyAttachRequestDTO] = [], kinds: [ApprovalKeyKind] = [.enclave]) {
        self.enabled = enabled; self.journal = journal; self.keys = keys; self.requests = requests
        self.attachRequests = attachRequests; self.kinds = kinds
    }

    /// The account has a key while an app (enclave) key is not revoked,
    /// attached or not: from then on the guarded requests need a
    /// signature. A passkey never counts: one only exists while an app key
    /// stands behind it.
    public var hasActiveKey: Bool { keys.contains { $0.isLive && $0.kind == .enclave } }

    public func key(_ keyID: String) -> ApprovalKeyDTO? { keys.first { $0.keyID == keyID } }
}

/// A nonce from `POST /approvals/nonce`: good for one statement, for five
/// minutes, from the device it was issued to.
public struct ApprovalNonce: Equatable, Sendable {
    public let nonce: String
    public let expiresAt: Date

    public init(nonce: String, expiresAt: Date) { self.nonce = nonce; self.expiresAt = expiresAt }
}

/// The answers of the key routes that are not a plain HTTP failure.
public enum ApprovalKeyError: Error, Equatable, Sendable {
    /// 409 `approval_keys_disabled`: the journal has no public URL.
    case disabled
    /// 400 `bad_public_key`.
    case badPublicKey
    /// 429 `enrolment_locked`: too many wrong passwords or codes; the
    /// password-and-code path is shut until `retryAt`.
    case enrolmentLocked(retryAt: Date?)
    /// 409 `two_factor_required`: two-factor must be on to enrol a key
    /// with the password.
    case twoFactorRequired
    /// 400 `totp_required`: a recovery code was sent; only a code from the
    /// authenticator counts.
    case totpRequired
    /// 401 `bad_password`.
    case badPassword
    /// 403 `bad_code`.
    case badCode
    /// 409 `key_exists`: this key is, or was, enrolled. A removed key can
    /// never be added again: the device makes a new one.
    case keyExists
    /// 503 `two_factor_unavailable`.
    case twoFactorUnavailable
}

extension ApprovalKeyError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .disabled: return "Approval keys are switched off on this server."
        case .badPublicKey: return "The server refused this device's key."
        case .enrolmentLocked(let retryAt):
            guard let retryAt else { return "Too many wrong passwords or codes. Try again later, or add this key from a device that already has one." }
            let formatter = DateFormatter()
            formatter.dateStyle = Calendar.current.isDateInToday(retryAt) ? .none : .medium
            formatter.timeStyle = .short
            return "Too many wrong passwords or codes. Try again after \(formatter.string(from: retryAt)), or add this key from a device that already has one."
        case .twoFactorRequired: return "Turn on two-factor authentication first: a key is set up with your password and a code."
        case .totpRequired: return "Use a code from your authenticator app. A recovery code can't set up a key."
        case .badPassword: return "That password is incorrect."
        case .badCode: return "That code is incorrect."
        case .keyExists: return "This key has already been added, or was removed. Create a new key."
        case .twoFactorUnavailable: return "Two-factor authentication is unavailable on the server right now."
        }
    }
}

/// The approval-key routes. A protocol so `ApprovalCenter`'s tests fake it.
public protocol ApprovalKeysProviding: Sendable {
    func approvalKeys() async throws -> ApprovalKeysState
    func approvalNonce() async throws -> ApprovalNonce
    /// Enrols the calling device's key with the password and a TOTP code:
    /// the first key on an account, and the way back when no enrolled
    /// device is left.
    func enrolApprovalKey(publicKey: String, name: String, password: String, code: String) async throws -> ApprovalKeyDTO
    /// Asks for the calling device's key to be added; a device that has a
    /// key approves it within ten minutes. Returns the request's id.
    func requestApprovalKey(publicKey: String, name: String) async throws -> String
    func approveApprovalKeyRequest(id: String, approval: SignedApproval) async throws -> ApprovalKeyDTO
    func revokeApprovalKey(keyID: String, approval: SignedApproval) async throws
    func revokeApprovalKey(keyID: String, password: String, code: String) async throws
    func attachApprovalKey(approval: SignedApproval) async throws -> ApprovalKeyDTO
    /// Moves a passkey to the browser sign-in that asked, signed by this
    /// device's key over the request's `{op:'attach_key', key_id, device}`.
    func approveAttachRequest(id: String, approval: SignedApproval) async throws -> ApprovalKeyDTO?
    /// Lifts a passkey's suspension, signed `{op:'confirm_key', key_id}`.
    func confirmApprovalKey(keyID: String, approval: SignedApproval) async throws
}

extension JournalAPI: ApprovalKeysProviding {
    public func approvalKeys() async throws -> ApprovalKeysState {
        let obj = try await request(path: "/approval-keys")
        return ApprovalKeysState(
            enabled: obj["enabled"] as? Bool ?? false,
            journal: obj["journal"] as? String,
            keys: (obj["keys"] as? [[String: Any]] ?? []).compactMap(ApprovalKeyDTO.init(json:)),
            requests: (obj["requests"] as? [[String: Any]] ?? []).compactMap(ApprovalKeyRequestDTO.init(json:)),
            attachRequests: (obj["attach_requests"] as? [[String: Any]] ?? []).compactMap(ApprovalKeyAttachRequestDTO.init(json:)),
            kinds: (obj["kinds"] as? [String]).map { $0.map(ApprovalKeyKind.init(rawValue:)) } ?? [.enclave])
    }

    public func approvalNonce() async throws -> ApprovalNonce {
        let obj = try await approvalKeyRequest(path: "/approvals/nonce", body: [:])
        guard let nonce = obj["nonce"] as? String, !nonce.isEmpty else {
            throw JournalAPIError.transport("malformed nonce response")
        }
        return ApprovalNonce(nonce: nonce, expiresAt: ApprovalKeyDTO.date(obj["expires_at"]) ?? Date().addingTimeInterval(300))
    }

    public func enrolApprovalKey(publicKey: String, name: String, password: String, code: String) async throws -> ApprovalKeyDTO {
        try Self.key(from: try await approvalKeyRequest(
            path: "/approval-keys",
            body: ["public_key": publicKey, "name": name, "password": password, "code": code]))
    }

    public func requestApprovalKey(publicKey: String, name: String) async throws -> String {
        let obj = try await approvalKeyRequest(path: "/approval-keys/requests", body: ["public_key": publicKey, "name": name])
        guard let id = obj["id"] as? String else { throw JournalAPIError.transport("malformed key request response") }
        return id
    }

    public func approveApprovalKeyRequest(id: String, approval: SignedApproval) async throws -> ApprovalKeyDTO {
        try Self.key(from: try await approvalKeyRequest(
            path: "/approval-keys/requests/\(Self.pathSegment(id))/approve", body: ["approval": approval.json]))
    }

    public func revokeApprovalKey(keyID: String, approval: SignedApproval) async throws {
        _ = try await approvalKeyRequest(path: "/approval-keys/\(Self.pathSegment(keyID))/revoke",
                                         body: ["approval": approval.json])
    }

    public func revokeApprovalKey(keyID: String, password: String, code: String) async throws {
        _ = try await approvalKeyRequest(path: "/approval-keys/\(Self.pathSegment(keyID))/revoke",
                                         body: ["password": password, "code": code])
    }

    public func attachApprovalKey(approval: SignedApproval) async throws -> ApprovalKeyDTO {
        try Self.key(from: try await approvalKeyRequest(path: "/approval-keys/attach", body: ["approval": approval.json]))
    }

    public func approveAttachRequest(id: String, approval: SignedApproval) async throws -> ApprovalKeyDTO? {
        let obj = try await approvalKeyRequest(
            path: "/approval-keys/attach-requests/\(Self.pathSegment(id))/approve", body: ["approval": approval.json])
        return (obj["key"] as? [String: Any]).flatMap(ApprovalKeyDTO.init(json:))
    }

    public func confirmApprovalKey(keyID: String, approval: SignedApproval) async throws {
        _ = try await approvalKeyRequest(path: "/approval-keys/\(Self.pathSegment(keyID))/confirm",
                                         body: ["approval": approval.json])
    }

    private static func key(from obj: [String: Any]) throws -> ApprovalKeyDTO {
        guard let key = (obj["key"] as? [String: Any]).flatMap(ApprovalKeyDTO.init(json:)) else {
            throw JournalAPIError.transport("malformed approval key response")
        }
        return key
    }

    private func approvalKeyRequest(path: String, body: [String: Any]) async throws -> [String: Any] {
        let (data, response) = try await rawRequest(path: path, method: "POST", body: body)
        let status = response.statusCode
        let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        guard status == 200 || status == 201 else {
            switch (status, obj?["error"] as? String) {
            case (409, "approval_keys_disabled"): throw ApprovalKeyError.disabled
            case (400, "bad_public_key"): throw ApprovalKeyError.badPublicKey
            case (429, "enrolment_locked"):
                throw ApprovalKeyError.enrolmentLocked(retryAt: ApprovalKeyDTO.date(obj?["retry_at"]))
            case (409, "two_factor_required"): throw ApprovalKeyError.twoFactorRequired
            case (400, "totp_required"): throw ApprovalKeyError.totpRequired
            // Before the generic table, which would read any 401 as
            // "signed out".
            case (401, "bad_password"): throw ApprovalKeyError.badPassword
            case (403, "bad_code"): throw ApprovalKeyError.badCode
            case (409, "key_exists"): throw ApprovalKeyError.keyExists
            case (503, "two_factor_unavailable"): throw ApprovalKeyError.twoFactorUnavailable
            default: throw Self.error(status: status, data: data)
            }
        }
        guard let obj else { throw JournalAPIError.transport("non-JSON response for \(path)") }
        return obj
    }
}
