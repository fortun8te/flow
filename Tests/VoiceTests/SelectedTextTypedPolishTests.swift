import Testing
import Foundation
@testable import Voice

// Bug report (docs/research/CHATGPT-LEADS-2.md): a selected, messy typed paragraph came back unchanged
// from Polish. These tests run the production selected-text path (`polishInPlace`) with a recorded
// cloud answer standing in for the model: the input is Jordan's paragraph and the answer is the Wispr
// Opt+1 rewrite from the report. No key, no network, no local model.

@MainActor
@Suite(.serialized) struct SelectedTextTypedPolishTests {

    /// A raw typed paragraph, modelled on a bug report.
    static let bugRaw = "hey so this is a test were im typing a bbit of random stuff just to see if it can catcch all my speling mistakse and like idk liek just see if it can do somethng close to wispr flow's interpertaion yk. anywasy. i was just on a long walk which was honestly goated, and you know who came to mind, the dutch guy yaeah zorvaaan. so uhm yeah idkkk."

    /// Wispr Opt+1 output for that paragraph, from the same report.
    static let bugWispr = "Hey, so this is a test where I'm typing a bit of random stuff to see if it can catch all my spelling mistakes and do something close to Wispr Flow's interpretation, you know? Anyway, I was just on a long walk that was honestly great, and you know who came to mind? The Dutch guy, yeah, Zorvan. So, yeah, I don't know."

    /// A second messy typed paragraph, written differently, so the fix is not tuned to one example.
    static let otherRaw = "ok so the meeting thing got moved to thurs i think, idk if ppl can make it tho, dont wanna rush them honestly, can u check w sarah and lmk"
    static let otherRewrite = "OK, so the meeting got moved to Thursday, I think. I don't know if people can make it, but I don't want to rush them. Can you check with Sarah and let me know?"

    /// Runs `body` with the replay answer as the cloud model's reply, then restores the settings.
    private func withRecordedAnswer(_ answer: String?, _ body: () async -> Void) async {
        let defaults = UserDefaults.standard
        let keys = ["voice.evalCloudOnly", "voice.allowCloudPolishing", "voice.privacyMode", "cerebrasEnabled"]
        let previous = keys.map { defaults.object(forKey: $0) }
        defaults.set(true, forKey: "voice.evalCloudOnly")
        defaults.set(true, forKey: "voice.allowCloudPolishing")
        defaults.set(false, forKey: "voice.privacyMode")
        defaults.set(true, forKey: "cerebrasEnabled")
        CerebrasPolisher.replayResponder = { _ in answer }
        await body()
        CerebrasPolisher.replayResponder = nil
        for (key, value) in zip(keys, previous) {
            if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
        }
    }

    private func polish(_ raw: String, answer: String?, preset: String = "fix", level: PolishLevel? = .light) async -> String? {
        var result: String? = nil
        await withRecordedAnswer(answer) {
            result = await Qwen3Polisher.shared.polishInPlace(raw, preset: preset, level: level)
        }
        return result
    }

    // MARK: - The reported no-op

    @Test func theReportedRewriteIsAcceptedAndReplacesTheSelection() async {
        let out = await polish(Self.bugRaw, answer: Self.bugWispr)
        #expect(out == Self.bugWispr)
    }

    @Test func aDifferentlyWrittenMessyParagraphIsAlsoAccepted() async {
        let out = await polish(Self.otherRaw, answer: Self.otherRewrite)
        #expect(out == Self.otherRewrite)
    }

    @Test func typedShorthandNegationIsAllowedToBeSpelledOut() {
        // "idk" was written as shorthand for "I don't know", so the expansion is not a new negation.
        #expect(MeaningIntegrity.selectedNegationsKept(original: "so idk if ppl can make it", candidate: "So I don't know if people can make it."))
        #expect(MeaningIntegrity.selectedNegationsKept(original: "dont wanna rush them", candidate: "I don't want to rush them."))
    }

    // MARK: - Guards that must still reject
    //
    // A rejected rewrite leaves the selection alone: polishInPlace hands back the speaker's own
    // text (never the unsafe rewrite, never nothing), so the caller always has a safe result.

    @Test func droppedNegationIsRejectedAndTheSelectionIsLeftAlone() async {
        let raw = "I don't think we should send the contract yet lol"
        #expect(await polish(raw, answer: "I think we should send the contract yet.") == raw)
    }

    @Test func swappedNumberIsRejected() async {
        let raw = "the budget is 4500 euros ish"
        #expect(await polish(raw, answer: "The budget is 4050 euros.") == raw)
    }

    @Test func swappedCapitalisedNameIsRejected() async {
        let raw = "Talk to Priya tmrw about the deck"
        #expect(await polish(raw, answer: "Talk to Pria tomorrow about the deck.") == raw)
    }

    @Test func rejectionReasonIsRecordedForTheUser() async {
        _ = await polish("I don't think we should send the contract yet lol", answer: "I think we should send the contract yet.")
        #expect(Qwen3Polisher.lastSelectedRejection?.contains("negation") == true)
    }

    // MARK: - The instruction must allow reconstruction for typed text

    @Test func lightLevelInstructionAllowsRepairingTypos() {
        let prompt = Qwen3Polisher.buildPolishInPlacePrompt(preset: "fix", instructions: nil, level: .light)
        #expect(prompt.contains("typo"))
        #expect(prompt.contains("shorthand"))
        #expect(prompt.contains("negation"))
    }
}
