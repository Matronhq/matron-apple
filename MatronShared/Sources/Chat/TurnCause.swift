import Foundation

/// One thing that started the agent turn a reply belongs to, as the bridge
/// tags it on the reply (`payload.turn_causes`): the user's message, a tap
/// or reply on a tracker item, a room message, a routine, an alert…
public struct TurnCause: Equatable, Sendable {
    /// `user_message`, `item_tap`, `item_reply`, `room_message`, `routine`,
    /// `alert`, … An unknown kind is kept and counts as background.
    public let kind: String
    /// An id, never prose: `<convo>:<seq>` for `user_message`.
    public let ref: String?

    public init(kind: String, ref: String? = nil) {
        self.kind = kind
        self.ref = ref
    }

    /// The kinds that mean the user started the turn themselves.
    static let userKinds: Set<String> = ["user_message", "item_reply", "item_tap"]

    /// True when the user started the turn (their message, or their reply
    /// or tap on a tracker item).
    public var isFromUser: Bool { Self.userKinds.contains(kind) }

    /// True for a routine firing or an alert: nobody asked for the turn.
    public var isScheduled: Bool { kind == "routine" || kind == "alert" }

    /// The room a `room_message` cause names (`room:<id>`, `room:<id>@<seq>`,
    /// `room:<id>@<from>-<to>` or `room:<id>#<key>`).
    public var roomID: String? {
        guard kind == "room_message", let ref, ref.hasPrefix("room:") else { return nil }
        let id = ref.dropFirst(5).prefix { $0 != "@" && $0 != "#" }
        return id.isEmpty ? nil : String(id)
    }

    /// The seq of the user's message this cause names, when it is a
    /// `user_message` in `convoID`.
    public func userMessageSeq(in convoID: String) -> Int64? {
        guard kind == "user_message", let ref else { return nil }
        let prefix = convoID + ":"
        guard ref.hasPrefix(prefix) else { return nil }
        return Int64(ref.dropFirst(prefix.count))
    }

    /// The kind an entry the app cannot read is kept as. It counts as
    /// background, so a turn it shares with a routine or an alert is not
    /// taken for one that only they started.
    public static let malformedKind = "malformed"

    /// The payload's list, or `[]` when it is missing or not a list. An
    /// entry without a string `kind` is kept as `malformedKind`; at most 16
    /// are kept.
    public static func parseList(_ value: Any?) -> [TurnCause] {
        guard let list = value as? [Any] else { return [] }
        var out: [TurnCause] = []
        for entry in list.prefix(16) {
            guard let dict = entry as? [String: Any],
                  let kind = dict["kind"] as? String, !kind.isEmpty, kind.count <= 64
            else {
                out.append(TurnCause(kind: malformedKind))
                continue
            }
            let ref = (dict["ref"] as? String).map { String($0.prefix(200)) }
            out.append(TurnCause(kind: kind, ref: ref))
        }
        return out
    }
}
