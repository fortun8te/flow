import XCTest
@testable import Voice

/// Opt+1, 27 Nov 2026: shorthand keeps the user's casing, links stay as typed, line breaks / lists / indentation
/// survive, line starts are capitalised the same way, no "." added where the user ended a line without one, fillers go.
/// Mined from 230 real Opt+1 runs (scripts/mine_opt1_issues.py).
final class OptOneRegisterAndLinesTests: XCTestCase {
    private func lexiconOrSkip() throws {
        guard TypoRepair.shared.lexicon(wait: true) != nil else { throw XCTSkip("words.txt is not in the test bundle") }
        // The repair route needs the scorer as well; builds without the tinynext weights
        // (e.g. the public repo) must skip rather than run against a missing model.
        guard TinyNextScorer.shared.ready(wait: true) != nil else { throw XCTSkip("tinynext is not in the test bundle") }
    }

    /// The whole post-model route Opt+1 runs: referee, names, layout, register.
    private func viaModel(_ source: String, _ model: String) -> String {
        let judged = OptOneReferee.finish(source: source, model: model, protectedTerms: [], wait: true).text
        return OptOneReferee.keepTyped(OptOneLayout.apply(source: source, edited: TypoRepair.shared.snapVocabulary(judged)),
                                       source: source)
    }

    private func viaRules(_ source: String) -> String {
        let judged = OptOneReferee.deterministic(source, protectedTerms: [], wait: true)
        return OptOneReferee.keepTyped(OptOneLayout.apply(source: source, edited: TypoRepair.shared.snapVocabulary(judged)),
                                       source: source)
    }

    // MARK: Shorthand casing

    func testReallyShorthandSurvivesAnIncorrectModelGuess() throws {
        try lexiconOrSkip()
        XCTAssertEqual(viaModel("rly", "Rally"), "Really")
        XCTAssertEqual(viaModel("I rly want to check", "I rally want to check"), "I really want to check")
        XCTAssertEqual(viaRules("rly"), "Really")
        XCTAssertEqual(viaModel("Joel went to the rally", "Joel went to the rally"), "Joel went to the rally")
        let literals = "Keep @rly and https://example.com/rly and `rly`, but rly read it."
        XCTAssertEqual(OptOneReferee.normalizeTypedSource(literals),
                       "Keep @rly and https://example.com/rly and `rly`, but really read it.")
    }

    func testGarbledDraftKeepsThingsAndDoesNotInventJoel() throws {
        try lexiconOrSkip()
        let typed = "like jus tsome of theiongs itjoieljdoes arehjsut fucikingwerid"
        let badEdit = "Like just some of the songs it Joel does are just fucking weird"
        let expected = "Like just some of the things it does are just fucking weird"
        XCTAssertEqual(viaModel(typed, badEdit), expected)
        XCTAssertEqual(viaRules(typed), expected)
        XCTAssertEqual(viaModel("Some of the songs Joel does are weird", "Some of the songs Joel does are weird"),
                       "Some of the songs Joel does are weird")
    }

    func testReportedSpellingAndGrammarDraftRepairsJoinedWords() throws {
        try lexiconOrSkip()
        let typed = "makes ure it has enve imores gmraemerimporvmenets and psellingim piorveoments on polishing"
        let badEdit = "Makes ure it has eve imores gmraemerimporvmenets and psellingim piorveoments on polishing"
        let expected = "Make sure it has even more grammar improvements and spelling improvements on polishing"
        XCTAssertEqual(viaModel(typed, badEdit), expected)
        XCTAssertEqual(viaModel(typed, expected), expected)
        XCTAssertEqual(viaRules(typed), expected)
    }

    func testConservativePolishCanSplitLongWordWithAnAnchoredTypo() throws {
        try lexiconOrSkip()
        XCTAssertTrue(OptOneReferee.groupVerdict(["spelingimprovements"], ["spelling", "improvements"]).ok)
        XCTAssertTrue(OptOneReferee.groupVerdict(["grammarimprovments"], ["grammar", "improvements"]).ok)
        XCTAssertTrue(OptOneReferee.groupVerdict(["makesure"], ["make", "sure"]).ok)
        XCTAssertFalse(OptOneReferee.groupVerdict(["Make", "sure"], ["Makes", "ure"]).ok)
        XCTAssertFalse(OptOneReferee.groupVerdict(["theiongs"], ["the", "songs"]).ok)
        XCTAssertFalse(OptOneReferee.groupVerdict(["colorchange"], ["color", "charge"]).ok)
        let typed = "Please review the spelingimprovements before Friday"
        let edited = "Please review the spelling improvements before Friday"
        XCTAssertEqual(viaModel(typed, edited), edited)
    }

    func testIdkStaysLowercaseOnEveryRoute() throws {
        try lexiconOrSkip()
        XCTAssertEqual(TypoRepair.shared.snapVocabulary("maybe idk tbh"), "maybe idk tbh")
        XCTAssertEqual(viaModel("also idk what that subagent is doing", "Also IDK what that subagent is doing"),
                       "Also idk what that subagent is doing")
        XCTAssertEqual(viaModel("lots of bugs sitll here idk", "Lots of bugs still here IDK"), "Lots of bugs still here idk")
        let rules = viaRules("idk if it works lol, tbh ngl it looks good btw")
        for word in ["idk", "lol", "tbh", "ngl", "btw"] { XCTAssertTrue(rules.contains(word), "\(word) in \(rules)") }
        XCTAssertFalse(rules.contains("IDK") || rules.contains("Idk") || rules.contains("LOL"), rules)
    }

    func testShorthandWordsNeverInCapitalsButMayStartASentence() throws {
        try lexiconOrSkip()
        XCTAssertEqual(TypoRepair.keepTypedSlangCasing("Pls fix it PLS", typed: "pls fix it pls"), "Pls fix it pls")
        XCTAssertEqual(TypoRepair.keepTypedSlangCasing("Ok IDK, Rn it works", typed: "ok idk, rn it works"), "Ok idk, rn it works")
        // Written in capitals by the user: left as written.
        XCTAssertEqual(TypoRepair.keepTypedSlangCasing("I said IDK", typed: "i said IDK"), "I said IDK")
    }

    func testStandardAbbreviationsStillComeOutInCapitals() throws {
        try lexiconOrSkip()
        XCTAssertEqual(TypoRepair.shared.snapVocabulary("send it asap and check the api"), "send it ASAP and check the API")
    }

    // MARK: Links

    func testLinksAndHandlesAreNeverRecased() throws {
        try lexiconOrSkip()
        let typed = "https://x.com/lasse_ai/status/2125524052492116332\nhttps://mia-ai.net/models/Inkling-2-Mini\nsee mia-ai.net and @lasse_ai pls"
        let snapped = TypoRepair.shared.snapVocabulary(typed)
        XCTAssertTrue(snapped.contains("x.com/lasse_ai/status"), snapped)
        XCTAssertTrue(snapped.contains("https://mia-ai.net/models"), snapped)
        XCTAssertTrue(snapped.contains("see mia-ai.net and @lasse_ai"), snapped)
        XCTAssertEqual(viaRules(typed).components(separatedBy: "\n").prefix(2).joined(separator: "\n"),
                       "https://x.com/lasse_ai/status/2125524052492116332\nhttps://mia-ai.net/models/Inkling-2-Mini")
        // A model that re-cased a link: the typed link comes back.
        XCTAssertTrue(viaModel("look at x.com/lasse_ai/status/1 pls", "Look at x.com/lasse_AI/status/1 pls").contains("x.com/lasse_ai/status/1"))
    }

    // MARK: Lines, lists, indentation

    func testLineStartsAreCapitalisedTheSameWay() throws {
        try lexiconOrSkip()
        let typed = "keep hillcimbing till you get 500tps \nreally optimzie the kernels too"
        let out = viaModel(typed, "Keep hillclimbing till you get 500tps\nreally optimized the kernels too")
        XCTAssertEqual(out, "Keep hillclimbing till you get 500tps\nReally optimized the kernels too")
        // A line that ends on a comma or a connector continues the sentence.
        XCTAssertEqual(TypoRepair.capitalizeSentences("we should fix the\nkernels, and\nthe gpu"), "We should fix the\nkernels, and\nthe gpu")
        XCTAssertEqual(TypoRepair.capitalizeSentences("first part,\nsecond part"), "First part,\nsecond part")
    }

    func testListsAndIndentationSurviveExactly() throws {
        try lexiconOrSkip()
        let typed = "todo for tmrw:\n- fix the bugz in teh pill\n- add testes\n  more about the testes\n\n1. frist thing\n2. secnd thing\n    * nested itme"
        // The model merged two items, dropped a marker and the nested indentation.
        let model = "Todo for tmrw:\n- Fix the bugs in the pill - add tests\nmore about the tests\n\n1. First thing\n2. Second thing\n* nested item"
        let out = viaModel(typed, model)
        let lines = out.components(separatedBy: "\n")
        XCTAssertEqual(lines.count, 8, out)
        XCTAssertTrue(lines[1].hasPrefix("- Fix the bugs in the pill"), out)
        XCTAssertTrue(lines[2].hasPrefix("- Add tests"), out)
        XCTAssertTrue(lines[3].hasPrefix("  more about the tests"), out)
        XCTAssertEqual(lines[4], "", out)
        XCTAssertTrue(lines[5].hasPrefix("1. First thing"), out)
        XCTAssertTrue(lines[6].hasPrefix("2. Second thing"), out)
        XCTAssertTrue(lines[7].hasPrefix("    * Nested item"), out)
        XCTAssertFalse(out.contains("  -"), out)
    }

    func testRulesRouteKeepsListsToo() throws {
        try lexiconOrSkip()
        let typed = "- fix teh bugs\n- add tests\n  - nested one"
        let out = viaRules(typed)
        let lines = out.components(separatedBy: "\n")
        XCTAssertEqual(lines.count, 3, out)
        XCTAssertEqual(lines[0], "- Fix the bugs")
        XCTAssertEqual(lines[1], "- Add tests")
        XCTAssertEqual(lines[2], "  - Nested one")
    }

    func testBlankLinesStayAsTypedAndNoNewOnesAppear() throws {
        try lexiconOrSkip()
        XCTAssertEqual(viaModel("para one here\n\npara twoo", "Para one here\n\n\n\nPara two"), "Para one here\n\nPara two")
        XCTAssertEqual(viaModel("a line\nanother lien", "A line\n\nAnother line"), "A line\nAnother line")
        XCTAssertFalse(viaModel("its  done\nok", "It's  done\nOk").contains("  "))
    }

    func testNoFullStopAddedWhereHeEndedALineWithoutOne() throws {
        try lexiconOrSkip()
        let typed = "consider that all are gonna be running etc  \nwhich is best for hwat\nis this cheap"
        let out = viaModel(typed, "Consider that all are gonna be running etc.\nWhich is best for what.\nIs this cheap?")
        XCTAssertEqual(out, "Consider that all are gonna be running etc\nWhich is best for what\nIs this cheap?")
        // The user's own full stops stay.
        XCTAssertEqual(viaModel("done. thx.", "Done. Thx."), "Done. thx.")
    }

    // MARK: Fillers

    func testFillersGoUnlessTheyAreTheTopic() throws {
        try lexiconOrSkip()
        XCTAssertEqual(TypoRepair.removeFillers("um so i think, uh, we should go"), "so i think we should go")
        XCTAssertEqual(TypoRepair.removeFillers("the um thing\nyeah uh.\nnext erm, line"), "the thing\nyeah.\nnext line")
        XCTAssertEqual(TypoRepair.removeFillers("drop the word um from it and say \"uh\" once"), "drop the word um from it and say \"uh\" once")
        XCTAssertEqual(TypoRepair.removeFillers("uh-huh and Umbrella and https://x.com/um"), "uh-huh and Umbrella and https://x.com/um")
        XCTAssertEqual(viaRules("um so i was thinking we could uh move it"), "So I was thinking we could move it")
        XCTAssertEqual(viaModel("so um i was thinking", "So um I was thinking"), "So I was thinking")
    }

    // MARK: Real regression pairs

    /// 27 Nov 2026: "i tfurheter" came back "I further" (the typed "t" belongs to "i") and "idk" as "IDK".
    func testStrayLetterBelongsToThePreviousWord() throws {
        try lexiconOrSkip()
        let typed = "i love this extend i tfurheter though show more months or wahtever idk work it out better bu tyeah good direciton i lvoe it ..."
        let models = [
            "I love this extend I further though show more months or whatever IDK work it out better but yeah good direction I love it ...",
            "I love this extend it further though show more months or whatever idk work it out better but yeah good direction I love it ...",
        ]
        for out in models.map({ viaModel(typed, $0) }) + [viaRules(typed)] {
            for part in ["extend it further", " idk ", "whatever", "but yeah", "direction", "I love it"] {
                XCTAssertTrue(out.contains(part), "\(part) missing in: \(out)")
            }
            XCTAssertFalse(out.contains("IDK"), out)
        }
    }

    func testTypedLineBreaksAreKeptWhenTheModelJoinsLines() throws {
        try lexiconOrSkip()
        let typed = "also figure out if you can style copy https://aside.com/ a bit idk \njust look into their style"
        let out = viaModel(typed, "Also figure out if you can style copy https://aside.com/ a bit IDK just look into their style.")
        XCTAssertEqual(out, "Also figure out if you can style copy https://aside.com/ a bit idk\nJust look into their style")
    }
}
