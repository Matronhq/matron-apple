import SwiftUI
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// The confirm sheet for a signed approval: what is being approved, the
/// button, and every line of the subject exactly as it will be signed,
/// above the button that asks for Face ID or Touch ID.
///
/// Pure: plain values and closures, so both apps host it and it renders in
/// tests without a key.
public struct ApprovalConfirmView: View {
    public struct Model: Equatable {
        /// The item's number as text ("#7"), when the approval is a tap or
        /// a consent item.
        public var reference: String?
        /// The item's title, or the account action.
        public var headline: String
        /// The button being pressed, for a tap or a consent answer.
        public var button: String?
        /// The question's words, or a spawn's task in full.
        public var detail: String?
        /// A box the request is sent to (unlock, clear lockdown, start).
        public var box: String?
        /// The subject's lines, key and value, in the order they are signed.
        public var subject: [Line]
        /// "Face ID" or "Touch ID".
        public var method: String
        /// The fingerprint of the key that signs.
        public var fingerprint: String
        /// This device's key is re-attached first: the system asks twice.
        public var attachesFirst: Bool
        /// The sheet confirms an agent's own step-up question, not a
        /// request the journal raised: labelled as such above the headline.
        public var isAgentQuestion: Bool
        public var isSigning: Bool
        public var error: String?

        public struct Line: Equatable, Identifiable {
            public var key: String
            public var value: String
            public var id: String { key }
            public init(key: String, value: String) { self.key = key; self.value = value }
        }

        public init(reference: String? = nil, headline: String, button: String? = nil, detail: String? = nil,
                    box: String? = nil, subject: [Line], method: String, fingerprint: String,
                    attachesFirst: Bool = false, isAgentQuestion: Bool = false, isSigning: Bool = false,
                    error: String? = nil) {
            self.reference = reference; self.headline = headline; self.button = button; self.detail = detail
            self.box = box; self.subject = subject; self.method = method; self.fingerprint = fingerprint
            self.attachesFirst = attachesFirst; self.isAgentQuestion = isAgentQuestion; self.isSigning = isSigning; self.error = error
        }
    }

    public let model: Model
    public let onConfirm: () -> Void
    public let onCancel: () -> Void

    public init(model: Model, onConfirm: @escaping () -> Void, onCancel: @escaping () -> Void) {
        self.model = model
        self.onConfirm = onConfirm
        self.onCancel = onCancel
    }

    public static let title = "Approve with your key"
    public static let agentQuestionTitle = "An agent's question"
    public static let agentQuestionNote = "An agent asked you to confirm this. It is not a Matron approval request."

    public var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    header
                    if let detail = model.detail, !detail.isEmpty { detailBlock(detail) }
                    subjectBlock
                    if model.attachesFirst {
                        note("This device signed in again since its key was added, so the key is re-attached first. \(model.method) is asked twice.",
                             systemImage: "arrow.triangle.2.circlepath")
                    }
                    if let error = model.error {
                        note(error, systemImage: "exclamationmark.triangle.fill", tint: .red)
                            .accessibilityIdentifier("approval.error")
                    }
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            footer
        }
        .accessibilityIdentifier("approval.confirm")
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(Self.title, systemImage: "lock.shield")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.matronSecondary)
            if model.isAgentQuestion { agentQuestionBanner }
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                if let reference = model.reference {
                    Text(reference)
                        .font(.title3.monospacedDigit())
                        .foregroundStyle(.matronSecondary)
                }
                Text(model.headline)
                    .font(.title3.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let button = model.button {
                HStack(spacing: 6) {
                    Text("Button")
                        .foregroundStyle(.matronSecondary)
                    Text(button)
                        .fontWeight(.semibold)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(Color.accentColor.opacity(0.18), in: Capsule())
                }
                .font(.subheadline)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("approval.button")
            }
        }
    }

    private var agentQuestionBanner: some View {
        VStack(alignment: .leading, spacing: 2) {
            Label(Self.agentQuestionTitle, systemImage: "person.crop.circle.badge.questionmark")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.orange)
            Text(Self.agentQuestionNote)
                .font(.footnote)
                .foregroundStyle(.matronSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("approval.agentQuestion")
    }

    /// `text` with a break allowed after every character of a long unbroken
    /// run (a hash, an id, a path). Left alone, the text system hyphenates
    /// such a run where it wraps, and a hyphen that was never signed would
    /// appear inside the value. The added characters are zero-width: the
    /// text reads exactly as signed.
    static func breakable(_ text: String, longerThan limit: Int = 16) -> String {
        var out = ""
        var run = ""
        func flush() {
            if run.count > limit {
                out += run.map(String.init).joined(separator: "\u{200B}")
            } else {
                out += run
            }
            run = ""
        }
        for character in text {
            if character.isWhitespace {
                flush()
                out.append(character)
            } else {
                run.append(character)
            }
        }
        flush()
        return out
    }

    private func copyMenu(_ value: String) -> some View {
        Button("Copy") {
            #if os(iOS)
            UIPasteboard.general.string = value
            #else
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(value, forType: .string)
            #endif
        }
    }

    private func detailBlock(_ detail: String) -> some View {
        Text(verbatim: Self.breakable(detail))
            .font(.callout)
            .contextMenu { copyMenu(detail) }
            .accessibilityLabel(Text(verbatim: detail))
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(Color.secondary.opacity(0.10), in: RoundedRectangle(cornerRadius: 10))
            .accessibilityIdentifier("approval.detail")
    }

    private var subjectBlock: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("What you are signing")
                .font(.subheadline.weight(.semibold))
            if model.subject.isEmpty {
                Text("Nothing beyond the item and the button above.")
                    .font(.callout)
                    .foregroundStyle(.matronSecondary)
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(model.subject.enumerated()), id: \.element.id) { index, line in
                        if index > 0 { Divider() }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: Self.breakable(line.key))
                                .font(.caption.monospaced())
                                .foregroundStyle(.matronSecondary)
                            Text(verbatim: line.value.isEmpty ? "(empty)" : Self.breakable(line.value))
                                .font(.callout.monospaced())
                                .foregroundStyle(line.value.isEmpty ? AnyShapeStyle(.matronSecondary) : AnyShapeStyle(.primary))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .contextMenu { copyMenu(line.value) }
                        .accessibilityLabel(Text(verbatim: "\(line.key): \(line.value)"))
                        .padding(.vertical, 8)
                        .padding(.horizontal, 12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityElement(children: .combine)
                    }
                }
                .background(Color.secondary.opacity(0.10), in: RoundedRectangle(cornerRadius: 10))
                .accessibilityIdentifier("approval.subject")
            }
            if let box = model.box {
                Text("Sent to \(box), which checks the signature against the keys pinned on it.")
                    .font(.footnote)
                    .foregroundStyle(.matronSecondary)
            }
        }
    }

    private func note(_ text: String, systemImage: String, tint: Color = .matronSecondaryLabel) -> some View {
        Label {
            Text(text).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: systemImage)
        }
        .font(.footnote)
        .foregroundStyle(tint)
    }

    private var footer: some View {
        VStack(spacing: 10) {
            Button(action: onConfirm) {
                HStack(spacing: 8) {
                    if model.isSigning {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: model.method == "Face ID" ? "faceid" : "touchid")
                    }
                    Text(model.isSigning ? "Waiting for \(model.method)…" : "Confirm with \(model.method)")
                        .fontWeight(.semibold)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(model.isSigning)
            .keyboardShortcut(.defaultAction)
            .accessibilityIdentifier("approval.confirmButton")

            HStack {
                Text("Signed by this device's key \(model.fingerprint)")
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(.matronSecondary)
                Spacer()
                Button("Cancel", role: .cancel, action: onCancel)
                    .keyboardShortcut(.cancelAction)
                    .disabled(model.isSigning)
                    .accessibilityIdentifier("approval.cancelButton")
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }
}
