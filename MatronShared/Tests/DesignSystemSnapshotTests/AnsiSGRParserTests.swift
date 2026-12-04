import XCTest
@testable import MatronDesignSystem

/// Plain logic tests (not snapshots) for the terminal tile's ANSI parser:
/// colour state across chunks and escape handling.
final class AnsiSGRParserTests: XCTestCase {
    func testPlainTextPassesThrough() {
        var parser = AnsiSGRParser()
        let out = parser.append("hello world\n")
        XCTAssertEqual(String(out.characters), "hello world\n")
    }

    func testColorAndReset() {
        var parser = AnsiSGRParser()
        let out = parser.append("\u{1B}[31mred\u{1B}[0m plain")
        XCTAssertEqual(String(out.characters), "red plain")
        let runs = out.runs.map { (String(out[$0.range].characters), $0.foregroundColor) }
        XCTAssertEqual(runs.count, 2)
        XCTAssertEqual(runs[0].0, "red")
        XCTAssertEqual(runs[0].1, AnsiSGRParser.palette[1])
        XCTAssertNil(runs[1].1)
    }

    func testStateCarriesAcrossChunks() {
        var parser = AnsiSGRParser()
        _ = parser.append("\u{1B}[32m")
        let out = parser.append("green")
        let run = out.runs.first
        XCTAssertEqual(run?.foregroundColor, AnsiSGRParser.palette[2])
    }

    func testEscapeSplitAcrossChunksDoesNotLeak() {
        var parser = AnsiSGRParser()
        // Chunk boundary mid-sequence: "ESC[3" ... "1mred"
        let first = parser.append("a\u{1B}[3")
        XCTAssertEqual(String(first.characters), "a")
        let second = parser.append("1mred")
        XCTAssertEqual(String(second.characters), "red")
        XCTAssertEqual(second.runs.first?.foregroundColor, AnsiSGRParser.palette[1])
    }

    func testNonSGRSequencesAreStripped() {
        var parser = AnsiSGRParser()
        // Cursor-up CSI, OSC window title, and a two-byte escape.
        let out = parser.append("\u{1B}[2Aup\u{1B}]0;title\u{07}osc\u{1B}Mtwo")
        XCTAssertEqual(String(out.characters), "uposctwo")
    }

    func testBoldOnOff() {
        var parser = AnsiSGRParser()
        let out = parser.append("\u{1B}[1mbold\u{1B}[22mnormal")
        let runs = out.runs.map { (String(out[$0.range].characters), $0.inlinePresentationIntent) }
        XCTAssertEqual(runs[0].0, "bold")
        XCTAssertEqual(runs[0].1, .stronglyEmphasized)
        XCTAssertEqual(runs[1].0, "normal")
        XCTAssertNil(runs[1].1)
    }

    func test256ColorMapping() {
        XCTAssertEqual(AnsiSGRParser.color256(1), AnsiSGRParser.palette[1])
        XCTAssertNotNil(AnsiSGRParser.color256(120)) // cube
        XCTAssertNotNil(AnsiSGRParser.color256(240)) // grayscale
        XCTAssertNil(AnsiSGRParser.color256(300))
    }

    func testUnfinishedLongCSIIsDropped() {
        var parser = AnsiSGRParser()
        // A sequence that never ends must not be carried into every later
        // chunk: only a short split sequence is kept.
        _ = parser.append("\u{1B}[" + String(repeating: "1", count: 10_000))
        let next = parser.append("hello")
        XCTAssertEqual(String(next.characters), "hello")
    }

    func testShortCSISplitAcrossChunksStillApplies() {
        var parser = AnsiSGRParser()
        _ = parser.append("\u{1B}[38;5;1")
        let out = parser.append("20mtext")
        XCTAssertEqual(String(out.characters), "text")
        XCTAssertEqual(out.runs.first?.foregroundColor, AnsiSGRParser.color256(120))
    }
}
