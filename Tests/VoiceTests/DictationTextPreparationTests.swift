import XCTest
@testable import Voice

final class DictationTextPreparationTests: XCTestCase {
    @MainActor func testCleanupPreservesExactFilenameCase() {
        XCTAssertEqual(DictationTextPreparation.finalize(polished: "Open the archive-2.txt file.", formatted: "open the Archive-2.TXT file"),
                       "Open the Archive-2.TXT file.")
        XCTAssertEqual(DictationTextPreparation.preservingFilenameCase("Use a.Pdf and b.Pdf.", original: "Use A.pdf, a.pdf and b.pdf."),
                       "Use a.Pdf and b.pdf.")
    }

    func testExactDictionarySpellingsProtectSimilarWordsAndLiterals() {
        let input = "fortakit and demo board can wait. Don't change fortakits, https://fortakit.example, or `fortakit`."
        let expected = input.replacingOccurrences(of: "fortakit and demo board", with: "FortaKit and Demo Board")
        XCTAssertEqual(ProperNounVocabulary.applyPreferredSpelling(input, terms: ["FortaKit", "Fortakit", "Demo Board"]), expected)
    }

    @MainActor func testEmptyAndUnsupportedScriptDoNotCreatePasteText() {
        let formatter = TextFormatter(config: TextFormatterConfig())
        XCTAssertEqual(DictationTextPreparation.prepare(segments: [], formatter: formatter, pressEnterEnabled: true, autoPaste: true).rejection, .empty)
        XCTAssertTrue(DictationTextPreparation.predominantlyNonLatin("Привет мир"))
        XCTAssertFalse(DictationTextPreparation.predominantlyNonLatin("Please send the notes tomorrow"))
    }
    @MainActor func testDeliveryNeverSubmitsWhenAutoPasteIsDisabled() {
        let parsed = TrailingPressEnter.Parsed(text: "Send this.", shouldSubmit: true)
        let intent = DictationTextPreparation.delivery(autoCopy: false, autoPaste: false, skipPolish: false,
            formatted: "send this", final: "Send this.", fieldContextProvided: true, command: parsed)
        XCTAssertFalse(intent.shouldPaste)
        XCTAssertFalse(intent.shouldSubmit)
        XCTAssertTrue(intent.restoreClipboard)
        XCTAssertFalse(intent.requireCapturedTarget)
    }
    @MainActor func testEmptyModelOutputKeepsFormattedText() {
        XCTAssertEqual(DictationTextPreparation.finalize(polished: "   ", formatted: "A synthetic line."), "A synthetic line.")
    }

    @MainActor func testLiveDictationDistinguishesHesitationsFromLiteralMentions() {
        let formatter = TextFormatter(config: TextFormatterConfig())
        func finish(_ text: String) -> String {
            DictationTextPreparation.finishAutomaticDictation(text, original: text,
                formatter: formatter, cleanupEnabled: true, isCode: false)
        }
        XCTAssertEqual(finish("Uhh, check the animation. Ahh, then try again."), "Check the animation. Then try again.")
        XCTAssertEqual(finish("Explain the word uhh. Keep `ahh` unchanged."), "Explain the word uhh. Keep `ahh` unchanged.")
        XCTAssertEqual(finish("Ahh, uhh."), "")
        XCTAssertEqual(finish("Check the uh, microphone."), "Check the microphone.")
        XCTAssertEqual(finish("Remove the um, please."), "Remove the um, please.")
        XCTAssertEqual(finish("Explain the word ahh."), "Explain the word ahh.")
        XCTAssertEqual(DictationFinalPass.apply("Check the uh, microphone."), "Check the uh, microphone.")
    }

    @MainActor func testLiveDictationRepairsExplicitBreaksAndCorrectionsOnly() {
        var config = TextFormatterConfig()
        func finish(_ text: String, source: String? = nil, isCode: Bool = false) -> String {
            DictationTextPreparation.finishAutomaticDictation(text, original: source ?? text,
                formatter: TextFormatter(config: config), cleanupEnabled: true, isCode: isCode)
        }
        XCTAssertEqual(finish("Check the light. New line. Test the mic. Next line. Open PURE."),
                       "Check the light.\nTest the mic.\nOpen PURE.")
        XCTAssertEqual(finish("Point one fix the light. Point two test the mic."),
                       "1. Fix the light\n2. Test the mic")
        XCTAssertEqual(finish("Review Tuesday, oh no, I meant Thursday."), "Review Thursday.")
        XCTAssertEqual(finish("Review 3, no, I meant 5."), "Review 5.")
        XCTAssertEqual(finish("I didn't say Tuesday, no, I meant Thursday."),
                       "I didn't say Tuesday, no, I meant Thursday.")
        XCTAssertEqual(finish("Use floor, oh no, I meant Flow."), "Use floor, oh no, I meant Flow.")
        XCTAssertEqual(finish("Say new line and then say next line again."), "Say new line and then say next line again.")
        XCTAssertEqual(finish("- Check the light. - Test the mic.", source: "- Check the light.\n- Test the mic."),
                       "- Check the light.\n- Test the mic.")
        XCTAssertEqual(finish("One new line Two new line Three", isCode: true), "One new line Two new line Three")
        config.interpretVoiceCommands = false
        XCTAssertEqual(finish("One new line Two new line Three"), "One new line Two new line Three")
    }

    @MainActor func testLiveDictationKeepsListStructureAcrossExistingLineBreaks() {
        let formatter = TextFormatter(config: TextFormatterConfig())
        func finish(_ text: String, source: String? = nil) -> String {
            DictationTextPreparation.finishAutomaticDictation(text, original: source ?? text,
                formatter: formatter, cleanupEnabled: true, isCode: false)
        }
        XCTAssertEqual(finish("Plan:\nPoint one open docs.\nPoint two check settings.\nThanks."),
                       "Plan:\n1. Open docs\n2. Check settings\nThanks.")
        XCTAssertEqual(finish("Plan:\n  Point one use AND\n  Point two use OR."),
                       "Plan:\n  1. Use AND\n  2. Use OR")
        XCTAssertEqual(finish("1. Milk 2. Eggs\n3. Bread", source: "1. Milk\n2. Eggs\n3. Bread"),
                       "1. Milk\n2. Eggs\n3. Bread")
        XCTAssertEqual(finish("1. Milk and cream 2. Eggs\n3. Bread", source: "1. Milk\n2. Eggs\n3. Bread"),
                       "1. Milk and cream 2. Eggs\n3. Bread")
        let separated = "Point one still has marks.\nKeep this line.\nPoint two has scratches."
        XCTAssertEqual(finish(separated), separated)
        let ordinals = "First impressions last.\nSecond chances matter."
        XCTAssertEqual(finish(ordinals), ordinals)
    }

    @MainActor func testAutomaticExclamationsAreCalmedWithoutChangingDictatedPunctuation() {
        XCTAssertEqual(DictationTextPreparation.calmAutomaticExclamations(
            "Hello! Please check the spacing! Really?!", original: "Hello! Please check the spacing. Really?"),
            "Hello! Please check the spacing. Really?")
        XCTAssertEqual(DictationTextPreparation.calmAutomaticExclamations(
            "Ship it!!! Ship it!", original: "Ship it exclamation mark. Ship it."),
            "Ship it! Ship it.")
        XCTAssertEqual(DictationTextPreparation.calmAutomaticExclamations(
            "Check `enabled!`, then https://example.com/path! Next!",
            original: "Check `enabled!`, then https://example.com/path! Next."),
            "Check `enabled!`, then https://example.com/path! Next.")
        let fence = "```swift\nvalue!\n```\nContinue"
        XCTAssertEqual(DictationTextPreparation.calmAutomaticExclamations(fence + "!", original: fence),
                       fence + ".")
    }

    func testDelayedPasteRefusesToFollowTheUserToAnotherApp() {
        XCTAssertTrue(CursorPaster.canPasteInApp(captured: "com.example.editor", current: "com.example.editor"))
        XCTAssertFalse(CursorPaster.canPasteInApp(captured: "com.example.editor", current: "com.example.chat"))
        XCTAssertFalse(CursorPaster.canPasteInApp(captured: "com.example.editor", current: nil))
        XCTAssertTrue(CursorPaster.canPasteInApp(captured: nil, current: "com.example.editor"))
    }

    func testPasteSpacingUsesBothSidesOfTheLiveSelection() {
        let chrome = "com.google.Chrome"
        func paste(_ text: String, into field: String, at location: Int, replacing length: Int = 0) -> String {
            let selection = NSRange(location: location, length: length)
            let insertion = CursorPaster.resolvedInsertion(text, field: field, selection: selection,
                                                          preFormatted: true, bundleID: chrome)
            return (field as NSString).replacingCharacters(in: selection, with: insertion)
        }

        XCTAssertEqual(paste(" there ", into: "Hello ", at: 6), "Hello there")
        XCTAssertEqual(paste("there", into: "Hello", at: 5), "Hello there")
        XCTAssertEqual(paste(" there ", into: "Hello, friend", at: 5), "Hello there, friend")
        XCTAssertEqual(paste("a ", into: "HelloBRIDGEworld", at: 5, replacing: 6), "Helloaworld")
        XCTAssertEqual(paste("there", into: "Hello old world", at: 5, replacing: 5), "Hello there world")
        XCTAssertEqual(paste(" detail ", into: "Read () now", at: 6), "Read (detail) now")
        XCTAssertEqual(paste(" 🎉 ", into: "Done ", at: 5), "Done 🎉")
        XCTAssertEqual(paste("one", into: "👩🏽‍💻 two", at: "👩🏽‍💻 ".utf16.count), "👩🏽‍💻 one two")
        XCTAssertEqual(paste("World.", into: "Hello .", at: 6), "Hello World.")
        XCTAssertEqual(paste(", then leave.", into: "Take it", at: 7), "Take it, then leave.")
        XCTAssertEqual(paste("\nNext line", into: "One line", at: 8), "One line\nNext line")
    }

    // MARK: - Back-to-back dictations: a space after text Flow cannot read (22 Nov 2026 glue bug)

    func testSpaceAfterSentencePunctuationOrALetter() {
        XCTAssertEqual(CursorPaster.boundarySpaced("I've also noticed", after: "!"), " I've also noticed")
        XCTAssertEqual(CursorPaster.boundarySpaced("The term", after: "."), " The term")
        XCTAssertEqual(CursorPaster.boundarySpaced("Also, the sound", after: "k"), " Also, the sound")
        XCTAssertEqual(CursorPaster.boundarySpaced("Next", after: ":"), " Next")
        XCTAssertEqual(CursorPaster.boundarySpaced("Next", after: ";"), " Next")
        XCTAssertEqual(CursorPaster.boundarySpaced("2 things", after: "9"), " 2 things")
    }

    func testNoSpaceWhenTheFieldEndsWithSpaceOrNewline() {
        XCTAssertEqual(CursorPaster.boundarySpaced("Next", after: " "), "Next")
        XCTAssertEqual(CursorPaster.boundarySpaced("Next", after: "\n"), "Next")
    }

    func testNoSpaceWhenTheNewTextStartsWithPunctuation() {
        XCTAssertEqual(CursorPaster.boundarySpaced(", then leave", after: "k"), ", then leave")
        XCTAssertEqual(CursorPaster.boundarySpaced("(see below)", after: "!"), "(see below)")
        XCTAssertEqual(CursorPaster.boundarySpaced("...and so", after: "."), "...and so")
        XCTAssertEqual(CursorPaster.boundarySpaced("\"Quoted\"", after: "."), "\"Quoted\"")
    }

    func testNoSpaceWhenNothingIsRemembered() {
        XCTAssertEqual(CursorPaster.boundarySpaced("Next", after: nil), "Next")
    }

    func testUnreadableFieldUsesTheRememberedPasteEnd() {
        // Field and caret unreadable (no readback): the previous paste ended with "!".
        XCTAssertEqual(CursorPaster.resolvedInsertion("I've also noticed", field: nil, selection: nil,
                                                      preFormatted: true, bundleID: "com.t3tools.t3code",
                                                      rememberedEnd: "!"), " I've also noticed")
        // Readable field but no caret: same rule.
        XCTAssertEqual(CursorPaster.resolvedInsertion("The term", field: "Just work it out!", selection: nil,
                                                      preFormatted: true, bundleID: "com.t3tools.t3code",
                                                      rememberedEnd: "!"), " The term")
        // Without a remembered paste, the payload is unchanged.
        XCTAssertEqual(CursorPaster.resolvedInsertion("The term", field: nil, selection: nil,
                                                      preFormatted: true, bundleID: "com.t3tools.t3code"), "The term")
    }

    func testRememberedBoundaryNormalizesOnlyHorizontalPadding() {
        func insertion(_ input: String, after previous: Character) -> String {
            CursorPaster.resolvedInsertion(input, field: nil, selection: nil, preFormatted: true,
                                           bundleID: "com.t3tools.t3code", rememberedEnd: previous)
        }
        XCTAssertEqual(insertion("  next words", after: " "), "next words")
        XCTAssertEqual(insertion("  next words", after: "."), " next words")
        XCTAssertEqual(insertion("  , then leave", after: "e"), ", then leave")
        XCTAssertEqual(insertion("\nNext line", after: "."), "\nNext line")
    }

    func testProsePhraseSplitsAtTheLiveCaretWithoutBreakingIdentifierReplacements() {
        let caret = NSRange(location: 5, length: 0)
        XCTAssertEqual(CursorPaster.resolvedInsertion("new text", field: "Helloworld", selection: caret,
            preFormatted: true, bundleID: "com.t3tools.t3code"), " new text ")
        XCTAssertEqual(CursorPaster.resolvedInsertion(" new ", field: "Helloworld", selection: caret,
            preFormatted: true, bundleID: "com.t3tools.t3code"), " new ")
        XCTAssertEqual(CursorPaster.resolvedInsertion(" Value ", field: "helloToken", selection: caret,
            preFormatted: true, bundleID: "com.apple.dt.Xcode"), "Value")
        XCTAssertEqual(CursorPaster.resolvedInsertion(" New ", field: "helloToken", selection: caret,
            preFormatted: true, bundleID: "com.t3tools.t3code"), "New")
        XCTAssertEqual(CursorPaster.resolvedInsertion("new words", field: "HelloBRIDGEworld",
            selection: NSRange(location: 5, length: 6), preFormatted: true,
            bundleID: "com.t3tools.t3code"), "new words")
    }

    func testRememberedPasteAppliesOnlyForTenMinutesInTheSameApp() {
        XCTAssertTrue(CursorPaster.rememberedPasteApplies(recordedBundle: "a", currentBundle: "a", age: 5,
                                                          sameField: true, sameWindowTitle: nil, interactionSincePaste: false))
        XCTAssertFalse(CursorPaster.rememberedPasteApplies(recordedBundle: "a", currentBundle: "a", age: 601,
                                                           sameField: true, sameWindowTitle: nil, interactionSincePaste: false))
        XCTAssertFalse(CursorPaster.rememberedPasteApplies(recordedBundle: "a", currentBundle: "b", age: 5,
                                                           sameField: true, sameWindowTitle: nil, interactionSincePaste: false))
        XCTAssertFalse(CursorPaster.rememberedPasteApplies(recordedBundle: "a", currentBundle: "a", age: -1,
                                                           sameField: true, sameWindowTitle: nil, interactionSincePaste: false))
        XCTAssertFalse(CursorPaster.rememberedPasteApplies(recordedBundle: nil, currentBundle: nil, age: 5,
                                                           sameField: nil, sameWindowTitle: nil, interactionSincePaste: false))
    }

    func testElectronFieldIdentityFallsBackToWindowTitleWithoutAClickOrAppSwitch() {
        // T3 Code re-wraps the editor: the field differs, but the same window and no click means the same spot.
        XCTAssertTrue(CursorPaster.rememberedPasteApplies(recordedBundle: "com.t3tools.t3code", currentBundle: "com.t3tools.t3code",
                                                          age: 20, sameField: false, sameWindowTitle: true,
                                                          interactionSincePaste: false))
        XCTAssertTrue(CursorPaster.rememberedPasteApplies(recordedBundle: "com.t3tools.t3code", currentBundle: "com.t3tools.t3code",
                                                          age: 20, sameField: nil, sameWindowTitle: true,
                                                          interactionSincePaste: false))
    }

    func testClicksWhileDrawingKeepTheRememberedEndInTheSameField() {
        func applies(field: Bool?, title: Bool? = true, box: Bool? = nil, typed: Bool = false) -> Bool {
            CursorPaster.rememberedPasteApplies(recordedBundle: "com.t3tools.t3code", currentBundle: "com.t3tools.t3code", age: 90,
                sameField: field, sameWindowTitle: title, interactionSincePaste: true, sameBox: box, typedSincePaste: typed)
        }
        XCTAssertTrue(applies(field: true))
        XCTAssertTrue(applies(field: false, box: true))
        XCTAssertFalse(applies(field: false, box: false), "another field in the same window")
        XCTAssertFalse(applies(field: false))
        XCTAssertFalse(applies(field: true, typed: true), "typed or sent since")
        XCTAssertEqual(CursorPaster.sameBox(CGRect(x: 300, y: 700, width: 800, height: 60), CGRect(x: 300, y: 500, width: 800, height: 260)), true)
        XCTAssertEqual(CursorPaster.sameBox(CGRect(x: 300, y: 700, width: 800, height: 60), CGRect(x: 20, y: 40, width: 200, height: 30)), false)
    }

    func testADifferentOrUnknownWindowTitleBreaksTheElectronMatch() {
        XCTAssertFalse(CursorPaster.rememberedPasteApplies(recordedBundle: "a", currentBundle: "a", age: 20,
                                                           sameField: false, sameWindowTitle: false, interactionSincePaste: false))
        XCTAssertFalse(CursorPaster.rememberedPasteApplies(recordedBundle: "a", currentBundle: "a", age: 20,
                                                           sameField: false, sameWindowTitle: nil, interactionSincePaste: false))
    }

    func testUnknownCaretKeepsTheDictatedPayload() {
        XCTAssertEqual(CursorPaster.resolvedInsertion("New text", field: "Existing.", selection: nil,
                                                      preFormatted: true, bundleID: "com.google.Chrome"), "New text")
        XCTAssertEqual(CursorPaster.resolvedInsertion(" New text ", field: "", selection: nil,
                                                      preFormatted: true, bundleID: "com.apple.TextEdit"), "New text")
    }
    func testLiteralLinksAndNamesSurvivePresentationPasses() {
        let input = "send Jane Smith the notes at https://example.com/brief"
        for output in [Qwen3Polisher.applyPostprocessor(input, userVocabulary: nil, cleanupLevel: "light"),
                       Qwen3Polisher.applyMinimalPostprocessor(input, userVocabulary: nil)] {
            XCTAssertTrue(output.contains("https://example.com/brief"), output)
            XCTAssertTrue(output.contains("Jane Smith"), output)
            XCTAssertFalse(output.contains("example. Com"), output)
        }
    }

    func testLongDictationLaysOutTopicsWithoutLosingWords() {
        let topic = "Please check the brightness setting before changing it. Keep the regular level when boost is disabled."
        let other = "Also check the microphone list and keep the selected device. If it disconnects, use the saved preference when it returns."
        let original = Array(repeating: topic + " " + other, count: 4).joined(separator: " ")
        let formatted = DictationParagraphs.format(original)
        XCTAssertTrue(formatted.contains("\n\nAlso check"))
        XCTAssertEqual(formatted.split(whereSeparator: \.isWhitespace), original.split(whereSeparator: \.isWhitespace))
    }

    func testShortAndStructuredInputStayUnchanged() {
        let short = "One short thought. Also another one."
        let list = Array(repeating: "- An existing item with a label and some more words.", count: 20).joined(separator: "\n")
        XCTAssertEqual(DictationParagraphs.format(short), short)
        XCTAssertEqual(DictationParagraphs.format(list), list)
    }

    func testAdjoiningWindowsOnlyDeduplicateWhenTheyShareAudio() {
        let left = "Keep the backup."
        let right = "Keep the backup. Then write the summary."
        XCTAssertEqual(TranscriptionService.mergeChunkBoundary(left: left, right: right, leftConf: 0.9,
            rightConf: 0.9, maxWords: 10, sharesAudio: false).0, left + " " + right)
        XCTAssertEqual(TranscriptionService.mergeChunkBoundary(left: left, right: right, leftConf: 0.9,
            rightConf: 0.9, maxWords: 10, sharesAudio: true).0, right)
    }

    func testOnlyExactDigitalSilenceSkipsADecodeWindow() {
        XCTAssertFalse(TranscriptionService.hasAcousticSignal([Float](repeating: 0, count: 232_000)[...]))
        XCTAssertTrue(TranscriptionService.hasAcousticSignal([0, 0, Float(0.00001), 0][...]))
    }

    @MainActor func testCleanupSectionsPreferSentenceEndsAndLeaveBreaksOutside() {
        let source = "Read the report. Mark page 15. Save it.\n\n  Next section."
        let ranges = DictationTextPreparation.cleanupSections(in: source, limit: 30)
        XCTAssertEqual(ranges.map { String(source[$0]) },
                       ["Read the report. Mark page 15.", "Save it.", "Next section."])
        XCTAssertEqual(String(source[ranges[1].upperBound..<ranges[2].lowerBound]), "\n\n  ")
        let token = "https://example.com/" + String(repeating: "x", count: 70)
        let withLiteral = token + "\n   See it."
        let safeSections = DictationTextPreparation.cleanupSections(in: withLiteral, limit: 30)
        XCTAssertEqual(safeSections.map { String(withLiteral[$0]) }, ["See it."])
    }

    @MainActor func testSectionCleanupRetainsGrammarFixesAndVerbatimUnsafeSections() async {
        let source = "They is ready tomorrow.\n\n  Do not send archive-2.txt.\n\nKeep page 15."
        let ranges = DictationTextPreparation.cleanupSections(in: source)
        let result = await DictationTextPreparation.cleanSections(in: source, ranges: ranges, deadline: .now + .seconds(1)) {
            switch $0 {
            case "They is ready tomorrow.": return "They are ready tomorrow."
            case "Do not send archive-2.txt.": return "Send archive-3.txt."
            default: return nil
            }
        }
        XCTAssertFalse(result.timedOut)
        XCTAssertEqual(result.text, "They are ready tomorrow.\n\n  Do not send archive-2.txt.\n\nKeep page 15.")
    }

    @MainActor func testSectionTimeoutRetainsEarlierFixAndAllRemainingText() async {
        let source = "They is ready tomorrow.\n\nDo not send it.\n\nKeep page 15."
        let ranges = DictationTextPreparation.cleanupSections(in: source)
        let result = await DictationTextPreparation.cleanSections(in: source, ranges: ranges, deadline: .now + .milliseconds(200)) {
            if $0 == "They is ready tomorrow." { return "They are ready tomorrow." }
            try? await Task.sleep(for: .seconds(1))
            return "Late edit."
        }
        XCTAssertTrue(result.timedOut)
        XCTAssertEqual(result.text, "They are ready tomorrow.\n\nDo not send it.\n\nKeep page 15.")
    }

    /// 22 Nov 2026 replay under load: a 160-word section took just over 4 s, and the old flat 4 s cap
    /// pasted the whole dictation uncleaned. A long section now gets the model's own request time.
    @MainActor func testSlowLongSectionStillCountsInsideTheDeadline() async {
        let long = Array(repeating: "they is ready", count: 34).joined(separator: " ") + "."
        let source = long + "\n\nKeep page 15."
        let ranges = DictationTextPreparation.cleanupSections(in: source)
        let result = await DictationTextPreparation.cleanSections(in: source, ranges: ranges, deadline: .now + .seconds(10)) {
            guard $0 == long else { return nil }
            try? await Task.sleep(for: .milliseconds(4_300))
            return long.replacingOccurrences(of: "they is", with: "they are")
        }
        XCTAssertFalse(result.timedOut)
        XCTAssertTrue(result.text.hasPrefix("they are ready they are ready"))
        XCTAssertTrue(result.text.hasSuffix("\n\nKeep page 15."))
    }
}
