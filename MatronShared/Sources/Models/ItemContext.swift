import Foundation

/// Where a tracker item lives, for the item detail's header: the
/// mission it is on and the conversation that owns it — the one that filed
/// it. Built by `make(...)` from what the item and the local store know, so
/// every surface draws the same rows.
public struct ItemContext: Equatable, Sendable {
    /// The item's mission. `label` is `#61 Launch plan` when this device has
    /// the mission, else `Mission #61` — an item can name a mission this
    /// device has not loaded or cannot see.
    public struct MissionRow: Equatable, Sendable {
        public let num: Int
        public let label: String
        public init(num: Int, label: String) { self.num = num; self.label = label }
    }

    /// The owner conversation (`originConvoID`). `isOpenable` is whether
    /// this device has a row for it: one it has never synced is still named
    /// — the question is which conversation, and the answer stands — but
    /// not offered as a tap that would land on a chat with nothing behind
    /// it (the conversation-link pills' rule).
    ///
    /// The header draws it as a pill: `tag` (box letter and session short,
    /// coloured as in the chat list) then `title`, the conversation's title
    /// without its `[bc]` prefix. `label` (`box · title`) is what it says
    /// to VoiceOver.
    public struct OwnerRow: Equatable, Sendable {
        public let id: String
        public let label: String
        public let isOpenable: Bool
        public let title: String
        public let tag: SessionTagInputs?
        public init(id: String, label: String, isOpenable: Bool = true, title: String? = nil, tag: SessionTagInputs? = nil) {
            self.id = id; self.label = label; self.isOpenable = isOpenable
            self.title = title ?? label; self.tag = tag
        }
    }

    public var mission: MissionRow?
    public var owner: OwnerRow?
    /// A pending offer to move the item, captioned below the owner row.
    /// Shown even inside the owning conversation, where the owner row is
    /// left out: the offer is news there too.
    public var handover: ItemHandover?

    public init(mission: MissionRow? = nil, owner: OwnerRow? = nil, handover: ItemHandover? = nil) {
        self.mission = mission; self.owner = owner; self.handover = handover
    }

    public var isEmpty: Bool { mission == nil && owner == nil && handover == nil }

    /// The label when nothing names the owner conversation: no local row,
    /// and no title from the journal.
    public static let unnamedConversation = "Conversation"

    /// - Parameters:
    ///   - currentConvoID: the conversation the detail is shown inside, if
    ///     any. The owner row would only point back at the screen
    ///     underneath, so it is left out there. The mission row always
    ///     shows.
    ///   - mission: the local copy of `item.missionID`, if this device has it.
    ///   - ownerLabel: the owner's local label
    ///     (`JournalStore.conversationOriginStream(id:)`); `nil` falls back to the
    ///     journal's `originConvoTitle`, then to `unnamedConversation`.
    ///   - ownerIsOpenable: whether this device has a row for the owner.
    ///   - ownerTitle: the owner's stored title (`[bc] Title`), if this
    ///     device has it; else the journal's `originConvoTitle` stands in.
    ///   - ownerTag: the owner's session tag from the local store. Without
    ///     one, the session short in the title still makes a tag.
    public static func make(item: TrackerItem, currentConvoID: String?, mission: Mission?,
                            ownerLabel: String?, ownerIsOpenable: Bool,
                            ownerTitle: String? = nil, ownerTag: SessionTagInputs? = nil) -> ItemContext {
        var context = ItemContext()
        if let num = item.missionNum {
            let label = mission.map { "#\($0.num) \($0.name ?? $0.title)" } ?? "Mission #\(num)"
            context.mission = MissionRow(num: num, label: label)
        }
        // A granted item's origin is "": it was filed in someone else's
        // conversation, which this user cannot open.
        let origin = item.originConvoID
        if !origin.isEmpty, origin != currentConvoID {
            let label = ownerLabel ?? item.originConvoTitle ?? unnamedConversation
            let split = (ownerTitle ?? item.originConvoTitle).map(SessionTitle.split)
            // The store's tag wins, but a title it was not read from (the
            // journal's, while the local row is untitled) may still carry
            // the session short it lacks.
            var tag = ownerTag ?? split?.sessionShort.map { SessionTagInputs(boxLetter: nil, boxName: nil, sessionShort: $0) }
            if tag?.sessionShort == nil, let short = split?.sessionShort { tag?.sessionShort = short }
            var title = split?.title ?? ""
            // A room tag (two or more boxes) already says "room": the
            // bridge's room marker would repeat it, as chat rows drop it.
            if (tag?.roomBoxNames.count ?? 0) >= 2,
               let marker = SessionTitle.roomMarkers.first(where: { title.hasPrefix($0) }) {
                title = String(title.dropFirst(marker.count))
            }
            if title.isEmpty { title = unnamedConversation }
            context.owner = OwnerRow(id: origin, label: label, isOpenable: ownerIsOpenable, title: title, tag: tag)
        }
        context.handover = item.handover
        return context
    }
}
