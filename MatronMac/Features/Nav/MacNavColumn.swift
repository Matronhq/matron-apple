import SwiftUI
import MatronModels
import MatronDesignSystem
import MatronJournal
import MatronViewModels

/// Top-level Mac navigation entries (app shell, spec §5), top to bottom.
/// The Coordinator is an entry here (its own page, ⌘1) —
/// and the only way to it. Memories (spec 2026-09-27 memories) and Boxes
/// come last so ⌘1…⌘4 keep their entries. The user's pinned desk
/// chats (journal "Pinned desk chats") are `.desk` entries drawn under the
/// Coordinator, each a full-width page like the Coordinator's.
enum MacNav: Hashable {
    case coordinator
    case missions
    case decisions
    case conversations
    case memories
    case boxes
    /// A pinned desk chat's page, by its conversation id.
    case desk(String)

    /// The fixed entries, top to bottom (desks are drawn among them, under
    /// the Coordinator).
    static let allCases: [MacNav] = [.coordinator, .missions, .decisions, .conversations, .memories, .boxes]

    var deskID: String? {
        if case .desk(let id) = self { return id }
        return nil
    }

    /// The Coordinator's page or a desk's: a chat across the full width.
    var isChatPage: Bool { self == .coordinator || deskID != nil }

    var title: String {
        switch self {
        case .coordinator: return "Coordinator"
        case .missions: return "Projects"
        case .decisions: return "For you"
        case .conversations: return "Conversations"
        case .memories: return "Memories"
        case .boxes: return "Boxes"
        case .desk: return "Pinned chat"
        }
    }

    var symbol: String {
        switch self {
        case .coordinator: return "person.crop.circle.badge.checkmark"
        case .missions: return ProjectGlyph.symbol
        case .decisions: return "tray"
        case .conversations: return "bubble.left.and.bubble.right"
        case .memories: return "brain"
        case .boxes: return "server.rack"
        case .desk: return "pin"
        }
    }
}

/// Fixed-width vertical column of large icons with labels beneath — the
/// Slack-workspace-switcher shape. Lives INSIDE the sidebar
/// column of `MacChatListView`'s split view (so the sidebar's material and
/// `navigationSplitViewColumnWidth` still apply) and is never collapsible.
/// Any entry in `badges` carries a red count badge at its top-trailing
/// corner, hidden at zero (generalises the old single `decisionsCount`,
/// which only ever covered Decisions — Missions has its own "needs you"
/// total now too).
struct MacNavColumn: View {
    @Binding var selection: MacNav
    let badges: [MacNav: Int]
    /// Whether the signed-in journal supports `/missions` at all. `false`
    /// hides the Missions entry entirely rather than showing a permanently
    /// empty one — matches the iOS tab.
    var missionsSupported: Bool = true
    /// What needs the user on an entry — items it raised that await them —
    /// drawn as an orange count at the top-leading corner, opposite the red
    /// one. The Coordinator and the desks carry it.
    var needsYou: [MacNav: Int] = [:]
    /// The pinned desk chats, in the user's order, drawn under the
    /// Coordinator.
    var pins: [ConvoPin] = []
    /// The successor hint per pin id, for the entry's tooltip and menu.
    var successorHints: [String: String] = [:]
    /// A pin entry's menu.
    var onPinAction: ((MacPinAction) -> Void)? = nil
    /// Each pin's Mark as Read / Mark as Unread item, by conversation id.
    var readToggles: [String: ChatReadToggle] = [:]
    /// Opens the window's Search page in the main column (Go ▸ Search…,
    /// ⌘K or ⌘J). The entry sits at the foot of the column — the one part
    /// of the sidebar every page shows; `nil` draws none.
    var onSearch: (() -> Void)? = nil
    /// The Search page is the one on screen: its entry is drawn selected.
    var searchShown: Bool = false

    static let width: CGFloat = 72

    /// The count to draw on an entry, or `nil` when there is nothing to
    /// show. Zero hides, as `UnreadBadge`/`NeedsYouBadge` do.
    static func badgeCount(_ badges: [MacNav: Int], for entry: MacNav) -> Int? {
        guard let n = badges[entry], n > 0 else { return nil }
        return n
    }

    /// The entries to draw. An old journal with no `/missions` routes hides
    /// the Missions entry entirely, matching the iOS tab.
    static func entries(missionsSupported: Bool, pins: [ConvoPin] = []) -> [MacNav] {
        let fixed = missionsSupported ? MacNav.allCases : MacNav.allCases.filter { $0 != .missions }
        return [.coordinator] + pins.map { .desk($0.convoID) } + fixed.filter { $0 != .coordinator }
    }

    var body: some View {
        let _ = StallCauseRecorder.shared.note("NavColumn.body")
        VStack(spacing: 4) {
            ForEach(Self.entries(missionsSupported: missionsSupported, pins: pins), id: \.self) { entry in
                if let id = entry.deskID, let pin = pins.first(where: { $0.convoID == id }) {
                    pinEntry(pin)
                } else {
                    fixedEntry(entry)
                }
            }
            Spacer(minLength: 0)
            if let onSearch {
                searchEntry(onSearch)
            }
        }
        .padding(.top, 8)
        .frame(width: Self.width)
        .frame(maxHeight: .infinity)
    }

    /// The accessibility label: the title, then what needs the user, then
    /// unread.
    static func accessibilityLabel(_ title: String, needsYou: Int?, count: Int?, hint: String? = nil) -> String {
        var label = title
        if let needsYou { label += ", \(needsYou) need you" }
        if let count { label += ", \(count) unread" }
        if let hint { label += ", \(hint)" }
        return label
    }

    /// An entry's tooltip: its title, then what its counts mean, since a
    /// bare number does not say. On the Coordinator and the desks the
    /// orange count is the items that chat raised that await the user and
    /// the red one its unread messages; on the other entries the single red
    /// count is what awaits the user there.
    static func tooltip(_ title: String, needsYou: Int?, unread: Int?, hint: String? = nil) -> String {
        var parts = [title]
        if let needsYou { parts.append(needsYou == 1 ? "1 item waiting for you" : "\(needsYou) items waiting for you") }
        if let unread { parts.append("\(unread) unread") }
        if let hint { parts.append(hint) }
        return parts.joined(separator: " — ")
    }

    private func fixedEntry(_ entry: MacNav) -> some View {
        let count = Self.badgeCount(badges, for: entry)
        let needs = Self.badgeCount(needsYou, for: entry)
        return Button { selection = entry } label: {
                    VStack(spacing: 4) {
                        Image(systemName: entry.symbol)
                            .font(.system(size: 22))
                            .frame(height: 28)
                            .overlay(alignment: .top) { Self.countBadges(needsYou: needs, count: count) }
                        Text(entry.title)
                            .font(.caption2)
                            .lineLimit(1)
                            .foregroundStyle(Self.labelInk(selected: selection == entry))
                    }
                    .frame(width: Self.width - 12, height: 56)
                    .background(
                        selection == entry ? Color.accentColor.opacity(0.18) : Color.clear,
                        in: RoundedRectangle(cornerRadius: 8))
                    .foregroundStyle(selection == entry ? Color.accentColor : Color.secondary)
                    .contentShape(RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
                .help(Self.tooltip(entry.title, needsYou: entry == .coordinator ? needs : count,
                                   unread: entry == .coordinator ? count : nil))
                .accessibilityLabel(entry == .coordinator
                                    ? Self.accessibilityLabel(entry.title, needsYou: needs, count: count)
                                    : entry.title + (count.map { ", \($0) need you" } ?? ""))
                .accessibilityAddTraits(selection == entry ? .isSelected : [])
                .accessibilityIdentifier("nav.\(entry.title.lowercased())")
    }

    /// A label's ink. The glyph above it keeps the accent or the system's
    /// secondary colour, which are enough for a shape but under 4.5:1 for
    /// 10 pt text: the label takes the accent as it reads on its own tint,
    /// or the palette's secondary ink.
    static func labelInk(selected: Bool, dimmed: Bool = false) -> Color {
        if selected { return .matronAccentOnTint }
        return dimmed ? Color.secondary.opacity(0.6) : .matronTextSecondary
    }

    /// Search: not one of `MacNav`'s entries (it is a page over whichever
    /// entry is selected), drawn smaller at the foot and tinted while its
    /// page is on screen.
    private func searchEntry(_ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 2) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 15, weight: .medium))
                    .frame(height: 20)
                Text("Search")
                    .font(.caption2)
                    .lineLimit(1)
                    .foregroundStyle(Self.labelInk(selected: searchShown))
            }
            .frame(width: Self.width - 12, height: 40)
            .background(searchShown ? Color.accentColor.opacity(0.18) : Color.clear,
                        in: RoundedRectangle(cornerRadius: 8))
            .foregroundStyle(searchShown ? Color.accentColor : Color.secondary)
            .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .padding(.bottom, 8)
        .help("Search (⌘K)")
        .accessibilityLabel("Search")
        .accessibilityAddTraits(searchShown ? .isSelected : [])
        .accessibilityIdentifier("nav.search")
    }

    /// A pinned desk chat: its glyph, its label beneath (the full label in
    /// the tooltip), the same two badges, and a dot while it offers a
    /// successor. A missing pin is greyed out and opens its page's Move
    /// pin… / Unpin; its menu holds only those two.
    private func pinEntry(_ pin: ConvoPin) -> some View {
        let entry = MacNav.desk(pin.convoID)
        let count = pin.missing ? nil : Self.badgeCount(badges, for: entry)
        let needs = pin.missing ? nil : Self.badgeCount(needsYou, for: entry)
        let hint = pin.missing ? nil : successorHints[pin.convoID]
        let selected = selection == entry
        return Button { selection = entry } label: {
            VStack(spacing: 4) {
                PinGlyph(pin.glyph, size: 28, dimmed: pin.missing)
                    .overlay(alignment: .topTrailing) {
                        if count == nil, hint != nil {
                            Circle().fill(Color.accentColor).frame(width: 9, height: 9).offset(x: 4, y: -3)
                        }
                    }
                    .overlay(alignment: .top) { Self.countBadges(needsYou: needs, count: count) }
                Text(pin.label)
                    .font(.caption2)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .foregroundStyle(Self.labelInk(selected: selected, dimmed: pin.missing))
            }
            .frame(width: Self.width - 12, height: 56)
            .background(selected ? Color.accentColor.opacity(0.18) : Color.clear,
                        in: RoundedRectangle(cornerRadius: 8))
            .foregroundStyle(selected ? Color.accentColor : (pin.missing ? Color.secondary.opacity(0.6) : Color.secondary))
            .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .help(Self.tooltip(pin.label, needsYou: needs, unread: count,
                           hint: pin.missing ? "conversation gone" : hint))
        .contextMenu {
            if let onPinAction {
                MacPinMenu(pin: pin, successorHint: hint, readToggle: readToggles[pin.convoID],
                           onAction: onPinAction)
            }
        }
        .accessibilityLabel(Self.accessibilityLabel(pin.label, needsYou: needs, count: count,
                                                    hint: pin.missing ? "conversation gone" : hint))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("nav.pin.\(pin.convoID)")
    }

    /// A badge's text: the count itself up to 999, as the iPhone tab bar
    /// shows it, then "999+" so a runaway count cannot fill the column.
    static func badgeText(_ count: Int) -> String { count > 999 ? "999+" : "\(count)" }

    /// An entry's counts, for a top-aligned overlay on its glyph: what
    /// needs the user in orange at the leading corner, the red count at
    /// the trailing one, each 8 pt past the glyph's edge. An overlay is
    /// offered only the glyph's width, so each count keeps its own size
    /// (a narrow glyph would wrap a long one onto two lines), and two
    /// counts too long for that width sit side by side, never one over
    /// the other.
    static func countBadges(needsYou: Int?, count: Int?) -> some View {
        HStack(spacing: 2) {
            if let needsYou { countBadge(needsYou, color: .orange) }
            Spacer(minLength: 0)
            if let count { countBadge(count) }
        }
        .padding(.horizontal, -8)
        .offset(y: -6)
    }

    static func countBadge(_ count: Int, color: Color = .red) -> some View {
        Text(badgeText(count))
            .font(.caption2.weight(.semibold))
            .lineLimit(1)
            .foregroundStyle(.white)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .frame(minWidth: 16)
            // After the frame: a frame with only a minimum width shrinks
            // to what it is offered, and would cut the capsule short.
            .fixedSize()
            .background(color, in: Capsule())
    }
}
