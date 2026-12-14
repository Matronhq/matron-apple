import SwiftUI
import MatronModels
import MatronViewModels

/// What the iPhone's screens and the car's scene need to know about each
/// other. They are separate scenes of one process, and either can be the
/// first, or the only, one connected: the car starts the app with the
/// phone locked in a pocket.
@MainActor
@Observable
final class CarPlayLink {
    static let shared = CarPlayLink()

    /// Voice mode is running on the car's display. One microphone: while
    /// it is, the iPhone offers neither voice mode nor a voice note.
    private(set) var carIsActive = false

    /// Whether the iPhone holds the microphone (a voice note being
    /// recorded, or its own voice mode). Set by the app shell; the car
    /// does not open over it.
    @ObservationIgnored var phoneHoldsMicrophone: () -> Bool = { false }
    /// The app's voice-note session, set by the app shell: notes the car's
    /// voice mode could not send go on its Retry / Discard list.
    @ObservationIgnored weak var voiceNotes: VoiceNoteSession? {
        didSet {
            guard let voiceNotes, !waitingForVoiceNotes.isEmpty else { return }
            let waiting = waitingForVoiceNotes
            waitingForVoiceNotes = []
            for body in waiting { body(voiceNotes) }
        }
    }
    /// Notes handed over before the iPhone's screen set the list up (the
    /// car started the app): given to it when it does.
    @ObservationIgnored private var waitingForVoiceNotes: [@MainActor (VoiceNoteSession) -> Void] = []

    /// Runs `body` with the voice-note list now, or once the iPhone's
    /// screen has set it up.
    func withVoiceNotes(_ body: @escaping @MainActor (VoiceNoteSession) -> Void) {
        if let voiceNotes { body(voiceNotes) } else { waitingForVoiceNotes.append(body) }
    }

    /// The signed-in session, as the iPhone's window last published it.
    /// `nil` before the window has restored one: the car then restores it
    /// itself.
    @ObservationIgnored private(set) var session: UserSession?
    /// Called when the user signs out on the iPhone.
    @ObservationIgnored var onSignedOut: (() -> Void)?
    /// Called when a session appears: a sign-in, or one restored at launch.
    @ObservationIgnored var onSignedIn: (() -> Void)?

    /// The car's scene is in front, whether or not voice mode is running.
    /// While it is, the iPhone going to the background does not start the
    /// app lock's idle countdown.
    @ObservationIgnored var carInFront = false
    /// The iPhone's window is in front (active or inactive, not in the
    /// background). Kept by the window; false while it has none.
    @ObservationIgnored var phoneInFront = false

    func setCarActive(_ active: Bool) {
        if carIsActive != active { carIsActive = active }
    }

    func publish(session: UserSession?) {
        let signedOut = self.session != nil && session == nil
        let signedIn = self.session == nil && session != nil
        self.session = session
        if signedOut { onSignedOut?() }
        if signedIn { onSignedIn?() }
    }
}

/// One microphone between the iPhone and a car's display. The shell tells
/// the car when the iPhone holds it; while voice mode runs on the car, no
/// voice note can be recorded on the iPhone (the same rule the iPhone's
/// own voice mode sets).
struct CarPlayMicrophoneRule: ViewModifier {
    let voiceNotes: VoiceNoteSession
    let nav: AppShellNavigation

    func body(content: Content) -> some View {
        content
            .task {
                CarPlayLink.shared.phoneHoldsMicrophone = { [voiceNotes, nav] in
                    voiceNotes.isRecording || nav.voiceMode != nil
                }
                CarPlayLink.shared.voiceNotes = voiceNotes
                if CarPlayLink.shared.carIsActive { apply(true) }
            }
            .onChange(of: CarPlayLink.shared.carIsActive) { _, active in apply(active) }
    }

    private func apply(_ carIsActive: Bool) {
        // A note still waiting on its permission prompt is not recording
        // yet: it is dropped.
        if carIsActive { voiceNotes.cancel() }
        voiceNotes.isVoiceModeOn = carIsActive
    }
}
