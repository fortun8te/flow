import Foundation
import XCTest
@testable import Voice

/// Does tinyfix, the sound-alike check and tinynext ever change real dictations? Runs only when SMALL_REPLAY_IN and
/// SMALL_REPLAY_OUT are set (JSON lines in: id, text, suspects; out: what each model would change when loaded). A few
/// built-in sentences with known mistakes show each model can change something at all (25 Nov 2026).
final class SmallModelReplayTests: XCTestCase {
    /// Opt+1's spelling rules with and without tinynext's judgement, on real typed drafts (SMALL_REPLAY_TYPED_IN/OUT).
    func testReplayTypedWithAndWithoutTinynext() throws {
        let env = ProcessInfo.processInfo.environment
        guard let input = env["SMALL_REPLAY_TYPED_IN"], let output = env["SMALL_REPLAY_TYPED_OUT"] else {
            throw XCTSkip("Set SMALL_REPLAY_TYPED_IN and SMALL_REPLAY_TYPED_OUT to replay typed drafts.")
        }
        XCTAssertNotNil(TinyNextScorer.shared.ready(wait: true))
        _ = TypoRepair.shared.lexicon(wait: true)
        var out = ""
        for line in try String(contentsOfFile: input, encoding: .utf8).split(separator: "\n") {
            guard let row = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let id = row["id"] as? String, let text = row["text"] as? String else { continue }
            var result: [String: Any] = ["id": id, "words": text.split(whereSeparator: \.isWhitespace).count]
            for conservative in [false, true] {
                let with = TypoRepair.shared.repair(text, conservative: conservative, useLM: true, wait: true)
                let without = TypoRepair.shared.repair(text, conservative: conservative, useLM: false, wait: true)
                let key = conservative ? "after" : "alone"
                result[key + "_with"] = with.text
                result[key + "_without"] = without.text
                result[key + "_rule_changes"] = with.changes.count
            }
            out += String(decoding: try JSONSerialization.data(withJSONObject: result), as: UTF8.self) + "\n"
        }
        try out.write(toFile: output, atomically: true, encoding: .utf8)
    }

    func testReplayDictations() throws {
        let env = ProcessInfo.processInfo.environment
        guard let input = env["SMALL_REPLAY_IN"], let output = env["SMALL_REPLAY_OUT"] else {
            throw XCTSkip("Set SMALL_REPLAY_IN and SMALL_REPLAY_OUT to replay rows.")
        }
        XCTAssertNotNil(RealWordFixer.shared.model(wait: true), "tinyfix weights must load")
        XCTAssertNotNil(TinyNextScorer.shared.ready(wait: true), "tinynext weights must load")
        _ = TypoRepair.shared.lexicon(wait: true)
        var rows: [[String: Any]] = try String(contentsOfFile: input, encoding: .utf8).split(separator: "\n").compactMap {
            try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
        }
        let controls = [("I think their going to the store and its going to be closed.", ["their", "its"]),
                        ("She is taller then me, but I would of beaten you anyway.", ["then", "of"]),
                        ("We should meat tomorrow and discuss weather this is worth it.", ["meat", "weather"]),
                        ("Please send me the knew version of the fyle by tonight.", ["knew", "fyle"])]
        for (i, c) in controls.enumerated() { rows.append(["id": "control-\(i)", "text": c.0, "suspects": c.1]) }
        var out = ""
        for row in rows {
            guard let id = row["id"] as? String, let text = row["text"] as? String else { continue }
            let suspects = row["suspects"] as? [String] ?? []
            let fix = RealWordFixer.shared.fix(text, mode: .dictation, protectedTerms: [], wait: true)
            let alike = DictationReferee.soundAlikes(text, wait: true)
            let next = LowConfidenceRecheck.recheck(text, suspects: suspects, protectedTerms: [], wait: true)
            let lexicon = TypoRepair.shared.lexicon(wait: true)!
            let scorer = TinyNextScorer.shared.ready(wait: true)!
            let all = LowConfidenceRecheck.decisions(text, suspects: suspects, protectedTerms: [], lexicon: lexicon, scorer: scorer)
            let result: [String: Any] = [
                "id": id, "suspects": suspects.count,
                "tinyfix": fix.fixes.map { "\($0.original)->\($0.replacement)" },
                "soundalike_changed": alike != text,
                "tinynext": next.changes.map { "\($0.original)->\($0.replacement)" },
                "tinynext_considered": all.count,
                "tinynext_best_gain": all.map { Double($0.delta) }.max() ?? NSNull() as Any,
                "tinynext_over_5": all.filter { $0.delta >= 5 }.map { "\($0.original)->\($0.replacement)" }]
            out += String(decoding: try JSONSerialization.data(withJSONObject: result), as: UTF8.self) + "\n"
        }
        try out.write(toFile: output, atomically: true, encoding: .utf8)
    }
}
