import Foundation

extension JournalAPI {
    /// The words of a voice note the journal transcribed at upload
    /// (`GET /media/:id/transcript?wait=N`, `wait` at most 30 seconds):
    /// `{status: none|pending|done|failed, transcript?}`. `nil` for
    /// anything but `done` with words: a journal with transcription off
    /// (`none`), one still working (`pending` after the wait), a failure,
    /// or a journal that predates the route (404).
    public func mediaTranscript(blobRef: String, waitSeconds: Int) async throws -> String? {
        if case .done(let words) = try await mediaTranscriptStatus(blobRef: blobRef, waitSeconds: waitSeconds) {
            return words
        }
        return nil
    }

    /// Where the journal is with a voice note's words.
    public enum MediaTranscriptStatus: Equatable, Sendable {
        /// Transcribed, with words.
        case done(String)
        case pending
        /// No words coming: transcription off (`none`), `failed`, a `done`
        /// with no words, or a journal that predates the route (404).
        case unavailable
        /// The request did not get an answer (a 5xx, an auth hiccup): worth
        /// asking again later.
        case unanswered
    }

    /// The same request as `mediaTranscript`, keeping `pending` apart from
    /// the rest, for a caller that shows "Transcribing…" meanwhile.
    public func mediaTranscriptStatus(blobRef: String, waitSeconds: Int) async throws -> MediaTranscriptStatus {
        let (data, response) = try await rawRequest(
            path: "/media/\(Self.pathSegment(blobRef))/transcript", method: "GET", body: nil,
            query: [URLQueryItem(name: "wait", value: String(max(0, min(30, waitSeconds))))])
        if response.statusCode == 404 { return .unavailable }
        guard response.statusCode == 200,
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return .unanswered }
        switch obj["status"] as? String {
        case "done":
            guard let transcript = (obj["transcript"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !transcript.isEmpty
            else { return .unavailable }
            return .done(transcript)
        case "pending":
            return .pending
        default:
            return .unavailable
        }
    }
}
