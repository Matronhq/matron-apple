#if DEBUG
import Foundation
import MatronChat
import MatronModels

/// A chat where the user sends an audio file they picked, for the render
/// harnesses. Without `as_file` the bridge took it for a voice note and
/// transcribed it, so it showed as one, words and all; with it, it is the
/// file the user sent.
enum PickedAudioFixture {
    static func items(asFile: Bool) -> [TimelineItem] {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        // What the bridge's transcript turned it into, once it landed.
        let shown: VoiceNoteTranscript? = asFile ? nil
            : .words("Thanks for having me. So the first thing to know about the project is that it started as a side idea.")
        return [
            TimelineItem(id: "1", sender: "@bot:s", timestamp: start,
                         kind: .text(body: "Send me the interview recording and I'll write up the notes.", formattedHTML: nil),
                         isOwn: false, sendState: .sent),
            TimelineItem(id: "2", sender: "@me:s", timestamp: start.addingTimeInterval(60),
                         kind: .file(url: nil, filename: "interview.m4a", caption: "Here it is",
                                     sizeBytes: 4_812_000, expired: false),
                         isOwn: true, sendState: .sent, voiceNote: shown),
        ]
    }
}
#endif
