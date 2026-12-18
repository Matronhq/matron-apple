import Foundation
import MatronChat

/// Pairs each of the bridge's "[Voice note transcription]: …" copies with
/// the voice note it repeats, so the words show in the note's own bubble
/// and the copy is not drawn on its own.
///
/// The copy names no note, so the pairing goes by order. The bridge posts a
/// copy once the words reach the agent: straight after the note, or, while
/// the agent is busy, at the end of the turn, with one paragraph per note
/// queued during it, in the order they were sent. A note whose words never
/// arrive (an empty recording, a failed transcription) gets no copy at all.
/// So each copy takes the most recent notes before it that have no words
/// yet: as many as it has paragraphs, matched in order. Taking the most
/// recent ones, rather than the oldest, keeps a note that never got a copy
/// from stealing the next note's words.
///
/// A copy is folded only when every paragraph found its note. One whose
/// note is above the loaded history, or more than a day older than it,
/// stays a message of its own, as it always was.
///
/// The copy itself stays in the journal unchanged: agents, search and the
/// journal's "did the user say this" check all still read it.
struct VoiceNoteFold: Equatable {
    /// Ids of the copy rows folded into a voice note.
    var hiddenCopyRows: Set<String> = []
    /// The copied words per voice-note row id.
    var words: [String: String] = [:]

    /// How long after a voice note its copy may arrive. The journal's own
    /// pairing (`GET /said`) allows the same.
    static let maxCopyDelay: TimeInterval = 24 * 60 * 60

    static func read(_ items: [TimelineItem]) -> VoiceNoteFold {
        var fold = VoiceNoteFold()
        // Voice notes not yet paired with a copy, oldest first.
        var waiting: [TimelineItem] = []
        for item in items {
            if item.isOwn {
                // A note whose audio expired carries the journal's words
                // already, but it got its copy too: it waits like any other.
                if item.voiceNote != nil, case .file = item.kind {
                    waiting.append(item)
                }
                continue
            }
            guard case .text(let body, _) = item.kind, !item.isEphemeralStreamingPlaceholder,
                  let copied = VoiceNoteTranscript.copiedWords(body)
            else { continue }
            let recent = waiting.filter { item.timestamp.timeIntervalSince($0.timestamp) <= maxCopyDelay }
            guard recent.count >= copied.count else { continue }
            let notes = recent.suffix(copied.count)
            for (note, words) in zip(notes, copied) {
                fold.words[note.id] = words
            }
            let paired = Set(notes.map(\.id))
            waiting.removeAll { paired.contains($0.id) }
            fold.hiddenCopyRows.insert(item.id)
        }
        return fold
    }
}
