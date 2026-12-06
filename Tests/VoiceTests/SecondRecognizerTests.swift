import XCTest
@testable import Voice

/// His dropped clips, 22-28 Nov 2026: Parakeet's text vs Whisper large-v3-turbo on the same audio.
final class SecondRecognizerTests: XCTestCase {
    func testRealQuietSpeechIsKept() {
        for (p, w) in [("Is it all working?", "Is it all working?"), ("How are you?", "How are you?"),
                       ("Hello.", "Hello."), ("If that makes sense.", "If that makes sense."),
                       ("Property.", "property"), ("How are we?", "Are we?"),
                       ("Is that all treaty perfects it now?", "Is it all Trudy perfection now?"),
                       ("I would also probably definitely have the sleep thing up top.",
                        "I would also probably definitely have the sleep thing up top.")] {
            XCTAssertTrue(LocalDictationRecovery.agreesAsSpeech(p, w), "\(p) / \(w)")
        }
    }

    func testNoiseStillGoes() {
        for (p, w) in [("Illness fight.", ""), ("It was", ""), ("Susan is supposed, you know, uh", ""),
                       ("Chairman.", "Gemini"), ("Yeah.", "j"), ("We", "we"), ("Yeah.", "Yeah."),
                       ("What's happening?", "What's up?")] {
            XCTAssertFalse(LocalDictationRecovery.agreesAsSpeech(p, w), "\(p) / \(w)")
        }
    }
}
