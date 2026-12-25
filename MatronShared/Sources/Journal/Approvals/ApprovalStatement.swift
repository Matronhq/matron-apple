import CryptoKit
import Foundation
import MatronModels

// Approval keys (step-up): the statement a device signs, and the encodings
// around it. Pure: no keychain, no network, no UI. The journal's protocol
// document ("Approval keys (step-up)") is the contract, and the shared test
// vectors pin every byte of what is built here.

/// RFC 8785 canonical JSON for what a statement can hold: strings,
/// integers, booleans, `null` and objects. No whitespace, object keys sorted by
/// UTF-16 code units, strings written as ECMAScript's `JSON.stringify`
/// writes them.
public enum CanonicalJSON {
    public indirect enum Value: Equatable, Sendable {
        case string(String)
        case int(Int64)
        case bool(Bool)
        case null
        case object([String: Value])
    }

    public enum Failure: Error, Equatable {
        /// A string or key holds a Unicode noncharacter, which the journal
        /// refuses in a statement.
        case noncharacter
    }

    public static func string(_ value: Value) throws -> String {
        var out = ""
        try write(value, into: &out)
        return out
    }

    private static func write(_ value: Value, into out: inout String) throws {
        switch value {
        case .null: out += "null"
        case .int(let n): out += String(n)
        case .bool(let b): out += b ? "true" : "false"
        case .string(let s): try writeString(s, into: &out)
        case .object(let members):
            out += "{"
            var first = true
            for key in sortedKeys(members.keys) {
                if !first { out += "," }
                first = false
                try writeString(key, into: &out)
                out += ":"
                try write(members[key]!, into: &out)
            }
            out += "}"
        }
    }

    /// Keys in the order they are signed: by UTF-16 code units, which is
    /// not Swift's own string order.
    static func sortedKeys<S: Sequence>(_ keys: S) -> [String] where S.Element == String {
        keys.sorted { $0.utf16.lexicographicallyPrecedes($1.utf16) }
    }

    private static func writeString(_ s: String, into out: inout String) throws {
        out += "\""
        for scalar in s.unicodeScalars {
            let v = scalar.value
            if (0xFDD0...0xFDEF).contains(v) || (v & 0xFFFE) == 0xFFFE { throw Failure.noncharacter }
            switch v {
            case 0x22: out += "\\\""
            case 0x5C: out += "\\\\"
            case 0x08: out += "\\b"
            case 0x0C: out += "\\f"
            case 0x0A: out += "\\n"
            case 0x0D: out += "\\r"
            case 0x09: out += "\\t"
            case 0..<0x20: out += String(format: "\\u%04x", v)
            default: out.unicodeScalars.append(scalar)
            }
        }
        out += "\""
    }
}

/// What an action is about: a flat object of strings, shown to the user
/// line by line and signed exactly as shown.
public typealias ApprovalSubject = [String: String]

/// One statement, before it is serialised and signed.
public struct ApprovalStatement: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        /// A button on an item (`replyTo` nil) or on a follow-up question
        /// (`replyTo` the asking comment's id).
        case itemTap(itemID: String, num: Int, replyTo: String?, action: String, promptDigest: String)
        /// An ask aimed at a protected box: spawn, chat invite, transfer.
        case consent
        /// An account action, or a request to a box (unlock, clear lockdown).
        case account

        public var wireType: String {
            switch self {
            case .itemTap: return "item_tap"
            case .consent: return "consent"
            case .account: return "account"
            }
        }
    }

    public var kind: Kind
    /// The journal's host, as `GET /approval-keys` gives it.
    public var journal: String
    /// The account's name, as signed in with.
    public var user: String
    public var keyID: String
    public var nonce: String
    /// When the device signed, in ms, by its own clock.
    public var signedAt: Int64
    public var subject: ApprovalSubject

    public init(kind: Kind, journal: String, user: String, keyID: String, nonce: String, signedAt: Int64,
                subject: ApprovalSubject) {
        self.kind = kind; self.journal = journal; self.user = user; self.keyID = keyID
        self.nonce = nonce; self.signedAt = signedAt; self.subject = subject
    }

    /// The string that is signed, sent, stored and forwarded, byte for byte.
    public func canonicalString() throws -> String {
        var members: [String: CanonicalJSON.Value] = [
            "v": .int(1),
            "type": .string(kind.wireType),
            "journal": .string(journal),
            "user": .string(user),
            "key_id": .string(keyID),
            "nonce": .string(nonce),
            "signed_at": .int(signedAt),
            "subject": .object(subject.mapValues { .string($0) }),
        ]
        if case let .itemTap(itemID, num, replyTo, action, promptDigest) = kind {
            members["item"] = .object([
                "id": .string(itemID), "num": .int(Int64(num)),
                "reply_to": replyTo.map { .string($0) } ?? .null,
            ])
            members["action"] = .string(action)
            members["prompt_digest"] = .string(promptDigest)
        }
        return try CanonicalJSON.string(.object(members))
    }

    /// Signs the canonical string. `reason` is what the system's Face ID or
    /// Touch ID prompt says.
    public func signed(by key: any ApprovalSigningKey, reason: String) async throws -> SignedApproval {
        let statement = try canonicalString()
        let der = try await key.signature(for: Data(statement.utf8), reason: reason)
        return SignedApproval(statement: statement, signature: ApprovalKeyEncoding.base64URL(der))
    }
}

/// `approval` as every guarded route takes it: exactly these two strings.
public struct SignedApproval: Equatable, Sendable {
    public let statement: String
    public let signature: String

    public init(statement: String, signature: String) {
        self.statement = statement; self.signature = signature
    }

    public var json: [String: Any] { ["statement": statement, "signature": signature] }
}

/// The hash of the words the user was shown, so the question cannot be
/// swapped after the signature. Over the stored text, exactly as the
/// journal returns it to a client that draws inline attachments.
public enum PromptDigest {
    /// A tap on the item's own buttons.
    public static func item(title: String, body: String) -> String {
        digest(["body": .string(body), "title": .string(title)])
    }

    /// A tap on a follow-up question's buttons.
    public static func comment(body: String) -> String {
        digest(["body": .string(body)])
    }

    private static func digest(_ members: [String: CanonicalJSON.Value]) -> String {
        // A body the journal stored can hold a noncharacter; the statement
        // cannot be signed then, and an empty digest never matches.
        guard let text = try? CanonicalJSON.string(.object(members)) else { return "" }
        return ApprovalSubjects.sha256(text)
    }
}

/// Encodings of keys and signatures on the wire.
public enum ApprovalKeyEncoding {
    /// Base64url without padding.
    public static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public static func data(base64URL text: String) -> Data? {
        var s = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while s.count % 4 != 0 { s += "=" }
        return Data(base64Encoded: s)
    }

    /// Lowercase hex SHA-256 of the 65-byte uncompressed point.
    public static func keyID(publicKey: Data) -> String {
        SHA256.hash(data: publicKey).map { String(format: "%02x", $0) }.joined()
    }

    /// The short form shown on both devices and in the journal's notices:
    /// the first 8 characters of the key id.
    public static func fingerprint(keyID: String) -> String { String(keyID.prefix(8)) }
}

/// The subjects the protocol defines. A subject the journal publishes (on
/// a step-up item, comment or consent item) is signed as published and
/// never rebuilt here; these are for account actions, for requests to a
/// box, and for a consent ask with no item to read the subject from.
public enum ApprovalSubjects {
    public static let maxKeys = 12
    public static let maxLength = 200

    public static func sha256(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    public static func isValid(_ subject: ApprovalSubject) -> Bool {
        subject.count <= maxKeys
            && subject.allSatisfy { $0.key.utf16.count <= maxLength && $0.value.utf16.count <= maxLength }
    }

    /// Whether every key and value reads on screen as the characters that
    /// are signed: no invisible formatting characters (bidi overrides,
    /// zero-width characters) and no control characters other than a line
    /// break or tab, which could make a line read differently from what it
    /// says.
    public static func isDisplayable(_ subject: ApprovalSubject) -> Bool {
        func plain(_ text: String) -> Bool {
            text.unicodeScalars.allSatisfy { scalar in
                switch scalar.properties.generalCategory {
                case .format: return false
                case .control: return scalar == "\n" || scalar == "\t"
                default: return true
                }
            }
        }
        return subject.allSatisfy { plain($0.key) && plain($0.value) }
    }

    /// The subject's lines in the order they are signed.
    public static func lines(_ subject: ApprovalSubject) -> [(key: String, value: String)] {
        CanonicalJSON.sortedKeys(subject.keys).map { ($0, subject[$0]!) }
    }

    /// A value that can be long: over 200 UTF-16 units it is signed as its
    /// hash under `<name>_sha256`, never shortened.
    private static func put(_ name: String, _ value: String, into subject: inout ApprovalSubject) {
        if value.utf16.count > maxLength {
            subject[name + "_sha256"] = sha256(value)
        } else {
            subject[name] = value
        }
    }

    private static func build(_ op: String, _ fields: [(String, String)], fixed: ApprovalSubject = [:]) -> ApprovalSubject {
        var subject = fixed
        subject["op"] = op
        for (name, value) in fields { put(name, value, into: &subject) }
        return subject
    }

    private static func flag(_ on: Bool) -> String { on ? "true" : "false" }

    // MARK: Consent (aimed at a protected box)

    public static func spawn(ask: String, box: String, workdir: String, task: String) -> ApprovalSubject {
        build("spawn", [("ask", ask), ("box", box), ("workdir", workdir)],
              fixed: ["task_sha256": sha256(task), "decision": "approve"])
    }

    public static func chat(roomID: String, targetDeviceID: Int64, box: String, justification: String) -> ApprovalSubject {
        build("chat", [("ask", "\(roomID)/\(targetDeviceID)"), ("box", box)],
              fixed: ["message_sha256": sha256(justification), "decision": "approve"])
    }

    public static func transfer(id: String, box: String, fileSHA256: String, size: Int64) -> ApprovalSubject {
        build("transfer", [("ask", id), ("box", box), ("file_sha256", fileSHA256)],
              fixed: ["size": String(size), "decision": "approve"])
    }

    // MARK: Account actions

    public static func changePassword() -> ApprovalSubject { ["op": "change_password"] }

    public static func pairBridge(code: String, name: String) -> ApprovalSubject {
        build("pair_bridge", [("code", code), ("name", name)])
    }

    public static func linkDevice(code: String) -> ApprovalSubject { build("link_device", [("code", code)]) }

    public static func setCoordinator(convoID: String?) -> ApprovalSubject {
        build("set_coordinator", [("convo", convoID ?? "")])
    }

    public enum ConsentSwitch: String, Sendable { case spawns, transfers }

    public static func setConsent(which: ConsentSwitch, on: Bool) -> ApprovalSubject {
        ["op": "set_consent", "which": which.rawValue, "on": flag(on)]
    }

    public enum TwoFactorAction: String, Sendable {
        case setup, enable, disable
        case recoveryCodes = "recovery_codes"
    }

    public static func twoFactor(_ action: TwoFactorAction) -> ApprovalSubject {
        ["op": "two_factor", "action": action.rawValue]
    }

    public static func protectDevice(id: Int64, on: Bool) -> ApprovalSubject {
        ["op": "protect_device", "device": String(id), "on": flag(on)]
    }

    public static func revokeDevice(id: Int64) -> ApprovalSubject { ["op": "revoke_device", "device": String(id)] }

    public static func itemStepUpOff(itemID: String) -> ApprovalSubject {
        build("item_step_up", [("item", itemID)], fixed: ["on": "false"])
    }

    /// A client's own `start` on a protected box. An absent workdir is
    /// `""` and an absent prompt hashes as `""`. `params` is the request's
    /// own params: when they carry any of the start's other choices
    /// (`startExtras`), the subject signs them as `params_sha256`, so the
    /// box starts the agent and model the user picked and nothing else.
    /// Throws when a choice cannot be written in the signed form.
    public static func start(box: String, workdir: String?, prompt: String?,
                             params: [String: Any] = [:]) throws -> ApprovalSubject {
        var subject = build("start", [("box", box), ("workdir", workdir ?? "")],
                            fixed: ["prompt_sha256": sha256(prompt ?? "")])
        if let canonical = try startParamsCanonical(params) { subject["params_sha256"] = sha256(canonical) }
        return subject
    }

    /// The start params a signed start covers beyond the prompt, the box
    /// and the folder: the ones that change what a start does.
    public static let startExtras = ["agent", "browser", "effort", "mission_num", "model", "room_id"]

    public enum StartParamsFailure: Error, Equatable {
        /// An extra holds something other than a string, a whole number or
        /// a boolean, which the signed form cannot say.
        case unsupportedValue(String)
    }

    /// The form of a start's extras that `params_sha256` is the hash of,
    /// byte for byte what the box computes from the params it receives: a
    /// JSON object of exactly the extras `params` carries, keys sorted,
    /// values as sent, strings written as `JSON.stringify` writes them. An
    /// absent, null or empty value is left out. Nil when the start carries
    /// no extra: such a start is signed without `params_sha256`.
    public static func startParamsCanonical(_ params: [String: Any]) throws -> String? {
        var members: [String: CanonicalJSON.Value] = [:]
        for key in startExtras {
            guard let value = params[key], !(value is NSNull) else { continue }
            // A boolean reaches here as an NSNumber that also reads as an
            // integer, so it is told apart by its type first.
            if let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() {
                members[key] = .bool(number.boolValue)
            } else if let text = value as? String {
                if !text.isEmpty { members[key] = .string(text) }
            } else if let number = value as? NSNumber, let whole = Int64(exactly: number.doubleValue) {
                members[key] = .int(whole)
            } else {
                throw StartParamsFailure.unsupportedValue(key)
            }
        }
        return members.isEmpty ? nil : try CanonicalJSON.string(.object(members))
    }

    // MARK: Integrations

    /// `scopes` as signed: the integration's final scopes in the
    /// protocol's order, comma-separated.
    public static func integrationScopes(_ scopes: [IntegrationScope]) -> String {
        IntegrationScope.allCases.filter(scopes.contains).map(\.rawValue).joined(separator: ",")
    }

    public static func integrationCreate(slug: String, scopes: [IntegrationScope]) -> ApprovalSubject {
        build("integration_create", [("slug", slug), ("scopes", integrationScopes(scopes))])
    }

    /// A change that adds a scope: `scopes` is the whole list it ends with.
    public static func integrationScopes(id: Int64, scopes: [IntegrationScope]) -> ApprovalSubject {
        build("integration_scopes", [("integration", String(id)), ("scopes", integrationScopes(scopes))])
    }

    public static func integrationRotate(id: Int64) -> ApprovalSubject {
        ["op": "integration_rotate", "integration": String(id)]
    }

    public static func integrationConfirm(id: Int64) -> ApprovalSubject {
        ["op": "integration_confirm", "integration": String(id)]
    }

    // MARK: Keys

    public static func enrolKey(keyID: String) -> ApprovalSubject { ["op": "enrol_key", "key_id": keyID] }
    public static func revokeKey(keyID: String) -> ApprovalSubject { ["op": "revoke_key", "key_id": keyID] }
    public static func attachKey(keyID: String) -> ApprovalSubject { ["op": "attach_key", "key_id": keyID] }
    /// Moves a passkey to another sign-in: signed by an app key, naming the
    /// device it moves to.
    public static func attachKey(keyID: String, device: Int64) -> ApprovalSubject {
        ["op": "attach_key", "key_id": keyID, "device": String(device)]
    }
    /// Lifts a passkey's suspension.
    public static func confirmKey(keyID: String) -> ApprovalSubject { ["op": "confirm_key", "key_id": keyID] }

    /// The subject that approves a passkey's enrolment, when the one the
    /// journal published says exactly what the request around it says:
    /// this key, a passkey, the same name, origin and relying-party id (the
    /// origin's own host), synced or kept on one device as the sheet says,
    /// and a credential hash. The journal publishes
    /// the subject because only it holds the credential id; the app still
    /// refuses to sign one whose words don't match what it shows.
    public static func passkeyEnrolment(published: ApprovalSubject?, keyID: String, name: String,
                                        origin: String?, rpID: String?, synced: Bool) -> ApprovalSubject? {
        guard let published, let origin, let rpID, let url = URL(string: origin), url.host == rpID else { return nil }
        // Built by the journal's own rule: a value over 200 characters goes
        // in as its hash.
        var expected = build("enrol_key", [("key_id", keyID), ("kind", "passkey"), ("rp_id", rpID),
                                           ("origin", origin), ("name", name), ("synced", flag(synced))])
        guard let hash = published["credential_id_sha256"], isHex64(hash) else { return nil }
        expected["credential_id_sha256"] = hash
        return published == expected ? published : nil
    }

    /// An app key's enrolment subject, when the journal published none
    /// (one from before kinds) or published exactly this one.
    public static func enclaveEnrolment(published: ApprovalSubject?, keyID: String) -> ApprovalSubject? {
        let expected = enrolKey(keyID: keyID)
        guard published == nil || published == expected else { return nil }
        return expected
    }

    /// The subject that moves a passkey to a device, when the one the
    /// journal published is exactly it.
    public static func passkeyAttach(published: ApprovalSubject?, keyID: String, device: Int64) -> ApprovalSubject? {
        let expected = attachKey(keyID: keyID, device: device)
        return published == expected ? expected : nil
    }

    private static func isHex64(_ text: String) -> Bool {
        text.utf8.count == 64 && text.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }
    }

    /// Unlocks the account, from a device the lock froze. `since` (the
    /// lock's start, epoch ms, in decimal) ties the statement to this lock.
    public static func clearPanic(since: Int64) -> ApprovalSubject { ["op": "clear_panic", "since": String(since)] }

    // MARK: Requests to a box (checked by the box, not the journal)

    public static func unlockBox(box: String, minutes: Int) -> ApprovalSubject {
        build("unlock_box", [("box", box)], fixed: ["minutes": String(minutes)])
    }

    public static func clearLockdown(box: String) -> ApprovalSubject { build("clear_lockdown", [("box", box)]) }
}
