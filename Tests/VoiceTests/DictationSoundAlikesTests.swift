import XCTest
@testable import Voice

final class DictationSoundAlikesTests: XCTestCase {
    func testWordsHeardAsOtherWords() {
        for (heard, meant) in [
            ("Smart pacing did not work in this app.", "Smart pasting did not work"),
            ("The life dictation is slow today.", "The live dictation"),
            ("Please push all the code to get hub now.", "to GitHub now")] {
            XCTAssertTrue(DictationSoundAlikes.apply(heard).contains(meant), DictationSoundAlikes.apply(heard))
        }
    }

    func testTheOrdinaryWordsStay() {
        for kept in ["Smart pacing in a marathon means a slow start.", "Smart pacing spends the ad budget evenly.",
                     "I try to get up early.", "Enjoy your life.", "It's life changing.", "He came in to the office."] {
            XCTAssertEqual(DictationSoundAlikes.apply(kept), kept)
        }
    }

    @MainActor func testT3CleanupRepairsSplitWordsAndProtectsQuotedCode() {
        let raw = "Look into harnessa dapter too. In pealrell inmporv ehte hcartking skill. Keep `harnessa dapter`."
        XCTAssertEqual(
            DictationTextPreparation.repairT3Spelling(raw, targetBundleID: "com.t3tools.t3code"),
            "Look into harness adapters too. In parallel, improve the charting skill. Keep `harnessa dapter`.")
        XCTAssertEqual(DictationTextPreparation.repairT3Spelling(raw, targetBundleID: nil), raw)
    }
    @MainActor func testT3ListRecoveryStillRepairsSpelling() async {
        let source = "- Update quenchmark.\n- Look into harnessa dapter."
        let candidate = "- Update quenchmark. - Look into harnessa dapter."
        XCTAssertEqual(
            DictationTextPreparation.finishAutomaticDictation(
                candidate, original: source, formatter: TextFormatter(config: TextFormatterConfig()),
                cleanupEnabled: true, isCode: false, targetBundleID: "com.t3tools.t3code"),
            "- Update Quenchmark.\n- Look into harness adapters.")
    }

    func testProjectNamesSurviveT3Cleanup() {
        let t3 = "com.t3tools.t3code"
        XCTAssertFalse(DictationTextPreparation.preservesT3ProjectNames("Update Quenchmork.",
            original: "Update quenchmark.", targetBundleID: t3))
        XCTAssertTrue(DictationTextPreparation.preservesT3ProjectNames("Update quenchmark.",
            original: "Update Quenchmark.", targetBundleID: t3))
        XCTAssertTrue(DictationTextPreparation.preservesT3ProjectNames("It's clean.",
            original: "It's pure.", targetBundleID: t3))
    }
    @MainActor func testT3LongDraftSpellingKeepsCodeAndIntent() async {
        let text = "Improve the benchmrak, the dictiaton grammer and the subagnets. Do not call `benchmrak`."
        XCTAssertEqual(
            DictationTextPreparation.repairT3Spelling(text, targetBundleID: "com.t3tools.t3code"),
            "Improve the benchmark, the dictation grammar and the subagents. Do not call `benchmrak`.")
        XCTAssertEqual(DictationTextPreparation.repairT3Spelling(text, targetBundleID: nil), text)
    }
    @MainActor func testStandaloneT3GoalIsLiteral() async {
        let t3 = "com.t3tools.t3code"
        for raw in ["Slash goal", "Slash goal.", "Slash go", "/goal."] {
            XCTAssertEqual(DictationTextPreparation.spokenT3Goal(raw, targetBundleID: t3), "/goal")
        }
        for raw in ["Explain slash goal", "/score", "slash gold", "slash goal and keep going"] {
            XCTAssertNil(DictationTextPreparation.spokenT3Goal(raw, targetBundleID: t3))
        }
        XCTAssertNil(DictationTextPreparation.spokenT3Goal("Slash goal", targetBundleID: "com.apple.mail"))
    }

    @MainActor func testCodingChatPhraseRepairs() async {
        let t3 = "com.t3tools.t3code"
        XCTAssertEqual(
            DictationTextPreparation.repairConversationTerms(
                "You focus on fixing all the issues that that chat and threaten me.", targetBundleID: t3),
            "You focus on fixing all the issues that that chat and thread made.")
        XCTAssertEqual(
            DictationTextPreparation.repairConversationTerms(
                "Make sure subage and threat names are also named better.", targetBundleID: t3),
            "Make sure subagent and thread names are also named better.")
    }

    @MainActor func testCodingChatRepairsKeepLiteralThreatsAndQuotes() async {
        let t3 = "com.t3tools.t3code"
        let genuine = "They threatened me after the chat. Keep the threat names in the report."
        XCTAssertEqual(DictationTextPreparation.repairConversationTerms(genuine, targetBundleID: t3), genuine)
        let quoted = #"It said "subage and threat names". Keep `subage and threat names` too."#
        XCTAssertEqual(DictationTextPreparation.repairConversationTerms(quoted, targetBundleID: t3), quoted)
        let unrelatedApp = "Make sure subage and threat names are saved."
        XCTAssertEqual(
            DictationTextPreparation.repairConversationTerms(unrelatedApp, targetBundleID: "com.apple.mail"),
            unrelatedApp)
    }

    func testHeardPropertyMeansProperly() {
        // Common mishearings of "properly".
        XCTAssertEqual(DictationSoundAlikes.apply("Make sure it's all property working."), "Make sure it's all properly working.")
        XCTAssertEqual(DictationSoundAlikes.apply("the plan we talked about before property. And"), "the plan we talked about before properly. And")
        XCTAssertEqual(DictationSoundAlikes.apply("And that engine's property working"), "And that engine's properly working")
        XCTAssertEqual(DictationSoundAlikes.apply("Property work it out."), "Properly work it out.")
        XCTAssertEqual(DictationSoundAlikes.apply("Yeah, property give it a go."), "Yeah, properly give it a go.")
    }

    func testRealPropertyStays() {
        XCTAssertEqual(DictationSoundAlikes.apply("We looked at the property today."), "We looked at the property today.")
        XCTAssertEqual(DictationSoundAlikes.apply("His property tax went up."), "His property tax went up.")
        XCTAssertEqual(DictationSoundAlikes.apply("Add a computed property for it."), "Add a computed property for it.")
        XCTAssertEqual(DictationSoundAlikes.apply("The value of the property is high."), "The value of the property is high.")
    }

    func testHeardLowkeyBecomesLokiOnlyWithABareVerb() {
        XCTAssertEqual(
            DictationSoundAlikes.apply("Would Loki be nice if we could get the cost down, so check everything."),
            "Would lowkey be nice if we could get the cost down, so check everything.")
        XCTAssertEqual(
            DictationSoundAlikes.apply("I just Loki want to get to a final result."),
            "I just lowkey want to get to a final result.")
        XCTAssertEqual(
            DictationSoundAlikes.apply("You Loki need to see this."),
            "You lowkey need to see this.")
        // A sentence start keeps its capital.
        XCTAssertEqual(
            DictationSoundAlikes.apply("Loki gotta fix this before lunch."),
            "Lowkey gotta fix this before lunch.")
    }

    func testRealLokiStays() {
        // The name, the show and the logging tool are never rewritten.
        for text in [
            "In 2012, Loki escaped the Tesseract.",
            "Inside the TVA, Loki meets another variant.",
            "Loki realized that he could have been.",
            "They made Loki want to stay quiet.",
            "The Loki in that scene is great.",
            "We queried Grafana Loki for the logs.",
            "Are the Loki cloud logs slow today?",
        ] {
            XCTAssertEqual(DictationSoundAlikes.apply(text), text)
        }
    }

    func testQualityLawsMeansQualityLoss() {
        XCTAssertEqual(DictationSoundAlikes.apply("without any quality laws."), "without any quality loss.")
        XCTAssertEqual(DictationSoundAlikes.apply("Quality laws matter here."), "Quality loss matter here.")
        XCTAssertEqual(DictationSoundAlikes.apply("We tested quality law at low bitrate."), "We tested quality loss at low bitrate.")
    }

    func testLowkeyInEverydaySpeech() {
        XCTAssertEqual(DictationSoundAlikes.apply("That's Loki fire."), "That's lowkey fire.")
        XCTAssertEqual(DictationSoundAlikes.apply("I Loki hate this update."), "I lowkey hate this update.")
        XCTAssertEqual(DictationSoundAlikes.apply("it's Loki cool though"), "it's lowkey cool though")
        XCTAssertEqual(DictationSoundAlikes.apply("I Loki can't wait for Friday."), "I lowkey can't wait for Friday.")
        XCTAssertEqual(DictationSoundAlikes.apply("Loki think we should ship it."), "Lowkey think we should ship it.")
    }

    func testLokiNameContextStays() {
        for text in [
            "Loki's helmet is in the box.",
            "Thor and Loki fight again in season two.",
            "Loki is my favourite character.",
            "Grafana Loki cool features are in the docs.",
        ] {
            XCTAssertEqual(DictationSoundAlikes.apply(text), text)
        }
    }

    func testRealLawsAndBodyWordsStay() {
        XCTAssertEqual(DictationSoundAlikes.apply("The new air quality laws start in May."), "The new air quality laws start in May.")
        XCTAssertEqual(DictationSoundAlikes.apply("Food quality law is strict here."), "Food quality law is strict here.")
        XCTAssertEqual(DictationSoundAlikes.apply("My basal metabolic rate went up."), "My basal metabolic rate went up.")
        XCTAssertEqual(DictationSoundAlikes.apply("Check basal temperature in the morning."), "Check basal temperature in the morning.")
    }
}
