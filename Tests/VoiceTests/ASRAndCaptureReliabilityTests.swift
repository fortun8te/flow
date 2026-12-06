import Foundation
import Testing
import FluidAudio
@testable import Voice

@Suite("ASR seam merge, pause splits, VAD drops, boost guard and capture ownership")
struct ASRAndCaptureReliabilityTests {

    // MARK: Chunk seam (TranscriptionService.mergeChunkBoundary)

    @Test("One mis-decoded word at the seam does not repeat the sentence")
    func oneMisdecodedWordAtTheSeamDoesNotDuplicate() {
        // "we" is heard as "wee" at the start of the 2-second overlap. The old rule needed the first and last
        // overlap words to match exactly, so both copies of the overlap survived.
        let (merged, side) = TranscriptionService.mergeChunkBoundary(
            left: "start we should make sure the build passes",
            right: "wee should make sure the build passes and more",
            leftConf: 0.9, rightConf: 0.5, maxWords: 8, sharesAudio: true)
        #expect(merged == "start we should make sure the build passes and more")
        #expect(side == "left")
    }

    @Test("Seam words agree on one edit only when they are long enough to judge")
    func wordsAgreeWithinOneEdit() {
        #expect(TranscriptionService.wordsAgree("should", "shuld"))
        #expect(TranscriptionService.wordsAgree("passes", "passe"))
        #expect(!TranscriptionService.wordsAgree("treat", "trade"))
        #expect(!TranscriptionService.wordsAgree("the", "tha"))
    }

    @Test("Chunk token timings keep only the window's own share of the timeline")
    func ownedTimingsPartitionTheOverlap() throws {
        let timings = [
            TokenTiming(token: "a", tokenId: 0, startTime: 0.5, endTime: 0.6, confidence: 0.9),
            TokenTiming(token: "b", tokenId: 0, startTime: 1.2, endTime: 1.3, confidence: 0.9)
        ]
        // Window starts at 12.5 s. Its first second of overlap (13.0 to 13.5 s) belongs to the previous window.
        let owned = TranscriptionService.ownedTimings(timings, chunkStart: 200_000, stride: 200_000,
                                                      overlapSamples: 32_000, sampleRate: 16_000,
                                                      isFirst: false, isLast: false)
        let kept = try #require(owned)
        #expect(kept.count == 1)
        #expect(abs(kept[0].startTime - 13.7) < 0.000_1)
    }

    // MARK: Paragraph breaks (TranscriptionService.pauseSplitSegments)

    @Test("A pause of 1.5 s or more becomes a segment boundary with real times")
    func pauseSplitsKeepTrueTimes() throws {
        let words = [
            ASRWordConfidence(word: "Hello", confidence: 0.95, start: 0.0, end: 0.4),
            ASRWordConfidence(word: "there.", confidence: 0.9, start: 0.5, end: 0.9),
            ASRWordConfidence(word: "Next", confidence: 0.92, start: 3.0, end: 3.3),
            ASRWordConfidence(word: "part", confidence: 0.9, start: 3.4, end: 3.8)
        ]
        let segments = try #require(TranscriptionService.pauseSplitSegments(text: "Hello there. Next part", words: words))
        #expect(segments.count == 2)
        #expect(segments[0].text == "Hello there.")
        #expect(segments[0].endTime == 0.9)
        #expect(segments[1].text == "Next part")
        #expect(segments[1].startTime == 3.0)
    }

    @Test("A decode that no longer matches its word timings is not split")
    func pauseSplitNeedsTheWordsToMatchTheText() {
        let words = [ASRWordConfidence(word: "Hello", confidence: 0.9, start: 0, end: 0.4),
                     ASRWordConfidence(word: "there.", confidence: 0.9, start: 3.0, end: 3.4)]
        #expect(TranscriptionService.pauseSplitSegments(text: "Hello there", words: words) == nil)
    }

    // MARK: VAD drops (SpeechPresenceGate)

    @Test("A 7 to 13 second dictation with a conservative VAD reading is kept")
    func longCoherentDictationIsKept() {
        #expect(SpeechPresenceGate.dropReason(
            joinedText: "Should we make sure that it's like actually perfect the Vantro menu bar thing",
            voicedSeconds: 0.1, peakRMS: 0.002, recognitionConfidence: 0.8) == nil)
    }

    @Test("Long phantom-like text with low energy and low confidence is still dropped")
    func lowConfidenceLongTextIsDropped() {
        #expect(SpeechPresenceGate.dropReason(
            joinedText: "thanks for watching the video today ok",
            voicedSeconds: 0.05, peakRMS: 0.001, recognitionConfidence: 0.2) != nil)
    }

    @Test("A quiet, confidently decoded one-word reply is kept")
    func quietConfidentReplyIsKept() {
        #expect(SpeechPresenceGate.dropReason(
            joinedText: "okay", voicedSeconds: 0.2, peakRMS: 0.003,
            recognitionConfidence: 0.95, tokenConfidenceFloor: 0.8) == nil)
        // Without the confidence evidence the same clip is still dropped.
        #expect(SpeechPresenceGate.dropReason(joinedText: "okay", voicedSeconds: 0.2, peakRMS: 0.003) != nil)
    }

    @Test("A confident short reply over playing media is kept")
    func confidentReplyOverMediaIsKept() {
        #expect(SpeechPresenceGate.mediaLeakDropReason(
            joinedText: "yeah", voicedSeconds: 0.2, capturedSeconds: 4.0, peakRMS: 0.003, mediaPlaying: true,
            recognitionConfidence: 0.95, tokenConfidenceFloor: 0.9) == nil)
    }

    // MARK: Boost guard (ASRVocabularyBoost)

    @Test("A pure insertion or deletion is never kept")
    func emptySideIsNeverKept() {
        #expect(!ASRVocabularyBoost.keepsReplacement(original: [], replacement: ["Jordan"], knownOther: []))
        #expect(!ASRVocabularyBoost.keepsReplacement(original: ["Jordan"], replacement: [], knownOther: []))
    }

    @Test("An inserted word in the rescored text is reverted, and the heard text stays")
    func insertedWordIsReverted() {
        let result = ASRVocabularyBoost.guardedText(unboosted: "ask him", boosted: "ask Jordan him",
                                                    knownOther: [])
        #expect(result.text == "ask him")
        #expect(result.rejected.count == 1)
    }

    // MARK: Writer ownership (AudioCaptureService)

    @Test("A newer recording leaves the finishing session's handle to its owner, and keeps the active writer")
    func finishingSessionClosesOnlyItsOwnHandle() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let capture = AudioCaptureService()
        let older = try capture.startWritingToFile(url: folder.appendingPathComponent("older.caf"))
        let newer = try capture.startWritingToFile(url: folder.appendingPathComponent("newer.caf"))

        #expect(capture.isWritingToFile(newer))
        #expect(!capture.isWritingToFile(older))
        // The older owner closes its own parked handle once, and a second close is a no-op.
        #expect(capture.stopWritingToFile(older))
        #expect(!capture.stopWritingToFile(older))
        // The newer recording's active writer is untouched by the older owner.
        #expect(capture.isWritingToFile(newer))
        #expect(capture.audioFileParts(for: older) == [older.url])
        #expect(capture.stopWritingToFile(newer))
        capture.stopWritingToFile()
    }

    @Test("The padding written around each recording is 11,520 bytes")
    func paddingBytesMatchTheWrittenPadding() {
        #expect(AudioCaptureService.paddingBytes == 11_520)
    }

    // MARK: Meeting recovery retry cap (RecoveryAttemptLedger)

    @MainActor
    @Test("The retry ledger round-trips a quarantined meeting")
    func ledgerRoundTripsQuarantine() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent("recovery-attempts.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let id = UUID().uuidString
        let record = RecoveryAttemptRecord(attempts: RecoveryAttemptLedger.maxAutomaticAttempts, quarantined: true,
                                           lastFailure: "No transcript", updatedAt: Date(timeIntervalSince1970: 0))
        RecoveryAttemptLedger.save([id: record], to: url)
        let loaded = RecoveryAttemptLedger.load(from: url)
        #expect(loaded[id] == record)
        #expect(RecoveryAttemptLedger.load(from: url.deletingLastPathComponent().appendingPathComponent("missing.json")).isEmpty)
    }
}
