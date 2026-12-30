import Foundation
import Testing
@testable import Voice

/// The table, the trial values on top of it, and the states built from them. Trial values are only read here, never
/// used: other pill tests run at the same time.
@Suite("Pill tokens and states")
struct PillTokensTests {
    @Test("Every value starts inside its own range and says what it does")
    func table() {
        for token in PillToken.allCases {
            #expect(token.spec.range.contains(token.spec.value), "\(token.name)")
            #expect(token.spec.help.count > 5, "\(token.name)")
        }
        for word in PillWord.allCases { #expect(!word.spec.text.isEmpty && word.spec.text.count <= 60, "\(word.name)") }
        let names = PillToken.allCases.map(\.name) + PillWord.allCases.map(\.name)
        #expect(Set(names).count == names.count)
    }

    @Test("scripts/pill finds every row of the table by its shape")
    func rowsStayEditable() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Voice/Views/Pill/PillTokens.swift")
        let text = try String(contentsOf: file, encoding: .utf8)
        for token in PillToken.allCases {
            #expect(text.contains(try Regex("(?m)^\\s*case \\.\(token.name): Spec\\(-?[\\d.]+, -?[\\d.]+\\.\\.\\.-?[\\d.]+, \\.\\w+, \".*\"\\)$")), "\(token.name)")
        }
        for word in PillWord.allCases {
            #expect(text.contains(try Regex("(?m)^\\s*case \\.\(word.name.dropFirst(4)): Spec\\(\"[^\"]*\", \".*\"\\)$")), "\(word.name)")
        }
    }

    @Test("A trial file is held inside the ranges, and what cannot be read is left out")
    func trialFile() {
        let trial = PillTuning.Trial(json: Data(#"{"workWidth": 9000, "ink": "white", "tipSize": 13, "say.pasted": "  Done ", "say.undo": " ", "nonsense": 1}"#.utf8))
        #expect(trial.value(.workWidth) == PillToken.workWidth.spec.range.upperBound)
        #expect(trial.value(.ink) == PillToken.ink.spec.value)
        #expect(trial.value(.tipSize) == 13)
        #expect(trial.text(.pasted) == "Done" && trial.text(.undo) == PillWord.undo.spec.text)
        #expect(trial.unknown == ["nonsense"])
        #expect(PillTuning.Trial(json: Data("not json".utf8)).isEmpty)
        #expect(PillTuning.Trial(json: trial.json).numbers == trial.numbers)
    }

    private func look(_ change: (inout PillLookInput) -> Void) -> PillLook {
        var input = PillLookInput()
        change(&input)
        return PillLookBuilder.look(input, skin: .standard)
    }

    @Test("From the first moment to the last the pill keeps one size and the bars stay in the middle")
    func dictationHoldsStill() {
        let all = [look { $0.phase = .recording }, look { $0.phase = .recording; $0.mic = .laptop }, look { $0.phase = .locked }, look { $0.phase = .transcribing }]
        for one in all {
            #expect(one.size == all[0].size && one.waveAt == all[0].waveAt)
            #expect(abs(one.waveAt - one.size.width / 2) < 0.01)
        }
    }

    @Test("Live words widen the pill in steps, never past the limit, and the pill never shrinks under them")
    func liveWidth() {
        let words = "so the plan for tomorrow is to send Ana the draft first and then book the studio".split(separator: " ")
        var widths: [CGFloat] = []
        for n in 1...words.count {
            let text = words.prefix(n).joined(separator: " ")
            widths.append(look { $0.phase = .locked; $0.livePolishText = text }.size.width)
        }
        #expect(widths == widths.sorted())
        #expect(Set(widths).count <= 4, "it grows a few times, not on every word")
        #expect(widths.first! >= PillToken.liveMinWidth.points && widths.last! <= PillToken.liveWidth.points)
    }

    @Test("Under the notch live words leave room for the two buttons beside them")
    func liveWordsUnderNotch() {
        let words = "so the plan for tomorrow is to send Ana the draft first and then book the studio"
        let open = look { $0.phase = .locked; $0.dock = .top; $0.underNotch = true; $0.livePolishText = words }
        let plain = look { $0.phase = .locked; $0.livePolishText = words }
        #expect(open.size.width >= plain.size.width + 2 * PillToken.sideButton.points)
        #expect(open.waveAt - PillSkin.standard.waveform.length / 2 > PillToken.sideButton.points)
    }
}
