import XCTest
@testable import Voice

final class PreRollTests: XCTestCase {
    private func tone(_ seconds: Double, amp: Float, rate: Double = 48_000) -> [Float] {
        (0..<Int(seconds * rate)).map { amp * sinf(Float($0) * 0.05) }
    }

    func testSpeechRunningAtThePressIsKept() {
        // 0.6 s room noise, then 0.4 s of speech still going when the key goes down.
        let s = tone(0.6, amp: 0.001) + tone(0.4, amp: 0.1)
        let cut = AudioCaptureService.speechAtPress(s, sampleRate: 48_000)
        XCTAssertNotNil(cut)
        // Starts about 60 ms before the speech onset at 0.6 s.
        XCTAssertEqual(Double(cut!) / 48_000, 0.54, accuracy: 0.03)
    }

    func testSilenceAtThePressAddsNothing() {
        let s = tone(0.3, amp: 0.1) + tone(0.7, amp: 0.001)   // he stopped talking 0.7 s before pressing
        XCTAssertNil(AudioCaptureService.speechAtPress(s, sampleRate: 48_000))
    }

    func testEarlierSentenceAfterAPauseStaysOut() {
        // Earlier words, a 0.3 s pause, then the new word under way at the press: only the new word is kept.
        let s = tone(0.4, amp: 0.1) + tone(0.3, amp: 0.001) + tone(0.3, amp: 0.1)
        let cut = AudioCaptureService.speechAtPress(s, sampleRate: 48_000)!
        XCTAssertGreaterThan(Double(cut) / 48_000, 0.6)
    }
}
