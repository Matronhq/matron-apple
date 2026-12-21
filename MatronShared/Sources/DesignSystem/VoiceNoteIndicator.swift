import SwiftUI

/// The app-wide voice-note pill: while a note records, it
/// sits on every page with where the note is going, the running time,
/// Cancel and Send; tapping the rest of it returns to that place. After a
/// failed send it turns into a Retry / Discard row, so a note recorded for
/// a conversation that has since gone away is never silently lost.
///
/// Values only — the app shells bind it to `VoiceNoteSession`.
public struct VoiceNoteIndicator: View {
    public enum Mode: Equatable {
        /// The microphone is still coming up: nothing is captured yet,
        /// so there is Cancel but no Send.
        case starting
        case recording(start: Date)
        case sending
        /// `canRetry` false: only Dismiss — nothing is left to send.
        case failed(message: String, canRetry: Bool = true)
    }

    let mode: Mode
    let title: String
    let onOpen: () -> Void
    let onCancel: () -> Void
    let onSend: () -> Void
    /// The input the note records from, shown while it starts and records.
    let microphone: String?

    public init(mode: Mode, title: String, microphone: String? = nil,
                onOpen: @escaping () -> Void,
                onCancel: @escaping () -> Void,
                onSend: @escaping () -> Void) {
        self.mode = mode
        self.title = title
        self.microphone = microphone
        self.onOpen = onOpen
        self.onCancel = onCancel
        self.onSend = onSend
    }

    public var body: some View {
        HStack(spacing: 10) {
            Button(action: onOpen) {
                HStack(spacing: 10) {
                    glyph
                    VStack(alignment: .leading, spacing: 1) {
                        headline
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(.matronSecondary)
                            .lineLimit(isFailed ? 2 : 1)
                            .fixedSize(horizontal: false, vertical: true)
                        if let microphoneLine {
                            Label(microphoneLine, systemImage: "mic.fill")
                                .labelStyle(.titleAndIcon)
                                .font(.caption)
                                .foregroundStyle(.matronSecondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .accessibilityIdentifier("voiceNoteIndicator.microphone")
                        }
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Opens the place this voice note is for")
            .accessibilityIdentifier("voiceNoteIndicator.open")

            switch mode {
            case .starting, .recording:
                Button(action: onCancel) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title2)
                        .foregroundStyle(.matronSecondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Cancel voice note")
                .accessibilityIdentifier("voiceNoteIndicator.cancel")
                Button(action: onSend) {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.title)
                        .foregroundStyle(mode == .starting ? Color.matronSecondaryLabel : Color.accentColor)
                }
                .buttonStyle(.plain)
                .disabled(mode == .starting)
                .accessibilityLabel("Send voice note")
                .accessibilityIdentifier("voiceNoteIndicator.send")
            case .sending:
                ProgressView()
                    .controlSize(.small)
            case .failed(_, let canRetry):
                Button(action: onCancel) { Text(canRetry ? "Discard" : "Dismiss").foregroundStyle(.matronSecondary) }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("voiceNoteIndicator.discard")
                if canRetry {
                    Button("Retry", action: onSend)
                        .buttonStyle(.plain)
                        .foregroundStyle(Color.accentColor)
                        .fontWeight(.semibold)
                        .accessibilityIdentifier("voiceNoteIndicator.retry")
                }
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, 8)
        .padding(.vertical, 6)
        .frame(maxWidth: 480)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(.separator, lineWidth: 0.5))
        .shadow(color: .black.opacity(0.12), radius: 6, y: 2)
    }

    @ViewBuilder private var glyph: some View {
        switch mode {
        case .starting:
            Circle().fill(Color.secondary).frame(width: 10, height: 10)
                .accessibilityHidden(true)
        case .recording:
            Circle().fill(Color.red).frame(width: 10, height: 10)
                .accessibilityHidden(true)
        case .sending:
            Image(systemName: "waveform").foregroundStyle(.matronSecondary)
                .accessibilityHidden(true)
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder private var headline: some View {
        switch mode {
        case .starting:
            Text("Starting microphone…").font(.subheadline.weight(.semibold))
        case .recording(let start):
            HStack(spacing: 6) {
                Text("Recording")
                Text(start, style: .timer).monospacedDigit()
            }
            .font(.subheadline.weight(.semibold))
        case .sending:
            Text("Sending voice note…").font(.subheadline.weight(.semibold))
        case .failed:
            Text("Voice note didn't send").font(.subheadline.weight(.semibold))
        }
    }

    private var isFailed: Bool {
        if case .failed = mode { return true }
        return false
    }

    private var microphoneLine: String? {
        switch mode {
        case .starting, .recording: return microphone.map { "Recording from: \($0)" }
        case .sending, .failed: return nil
        }
    }

    private var subtitle: String {
        switch mode {
        case .starting, .recording, .sending: return "For \(title)"
        case .failed(let message, _): return "\(title): \(message)"
        }
    }
}
