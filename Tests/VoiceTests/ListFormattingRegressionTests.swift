import XCTest
@testable import Voice

/// 28 Nov 2026 list and line-break regressions: model bullets for prose, blank lines inside a list, inline
/// enumerations, single spoken line breaks, and code fences the cleanup must never send to a model.
final class ListFormattingRegressionTests: XCTestCase {
    // MARK: normalizeLists

    func testABlankLineInsideOneBulletListIsRemoved() {
        XCTAssertEqual(DictationParagraphs.normalizeLists("- High\n- Medium\n- Low\n\n- Quality\n- Time!"),
                       "- High\n- Medium\n- Low\n- Quality\n- Time!")
        XCTAssertEqual(DictationParagraphs.normalizeLists("1. One\n2. Two\n\n3. Three"),
                       "1. One\n2. Two\n3. Three")
    }

    func testABlankLineBeforeAHeadingOrAChangedMarkerStays() {
        let heading = "- a\n\n# Heading\n\n- b"
        XCTAssertEqual(DictationParagraphs.normalizeLists(heading), heading)
        let family = "- a\n\n1. b"
        XCTAssertEqual(DictationParagraphs.normalizeLists(family), family)
    }

    // MARK: flattenHallucinatedBullets

    func testBulletsMadeFromPlainProseAreRemoved() {
        XCTAssertEqual(
            DictationParagraphs.flattenHallucinatedBullets(
                candidate: "- The meeting moved to Friday.\n- Noor will send the notes tomorrow.",
                original: "the meeting moved to friday and noor will send the notes tomorrow"),
            "The meeting moved to Friday. Noor will send the notes tomorrow.")
    }

    func testBulletsStayWhenTheDictationHadAList() {
        let bullets = "- Move it.\n- Send it."
        XCTAssertEqual(DictationParagraphs.flattenHallucinatedBullets(candidate: bullets, original: "Three things: move it, send it."),
                       bullets)
        XCTAssertEqual(DictationParagraphs.flattenHallucinatedBullets(candidate: bullets, original: "make a list of moves"),
                       bullets)
        XCTAssertEqual(DictationParagraphs.flattenHallucinatedBullets(candidate: bullets, original: "- Move it\n- Send it"),
                       bullets)
    }

    // MARK: Inline enumerations

    func testParenthesisAndInlineDigitMarkersMakeAList() {
        XCTAssertEqual(DictationParagraphs.formatDictation("1) foo 2) bar 3) baz"), "1. Foo\n2. Bar\n3. Baz")
        XCTAssertEqual(DictationParagraphs.formatDictation("Tasks: 1. foo 2. bar"), "Tasks:\n\n1. Foo\n2. Bar")
    }

    func testAPageNumberInProseIsNotAList() {
        let prose = "Read page 2. Then read page 3."
        XCTAssertEqual(DictationParagraphs.formatDictation(prose), prose)
    }

    func testThreeSingleWordItemsAfterAColonAreAList() {
        XCTAssertEqual(DictationParagraphs.formatDictation("We need: speed, reliability and lists."),
                       "We need:\n\n- Speed\n- Reliability\n- Lists")
        XCTAssertTrue(DictationParagraphs.hasInlineList("We need: speed, reliability and lists."))
        XCTAssertFalse(DictationParagraphs.hasInlineList("We need: speed and lists."))
    }

    // MARK: Cleanup sections never send code to a model

    func testFencedCodeIsNotACleanupSection() {
        let source = "Intro line.\n```\nlet a = 1. Second sentence here.\n```\nAfter."
        let sections = DictationLayout.cleanupSections(in: source, limit: 900).map { String(source[$0]) }
        XCTAssertEqual(sections, ["Intro line.", "After."])
    }

    func testIndentedCodeIsNotACleanupSection() {
        let source = "Prose here.\n\n    let value = compute(1, 2)\n\tTabbed code."
        let sections = DictationLayout.cleanupSections(in: source, limit: 900).map { String(source[$0]) }
        XCTAssertEqual(sections, ["Prose here."])
    }

    // MARK: Live dictation: single breaks and protected spans

    @MainActor func testOneSpokenNewLineAfterASentenceBreaksTheLine() {
        let formatter = TextFormatter(config: TextFormatterConfig())
        func finish(_ text: String) -> String {
            DictationTextPreparation.finishAutomaticDictation(text, original: text,
                                                              formatter: formatter, cleanupEnabled: true, isCode: false)
        }
        XCTAssertEqual(finish("Check the light. New line. Test the mic."), "Check the light.\nTest the mic.")
        // Idioms and mentions stay text.
        XCTAssertEqual(finish("Start a new line of inquiry. Then stop."), "Start a new line of inquiry. Then stop.")
        XCTAssertEqual(finish("Add a new line to the file."), "Add a new line to the file.")
    }

    @MainActor func testAListSurvivesAUrlInTheDictation() {
        let formatter = TextFormatter(config: TextFormatterConfig())
        let result = DictationTextPreparation.finishAutomaticDictation(
            "Check https://x.com/a. First, fix X. Second, fix Y.", original: "Check https://x.com/a. First, fix X. Second, fix Y.",
            formatter: formatter, cleanupEnabled: true, isCode: false)
        XCTAssertTrue(result.contains("https://x.com/a"), result)
        XCTAssertTrue(result.contains("fix X") && result.contains("fix Y"), result)
    }
}
