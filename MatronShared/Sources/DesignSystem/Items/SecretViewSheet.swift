import SwiftUI
import UniformTypeIdentifiers
import MatronModels
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// The card under a shared secret's title: View secret asks for Face ID or
/// Touch ID and opens the value in a sheet.
struct SecretViewCard: View {
    let host: String
    let onView: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button(action: onView) { Label("View secret", systemImage: "lock.open.fill").fixedSize() }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("secret-view")
            Text("Face ID or Touch ID approves it, and \(host) sends it straight to this device. Never through chat or the tracker.")
                .font(.footnote)
                .foregroundStyle(.matronSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The View secret sheet: the value in a monospaced box, with Copy and, for
/// a shared file, Save to Files. Pure: the host's `SecretViewModel` supplies
/// the phase, and these closures act on it.
///
/// The value is marked privacy-sensitive, so it is redacted in the app
/// switcher snapshot, and a copy goes to this device's pasteboard only.
public struct SecretViewSheet: View {
    let phase: SecretViewPhase
    let host: String
    let onRetry: () -> Void
    let onClose: () -> Void

    @State private var copied = false
    @State private var exporting = false

    public init(phase: SecretViewPhase, host: String, onRetry: @escaping () -> Void, onClose: @escaping () -> Void) {
        self.phase = phase; self.host = host; self.onRetry = onRetry; self.onClose = onClose
    }

    public var body: some View {
        #if os(macOS)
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
                Button("Close", action: onClose)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("secret-view-close")
            }
            .padding(16)
        }
        .frame(minWidth: 480, idealWidth: 520, minHeight: 360, idealHeight: 460)
        .modifier(SaveToFiles(phase: phase, exporting: $exporting))
        #else
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) { content }
                    .padding(20)
                    .frame(maxWidth: 560, alignment: .leading)
                    .frame(maxWidth: .infinity)
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close", action: onClose)
                        .accessibilityIdentifier("secret-view-close")
                }
            }
        }
        .modifier(SaveToFiles(phase: phase, exporting: $exporting))
        #endif
    }

    private var title: String {
        if case .shown(let value) = phase { return value.label }
        return "Secret"
    }

    @ViewBuilder
    private var content: some View {
        switch phase {
        case .loading:
            HStack(spacing: 10) {
                ProgressView()
                Text("Opening the secret…").foregroundStyle(.matronSecondary)
            }
            note
        case .shown(let value):
            shown(value)
        case .cancelled:
            Label("Nothing was sent. Approve with Face ID or Touch ID to see the secret.", systemImage: "lock")
                .fixedSize(horizontal: false, vertical: true)
            Button("View secret", action: onRetry).buttonStyle(.borderedProminent)
                .accessibilityIdentifier("secret-view-retry")
        case .cleared(let oneTime):
            Label(oneTime
                  ? "Hidden when Matron left the screen. This secret opened once, so ask the agent to share it again if you still need it."
                  : "Hidden when Matron left the screen.",
                  systemImage: "eye.slash")
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("secret-view-cleared")
            if !oneTime {
                Button("View again", action: onRetry).buttonStyle(.borderedProminent)
            }
        case .failed(let error):
            Label(error.message, systemImage: error.isFinal ? "xmark.octagon" : "exclamationmark.triangle")
                .foregroundStyle(error.isFinal ? Color.matronSecondaryLabel : Color.orange)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("secret-view-error")
            if !error.isFinal {
                Button("Try again", action: onRetry).buttonStyle(.borderedProminent)
            }
        }
    }

    private var note: some View {
        Label {
            Text("**\(host)** checks your approval and sends the secret to this device only. It never passes through chat or the tracker, and the app keeps no copy.")
                .fixedSize(horizontal: false, vertical: true)
        } icon: { Image(systemName: "lock.shield") }
            .font(.callout)
            .foregroundStyle(.matronSecondary)
    }

    @ViewBuilder
    private func shown(_ value: SecretViewValue) -> some View {
        ScrollView(.vertical) {
            Text(verbatim: value.content)
                .font(.system(.footnote, design: .monospaced))
                // Not selectable: the system's Copy, Share and drag would
                // put it on the shared clipboard with no time limit. Copy
                // below is the one way out.
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
        }
        .frame(minHeight: 60, maxHeight: 280)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
        .privacySensitive()
        .accessibilityIdentifier("secret-view-value")

        HStack(spacing: 12) {
            Button {
                Self.copy(value.content)
                copied = true
            } label: { Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc") }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("secret-view-copy")
            if value.filename != nil {
                Button { exporting = true } label: { Label("Save to Files", systemImage: "square.and.arrow.down") }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("secret-view-save")
            }
            Spacer()
        }

        Text("Wiped from this device when you close this sheet or leave the app. A copy stays on this device’s clipboard only, for two minutes.")
            .font(.footnote)
            .foregroundStyle(.matronSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// Copies to this device's pasteboard only: not to Universal Clipboard,
    /// and on the iPhone gone after two minutes. On the Mac it is marked
    /// concealed, so clipboard managers that honour the mark skip it.
    static func copy(_ text: String) {
        #if canImport(UIKit)
        UIPasteboard.general.setItems([[UTType.plainText.identifier: text]],
                                      options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(120)])
        #elseif canImport(AppKit)
        let board = NSPasteboard.general
        board.clearContents()
        board.declareTypes([.string, Self.concealedType], owner: nil)
        board.setString(text, forType: .string)
        board.setString("", forType: Self.concealedType)
        let count = board.changeCount
        DispatchQueue.main.asyncAfter(deadline: .now() + 120) {
            // Only if nothing else was copied since.
            if NSPasteboard.general.changeCount == count { NSPasteboard.general.clearContents() }
        }
        #endif
    }

    #if canImport(AppKit) && !canImport(UIKit)
    static let concealedType = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
    #endif
}

/// Save to Files for a shared file: the system's save panel, written
/// straight to where the user picks.
private struct SaveToFiles: ViewModifier {
    let phase: SecretViewPhase
    @Binding var exporting: Bool

    func body(content: Content) -> some View {
        if case .shown(let value) = phase, let filename = value.filename {
            content.fileExporter(isPresented: $exporting, document: SecretFileDocument(text: value.content),
                                 contentType: .data, defaultFilename: filename) { _ in }
        } else {
            content
        }
    }
}

/// The value as a file, for the save panel. Not kept anywhere else.
struct SecretFileDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.data] }
    let text: String

    init(text: String) { self.text = text }

    init(configuration: ReadConfiguration) throws {
        text = configuration.file.regularFileContents.flatMap { String(data: $0, encoding: .utf8) } ?? ""
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(text.utf8))
    }
}

/// The button on the notice a box files when it had to share a secret as a
/// plain link: it opens Settings ▸ Approval keys.
struct ApprovalKeySetupNoticeButton: View {
    let onSetUp: () -> Void

    var body: some View {
        Button(action: onSetUp) {
            Label(ApprovalKeySetupNotice.buttonTitle, systemImage: "lock.shield").fixedSize()
        }
        .buttonStyle(.borderedProminent)
        .accessibilityIdentifier("approval-key-setup")
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
