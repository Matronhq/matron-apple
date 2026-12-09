import SwiftUI
import MatronModels
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// The card under a secret request's body: Enter secret opens the native
/// sheet, and the browser form stays one tap away.
struct SecretRequestCard: View {
    let host: String
    let onEnter: () -> Void
    let onOpenInBrowser: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { buttons }
                VStack(alignment: .leading, spacing: 8) { buttons }
            }
            Text("Goes straight to \(host). Never through chat or the tracker.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var buttons: some View {
        Button(action: onEnter) { Label("Enter secret", systemImage: "lock.fill").fixedSize() }
            .buttonStyle(.borderedProminent)
            .accessibilityIdentifier("secret-enter")
        Button(action: onOpenInBrowser) { Label("Open in browser", systemImage: "safari").fixedSize() }
            .buttonStyle(.bordered)
            .accessibilityIdentifier("secret-open-browser")
    }
}

/// The native secret entry sheet: a masked field for a single-line value,
/// a monospaced box for a key, certificate or JSON file. Pure: the host's
/// `SecretEntryModel` supplies the phase and the value, and these closures
/// act on it.
///
/// The field turns off autocorrect, suggestions and capitalisation, and is
/// marked privacy-sensitive, so the value is redacted in the app switcher
/// snapshot and never offered to the keyboard's learning.
public struct SecretEntrySheet: View {
    let phase: SecretEntryPhase
    let host: String
    @Binding var value: String
    let canSend: Bool
    let onSend: () -> Void
    let onRetry: () -> Void
    let onCancel: () -> Void
    let onOpenInBrowser: () -> Void

    public init(phase: SecretEntryPhase, host: String, value: Binding<String>, canSend: Bool,
                onSend: @escaping () -> Void, onRetry: @escaping () -> Void,
                onCancel: @escaping () -> Void, onOpenInBrowser: @escaping () -> Void) {
        self.phase = phase; self.host = host; self._value = value; self.canSend = canSend
        self.onSend = onSend; self.onRetry = onRetry; self.onCancel = onCancel; self.onOpenInBrowser = onOpenInBrowser
    }

    @FocusState private var focused: Bool

    public var body: some View {
        #if os(macOS)
        // A Mac sheet has no navigation bar: the title heads the sheet and
        // the buttons sit at its foot, Return sending and Escape cancelling.
        VStack(alignment: .leading, spacing: 0) {
            Text(title)
                .font(.title2.weight(.semibold))
                .padding([.horizontal, .top], 20)
                .padding(.bottom, 4)
            ScrollView {
                VStack(alignment: .leading, spacing: 18) { content }
                    .padding(20)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            HStack {
                Spacer()
                Button(isDone ? "Close" : "Cancel", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                    .disabled(isSending)
                    .accessibilityIdentifier("secret-cancel")
                if showsSend {
                    Button("Send", action: onSend)
                        .keyboardShortcut(.defaultAction)
                        .disabled(!canSend)
                        .accessibilityIdentifier("secret-send")
                }
            }
            .padding(16)
        }
        .frame(minWidth: 480, idealWidth: 520, minHeight: 420, idealHeight: 520)
        .interactiveDismissDisabled(isSending)
        #else
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) { content }
                    .padding(20)
                    .frame(maxWidth: 560, alignment: .leading)
                    .frame(maxWidth: .infinity)
            }
            // Pinned to the bottom of the sheet's safe area, so it rides on
            // top of the keyboard instead of scrolling behind it.
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if showsSend { sendBar }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(isDone ? "Close" : "Cancel", action: onCancel)
                        .disabled(isSending)
                        .accessibilityIdentifier("secret-cancel")
                }
                // Send sits under the field instead, where the thumb
                // and the eye go after pasting.
            }
        }
        // Once Send is pressed the value is on its way; closing the sheet
        // then would hide whether it arrived.
        .interactiveDismissDisabled(isSending)
        #endif
    }

    #if os(iOS)
    private var sendBar: some View {
        VStack(alignment: .leading, spacing: 10) {
            if case .failed(let error, _) = phase {
                // The box's reason can be long: cap the bar's share of the
                // space above the keyboard and let a long one scroll.
                ViewThatFits(in: .vertical) {
                    errorLine(error)
                    ScrollView { errorLine(error).frame(maxWidth: .infinity, alignment: .leading) }
                }
                .frame(maxHeight: 96)
            }
            sendButton
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .frame(maxWidth: 560)
        .frame(maxWidth: .infinity)
        .background(.bar)
    }

    private var sendButton: some View {
        Button(action: onSend) {
            HStack(spacing: 8) {
                if isSending { ProgressView().controlSize(.small) }
                Text(isSending ? "Sending…" : "Send").fontWeight(.semibold)
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
        .disabled(!canSend)
        .accessibilityIdentifier("secret-send")
    }
    #endif

    private var title: String {
        switch phase {
        case .ready(let d), .sending(let d), .failed(_, let d?): return d.label
        case .sent(let label): return label
        default: return "Secret"
        }
    }

    private var isSending: Bool {
        if case .sending = phase { return true }
        return false
    }

    /// Nothing more to do in the sheet: sent, or answered or expired.
    private var isDone: Bool {
        switch phase {
        case .sent: return true
        case .failed(let error, _): return error.isFinal
        default: return false
        }
    }

    private var showsSend: Bool {
        switch phase {
        case .ready, .sending: return true
        case .failed(let error, let d): return d != nil && !error.isFinal
        default: return false
        }
    }

    @ViewBuilder
    private var content: some View {
        switch phase {
        case .loading:
            HStack(spacing: 10) {
                ProgressView()
                Text("Opening the request…").foregroundStyle(.secondary)
            }
        case .locked:
            Label("Unlock with Face ID, Touch ID or your passcode to enter the secret.", systemImage: "lock")
                .fixedSize(horizontal: false, vertical: true)
            Button("Unlock", action: onRetry).buttonStyle(.borderedProminent)
                .accessibilityIdentifier("secret-unlock")
        case .ready(let details):
            form(details, sending: false, error: nil)
        case .sending(let details):
            form(details, sending: true, error: nil)
        case .failed(let error, let details?) where !error.isFinal:
            form(details, sending: false, error: error)
        case .failed(let error, _):
            errorLine(error)
            // Answered or expired: nothing left to try, here or in a browser.
            if !error.isFinal {
                HStack(spacing: 8) {
                    Button("Try again", action: onRetry).buttonStyle(.borderedProminent)
                    Button("Open in browser", action: onOpenInBrowser).buttonStyle(.bordered)
                }
            }
        case .sent:
            Label("Sent. The agent reads it from a file on \(host), which is deleted an hour after the agent is told.",
                  systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("secret-sent")
        }
    }

    @ViewBuilder
    private func form(_ details: SecretRequestDetails, sending: Bool, error: SecretRequestError?) -> some View {
        Label {
            Text("Goes straight to **\(host)**, the box that asked. It never passes through chat or the tracker, and the app keeps no copy.")
                .fixedSize(horizontal: false, vertical: true)
        } icon: { Image(systemName: "lock.shield") }
            .font(.callout)
            .foregroundStyle(.secondary)

        if let context = details.context {
            VStack(alignment: .leading, spacing: 4) {
                Text("Agent’s explanation (not checked by the bridge)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(context)
                    .font(.callout)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
        }

        field(multiline: details.multiline)
            .disabled(sending)

        #if os(iOS)
        // On iPhone and iPad Send is the big button pinned under the content
        // (see `sendBar`); Paste and Clear stay small, beside the field.
        HStack(spacing: 12) {
            pasteAndClear(sending: sending)
            Spacer()
        }
        #else
        HStack(spacing: 12) {
            pasteAndClear(sending: sending)
            Spacer()
            if sending { ProgressView() }
        }
        #endif

        #if os(iOS)
        // On iPhone and iPad a failed send shows in the pinned Send bar,
        // where it stays in view with the keyboard up.
        #else
        if let error { errorLine(error) }
        #endif

        if let expires = details.expiresAt {
            Text("Expires in \(Text(expires, style: .relative)). Only the first answer counts.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        Button("Open in browser instead", action: onOpenInBrowser)
            .font(.footnote)
            .buttonStyle(.borderless)
            .disabled(sending)
    }

    @ViewBuilder
    private func pasteAndClear(sending: Bool) -> some View {
        Button {
            if let pasted = Self.pasteboardString() { value = pasted }
        } label: { Label("Paste", systemImage: "doc.on.clipboard") }
            .buttonStyle(.bordered)
            .disabled(sending)
            .accessibilityIdentifier("secret-paste")
        if !value.isEmpty {
            Button("Clear", role: .destructive) { value = "" }
                .buttonStyle(.bordered)
                .tint(.red)
                .disabled(sending)
        }
    }

    @ViewBuilder
    private func field(multiline: Bool) -> some View {
        Group {
            if multiline {
                TextEditor(text: $value)
                    .font(.system(.footnote, design: .monospaced))
                    .frame(minHeight: 160)
                    .scrollContentBackground(.hidden)
                    .padding(6)
                    .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
                    .accessibilityLabel("Secret value")
            } else {
                SecureField("Paste or type the secret", text: $value)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { if canSend { onSend() } }
            }
        }
        .autocorrectionDisabled()
        #if os(iOS)
        .textInputAutocapitalization(.never)
        .keyboardType(.asciiCapable)
        #endif
        .privacySensitive()
        .focused($focused)
        .onAppear { focused = true }
        .accessibilityIdentifier("secret-field")
    }

    private func errorLine(_ error: SecretRequestError) -> some View {
        Label(error.message, systemImage: error.isFinal ? "xmark.octagon" : "exclamationmark.triangle")
            .foregroundStyle(error.isFinal ? Color.secondary : Color.orange)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("secret-error")
    }

    static func pasteboardString() -> String? {
        #if canImport(UIKit)
        return UIPasteboard.general.string
        #elseif canImport(AppKit)
        return NSPasteboard.general.string(forType: .string)
        #else
        return nil
        #endif
    }
}
