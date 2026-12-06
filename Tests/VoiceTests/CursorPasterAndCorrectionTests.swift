import Foundation
import Testing
@testable import Voice

@Suite("Paste spacing and correction learning")
struct CursorPasterAndCorrectionTests {

    @Test("A paste with surrounding whitespace is found by its trimmed text")
    func trimmedPasteHasAnExactRange() {
        // `track` searches with the trimmed text. The exact range must use the same text, or real edits are never recorded.
        #expect(CorrectionLearner.uniqueLiteralPasteRange(in: "  Diatribe  ", pasted: "Diatribe") == NSRange(location: 2, length: 8))
    }

    @Test("A correction inside a padded paste is read back from the trimmed range")
    func correctionInsidePaddedPasteIsRecorded() throws {
        let range = try #require(CorrectionLearner.uniqueLiteralPasteRange(in: "x Diatribe y", pasted: "Diatribe"))
        #expect(CorrectionLearner.correctedPaste(baseline: "x Diatribe y", pasted: "Diatribe",
                                                 pastedRange: range, current: "x Diatype y") == "Diatype")
    }

    @Test("A dictation after a sentence end starts with one space")
    func sentenceEndGetsOneSpace() {
        #expect(CursorPaster.resolvedInsertion("world", field: nil, selection: nil, preFormatted: false,
                                               bundleID: nil, rememberedEnd: ".") == " world")
    }
}
