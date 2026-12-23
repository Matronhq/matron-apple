import XCTest
import MatronModels
@testable import MatronChat

/// Which rows are voice notes: the user's own recorded audio, never a
/// picked audio file or someone else's.
final class JournalTimelineMapperVoiceNoteTests: XCTestCase {
    func testTheMapperMarksOwnRecordedAudioOnly() {
        XCTAssertEqual(JournalTimelineMapper.voiceNoteTranscript(
            payload: ["content_type": "audio/mp4"], isOwn: true), VoiceNoteTranscript.none)
        XCTAssertNil(JournalTimelineMapper.voiceNoteTranscript(payload: ["content_type": "audio/mp4"], isOwn: false))
        XCTAssertNil(JournalTimelineMapper.voiceNoteTranscript(
            payload: ["content_type": "audio/mp4", "as_file": true], isOwn: true))
        XCTAssertNil(JournalTimelineMapper.voiceNoteTranscript(payload: ["content_type": "image/png"], isOwn: true))
        XCTAssertEqual(JournalTimelineMapper.voiceNoteTranscript(
            payload: ["content_type": "audio/mp4", "expired": true, "transcript": " Kept. "], isOwn: true),
            .words("Kept."))
    }
}
