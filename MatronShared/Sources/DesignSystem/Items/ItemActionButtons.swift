import SwiftUI

/// The one-tap answers an agent attached to a tracker item (item action
/// buttons, contract 2026-09-24), drawn under the body card — and the ones
/// attached to a follow-up comment (comment action buttons, contract
/// 2026-10-04), drawn under that comment's card. Tapping one
/// answers exactly as typing its label would. The chosen one is filled
/// and checked and does nothing when tapped again; the others stay
/// tappable so the user can change their mind. Before any answer, the
/// action the agent recommends (`recommended_action`) is tinted with a
/// heavier outline, never filled, so an unanswered question can't look
/// answered; the others are outlined, with the agent's reason muted
/// underneath. With no recommendation every button is outlined. Every button is disabled
/// while the item has a write in flight (`isEnabled` false — a close,
/// say): a tap racing a close would reopen the item it closes.
///
/// Plain SwiftUI buttons, deliberately outside the Mac thread's
/// `SelectableMessageText` cards: they are controls, not selectable text,
/// and a drag across the thread passes over them.
struct ItemActionButtons: View {
    let actions: [String]
    let selected: String?
    /// The action the agent would pick, and its one-line reason. Ignored
    /// once the user has answered, and when it is not one of `actions`.
    var recommended: String? = nil
    var reason: String? = nil
    let isEnabled: Bool
    /// Leads each button's accessibility identifier. A thread can hold
    /// several rows offering the same label; a comment's row passes its
    /// own prefix so each button stays addressable.
    var identifierPrefix = "item-action"
    let onChoose: (String) -> Void

    /// What one button renders as — the whole of the row's logic, so it
    /// is pinned without a view inspector.
    struct ButtonState: Equatable {
        let label: String
        let isChosen: Bool
        /// Marked as the agent's pick: only before any answer.
        var isRecommended = false
        let isEnabled: Bool

        /// How it is drawn. Only the user's answer is filled: a
        /// recommendation is tinted, so an unanswered question never looks
        /// answered.
        var styleKind: ItemActionButtonStyle.Kind {
            isChosen ? .chosen : isRecommended ? .recommended : .plain
        }
    }

    static func states(actions: [String], selected: String?, recommended: String? = nil,
                       isEnabled: Bool) -> [ButtonState] {
        let pick = recommendedLabel(actions: actions, selected: selected, recommended: recommended)
        return actions.map {
            ButtonState(label: $0, isChosen: $0 == selected, isRecommended: $0 == pick, isEnabled: isEnabled)
        }
    }

    /// The label drawn as the agent's pick: the recommendation while the
    /// user has not answered and it is one of the buttons, else `nil`.
    static func recommendedLabel(actions: [String], selected: String?, recommended: String?) -> String? {
        guard selected == nil, let recommended, actions.contains(recommended) else { return nil }
        return recommended
    }

    /// The reason shown under the row: only beside a recommendation that
    /// is drawn.
    static func shownReason(actions: [String], selected: String?, recommended: String?,
                            reason: String?) -> String? {
        guard recommendedLabel(actions: actions, selected: selected, recommended: recommended) != nil else { return nil }
        return reason
    }

    var body: some View {
        // Side by side when the labels fit the measure on one line each,
        // stacked when they don't — four 40-character labels never fit a
        // phone's width, and a stacked label wraps rather than overflow.
        VStack(alignment: .leading, spacing: 6) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { buttons(stacked: false) }
                VStack(alignment: .leading, spacing: 8) { buttons(stacked: true) }
            }
            if let shownReason = Self.shownReason(actions: actions, selected: selected,
                                                  recommended: recommended, reason: reason) {
                Text(shownReason)
                    .font(.footnote)
                    .foregroundStyle(.matronSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("\(identifierPrefix)-reason")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func buttons(stacked: Bool) -> some View {
        ForEach(Self.states(actions: actions, selected: selected, recommended: recommended, isEnabled: isEnabled),
                id: \.label) { state in
            button(state, stacked: stacked)
        }
    }

    @ViewBuilder
    private func button(_ state: ButtonState, stacked: Bool) -> some View {
        if state.isChosen {
            Button {} label: { labelText(Label(state.label, systemImage: "checkmark"), stacked: stacked) }
                .buttonStyle(ItemActionButtonStyle(kind: state.styleKind))
                .disabled(!state.isEnabled)
                .accessibilityAddTraits(.isSelected)
                .accessibilityIdentifier("\(identifierPrefix)-\(state.label)")
        } else {
            Button { onChoose(state.label) } label: { labelText(Text(state.label), stacked: stacked) }
                .buttonStyle(ItemActionButtonStyle(kind: state.styleKind))
                .disabled(!state.isEnabled)
                .accessibilityHint(state.isRecommended ? "Recommended" : "")
                .accessibilityIdentifier("\(identifierPrefix)-\(state.label)")
        }
    }

    /// Side by side, a label keeps its one-line width so `ViewThatFits`
    /// measures the row honestly; stacked, it may wrap to the measure.
    @ViewBuilder
    private func labelText<L: View>(_ label: L, stacked: Bool) -> some View {
        if stacked {
            label.fixedSize(horizontal: false, vertical: true)
        } else {
            label.fixedSize()
        }
    }
}

/// An item answer button: filled with the accent colour (the user's
/// answer), tinted with a heavier accent outline (the agent's pick, still
/// unanswered), or outlined in it (every other choice). One shape and size
/// for all three, so a row of mixed buttons lines up.
struct ItemActionButtonStyle: ButtonStyle {
    enum Kind { case plain, recommended, chosen }
    let kind: Kind
    private var filled: Bool { kind == .chosen }
    @Environment(\.isEnabled) private var isEnabled
    /// Keyboard focus on the Mac: a custom style draws no focus ring of
    /// its own, so this one draws it.
    @Environment(\.isFocused) private var isFocused

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
        return configuration.label
            .font(.body.weight(kind == .plain ? .regular : .semibold))
            .foregroundStyle(filled ? Self.filledLabel : Color.accentColor)
            .padding(.horizontal, Self.horizontalPadding)
            .padding(.vertical, Self.verticalPadding)
            .background {
                switch kind {
                case .chosen:
                    shape.fill(Color.accentColor)
                case .recommended:
                    shape.fill(Color.accentColor.opacity(Self.recommendedTint))
                        .overlay { shape.strokeBorder(Color.accentColor, lineWidth: 2.5) }
                case .plain:
                    shape.strokeBorder(Color.accentColor, lineWidth: 1.5)
                }
            }
            .contentShape(shape)
            .overlay {
                #if os(macOS)
                // Inside the button's own edge, so a host sized to the row
                // never clips it.
                // On a filled button the label's colour, inset from the edge, so
                // it stands out from the accent fill; on an outlined one the
                // system's focus colour.
                // A recommended button's own heavy outline is on its edge,
                // so its ring goes just inside that.
                if isFocused {
                    switch kind {
                    case .chosen:
                        shape.inset(by: 2.5).strokeBorder(Self.filledLabel, lineWidth: 2)
                    case .recommended:
                        shape.inset(by: 3.5).strokeBorder(Color(nsColor: .keyboardFocusIndicatorColor), lineWidth: 2)
                    case .plain:
                        shape.strokeBorder(Color(nsColor: .keyboardFocusIndicatorColor), lineWidth: 2.5)
                    }
                }
                #endif
            }
            .opacity(isEnabled ? (configuration.isPressed ? 0.6 : 1) : 0.4)
    }

    /// The label on a filled button: white, or black on a light accent
    /// colour (a Mac user may pick yellow), as the system's prominent
    /// buttons choose.
    static var filledLabel: Color {
        #if os(macOS)
        return accentIsLight(NSColor.controlAccentColor) ? .black : .white
        #else
        return .white
        #endif
    }

    #if os(macOS)
    /// Whether `color` is light enough that white text on it is hard to
    /// read (relative luminance above 0.6).
    static func accentIsLight(_ color: NSColor) -> Bool {
        guard let rgb = color.usingColorSpace(.sRGB) else { return false }
        func linear(_ c: CGFloat) -> CGFloat { c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        let luminance = 0.2126 * linear(rgb.redComponent) + 0.7152 * linear(rgb.greenComponent)
            + 0.0722 * linear(rgb.blueComponent)
        return luminance > 0.6
    }
    #endif

    /// The accent's share of a recommended button's fill: a light wash,
    /// clearly not the chosen button's solid fill.
    static let recommendedTint = 0.14

    #if os(macOS)
    static let horizontalPadding: CGFloat = 10
    static let verticalPadding: CGFloat = 4
    static let cornerRadius: CGFloat = 7
    #else
    static let horizontalPadding: CGFloat = 12
    static let verticalPadding: CGFloat = 7
    /// A capsule, as the system's bordered buttons are on iOS.
    static let cornerRadius: CGFloat = 999
    #endif
}
