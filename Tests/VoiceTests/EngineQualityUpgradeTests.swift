import Foundation
import FluidAudio
import XCTest
@testable import Voice

@MainActor
final class EngineQualityUpgradeTests: XCTestCase {

    // MARK: Workstream 1: Acoustic chunking & vocabulary boost

    func testBestChunkEndPrefersSilenceValleyOverFixedCutoff() {
        let rate = 16_000
        var samples = [Float](repeating: 0.08, count: rate * 16)
        // Place a clear 240 ms low-energy speech pause centered at 12.6 s (inside [11.5s, 14.5s]).
        let pauseStart = Int(12.48 * Double(rate))
        let pauseEnd = Int(12.72 * Double(rate))
        for i in pauseStart..<pauseEnd { samples[i] = 0.0005 }

        let split = TranscriptionService.bestChunkEnd(
            in: samples,
            start: 0,
            maxSamples: 232_000,
            targetSamples: 216_000,
            searchWindowSamples: 24_000,
            sampleRate: rate
        )
        XCTAssertTrue(split.atSilence)
        XCTAssertGreaterThanOrEqual(split.end, pauseStart)
        XCTAssertLessThanOrEqual(split.end, pauseEnd)
    }

    func testBestChunkEndReportsContinuousSpeechWithoutFalseSilence() {
        let rate = 16_000
        let samples = [Float](repeating: 0.06, count: rate * 16)
        let split = TranscriptionService.bestChunkEnd(
            in: samples,
            start: 0,
            maxSamples: 232_000,
            targetSamples: 216_000,
            searchWindowSamples: 24_000,
            sampleRate: rate
        )
        XCTAssertFalse(split.atSilence)
    }

    func testTrustedTermsStayFocusedAndDropShortFalseMatches() {
        let terms = ASRVocabularyBoost.trustedTerms(properNouns: ["Jordan", "T3"], dictionary: ["Zentro", "I don't know"])
        XCTAssertEqual(terms, ["Jordan", "Zentro"])
        XCTAssertEqual(ASRVocabularyBoost.rescoreTimeoutSeconds, 0.45)
    }

    func testHeardNameFixesCatchMultiWordBrandConfusionsAndLeaveOrdinaryWords() {
        let fix = ProperNounVocabulary.applyHeardNameFixes
        XCTAssertEqual(fix("test or nith and para keet"), "test Ornith and Parakeet")
        XCTAssertEqual(fix("ship zen throw using clean shot"), "ship Zentro using CleanShot")
        XCTAssertEqual(fix("open clawed code inside anti gravity"), "open Claude Code inside Antigravity")
        XCTAssertEqual(fix("check orbiks zen trow chat gpt vairo solvagens"), "check Orbix Zentro ChatGPT Vyro subagents")
        XCTAssertEqual(fix("check the video codecs and the claw machine"), "check the video codecs and the claw machine")
    }

    // MARK: Workstream 2: GeneralCleanupModel context, prompt & parallel sections

    func testGeneralCleanupSelectsOnlyRelevantVocabularyPhoneticAndAntiFlip() {
        let transcript = "um ask codecs and clawed code to check vairo woop zen trow quen and whisperflow on pure water"
        let vocab = ["Codex", "Claude", "Vyro", "Zentro", "Qwen", "Wispr Flow", "PURE", "PostgreSQL", "Kubernetes"]
        let matched = GeneralCleanupModel.relevantVocabulary(
            for: transcript,
            suspectWords: ["codecs"],
            vocabulary: vocab
        )
        for expected in ["Codex", "Claude", "Vyro", "Zentro", "Qwen", "Wispr Flow"] {
            XCTAssertTrue(matched.contains(expected), "Missing \(expected) in \(matched)")
        }
        // Ambiguous single word PURE stays out unless explicitly in active cursor contextTerms.
        XCTAssertFalse(matched.contains("PURE"))
        XCTAssertFalse(matched.contains("PostgreSQL"))
        XCTAssertFalse(matched.contains("Kubernetes"))

        let withCursorContext = GeneralCleanupModel.relevantVocabulary(
            for: "fix transcription service dot swift and pure",
            suspectWords: [],
            vocabulary: vocab,
            contextTerms: ["TranscriptionService.swift", "PURE"]
        )
        XCTAssertTrue(withCursorContext.contains("TranscriptionService.swift"))
        XCTAssertTrue(withCursorContext.contains("PURE"))
    }

    func testGeneralCleanupExtractContextTermsFindsFilesSymbolsAndMidSentenceNames() {
        let field = "This opens GeneralCleanupModel and TranscriptionService.swift for audio_capture tests. Later send it to Paige before Tuesday."
        let terms = GeneralCleanupModel.extractContextTerms(from: field)
        XCTAssertTrue(terms.contains("TranscriptionService.swift"))
        XCTAssertTrue(terms.contains("GeneralCleanupModel"))
        XCTAssertTrue(terms.contains("audio_capture"))
        XCTAssertTrue(terms.contains("Paige"))
        XCTAssertFalse(terms.contains("This"))
        XCTAssertFalse(terms.contains("Tuesday"))
        XCTAssertFalse(terms.contains("Later"))
    }

    func testShortenedGuardDiscountsFillersOnRamblingDictations() {
        let source = Array(repeating: "um", count: 12).joined(separator: " ") + " "
            + Array(repeating: "hello", count: 30).joined(separator: " ")
        let clean = Array(repeating: "hello", count: 30).joined(separator: " ")
        XCTAssertFalse(WhisperNowContentGuard.shortened(source: source, output: clean))
        let truncated = Array(repeating: "hello", count: 20).joined(separator: " ")
        XCTAssertTrue(WhisperNowContentGuard.shortened(source: source, output: truncated))
    }

    func testGeneralCleanupUserMessageFallsBackToBareTranscriptWithoutHints() {
        let raw = "hello world"
        let msg = GeneralCleanupModel.userMessage(for: raw, context: GeneralCleanupModel.Context())
        XCTAssertEqual(msg, raw)
    }

    func testGeneralCleanupUserMessageWrapsRelevantContextCleanly() {
        let raw = "check ornth in codex"
        let ctx = GeneralCleanupModel.Context(
            suspectWords: ["ornth"],
            userVocabulary: ["Ornith", "UnrelatedBrand"],
            appContextLabel: "T3 Code",
            personalityStyle: "casual",
            precedingText: "First sentence."
        )
        let msg = GeneralCleanupModel.userMessage(for: raw, context: ctx)
        XCTAssertTrue(msg.contains("Vocabulary: Ornith"))
        XCTAssertFalse(msg.contains("UnrelatedBrand"))
        XCTAssertTrue(msg.contains("Uncertain ASR words: ornth"))
        XCTAssertTrue(msg.contains("App: T3 Code"))
        XCTAssertTrue(msg.contains("<transcript>\ncheck ornth in codex\n</transcript>"))
    }

    func testUnwrapReplyStripsEchoedTranscriptTags() {
        XCTAssertEqual(
            GeneralCleanupModel.unwrapReply(.text("<transcript>\nCleaned text.\n</transcript>")),
            .text("Cleaned text.")
        )
    }

    func testParallelCleanSectionsPreservesOrderAndSurvivesPartialTimeout() async {
        let source = "They is ready.\n\nDo not send it.\n\nWe was late."
        let ranges = DictationTextPreparation.cleanupSections(in: source)
        let started = ContinuousClock.now
        let result = await DictationTextPreparation.cleanSections(
            in: source,
            ranges: ranges,
            deadline: .now + .milliseconds(250),
            maxConcurrency: 3
        ) { section in
            if section == "They is ready." {
                try? await Task.sleep(for: .milliseconds(40))
                return "They are ready."
            }
            if section == "We was late." {
                try? await Task.sleep(for: .milliseconds(40))
                return "We were late."
            }
            try? await Task.sleep(for: .seconds(1))
            return "Slow rewrite."
        }
        let elapsed = started.duration(to: .now)
        XCTAssertTrue(result.timedOut)
        XCTAssertEqual(result.text, "They are ready.\n\nDo not send it.\n\nWe were late.")
        XCTAssertLessThan(Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18, 0.8)
    }

    // MARK: Workstream 3: Opt+1 grammar, chunking & layout

    func testOptOneRefereeAllowsSafeGrammarAndInflectionRepairsButBlocksUnsafeChanges() throws {
        guard TypoRepair.shared.lexicon(wait: true) != nil else { throw XCTSkip("words.txt is not in the test bundle") }
        XCTAssertTrue(OptOneReferee.groupVerdict(["was"], ["were"]).ok)
        XCTAssertTrue(OptOneReferee.groupVerdict(["there"], ["their"]).ok)
        XCTAssertTrue(OptOneReferee.groupVerdict(["could", "of"], ["could", "have"]).ok)
        XCTAssertTrue(OptOneReferee.groupVerdict([], ["to"]).ok)
        XCTAssertTrue(OptOneReferee.groupVerdict(["works"], ["work"]).ok)
        XCTAssertTrue(OptOneReferee.groupVerdict(["doesn't", "works"], ["doesn't", "work"]).ok)

        // Unsafe changes remain blocked.
        XCTAssertFalse(OptOneReferee.groupVerdict([], ["never"]).ok)
        XCTAssertFalse(OptOneReferee.groupVerdict([], ["tomorrow"]).ok)
        XCTAssertFalse(OptOneReferee.groupVerdict(["10"], ["12"]).ok)
        XCTAssertFalse(OptOneReferee.groupVerdict(["works"], ["work"], protectedTerms: ["works"]).ok)
    }

    func testOptOneContractionSplitAndApostropheStyle() {
        // 28 Nov 2026 live Opt+1: "let’say" came back "let say", "don’t" came back "don't" beside "I’m".
        XCTAssertTrue(OptOneReferee.groupVerdict(["let’say"], ["let's", "say"]).ok)
        XCTAssertFalse(OptOneReferee.groupVerdict(["blal's"], ["bla", "balls"]).ok)
        let merged = OptOneReferee.merge(source: "I’m fine. Stuff let’say you can", candidate: "I'm fine. Stuff let's say you can")
        XCTAssertEqual(OptOneReferee.keepTyped(merged.text, source: "I’m fine. Stuff let’say you can"),
                       "I’m fine. Stuff let’s say you can")
        XCTAssertEqual(OptOneReferee.matchingApostrophes("I don’t know", source: "i dont know, it's"), "I don't know")
        XCTAssertEqual(OptOneReferee.matchingApostrophes("I don't know", source: "dont know"), "I don't know")
    }

    func testOptOneRefereeMergePreservesAddedListMarkersAndGrammar() {
        let source = "things we need: apples, bananas and pears"
        let model = "Things we need:\n- apples\n- bananas\n- pears"
        let merged = OptOneReferee.merge(source: source, candidate: model)
        XCTAssertTrue(merged.text.contains("\n- apples"), merged.text)
        XCTAssertTrue(merged.text.contains("\n- bananas"), merged.text)
        XCTAssertTrue(merged.text.contains("\n- pears"), merged.text)

        let grammarSrc = "they was late and could of told us"
        let grammarCand = "They were late and could have told us."
        let grammarMerged = OptOneReferee.merge(source: grammarSrc, candidate: grammarCand)
        XCTAssertEqual(grammarMerged.text, "They were late and could have told us")

        let punctuatedSrc = "they was late and could of told us."
        let punctuatedMerged = OptOneReferee.merge(source: punctuatedSrc, candidate: grammarCand)
        XCTAssertEqual(punctuatedMerged.text, "They were late and could have told us.")
    }

    func testTypoFixChunksSkipFencedCodeAndSplitLongMultilineLists() {
        let text = "Intro note.\n```swift\nlet x = 1\n```\nFix the typo."
        let chunks = TypoFixModel.chunks(text)
        XCTAssertEqual(chunks.count, 3)
        XCTAssertEqual(chunks[0].passthrough, false)
        XCTAssertEqual(chunks[1].passthrough, true)
        XCTAssertEqual(chunks[1].body, "```swift\nlet x = 1\n```\n")
        XCTAssertEqual(chunks[2].passthrough, false)

        let singleNewlineLines = (1...9).map { "\($0). Check item number \($0) across all the modules cleanly today." }
            .joined(separator: "\n")
        let split = TypoFixModel.chunks(singleNewlineLines)
        XCTAssertEqual(split.count, 3)
        XCTAssertTrue(split.allSatisfy { !$0.passthrough })
        XCTAssertEqual(split.map { $0.lead + $0.body + $0.trail }.joined(), singleNewlineLines)
    }

    func testOptOneLayoutFormatsProseEvenWithInlineBackticks() {
        let longLine = "We " + Array(repeating: "word", count: 21).joined(separator: " ") + ". "
            + "Next " + Array(repeating: "next", count: 21).joined(separator: " ") + "."
        let input = "Check `Flow` status first.\n" + longLine
        let out = OptOneLayout.apply(source: input, edited: input)
        XCTAssertTrue(out.hasPrefix("Check `Flow` status first.\n"), out)
        XCTAssertTrue(out.contains("\n\n"), out)
    }

    // MARK: Workstream 4: Smarter PasteReadback & CursorPaster

    func testPasteReadbackVerifiesNBSPAndCRLFWithoutWeakeningNFDCheck() {
        let before = PasteFieldLook(value: "Hello ", caret: NSRange(location: 6, length: 0), sameTarget: true)
        let afterNBSP = PasteFieldLook(value: "Hello world\u{00A0}", caret: NSRange(location: 12, length: 0), sameTarget: true)
        XCTAssertEqual(PasteReadback.verdict(before: before, after: afterNBSP, inserted: "world ",
                                             replacing: NSRange(location: 6, length: 0)), .verified)

        let beforeCRLF = PasteFieldLook(value: "A\r\n", caret: NSRange(location: 3, length: 0), sameTarget: true)
        let afterCRLF = PasteFieldLook(value: "A\r\nB\r\nC", caret: NSRange(location: 7, length: 0), sameTarget: true)
        XCTAssertEqual(PasteReadback.verdict(before: beforeCRLF, after: afterCRLF, inserted: "B\nC",
                                             replacing: NSRange(location: 3, length: 0)), .verified)

        let beforeNFD = PasteFieldLook(value: "", caret: NSRange(location: 0, length: 0), sameTarget: true)
        let afterNFD = PasteFieldLook(value: "e\u{301}", caret: NSRange(location: 2, length: 0), sameTarget: true)
        XCTAssertEqual(PasteReadback.verdict(before: beforeNFD, after: afterNFD, inserted: "é",
                                             replacing: NSRange(location: 0, length: 0)), .unknown)
    }

    func testCursorPasterPreservesAbbreviationsLiteralsQuotesContractionsAndBlocks() {
        func insert(_ text: String, into field: String, at location: Int, replacing length: Int = 0,
                    preFormatted: Bool = true, app: String? = "com.apple.TextEdit") -> String {
            let range = NSRange(location: location, length: length)
            let payload = CursorPaster.resolvedInsertion(text, field: field, selection: range,
                                                        preFormatted: preFormatted, bundleID: app)
            return (field as NSString).replacingCharacters(in: range, with: payload)
        }

        // Abbreviations keep their final period even in mid-sentence non-preFormatted paste.
        XCTAssertEqual(insert("U.S.", into: "Visit ", at: 6, preFormatted: false), "Visit U.S.")
        XCTAssertEqual(insert("Dr.", into: "Ask ", at: 4, preFormatted: false), "Ask Dr.")
        // Quotes do not gain interior spaces.
        XCTAssertEqual(insert("detail", into: "Use \"\" now", at: 5), "Use \"detail\" now")
        XCTAssertEqual(insert("detail", into: "Use 「」 now", at: 5), "Use 「detail」 now")
        // Literals and contractions stay intact without spaces.
        XCTAssertEqual(insert("sample", into: "https://.example", at: 8), "https://sample.example")
        XCTAssertEqual(insert("mail", into: "name@.example", at: 5), "name@mail.example")
        XCTAssertEqual(insert("n", into: "can't", at: 2, replacing: 1), "can't")
        // Headings/fences break onto their own lines, while quoted blocks stay inline.
        XCTAssertEqual(insert("## Next", into: "Intro.", at: 6), "Intro.\n## Next")
        XCTAssertEqual(insert("- literal", into: "Use “” now", at: 5), "Use “- literal” now")
        // Non-doubling punctuation & ellipsis preservation.
        XCTAssertEqual(insert("Wait...", into: ".", at: 0), "Wait...")
        XCTAssertEqual(insert("Done.", into: "Well , ok", at: 5), "Well Done, ok")
        // Remembered boundary for block lines.
        XCTAssertEqual(CursorPaster.boundarySpaced("- First item", after: ":"), "\n- First item")
    }

    // MARK: Opt+1 partial-selection smart paste & multi-line preservation

    func testOptOnePartialSelectionCasingAndBoundaryWhitespace() {
        let midCtx = PasteFieldContext.SelectionContext(before: "work ", after: "and get it done asap ", source: .located)
        // Jordan's exact repro: mid-sentence lowercase word stays lowercase & preserves single space before "and".
        XCTAssertEqual(
            PasteFieldContext.replacement("Efficiently", original: "effeicnietly ", context: midCtx),
            "efficiently "
        )
        // When surrounding `after` already starts with a space, the duplicate boundary space is collapsed.
        let dupAfterCtx = PasteFieldContext.SelectionContext(before: "work ", after: " and get it done asap ", source: .located)
        XCTAssertEqual(
            PasteFieldContext.replacement("Efficiently", original: "effeicnietly ", context: dupAfterCtx),
            "efficiently"
        )
        // Mid-sentence proper noun, initialism, "I", and user-typed uppercase stay capitalized.
        XCTAssertEqual(
            PasteFieldContext.replacement("ZentroX", original: "zentrox", context: midCtx),
            "ZentroX"
        )
        XCTAssertEqual(
            PasteFieldContext.replacement("I", original: "i", context: midCtx),
            "I"
        )
        let afterComma = PasteFieldContext.SelectionContext(before: "Visit, ", after: " now", source: .exact)
        XCTAssertEqual(
            PasteFieldContext.replacement("U.S.", original: "u.s.", context: afterComma),
            "U.S."
        )
        XCTAssertEqual(
            PasteFieldContext.replacement("Efficiently", original: "Effeicnietly", context: midCtx),
            "Efficiently"
        )
        // Mid-word cut stays mid-sentence lowercase.
        let midWord = PasteFieldContext.SelectionContext(before: "foo", after: "bar", source: .exact)
        XCTAssertEqual(PasteFieldContext.replacement("Bar", original: "brr", context: midWord), "bar")
        XCTAssertEqual(PasteFieldContext.sentencePosition(before: "Tasks: ", source: .exact), .mid)

        // Sentence start contexts capitalize normally.
        for startBefore in ["", "Done. ", "Line one\n", "- ", "1. ", "\""] {
            let ctx = PasteFieldContext.SelectionContext(before: startBefore, after: "", source: .exact)
            XCTAssertEqual(PasteFieldContext.sentencePosition(before: startBefore, source: .exact), .start, "Expected .start for \(startBefore.debugDescription)")
            XCTAssertEqual(PasteFieldContext.replacement("Efficiently", original: "effeicnietly", context: ctx), "Efficiently")
        }

        // Unknown context: lone single word stays lowercase; 4+ word fragment or sentence keeps capital.
        let unknown = PasteFieldContext.SelectionContext(before: "", after: "", source: .unknown)
        XCTAssertEqual(PasteFieldContext.replacement("Efficiently", original: "effeicnietly", context: unknown), "efficiently")
        XCTAssertFalse(Qwen3Polisher.optOneStartsSentence(source: "ok thanks", context: unknown))
        XCTAssertTrue(Qwen3Polisher.optOneStartsSentence(source: "work effeicnietly and finish", context: unknown))

        // Mid-sentence added '?'/'!' is stripped when following word starts lowercase; leading space with double space kept if already typed.
        let midQuestion = PasteFieldContext.SelectionContext(before: "work ", after: " and ship", source: .exact)
        XCTAssertEqual(PasteFieldContext.replacement("Efficiently?", original: "effeicnietly", context: midQuestion), "efficiently")
        let trailingDouble = PasteFieldContext.SelectionContext(before: "work  ", after: "done", source: .exact)
        XCTAssertEqual(PasteFieldContext.replacement("fast", original: "fsat", context: trailingDouble), "fast")
        // Block layout suppressed on mid-line selections, enabled on whole-line selections.
        XCTAssertFalse(PasteFieldContext.allowsBlockLayout(context: midQuestion))
        XCTAssertTrue(PasteFieldContext.allowsBlockLayout(context: PasteFieldContext.SelectionContext(before: "Intro:\n", after: "\nNext", source: .exact)))
    }

    func testPasteFieldContextLocateSelectionHandlesUniqueNearWindowAmbiguousAndNBSP() {
        let field = "first word and second word plus unique_token and another word"
        let uRange = PasteFieldContext.locateSelection("unique_token", in: field)
        XCTAssertEqual(uRange.map { (field as NSString).substring(with: $0) }, "unique_token")

        // Ambiguous with no hint -> nil; with nearby hint -> picks nearest within 256.
        XCTAssertNil(PasteFieldContext.locateSelection("word", in: field, near: nil))
        let secondIdx = (field as NSString).range(of: "second word").location + 7
        let picked = PasteFieldContext.locateSelection("word", in: field, near: secondIdx)
        XCTAssertEqual(picked?.location, secondIdx)

        // Equidistant or outside 256-char window -> nil.
        let farField = "word" + String(repeating: " x", count: 200) + " word"
        XCTAssertNil(PasteFieldContext.locateSelection("word", in: farField, near: 350, maxDistance: 40))

        // NBSP in Electron value matches regular space in selection.
        let nbspField = "work\u{00A0}effeicnietly\u{00A0}now"
        let found = PasteFieldContext.locateSelection("effeicnietly now", in: nbspField)
        XCTAssertEqual(found?.location, 5)
    }

    func testOptOneRefereePreservesDistinctWordsAndLineBreaks() throws {
        guard TypoRepair.shared.lexicon(wait: true) != nil else { throw XCTSkip("words.txt is not in the test bundle") }
        // 2 -> 1 distinct word drop blocked ("ah shi" -> "Shi", "sm wwierd" -> "weird").
        XCTAssertFalse(OptOneReferee.groupVerdict(["ah", "shi"], ["Shi"]).ok)
        XCTAssertFalse(OptOneReferee.groupVerdict(["sm", "wwierd"], ["weird"]).ok)
        // Genuine split single word ("some thnig" -> "something") remains allowed.
        XCTAssertTrue(OptOneReferee.groupVerdict(["some", "thnig"], ["something"]).ok)

        // Line-opening filler removal preserves the newline before the next surviving word.
        let fillerLine = OptOneReferee.finish(source: "line one\num line two", model: "Line one\nline two", protectedTerms: [])
        XCTAssertEqual(fillerLine.text, "Line one\nLine two")

        // Jordan's full multi-line repro keeps every line break, "sm", "ah", and fixes typos.
        let src = "\n\nand like this forr exmaple also does\nsm wwierd\n\n\nah shi idkkk"
        let badModel = "\n\nAnd like this for example also does weird\n\nShi idk"
        let res = OptOneReferee.finish(source: src, model: badModel, protectedTerms: [])
        XCTAssertTrue(res.text.contains("for example"), res.text)
        XCTAssertTrue(res.text.contains("\nsm weird\n\n\n"), res.text)
        XCTAssertTrue(res.text.contains("Ah shi idk"), res.text)
        XCTAssertFalse(res.text.contains("Shi"), res.text)
        XCTAssertFalse(res.text.contains("IDK"), res.text)
    }

    // MARK: Dictation confidence ranking, error-aware retrieval & 600-char field context

    func testTranscriptionServiceRanksSuspectsByLowestConfidenceAndDropsBoostedTerms() {
        func tok(_ piece: String, _ conf: Float) -> TokenTiming {
            TokenTiming(token: piece, tokenId: 0, startTime: 0, endTime: 0, confidence: conf)
        }
        var timings: [TokenTiming] = []
        // Put 10 mildly unsure (0.60) words early, then 2 very unsure (0.12, 0.25) words at the end.
        for i in 0..<10 { timings.append(tok(" word\(i)", 0.60)) }
        timings.append(tok(" zentroo", 0.12))
        timings.append(tok(" qween", 0.25))

        let suspects = TranscriptionService.extractSuspectWords(from: timings, confidenceThreshold: 0.65)
        XCTAssertEqual(suspects?.count, 8)
        XCTAssertEqual(suspects?.prefix(2).map { $0 }, ["zentroo", "qween"])

        // Filter drops "zentroo" once ASRVocabularyBoost replaces it with "Zentro", keeping "qween".
        let filtered = TranscriptionService.filterSuspectWords(suspects, presentIn: "Zentro and qween test")
        XCTAssertEqual(filtered?.first, "qween")
        XCTAssertFalse(filtered?.contains("zentroo") == true)
    }

    func testGeneralCleanupPrioritizesErrorAwareSuspectMatchesAndSanitizerKeepsCursorEnd() {
        let vocab = ["Alpha", "Beta", "Gamma", "Delta", "Epsilon", "Zeta", "Eta", "Theta", "Iota", "Kappa", "Lambda", "Mu", "Codex"]
        let transcript = "alpha beta gamma delta epsilon zeta eta theta iota kappa lambda mu codecs"
        let matched = GeneralCleanupModel.relevantVocabulary(
            for: transcript,
            suspectWords: ["codecs"],
            vocabulary: vocab,
            maxTerms: 6
        )
        XCTAssertEqual(matched.first, "Codex")
        XCTAssertEqual(matched.count, 6)

        // Handles/usernames stay out of unambiguous confusable suspects.
        XCTAssertFalse(TextFormatter.unambiguousConfusableSuspects(in: "ask fortun8te about you and test").contains("fortun8te"))
        XCTAssertFalse(TextFormatter.unambiguousConfusableSuspects(in: "you test house").contains("you"))
        XCTAssertTrue(TextFormatter.unambiguousConfusableSuspects(in: "yoat check").contains("yoat"))

        // Field sanitizer preserves the tail (text immediately before cursor) instead of truncating it away.
        let wide = String(repeating: "old ", count: 80) + "recent_cursor_symbol"
        let sanitized = Qwen3Polisher.sanitizeUntrustedField(wide, maxChars: 60)
        XCTAssertTrue(sanitized.hasSuffix("recent_cursor_symbol"), sanitized)
    }
}
