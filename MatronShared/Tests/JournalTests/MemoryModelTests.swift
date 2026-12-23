import XCTest
import MatronModels

final class MemoryModelTests: XCTestCase {
    static let memoryJSON: [String: Any] = [
        "id": "me_0123456789abcdef", "user_id": 1, "name": "avoid-atlas-and-birch", "type": "feedback",
        "scope": "repo:web-app,box:box-a",
        "description": "Never start sessions on atlas or birch.", "body": "**Why:** reserved.",
        "origin_convo_id": NSNull(), "origin_device_id": NSNull(), "origin_private": false,
        "created_by": "agent", "updated_by": "user",
        "created_at": 1_790_550_000_000, "updated_at": 1_790_560_000_000,
    ]

    func testDecodesEveryField() throws {
        let memory = try XCTUnwrap(Memory(json: Self.memoryJSON))
        XCTAssertEqual(memory.id, "me_0123456789abcdef")
        XCTAssertEqual(memory.name, "avoid-atlas-and-birch")
        XCTAssertEqual(memory.type, .feedback)
        XCTAssertEqual(memory.scope, "repo:web-app,box:box-a")
        XCTAssertEqual(memory.description, "Never start sessions on atlas or birch.")
        XCTAssertEqual(memory.body, "**Why:** reserved.")
        XCTAssertEqual(memory.createdBy, .agent)
        XCTAssertEqual(memory.updatedBy, .user)
        XCTAssertEqual(memory.createdAt, Date(timeIntervalSince1970: 1_790_550_000))
        XCTAssertEqual(memory.updatedAt, Date(timeIntervalSince1970: 1_790_560_000))
    }

    func testRowsMissingAKeyFieldOrWithAnUnknownTypeDoNotDecode() {
        for key in ["id", "name", "type", "description", "created_at", "updated_at"] {
            var json = Self.memoryJSON
            json.removeValue(forKey: key)
            XCTAssertNil(Memory(json: json), "decoded without \(key)")
        }
        var json = Self.memoryJSON
        json["type"] = "secret"
        XCTAssertNil(Memory(json: json))
    }

    /// A journal from before scopes sends none: every memory was global.
    func testAbsentScopeDecodesGlobal() throws {
        var json = Self.memoryJSON
        json.removeValue(forKey: "scope")
        XCTAssertEqual(try XCTUnwrap(Memory(json: json)).scope, "global")
    }

    func testScopePartsAndWords() {
        XCTAssertEqual(MemoryScope.parts("global"), ["global"])
        XCTAssertEqual(MemoryScope.parts(""), ["global"])
        XCTAssertEqual(MemoryScope.parts("coordinator,repo:web-app"), ["coordinator", "repo:web-app"])
        XCTAssertEqual(MemoryScope.joined([]), "global")
        XCTAssertEqual(MemoryScope.joined(["coordinator", "box:box-a"]), "coordinator,box:box-a")
        XCTAssertEqual(MemoryScope.summary("global"), "Every session")
        XCTAssertEqual(MemoryScope.summary("coordinator,repo:web-app,box:box-a"),
                       "Coordinator, repo web-app, box box-a")
        XCTAssertEqual(MemoryScope.symbol("global"), "globe")
        XCTAssertEqual(MemoryScope.symbol("coordinator"), "person.crop.circle")
        XCTAssertEqual(MemoryScope.symbol("repo:a,repo:b"), "folder")
        XCTAssertEqual(MemoryScope.symbol("box:a"), "desktopcomputer")
        XCTAssertEqual(MemoryScope.symbol("repo:a,box:b"), "square.stack")
    }

    /// The journal's `validScope`, case by case.
    func testScopeRuleMatchesTheJournal() {
        for good in ["global", "coordinator", "repo:web-app", "box:Box_1.a", "repo:a,repo:b,box:c,coordinator",
                     "repo:" + String(repeating: "a", count: 123)] {
            XCTAssertNil(MemoryScope.error(good), good)
        }
        for bad in ["everyone", "repo:", "repo:a b", "repo:a,", "repo:a, repo:b", "desk:a", "global,coordinator",
                    "repo:a,repo:A", "repo:" + String(repeating: "a", count: 124),
                    (1...9).map { "repo:r\($0)" }.joined(separator: ",")] {
            XCTAssertNotNil(MemoryScope.error(bad), bad)
        }
        XCTAssertNil(MemoryRules.formError(name: "a", description: "d", body: "", scope: "box:box-a"))
        XCTAssertNotNil(MemoryRules.formError(name: "a", description: "d", body: "", scope: "box:"))
    }

    func testAbsentBodyDecodesEmpty() throws {
        var json = Self.memoryJSON
        json.removeValue(forKey: "body")
        XCTAssertEqual(try XCTUnwrap(Memory(json: json)).body, "")
    }

    func testTypeLabelsAreTheWebTrackersWords() {
        XCTAssertEqual(MemoryType.user.label, "About you")
        XCTAssertEqual(MemoryType.feedback.label, "How to work")
        XCTAssertEqual(MemoryType.project.label, "Project")
        XCTAssertEqual(MemoryType.reference.label, "Reference")
        XCTAssertEqual(MemoryType.pickerOrder.first, .feedback, "the journal's default on create leads the picker")
        XCTAssertEqual(Set(MemoryType.pickerOrder), Set(MemoryType.allCases))
    }

    // MARK: - Validation, mirroring the journal's src/memories.js

    func testNameRule() {
        for good in ["a", "0", "avoid-atlas", "a-", "fable-maxed-boxes-can-use-opus", String(repeating: "a", count: 64)] {
            XCTAssertTrue(MemoryRules.isValidName(good), good)
        }
        for bad in ["", "-a", "Avoid", "avoid_eric", "avoid atlas", "é", "a.b", String(repeating: "a", count: 65)] {
            XCTAssertFalse(MemoryRules.isValidName(bad), bad)
        }
    }

    func testFormErrorOrderAndMessages() {
        let ok = (name: "avoid-atlas", description: "Never start sessions on atlas.", body: "")
        XCTAssertNil(MemoryRules.formError(name: ok.name, description: ok.description, body: ok.body))
        XCTAssertEqual(MemoryRules.formError(name: "Bad Name", description: "", body: ""),
                       "Name must be lowercase letters, digits and dashes (up to 64), starting with a letter or digit.")
        XCTAssertEqual(MemoryRules.formError(name: ok.name, description: "   ", body: ""), "Description is required.")
        XCTAssertEqual(MemoryRules.formError(name: ok.name, description: String(repeating: "x", count: 201), body: ""),
                       "Description must be at most 200 characters.")
        XCTAssertEqual(MemoryRules.formError(name: ok.name, description: "two\nlines", body: ""),
                       "Description must be a single line.")
        XCTAssertEqual(MemoryRules.formError(name: ok.name, description: ok.description,
                                             body: String(repeating: "x", count: 8193)),
                       "Notes must be at most 8 KB.")
    }

    func testDescriptionIsMeasuredTrimmedAndInUTF16UnitsLikeTheJournal() {
        // 200 characters plus surrounding whitespace: the journal trims first.
        XCTAssertNil(MemoryRules.formError(name: "a", description: "  " + String(repeating: "x", count: 200) + "\n", body: ""))
        // 100 emoji are 200 UTF-16 units (JavaScript `.length`) — accepted;
        // one more is over.
        XCTAssertNil(MemoryRules.formError(name: "a", description: String(repeating: "😀", count: 100), body: ""))
        XCTAssertNotNil(MemoryRules.formError(name: "a", description: String(repeating: "😀", count: 101), body: ""))
    }

    func testEveryJournalLineBreakingCharacterIsRefused() {
        for scalar in [0x00, 0x09, 0x0D, 0x1F, 0x7F, 0x85, 0x9F, 0x2028, 0x2029] {
            let c = String(Character(Unicode.Scalar(UInt32(scalar))!))
            XCTAssertEqual(MemoryRules.formError(name: "a", description: "one\(c)line", body: ""),
                           "Description must be a single line.", String(format: "U+%04X", scalar))
        }
    }

    func testBodyCapIsUTF8Bytes() {
        // "é" is 2 bytes: 4096 of them is exactly 8192 bytes.
        XCTAssertNil(MemoryRules.formError(name: "a", description: "d", body: String(repeating: "é", count: 4096)))
        XCTAssertNotNil(MemoryRules.formError(name: "a", description: "d", body: String(repeating: "é", count: 4097)))
    }
}
