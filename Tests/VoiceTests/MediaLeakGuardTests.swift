import Testing
@testable import Voice

@Suite("Media-leak guard (lyrics / video bleed)")
struct MediaLeakGuardTests {
    @Test("Short, low-share transcript while media plays is dropped")
    func dropsShortBleed() {
        let reason = SpeechPresenceGate.mediaLeakDropReason(
            joinedText: "oh baby baby", voicedSeconds: 0.5, capturedSeconds: 4.0, peakRMS: 0.008, mediaPlaying: true)
        #expect(reason != nil)
    }

    @Test("A clear short reply survives pauses while media is playing")
    func keepsClearlySpokenShortReply() {
        #expect(SpeechPresenceGate.mediaLeakDropReason(
            joinedText: "please check that", voicedSeconds: 0.2493125, capturedSeconds: 1.94225,
            peakRMS: 0.016994, mediaPlaying: true) == nil)
        #expect(SpeechPresenceGate.mediaLeakDropReason(
            joinedText: "oh baby baby", voicedSeconds: 0.249, capturedSeconds: 1.942,
            peakRMS: 0.008, mediaPlaying: true) != nil)
        #expect(SpeechPresenceGate.mediaLeakDropReason(
            joinedText: "oh baby baby", voicedSeconds: 0.04, capturedSeconds: 1.942,
            peakRMS: 0.0288, mediaPlaying: true) != nil)
    }

    @Test("A clear two-word reply below the ordinary duration cutoff survives both filters")
    func keepsClearReplyBelowOrdinaryCutoff() {
        let spoken = 0.170625
        let peak: Float = 0.0172
        #expect(SpeechPresenceGate.dropReason(
            joinedText: "check that", voicedSeconds: spoken, peakRMS: peak, mediaPlaying: true) == nil)
        #expect(SpeechPresenceGate.mediaLeakDropReason(
            joinedText: "check that", voicedSeconds: spoken, capturedSeconds: 0.93,
            peakRMS: peak, mediaPlaying: true) == nil)
        #expect(SpeechPresenceGate.dropReason(
            joinedText: "...", voicedSeconds: spoken, peakRMS: peak) != nil)
        #expect(SpeechPresenceGate.dropReason(
            joinedText: "check that", voicedSeconds: 0.085, peakRMS: 0.0098, mediaPlaying: true) != nil)
    }


    func keepsWhenNoMedia() {
        #expect(SpeechPresenceGate.mediaLeakDropReason(
            joinedText: "send it", voicedSeconds: 0.5, capturedSeconds: 4.0, peakRMS: 0.008, mediaPlaying: false) == nil)
    }

    @Test("Long dictation is never dropped, even at low speech share")
    func keepsLongDictation() {
        #expect(SpeechPresenceGate.mediaLeakDropReason(
            joinedText: "this is a longer dictation with several words in it",
            voicedSeconds: 0.5, capturedSeconds: 4.0, peakRMS: 0.008, mediaPlaying: true) == nil)
    }

    @Test("Short transcript with a high speech share is kept")
    func keepsWhenSpeechDominates() {
        #expect(SpeechPresenceGate.mediaLeakDropReason(
            joinedText: "yes please", voicedSeconds: 3.0, capturedSeconds: 4.0, peakRMS: 0.008, mediaPlaying: true) == nil)
    }

    @Test("Word limit is inclusive at the boundary and exclusive above it")
    func wordBoundary() {
        let atLimit = (1...SpeechPresenceGate.mediaLeakMaxWords).map { "w\($0)" }.joined(separator: " ")
        let overLimit = atLimit + " extra"
        #expect(SpeechPresenceGate.mediaLeakDropReason(
            joinedText: atLimit, voicedSeconds: 0.1, capturedSeconds: 4.0, peakRMS: 0.008, mediaPlaying: true) != nil)
        #expect(SpeechPresenceGate.mediaLeakDropReason(
            joinedText: overLimit, voicedSeconds: 0.1, capturedSeconds: 4.0, peakRMS: 0.008, mediaPlaying: true) == nil)
    }

    @Test("A confidently decoded faint phrase can clear the quiet speech gate")
    func keepsDecodedWhisper() {
        #expect(SpeechPresenceGate.dropReason(joinedText: "Please check the microphone level",
            voicedSeconds: 0, peakRMS: 0.0049, quietVoicedSeconds: 1.024,
            recognitionConfidence: 0.92) == nil)
    }

    @Test("Quiet recovery requires sustained input and confidence and still rejects possible media")
    func quietSpeechDoesNotAdmitNoiseAndMedia() {
        let phrase = "Please check the microphone level"
        #expect(SpeechPresenceGate.dropReason(joinedText: phrase,
            voicedSeconds: 0, peakRMS: 0, quietVoicedSeconds: 0, recognitionConfidence: 0.99) != nil)
        #expect(SpeechPresenceGate.dropReason(joinedText: phrase,
            voicedSeconds: 0, peakRMS: 0.0049, quietVoicedSeconds: 0.2, recognitionConfidence: 0.99) != nil)
        #expect(SpeechPresenceGate.dropReason(joinedText: phrase,
            voicedSeconds: 0, peakRMS: 0.0049, quietVoicedSeconds: 1.024, recognitionConfidence: 0.4) != nil)
        #expect(SpeechPresenceGate.dropReason(joinedText: "Thanks for watching.",
            voicedSeconds: 0, peakRMS: 0.0049, quietVoicedSeconds: 1.024, recognitionConfidence: 0.99) != nil)
        #expect(SpeechPresenceGate.dropReason(joinedText: phrase,
            voicedSeconds: 0, peakRMS: 0.0049, quietVoicedSeconds: 1.024,
            recognitionConfidence: 0.99, mediaPlaying: true) != nil)
    }

    @Test("Confident short replies with the measured MacBook mic levels survive both filters")
    func keepsShortRepliesAtReportedLevels() {
        let cases: [(voiced: Double, captured: Double, peak: Float)] = [
            (0.2493125, 1.1809375, 0.005915563),
            (0.170625, 1.24, 0.006772527),
            (0.249375, 1.26625, 0.012765936),
        ]
        for sample in cases {
            #expect(SpeechPresenceGate.dropReason(joinedText: "check that", voicedSeconds: sample.voiced,
                peakRMS: sample.peak, recognitionConfidence: 0.94, mediaPlaying: true,
                capturedSeconds: sample.captured) == nil)
            #expect(SpeechPresenceGate.mediaLeakDropReason(joinedText: "check that", voicedSeconds: sample.voiced,
                capturedSeconds: sample.captured, peakRMS: sample.peak, mediaPlaying: true,
                recognitionConfidence: 0.94) == nil)
        }
    }

    @Test("Brief playback and uncertain recognition keep the existing guards")
    func rejectsWeakOrUncertainShortResults() {
        #expect(SpeechPresenceGate.dropReason(joinedText: "check that", voicedSeconds: 0,
            peakRMS: 0, recognitionConfidence: 0.99, capturedSeconds: 1.24) != nil)
        #expect(SpeechPresenceGate.dropReason(joinedText: "check that", voicedSeconds: 0.170625,
            peakRMS: 0.006772527, recognitionConfidence: 0.7, mediaPlaying: true, capturedSeconds: 1.24) != nil)
        #expect(SpeechPresenceGate.mediaLeakDropReason(joinedText: "thanks for watching", voicedSeconds: 0.249,
            capturedSeconds: 1.18, peakRMS: 0.00677, mediaPlaying: true, recognitionConfidence: 0.94) != nil)
        #expect(SpeechPresenceGate.mediaLeakDropReason(joinedText: "oh baby baby", voicedSeconds: 0.249,
            capturedSeconds: 1.94, peakRMS: 0.008, mediaPlaying: true, recognitionConfidence: 0.94) != nil)
    }

    @Test("Zero capture or empty text never drops")
    func degenerateInputs() {
        #expect(SpeechPresenceGate.mediaLeakDropReason(
            joinedText: "hi", voicedSeconds: 0, capturedSeconds: 0, peakRMS: 0.008, mediaPlaying: true) == nil)
        #expect(SpeechPresenceGate.mediaLeakDropReason(
            joinedText: "  ", voicedSeconds: 0, capturedSeconds: 4, peakRMS: 0.008, mediaPlaying: true) == nil)
    }
}
