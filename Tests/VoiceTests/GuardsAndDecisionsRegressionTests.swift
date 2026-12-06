import XCTest
@testable import Voice

/// Regression pins for the decision gate, guards, postprocessor, learned replacements and telemetry
/// hygiene changed in workstream 2C (Nov 2026). Each case is a real failure or a rule Jordan set.
@MainActor
final class GuardsAndDecisionsRegressionTests: XCTestCase {

    // MARK: Draft decision gate

    func testDeletedClauseIsRiskyEvenWithoutInsertions() {
        let original = "we will ship the new build on monday and then review the metrics with the whole team today"
        XCTAssertTrue(DraftDecisionGate.risky(original: original, edited: "we will ship the new build on monday"))
    }

    func testChangedSpelledNumberIsRisky() {
        XCTAssertTrue(DraftDecisionGate.risky(original: "send three invoices today", edited: "send two invoices today"))
    }

    // MARK: Sanitizer: preambles, dashes and model residue

    func testOrdinaryISentenceIsNotAPreamble() {
        XCTAssertNotNil(Sanitizer.run(polish: "I fixed the login bug.", original: "i fixed the login bug",
                                      mode: .relaxed, cleanupLevel: "medium"))
    }

    func testRealMetaPreambleIsStillRejected() {
        XCTAssertNil(Sanitizer.run(polish: "Output: send it to Sarah.", original: "send it to sarah",
                                   mode: .relaxed, cleanupLevel: "medium"))
    }

    func testCleanedUpVersionLeadInIsStrippedUpstreamSoTheListSurvives() {
        // high-01: the model's "Here's the cleaned-up version:" lead-in made the preamble rule
        // reject the whole polish. The pre-sanitize strip now recognises the phrase, and the list
        // that follows passes the relaxed sanitizer.
        let raw = "so the plan is first we do the research then second we design the pages then third we test them with five users and ship"
        let answer = "Here's the cleaned-up version:\n\n1. Do the research.\n2. Design the pages.\n3. Test them with five users and ship."
        let stripped = PolishPostprocessor.stripLeadingPreamble(answer)
        XCTAssertFalse(stripped.lowercased().hasPrefix("here"), "lead-in should be stripped, got: \(stripped)")
        XCTAssertTrue(stripped.hasPrefix("1. Do the research."))
        XCTAssertNotNil(Sanitizer.run(polish: stripped, original: raw, mode: .relaxed, cleanupLevel: "high"),
                        "the cleaned-up list should survive the relaxed sanitizer")
    }

    func testSpokenOrdinalsBecomeAListWithoutSemanticFlipRejection() {
        // list-01: "first … second … third …" polished into a numbered list used to trip the
        // semantic-flip rule (the list markers read as numbers the speaker never said). The
        // list-renumbering exception accepts the reformat while inline quantities stay guarded.
        let raw = "first book the venue second send invites to the team third order the cake"
        let answer = "1. Book the venue\n2. Send invites to the team\n3. Order the cake."
        XCTAssertNotNil(Sanitizer.run(polish: answer, original: raw, mode: .relaxed, cleanupLevel: "medium"),
                        "a faithful list renumbering should not be rejected as a semantic flip")
        // A changed quantity inside the same list is still rejected.
        XCTAssertNil(Sanitizer.run(polish: "1. Take 2 mg\n2. Take 10 mg",
                                   original: "first take 2 mg second take 5 mg",
                                   mode: .relaxed, cleanupLevel: "medium"))
    }

    func testDashTheSpeakerSaidIsKept() {
        XCTAssertNotNil(Sanitizer.run(polish: "The range is 5 \u{2013} 10 kg.", original: "the range is 5 \u{2013} 10 kg",
                                      mode: .relaxed, cleanupLevel: "medium"))
    }

    func testResidueTokenTheSpeakerSaidIsKept() {
        XCTAssertNotNil(Sanitizer.run(polish: "Use <| as the token.", original: "use <| as the token",
                                      mode: .relaxed, cleanupLevel: "medium"))
    }

    // MARK: Corrections and negations

    func testCasualFillersAreNotCorrections() {
        XCTAssertFalse(Sanitizer.containsCorrectionCue("I went there, I mean the other place"))
        XCTAssertFalse(Sanitizer.containsCorrectionCue("no no that is fine"))
        XCTAssertTrue(Sanitizer.containsCorrectionCue("oh no, I meant the blue one"))
        XCTAssertTrue(Sanitizer.containsCorrectionCue("sorry, I mean the blue one"))
        XCTAssertTrue(Sanitizer.containsCorrectionCue("the blue one wait no the red one"))
    }

    func testNegationBeforeACasualISaidIsKept() {
        XCTAssertFalse(MeaningIntegrity.keepsNegations(original: "I don't want it, I mean the blue one",
                                                       candidate: "I want the blue one"))
        XCTAssertTrue(MeaningIntegrity.keepsNegations(original: "I don't want it, no wait, I want the red one",
                                                      candidate: "I want the red one"))
    }

    func testStutteredNegationAndTypedIdkAreComparedFairly() {
        XCTAssertTrue(MeaningIntegrity.preservesMeaning(original: "No, no, that's fine", candidate: "No, that's fine"))
        XCTAssertTrue(MeaningIntegrity.preservesMeaning(original: "idk what to do", candidate: "I don't know what to do"))
        XCTAssertFalse(MeaningIntegrity.preservesMeaning(original: "no, not this one", candidate: "this one"))
    }

    // MARK: Numbers

    func testNumberIsNotMatchedInsideALargerNumber() {
        XCTAssertNil(Sanitizer.run(polish: "Send 12 boxes.", original: "send 123 boxes",
                                   mode: .relaxed, cleanupLevel: "medium"))
        XCTAssertNotNil(Sanitizer.run(polish: "We paid 4,500 euros.", original: "we paid 4500 euros",
                                      mode: .relaxed, cleanupLevel: "medium"))
    }

    func testRetractedNumberInACorrectionIsAllowed() {
        XCTAssertNotNil(Sanitizer.run(polish: "Send it on the 15th.", original: "send it on the 14th no sorry the 15th",
                                      mode: .relaxed, cleanupLevel: "medium"))
    }

    // MARK: Added words and speech repairs

    func testTwoSpeechRepairsInALongDictationAreNotAdditions() {
        let original = "so the whispr flow setup is quen model and we need to ship the new pill build before friday when the team meets to review the release notes and the test plan together"
        let polish = "So the Wispr Flow setup is Qwen model and we need to ship the new pill build before Friday when the team meets to review the release notes and the test plan together."
        XCTAssertNotNil(Sanitizer.run(polish: polish, original: original, mode: .relaxed, cleanupLevel: "medium"))
    }

    // MARK: Dashes and punctuation

    func testDashGluedToANumberIsAMinusSign() {
        XCTAssertEqual(PolishNormalizer.normalizeDashes("balance\u{2014}5 degrees"), "balance -5 degrees")
        XCTAssertEqual(PolishNormalizer.normalizeDashes("\u{2014}5 degrees"), "-5 degrees")
        XCTAssertEqual(PolishNormalizer.normalizeDashes("Work 9 \u{2014} 5 today"), "Work 9-5 today")
    }

    func testExclamationsAreNotQuestions() {
        XCTAssertEqual(PolishNormalizer.ensureTerminalPunctuation("What a lovely day"), "What a lovely day.")
        XCTAssertEqual(PolishNormalizer.ensureTerminalPunctuation("How nice of you"), "How nice of you.")
        XCTAssertEqual(PolishNormalizer.ensureTerminalPunctuation("What time is it"), "What time is it?")
    }

    // MARK: Postprocessor

    func testLayoutPassesKeepTheirBehaviour() {
        XCTAssertEqual(PolishPostprocessor.whitespacePass("Hi  there"), "Hi there")
    }

    func testNoCleanupLevelKeepsFillersInPostprocessing() {
        XCTAssertTrue(PolishPostprocessor.process("um we should go", options: .off).cleaned.hasPrefix("um"))
    }

    // MARK: Hesitation fallback

    func testSentenceOpeningHesitationHandsTheCapitalOn() {
        XCTAssertEqual(WhisperNowContentGuard.stripHesitations("Ok. Uh, we go."), "Ok. We go.")
        XCTAssertEqual(WhisperNowContentGuard.stripHesitations("um so I think, uh, we should go"), "So I think we should go")
    }

    // MARK: Learned replacements

    func testOneSightingDoesNotRewriteLaterDictations() {
        XCTAssertFalse(AutoDictionary.autoApplies(entry("qeen", "Qwen", .spelling, count: 1)))
        XCTAssertTrue(AutoDictionary.autoApplies(entry("qeen", "Qwen", .spelling, count: 2)))
        XCTAssertFalse(AutoDictionary.autoApplies(entry("wierdly", "weirdly", .phrase, count: 1,
                                                        sources: ["Opt+1 kept": 1])))
        // A clear name the user typed in the field is their own correction, so it still goes live on one sighting.
        XCTAssertTrue(AutoDictionary.autoApplies(entry("Kaivo", "Kavox", .name, count: 1,
                                                       sources: ["dictation edit": 1])))
    }

    private func entry(_ heard: String, _ written: String, _ kind: AutoDictionaryEntry.Kind, count: Int,
                       sources: [String: Int] = [:]) -> AutoDictionaryEntry {
        let now = Date()
        return AutoDictionaryEntry(heard: heard, written: written, kind: kind, status: .live, count: count, undos: 0,
                                   firstSeen: now, lastSeen: now, liveSince: now, removedAt: nil,
                                   replaces: true, examples: [], sources: sources)
    }

    // MARK: Telemetry hygiene

    func testTestRunsDoNotWriteTheAppEventLog() {
        XCTAssertTrue(Telemetry.isRunningUnderXCTest)
    }
}
