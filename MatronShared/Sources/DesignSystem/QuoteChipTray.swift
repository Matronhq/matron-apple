import SwiftUI
import MatronModels

/// The quotes waiting above the message bar (reply with a quote), one chip
/// each, stacked oldest first: the reply glyph, who and when, the start of
/// the quoted text, and a ✕. Shared by both apps, in the attachment tray's
/// chip look. Empty by design when there are none.
public struct QuoteChipTray: View {
    private let quotes: [ChatQuote]
    private let lineLimit: Int
    private let onRemove: (ChatQuote) -> Void

    /// `lineLimit`: how many lines of quoted text a chip shows (one on a
    /// phone, two on a Mac).
    public init(quotes: [ChatQuote], lineLimit: Int, onRemove: @escaping (ChatQuote) -> Void) {
        self.quotes = quotes
        self.lineLimit = lineLimit
        self.onRemove = onRemove
    }

    public var body: some View {
        if !quotes.isEmpty {
            VStack(spacing: 6) {
                ForEach(quotes) { quote in
                    QuoteChip(quote: quote, lineLimit: lineLimit) { onRemove(quote) }
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)
            .accessibilityIdentifier("composer.quotes")
        }
    }
}

/// One waiting quote.
struct QuoteChip: View {
    let quote: ChatQuote
    let lineLimit: Int
    let onRemove: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "arrowshape.turn.up.left")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.tint)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 2) {
                Text("\(quote.label) · \(quote.time)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Text(Self.preview(quote.text))
                    .font(.footnote)
                    .lineLimit(lineLimit)
                    .truncationMode(.tail)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            Button(action: onRemove) {
                Image(systemName: "xmark.circle.fill")
                    .font(.body)
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Remove quote")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Color.matronCodeBg)
        .overlay(alignment: .leading) {
            // The quote bar, as a sent quote shows in the timeline.
            Rectangle().fill(Color.accentColor).frame(width: 3)
        }
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Quote from \(quote.label), \(quote.time): \(quote.text)")
        .accessibilityAction(named: "Remove quote", onRemove)
    }

    /// The chip shows the quote as one run of text: its line breaks would
    /// waste the few lines it has.
    static func preview(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline).joined(separator: " ")
    }
}
