import Testing
import Foundation
@testable import Voice

// short-02: a one-word clip ("yes") is below the model threshold. It must never reach a model,
// but it must still come back deterministically formatted ("Yes."), never as the raw word.

@MainActor
@Suite(.serialized) struct ShortClipPolishTests {

    @Test func tinyClipIsFormattedAndNeverReachesAModel() async {
        // The responder traps: if the routing guard ever lets a tiny clip through to the model,
        // the test fails instead of silently answering from the recording.
        CerebrasPolisher.replayResponder = { _ in
            Issue.record("a tiny clip reached the cloud model")
            return nil
        }
        defer { CerebrasPolisher.replayResponder = nil }
        let out = await Qwen3Polisher.shared.polish("yes")
        #expect(out == "Yes.")
    }

    @Test func theMinimalFormatterCapitalisesAndEndsTheClip() {
        #expect(Qwen3Polisher.applyMinimalPostprocessor("yes", userVocabulary: nil) == "Yes.")
    }
}