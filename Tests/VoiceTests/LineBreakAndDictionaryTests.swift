import XCTest
@testable import Voice

/// Line breaks, lists and the dictionary (22 Nov 2026: "It still really doesn't do proper line breaks").
final class LineBreakAndDictionaryTests: XCTestCase {
    private func words(_ s: String) -> [String] {
        s.split(whereSeparator: { $0.isWhitespace }).map(String.init)
    }

    // MARK: Readable paragraphs

    func testMediumDictationBecomesShortParagraphs() {
        let a = "The new pill looks good and it's way smaller than before, which I really like, and the animation is smooth now."
        let b = "Also, the dictionary still doesn't pick up new words until I restart Flow, which is annoying because I add words all the time."
        let out = DictationParagraphs.formatDictation(a + " " + b)
        XCTAssertEqual(out, a + "\n\n" + b)
    }

    func testLongDictationSplitsIntoSeveralParagraphsAndKeepsEveryWord() {
        let input = """
        Please make sure we've removed the legacy Flow app as well. I do like how clean the legacy Flow app was. \
        Right now our meetings tab in the PURE app is really complicated and it looks quite bad, but the dictations \
        tab looks fine. The statistics are kind of mid. I don't know why if I click on statistics it brings me to a \
        page that is weirdly spaced out, but okay. The words tab and the style tab we could probably merge and rework \
        so it's cleaner and better. Because right now I would never use the words tab, and the style tab has too many \
        hidden tabs. The meetings tab can probably be improved far more as well. I don't know.
        """
        let out = DictationParagraphs.formatDictation(input)
        let paragraphs = out.components(separatedBy: "\n\n")
        XCTAssertGreaterThanOrEqual(paragraphs.count, 2)
        XCTAssertLessThanOrEqual(paragraphs.count, 4)
        XCTAssertEqual(words(out), words(input))
        // A sentence that carries on the last one never opens a paragraph.
        XCTAssertFalse(paragraphs.contains { $0.hasPrefix("Because") })
        XCTAssertTrue(paragraphs.allSatisfy { words($0).count >= 10 })
    }

    func testShortMessagesStayOneLine() {
        for text in ["Just refine it even more.",
                     "Make sure it works. Also, ship it. Then tell me.",
                     "Also, I feel like the style is sometimes a bit too much. I don't know.",
                     "The first one is better than the second one, I think."] {
            XCTAssertEqual(DictationParagraphs.formatDictation(text), text)
        }
    }

    func testThirtyWordsWithoutATopicChangeStayOneParagraph() {
        let text = "I think right now I hate the purple gradient and it's one of the worst versions so far. Two versions back it was a lot better already, honestly."
        XCTAssertEqual(DictationParagraphs.formatDictation(text), text)
    }

    func testEnumerationWithLeadInBecomesAList() {
        let input = "There are three things I want you to fix today. First, the Routines page. Second, the meetings tab. Third, the storage view."
        XCTAssertEqual(DictationParagraphs.formatDictation(input),
                       "There are three things I want you to fix today.\n\n1. The Routines page.\n2. The meetings tab.\n3. The storage view.")
    }

    // MARK: Formatter

    func testTabIsAWordNotAKey() {
        let out = TextFormatter().format("the meetings tab is empty and the voice tab looks fine")
        XCTAssertTrue(out.contains("meetings tab is empty"), out)
        XCTAssertTrue(out.contains("voice tab looks fine"), out)
    }

    func testNewLineCommandKeepsItsBreakAfterAFullStop() {
        XCTAssertEqual(TextFormatter().format("Make the pill smaller. New line. Make the card wider."),
                       "Make the pill smaller.\nMake the card wider.")
        XCTAssertEqual(TextFormatter().format("Hey Noor new line can you send me the file new line thanks"),
                       "Hey Noor\nCan you send me the file\nThanks.")
    }

    func testSpokenAndBeforeTheLastMarkerStaysOutOfTheItem() {
        let out = TextFormatter().format("First, check the logs. Second, restart Flow and see if it comes back. And third, tell me what broke.")
        XCTAssertFalse(out.contains(" And\n"), out)
        XCTAssertFalse(out.hasSuffix("And"), out)
        XCTAssertTrue(out.contains("2. Restart Flow and see if it comes back\n3. Tell me what broke"), out)
    }

    func testAtHomeAtASentenceEndIsNotAnEmail() {
        XCTAssertEqual(TextFormatter().format("we ran out of everything at home. So I went out"),
                       "We ran out of everything at home. So I went out.")
    }

    func testFormatterDoesNotBreakAShortMessage() {
        XCTAssertFalse(TextFormatter().format("That was strange. Anyway, here's the news.").contains("\n"))
        XCTAssertFalse(TextFormatter().format("It works now. Also, make the pill smaller.").contains("\n"))
    }

    // MARK: Opt+1 layout

    func testOptOneLaysOutOneLongBlock() {
        let a = "I also got some research for you that you can maybe use, or that can maybe help you. I'm not really sure."
        let b = "But we really got to perfect that model, bro. Please just perfect the model, it's still not great with layout."
        let c = "Also, the pill still feels slow when I let go of the key, so look at that as well, and make it smaller."
        let source = [a, b, c].joined(separator: " ")
        let out = OptOneLayout.apply(source: source, edited: source)
        XCTAssertTrue(out.contains("\n\n"), out)
        XCTAssertEqual(words(out), words(source))
    }

    func testOptOneKeepsHisOwnLayoutAndShortText() {
        let typed = "stuff to fix:\n- the pill\n- the dictionary"
        XCTAssertEqual(OptOneLayout.apply(source: typed, edited: typed), typed)
        let short = "Ok so can you check if the build still works on the PC?"
        XCTAssertEqual(OptOneLayout.apply(source: short, edited: short), short)
        let code = String(repeating: "let a = b; let c = d; call it { x } and more words here ", count: 4)
        XCTAssertEqual(OptOneLayout.apply(source: code, edited: code), code)
    }

    func testOptOneKeepsBlankLinesAndIndentWhileCorrectingTypos() {
        let source = "Confirm the date.\n\n    Bring teh notes."
        let candidate = "Confirm the date.\nBring the notes."
        XCTAssertEqual(OptOneReferee.merge(source: source, candidate: candidate).text,
                       "Confirm the date.\n\n    Bring the notes.")
        let windows = source.replacingOccurrences(of: "\n", with: "\r\n")
        XCTAssertEqual(OptOneReferee.merge(source: windows, candidate: candidate).text,
                       "Confirm the date.\r\n\r\n    Bring the notes.")
    }

    func testOptOneKeepsTypedQuotesWhileCorrectingTypos() {
        let source = "“Send teh report.”"
        for candidate in ["Send the report.", "\"Send the report.\""] {
            XCTAssertEqual(OptOneReferee.merge(source: source, candidate: candidate).text, "“Send the report.”")
        }
    }

    func testOptOneTurnsATypedEnumerationIntoAList() {
        let source = "So I looked at the pill again and there are a few things that still bother me. First, it is too wide on the side monitor. Second, the text wraps weirdly. Third, the card overlaps the menu bar."
        let out = OptOneLayout.apply(source: source, edited: source)
        XCTAssertTrue(out.contains("\n\n1. It is too wide on the side monitor.\n2. The text wraps weirdly.\n3. The card overlaps the menu bar."), out)
    }

    // MARK: Dictionary

    func testHeardNamesAreWrittenHisWay() {
        let fix = ProperNounVocabulary.applyHeardNameFixes
        XCTAssertEqual(fix("the main Quen card"), "the main Qwen card")
        XCTAssertEqual(fix("I'm talking through Whisper Flow and whisperflow"), "I'm talking through Wispr Flow and Wispr Flow")
        XCTAssertEqual(fix("I do it all in T three code"), "I do it all in T3 Code")
        XCTAssertEqual(fix("the current zen tro mechanism"), "the current Zentro mechanism")
        XCTAssertEqual(fix("look at the Vella app and the vella speakers"), "look at the VELA app and the VELA speakers")
        XCTAssertEqual(fix("we used clod code for it"), "we used Claude Code for it")
        XCTAssertEqual(fix("in our Lumi o thing"), "in our Lumio thing")
    }

    func testHeardNameFixesLeaveOrdinaryWordsAndLinksAlone() {
        let fix = ProperNounVocabulary.applyHeardNameFixes
        for text in ["it's in the cloud", "a dolly shot on set", "I whisper flowers", "see https://x.com/quen now",
                     "the codecs are fine", "Kimmy said hi", "a super application", "mail quen@example.com"] {
            XCTAssertEqual(fix(text), text)
        }
    }

    func testDictationSpellingPassAppliesHeardNames() {
        XCTAssertEqual(ProperNounVocabulary.applyPreferredSpelling("ask Quen about Whisper Flow", terms: ["Wispr Flow"]),
                       "ask Qwen about Wispr Flow")
    }

    func testOptOneSnapsHeardAndTypedNames() {
        XCTAssertEqual(TypoRepair.shared.snapVocabulary("can qwen run on whisper flow in t3 code"),
                       "can Qwen run on Wispr Flow in T3 Code")
    }

    func testMinedTypoEntriesApply() throws {
        guard !TypoRepair.personalDictionary.isEmpty else { throw XCTSkip("typo_dictionary.json is not in the test bundle") }
        XCTAssertEqual(TypoRepair.applyPersonalDictionary("jsut make it work porperly, cna u check teh logs"),
                       "just make it work properly, can u check the logs")
        XCTAssertGreaterThanOrEqual(TypoRepair.personalDictionary.count, 80)
    }

    // MARK: Fillers still go, unless they are the subject

    func testFillersStillRemovedAfterLayoutAndKeptWhenTalkedAbout() {
        let spoken = "Um, so the pill is better now. Uh, I think the dictionary works, um, but I'm not sure yet, so please check it again tomorrow and tell me what you find."
        let out = DictationParagraphs.formatDictation(DictationFinalPass.apply(spoken))
        XCTAssertNil(out.range(of: #"(?i)\b(um|uh)\b"#, options: .regularExpression), out)
        let mention = "If I'm talking about ums and uhs, they have to stay, and the word um too."
        XCTAssertEqual(DictationParagraphs.formatDictation(DictationFinalPass.apply(mention)), mention)
    }
}
