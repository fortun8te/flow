import XCTest
@testable import Voice

final class DictationRecoveryRulesTests: XCTestCase {
    private func meeting(
        kind: MeetingKind = .meeting,
        duration: TimeInterval = 30,
        segments: [TranscriptSegment] = [],
        audioPath: String? = "/tmp/meeting.wav"
    ) -> Meeting {
        Meeting(duration: duration, segments: segments, audioFilePath: audioPath, kind: kind)
    }

    func testLongEmptyMeetingWithAudioIsRetranscribed() {
        XCTAssertTrue(DictationRecoveryRules.needsAutoRetranscribe(meeting(), audioFileExists: true))
    }

    func testHalfSecondStubIsNotRetriedOnEveryLaunch() {
        // Six 0.0-1.4 s stubs from 20 Nov produced "Recovered 0 of 6" on every launch.
        for d in [0.0, 0.47, 0.56, 1.0, 1.33] {
            XCTAssertFalse(
                DictationRecoveryRules.needsAutoRetranscribe(meeting(duration: d), audioFileExists: true),
                "duration \(d) should be skipped"
            )
        }
    }

    func testMissingAudioIsSkipped() {
        XCTAssertFalse(DictationRecoveryRules.needsAutoRetranscribe(meeting(), audioFileExists: false))
        XCTAssertFalse(DictationRecoveryRules.needsAutoRetranscribe(meeting(audioPath: nil), audioFileExists: true))
    }

    func testDictationsAndFilledMeetingsAreSkipped() {
        XCTAssertFalse(DictationRecoveryRules.needsAutoRetranscribe(meeting(kind: .dictation), audioFileExists: true))
    }

    func testEmptyTranscriptMessageNamesTheMicrophone() {
        let message = DictationRecoveryRules.emptyTranscriptMessage
        XCTAssertTrue(message.contains("microphone"))
        XCTAssertFalse(message.contains("recovery"))
    }

    func testEmptyTranscriptMessageNamesTheRecordingMicrophone() {
        let message = DictationRecoveryRules.emptyTranscriptMessage(mic: "MacBook Pro Microphone")
        XCTAssertTrue(message.contains("MacBook Pro Microphone"))
        XCTAssertTrue(message.contains("Sound settings"))
        XCTAssertEqual(DictationRecoveryRules.emptyTranscriptMessage(mic: nil), DictationRecoveryRules.emptyTranscriptMessage)
        XCTAssertEqual(DictationRecoveryRules.emptyTranscriptMessage(mic: "  "), DictationRecoveryRules.emptyTranscriptMessage)
    }

    func testAQuickTapWithNoSpeechRaisesNoNotice() {
        // 33 of 56 silent captures (28 Nov to 2 Dec 2026) were held under a second and each raised an alert.
        for held in [0.0, 0.12, 0.4, 0.99] {
            XCTAssertNil(DictationRecoveryRules.emptyTranscriptNotice(mic: "MacBook Pro Microphone", heldSeconds: held),
                         "a \(held) s tap should end quietly")
        }
        XCTAssertNil(DictationRecoveryRules.emptyTranscriptNotice(mic: nil, heldSeconds: .nan))
    }

    func testARealHoldWithNoSpeechStillNamesTheMicrophone() {
        for held in [1.0, 2.5, 30.0] {
            XCTAssertEqual(DictationRecoveryRules.emptyTranscriptNotice(mic: "MacBook Pro Microphone", heldSeconds: held),
                           DictationRecoveryRules.emptyTranscriptMessage(mic: "MacBook Pro Microphone"))
        }
    }

    func testEmptyTranscriptNoticeWrapsTheInputDetails() {
        let message = DictationRecoveryRules.emptyTranscriptMessage(mic: "MacBook Pro Microphone")
        let notice = FlowPillNotice.wispr(forToast: message)
        XCTAssertEqual(notice?.variant, .standard)
        XCTAssertEqual(notice?.title, "No words transcribed")
        XCTAssertTrue(notice?.message.contains("MacBook Pro Microphone") == true)
    }

    func testRecognitionReviewUsesWordConfidenceAndChecksCoverage() {
        func words(_ pairs: [(String, Float)]) -> [ASRWordConfidence] {
            pairs.map { ASRWordConfidence(word: $0.0, confidence: $0.1, start: nil, end: nil) }
        }
        let suspect = words([("Yeah,", 0.671), ("that's", 0.55), ("right!", 0.333)])
        XCTAssertTrue(DictationRecoveryRules.needsRecognitionReview("Yeah, that’s right.", duration: 1.69, words: suspect))
        XCTAssertFalse(DictationRecoveryRules.needsRecognitionReview("Yes, that's right.", duration: 1.69, words: suspect))
        XCTAssertFalse(DictationRecoveryRules.needsRecognitionReview("Yeah, that's right.", duration: 7, words: suspect))
        XCTAssertFalse(DictationRecoveryRules.needsRecognitionReview("Yeah, that's right.", duration: 1.69, words: Array(suspect.dropLast())))
        XCTAssertFalse(DictationRecoveryRules.needsRecognitionReview("Yeah, what's up?", duration: 1.12,
            words: words([("Yeah,", 0.718), ("what's", 0.971), ("up?", 0.492)])))
        XCTAssertFalse(DictationRecoveryRules.needsRecognitionReview("Send it.", duration: 1,
            words: words([("Send", .nan), ("it.", 0.4)])))
    }

    func testRecognitionReviewOffersRecoveryWithoutExposingPrivateText() {
        let regular = FlowPillNotice.recognitionReview(draft: "A draft.", privateField: false)
        XCTAssertEqual(regular.recoveryText, "A draft.")
        XCTAssertEqual(regular.actions.map(\.title), ["Open Dictations"])
        let secure = FlowPillNotice.recognitionReview(draft: "Do not show this.", privateField: true)
        XCTAssertNil(secure.recoveryText)
        XCTAssertTrue(secure.actions.isEmpty)
    }
}
