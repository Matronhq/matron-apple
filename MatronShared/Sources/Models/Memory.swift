import Foundation

/// What kind of memory it is — the Claude Code memory-file types the
/// journal stores (`memories.type` CHECK). The user-facing labels are the
/// web tracker's (matron-web PR #38).
public enum MemoryType: String, Codable, Sendable, CaseIterable {
    case user, feedback, project, reference

    /// The picker order: `feedback` (the journal's default on create)
    /// first, then the rest as web lists them.
    public static let pickerOrder: [MemoryType] = [.feedback, .user, .project, .reference]

    public var label: String {
        switch self {
        case .user: return "About you"
        case .feedback: return "How to work"
        case .project: return "Project"
        case .reference: return "Reference"
        }
    }
}

/// One memory (journal `GET /memories`, spec 2026-09-27 memories): a
/// standing rule or fact any of the user's agents may save and every one
/// of them may read. `name` is the key — kebab-case, unique per user — and
/// `PUT /memories/:name` overwrites the whole memory.
public struct Memory: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let type: MemoryType
    /// Who the memory is for (`MemoryScope`): `global`, `coordinator`,
    /// `repo:<name>`, `box:<name>`, or a comma-separated list of those.
    public let scope: String
    /// One line, at most 200 characters — the line the Coordinator sees at spawn.
    public let description: String
    /// Markdown notes, at most 8192 UTF-8 bytes, may be empty.
    public let body: String
    public let createdBy: ItemAuthor
    public let updatedBy: ItemAuthor
    public let createdAt: Date
    public let updatedAt: Date

    public init(id: String, name: String, type: MemoryType, scope: String = MemoryScope.global,
                description: String, body: String = "",
                createdBy: ItemAuthor = .agent, updatedBy: ItemAuthor = .agent,
                createdAt: Date, updatedAt: Date) {
        self.id = id; self.name = name; self.type = type; self.scope = scope
        self.description = description; self.body = body
        self.createdBy = createdBy; self.updatedBy = updatedBy; self.createdAt = createdAt; self.updatedAt = updatedAt
    }

    /// `nil` when a field the list needs is missing or unknown (a type this
    /// build doesn't know, say) — the caller drops the row rather than
    /// guessing.
    public init?(json: [String: Any]) {
        guard let id = json["id"] as? String, !id.isEmpty,
              let name = json["name"] as? String, !name.isEmpty,
              let type = (json["type"] as? String).flatMap(MemoryType.init(rawValue:)),
              let description = json["description"] as? String,
              let createdAt = (json["created_at"] as? NSNumber).map({ Date(timeIntervalSince1970: $0.doubleValue / 1000) }),
              let updatedAt = (json["updated_at"] as? NSNumber).map({ Date(timeIntervalSince1970: $0.doubleValue / 1000) })
        else { return nil }
        // A journal from before scopes sends none: every memory was global.
        let scope = (json["scope"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? MemoryScope.global
        self.init(id: id, name: name, type: type, scope: scope, description: description,
                  body: json["body"] as? String ?? "",
                  createdBy: (json["created_by"] as? String).flatMap(ItemAuthor.init(rawValue:)) ?? .agent,
                  updatedBy: (json["updated_by"] as? String).flatMap(ItemAuthor.init(rawValue:)) ?? .agent,
                  createdAt: createdAt, updatedAt: updatedAt)
    }

    /// "you" / "an agent", for "updated 5 min ago by you".
    public static func authorPhrase(_ author: ItemAuthor) -> String {
        author == .user ? "you" : "an agent"
    }
}

/// A memory's scope: who it is for. The journal's forms (`src/memories.js`):
/// `global` (every session), `coordinator` (the Coordinator only),
/// `repo:<name>` (sessions working in that repo), `box:<name>` (sessions on
/// that box), or a comma-separated list of up to 8 of those, no spaces.
/// `global` stands alone, and a form is listed once.
public enum MemoryScope {
    public static let global = "global"
    public static let coordinator = "coordinator"
    public static let maxLength = 512
    public static let maxParts = 8
    public static let nameMaxLength = 123

    public enum Kind: String, CaseIterable, Sendable { case repo, box }

    /// The forms a scope lists, in order. An empty scope reads as `global`.
    public static func parts(_ scope: String) -> [String] {
        scope.isEmpty ? [global] : scope.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
    }

    /// The scope for these forms: `global` when there are none.
    public static func joined(_ parts: [String]) -> String {
        parts.isEmpty ? global : parts.joined(separator: ",")
    }

    public static func isGlobal(_ scope: String) -> Bool { parts(scope) == [global] }

    /// `repo:web-app` → `.repo, "web-app"`; `nil` for `global`, `coordinator`
    /// or anything else.
    public static func kindAndName(_ part: String) -> (kind: Kind, name: String)? {
        guard let colon = part.firstIndex(of: ":"),
              let kind = Kind(rawValue: String(part[..<colon])) else { return nil }
        return (kind, String(part[part.index(after: colon)...]))
    }

    public static func part(_ kind: Kind, _ name: String) -> String { "\(kind.rawValue):\(name)" }

    /// A repo or box name the journal accepts: 1 to 123 of `A-Z a-z 0-9 _ . -`.
    public static func isValidName(_ name: String) -> Bool {
        let scalars = name.unicodeScalars
        guard (1...nameMaxLength).contains(scalars.count) else { return false }
        return scalars.allSatisfy { s in
            ("a"..."z").contains(s) || ("A"..."Z").contains(s) || ("0"..."9").contains(s)
                || s == "_" || s == "." || s == "-"
        }
    }

    public static func isValidPart(_ part: String) -> Bool {
        if part == global || part == coordinator { return true }
        guard let (_, name) = kindAndName(part) else { return false }
        return isValidName(name)
    }

    /// The same form twice? Repo and box names compare without case, as
    /// the journal and bridge match them.
    public static func contains(_ parts: [String], _ part: String) -> Bool {
        parts.contains { $0.lowercased() == part.lowercased() }
    }

    /// What is wrong with a scope, or `nil` when the journal would accept it.
    public static func error(_ scope: String) -> String? {
        let parts = parts(scope)
        if !parts.allSatisfy(isValidPart) {
            return "Each place must be the Coordinator, a repo or a box, named with letters, digits, dots, dashes and underscores."
        }
        if parts.count > maxParts { return "A memory can be for at most \(maxParts) places." }
        if parts.count > 1, parts.contains(global) { return "\"Every session\" can't be combined with other places." }
        if Set(parts.map { $0.lowercased() }).count != parts.count { return "Each place can be listed only once." }
        if scope.utf16.count > maxLength { return "The scope must be at most \(maxLength) characters." }
        return nil
    }

    /// One form in words: "Every session", "Coordinator", "repo web-app",
    /// "box desk-1". Anything else is shown as it is.
    public static func label(_ part: String) -> String {
        if part == global { return "Every session" }
        if part == coordinator { return "Coordinator" }
        if let (kind, name) = kindAndName(part) { return "\(kind.rawValue) \(name)" }
        return part
    }

    /// The whole scope in words, for the list: "Every session", or the
    /// forms' labels joined: "Coordinator, repo web-app".
    public static func summary(_ scope: String) -> String {
        parts(scope).map(label).joined(separator: ", ")
    }

    /// An SF Symbol for the scope: a globe for every session, a person for
    /// the Coordinator alone, a folder for repos, a computer for boxes, and
    /// a stack for a mixed list.
    public static func symbol(_ scope: String) -> String {
        let parts = parts(scope)
        if parts == [global] { return "globe" }
        let kinds = Set(parts.map { $0 == coordinator ? "coordinator" : (kindAndName($0)?.kind.rawValue ?? "other") })
        guard kinds.count == 1, let only = kinds.first else { return "square.stack" }
        switch only {
        case "coordinator": return "person.crop.circle"
        case "repo": return "folder"
        case "box": return "desktopcomputer"
        default: return "square.stack"
        }
    }
}

/// The journal's memory rules (`src/memories.js`), restated so the editor
/// refuses a bad value with a reason before any request goes out.
public enum MemoryRules {
    public static let nameMaxLength = 64
    public static let descriptionMaxLength = 200
    public static let bodyMaxBytes = 8192
    /// At most this many memories per user; a create past it is 409 `too_many`.
    public static let maxMemories = 400

    /// `^[a-z0-9][a-z0-9-]{0,63}$`, ASCII only.
    public static func isValidName(_ name: String) -> Bool {
        let scalars = Array(name.unicodeScalars)
        guard (1...nameMaxLength).contains(scalars.count) else { return false }
        func isLowerAlnum(_ s: Unicode.Scalar) -> Bool { ("a"..."z").contains(s) || ("0"..."9").contains(s) }
        guard isLowerAlnum(scalars[0]) else { return false }
        return scalars.dropFirst().allSatisfy { isLowerAlnum($0) || $0 == "-" }
    }

    /// The description as the journal stores it: trimmed.
    public static func normalizedDescription(_ description: String) -> String {
        description.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// C0/C1 controls (so `\n`, `\r`, `\t` too) and U+2028/U+2029 — the
    /// journal's `LINE_BAD_CHARS`.
    static func isLineBreaking(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        return v <= 0x1F || (0x7F...0x9F).contains(v) || v == 0x2028 || v == 0x2029
    }

    /// The first thing wrong with a memory form, or `nil` when the journal
    /// would accept it. The same checks, in the same order, as the web
    /// editor's `memoryFormError`, with the journal's full single-line rule.
    public static func formError(name: String, description: String, body: String,
                                 scope: String = MemoryScope.global) -> String? {
        if !isValidName(name) {
            return "Name must be lowercase letters, digits and dashes (up to 64), starting with a letter or digit."
        }
        let trimmed = normalizedDescription(description)
        if trimmed.isEmpty { return "Description is required." }
        // The journal counts JavaScript string length: UTF-16 code units.
        if trimmed.utf16.count > descriptionMaxLength {
            return "Description must be at most \(descriptionMaxLength) characters."
        }
        if trimmed.unicodeScalars.contains(where: isLineBreaking) { return "Description must be a single line." }
        if body.utf8.count > bodyMaxBytes { return "Notes must be at most 8 KB." }
        if let problem = MemoryScope.error(scope) { return problem }
        return nil
    }
}
