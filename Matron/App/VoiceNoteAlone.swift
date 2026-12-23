import Foundation
import MatronModels
import MatronViewModels
import MatronVoice

/// Sending a kept voice note on its own, as voice mode sends it: uploaded
/// and posted to its place directly, not through the place's reply box,
/// which would send a draft left there along with it.
enum VoiceNoteAlone {
    static func deliver(sender: any VoiceSending, to target: VoiceModeEngine.SendTarget) -> VoiceNoteSession.Deliver {
        { url, _ in
            do {
                let data = try Data(contentsOf: url)
                let ref = try await sender.upload(data)
                try await sender.sendVoiceNote(blobRef: ref, size: data.count, to: target)
                return nil
            } catch {
                return "Not sent: \(error.localizedDescription)"
            }
        }
    }

    static func sendTarget(_ kind: VoiceNoteSession.Target.Kind) -> VoiceModeEngine.SendTarget {
        switch kind {
        case .conversation(let id): .conversation(id)
        case .item(let id): .item(id)
        }
    }
}

@MainActor
extension AppDependencies {
    /// Retry after a relaunch for a note voice mode couldn't send: still
    /// the note alone (`VoiceNoteSession.Delivery.noteAlone`).
    func voiceNoteAloneDeliverer(for session: UserSession) -> (VoiceNoteSession.Target) -> VoiceNoteSession.Deliver {
        let sender = voiceSender(for: session)
        return { target in VoiceNoteAlone.deliver(sender: sender, to: VoiceNoteAlone.sendTarget(target.kind)) }
    }
}
