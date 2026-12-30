// Flow: small pure rules for recovery and empty-transcript messages.
// Kept free of UI and storage so they can be unit-tested.

import Foundation

enum DictationRecoveryRules {
    /// Shortest meeting audio that can hold speech. Stubs shorter than this
    /// (a start/stop with no real capture) can never be recovered, so
    /// auto-recovery must not retry them on every launch.
    static let minimumRecoverableDuration: TimeInterval = 2.0

    /// True when an empty meeting has audio that is worth re-transcribing.
    static func needsAutoRetranscribe(_ meeting: Meeting, audioFileExists: Bool) -> Bool {
        guard meeting.kind == .meeting,
              meeting.segments.isEmpty,
              meeting.audioFilePath != nil,
              audioFileExists,
              meeting.duration >= minimumRecoverableDuration
        else { return false }
        return true
    }

    static func isWordless(_ entry: Meeting) -> Bool {
        entry.segments.isEmpty && (entry.finalText ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// True for a dictation of the last week that has sound on disk but no words, such as one with drawings whose
    /// words were never read.
    static func needsWords(_ entry: Meeting, now: Date, audioFileExists: Bool) -> Bool {
        entry.kind == .dictation && isWordless(entry) && audioFileExists
            && now.timeIntervalSince(entry.date) < 7 * 24 * 60 * 60
    }

    /// Run `work`, and again after each wait when it throws. The last error is the one reported.
    @MainActor
    static func trying<T>(waits: [Double], _ work: @MainActor () async throws -> T) async throws -> T {
        for wait in waits {
            do { return try await work() } catch is CancellationError { throw CancellationError() } catch {
                try await Task.sleep(for: .seconds(wait))
            }
        }
        return try await work()
    }

    /// Shown when a capture produced no transcript. Says what to check.
    static let emptyTranscriptMessage =
        "No words transcribed. Check your microphone in Sound settings."

    static func emptyTranscriptMessage(mic: String?) -> String {
        guard let mic = mic?.trimmingCharacters(in: .whitespacesAndNewlines), !mic.isEmpty else {
            return emptyTranscriptMessage
        }
        return "No words transcribed. Input: \(mic). Check Sound settings if this keeps happening."
    }

    /// A press shorter than this with nothing heard is a slip of the fn key, not a failed dictation.
    static let accidentalTapSeconds: TimeInterval = 1.0

    /// The empty-transcript notice, or nil when the key was only tapped.
    static func emptyTranscriptNotice(mic: String?, heldSeconds: TimeInterval, newerRecording: Bool = false) -> String? {
        guard !newerRecording, heldSeconds.isFinite, heldSeconds >= accidentalTapSeconds else { return nil }
        return emptyTranscriptMessage(mic: mic)
    }

    /// Hold a short draft for review when none of its decoded words were clear.
    /// The recognizer's word scores must cover the actual text, including any
    /// vocabulary changes made after decoding. Missing evidence leaves the normal delivery path alone.
    static func needsRecognitionReview(_ transcript: String, duration: TimeInterval,
                                       words: [ASRWordConfidence]) -> Bool {
        guard duration.isFinite, duration > 0, duration <= 4 else { return false }
        func letters(in text: String) -> String {
            String(text.lowercased().filter { $0.isLetter || $0.isNumber })
        }
        let lexical = words.filter { !letters(in: $0.word).isEmpty }
        guard (2...6).contains(lexical.count),
              lexical.allSatisfy({ $0.confidence.isFinite && (0..<0.70).contains($0.confidence) }) else {
            return false
        }
        return lexical.map { letters(in: $0.word) }.joined() == letters(in: transcript)
    }
}
