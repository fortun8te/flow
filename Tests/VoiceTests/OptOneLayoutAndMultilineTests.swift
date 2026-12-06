import XCTest
@testable import Voice

/// 28 Nov 2026: Opt+1 layout. A selection with a line break, or a trailing newline, used to get no layout at all.
/// Typed lines, lists, code fences and outer whitespace survive; prose walls and inline enumerations are laid out;
/// a model-added break is kept only at a clean paragraph boundary or before a cued list.
final class OptOneLayoutAndMultilineTests: XCTestCase {
    private let wall = "We checked the kernel timings on the 5080 this morning and the decode speed is still low. "
        + "The prefill looks fine but the cache is oversized for the context we actually use. "
        + "Next we should try the smaller quant and measure the first token latency again properly."

    func testATrailingNewlineDoesNotSwitchTheLayoutOff() {
        XCTAssertEqual(OptOneLayout.apply(source: "x\n",
                                          edited: "First, buy milk. Second, call Noor."),
                       "1. Buy milk.\n2. Call Noor.\n")
    }

    func testOuterWhitespaceOfTheSelectionIsKept() {
        XCTAssertEqual(OptOneLayout.apply(source: "hi there\n\n", edited: "hi there"), "hi there\n\n")
        XCTAssertEqual(OptOneLayout.apply(source: "  hi there\n", edited: "Hi there"), "  Hi there\n")
    }

    func testLinesHeTypedAndListsStayExactly() {
        let typed = "todo for tmrw\n- fix the bugs\n  - nested one\n1. first\n2. second"
        XCTAssertEqual(OptOneLayout.apply(source: typed, edited: typed), typed)
    }

    func testAFencedCodeBlockIsNotTouched() {
        let text = "Intro: First, run this.\n```\nFirst, do not touch. Second, keep.\n```"
        XCTAssertEqual(OptOneLayout.apply(source: text, edited: text), text)
    }

    func testAWallOfProseInsideAMultiLineSelectionIsLaidOutAndTheRestKept() {
        let typed = "Short line one.\n" + wall + "\nShort line two."
        let out = OptOneLayout.apply(source: typed, edited: typed)
        let lines = out.components(separatedBy: "\n")
        XCTAssertEqual(lines.first, "Short line one.", out)
        XCTAssertEqual(lines.last, "Short line two.", out)
        XCTAssertTrue(out.contains("\n\n"), out)
        XCTAssertTrue(OptOneLayout.sameWords(out, typed), out)
    }

    func testOnlyLineBreaksAndMarkersCountAsLayout() {
        let source = "one line\nand another"
        XCTAssertEqual(OptOneLayout.apply(source: source, edited: "one line\nand a different thing entirely"),
                       "one line\nand a different thing entirely")
        XCTAssertTrue(OptOneLayout.sameWords("1. Buy milk\n2. Call Noor.", "buy milk call noor"))
        XCTAssertFalse(OptOneLayout.sameWords("buy milk", "buy oat milk"))
    }

    func testAModelParagraphBreakIsKeptOnlyAtACleanBoundary() {
        let long = Array(repeating: "word", count: 21).joined(separator: " ")
        XCTAssertEqual(OptOneReferee.allowedModelBreak(". \n\n", previous: long, nextWord: "The", source: long), ".\n\n")
        // Too short a paragraph so far, or no sentence end: flattened.
        XCTAssertNil(OptOneReferee.allowedModelBreak(". \n\n", previous: "a short one", nextWord: "The", source: "a short one"))
        XCTAssertNil(OptOneReferee.allowedModelBreak(" \n\n", previous: long, nextWord: "The", source: long))
    }

    func testASingleModelBreakIsKeptOnlyBeforeACuedListMarker() {
        XCTAssertEqual(OptOneReferee.allowedModelBreak("\n- ", previous: "Tasks:", nextWord: "fix", source: "Tasks: fix it"),
                       "\n- ")
        XCTAssertNil(OptOneReferee.allowedModelBreak("\n- ", previous: "Tasks", nextWord: "fix", source: "tasks fix it"))
        XCTAssertNil(OptOneReferee.allowedModelBreak("\n", previous: "Tasks:", nextWord: "fix", source: "Tasks: fix it"))
    }

    func testKeyboardNeighboursAreOnlyTheClosePairs() {
        XCTAssertTrue(OptOneReferee.keyboardNeighbours("e", "s"))
        XCTAssertTrue(OptOneReferee.keyboardNeighbours("a", "s"))
        XCTAssertFalse(OptOneReferee.keyboardNeighbours("f", "o"))
    }

    /// Wild guesses that rewrite a short garbled word into a different word are refused (27 Nov 2026 logs).
    @MainActor func testWildSplitAndFirstLetterGuessesAreRefused() throws {
        guard TypoRepair.shared.lexicon(wait: true) != nil else { throw XCTSkip("words.txt is not in the test bundle") }
        XCTAssertFalse(OptOneReferee.groupVerdict(["fovic"], ["Office"]).ok)
        XCTAssertFalse(OptOneReferee.groupVerdict(["blal's"], ["bla", "balls"]).ok)
    }
}
