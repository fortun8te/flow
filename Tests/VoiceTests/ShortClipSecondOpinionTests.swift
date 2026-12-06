import XCTest
@testable import Voice

final class ShortClipSecondOpinionTests: XCTestCase {
    private func w(_ pairs: [(String, Float)]) -> [ASRWordConfidence] {
        pairs.map { ASRWordConfidence(word: $0.0, confidence: $0.1, start: 0, end: 0) }
    }

    func testHisYoAndHello() {
        let yo = w([("Yeah,", 0.93), ("what's", 0.935), ("up?", 0.911)])
        XCTAssertTrue(ShortClipSecondOpinion.wanted(duration: 1.9, words: yo))
        let s = ShortClipSecondOpinion.swaps(parakeet: yo, whisper: " Yo, what's up?")
        XCTAssertEqual(ShortClipSecondOpinion.apply(s, to: "Yeah, what's up?"), "Yo, what's up?")
        let hello = ShortClipSecondOpinion.swaps(parakeet: w([("Alo", 0.493), ("property.", 0.75)]), whisper: "Hello, property.")
        XCTAssertEqual(ShortClipSecondOpinion.apply(hello, to: "Alo properly."), "Hello properly.")
    }

    func testLongerDictationOnlyVeryUnsureWords() {
        let words = w([("I", 1), ("mean,", 0.62), ("I", 0.992), ("essentially", 0.997), ("hop", 0.334), ("this,", 0.639),
                       ("bro.", 0.521), ("Like", 0.999), ("we're", 0.972), ("we", 0.993), ("haven't", 1), ("made", 1),
                       ("any", 1), ("change", 1), ("yet,", 0.879), ("so", 1), ("like", 1), ("is", 1), ("it", 1),
                       ("gonna", 0.896), ("be", 1), ("turning", 0.999), ("down", 1), ("the", 1), ("levels", 0.999),
                       ("or", 0.93), ("what", 0.935)])
        XCTAssertTrue(ShortClipSecondOpinion.wanted(duration: 9, words: words))
        let s = ShortClipSecondOpinion.swaps(parakeet: words, whisper:
            "I mean, I essentially had this, bro. Like, we haven't made any change yet. So, like, is it going to be turning down the levels or what?")
        XCTAssertEqual(s.map { "\($0.0)>\($0.1)" }, ["hop>had"])
        XCTAssertEqual(ShortClipSecondOpinion.apply(s, to: "I essentially hop this bro. We haven't made any changes yet."),
                       "I essentially had this bro. We haven't made any changes yet.")
        // "could" (0.86) vs Whisper "can" is not unsure enough in a long dictation.
        let longer = w([("so", 1), ("if", 1), ("you", 1), ("could", 0.863), ("fix", 1), ("that,", 0.937), ("that'd", 0.931),
                        ("be", 1), ("great.", 0.965)])
        XCTAssertTrue(ShortClipSecondOpinion.swaps(parakeet: longer, whisper: "So if you can fix that, that'd be great.").isEmpty)
    }

    func testSureWordsAndRewritesStay() {
        // Sure words never change.
        XCTAssertTrue(ShortClipSecondOpinion.swaps(parakeet: w([("Yeah,", 0.99), ("what's", 0.99), ("up?", 0.99)]),
                                                   whisper: "Yo, what's up?").isEmpty)
        // Different length or mostly different words: Whisper is not trusted.
        XCTAssertTrue(ShortClipSecondOpinion.swaps(parakeet: w([("Trudy", 0.5), ("make", 0.9), ("sure", 0.99), ("it's", 0.99), ("paraphags.", 0.36)]),
                                                   whisper: "Trudy makes sure it's paraphetics and").isEmpty)
        XCTAssertTrue(ShortClipSecondOpinion.swaps(parakeet: w([("Chairman.", 0.4)]), whisper: "Gemini 2").isEmpty)
        XCTAssertFalse(ShortClipSecondOpinion.wanted(duration: 30, words: w([("a", 0.5)])))
        XCTAssertFalse(ShortClipSecondOpinion.wanted(duration: 6, words: w([("a", 0.8), ("b", 0.99)] + Array(repeating: ("c", 1), count: 8))))
    }

    func testLanguageHintIsEnglishOnlyWhenPlain() {
        XCTAssertEqual(ShortClipSecondOpinion.languageHint(words: w([("Can", 0.9), ("you", 0.9), ("check", 0.9), ("this", 0.9)])), "en")
        XCTAssertEqual(ShortClipSecondOpinion.languageHint(words: w([("Yeah,", 0.9), ("what's", 0.9), ("up?", 0.9), ("I", 1)])), "en")
        // Dutch, and Dutch mixed into English: Whisper detects the language itself.
        XCTAssertNil(ShortClipSecondOpinion.languageHint(words: w([("Ik", 0.9), ("weet", 0.9), ("het", 0.9), ("niet", 0.9)])))
        XCTAssertNil(ShortClipSecondOpinion.languageHint(words: w([("So", 0.9), ("this", 0.9), ("is", 0.9), ("echt", 0.9), ("good", 0.9)])))
        // Too little to go on.
        XCTAssertNil(ShortClipSecondOpinion.languageHint(words: w([("Vantro", 0.6)])))
        XCTAssertNil(ShortClipSecondOpinion.languageHint(words: []))
    }

    func testThePasteWaitsBrieflyAndLessForLongDictations() {
        let short = ShortClipSecondOpinion.waitAfterCleanup(duration: 1.8, wordCount: 4)
        let long = ShortClipSecondOpinion.waitAfterCleanup(duration: 12, wordCount: 30)
        XCTAssertEqual(short, ShortClipSecondOpinion.shortWait)
        XCTAssertEqual(long, ShortClipSecondOpinion.longWait)
        XCTAssertLessThan(long, short)
        // The old flat second held two thirds of dictations for a median 0.93 s.
        XCTAssertLessThanOrEqual(short, 0.5)
        // Short in time but many words counts as long.
        XCTAssertEqual(ShortClipSecondOpinion.waitAfterCleanup(duration: 3.5, wordCount: 14), ShortClipSecondOpinion.longWait)
    }

    func testWavBytesHaveAValidHeader() {
        let data = LocalDictationRecovery.wavData([0, 0.5, -0.5, 2, -2][...])
        XCTAssertEqual(data.count, 44 + 10)
        XCTAssertEqual(String(decoding: data.prefix(4), as: UTF8.self), "RIFF")
        XCTAssertEqual(String(decoding: data[8..<12], as: UTF8.self), "WAVE")
        let rate = data[24..<28].withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        XCTAssertEqual(UInt32(littleEndian: rate), 16_000)
        // Out-of-range samples clip, they do not wrap.
        let last = data[52..<54].withUnsafeBytes { $0.loadUnaligned(as: Int16.self) }
        XCTAssertEqual(Int16(littleEndian: last), -32_767)
    }
}

final class UnifiedSecondOpinionTests: XCTestCase {
    func testUnifiedServesOnlyWhenInstalledAllowedAndNotThePrimary() {
        XCTAssertTrue(UnifiedSecondOpinion.eligible(setting: nil, installed: true, primary: .fluidSpeechPro))
        XCTAssertTrue(UnifiedSecondOpinion.eligible(setting: "auto", installed: true, primary: .parakeetV3))
        XCTAssertTrue(UnifiedSecondOpinion.eligible(setting: "unified", installed: true, primary: nil))
        // Not installed: Whisper stays the second opinion.
        XCTAssertFalse(UnifiedSecondOpinion.eligible(setting: nil, installed: false, primary: .fluidSpeechPro))
        // Switched back to Whisper by hand.
        XCTAssertFalse(UnifiedSecondOpinion.eligible(setting: "whisper", installed: true, primary: .fluidSpeechPro))
        // A model cannot be its own second opinion.
        XCTAssertFalse(UnifiedSecondOpinion.eligible(setting: nil, installed: true, primary: .parakeetUnified))
    }

    func testNotLoadedAnswersNothingSoWhisperRuns() async {
        let fresh = UnifiedSecondOpinion()
        XCTAssertFalse(fresh.isReady)
        let heard = await fresh.transcribe(audio: URL(fileURLWithPath: "/nonexistent.wav"), primary: .fluidSpeechPro)
        XCTAssertNil(heard)
    }

    func testTheBoxRecordsWhichRecognizerAnswered() {
        let box = ShortClipSecondOpinion.Box()
        XCTAssertEqual(box.engine, "none")
        box.finish("hello there", engine: "unified")
        XCTAssertEqual(box.engine, "unified")
        XCTAssertEqual(box.result, "hello there")
        XCTAssertTrue(box.isDone)
    }
}
