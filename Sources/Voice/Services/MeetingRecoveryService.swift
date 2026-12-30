// VOICE — Meeting recovery & resilience.
// ============================================================
// PURPOSE: never let a meeting be lost again.
//
// THREE LAYERS:
//
//
//
// 3. LIVE CHECKPOINT (during a meeting)
//    `checkpointDraft(meetingId:segments:audioPath:)` writes the partial
//    meeting state to the DB every 30s during an active capture. If the app
//    crashes mid-meeting, the next launch finds the partial row and the
//    audio file together. Worst-case loss is the most recent 30s of
//    transcript (the audio loses nothing — it streams continuously).
//
// All three layers fail closed: errors are logged with [VOICE-RECOVERY]
// and never throw out to the caller in a way that takes down the app.
// ============================================================

import Foundation
import AVFoundation

/// Lightweight handle describing a meeting WAV on disk that has no DB row.
/// Returned by `discoverOrphanedMeetingAudio()`.
struct OrphanedMeetingAudio: Identifiable, Sendable {
    let id: UUID
    let audioFileURL: URL
    let createdAt: Date
    let durationSeconds: TimeInterval  // 0 if AVAudioFile couldn't read header
    let sizeBytes: Int64
}

/// Snapshot used by the live-checkpoint path. We don't import RecordingState
/// here to keep this service free of UI dependencies.
struct MeetingDraftSnapshot: Sendable {
    let meetingId: UUID
    let title: String
    let date: Date
    let durationSeconds: TimeInterval
    let segments: [TranscriptSegment]
    let audioFilePath: String?
    let sourceApp: String?
    let participantNames: [String]
}

/// Cheap identity check, even for an hours-long sparse WAV. No audio or path is stored.
struct RecoveryAudioStamp: Codable, Equatable, Sendable {
    let bytes: UInt64
    let modified: Date
    let inode: UInt64

    static func read(_ path: String) -> Self? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let size = attrs[.size] as? NSNumber, let date = attrs[.modificationDate] as? Date,
              let inode = attrs[.systemFileNumber] as? NSNumber else { return nil }
        return Self(bytes: size.uint64Value, modified: date, inode: inode.uint64Value)
    }
}

/// Automatic re-transcription history for one meeting. Kept in `recovery-attempts.json` beside the audio, keyed
/// by meeting id, so a capture that cannot produce a transcript is not retried on every launch.
struct RecoveryAttemptRecord: Codable, Equatable {
    var attempts: Int
    var quarantined: Bool
    var lastFailure: String?
    var updatedAt: Date
    var audio: RecoveryAudioStamp? = nil

    func canRetry(_ current: RecoveryAudioStamp, now: Date) -> Bool {
        guard attempts < RecoveryAttemptLedger.maxAutomaticAttempts else { return false }
        let changed = audio.map { $0 != current } ?? (current.modified > updatedAt)
        if changed { return true }
        guard !quarantined else { return false }
        if attempts == 0 { return true }
        let elapsed = now.timeIntervalSince(updatedAt)
        // Do not strand recordings behind a future timestamp after a clock correction.
        return elapsed < -300 || elapsed >= (attempts == 1 ? 1800 : 21600)
    }
}

@MainActor
enum RecoveryAttemptLedger {
    /// Automatic runs per meeting before it is quarantined. Manual re-transcription is never limited.
    nonisolated static let maxAutomaticAttempts = 3

    static var fileURL: URL {
        MeetingRecoveryService.meetingAudioDirectory.appendingPathComponent("recovery-attempts.json")
    }

    static func load(from url: URL? = nil) -> [String: RecoveryAttemptRecord] {
        let target = url ?? fileURL
        guard let data = try? Data(contentsOf: target),
              let decoded = try? JSONDecoder().decode([String: RecoveryAttemptRecord].self, from: data) else { return [:] }
        return decoded
    }

    static func save(_ ledger: [String: RecoveryAttemptRecord], to url: URL? = nil) {
        let target = url ?? fileURL
        guard let data = try? JSONEncoder().encode(ledger) else { return }
        try? FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: target, options: .atomic)
    }
}

@MainActor
final class MeetingRecoveryService {

    // MARK: - Dependencies (injected, never owned)

    private let storage: StorageService
    private let transcription: TranscriptionService
    private(set) var lastAudioFailure: String?

    /// Wall-clock time the recovery service was instantiated. Used to filter
    /// out files modified after app launch — those belong to the CURRENT
    /// session and must never be treated as orphans.
    private let launchTime: Date = Date()

    /// Minimum age (seconds) a file must be vs. `launchTime` before recovery
    /// will touch it. 30s buffer protects against clock skew and the case
    /// where capture started moments before recovery ran.
    private static let recoveryMinAgeSeconds: TimeInterval = 30

    /// Emergency escape hatch. When this UserDefaults key is true, ALL
    /// recovery operations short-circuit and return empty / no-op. Lets the
    /// user disable recovery from the command line if it's misbehaving:
    ///     defaults write <bundleID> voice.skipMeetingRecovery -bool YES
    private static let skipRecoveryDefaultsKey = "voice.skipMeetingRecovery"

    private static var skipRecoveryRequested: Bool {
        UserDefaults.standard.bool(forKey: skipRecoveryDefaultsKey)
    }

    init(storage: StorageService, transcription: TranscriptionService) {
        self.storage = storage
        self.transcription = transcription
    }

    // IMPORTANT INVARIANTS (do not break):
    //   1. Recovery is ONE-SHOT on app launch. No timers, no recurring
    //      background scans. If you ever add a scheduled rescan here, you
    //      will trigger the screen-recording-when-not-in-a-meeting bug.
    //   2. Recovery NEVER starts a new capture. This file must not call
    //      `MeetingCaptureService.start()`, instantiate `SCStream`, or call
    //      `SCShareableContent.current` — any of those will request screen
    //      recording permission and trip macOS's recording indicator.
    //   3. Recovery only touches files OLDER than `launchTime` (minus the
    //      30s buffer). Files written by the current session are off-limits.

    // MARK: - Audio directory

    /// Same path MeetingCaptureService writes to:
    /// ~/Library/Application Support/Voice/audio/meeting-*.wav
    /// (lowercase "audio" — historically the dir name).
    static var meetingAudioDirectory: URL {
        let appSupport: URL
        do {
            appSupport = try FileManager.default.url(
                for: .applicationSupportDirectory,
                in: .userDomainMask,
                appropriateFor: nil,
                create: true
            )
        } catch {
            appSupport = URL(fileURLWithPath: NSHomeDirectory())
                .appendingPathComponent("Library/Application Support")
        }
        return appSupport.appendingPathComponent("Voice/audio", isDirectory: true)
    }

    // MARK: - User-initiated audio file import
    //
    // Drag-and-drop or "Import audio…" file picker entry point. Accepts any
    // AVFoundation-readable format (m4a, mp3, wav, caf, aiff, …), converts
    // to 16kHz mono WAV in the meetings audio directory under a `meeting-*.wav`
    // filename, and inserts a Meeting row pointing at it. Caller can then
    // trigger retranscribe to populate segments + summary.

    /// Import an external audio file. Copies + converts to the canonical
    /// 16kHz mono WAV format Voice uses internally. Returns the created
    /// Meeting on success, nil on any failure (logged).
    func importAudioFile(_ sourceURL: URL, title customTitle: String? = nil, kind: MeetingKind? = nil) async -> Meeting? {
        lastAudioFailure = nil
        guard FileManager.default.fileExists(atPath: sourceURL.path) else {
            print("[VOICE-IMPORT] source file missing: \(sourceURL.path)")
            return nil
        }

        // Build the destination filename. We mimic the live-recording naming
        // convention so the orphan scanner + WAV-repair pass treat it the
        // same way as real meeting captures.
        let now = Date()
        let stamp: String = {
            let f = DateFormatter()
            f.dateFormat = "yyyy-MM-dd'T'HH-mm-ss"
            f.locale = Locale(identifier: "en_US_POSIX")
            f.timeZone = TimeZone.current
            return f.string(from: now)
        }()
        let shortID = String(UUID().uuidString.prefix(6)).lowercased()
        let destURL = Self.meetingAudioDirectory
            .appendingPathComponent("meeting-\(stamp)-\(shortID).wav")

        // Convert via AVAudioFile read + AVAudioConverter to 16kHz mono PCM.
        // afconvert would work too but keeping it in-process is more reliable
        // than spawning a subprocess from inside the app sandbox.
        let duration: TimeInterval
        do {
            duration = try Self.convertToCanonicalWAV(source: sourceURL, dest: destURL)
        } catch {
            // A partial copy left here would come back as a ghost "recovered" meeting.
            try? FileManager.default.removeItem(at: destURL)
            lastAudioFailure = (error as? TranscriptionService.AudioReadError)?.localizedDescription ?? "Couldn’t import this audio. Your original audio is still saved."
            print("[VOICE-IMPORT] \(lastAudioFailure!)")
            return nil
        }

        // Build the Meeting row.
        let derivedTitle = customTitle?.trimmingCharacters(in: .whitespaces)
            ?? sourceURL.deletingPathExtension().lastPathComponent
        let meeting = Meeting(
            id: UUID(),
            title: derivedTitle,
            date: now,
            duration: duration,
            segments: [],
            audioFilePath: destURL.path,
            kind: kind ?? (duration >= 300 ? .meeting : .dictation),
            sourceApp: nil
        )

        do {
            try storage.saveMeeting(meeting)
            print("[VOICE-IMPORT] recording imported (\(Int(duration))s)")
            return meeting
        } catch {
            print("[VOICE-IMPORT] DB save failed: \(error.localizedDescription)")
            // Try to clean up the orphan WAV we just wrote.
            try? FileManager.default.removeItem(at: destURL)
            return nil
        }
    }

    /// Convert any AVFoundation-readable audio file to 16kHz mono Float32 WAV
    /// at `dest`. Returns the destination's playback duration in seconds.
    private static func convertToCanonicalWAV(source: URL, dest: URL) throws -> TimeInterval {
        // Make sure the target dir exists.
        let dir = dest.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let inFile = try AVAudioFile(forReading: source)
        _ = try TranscriptionService.validateAudioLength(inFile)
        let inFormat = inFile.processingFormat
        guard let outFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16_000,
            channels: 1,
            interleaved: false
        ) else {
            throw NSError(domain: "VoiceImport", code: 10, userInfo: [NSLocalizedDescriptionKey: "couldn't build 16kHz mono format"])
        }
        guard let converter = AVAudioConverter(from: inFormat, to: outFormat) else {
            throw NSError(domain: "VoiceImport", code: 11, userInfo: [NSLocalizedDescriptionKey: "no converter for \(inFormat) → \(outFormat)"])
        }

        // WAV file settings — Float32 PCM, 16kHz, 1 channel. Matches the live
        // recording writer in MeetingCaptureService.
        let outSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 16_000.0,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        let outFile = try AVAudioFile(forWriting: dest, settings: outSettings, commonFormat: .pcmFormatFloat32, interleaved: false)

        // Stream in chunks so we don't OOM on long files (1-hour podcast).
        let bufFrames: AVAudioFrameCount = 16_000  // 1s of input per pull
        guard let inBuf = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: bufFrames) else {
            throw NSError(domain: "VoiceImport", code: 12)
        }

        // Output capacity must cover the worst-case ratio (rare upsampling).
        let outCap = AVAudioFrameCount(Double(bufFrames) * (16_000.0 / max(inFormat.sampleRate, 1)) + 1_024)
        guard let outBuf = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: outCap) else {
            throw NSError(domain: "VoiceImport", code: 13)
        }

        var totalOutFrames: Int64 = 0
        var inputExhausted = false
        var inputError: Error?

        while true {
            let previousPosition = inFile.framePosition
            var error: NSError?
            outBuf.frameLength = 0
            let status = converter.convert(to: outBuf, error: &error) { _, status in
                if inputExhausted {
                    status.pointee = .endOfStream
                    return nil
                }
                inBuf.frameLength = 0
                do {
                    try inFile.read(into: inBuf, frameCount: bufFrames)
                } catch {
                    inputError = error
                    status.pointee = .endOfStream
                    inputExhausted = true
                    return nil
                }
                if inBuf.frameLength == 0 {
                    status.pointee = .endOfStream
                    inputExhausted = true
                    return nil
                }
                status.pointee = .haveData
                return inBuf
            }
            if let inputError { throw inputError }
            if let error { throw error }
            if status == .error { throw TranscriptionService.AudioReadError.conversionFailed }
            if outBuf.frameLength > 0 {
                totalOutFrames += Int64(outBuf.frameLength)
                guard totalOutFrames <= Int64(TranscriptionService.maxAudioDurationSeconds * 16_000) else {
                    throw TranscriptionService.AudioReadError.tooLong
                }
                try outFile.write(from: outBuf)
            }
            if status == .endOfStream { break }
            if outBuf.frameLength == 0 && (inputExhausted || inFile.framePosition == previousPosition) { throw TranscriptionService.AudioReadError.conversionFailed }
        }

        return Double(totalOutFrames) / 16_000.0
    }

    // MARK: - Layer 1: Orphan scan

    /// Header repair writes either repair-meeting-… or repair-<UUID>-meeting-….
    /// The original remains on disk. A repaired recording owns both paths.
    nonisolated static func recordingKey(_ path: String) -> String {
        let url = URL(fileURLWithPath: path).standardizedFileURL
        let stem = url.lastPathComponent.lowercased().replacingOccurrences(
            of: #"^repair-(?:[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}-)?(?=meeting-)"#,
            with: "", options: .regularExpression)
        return url.deletingLastPathComponent().appendingPathComponent(stem).path.lowercased()
    }

    /// Find every meeting-*.wav file on disk whose path isn't referenced
    /// from any Meeting row in the DB. These are crash survivors.
    ///
    /// Safety guards (all of which must hold before recovery touches anything):
    ///   - `voice.skipMeetingRecovery` UserDefaults flag is false
    ///   - file's modification date is at least `recoveryMinAgeSeconds` older
    ///     than `launchTime` (so live-session files are never treated as orphans)
    func discoverOrphanedMeetingAudio() -> [OrphanedMeetingAudio] {
        // Emergency escape hatch — user can disable recovery entirely.
        if Self.skipRecoveryRequested {
            print("[VOICE-RECOVERY] skipped: \(Self.skipRecoveryDefaultsKey) is set")
            return []
        }

        let fm = FileManager.default
        let dir = Self.meetingAudioDirectory
        guard let entries = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.creationDateKey, .contentModificationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            print("[VOICE-RECOVERY] audio dir not readable at \(dir.path)")
            return []
        }

        // Files modified AFTER this cutoff belong to the current session and
        // must not be treated as orphans. We use launchTime - 30s so a capture
        // that started a few seconds before recovery ran is still excluded.
        let recencyCutoff = launchTime.addingTimeInterval(-Self.recoveryMinAgeSeconds)

        // Build a set of paths already known to the DB.
        let known: Set<String>
        do {
            let meetings = try storage.fetchAllMeetings()
            known = Set(meetings.compactMap { meeting -> String? in
                guard let path = meeting.audioFilePath else { return nil }
                // A missing repair copy must not hide a surviving original.
                return fm.isReadableFile(atPath: path) ? Self.recordingKey(path) : path.lowercased()
            })
        } catch {
            print("[VOICE-RECOVERY] couldn't fetch meetings for orphan compare: \(error)")
            return []
        }

        var orphans: [OrphanedMeetingAudio] = []
        for url in entries {
            let name = url.lastPathComponent
            guard name.hasPrefix("meeting-"),
                  name.hasSuffix(".wav") || name.hasSuffix(".caf")
            else { continue }

            if known.contains(Self.recordingKey(url.path)) { continue }

            let attrs = try? url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey, .fileSizeKey])
            let created = attrs?.creationDate ?? Date()
            let modified = attrs?.contentModificationDate ?? created
            let size = Int64(attrs?.fileSize ?? 0)

            // Skip files that belong to the current session. A file modified
            // after (launchTime - 30s) is either being written right now or
            // was created since launch — either way recovery has no business
            // touching it.
            if modified > recencyCutoff {
                print("[VOICE-RECOVERY] skipping live-session file: \(name) (modified \(modified))")
                continue
            }

            // Skip empty / header-only files. AVAudioFile writes a 44-byte
            // RIFF header at open; anything below ~1KB is effectively empty.
            guard size > 1024 else {
                print("[VOICE-RECOVERY] skipping empty orphan: \(name) (\(size) bytes)")
                continue
            }

            // Best-effort duration probe. afinfo or AVAudioFile both work; we
            // use AVAudioFile because we already depend on it. Falls back to
            // 0 if the header is bad (file written before close completed).
            var duration: TimeInterval = 0
            if let file = try? AVAudioFile(forReading: url) {
                duration = Double(file.length) / file.fileFormat.sampleRate
            }

            orphans.append(OrphanedMeetingAudio(
                id: UUID(),
                audioFileURL: url,
                createdAt: created,
                durationSeconds: duration,
                sizeBytes: size
            ))
        }

        // Newest first — most likely to be the one the user just lost.
        orphans.sort { $0.createdAt > $1.createdAt }

        print("[VOICE-RECOVERY] found \(orphans.count) orphaned meeting audio file(s)")
        return orphans
    }

    /// Auto-import an orphan: create a Meeting row pointing at the WAV with
    /// segments=[] (caller can run `retranscribe` later). Title gets a clear
    /// "(Recovered)" suffix so the user knows it came back from the dead.
    @discardableResult
    func importOrphan(_ orphan: OrphanedMeetingAudio) -> Bool {
        if Self.skipRecoveryRequested {
            print("[VOICE-RECOVERY] importOrphan skipped: \(Self.skipRecoveryDefaultsKey) is set")
            return false
        }
        let title = "Recovered meeting — \(Self.shortDate(orphan.createdAt))"
        let meeting = Meeting(
            id: orphan.id,
            title: title,
            date: orphan.createdAt,
            duration: orphan.durationSeconds,
            segments: [],
            audioFilePath: orphan.audioFileURL.path,
            kind: .meeting
        )
        do {
            guard try storage.insertRecoveredRecording(meeting) else { return false }
            print("[VOICE-RECOVERY] recovered recording (\(Int(orphan.durationSeconds))s)")
            return true
        } catch {
            print("[VOICE-RECOVERY] could not save recovered meeting")
            return false
        }
    }

    // MARK: - Automatic re-transcription with a retry cap

    /// The meetings the launch-time pass should try: empty transcripts with audio on disk, minus any meeting that is
    /// quarantined or has used its automatic attempts.
    func automaticRetranscribeCandidates(from meetings: [Meeting]) -> [Meeting] {
        let ledger = RecoveryAttemptLedger.load()
        // Retry at most one readable copy per recording. A transcript or a pending job
        // on a sibling takes precedence over all empty copies, even after a restart.
        let handled = Set(meetings.compactMap { row -> String? in
            guard row.kind == .meeting, let path = row.audioFilePath,
                  !row.segments.isEmpty || MeetingNotesQueue.hasPendingJob(row.id) else { return nil }
            return Self.recordingKey(path)
        })
        var seen = handled
        return meetings.compactMap { original in
            guard original.kind == .meeting, original.segments.isEmpty,
                  let path = original.audioFilePath, let stamp = RecoveryAudioStamp.read(path),
                  ledger[original.id.uuidString]?.canRetry(stamp, now: Date()) != false,
                  !MeetingNotesQueue.hasPendingJob(original.id) else { return nil }
            let candidate = Self.reconciledRepair(original)
            guard DictationRecoveryRules.needsAutoRetranscribe(candidate, audioFileExists: true),
                  seen.insert(Self.recordingKey(path)).inserted else { return nil }
            return candidate
        }
    }

    /// The orphan row predates header repair, so its duration may still be zero
    /// or cover only the last checkpoint. Probe the repaired copy, never the active writer.
    static func reconciledRepair(_ meeting: Meeting) -> Meeting {
        guard meeting.kind == .meeting, meeting.segments.isEmpty, let path = meeting.audioFilePath else { return meeting }
        let url = URL(fileURLWithPath: path)
        guard Self.recordingKey(path) != url.standardizedFileURL.path.lowercased(),
              let file = try? AVAudioFile(forReading: url), file.length > 0 else { return meeting }
        let seconds = Double(file.length) / file.processingFormat.sampleRate
        guard seconds.isFinite, seconds > 0 else { return meeting }
        var result = meeting
        result.duration = seconds
        return result
    }

    /// Recheck ownership after each asynchronous stage. A manual replay has
    /// no automatic lease and keeps its normal save behaviour.
    @MainActor private final class AutomaticReplay {
        let baseline: Meeting
        let canContinue: @MainActor () -> Bool
        let stillOwned: @Sendable () -> Bool
        var interrupted = false

        init(baseline: Meeting, path: String, stamp: RecoveryAudioStamp,
             canContinue: @escaping @MainActor () -> Bool) {
            self.baseline = baseline
            self.canContinue = canContinue
            let id = baseline.id
            self.stillOwned = {
                !MeetingNotesQueue.hasPendingJob(id) && RecoveryAudioStamp.read(path) == stamp
            }
        }

        func check() throws {
            guard !Task.isCancelled, canContinue(), stillOwned() else {
                interrupted = true
                throw CancellationError()
            }
        }
    }

    private func persistTranscript(_ updated: Meeting, replay: AutomaticReplay?) throws -> Bool {
        guard let replay else { try storage.saveMeeting(updated); return true }
        try replay.check()
        let saved = try storage.saveAutomaticTranscript(updated, replacing: replay.baseline,
                                                        stillEligible: replay.stillOwned)
        if !saved { replay.interrupted = true }
        return saved
    }

    func retranscribeAutomatically(meeting: Meeting,
                                   canContinue: @escaping @MainActor () -> Bool = { true }) async -> Meeting? {
        guard !Task.isCancelled, canContinue(), !Self.skipRecoveryRequested,
              !MeetingNotesQueue.hasPendingJob(meeting.id),
              let path = meeting.audioFilePath, let stamp = RecoveryAudioStamp.read(path),
              let baseline = try? storage.fetchMeeting(id: meeting.id),
              baseline.kind == .meeting, baseline.segments.isEmpty, baseline.title == meeting.title,
              baseline.audioFilePath == path, baseline.date == meeting.date else { return nil }
        let candidate = Self.reconciledRepair(baseline)
        guard DictationRecoveryRules.needsAutoRetranscribe(candidate, audioFileExists: true) else { return nil }
        let key = meeting.id.uuidString
        var ledger = RecoveryAttemptLedger.load()
        let previous = ledger[key]
        var record = previous ?? RecoveryAttemptRecord(attempts: 0, quarantined: false, lastFailure: nil, updatedAt: Date())
        guard record.canRetry(stamp, now: Date()) else { return nil }
        let replay = AutomaticReplay(baseline: baseline, path: path, stamp: stamp, canContinue: canContinue)
        record.audio = stamp
        record.updatedAt = Date()
        record.quarantined = false
        guard Self.isReadableCapture(URL(fileURLWithPath: path)) else {
            record.quarantined = true
            record.lastFailure = "Audio could not be read"
            ledger[key] = record
            RecoveryAttemptLedger.save(ledger)
            return nil
        }
        record.attempts += 1
        ledger[key] = record
        RecoveryAttemptLedger.save(ledger)
        let result = await retranscribe(meeting: candidate, replay: replay)
        var after = RecoveryAttemptLedger.load()
        guard after[key] == record else { return result }
        if result != nil {
            after.removeValue(forKey: key)
        } else if Task.isCancelled || replay.interrupted || !canContinue() || !replay.stillOwned() {
            // Restore the exact previous cooldown, including no ledger entry on the first attempt.
            after[key] = previous
        } else {
            record.lastFailure = lastAudioFailure ?? "No transcript"
            record.updatedAt = Date()
            record.quarantined = record.attempts >= RecoveryAttemptLedger.maxAutomaticAttempts
            after[key] = record
        }
        RecoveryAttemptLedger.save(after)
        return result
    }

    /// A capture that can produce a transcript: a readable file with audio frames in it.
    private static func isReadableCapture(_ url: URL) -> Bool {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        guard ((attributes?[.size] as? Int) ?? 0) > 1024 else { return false }
        guard let file = try? AVAudioFile(forReading: url), file.length > 0 else { return false }
        return true
    }

    // MARK: - Layer 2: Re-transcribe from saved audio

    /// Replace `meeting.segments` with a freshly-computed transcript from
    /// `meeting.audioFilePath`, run speaker diarization on the audio, merge
    /// in any Chrome-extension active-speaker events (named participants),
    /// and derive a clean human-readable title from the transcript content.
    /// Errors are logged but never thrown — caller gets `nil`.
    func retranscribe(meeting: Meeting) async -> Meeting? {
        await retranscribe(meeting: meeting, replay: nil)
    }

    private func retranscribe(meeting: Meeting, replay: AutomaticReplay?) async -> Meeting? {
        guard !Task.isCancelled else { return nil }
        lastAudioFailure = nil
        guard let path = meeting.audioFilePath,
              FileManager.default.fileExists(atPath: path)
        else {
            print("[VOICE-RECOVERY] retranscribe: no audio file for \(meeting.id)")
            return nil
        }
        let url = URL(fileURLWithPath: path)
        do {
            print("[VOICE-RECOVERY] retranscribing \(url.lastPathComponent)…")
            // 1. Transcribe via Parakeet. We chunk the file ourselves into
            //    ~30s windows and call transcribe(audioChunk:) per window,
            //    so we get ONE segment per window instead of the single
            //    mega-segment that transcribeFile would return for a long
            //    file. Per-window segments are what makes diarization-by-
            //    midpoint actually useful.
            let segments = try await chunkAndTranscribe(url: url, replay: replay)
            try replay?.check()
            guard !Task.isCancelled else { return nil }
            // Every chunk failing returns [] without throwing. Never replace an
            // existing title/transcript with nothing.
            guard !segments.isEmpty else {
                lastAudioFailure = "Couldn’t transcribe this recording. Your audio is still saved."
                print("[VOICE-RECOVERY] retranscribe produced no segments for \(meeting.id) — keeping existing transcript")
                return nil
            }

            // 2. Run audio-based diarization on the full WAV. The diarizer
            //    returns DiarizedTurn intervals with stable voice IDs.
            //    Failure is non-fatal — falls back to single-speaker labeling.
            // This fallback diarizer requires the entire signal. The normal notes
            // worker labels speakers from separate tracks at any duration.
            if let file = try? AVAudioFile(forReading: url), Double(file.length) > 3600 * file.processingFormat.sampleRate {
                return await saveWithFallbackLabels(meeting: meeting, segments: segments, replay: replay)
            }
            let diarizer = SpeakerDiarizer()
            await diarizer.reset()
            try replay?.check()
            let audioSamples: [Float]
            do {
                audioSamples = try Self.readSamplesAt16kMono(url: url)
            } catch {
                print("[VOICE-RECOVERY] couldn't read samples for diarization: \(error) — labeling all segments as MEETING")
                return await saveWithFallbackLabels(meeting: meeting, segments: segments, replay: replay)
            }
            let turns = await diarizer.diarize(samples: audioSamples, sampleRate: 16_000)
            guard !Task.isCancelled else { return nil }
            print("[VOICE-RECOVERY] diarizer found \(turns.count) speaker turn(s)")

            // Recognition currently returns chunks of roughly 30 seconds.
            // A chunk can contain multiple people, so a midpoint speaker label
            // would incorrectly attribute its full text to one participant.
            // Only label chunks when one diarized turn covers the whole chunk.
            let tagged = segments.map { seg -> TranscriptSegment in
                var result = seg
                let overlapping = turns.filter { $0.endTime > seg.startTime && $0.startTime < seg.endTime }
                let voices = Set(overlapping.map(\.voiceID))
                if voices.count == 1, let turn = overlapping.first,
                   turn.startTime <= seg.startTime, turn.endTime >= seg.endTime {
                    result.speaker = "Speaker \(turn.voiceID + 1)"
                    result.speakerId = "voice_\(turn.voiceID)"
                } else {
                    result.speaker = "Multiple speakers or unknown"
                    result.speakerId = nil
                }
                return result
            }

            let title = Self.deriveMeetingTitle(
                segments: tagged,
                participantNames: meeting.participantNames,
                date: meeting.date,
                sourceApp: meeting.sourceApp,
                currentTitle: meeting.title
            )

            // Re-transcription refreshes the audio transcript and preserves any saved notes or summary.
            var updated = meeting
            updated.segments = tagged
            updated.title = title
            if updated.duration <= 0, let last = tagged.last {
                updated.duration = last.endTime
            }
            guard !Task.isCancelled else { return nil }
            guard try persistTranscript(updated, replay: replay) else { return nil }
            let speakerCount = Set(tagged.map(\.speaker)).count
            print("[VOICE-RECOVERY] retranscribe done — \(tagged.count) segments, \(speakerCount) speaker(s)")
            return updated
        } catch is CancellationError {
            replay?.interrupted = true
            return nil
        } catch {
            lastAudioFailure = (error as? TranscriptionService.AudioReadError)?.localizedDescription ?? "Couldn’t transcribe this recording. Your audio is still saved."
            print("[VOICE-RECOVERY] retranscribe failed for \(meeting.id): \(lastAudioFailure!)")
            return nil
        }
    }

    // MARK: - retranscribe helpers

    /// Chunk a WAV/CAF into overlapping ~30s windows and run Parakeet on each.
    /// Returns per-window TranscriptSegments with proper session-relative times,
    /// with boundary text deduplicated so the same audio doesn't appear twice.
    ///
    /// ## Why chunk here (vs. letting `transcribeFile` handle it):
    /// `transcribeFile` returns a single mega-segment for long inputs — useless
    /// for diarization, which assigns ONE speaker per segment via midpoint
    /// lookup. Splitting into ~30s windows means a 60-minute meeting becomes
    /// ~120 segments, each landing in the right speaker turn.
    ///
    /// ## Why overlap (vs. a clean stride): Without overlap, Parakeet gets cold acoustic context at the chunk start
    /// and tail and mis-decodes the boundary words. With a 3s overlap, the boundary words appear in BOTH chunks —
    /// neither decoding had to guess what came next, so at least one side gets the words right. We then dedupe at
    /// stitch time, preferring the higher-confidence chunk's copy of the overlap.
    ///
    /// ## How the dedup works:
    /// For each adjacent chunk pair (L, R), search for the longest word-level
    /// suffix-of-L that matches a word-level prefix-of-R (case-insensitive,
    /// punctuation-stripped). The overlap window caps at ~14 words (≈3s of
    /// normal speech). The higher-confidence chunk's copy wins; the loser's
    /// duplicate is dropped. This is the same algorithm
    /// `TranscriptionService.chunkedTranscribe` uses inside Parakeet's own
    /// ~15s windows — proven against the original boundary-merge bug.
    ///
    /// Native meeting WAVs are already mono Float32. Seek directly so an eight-hour
    /// meeting never becomes a multi-gigabyte array. Imports retain conversion limits.
    final class WindowReader {
        private let file: AVAudioFile
        private let converted: [Float]?
        let count: Int

        init(url: URL) throws {
            file = try AVAudioFile(forReading: url)
            let format = file.processingFormat
            if format.channelCount == 1, format.sampleRate == 16_000,
               format.commonFormat == .pcmFormatFloat32, !format.isInterleaved,
               file.fileFormat.streamDescription.pointee.mFormatID == kAudioFormatLinearPCM {
                converted = nil
                count = Int(file.length)
            } else {
                let samples = try TranscriptionService.readSamplesAt16kMono(url: url)
                converted = samples
                count = samples.count
            }
        }

        func read(_ range: Range<Int>) throws -> [Float] {
            guard range.lowerBound >= 0, range.upperBound <= count, range.count <= 480_000 else {
                throw TranscriptionService.AudioReadError.invalidFormat
            }
            if range.isEmpty { return [] }
            if let converted { return Array(converted[range]) }
            guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: UInt32(range.count))
            else { throw TranscriptionService.AudioReadError.conversionFailed }
            var output: [Float] = []
            output.reserveCapacity(range.count)
            // Core Audio can return a short read at EOF even when the remaining
            // frames are seekable. Resume from the actual count, never pad with zeros.
            while output.count < range.count {
                try Task.checkCancellation()
                file.framePosition = Int64(range.lowerBound + output.count)
                buffer.frameLength = 0
                try file.read(into: buffer, frameCount: UInt32(range.count - output.count))
                guard buffer.frameLength > 0, let data = buffer.floatChannelData else {
                    throw TranscriptionService.AudioReadError.conversionFailed
                }
                output.append(contentsOf: UnsafeBufferPointer(start: data[0], count: Int(buffer.frameLength)))
            }
            return output
        }
    }

    private func chunkAndTranscribe(url: URL, replay: AutomaticReplay?) async throws -> [TranscriptSegment] {
        try replay?.check()
        let samples = try WindowReader(url: url)
        guard samples.count > 0 else { return [] }

        let sampleRate: Double = 16_000
        let chunkSamples = Int(sampleRate * 30)        // 30s window (decode budget)
        let strideSamples = Int(sampleRate * 27)       //  3s overlap between neighbors
        let overlapSeconds = 3.0
        // ~4 words/sec on normal English speech; 14 caps false-positive overlap matches.
        let overlapWordBudget = Int(overlapSeconds * 4) + 2

        // Collect raw per-chunk outputs first. We need both sides of every
        // seam in memory to do confidence-weighted dedup, so accumulate
        // everything before emitting final TranscriptSegments.
        struct ChunkOut {
            let index: Int
            let startTime: TimeInterval
            let endTime: TimeInterval
            var segment: TranscriptSegment      // mutable so we can edit text after merge
        }
        var rawChunks: [ChunkOut] = []
        var offset = 0
        var index = 0
        while offset < samples.count {
            try Task.checkCancellation()
            try replay?.check()
            let end = min(offset + chunkSamples, samples.count)
            let slice = try samples.read(offset..<end)
            let startTime = Double(offset) / sampleRate
            let endTime = Double(end) / sampleRate
            // Skip windows that are < 1.5s — Parakeet won't decode them well.
            if slice.count >= Int(sampleRate * 1.5) {
                do {
                    let segs = try await transcription.transcribe(
                        audioChunk: slice,
                        chunkStartTime: startTime
                    )
                    // `transcribe(audioChunk:)` returns ONE coarse segment per
                    // call (one TranscriptSegment spanning the whole window
                    // with concatenated text). If FluidAudio ever changes that
                    // we still defensively join all returned segments by space.
                    let joinedText = segs
                        .map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                        .joined(separator: " ")
                    if !joinedText.isEmpty {
                        // Average confidence across the returned pieces; nil
                        // if none reported one.
                        let confs = segs.compactMap { $0.confidence }
                        let avgConf: Float? = confs.isEmpty
                            ? nil
                            : confs.reduce(0, +) / Float(confs.count)
                        let representative = TranscriptSegment(
                            id: segs.first?.id ?? UUID(),
                            speaker: "Speaker 1",                // overwritten by diarization later
                            speakerId: segs.first?.speakerId,
                            text: joinedText,
                            startTime: startTime,
                            endTime: min(endTime, segs.last?.endTime ?? endTime),
                            confidence: avgConf,
                            isFinal: true,
                            suspectWords: segs.first?.suspectWords
                        )
                        rawChunks.append(ChunkOut(
                            index: index,
                            startTime: startTime,
                            endTime: endTime,
                            segment: representative
                        ))
                    }
                } catch {
                    // A missing window must not silently replace an existing transcript.
                    throw error
                }
            }
            // Advance by stride to overlap with the next window. When we've
            // reached the end of the file, break — no point starting another
            // window that would just re-decode samples we already covered.
            if end == samples.count { break }
            offset += strideSamples
            // Safety net for pathological stride/chunkSamples combos.
            if offset >= samples.count { break }
            index += 1
        }

        // Walk pairs of adjacent chunks and dedupe their overlap region.
        // For each seam, the higher-confidence chunk's copy wins; we trim
        // the duplicate from the loser. Trimming the LEFT chunk means
        // dropping its suffix; trimming the RIGHT chunk means dropping
        // its prefix. Either way the spoken audio appears in the final
        // transcript exactly once.
        if rawChunks.count >= 2 {
            for i in 1..<rawChunks.count {
                guard rawChunks[i - 1].index + 1 == rawChunks[i].index else { continue }
                let leftText = rawChunks[i - 1].segment.text
                let rightText = rawChunks[i].segment.text
                let leftConf = rawChunks[i - 1].segment.confidence ?? 0
                let rightConf = rawChunks[i].segment.confidence ?? 0
                let result = Self.dedupOverlap(
                    left: leftText,
                    right: rightText,
                    leftConf: leftConf,
                    rightConf: rightConf,
                    maxWords: overlapWordBudget
                )
                rawChunks[i - 1].segment.text = result.left
                rawChunks[i].segment.text = result.right
                if result.matchedWords > 0 {
                    print(
                        "[VOICE-RECOVERY] seam \(i - 1)→\(i): "
                        + "kept=\(result.keptSide) words=\(result.matchedWords) "
                        + "confL=\(String(format: "%.3f", leftConf)) "
                        + "confR=\(String(format: "%.3f", rightConf))"
                    )
                }
            }
        }

        // Final pass: assemble TranscriptSegments and drop anything that ended
        // up empty after dedup (rare — happens when one chunk was entirely
        // covered by the other's higher-confidence copy of the same audio).
        var out: [TranscriptSegment] = []
        out.reserveCapacity(rawChunks.count)
        for chunk in rawChunks {
            let cleaned = chunk.segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if cleaned.isEmpty { continue }
            var seg = chunk.segment
            seg.text = cleaned
            // Keep the window's wall-clock bounds. Midpoint-based diarization
            // doesn't care about a few seconds of slack at the edges; the
            // important property is that each segment's midpoint sits in
            // the middle of the audio it transcribes, far from any seam.
            seg.startTime = chunk.startTime
            seg.endTime = min(chunk.endTime, Double(samples.count) / sampleRate)
            out.append(seg)
        }
        print("[VOICE-RECOVERY] chunkAndTranscribe → \(out.count) segments across \(rawChunks.count) windows (stride=\(strideSamples / Int(sampleRate))s overlap=\(Int(overlapSeconds))s)")
        return out
    }

    /// Find the longest word-level overlap at the L-suffix / R-prefix seam
    /// and trim it from the lower-confidence side. Returns the trimmed
    /// strings plus a tag for which side kept the overlap and how many
    /// words matched ("none"/0 when no overlap was detectable).
    ///
    /// Match rules (mirroring `TranscriptionService.mergeByWordOverlap`):
    ///   - case-insensitive, with punctuation stripped at the match step
    ///   - at least 2 consecutive matching words
    ///   - >= 75% words agree across the candidate window
    ///   - first AND last word of the window agree (anchors prevent drift)
    ///
    /// When no overlap is detected we leave both sides untouched — the
    /// audio probably DID change at the boundary (silence, speaker swap,
    /// or one of the chunks mis-decoded badly enough that we can't find
    /// a match). False-negative is preferable to false-positive here:
    /// dropping non-overlapping content would lose user speech.
    ///
    /// ## Word-split repair
    /// One specific failure mode this also catches: a word split across
    /// the seam ("the proj" + "ect timeline"). The overlap match won't
    /// fire on "proj"/"ect" because they're different words, but the
    /// 3-second acoustic overlap above this means BOTH chunks should
    /// have decoded "project" fully — we just keep the version from the
    /// higher-confidence side. (If somehow neither side got the full
    /// word, that's a transcription failure we can't fix in stitching.)
    private static func dedupOverlap(
        left: String,
        right: String,
        leftConf: Float,
        rightConf: Float,
        maxWords: Int
    ) -> (left: String, right: String, keptSide: String, matchedWords: Int) {
        let lWords = left.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        let rWords = right.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        guard !lWords.isEmpty, !rWords.isEmpty else {
            return (left, right, "none", 0)
        }

        // Normalize for comparison: lowercase, drop trailing punctuation.
        // Mid-word punctuation (don't, well-known) stays untouched so we
        // don't merge "don't" with "dont" — that's the right call: those
        // are different surface forms even if they sound the same.
        let trailingPunct = CharacterSet.punctuationCharacters
        let norm: (String) -> String = { s in
            s.lowercased().trimmingCharacters(in: trailingPunct)
        }

        let maxK = min(maxWords, lWords.count, rWords.count)
        var bestK = 0
        let minK = 2     // require at least 2 consecutive matching words
        if maxK >= minK {
            for k in stride(from: maxK, through: minK, by: -1) {
                let lTail = lWords.suffix(k).map(norm)
                let rHead = rWords.prefix(k).map(norm)
                var hits = 0
                for j in 0..<k where lTail[j] == rHead[j] { hits += 1 }
                let ratio = Double(hits) / Double(k)
                // First + last anchors keep us from matching mid-overlap
                // coincidences (e.g. "the" appearing on both sides by chance).
                if ratio >= 0.75 && lTail.first == rHead.first && lTail.last == rHead.last {
                    bestK = k
                    break
                }
            }
        }

        if bestK == 0 {
            return (left, right, "none", 0)
        }

        // Higher-confidence side keeps its copy of the overlap region; the
        // other side gets the overlap trimmed from its boundary. Ties go to
        // the LEFT chunk (arbitrary but stable — and the left chunk's tail
        // tends to have slightly more LM context than the right's head).
        if leftConf >= rightConf {
            // L keeps the overlap; drop R's prefix of `bestK` words.
            let rTrimmed = rWords.dropFirst(bestK).joined(separator: " ")
            return (left, rTrimmed, "left", bestK)
        } else {
            // R keeps the overlap; drop L's suffix of `bestK` words.
            let lTrimmed = lWords.dropLast(bestK).joined(separator: " ")
            return (lTrimmed, right, "right", bestK)
        }
    }

    /// Last-resort save path: transcription worked but diarization couldn't
    /// even read samples. All segments get a generic "MEETING" label.
    private func saveWithFallbackLabels(meeting: Meeting, segments: [TranscriptSegment], replay: AutomaticReplay?) async -> Meeting? {
        guard !Task.isCancelled else { return nil }
        let tagged = segments.map { seg -> TranscriptSegment in
            var s = seg
            s.speaker = "Speaker"
            return s
        }
        var updated = meeting
        updated.segments = tagged
        updated.title = Self.deriveMeetingTitle(
            segments: tagged,
            participantNames: meeting.participantNames,
            date: meeting.date,
            sourceApp: meeting.sourceApp,
            currentTitle: meeting.title
        )
        if updated.duration <= 0, let last = tagged.last {
            updated.duration = last.endTime
        }
        do {
            guard try persistTranscript(updated, replay: replay) else { return nil }
            return updated
        } catch {
            print("[VOICE-RECOVERY] fallback save failed: \(error)")
            return nil
        }
    }

    private static func readSamplesAt16kMono(url: URL) throws -> [Float] {
        try TranscriptionService.readSamplesAt16kMono(url: url)
    }

    private static func deriveMeetingTitle(
        segments: [TranscriptSegment],
        participantNames: [String],
        date: Date,
        sourceApp: String?,
        currentTitle: String
    ) -> String {
        let dateStr: String = {
            let f = DateFormatter()
            f.dateFormat = "MMM d"
            f.locale = Locale(identifier: "en_US_POSIX")
            return f.string(from: date)
        }()

        // Named-participants path — gives the cleanest, most useful title.
        let names = participantNames
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        if !names.isEmpty {
            let me = (UserDefaults.standard.string(forKey: "voice.userName") ?? "").trimmingCharacters(in: .whitespaces)
            let others = names.filter { $0.caseInsensitiveCompare(me) != .orderedSame }
            if !others.isEmpty {
                let joined: String
                if others.count == 1 { joined = others[0] }
                else if others.count == 2 { joined = "\(others[0]) and \(others[1])" }
                else { joined = "\(others.prefix(2).joined(separator: ", ")) and \(others.count - 2) others" }
                return "Meeting with \(joined) · \(dateStr)"
            }
        }

        // Transcript-derived path. Take the first segment with at least 5 real
        // words and truncate to ~60 chars. Skip obvious filler-only openers.
        let firstSubstantive = segments.first(where: { seg in
            let words = seg.text.split(separator: " ").filter { !$0.isEmpty }
            return words.count >= 5
        })
        if let seg = firstSubstantive {
            let cleaned = seg.text.trimmingCharacters(in: .whitespacesAndNewlines)
            // Strip trailing punctuation since we'll be appending the date.
            let stripped = cleaned.trimmingCharacters(in: CharacterSet(charactersIn: ".!?,;:"))
            let shortened: String
            if stripped.count <= 60 { shortened = stripped }
            else {
                let cutoff = stripped.index(stripped.startIndex, offsetBy: 60)
                shortened = String(stripped[..<cutoff]) + "…"
            }
            return "\(shortened) · \(dateStr)"
        }

        // Time-bucket fallback. Used when transcript is too short / noisy.
        let hour = Calendar.current.component(.hour, from: date)
        let bucket: String
        switch hour {
        case 5..<12:  bucket = "Morning"
        case 12..<17: bucket = "Afternoon"
        case 17..<22: bucket = "Evening"
        default:      bucket = "Night"
        }
        let appLabel: String
        switch sourceApp {
        case "com.google.meet":         appLabel = "Meet"
        case "us.zoom.xos":              appLabel = "Zoom"
        case "com.microsoft.teams2":    appLabel = "Teams"
        case "com.cisco.webex.meetings": appLabel = "Webex"
        default:                         appLabel = "recording"
        }
        return "\(bucket) \(appLabel) · \(dateStr)"
    }

    // MARK: - Layer 3: Live checkpoint (during a meeting)

    /// Save the in-progress meeting row to GRDB. Idempotent — uses the same
    /// meetingId, so calling this every 30s just overwrites the row with the
    /// growing segment list. If the app crashes here, the row stays.
    ///
    /// `kind` is forced to `.meeting`. `audioFilePath` should be the live
    /// path that MeetingCaptureService is streaming into.
    func checkpointDraft(_ draft: MeetingDraftSnapshot) {
        let meeting = Meeting(
            id: draft.meetingId,
            title: draft.title,
            date: draft.date,
            duration: draft.durationSeconds,
            segments: draft.segments,
            audioFilePath: draft.audioFilePath,
            kind: .meeting,
            sourceApp: draft.sourceApp,
            participantNames: draft.participantNames
        )
        do {
            try storage.saveMeeting(meeting)
            print("[VOICE-RECOVERY] draft checkpoint: \(draft.segments.count) segments, \(Int(draft.durationSeconds))s")
        } catch {
            // Non-fatal — the live capture continues, we just don't have a
            // crash-safe snapshot for this tick.
            print("[VOICE-RECOVERY] draft checkpoint failed: \(error)")
        }
    }

    // MARK: - Formatting

    private static func shortDate(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "MMM d, h:mm a"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f.string(from: date)
    }
}

