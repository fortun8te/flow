import XCTest
@testable import Voice

final class SplitWordRepairTests: XCTestCase {
    private func w(_ pairs: [(String, Float)]) -> [ASRWordConfidence] {
        pairs.map { ASRWordConfidence(word: $0.0, confidence: $0.1, start: 0, end: 0) }
    }

    func testHisAndDoHeardAsUndo() {
        let words = w([("Undo", 0.375), ("a", 0.996), ("zephyr", 0.988), ("PR", 0.739), ("if", 1), ("needed.", 0.934)])
        let r = SplitWordRepair.apply("Undo a Zephyr PR if needed.", unsure: SplitWordRepair.unsureWords(words))
        XCTAssertEqual(r.text, "And do a Zephyr PR if needed.")
        XCTAssertEqual(r.changes.count, 1)
    }

    func testSureUndoStays() {
        let words = w([("the", 1), ("undo", 0.998), ("on", 1)])
        let r = SplitWordRepair.apply("also the undo on the cancellation doesn't work.", unsure: SplitWordRepair.unsureWords(words))
        XCTAssertEqual(r.text, "also the undo on the cancellation doesn't work.")
    }

    func testUnsureUndoThatStays() {
        let words = w([("Undo", 0.4), ("that.", 0.9)])
        XCTAssertEqual(SplitWordRepair.apply("Undo that.", unsure: SplitWordRepair.unsureWords(words)).text, "Undo that.")
    }

    func testOnlyAtClauseStart() {
        let words = w([("undo", 0.5)])
        XCTAssertEqual(SplitWordRepair.apply("Check it and undo some tests.", unsure: SplitWordRepair.unsureWords(words)).text,
                       "Check it and undo some tests.")
        XCTAssertEqual(SplitWordRepair.apply("Make sure it's done, undo a quick check.", unsure: SplitWordRepair.unsureWords(words)).text,
                       "Make sure it's done, and do a quick check.")
        XCTAssertEqual(SplitWordRepair.apply("Fix it. Undo whatever is left.", unsure: SplitWordRepair.unsureWords(words)).text,
                       "Fix it. And do whatever is left.")
    }
}
