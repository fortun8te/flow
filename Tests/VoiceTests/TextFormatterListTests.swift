// VOICE — TextFormatter list/paragraph tests
// ============================================================
// Verifies spoken-list detection and transitional-paragraph
// detection added to TextFormatter. Each test runs through the
// full `format()` pipeline so we catch interactions with the
// other passes (capitalization, terminal punctuation, etc.).
// ============================================================

import Testing
import Foundation
@testable import Voice

@Suite("TextFormatter — spoken list detection")
struct TextFormatterListTests {

    // Build a formatter with deterministic config — UserDefaults state on the
    // dev machine shouldn't change test outcomes.
    private func makeFormatter(bullets: Bool = false) -> TextFormatter {
        var cfg = TextFormatterConfig()
        cfg.detectLists = true
        cfg.preferBulletsForOrdinalOnly = bullets
        return TextFormatter(config: cfg)
    }

    @Test("point-N list with three items")
    func pointNList() {
        let f = makeFormatter()
        let got = f.format("point one this is a test point two another point point three last one")
        #expect(got == "1. This is a test\n2. Another point\n3. Last one.")
    }

    @Test("ordinal-only list with three items")
    func ordinalOnlyList() {
        let f = makeFormatter()
        let got = f.format("first I went to the store second I bought milk third I came home")
        #expect(got == "1. I went to the store\n2. I bought milk\n3. I came home.")
    }

    @Test("step-N list with two items")
    func stepNList() {
        let f = makeFormatter()
        let got = f.format("step one open the file step two save it")
        #expect(got == "1. Open the file\n2. Save it.")
    }

    @Test("single 'point one' in prose is NOT a list")
    func noFalsePositiveOnSingleTrigger() {
        let f = makeFormatter()
        let got = f.format("I want to point one out that this is wrong")
        // "point one" sits mid-clause (after "to "), so the boundary check
        // rejects it. No reformat.
        #expect(got == "I want to point one out that this is wrong.")
    }

    @Test("'my number one fan' is not a list")
    func noFalsePositiveNumberOneFan() {
        let f = makeFormatter()
        let got = f.format("she is my number one fan")
        #expect(got == "She is my number one fan.")
    }

    @Test("bullets mode swaps numbered for dash bullets on ordinal-only runs")
    func bulletsModeForOrdinalOnly() {
        let f = makeFormatter(bullets: true)
        let got = f.format("first I went to the store second I bought milk")
        #expect(got == "- I went to the store\n- I bought milk.")
    }

    @Test("bullets mode keeps numbered list when prefix 'point' was used")
    func bulletsModeIgnoresPrefixedRuns() {
        let f = makeFormatter(bullets: true)
        let got = f.format("point one open the file point two save it")
        #expect(got == "1. Open the file\n2. Save it.")
    }

    @Test("mixed 'number N' triggers numbered list")
    func numberNList() {
        let f = makeFormatter()
        let got = f.format("number one buy eggs number two buy milk")
        #expect(got == "1. Buy eggs\n2. Buy milk.")
    }
}

@Suite("TextFormatter — transitional paragraph breaks")
struct TextFormatterParagraphTests {

    private func makeFormatter() -> TextFormatter {
        TextFormatter(config: TextFormatterConfig())
    }

    // 22 Nov 2026: a break the formatter adds on its own needs a 40+ word message and 12+ words each side;
    // a short chat message stays one line unless "new line" / "new paragraph" was said.
    private let first = "I went to the store this morning before work because we ran out of almost everything we need at home, again."
    private let second = "bought milk, eggs, bread and coffee, and then I walked back the long way through the park with the dog."

    @Test("'So,' starts a new paragraph in a longer message")
    func soBreaksParagraph() {
        let got = makeFormatter().format(first + " So, I " + second)
        #expect(got == first + "\n\nSo, I " + second)
    }

    @Test("'Anyway,' starts a new paragraph in a longer message")
    func anywayBreaksParagraph() {
        let got = makeFormatter().format(first + " Anyway, I " + second)
        #expect(got == first + "\n\nAnyway, I " + second)
    }

    @Test("A short message keeps its transition words on one line")
    func shortMessageStaysOneLine() {
        let f = makeFormatter()
        #expect(f.format("I went to the store. So, I bought milk.") == "I went to the store. So, I bought milk.")
        #expect(f.format("That was strange. Anyway, here is the news.") == "That was strange. Anyway, here is the news.")
        #expect(f.format("we will skip that one. Moving on to the next item.") == "We will skip that one. Moving on to the next item.")
    }
}

@Suite("TextFormatter — segment-gap paragraph breaks")
struct TextFormatterSegmentGapTests {

    @Test("gap of 1.5s+ between segments inserts \\n\\n")
    func gapTriggersParagraphBreak() {
        let f = TextFormatter(config: TextFormatterConfig())
        let segments: [(text: String, startTime: TimeInterval, endTime: TimeInterval)] = [
            ("I went to the store.", 0.0, 1.0),
            ("Then I came home.",    2.6, 3.5),  // 1.6s gap
        ]
        let got = f.formatSegments(segments)
        #expect(got.contains("\n\n"))
    }

    @Test("gap of <1.5s between segments does NOT split paragraphs")
    func shortGapDoesNotSplit() {
        let f = TextFormatter(config: TextFormatterConfig())
        let segments: [(text: String, startTime: TimeInterval, endTime: TimeInterval)] = [
            ("I went to the store.", 0.0, 1.0),
            ("Then I came home.",    1.5, 2.4),  // 0.5s gap
        ]
        let got = f.formatSegments(segments)
        #expect(!got.contains("\n\n"))
    }
}

@Suite("Spoken quantity exclusions")
struct SpokenQuantityExclusionTests {
    @Test(arguments: [
        ("ask one of them", "one of them"),
        ("use one_percent", "one_percent"),
        ("run `print(one)`", "print(one)")
    ])
    func leavesLiteralTextIntact(example: (input: String, literal: String)) {
        let output = TextFormatter(config: TextFormatterConfig()).format(example.input)
        #expect(output.contains(example.literal))
    }

    @Test(arguments: ["open /tmp/one.txt", "open one_percent.csv"])
    func doesNotConvertNumberWordsInPathsOrFilenames(input: String) {
        let output = TextFormatter(config: TextFormatterConfig()).format(input)
        #expect(output.localizedCaseInsensitiveContains("one"))
        #expect(!output.contains(where: { $0.isNumber || $0 == "%" }))
    }
}
