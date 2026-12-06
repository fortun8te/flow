import XCTest
@testable import Voice

/// "don't" and "can't" were never counted as negations because word tokens drop the apostrophe (26 Nov 2026).
@MainActor
final class DraftGateNegationTests: XCTestCase {
    func testDroppedContractionIsRisky() {
        XCTAssertTrue(DraftDecisionGate.risky(original: "I don't want the blue one", edited: "I want the blue one"))
        XCTAssertTrue(DraftDecisionGate.risky(original: "we can't ship it today", edited: "we can ship it today"))
    }
    func testUnchangedContractionIsNotRisky() {
        XCTAssertFalse(DraftDecisionGate.risky(original: "I don't want teh blue one", edited: "I don't want the blue one"))
    }
}
