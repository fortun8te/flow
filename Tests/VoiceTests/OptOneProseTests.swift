import XCTest
@testable import Voice

final class OptOneProseTests: XCTestCase {
    func testTidyingKeepsDifferentVerbsAndCode() {
        let input = "I'm checking to check if it fits,. I'm testing to see if it fits. Keep `checking to check if ready,.`."
        XCTAssertEqual(OptOneProse.tidyProse(input),
                       "I'm checking if it fits. I'm testing to see if it fits. Keep `checking to check if ready,.`.")
    }

    @MainActor func testListPolishRetainsAnAsideOnTheSameItem() throws {
        guard TypoRepair.shared.lexicon(wait: true) != nil else { throw XCTSkip("No lexicon") }
        let draft = "I finished the display for Priya on Friday, but the switches in the cabinet are still loose. I need a packing list for Rob with 16 cables and 4 adapters or, like idk, something similar"
        let proposed = "I finished the display for Priya on Friday, but the switches in the cabinet are still loose. I need a packing list for Rob:\n\n- 16 cables\n- 4 adapters or something similar"
        let expected = proposed + ", idk"
        XCTAssertEqual(OptOneProse.checked(proposed, source: draft, protectedTerms: []), expected)
        let negative = draft.replacingOccurrences(of: "like idk, something similar", with: "I don't know if these fit")
        XCTAssertNil(OptOneProse.checked(proposed, source: negative, protectedTerms: []))
        let differentNumbers = proposed.replacingOccurrences(of: "4 adapters", with: "5 adapters")
        XCTAssertNil(OptOneProse.checked(differentNumbers, source: draft, protectedTerms: []))
    }

    func testRepeatedQuotedTextKeepsItsBoundaries() {
        let selection = #""shwo me the plan""shwo me the plan" “shwo me the plan”"#
        let ranges = OptOneProse.repeatedQuotes(in: selection)
        XCTAssertEqual(ranges.map { String(selection[$0]) }, Array(repeating: "shwo me the plan", count: 3))
        XCTAssertTrue(OptOneProse.repeatedQuotes(in: #""first quote""second quote""#).isEmpty)
    }

    func testRetryDetectsAddedQuantitiesInBothProseAndBullets() {
        let source = "Packing list: 16 cables and 4 adapters"
        let clean = "Packing list:\n- 16 cables\n- 4 adapters"
        XCTAssertTrue(OptOneProse.repeatsListQuantities("Pack 16 cables and 4 adapters.\n" + clean, source: source))
        XCTAssertFalse(OptOneProse.repeatsListQuantities(clean, source: source))
        XCTAssertFalse(OptOneProse.repeatsListQuantities("Pack 16 cables and 4 adapters.\n" + clean,
                                                        source: "Pack 16 cables and 4 adapters"))
    }

    func testDuplicateSentenceCanBeRemovedWithoutLosingExtraFacts() {
        let source = "Packing list: 16 cables and 4 adapters"
        let clean = "Packing list.\n\n- 16 cables\n- 4 adapters"
        let duplicated = "Packing list. Pack 16 cables and 4 adapters.\n\n- 16 cables\n- 4 adapters"
        XCTAssertEqual(OptOneProse.removeDuplicateEnumeration(duplicated, source: source), clean)
        let modified = duplicated.replacingOccurrences(of: "4 adapters.", with: "4 spare adapters.")
        XCTAssertEqual(OptOneProse.removeDuplicateEnumeration(modified, source: source), modified)
    }

    func testSplitRevisionRequiresOneCompleteOrderedList() {
        let source = "I need a packing list for Rob with 16 cables and 4 adapters"
        let duplicate = "Pack 16 cables and 4 adapters.\n\n- 16 cables\n- 4 adapters"
        let plan = OptOneProse.splitListRevision(duplicate, source: source)
        XCTAssertEqual(plan?.opening, "I need a packing list for Rob with")
        XCTAssertEqual(plan?.bullets, "- 16 cables\n- 4 adapters")
        XCTAssertNil(OptOneProse.splitListRevision(duplicate, source: "On the 21st I need a packing list with 16 cables and 4 adapters"))
        XCTAssertNil(OptOneProse.splitListRevision(duplicate.replacingOccurrences(of: "- 4 adapters", with: "- 4 cables"), source: source))
    }

    @MainActor func testLocalModelReplay() throws {
        let env = ProcessInfo.processInfo.environment
        guard let input = env["FLOW_PROSE_REPLAY_INPUT"], let output = env["FLOW_PROSE_REPLAY_OUTPUT"] else { return }
        struct Fixture: Decodable { let text: String; let candidate: String? }
        guard TypoRepair.shared.lexicon(wait: true) != nil else { throw XCTSkip("No lexicon") }
        let fixture = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: URL(fileURLWithPath: input)))
        let prepared = try XCTUnwrap(OptOneProse.prepare(OptOneReferee.normalizeTypedSource(fixture.text), protectedTerms: []))
        var result = ["prepared": prepared]
        if let candidate = fixture.candidate {
            let checked = OptOneProse.checked(candidate, source: prepared, protectedTerms: [])
            result["accepted"] = checked
            result["rejection"] = Qwen3Polisher.lastSelectedRejection
            if let plan = OptOneProse.splitListRevision(candidate, source: prepared) {
                result["opening"] = plan.opening
                result["bullets"] = plan.bullets
            }
            let delivered = checked ?? Qwen3Polisher.recoverAnchoredSpelling(original: prepared, proposed: candidate) ?? prepared
            let laidOut = OptOneLayout.apply(source: fixture.text, edited: TypoRepair.shared.snapVocabulary(delivered))
            result["delivered"] = DictationFinalPass.apply(laidOut)
        }
        try JSONEncoder().encode(result).write(to: URL(fileURLWithPath: output), options: .withoutOverwriting)
    }

    func testExplicitCorrectionKeepsOnlyTheLaterCountForTheSameItem() {
        let draft = "Pack 18 cables, um, wait no, 16 cables and 4 adapters"
        XCTAssertEqual(OptOneProse.resolveQuantityRestarts(draft), "Pack 16 cables and 4 adapters")
        for unchanged in ["Pack 18 cables or 16 cables", "Pack 18 cables, no wait, 16 adapters",
                          "Do not pack 18 cables, no wait, 16 cables", "Keep `18 cables, no wait, 16 cables` as written"] {
            XCTAssertEqual(OptOneProse.resolveQuantityRestarts(unchanged), unchanged)
        }
    }

    func testExplicitQuantityCorrectionCanKeepAModifiedMisspelledItem() throws {
        guard TypoRepair.shared.lexicon(wait: true) != nil else { throw XCTSkip("No lexicon") }
        XCTAssertEqual(OptOneProse.resolveQuantityRestarts("Set aside 5 blue penncils, wait no, 7 blue pencils for them"),
                       "Set aside 7 blue pencils for them")
        let originals = ["Set aside 5 red pencils, wait no, 7 blue pencils", "Set aside 5 blue buttons, wait no, 7 blue ribbons"]
        for original in originals { XCTAssertEqual(OptOneProse.resolveQuantityRestarts(original), original) }
    }

    @MainActor func testRoughProseCanRestructureWithoutMovingQuantities() throws {
        guard TypoRepair.shared.lexicon(wait: true) != nil else { throw XCTSkip("No lexicon") }
        let draft = "I finihsed the display for Priya on Friday but the swtiches in the cabinret are still loose which is why we need another rehearsal and I need a packing list for Rob before the rehearsal so pack 18 cables, um, wait no, 16 cables and 4 adapters"
        let source = try XCTUnwrap(OptOneProse.prepare(draft, protectedTerms: []))
        let clean = "I finished the display for Priya on Friday, but the switches in the cabinet are still loose. That's why we need another rehearsal.\n\nPacking list for Rob before rehearsal:\n- 16 cables\n- 4 adapters"
        XCTAssertEqual(OptOneProse.checked(clean, source: source, protectedTerms: []), clean)
        for unsafe in [clean.replacingOccurrences(of: "16 cables", with: "16 adapters").replacingOccurrences(of: "4 adapters", with: "4 cables"),
                       clean.replacingOccurrences(of: "Packing list for Rob before rehearsal:", with: "Pack 16 cables and 4 adapters for Rob:"),
                       clean.replacingOccurrences(of: "Priya", with: "Maya"),
                       clean.replacingOccurrences(of: "Friday", with: "Monday"),
                       clean.replacingOccurrences(of: "need another", with: "do not need another"),
                       clean.replacingOccurrences(of: "the switches in the cabinet are still loose", with: "the lights are going out")] {
            XCTAssertNil(OptOneProse.checked(unsafe, source: source, protectedTerms: []))
        }
        XCTAssertNil(OptOneProse.prepare("Keep the 18 cables and the 4 adapters", protectedTerms: []))
        let expanded = draft + " and that's not all, also bring a flashlight"
        let prepared = try XCTUnwrap(OptOneProse.prepare(expanded, protectedTerms: []))
        XCTAssertTrue(prepared.hasSuffix("and 4 adapters and bring a flashlight"))
        let preserved = try XCTUnwrap(OptOneProse.prepare(draft + " and that's not all the equipment we need", protectedTerms: []))
        XCTAssertTrue(preserved.hasSuffix("and that's not all the equipment we need"))
        let weekdaySlip = draft.replacingOccurrences(of: "on Friday", with: "on Frdiay")
        XCTAssertTrue(try XCTUnwrap(OptOneProse.prepare(weekdaySlip, protectedTerms: [])).contains("on Friday"))
    }
}
