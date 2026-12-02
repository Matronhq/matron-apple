import XCTest
import MatronModels

/// The journal's media reaper deletes old attachments when a user nears
/// their quota and marks the entry `expired: true`, keeping its other
/// fields. The apps must read that, or the thread waits on a file that
/// will never load.
final class TrackerAttachmentExpiredTests: XCTestCase {
    func testExpiredParsesAndRoundTrips() throws {
        let a = try XCTUnwrap(TrackerAttachment(json: ["blob_ref": "b1", "mime": "image/png", "name": "p.png", "size": 10,
                                                       "width": 20, "height": 30, "expired": true]))
        XCTAssertTrue(a.isExpired)
        XCTAssertEqual(a.pixelSize, CGSize(width: 20, height: 30), "an expired image keeps its box")
        XCTAssertEqual(try XCTUnwrap(TrackerAttachment(json: a.json)), a)
        let decoded = try JSONDecoder().decode(TrackerAttachment.self, from: JSONEncoder().encode(a))
        XCTAssertTrue(decoded.isExpired)
    }

    func testALiveAttachmentIsNotExpired() throws {
        let a = try XCTUnwrap(TrackerAttachment(json: ["blob_ref": "b1", "mime": "image/png", "name": "p.png", "size": 10]))
        XCTAssertFalse(a.isExpired)
        XCTAssertNil(a.json["expired"], "a new comment's attachments never carry the flag")
    }

    /// The reaper kept the small preview of an expired image: the thread
    /// shows it instead of "Expired".
    func testAKeptPreviewParsesAndRoundTrips() throws {
        let a = try XCTUnwrap(TrackerAttachment(json: ["blob_ref": "b1", "mime": "image/png", "name": "p.png", "size": 10,
                                                       "expired": true, "preview_kept": true]))
        XCTAssertTrue(a.isExpired)
        XCTAssertTrue(a.hasKeptPreview)
        XCTAssertEqual(try XCTUnwrap(TrackerAttachment(json: a.json)), a)
        let decoded = try JSONDecoder().decode(TrackerAttachment.self, from: JSONEncoder().encode(a))
        XCTAssertTrue(decoded.hasKeptPreview)
    }

    /// The flag means nothing on a live attachment or on a file that is
    /// not an image.
    func testOnlyAnExpiredImageHasAKeptPreview() throws {
        let live = try XCTUnwrap(TrackerAttachment(json: ["blob_ref": "b1", "mime": "image/png", "name": "p.png", "size": 10,
                                                          "preview_kept": true]))
        XCTAssertFalse(live.hasKeptPreview)
        let pdf = try XCTUnwrap(TrackerAttachment(json: ["blob_ref": "b2", "mime": "application/pdf", "name": "d.pdf", "size": 10,
                                                         "expired": true, "preview_kept": true]))
        XCTAssertFalse(pdf.hasKeptPreview)
        let plain = try XCTUnwrap(TrackerAttachment(json: ["blob_ref": "b3", "mime": "image/png", "name": "p.png", "size": 10,
                                                           "expired": true]))
        XCTAssertFalse(plain.hasKeptPreview)
        XCTAssertNil(plain.json["preview_kept"])
    }

    /// Attachments the app stored before the field existed still decode.
    func testAnAttachmentStoredWithoutTheFieldDecodes() throws {
        let stored = #"{"blobRef":"b1","mime":"image/png","name":"p.png","size":10}"#
        let a = try JSONDecoder().decode(TrackerAttachment.self, from: Data(stored.utf8))
        XCTAssertFalse(a.isExpired)
    }
}
