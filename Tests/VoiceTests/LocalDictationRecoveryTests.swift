import XCTest
@testable import Voice

final class LocalDictationRecoveryTests: XCTestCase {
    func testSuggestionRequiresBothRetriesToAgreeOnWords() {
        let original = "Yeah, that's right."
        XCTAssertEqual(
            LocalDictationRecovery.agreedSuggestion(" Yo, what's up? ", "yo what’s up", original: original),
            "Yo, what's up?"
        )
        XCTAssertNil(LocalDictationRecovery.agreedSuggestion("Use nine", "Use nineteen", original: original))
        XCTAssertNil(LocalDictationRecovery.agreedSuggestion("Yo.", "Yo", original: original))
        XCTAssertNil(LocalDictationRecovery.agreedSuggestion(original, original, original: original))
    }

    func testTrimLeavesThreeHundredMillisecondsBeforeLateAudio() {
        let quiet = Array(repeating: Float(0), count: 46)
        XCTAssertEqual(LocalDictationRecovery.leadingQuietTrim(rms: quiet + [0.02]), 0.62)
        XCTAssertNil(LocalDictationRecovery.leadingQuietTrim(rms: quiet))
        XCTAssertNil(LocalDictationRecovery.leadingQuietTrim(rms: [0.03] + quiet))
    }
}
