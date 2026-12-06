import Foundation
import Testing
@testable import Voice

struct CorrectionPasteEvidenceTests {
    @Test("A UTF-16 correction keeps emoji and removes the surrounding field")
    func unicodePaste() throws {
        let paste = "sent 👋🏽 to Liso"
        let baseline = "🔒 outside | " + paste + " | other 🔒"
        let current = "🔒 outside | sent 🙌 to Lisa | other 🔒"
        let range = try #require(CorrectionLearner.uniqueLiteralPasteRange(in: baseline, pasted: paste))
        #expect(range.location == "🔒 outside | ".utf16.count)
        #expect(CorrectionLearner.correctedPaste(baseline: baseline, pasted: paste, pastedRange: range,
                                                 current: current) == "sent 🙌 to Lisa")
    }

    @Test("Outside edits and edge-ambiguous insertions cannot generate a bounded label")
    func outsideChanges() throws {
        let paste = "send the teal folder"
        let baseline = "note: " + paste + " | end"
        let range = try #require(CorrectionLearner.uniqueLiteralPasteRange(in: baseline, pasted: paste))
        for current in [
            "memo: send the blue folder | end",
            "note: send the blue folder | new",
            "note: send the teal folder today | end",
            "note: please send the teal folder | end",
            "note:  | end",
            baseline,
        ] {
            #expect(CorrectionLearner.correctedPaste(baseline: baseline, pasted: paste, pastedRange: range,
                                                     current: current) == nil)
        }
        #expect(CorrectionLearner.correctedPaste(baseline: baseline, pasted: paste, pastedRange: range,
                                                 current: "note: send the bright teal folder | end")
            == "send the bright teal folder")
    }

    @Test("Exact readback rejects duplicate, overlapping and canonically equivalent matches")
    func ambiguousOriginal() {
        #expect(CorrectionLearner.uniqueLiteralPasteRange(in: "yes, yes", pasted: "yes") == nil)
        #expect(CorrectionLearner.uniqueLiteralPasteRange(in: "ababa", pasted: "aba") == nil)
        #expect(CorrectionLearner.uniqueLiteralPasteRange(in: "first cafe\u{301}", pasted: "café") == nil)
        #expect(CorrectionLearner.correctedPaste(baseline: "first cafe\u{301}", pasted: "café",
                                                 pastedRange: NSRange(location: 6, length: 5),
                                                 current: "first tea") == nil)
        #expect(CorrectionLearner.correctedPaste(baseline: "xxa | end", pasted: "xa",
                                                 pastedRange: NSRange(location: 1, length: 2),
                                                 current: "xa | end") == nil)
    }

    @Test("Legacy rows decode without proof and bounded rows contain only the paste")
    func recordsRemainCompatible() throws {
        let raw = Data(#"{"kind":"edit","id":"one","recordedAt":0,"finalText":"teal folder","editedField":"note: blue folder"}"#.utf8)
        let decoder = JSONDecoder()
        let legacy = try decoder.decode(DictationTrainingRecord.self, from: raw)
        #expect(legacy.correctionEvidence == nil)
        #expect(legacy.editedField == "note: blue folder")
        let new = DictationTrainingRecord(kind: "edit", id: "one", recordedAt: Date(timeIntervalSinceReferenceDate: 0),
                                          finalText: "teal folder", editedField: "blue folder",
                                          correctionEvidence: .boundedUTF16)
        let encoded = try JSONEncoder().encode(new)
        #expect(try decoder.decode(DictationTrainingRecord.self, from: encoded) == new)
        #expect(!String(decoding: encoded, as: UTF8.self).contains("note:"))
    }
}
