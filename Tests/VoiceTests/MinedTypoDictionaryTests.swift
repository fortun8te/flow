import Foundation
import Testing
@testable import Voice

@Suite("Typo fixes mined from past polishes")
struct MinedTypoDictionaryTests {
    @Test("a mined pair is applied, a missing file changes nothing")
    func minedPairs() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mined-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(TypoRepair.minedDictionary(in: dir).isEmpty)
        try Data(#"{"qwzzy":"quizzy"}"#.utf8).write(to: dir.appendingPathComponent("typo_dictionary.mined.json"))
        let map = TypoRepair.currentPersonalDictionary(learned: AutoDictionary(directory: dir, settings: nil))
        #expect(TypoRepair.applyPersonalDictionary("Qwzzy test", dictionary: map) == "Quizzy test")
    }
}

@Suite("The decision model only judges edits that could change the meaning")
@MainActor
struct DecisionGateRiskTests {
    @Test("numbers, negations and heavy rewrites are risky; typo fixes are not")
    func risk() {
        #expect(DraftDecisionGate.risky(original: "send forty 2 units", edited: "Send forty 3 units."))
        #expect(DraftDecisionGate.risky(original: "please do not delete the files", edited: "Please delete the files."))
        #expect(DraftDecisionGate.risky(original: "i think we might push it if the box is late", edited: "We will cancel everything today."))
        #expect(!DraftDecisionGate.risky(original: "i thnik we shoud send teh invoice tomorrow morning please",
                                         edited: "i think we shoud send the invoice tomorrow morning please"))
    }
}
