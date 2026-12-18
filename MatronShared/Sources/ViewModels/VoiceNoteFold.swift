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
    /// The voice-note row each folded copy shows in (its first note, for a
    /// copy that covers several), so a jump to the copy lands there.
    var noteForCopy: [String: String] = [:]

    /// How long after a voice note its copy may arrive. The journal's own
    /// pairing (`GET /said`) allows the same.
    static let maxCopyDelay: TimeInterval = 24 * 60 * 60

    /// - Parameter journalWords: what the journal transcribed, per voice-note
    ///   row id, where the app knows it. The bridge copies the journal's
    ///   words verbatim, so a copy that matches a note's journal words
    ///   exactly belongs to that note, whatever the order: two notes sent
    ///   in quick succession, whose copies arrive after both, are told
    ///   apart this way. The order rule covers the rest.
    static func read(_ items: [TimelineItem], journalWords: [String: String] = [:]) -> VoiceNoteFold {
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
            var recent = waiting.filter { item.timestamp.timeIntervalSince($0.timestamp) <= maxCopyDelay }
            // First the paragraphs whose words name their note exactly…
            var pairs: [(note: TimelineItem, words: String)] = []
            var unmatched: [String] = []
            for words in copied {
                if let index = recent.lastIndex(where: { Self.knownWords(of: $0, journalWords) == words }) {
                    pairs.append((recent.remove(at: index), words))
                } else {
                    unmatched.append(words)
                }
            }
            // …then the rest by order, from the most recent waiting notes
            // that have no words of their own to compare.
            let unknown = recent.filter { Self.knownWords(of: $0, journalWords) == nil }
            guard unknown.count >= unmatched.count else { continue }
            pairs += zip(unknown.suffix(unmatched.count), unmatched).map { ($0, $1) }
            for (note, words) in pairs {
                fold.words[note.id] = words
            }
            let paired = Set(pairs.map(\.note.id))
            waiting.removeAll { paired.contains($0.id) }
            fold.hiddenCopyRows.insert(item.id)
            fold.noteForCopy[item.id] = pairs.map(\.note).min { $0.timestamp < $1.timestamp }?.id
        }
        return fold
    }

    /// A note's journal words: the app's lookup, else the words an expired
    /// note carries.
    private static func knownWords(of note: TimelineItem, _ journalWords: [String: String]) -> String? {
        if let words = journalWords[note.id] { return words }
        if case .words(let words)? = note.voiceNote { return words }
        return nil
    }
}
