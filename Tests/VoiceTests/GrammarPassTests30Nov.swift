import XCTest
@testable import Voice

/// Grammar-pass cases added on 30 Nov 2026.
final class GrammarPassTests30Nov: XCTestCase {
    func testStrayLowercaseSentenceStartIsCapitalised() {
        let out = DictationFinalPass.apply("It is still slow on the settings page. you page up top still looks slow.")
        XCTAssertEqual(out, "It is still slow on the settings page. You page up top still looks slow.")
    }

    func testAbbreviationsDoNotStartSentences() {
        XCTAssertEqual(DictationFinalPass.apply("Bring snacks, e.g. chips and dip."), "Bring snacks, e.g. chips and dip.")
        XCTAssertEqual(DictationFinalPass.apply("Meet at 5 p.m. tomorrow."), "Meet at 5 p.m. tomorrow.")
        XCTAssertEqual(DictationFinalPass.apply("Apples, pears etc. are fine."), "Apples, pears etc. are fine.")
    }

    func testAllLowercaseStyleIsLeftAlone() {
        XCTAssertEqual(DictationFinalPass.apply("yo what's up. you coming tonight"), "yo what's up. you coming tonight")
    }

    func testDottedAcronymsJoin() {
        XCTAssertEqual(DictationFinalPass.apply("E.T.A."), "ETA")
        XCTAssertEqual(DictationFinalPass.apply("E. T. A."), "ETA")
        XCTAssertEqual(DictationFinalPass.apply("What's the E.T.A. on that?"), "What's the ETA on that?")
        XCTAssertEqual(DictationFinalPass.apply("He lives in the U.S. now."), "He lives in the U.S. now.")
    }

    func testInventedSwearWordTripsTheGuard() {
        let source = "after you've fixed the parser make sure that this should never happens with any model."
        let output = "After you've fixed the parser, make sure that this shit never happen with any model."
        XCTAssertNotNil(WhisperNowContentGuard.hardTrip(source: source, output: output))
    }

    func testSwearWordHeSaidIsKept() {
        let source = "dude it's so fucking goofy right now"
        let output = "Dude, it's so fucking goofy right now."
        XCTAssertNil(WhisperNowContentGuard.hardTrip(source: source, output: output))
    }
}
