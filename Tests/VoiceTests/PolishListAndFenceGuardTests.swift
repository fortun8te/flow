import XCTest
@testable import Voice

/// Real failures from 26 Nov 2026 dictations.
final class PolishListAndFenceGuardTests: XCTestCase {
    func testQuestionWithOptionsIsNotAList() {
        let original = "Is neon worth using at high, medium, or low? Can you compare each and like the quality and whatever and the time?"
        let polish = "- High\n- Medium\n- Low\n\n- Quality\n- Time"
        XCTAssertFalse(Sanitizer.spokenListCue(original))
        XCTAssertNotNil(Sanitizer.speakerWordingProblem(polish: polish, original: original,
                                                             highLevel: false, correcting: false))
    }

    func testAskedForListStillAllowed() {
        XCTAssertTrue(Sanitizer.spokenListCue("make a quick list um eggs milk bread and butter"))
    }

    func testOrdinarySpeechAfterPropertyIsNotCode() {
        XCTAssertEqual(PolishPostprocessor.applyCodeFencing("Property work it all out."), "Property work it all out.")
        XCTAssertEqual(PolishPostprocessor.applyCodeFencing("the variable user id"), "the variable `user_id`")
    }
}
