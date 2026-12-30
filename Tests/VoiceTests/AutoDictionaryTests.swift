import Foundation
import XCTest
@testable import Voice

/// The learning dictionary (AutoDictionary): evidence, promotion, routing, undo, and the history seed.
@MainActor
final class AutoDictionaryTests: XCTestCase {
    private var dir: URL!
    private var settings: UserDefaults!
    private var suite: String!

    override func setUp() {
        super.setUp()
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("autodict-\(UUID().uuidString)")
        suite = "autodict-tests-\(UUID().uuidString)"
        settings = UserDefaults(suiteName: suite)
        AutoDictionary.shared.removeAll()
    }

    override func tearDown() {
        AutoDictionary.shared.removeAll()
        try? FileManager.default.removeItem(at: dir)
        settings.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    private func judge() throws -> AutoDictionary.WordJudge {
        guard let judge = AutoDictionary.WordJudge.lexicon(wait: true) else {
            throw XCTSkip("words.txt is not in the test bundle")
        }
        return judge
    }

    /// What CorrectionLearner hands over: the pasted text, read back in the field, then edited.
    private func edit(field before: String, pasted: String, edited: String) -> (before: String, after: String)? {
        let range = (before as NSString).range(of: pasted, options: .backwards)
        return CorrectionLearner.editedSpan(baseline: before, pastedRange: range, current: edited)
    }

    // MARK: The whole loop

    func testDictationsEditsPromotionThenNextDictationComesOutRight() throws {
        let judge = try judge()
        let store = AutoDictionary.shared
        let start = Date()

        // Dictation 1: Flow writes "zorvex" for the user's product Zorvexa and they fix it in the field.
        let field1 = "Notes: we shipped the zorvik beta today."
        let e1 = try XCTUnwrap(edit(field: field1, pasted: "we shipped the zorvik beta today.",
                                    edited: "Notes: we shipped the Zorvexa beta today."))
        let first = store.observe(before: e1.before, after: e1.after, source: .dictationEdit, now: start, judge: judge)
        // A clear product name he typed himself goes live on first sight.
        XCTAssertEqual(first.map(\.written), ["Zorvexa"])
        XCTAssertTrue(ProperNounVocabulary.customTerms().contains("Zorvexa"), "boosted and spelled the user's way")
        XCTAssertTrue(ASRVocabularyBoost.trustedTerms().contains("Zorvexa"), "the speech model boosts it")

        // A misheard phrase needs two sightings.
        XCTAssertTrue(store.observe(before: "ask qeen code to run it", after: "ask QeenCode to run it",
                                    source: .dictationEdit, now: start, judge: judge).isEmpty)
        XCTAssertEqual(store.entry(heard: "qeen code", written: "QeenCode")?.status, .pending)
        let again = store.observe(before: "then qeen code fixed the bug", after: "then QeenCode fixed the bug",
                                  source: .dictationEdit, now: start.addingTimeInterval(60), judge: judge)
        XCTAssertEqual(again.map(\.written), ["QeenCode"])
        let entry = try XCTUnwrap(store.entry(heard: "qeen code", written: "QeenCode"))
        XCTAssertEqual(entry.count, 2)
        XCTAssertEqual(entry.examples.count, 2, "every entry keeps its examples")
        XCTAssertEqual(entry.sources["dictation edit"], 2)

        // The next dictation comes out right, with no restart.
        let next = ProperNounVocabulary.applyPreferredSpelling("so the zorvik build and qeen code are ready",
                                                               terms: ProperNounVocabulary.preferredSpellingTerms())
        XCTAssertEqual(next, "so the Zorvexa build and QeenCode are ready")
    }

    func testMisspellingNeedsTwoSightingsAndReachesOptOne() throws {
        let judge = try judge()
        let store = AutoDictionary.shared
        XCTAssertNil(TypoRepair.personalDictionary["becuase"], "not a bundled pair")
        store.observe(before: "i did it becuase it broke", after: "i did it because it broke", source: .opt1Kept, judge: judge)
        XCTAssertEqual(TypoRepair.applyPersonalDictionary("becuase"), "becuase", "one sighting is not enough")
        store.observe(before: "Becuase of that", after: "Because of that", source: .dictationEdit, judge: judge)
        XCTAssertEqual(store.entry(heard: "becuase", written: "because")?.status, .live)
        XCTAssertEqual(store.entry(heard: "becuase", written: "because")?.kind, .spelling)
        // Opt+1's deterministic repair and dictation both apply it.
        XCTAssertEqual(TypoRepair.applyPersonalDictionary("Becuase it works, becuase"), "Because it works, because")
        XCTAssertEqual(TypoRepair.applyLearnedSpelling("why becuase"), "why because")
        // The user overlay file holds it; the bundled JSON is untouched.
        let overlay = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: store.overlayURL))
        XCTAssertEqual(overlay["becuase"], "because")
    }

    func testConflictingDestinationsDoNotReplaceSpeechOrAppearInTheSpellingOverlay() throws {
        let now = Date()
        func entry(_ heard: String, _ written: String, _ kind: AutoDictionaryEntry.Kind) -> AutoDictionaryEntry {
            AutoDictionaryEntry(heard: heard, written: written, kind: kind, status: .live, count: 2, undos: 0,
                                firstSeen: now, lastSeen: now, liveSince: now, removedAt: nil,
                                replaces: true, examples: [], sources: [:])
        }
        struct Fixture: Encodable {
            let version = 1
            let entries: [AutoDictionaryEntry]
        }
        let fixture = Fixture(entries: [
            entry("Namo", "Zentro", .name), entry("namo", "NamoTech", .phrase),
            entry("flwo", "flow", .spelling), entry("flwo", "Floe", .name),
            entry("recieve", "receive", .spelling)
        ])
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(fixture).write(to: dir.appendingPathComponent("auto-dictionary.json"))
        let store = AutoDictionary(directory: dir, settings: nil)
        XCTAssertTrue(store.liveReplacements().isEmpty)
        XCTAssertEqual(store.liveSpellings(), ["recieve": "receive"])
        store.batch {} // Persist the same active rules into the legacy spelling overlay.
        let overlay = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: store.overlayURL))
        XCTAssertEqual(overlay, ["recieve": "receive"])
    }

    // MARK: Never learned

    func testCommonWordsAreNeverLearned() throws {
        let judge = try judge()
        let store = AutoDictionary(directory: dir, settings: settings)
        // The four words the old learner queued from a field that held earlier text.
        for _ in 0..<4 {
            store.observe(before: "Obviously in the style of the pale. in the start of the pill.",
                          after: "Obviously in the style of the pill. In the middle of the pill.", source: .dictationEdit, judge: judge)
            store.observe(before: "Smaller, less width, less empty space.", after: "Smaller, less width, less spare space.",
                          source: .dictationEdit, judge: judge)
            store.observe(before: "do it actually now", after: "do it ac now", source: .dictationEdit, judge: judge)
        }
        XCTAssertTrue(store.allEntries().isEmpty, "\(store.allEntries().map(\.key))")
        // A common word is not a name, even capitalised.
        XCTAssertFalse(AutoDictionary.isNameLike("Start", atSentenceStart: false, judge: judge))
        XCTAssertFalse(AutoDictionary.isNameLike("pale", atSentenceStart: false, judge: judge))
    }

    func testMeaningChangesAreNeverLearned() throws {
        let judge = try judge()
        let store = AutoDictionary(directory: dir, settings: settings)
        for _ in 0..<3 {
            store.observe(before: "send 40 frames", after: "send 1080 frames", source: .dictationEdit, judge: judge)
            store.observe(before: "it is Zorvexa ready", after: "it is not Zorvexa ready", source: .dictationEdit, judge: judge)
            store.observe(before: "call Mark at five", after: "call Marek at six", source: .dictationEdit, judge: judge)
        }
        XCTAssertNil(store.entry(heard: "40", written: "1080"))
        XCTAssertNil(store.entry(heard: "five", written: "six"))
        XCTAssertFalse(store.allEntries().contains { $0.written.lowercased() == "not" })
    }

    func testOldFalseCorrectionIsGone() {
        // The user kept typing after a short paste: nothing inside the paste changed.
        let field = "And also I think this can be done better. Smaller, less width. If that makes sense!"
        XCTAssertNil(edit(field: field, pasted: "If that makes sense!", edited: field + " I don't know!"))
        // An edit in earlier text is not a correction of this paste.
        XCTAssertNil(edit(field: field, pasted: "If that makes sense!",
                          edited: field.replacingOccurrences(of: "Smaller", with: "Tighter")))
        // A real fix inside the paste is found, widened to whole words.
        let found = edit(field: field, pasted: "If that makes sense!", edited: field.replacingOccurrences(of: "makes", with: "make"))
        XCTAssertEqual(found?.before.contains("makes"), true)
        XCTAssertEqual(found?.after.contains("make sense"), true)
    }

    func testRewriteGivesNothing() {
        XCTAssertTrue(AutoDictionary.substitutions(before: "please make the pill a bit smaller and calmer",
                                                   after: "shrink it and tone the whole thing down a lot").isEmpty)
    }

    // MARK: Undo and decay

    func testUndoRemovesTheEntry() throws {
        let judge = try judge()
        let store = AutoDictionary.shared
        let now = Date()
        store.observe(before: "it was becuase", after: "it was because", source: .dictationEdit, now: now, judge: judge)
        store.observe(before: "only becuase", after: "only because", source: .dictationEdit, now: now, judge: judge)
        XCTAssertEqual(TypoRepair.applyPersonalDictionary("becuase"), "because")

        // The user undoes an Opt+1 edit that made this fix.
        let events = store.observeUndo(original: "i left becuase", candidate: "I left because", now: now)
        XCTAssertEqual(events.map(\.change), [.removed])
        XCTAssertEqual(store.entry(heard: "becuase", written: "because")?.status, .removed)
        XCTAssertEqual(TypoRepair.applyPersonalDictionary("becuase"), "becuase", "no longer applied")
        // Seen again inside the cooldown: stays out.
        store.observe(before: "becuase x", after: "because x", source: .dictationEdit, now: now.addingTimeInterval(86_400), judge: judge)
        store.observe(before: "becuase y", after: "because y", source: .dictationEdit, now: now.addingTimeInterval(86_500), judge: judge)
        XCTAssertEqual(store.entry(heard: "becuase", written: "because")?.status, .removed)
    }

    func testEditingALearnedFixBackRemovesIt() throws {
        let judge = try judge()
        let store = AutoDictionary.shared
        store.observe(before: "ask Kaivo about it", after: "ask Kavox about it", source: .dictationEdit, judge: judge)
        XCTAssertEqual(store.entry(heard: "Kaivo", written: "Kavox")?.status, .live)
        XCTAssertEqual(ProperNounVocabulary.applyHeardNameFixes("ask Kaivo now"), "ask Kavox now")
        let events = store.observe(before: "ask Kavox now", after: "ask Kaivo now", source: .dictationEdit, judge: judge)
        XCTAssertEqual(events.map(\.change), [.removed])
        XCTAssertNil(store.entry(heard: "Kavox", written: "Kaivo"), "the way back is not learned as a new fix")
        XCTAssertEqual(ProperNounVocabulary.applyHeardNameFixes("ask Kaivo now"), "ask Kaivo now")
    }

    func testOptOneKeepThenUndoTakesTheSightingBack() throws {
        let judge = try judge()
        let store = AutoDictionary(directory: dir, settings: settings)
        let op = UUID()
        store.observe(before: "wrote it wierdly", after: "wrote it weirdly", source: .opt1Kept, operation: op, judge: judge)
        XCTAssertEqual(store.entry(heard: "wierdly", written: "weirdly")?.count, 1)
        store.observeUndo(original: "wrote it wierdly", candidate: "wrote it weirdly", operation: op)
        XCTAssertNil(store.entry(heard: "wierdly", written: "weirdly"))
    }

    func testOrdinaryHeardWordOnlyBoostsTheName() throws {
        let judge = try judge()
        let store = AutoDictionary(directory: dir, settings: settings)
        store.observe(before: "open it in trigger first", after: "open it in Illustrator first", source: .dictationEdit, judge: judge)
        let e = try XCTUnwrap(store.entry(heard: "trigger", written: "Illustrator"))
        XCTAssertEqual(e.status, .live)
        XCTAssertFalse(e.replaces, "\"trigger\" is an everyday word: never replaced in text")
        XCTAssertTrue(store.liveNames().contains("Illustrator"))
        XCTAssertTrue(store.liveReplacements().isEmpty)
    }

    func testGrowthIsCappedAndPendingDecays() throws {
        let judge = try judge()
        let store = AutoDictionary(directory: dir, settings: settings)
        let old = Date(timeIntervalSinceNow: -90 * 86_400)
        store.observe(before: "wrote wierdly", after: "wrote weirdly", source: .opt1Kept, now: old, judge: judge)
        XCTAssertNotNil(store.entry(heard: "wierdly", written: "weirdly"))
        store.observe(before: "it is becuase", after: "it is because", source: .opt1Kept, judge: judge)
        XCTAssertNil(store.entry(heard: "wierdly", written: "weirdly"), "a pending entry decays after 60 days")
        XCTAssertLessThanOrEqual(AutoDictionary.Rules.maxLive, 300)
    }

    func testReviewListIsInFlowSettings() throws {
        let judge = try judge()
        let store = AutoDictionary(directory: dir, settings: settings)
        store.observe(before: "ask Kaivo", after: "ask Kavox", source: .dictationEdit, judge: judge)
        let rows = try XCTUnwrap(settings.array(forKey: AutoDictionary.settingsKey) as? [[String: Any]])
        XCTAssertEqual(rows.first?["written"] as? String, "Kavox")
        XCTAssertEqual(rows.first?["status"] as? String, "live")
        XCTAssertEqual(rows.first?["count"] as? Int, 1)
        // The plain store on disk keeps examples and dates.
        let text = try String(contentsOf: store.storeURL, encoding: .utf8)
        XCTAssertTrue(text.contains("\"examples\"") && text.contains("ask Kaivo"))
    }

    func testSoundAlikeCorrectionIsLearnedAsSoundAlike() throws {
        let judge = try judge()
        let store = AutoDictionary(directory: dir, settings: settings)
        store.observe(before: "the whether is nice", after: "the weather is nice", source: .dictationEdit, judge: judge)
        store.observe(before: "bad whether today", after: "bad weather today", source: .dictationEdit, judge: judge)
        let e = try XCTUnwrap(store.entry(heard: "whether", written: "weather"))
        XCTAssertEqual(e.kind, .soundAlike)
        XCTAssertEqual(e.status, .live)
        XCTAssertTrue(store.liveSoundAlikes().contains(AutoDictionary.key("whether", "weather")))
        XCTAssertTrue(store.liveReplacements().isEmpty, "never a blanket replacement")
    }

    // MARK: History seed (offline, opt-in)

    /// Seeds a store from Jordan's saved history. Runs only with AUTODICT_SEED_DIR set (the target
    /// folder); prints what was added. Read only on the sources.
    func testSeedFromHistory() throws {
        guard let target = ProcessInfo.processInfo.environment["AUTODICT_SEED_DIR"] else {
            throw XCTSkip("Set AUTODICT_SEED_DIR to seed from history.")
        }
        let judge = try judge()
        let store = AutoDictionary(directory: URL(fileURLWithPath: target, isDirectory: true), settings: nil)
        let report = AutoDictionarySeed.run(into: store, judge: judge)
        print("[AUTODICT-SEED] wispr edits \(report.wisprEdits), wispr dictionary \(report.wisprDictionaryRows), "
              + "flow edits \(report.flowEdits), opt1 kept \(report.opt1Kept), promoted \(report.promoted.count)")
        for e in store.allEntries() where e.status == .live {
            print("[AUTODICT-SEED] live \(e.kind.rawValue): \(e.heard) -> \(e.written) x\(e.count) replaces=\(e.replaces) [\(e.sources.keys.sorted().joined(separator: ", "))]")
        }
        let pending = store.allEntries().filter { $0.status == .pending }
        print("[AUTODICT-SEED] pending \(pending.count): " + pending.prefix(60).map { "\($0.heard)->\($0.written)" }.joined(separator: "; "))
    }

    // MARK: Admission rules from the 3 Dec 2026 audit of the live store

    func testALetterThatSlidAcrossASpaceTeachesNothing() throws {
        let judge = try judge()
        let store = AutoDictionary(directory: dir, settings: settings)
        // "dmake", "efans" and "enow" were learned as words from slips like these.
        for _ in 0..<3 {
            store.observe(before: "open it an dmake a copy", after: "open it and make a copy", source: .opt1Kept, judge: judge)
            store.observe(before: "it is th efans again", after: "it is the fans again", source: .opt1Kept, judge: judge)
        }
        XCTAssertTrue(store.allEntries().isEmpty, "\(store.allEntries().map(\.key))")
        // A join that makes a name is still learned as a phrase.
        let pairs = AutoDictionary.substitutions(before: "open the lumi o now", after: "open the Lumio now")
        XCTAssertEqual(pairs.map { "\($0.heard)>\($0.written)" }, ["lumi o>Lumio"])
    }

    func testShortFragmentsShorthandAndRegionalSpellingsAreNotMisspellings() throws {
        let judge = try judge()
        func teaches(_ heard: String, _ written: String) -> Bool {
            AutoDictionary.classify(.init(heard: heard, written: written, writtenAtSentenceStart: false), judge: judge) != nil
        }
        XCTAssertFalse(teaches("ro", "or"), "two letters is too little to replace safely")
        XCTAssertFalse(teaches("im", "i'm"))
        XCTAssertFalse(teaches("analyse", "analyze"), "British spelling is not a typo")
        XCTAssertFalse(teaches("colour", "color"))
        XCTAssertFalse(teaches("idk", "IDK"), "capitals on shorthand are not a spelling")
        XCTAssertFalse(teaches("bs", "BS"))
        // A product word the user capitalises their own way is still learned, though the typo fixer treats it as slang.
        XCTAssertTrue(TypoRepair.slang.contains("github"))
        XCTAssertTrue(teaches("github", "GitHub"))
        // Real misspellings still count.
        XCTAssertTrue(teaches("porperly", "properly"))
        XCTAssertTrue(teaches("thigns", "things"))
        XCTAssertTrue(AutoDictionary.isRegionalVariant("organise", "organize"))
        XCTAssertFalse(AutoDictionary.isRegionalVariant("there", "three"))
    }

    func testAFixBehindSentenceCapitalsIsStillSeen() throws {
        let judge = try judge()
        let store = AutoDictionary(directory: dir, settings: settings)
        // Five swaps that teach nothing (sentence capitals), then a typo. The old limit of three counted the
        // capitals and never reached the typo.
        let before = "ok. so. then. but. and. we fixed it porperly today"
        let after = "Ok. So. Then. But. And. we fixed it properly today"
        store.observe(before: before, after: after, source: .opt1Kept, judge: judge)
        XCTAssertNotNil(store.entry(heard: "porperly", written: "properly"), "\(store.allEntries().map(\.key))")
        // A rewrite still gives nothing.
        store.observe(before: "we should probably ship the thing on friday if it works",
                      after: "Shipping Friday depends on whether the build passes review", source: .opt1Kept, judge: judge)
        XCTAssertEqual(store.allEntries().count, 1)
    }

    func testEntriesLearnedUnderOlderRulesAreDroppedOnceAndGoodOnesStay() throws {
        func entry(_ heard: String, _ written: String, kind: AutoDictionaryEntry.Kind, before: String, after: String,
                   status: AutoDictionaryEntry.Status = .pending,
                   source: AutoDictionary.Source = .opt1Kept) -> [String: Any] {
            ["heard": heard, "written": written, "kind": kind.rawValue, "status": status.rawValue, "count": 2,
             "replaces": true, "undos": 0, "sources": [source.rawValue: 2],
             "firstSeen": "2026-11-29T10:00:00Z", "lastSeen": "2026-11-30T10:00:00Z",
             "examples": [["before": before, "after": after, "source": source.rawValue, "at": "2026-11-30T10:00:00Z"]]]
        }
        let stored: [[String: Any]] = [
            entry("dmake", "make", kind: .spelling, before: "open it an dmake a copy", after: "open it and make a copy", status: .live),
            entry("ession", "session", kind: .spelling, before: "start a new s ession now", after: "start a new session now"),
            entry("ro", "or", kind: .spelling, before: "this ro that", after: "this or that"),
            entry("analyse", "analyze", kind: .spelling, before: "we analyse it", after: "we analyze it"),
            entry("idk", "IDK", kind: .name, before: "idk really", after: "IDK really"),
            entry("porperly", "properly", kind: .spelling, before: "do it porperly", after: "do it properly",
                  status: .live, source: .dictationEdit),
            entry("thigns", "things", kind: .spelling, before: "many thigns here", after: "many things here"),
            entry("github", "GitHub", kind: .name, before: "push to github", after: "push to GitHub", status: .live),
        ]
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("auto-dictionary.json")
        try JSONSerialization.data(withJSONObject: ["version": 1, "entries": stored]).write(to: file)

        let store = AutoDictionary(directory: dir, settings: settings)
        // Any write runs the one-time check.
        store.remove(written: "nothing-by-this-name")
        let kept = Set(store.allEntries().map(\.heard))
        XCTAssertEqual(kept, ["porperly", "thigns", "github"])
        XCTAssertEqual(store.entry(heard: "porperly", written: "properly")?.status, .live)
        XCTAssertEqual(store.entry(heard: "github", written: "GitHub")?.status, .pending)
        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        XCTAssertEqual(saved["rulesRevision"] as? Int, AutoDictionary.Rules.revision)
    }

    func testLowercaseAndSnippetEntriesNeverRewriteCapitals() {
        // "tiktok", "tldr" and "tinyfix" in the list wrote correct capitals back in lowercase.
        let terms = ["tiktok", "tldr", "tinyfix", "by the way", "someone@example.com",
                     "please write this as a short friendly note to the whole team", "Figma", "VANTRO"]
        XCTAssertEqual(ProperNounVocabulary.applyPreferredSpelling("TikTok and TLDR and TinyFix", terms: terms),
                       "TikTok and TLDR and TinyFix")
        XCTAssertEqual(ProperNounVocabulary.applyPreferredSpelling("By the way, open figma and vantro", terms: terms),
                       "By the way, open Figma and VANTRO")
        XCTAssertFalse(ProperNounVocabulary.restoresSpelling("tiktok"))
        XCTAssertFalse(ProperNounVocabulary.restoresSpelling("someone@example.com"))
        XCTAssertFalse(ProperNounVocabulary.restoresSpelling("One Two Three Four Five"))
        XCTAssertTrue(ProperNounVocabulary.restoresSpelling("Lumio"))
        XCTAssertTrue(ProperNounVocabulary.restoresSpelling("Super Whisper"))
    }
}

/// whether/weather and friends, read in context by tinynext (SoundAlikeCheck).
final class SoundAlikeCheckTests: XCTestCase {
    private func ready() throws {
        guard TinyNextScorer.shared.ready(wait: true) != nil else { throw XCTSkip("tinynext is not in the test bundle") }
    }

    func testWhetherStaysWhenRight() throws {
        try ready()
        XCTAssertEqual(SoundAlikeCheck.check("I don't know whether it works", learned: [], wait: true).text,
                       "I don't know whether it works")
    }

    func testWeatherIsFixedInContext() throws {
        try ready()
        XCTAssertEqual(SoundAlikeCheck.check("the whether is nice", learned: [], wait: true).text, "the weather is nice")
    }

    func testTwoIsNeverTouched() throws {
        try ready()
        XCTAssertEqual(SoundAlikeCheck.check("I want two of them", learned: [], wait: true).text, "I want two of them")
    }
}
