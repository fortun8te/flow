// VOICE — Recording Coordinator
// ============================================================
// Orchestrates the dictation pipeline:
//   AudioCapture → ParakeetEngine (streaming) → UI Updates → Storage
//
// FluidAudio's SlidingWindowAsrManager streams transcripts as the user
// speaks, so this file is now just plumbing — no chunk-counting, no
// pendingChunkCount, no awaitPendingTranscriptions. `stop()` returns
// the final segments synchronously (well, async but immediately).
//
// Live partial text is republished onto state.currentTranscript so the
// History/overlay sees text appear in real-time.
//
// ============================================================
// CONCURRENT RECORDING CONTRACT (read this before changing anything)
// ============================================================
// The user can re-press the hotkey BEFORE the prior recording's
// transcribe→polish→paste pipeline has finished. We support up to ~3
// recordings in flight at once (no hard cap here; the practical limit
// is whatever the host can run before Parakeet gets backed up).
//
// Audio capture is SERIALIZED — AVAudioEngine owns a single input
// node, so only one session can be writing to a .caf at a time. But:
//
//   • Each session has a unique audio file: dictation-<UUID>.caf,
//     so a re-press never clobbers the prior file on disk.
//
//   • `claimRecordingSync()` synchronously stops the engine + clears
//     instance state (currentAudioFileURL, currentSessionId) the
//     instant the user releases the hotkey. The NEXT `startRecording()`
//     call can therefore spin up a fresh engine immediately — it doesn't
//     wait for the prior pipeline's transcribe/polish/paste to finish.
//
//   • `stopRecording(claiming:)` runs the drain + transcribe path
//     against the pre-captured (claimed) context. Multiple of these
//     can be in flight concurrently — they share the singleton
//     `batchManager` actor (FluidAudio's AsrManager), which serializes
//     internally. So if session N+1's transcribe arrives before N's
//     has returned, it queues behind it on the model actor — not on
//     the audio engine.
//
//   • Mid-flight state writes inside stopRecording (currentTranscript,
//     skipPolishForCurrent) would clobber each other for concurrent
//     sessions, so we DO NOT
//     write them when our session is no longer the active one. The
//     `currentRecordingSessionId` counter is the gate. Stale sessions
//     still RETURN their segments to the caller — VoiceApp's pasteChain
//     uses those values directly and preserves FIFO paste order.
//
//   • The chronological paste anchor lives in VoiceApp's `pasteChain`
//     (Task<Void, Never>?). Each finish task reserves its slot in the
//     chain at Parakeet-return time, so paste order = finishRecording-
//     call order regardless of how long each polish takes. See the
//     "BUGFIX (Category 4)" block in VoiceApp.finishRecording().
//
// Logging contract: every coordinator log line should include
// `session=<8-char-prefix>` so concurrent flows can be untangled in
// the transcript. The helper `sessTag()` formats this.
// ============================================================

import UserNotifications
import Foundation
import AppKit
import FluidAudio
import AVFoundation
import Combine

@MainActor
@Observable
class RecordingCoordinator {
    // Services
    let audioCapture = AudioCaptureService()
    let transcription = TranscriptionService()
    /// Mutes the default output during a mic dictation (see DictationAudioDucking.swift).
    let dictationAudioDucker = DictationAudioDucker()
    /// Set by the app: true while a meeting is being captured. Output is never touched then.
    var isMeetingCaptureActive: () -> Bool = { false }
    let speechModels = SpeechModelSelection()
    @ObservationIgnored private var speechModelActivationTask: Task<Void, Never>?
    @ObservationIgnored private var decoderIdleObserver: NSObjectProtocol?
    private var isRecoveringAudio = false
    private(set) var isPreparingServices = false
    private var storageInitialized = false
    // Made internal (was `private`) so MeetingRecoveryService can use the same
    // DB instance for orphan scan / draft checkpoint / re-transcribe paths.
    let storage = StorageService()

    // State (shared with UI via RecordingState)
    var state: RecordingState

    private var livePreviewPostedAt = Date.distantPast
    private var livePreviewPostedText = ""
    /// Where the part of the live text starts that still goes through the rules.
    private var livePreviewFrom = 0
    private var livePreviewHeard = ""
    private var livePreviewSteady = LiveSteady()

    // Internal
    private var recordingStartTime: Date?
    private var elapsedTimer: Timer?
    private var levelsTimer: Timer?
    private var startupTask: Task<Void, Never>?

    /// URL of the retained audio file for the current recording (if any).
    private var currentAudioFileURL: URL?
    /// Ownership token for the current recording's writer. Every close, drain and part lookup for this
    /// recording goes through it, so a newer recording's writer is never touched.
    private var currentWriterSession: AudioWriterSession?

    /// Byte thresholds for a finished dictation file: 16 kHz mono Float32, 4 bytes per frame.
    /// A file carries 11,520 B of padding (1,920 lead-in + 960 trailing frames = 180 ms).
    /// Floor: 20,000 B = that padding + 8,480 B of real audio (2,120 frames = 132.5 ms). The whole file is then
    /// 312.5 ms, above FluidAudio's 300 ms minimum. Files below the floor are not transcribed.
    /// A quiet clip the speech gate calls silent is kept when a second recognizer hears the same words
    /// (see `LocalDictationRecovery.confirmsSpeech`). Not while media plays: Whisper would hear the video too.
    static func secondRecognizerKeeps(reason: String, heard: String, audio: URL, capturedSeconds: Double,
                                      mediaPlaying: Bool, session: UUID) async -> Bool {
        guard reason.hasPrefix("silent capture"), !mediaPlaying, capturedSeconds <= 15,
              !SpeechPresenceGate.normalize(heard).isEmpty else { return false }
        let kept = await Task.detached(priority: .userInitiated) {
            LocalDictationRecovery.confirmsSpeech(audio: audio, heard: heard)
        }.value
        if kept {
            vlog("[VOICE-VAD] kept quiet capture: second recognizer agreed — \(reason)")
            Telemetry.signal("transcribe.rescued", "second_recognizer", ["session": String(session.uuidString.prefix(8))])
        }
        return kept
    }

    static var minimumTranscribableBytes: Int { AudioCaptureService.paddingBytes + 8_480 }
    /// Below this total (562.5 ms, which is 382.5 ms of real speech after the padding) the polish step is skipped
    /// and rule-based formatting is used, because a single short reply can be mangled by the LLM.
    static let polishSkipCeilingBytes = 36_000

    /// UUID that names the current recording's audio file AND will be
    /// reused as the Meeting.id on save — so the persisted audio at
    /// `<AppSupport>/Voice/audio/dictation-<id>.caf` is reachable from
    /// the transcript row via `Meeting.audioFilePath`.
    private var currentSessionId: UUID?
    private(set) var currentPasteTarget: CursorPaster.PasteTargetSnapshot?
    private var lastReportedMicFallback: String?

    /// Monotonic counter bumped on each new `startRecording()`. Used to
    /// drop stale async work when the user rapidly re-presses the hotkey
    /// before the previous transcribe → polish → paste pipeline has finished.
    /// Singleton model actors (Granite/Moonshine/Qwen3) serialize internally,
    /// so without this guard a second recording's pipeline would queue behind
    /// the first and could paste out of order. After every `await` in the
    /// pipeline, compare a locally-captured copy against this counter and
    /// bail early on mismatch.
    private var currentRecordingSessionId: UInt64 = 0

    /// Read-only accessor for the session counter so the polish/paste
    /// chain in VoiceApp can perform the same staleness check after its
    /// own awaits.
    var recordingSessionId: UInt64 { currentRecordingSessionId }

    /// Soft cap (bytes) for the total size of retained audio. Once the
    /// directory exceeds this, oldest files are pruned to bring it back
    /// under the cap. 5 GB ≈ ~40 hours @ 16 kHz / Float32 mono.
    private let audioDirectoryByteCap: Int = 5 * 1024 * 1024 * 1024

    /// URL of the most recently completed dictation's audio file.
    /// Persistent: the file stays on disk and its path is written to
    /// `Meeting.audioFilePath` so users can replay/re-process later.
    /// `releaseLastDictationAudio()` still works as an explicit "drop now"
    /// hook (e.g. for a privacy-mode toggle). The `lastDictationCleanupTask`
    /// is retained only so the public release helper can cancel a (now
    /// nonexistent) pending task without compiling differently.
    private(set) var lastDictationAudioURL: URL?
    private var lastDictationCleanupTask: Task<Void, Never>?

    /// Background task that re-transcribes orphan audio files left over from
    /// a crash during transcription. Deferred while a recording is active so
    /// it can't steal model time from the live path. See `recoverOrphanRecordings`.
    private var orphanRecoveryTask: Task<Void, Never>?

    // Live-partials sliding window for lock-mode preview.
    private var slidingWindowManager: SlidingWindowAsrManager?
    private var livePartialsTask: Task<Void, Never>?

    /// Fired when the user speaks the configured stop word (default
    /// "finito") at the trailing edge of a hands-free (locked) recording.
    /// AppDelegate wires this to exitLockMode() + finishRecording() — the
    /// same commit path as a third-tap lock exit. Only ever fires during
    /// lock mode, where live partials run and there's no key to release.
    var onStopWordDetected: (() -> Void)?
    var onHandsFreeSilence: (() -> Void)?
    /// Debounce so a stop word can't double-fire across rapid confirmed updates.
    private var lastStopWordFireAt: Date?

    init(state: RecordingState) {
        self.state = state
        decoderIdleObserver = NotificationCenter.default.addObserver(
            forName: Notification.Name("voice.speechDecoderIdle"), object: transcription, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.reconcileSpeechModelSelection() }
        }
        observeSpeechModelActivity()
        // Undo a mute left behind if the app quit or crashed mid-dictation.
        dictationAudioDucker.recoverInterruptedMute()
        DispatchQueue.global(qos: .utility).async { SpeakerTap.checkAllowed() }
    }

    deinit {
        if let decoderIdleObserver { NotificationCenter.default.removeObserver(decoderIdleObserver) }
    }

    func requestSpeechModelSelection(_ rawID: String) {
        do {
            try speechModels.requestSelection(rawID: rawID)
            refreshSpeechModelAvailability()
            reconcileSpeechModelSelection()
        } catch {
            NotificationCenter.default.post(name: .voiceError, object: nil,
                userInfo: ["message": "That speech model is not supported."])
        }
    }

    func refreshSpeechModelAvailability() {
        for model in SpeechModelCatalog.models() {
            speechModels.observeAvailability(SpeechModelLoader.artifactsPresent(model) ? .available : .missing, for: model.id)
        }
    }

    private func observeSpeechModelActivity() {
        withObservationTracking {
            _ = state.isRecording
            _ = state.transcribingCount
            _ = state.isCapturingMeeting
            _ = isRecoveringAudio
            _ = isPreparingServices
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.observeSpeechModelActivity()
                self?.reconcileSpeechModelSelection()
            }
        }
    }

    private func reconcileSpeechModelSelection() {
        speechModels.updateBusyState(.init(recording: state.isRecording,
            transcribing: state.isTranscribing || transcription.hasInFlightTranscription,
            meeting: state.isCapturingMeeting, recovery: isRecoveringAudio || isPreparingServices))
        guard storageInitialized, speechModelActivationTask == nil,
              let operation = speechModels.beginActivation() else { return }
        speechModelActivationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.speechModelActivationTask = nil
                self.reconcileSpeechModelSelection()
            }
            do {
                let prepared = try await SpeechModelLoader.prepare(operation.model)
                self.speechModels.updateBusyState(.init(recording: self.state.isRecording,
                    transcribing: self.state.isTranscribing || self.transcription.hasInFlightTranscription,
                    meeting: self.state.isCapturingMeeting, recovery: self.isRecoveringAudio || self.isPreparingServices))
                let completion = self.speechModels.completeActivationIfIdle(operation) {
                    self.transcription.installPreparedModel(prepared)
                }
                if completion == .applied { self.state.modelState = self.transcription.modelState }
            } catch {
                self.speechModels.failActivation(operation, reason: Task.isCancelled ? .cancelled : .loadingFailed)
            }
        }
    }

    /// Short tag for logs: `session=<first-8-of-uuid>`. Pass the persistent
    /// session UUID (the one that names the audio file) so concurrent flows
    /// can be untangled from the transcript. Returns empty when nil.
    private func sessTag(_ id: UUID?) -> String {
        guard let id else { return "session=—" }
        return "session=\(id.uuidString.prefix(8))"
    }

    // MARK: - Lifecycle

    /// Call once at app launch to load models and prepare services.
    func prepare() async {
        isPreparingServices = true
        defer {
            isPreparingServices = false
            speechModels.observeActiveModel(transcription.activeModelID)
            refreshSpeechModelAvailability()
            reconcileSpeechModelSelection()
        }
        do {
            try storage.initialize()
            storageInitialized = true
            // This prepared file was created from the user's explicit export.
            // Never reimport a note the user later deletes from VOICE.
            if !UserDefaults.standard.bool(forKey: "voice.wisprMeetingsImported") {
                do {
                    if let report = try WisprMeetingImportService.run(storage: storage) {
                        if report.skipped == 0 {
                            UserDefaults.standard.set(true, forKey: "voice.wisprMeetingsImported")
                        }
                        NotificationCenter.default.post(name: Notification.Name("voice.meetingsChanged"), object: nil)
                        vlog("[VOICE-IMPORT] meetings added=\(report.imported), already present=\(report.existing), skipped=\(report.skipped)")
                    }
                } catch { vlog("[VOICE-IMPORT] saved meeting import unavailable") }
            }

            // Disk safety: prune audio folder if it's over the 5GB cap.
            // Non-blocking background pass on the main actor (storage is
            // not Sendable; the prune itself is cheap I/O).
            Task { @MainActor [weak self] in
                _ = self?.storage.pruneAudioBySize()
            }

            // Sync model state to UI as Parakeet downloads/loads.
            state.modelState = .downloading(progress: 0)

            // Keep speech and the audio HAL ready for the first word.
            // Cleanup models are requested when dictation or editing starts.
            let prewarmStart = Date()
            async let txReady: Void = {
                try await transcription.prepare()
            }()
            async let audioReady: Void = Task.detached(priority: .userInitiated) { [audioCapture] in
                audioCapture.warmup()
            }.value

            // The optional vocabulary rescoring model loads only when the
            // streaming path actually needs it, avoiding an unused launch load.

            try await txReady
            await audioReady
            vlog("[VOICE TIMINGS] prewarm-parallel: \(Int(Date().timeIntervalSince(prewarmStart) * 1000))ms")
            state.modelState = transcription.modelState

            // Dictation currently uses the configured Parakeet service. Other
            // transcriber source files are not automatically selected here.

            // Force lazy init of the SoundEffects engine so the first
            // playStart() earcon doesn't pay ~20ms engine.start() cost.
            _ = SoundEffects.self

            // Crashed-recording recovery: scan for orphan dictation audio
            // (files on disk with no matching Meeting row) and re-transcribe
            // them in the background. If the user starts a new recording
            // before this completes, the recovery loop defers itself.
            // Run at .background priority so it never competes with the hotkey
            // listener or live transcription. The body still hops to the main
            // actor for storage/transcription calls, but awaits yield freely.
            // Cancel any prior recovery task before reassigning. `prepare()` is
            // normally called once, but a re-init (e.g. a future post-wake
            // re-prepare) would otherwise orphan the previous background task,
            // leaking it and letting two recovery loops race on the same audio
            // directory.
            orphanRecoveryTask?.cancel()
            orphanRecoveryTask = Task(priority: .background) { @MainActor [weak self] in
                await self?.recoverOrphanRecordings()
            }
        } catch {
            state.modelState = .error(error.localizedDescription)
            vlog("[VOICE] Initialization error: \(error.localizedDescription)")
            Telemetry.signal("coordinator.prepare_failed", "init", [
                "error": error.localizedDescription
            ])
        }
    }

    // MARK: - Recording Control

    /// Start recording from the configured audio source.
    func startRecording() {
        guard state.isRecording || state.transcribingCount < 3 else {
            state.pendingRecordingStart = false
            state.pendingRecordingStartAt = nil
            NotificationCenter.default.post(name: .voiceError, object: nil,
                userInfo: ["message": "Finishing previous dictations. Try again in a moment."])
            return
        }
        let enterTime = Date()
        vlog("[VOICE-RC] startRecording() ENTER at \(enterTime) (already recording: \(state.isRecording))")
        guard !state.isRecording else {
            vlog("[VOICE-RC] startRecording() EARLY-EXIT — already recording")
            return
        }

        vlog("[VOICE-RC] isRecording: false → true at \(Date()) (SYNC, before any Task)")
        RealWordFixer.shared.prewarm()
        transcription.rewarmIfIdle()     // the recognizer too, when it has sat idle for a couple of minutes
        currentPasteTarget = CursorPaster().captureTargetSnapshot()
        state.isRecording = true
        state.isPaused = false
        state.elapsedSeconds = 0
        state.currentTranscript = []
        recordingStartTime = Date()

        // PERSISTENCE GUARANTEE: the audio file is named by the same UUID
        // that will become the Meeting's primary key, so the recording's
        // audio lives at a stable, lookup-by-ID path for the lifetime of
        // the transcript. See `stopRecording()` where this ID is used as
        // the Meeting.id and written to Meeting.audioFilePath.
        let sessionId = UUID()
        self.currentSessionId = sessionId
        // Bump the staleness counter so any in-flight pipeline from a
        // previous recording can detect it's been superseded and bail.
        currentRecordingSessionId &+= 1
        vlog("[VOICE-RC] \(sessTag(sessionId)) phase=record-begin counter=\(currentRecordingSessionId)")
        Telemetry.signal("recording.start", UserDefaults.standard.string(forKey: "audioSource") ?? "microphone", [
            "session": String(sessionId.uuidString.prefix(8)),
            "counter": currentRecordingSessionId
        ])
        // The audio file is named by `sessionId` (a fresh UUID per call),
        // guaranteeing no collision with a still-transcribing prior recording.
        // Even if two `startRecording()` calls overlap conceptually, each gets
        // its own .caf path. Audio capture itself remains serialized at the
        // engine layer — that's a HW constraint, not a state contract.
        let audioURL = makeDictationAudioURL(id: sessionId)
        do {
            let session = try audioCapture.startWritingToFile(url: audioURL)
            // Second opinion: use Whisper while Unified is unavailable or loading.
            DispatchQueue.global(qos: .userInitiated).async { CohereWarmServer.shared.prewarm() }
            keepSpeechWarm(counter: currentRecordingSessionId)
            if !UnifiedSecondOpinion.shared.prewarm(primary: transcription.activeModelID) {
                WhisperWarmServer.shared.prewarm()
            }
            // Only record the URL after the writer is open. If
            // startWritingToFile threw, no file was created, so there is
            // nothing to track or leak.
            self.currentAudioFileURL = audioURL
            self.currentWriterSession = session
            // The editor only gets parts early when it will be used at the end.
            WorkAhead.shared.begin(audioURL, cleaning: Qwen4Local.backend == .mac && CleanupLevel.current != .none
                && UserDefaults.standard.object(forKey: "polishEnabled") as? Bool ?? true
                && CursorPaster.polishContext(forBundleID: currentPasteTarget?.bundleId) != .code)
            vlog("[VOICE-RC] \(sessTag(sessionId)) phase=writer-open → \(audioURL.lastPathComponent)")
        } catch {
            // Not fatal — dictation can run without retained audio,
            // we just won't be able to re-transcribe on recovery.
            vlog("[VOICE-RC] \(sessTag(sessionId)) phase=writer-open-FAILED: \(error.localizedDescription)")
        }

        // Start elapsed timer. Invalidate any prior instance first — `levelsTimer`
        // below already does this, but `elapsedTimer` did not, so a stale timer
        // from a teardown path that missed invalidation would leak and keep
        // incrementing elapsedSeconds. Symmetrical cleanup closes that gap.
        elapsedTimer?.invalidate()
        elapsedTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, !self.state.isPaused else { return }
                self.state.elapsedSeconds += 1
            }
        }

        // Update visualizer levels from audio capture at 30fps.
        levelsTimer?.invalidate()
        var quietTicks = 0
        let quietThreshold: Float = 0.01  // perceptual scale
        let quietTicksLimit = 60          // 60 ticks @ 30fps ≈ 2s
        let levelSession = state.recordingSessionID
        var handsFreeQuietSince: TimeInterval?
        state.noInputDetected = false
        state.barLevel = 0
        levelsTimer = Timer.scheduledTimer(withTimeInterval: 1.0/30.0, repeats: true) { [weak self] timer in
            Task { @MainActor in
                guard let self, self.state.isRecording,
                      self.state.recordingSessionID == levelSession else {
                    timer.invalidate()
                    return
                }
                // Write only what changed: @Observable notifies on every assignment, and an unchanged
                // write at 30 Hz re-rendered the whole pill for nothing.
                let levels = self.audioCapture.audioLevels
                if self.state.audioLevels != levels { self.state.audioLevels = levels }
                if self.state.barLevel != self.audioCapture.barLevel { self.state.barLevel = self.audioCapture.barLevel }
                let lvl = self.audioCapture.currentInputLevel
                if self.state.inputLevel != lvl { self.state.inputLevel = lvl }
                if self.state.isLocked && lvl < quietThreshold {
                    let now = ProcessInfo.processInfo.systemUptime
                    let start = handsFreeQuietSince ?? now
                    handsFreeQuietSince = start
                    if now - start >= 120 {
                        self.onHandsFreeSilence?()
                        return
                    }
                } else {
                    handsFreeQuietSince = nil
                }
                if lvl < quietThreshold {
                    quietTicks &+= 1
                    if quietTicks == quietTicksLimit && !self.state.noInputDetected {
                        vlog("[VOICE-RC] no input detected for ~2s — surfacing mic hint")
                        self.state.noInputDetected = true
                    }
                } else {
                    quietTicks = 0
                    if self.state.noInputDetected { self.state.noInputDetected = false }
                }
            }
        }

        // Start microphone capture immediately — no need to wait for transcription.start()
        // because feed() is a no-op (we transcribe from the retained file at stop time).
        // Delaying capture inside an async Task caused the first syllable to be clipped.
        let audioSource = UserDefaults.standard.string(forKey: "audioSource") ?? "microphone"
        vlog("[VOICE-RC] audioSource = \(audioSource)")
        if audioSource != "system" {
            do {
                vlog("[VOICE-RC] AVAudioEngine.start (mic) at \(Date())")
                try audioCapture.startMicrophoneCapture()
                let micStatus = audioCapture.microphoneStatus
                if micStatus.hasPrefix("Preferred microphone unavailable.") {
                    if lastReportedMicFallback != micStatus {
                        // Capture already succeeded, and the pill names the new microphone once by itself
                        // (AudioCaptureService, `flow.lastMicUID`), so this only goes to the log.
                        lastReportedMicFallback = micStatus
                        vlog("[VOICE-RC] \(micStatus)")
                    }
                } else {
                    // Warn again if the preferred mic disconnects later.
                    lastReportedMicFallback = nil
                }
                vlog("[VOICE-RC] AVAudioEngine.start OK")
                // Mic branch only: system-audio capture must never mute its own source.
                dictationAudioDucker.duckForDictation(meetingActive: isMeetingCaptureActive())
                vlog("[VOICE-TIMING] AVAudioEngine.start() done at \(Date())")
            } catch {
                vlog("[VOICE-RC] Microphone capture ERROR: \(error.localizedDescription)")
                NotificationCenter.default.post(
                    name: .voiceError,
                    object: nil,
                    userInfo: ["flowKind": "microphone", "message": "The microphone didn't start, so nothing was recorded. Try again."]
                )
                // Claimed now, so `isRecording` is false before a second tap can lock hands-free onto nothing.
                let claim = claimRecordingSync()
                Task { @MainActor in _ = await self.stopRecording(claiming: claim) }
                return
            }
        }

        // transcription.start() is instant (marks session start) but must precede stop().
        // System audio capture is async so it lives here too.
        vlog("[VOICE-RC] spawning startupTask (async transcription.start)")
        startupTask = Task { @MainActor in
            do {
                try await transcription.start()
                vlog("[VOICE-RC] transcription.start() OK in task")
            } catch {
                vlog("[VOICE-RC] transcription.start FAILED: \(error.localizedDescription)")
                // NO SILENT FAILURE: if the transcription session can't start
                // (model not loaded yet, etc.) the recording can't produce text.
                // Surface it instead of silently tearing down.
                NotificationCenter.default.post(
                    name: .voiceError,
                    object: nil,
                    userInfo: ["message": "Transcription engine not ready — try again in a moment"]
                )
                // stopRecording awaits startupTask; this IS that task, so detach first.
                self.startupTask = nil
                _ = await self.stopRecording()
                return
            }
            guard self.state.isRecording else {
                vlog("[VOICE-RC] startupTask: state.isRecording flipped false during await — aborting")
                _ = await transcription.stop()
                return
            }
            if audioSource == "system" {
                do {
                    try await audioCapture.startSystemAudioCapture()
                } catch {
                    vlog("[VOICE-RC] System audio capture ERROR: \(error.localizedDescription)")
                    // NO SILENT FAILURE: system-audio capture needs Screen
                    // Recording permission; a throw here means nothing will be
                    // captured. Tell the user instead of silently stopping.
                    NotificationCenter.default.post(
                        name: .voiceError,
                        object: nil,
                        userInfo: ["message": "Couldn't capture system audio — check Screen Recording permission"]
                    )
                    self.startupTask = nil
                    _ = await self.stopRecording()
                }
            }
        }
        vlog("[VOICE-RC] startRecording() EXIT at \(Date()) — isRecording=\(state.isRecording) (elapsed \(Int(Date().timeIntervalSince(enterTime) * 1000))ms)")
    }

    // MARK: - Sync claim (fixes the re-press race)

    /// Context captured synchronously when `finishRecording()` calls
    /// `claimRecordingSync()`. Handed to `stopRecording(claiming:)` so the
    /// async finish Task always drains and transcribes the right audio file —
    /// even if the user re-pressed the hotkey before the Task's body ran.
    struct ClaimedRecording {
        let audioURL: URL?
        let sessionId: UUID
        let recordingStartTime: Date?
        let startupTask: Task<Void, Never>?
        /// Audio-derived speech-presence signal captured BEFORE the engine was
        /// torn down (the values are zeroed once capture stops). Used by the
        /// finalize path to suppress Whisper-family hallucinations on silent /
        /// non-speech captures. See SpeechPresenceGate.
        let voicedSeconds: Double
        let quietVoicedSeconds: Double
        let peakRMS: Float
        /// Total captured duration and whether media was playing on the output, both
        /// snapshotted before teardown. Used by the media-leak guard.
        let capturedSeconds: Double
        let mediaPlaying: Bool
        let pasteTarget: CursorPaster.PasteTargetSnapshot?
        let startedTarget: CursorPaster.PasteTargetSnapshot?
        /// Writer ownership for this recording's file. Nil when the file never opened.
        var writerSession: AudioWriterSession? = nil
    }

    /// Synchronously claim the current recording's resources for an upcoming
    /// `stopRecording(claiming:)` call. Stops the audio capture engine,
    /// invalidates timers, clears `isRecording`, and snapshots + clears the
    /// audio URL / session ID so a subsequent `startRecording()` gets a
    /// completely fresh slate.
    ///
    /// Called from `finishRecording()` on the main actor BEFORE the finish
    /// Task is created. This prevents the race where `hotkeyDidActivate`
    /// Path 2 starts a new recording before Task A's body runs, causing Task A
    /// to call `stopRecording()` and mistakenly stop the NEW recording.
    ///
    /// Returns nil when no recording is active (nothing to claim).
    func claimRecordingSync() -> ClaimedRecording? {
        guard state.isRecording else {
            vlog("[VOICE-RC] claimRecordingSync: not recording — nothing to claim")
            return nil
        }
        let tag = sessTag(currentSessionId)
        vlog("[VOICE-RC] \(tag) phase=claim-begin")

        // Stop audio capture synchronously. This is safe to call here because
        // startRecording() already has a `guard !state.isRecording` guard, so
        // a new recording can only start after we flip isRecording below.
        //
        // CONCURRENT-RECORDING NOTE: stopping the engine here frees the
        // shared AVAudioInputNode immediately. A re-press that lands in the
        // next runloop iteration can call startRecording() and spin a fresh
        // engine without waiting for this session's transcribe to complete.
        //
        // LATENCY: this is a SYNCHRONOUS main-actor call at hotkey-release.
        // AVAudioEngine.stop() can briefly block; this log surfaces how much
        // of the release-to-paste budget is spent tearing the engine down. We
        // keep it synchronous on purpose — the race fix depends on the engine
        // being released before the next startRecording() can run.
        // Snapshot the audio-derived speech-presence signal BEFORE we tear the
        // engine down — the finalize path uses it to drop silent/hallucinated
        // captures (see SpeechPresenceGate). Must read before stopCapture().
        let claimedVoiced = audioCapture.voicedDurationSeconds
        let claimedQuietVoiced = audioCapture.quietVoicedDurationSeconds
        let claimedPeakRMS = audioCapture.recordingPeakRMSValue
        let claimedCaptured = audioCapture.capturedDurationSeconds
        let claimedMediaPlaying = DictationAudioDucker.mediaPlayingOnOutput()

        let tStopCapture = CFAbsoluteTimeGetCurrent()
        audioCapture.stopCapture()
        // Dictation ends at release/cancel: give the output back right away.
        dictationAudioDucker.restore()
        let stopCaptureMs = (CFAbsoluteTimeGetCurrent() - tStopCapture) * 1000
        fputs("[LATENCY] claim: AVAudioEngine teardown (sync, on release): \(Int(stopCaptureMs))ms\n", stderr)

        elapsedTimer?.invalidate(); elapsedTimer = nil
        levelsTimer?.invalidate();  levelsTimer = nil

        vlog("[VOICE-RC] claimRecordingSync: isRecording true → false")
        state.isRecording = false
        state.isPaused = false

        // Snapshot + clear so startRecording() gets a fresh URL/UUID.
        let url       = currentAudioFileURL
        let sid       = currentSessionId ?? UUID()
        let startTime = recordingStartTime
        let task      = startupTask
        let session   = currentWriterSession
        let startedTarget = currentPasteTarget
        let pasteTarget = CursorPaster.targetForDelivery(started: currentPasteTarget,
                                                         stopped: CursorPaster().captureTargetSnapshot())
        currentPasteTarget = nil
        currentAudioFileURL = nil
        currentWriterSession = nil
        currentSessionId    = nil
        startupTask         = nil

        vlog("[VOICE-RC] \(sessTag(sid)) phase=claim-done — engine released, transcribe path can run concurrently with next recording")
        return ClaimedRecording(
            audioURL:           url,
            sessionId:          sid,
            recordingStartTime: startTime,
            startupTask:        task,
            voicedSeconds:      claimedVoiced,
            quietVoicedSeconds: claimedQuietVoiced,
            peakRMS:            claimedPeakRMS,
            capturedSeconds:    claimedCaptured,
            mediaPlaying:       claimedMediaPlaying,
            pasteTarget:        pasteTarget,
            startedTarget:      startedTarget,
            writerSession:      session
        )
    }

    func discardUnconfirmedShortcut() {
        guard let claim = claimRecordingSync() else { return }
        stopLivePartials()
        // A stray tap or another shortcut, never a dictation: its file (under a second) goes, as before.
        // The start is left to finish by itself: cancelling it would report a speech engine failure.
        Task { [audioCapture, transcription, state] in
            _ = await claim.startupTask?.value
            if !state.isRecording { _ = await transcription.stop() }
            if let writer = claim.writerSession { audioCapture.stopWritingToFile(writer) }
            let parts = claim.writerSession.map { audioCapture.audioFileParts(for: $0) } ?? claim.audioURL.map { [$0] } ?? []
            for part in parts { try? FileManager.default.removeItem(at: part) }
        }
    }

    /// Keeps the recogniser awake while this recording runs. Not past ten minutes: the pieces heard along the way
    /// (WorkAhead) do that by then.
    private func keepSpeechWarm(counter: UInt64) {
        let began = Date()
        Task { [weak self] in
            while let self, self.currentRecordingSessionId == counter, self.state.isRecording,
                  Date().timeIntervalSince(began) < 600 {
                if !self.state.isPaused {
                    DispatchQueue.global(qos: .userInitiated).async {
                        CohereWarmServer.shared.keepWarm()
                        SpeakerSound.shared.follow()
                    }
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    /// Stop recording and return the final transcript. Awaiting this gives
    /// the streaming engine a chance to flush its right-context tail.
    ///
    /// - Parameter claiming: When non-nil, the caller already synchronously
    ///   claimed the recording via `claimRecordingSync()` — skip the guard /
    ///   sync-stop steps and use the pre-captured context. This prevents the
    ///   race where the hotkey fires a new recording before this Task runs.
    @discardableResult
    func stopRecording(claiming: ClaimedRecording? = nil) async -> [TranscriptSegment] {
        let enterTag = sessTag(claiming?.sessionId ?? currentSessionId)
        vlog("[VOICE-RC] \(enterTag) phase=stop-enter isRecording=\(state.isRecording) claiming=\(claiming != nil)")
        vlog("[VOICE-TIMING] stopRecording entered at \(Date())")

        // Per-stage timing for the [VOICE TIMINGS] greppable summary printed
        // at the end of this method. nil = stage didn't run / didn't land.
        let tStopEntry = Date()
        let audioURL:    URL?
        let writerSession: AudioWriterSession?
        let sessionId:   UUID
        let tCaptureStart: Date
        var tCaptureEnd:    Date? = nil
        var tParakeetDone:  Date? = nil
        let mySessionId = currentRecordingSessionId  // for log parity

        // Audio-derived speech-presence signal for the anti-hallucination gate.
        // Claimed path: use the snapshot taken before teardown. Normal path:
        // read live below, before stopCapture() zeroes nothing but the engine.
        let voicedSeconds: Double
        let quietVoicedSeconds: Double
        let peakRMS: Float
        let capturedSeconds: Double
        let mediaPlaying: Bool

        if let ctx = claiming {
            // === Pre-claimed path ===
            // Audio capture was already stopped synchronously by claimRecordingSync().
            // Just await any in-flight startup task, then fall through to drain+transcribe.
            audioURL      = ctx.audioURL
            writerSession = ctx.writerSession
            sessionId     = ctx.sessionId
            tCaptureStart = ctx.recordingStartTime ?? tStopEntry
            voicedSeconds = ctx.voicedSeconds
            quietVoicedSeconds = ctx.quietVoicedSeconds
            peakRMS       = ctx.peakRMS
            capturedSeconds = ctx.capturedSeconds
            mediaPlaying    = ctx.mediaPlaying

            if let task = ctx.startupTask {
                _ = await task.value
            }
            // Audio is already stopped — skip straight to the file drain.
        } else {
            // === Normal path ===
            guard state.isRecording else {
                vlog("[VOICE-RC] stopRecording() EARLY-EXIT — not recording (returning \(state.currentTranscript.count) cached segments)")
                return state.currentTranscript
            }

            tCaptureStart = recordingStartTime ?? tStopEntry

            // Capture file URL locally — `currentAudioFileURL` may be overwritten
            // by a re-press while we're awaiting transcription. After this point
            // the instance property is cleared so a new startRecording() can
            // safely assign a fresh URL without trampling this in-flight session.
            audioURL  = currentAudioFileURL
            writerSession = currentWriterSession
            sessionId = currentSessionId ?? UUID()
            self.currentAudioFileURL = nil
            self.currentWriterSession = nil
            self.currentSessionId = nil

            startupTask?.cancel()
            // Await the startup task's completion so a stop initiated while the
            // detached startup is still mid-flight doesn't race with our cleanup.
            if let task = startupTask {
                _ = await task.value
            }
            startupTask = nil

            vlog("[VOICE-RC] isRecording: true → false at \(Date())")
            state.isRecording = false
            state.isPaused = false
            elapsedTimer?.invalidate()
            elapsedTimer = nil
            levelsTimer?.invalidate()
            levelsTimer = nil
            // Snapshot the speech-presence signal BEFORE tearing the engine
            // down (see SpeechPresenceGate / claimRecordingSync).
            voicedSeconds = audioCapture.voicedDurationSeconds
            quietVoicedSeconds = audioCapture.quietVoicedDurationSeconds
            peakRMS       = audioCapture.recordingPeakRMSValue
            capturedSeconds = audioCapture.capturedDurationSeconds
            mediaPlaying    = DictationAudioDucker.mediaPlayingOnOutput()
            // Stop the audio engine.
            vlog("[VOICE-RC] AVAudioEngine.stop at \(Date())")
            audioCapture.stopCapture()
            dictationAudioDucker.restore()
        }

        // === Shared drain + transcribe path (both claimed and normal converge here) ===
        // Drain in-flight audio I/O callbacks before closing the file.
        // AVAudioEngine.removeTap (inside stopCapture) is not synchronous
        // with the I/O thread — tap buffers may still land for a short
        // window. Rather than paying a flat 200ms tax on every dictation,
        // poll `audioFileBytesWritten` until it goes quiet for two
        // consecutive samples (or the safety cap fires).
        //
        // LATENCY: in the CLAIMED path (every real dictation), stopCapture()
        // already ran synchronously inside claimRecordingSync() — typically
        // several ms before this Task body executes — so the I/O thread is
        // usually already quiet by the time we get here. We sample bytes
        // ONCE up front and, if the very next sample after one poll interval
        // is unchanged, break immediately (1 interval instead of a fixed 2).
        // Poll interval tightened 15ms → 8ms; the 2-stable-sample guarantee
        // is preserved for the rare case where a buffer is still in flight,
        // so the audio tail is never clipped. Floor drops ~30ms → ~8ms.
        // Ownership (sol/01 finding 1): a claimed session drains and closes only its own writer. If a newer
        // recording has taken the writer, its byte counter is not ours, so we do not poll it.
        let ownsWriter = writerSession.map { audioCapture.isWritingToFile($0) } ?? true
        if ownsWriter {
            let drainStart = CFAbsoluteTimeGetCurrent()
            let pollIntervalNs: UInt64 = 8_000_000    // 8ms (was 15ms)
            let maxWaitNs: UInt64 = 80_000_000        // 80ms safety cap (trailing pad reduced — long tail unnecessary)
            let stableNeeded = 2                      // consecutive stable samples
            let start = DispatchTime.now().uptimeNanoseconds
            var lastBytes: Int64 = audioCapture.audioFileBytesWritten
            var stableCount = 1                       // count the up-front sample
            var iterations = 0
            while DispatchTime.now().uptimeNanoseconds &- start < maxWaitNs {
                try? await Task.sleep(nanoseconds: pollIntervalNs)
                iterations += 1
                // A newer recording took the active writer during the wait. Its byte counter is not ours.
                if let writerSession, !audioCapture.isWritingToFile(writerSession) { break }
                let now = audioCapture.audioFileBytesWritten
                if now == lastBytes {
                    stableCount += 1
                    if stableCount >= stableNeeded { break }
                } else {
                    stableCount = 1                   // reset, keep counting the new baseline
                    lastBytes = now
                }
            }
            let drainMs = (CFAbsoluteTimeGetCurrent() - drainStart) * 1000
            fputs("[LATENCY] Drain (tap-flush wait): \(Int(drainMs))ms (\(iterations) polls, claimed=\(claiming != nil))\n", stderr)
        }
        // Close only this recording's own writer. An unqualified close here used to shut a newer recording's
        // file when it started during this drain. A recording whose file never opened has nothing to close.
        if let writerSession {
            audioCapture.stopWritingToFile(writerSession)
        }
        // Every part of this recording, in order. A write failure mid-recording moved the rest of the
        // speech into `.partN.caf` files, so these are transcribed too.
        let partURLs = writerSession.map { audioCapture.audioFileParts(for: $0) } ?? audioURL.map { [$0] } ?? []
        let parts = partURLs.filter { FileManager.default.fileExists(atPath: $0.path) }
        tCaptureEnd = Date()

        // Reset transcription session state (stop() no longer transcribes).
        _ = await transcription.stop()

        // Capture the session-id-at-entry. If a NEW recording starts before
        // our transcribe completes, this lets us avoid clobbering shared
        // `state.*` fields that belong to the new session. We still RETURN
        // our segments so VoiceApp's pasteChain can paste them in FIFO order
        // — only the mid-flight UI/state mirroring is suppressed.
        let entryCounter = currentRecordingSessionId
        let tag = sessTag(sessionId)
        func isStillActive() -> Bool { currentRecordingSessionId == entryCounter }
        vlog("[VOICE-RC] \(tag) phase=drain-done counter=\(entryCounter)")

        // Transcribe from the retained audio file — macparakeet approach.
        // The file is fully written and closed by stopWritingToFile() above.
        // FluidAudio handles format detection and resampling via the URL API.
        var segments: [TranscriptSegment] = []
        // Byte thresholds are documented on `minimumTranscribableBytes` / `polishSkipCeilingBytes`: 11,520 B of
        // padding per file, a 20,000 B floor (≈132.5 ms of real speech on top of the padding, 312.5 ms total,
        // above FluidAudio's 300 ms minimum), and a 36,000 B ceiling for skipping the LLM polish.
        // Sizes are summed over every part, so a file that was split by a write failure still clears the floor.
        let fileSize = parts.reduce(0) { total, part in
            total + ((try? FileManager.default.attributesOfItem(atPath: part.path)[.size] as? Int) ?? 0)
        }
        if let audioURL = audioURL,
           !parts.isEmpty,
           fileSize > Self.minimumTranscribableBytes {
            // Only mirror to shared state when our session is still active.
            // Concurrent stopRecording() calls would otherwise clobber each
            // other's skipPolishForCurrent (consumed downstream by polish).
            let willSkipPolish = fileSize < Self.polishSkipCeilingBytes
            if isStillActive() {
                state.skipPolishForCurrent = willSkipPolish
            }
            vlog("[VOICE-RC] \(tag) phase=transcribe-begin file=\(audioURL.lastPathComponent) bytes=\(fileSize) skipPolish=\(willSkipPolish) active=\(isStillActive())")
            do {
                let asrStart = Date()
                var fileSegments = try await DictationRecoveryRules.trying(waits: [0.25]) {
                    try await self.transcribeAudioParts(parts)
                }
                var discardedForLowInput = false
                let recognitionConfidence = fileSegments.compactMap(\.confidence).min()
                // Weakest single word in the decode. A mean can look fine while one word collapsed.
                let tokenConfidenceFloor = fileSegments.flatMap { $0.wordConfidences ?? [] }.map(\.confidence).min()
                tParakeetDone = Date()
                let parakeetMs = Int(Date().timeIntervalSince(asrStart) * 1000)

                // ANTI-HALLUCINATION GATE (audio-based, can't be fooled by text). If the capture carried essentially
                // no voiced audio, OR the entire decoded text is a known hallucination phrase on a low-energy clip,
                // drop it to empty so nothing gets pasted. Real short utterances ("yes", "ok") have real speech
                // energy and pass.
                if !fileSegments.isEmpty {
                    let joined = fileSegments.map { $0.text }
                        .joined(separator: " ")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if let reason = SpeechPresenceGate.dropReason(
                        joinedText: joined,
                        voicedSeconds: voicedSeconds,
                        peakRMS: peakRMS,
                        quietVoicedSeconds: quietVoicedSeconds,
                        recognitionConfidence: recognitionConfidence,
                        mediaPlaying: mediaPlaying,
                        capturedSeconds: capturedSeconds,
                        tokenConfidenceFloor: tokenConfidenceFloor
                    ), !(await Self.secondRecognizerKeeps(reason: reason, heard: joined, audio: audioURL,
                                                          capturedSeconds: capturedSeconds, mediaPlaying: mediaPlaying,
                                                          session: sessionId)) {
                        discardedForLowInput = capturedSeconds >= 1 && peakRMS > 0 &&
                            (voicedSeconds < SpeechPresenceGate.minVoicedSeconds || peakRMS < SpeechPresenceGate.minPeakRMS)
                        vlog("[VOICE-VAD] dropped silent/hallucinated capture — \(reason)")
                        RecordingMarks.mark(audioURL, as: .rejected)
                        DictationTrainingLog.append(DictationTrainingRecord(kind: "dropped", id: sessionId.uuidString,
                            recordedAt: Date(), audioPath: audioURL.path, durationSeconds: Int(capturedSeconds),
                            asrRaw: joined, fallbackReason: "vad"))
                        Telemetry.signal("transcribe.dropped", "vad_\(reason)", [
                            "session": String(sessionId.uuidString.prefix(8)),
                            "voiced_s": voicedSeconds
                        ])
                        fileSegments = []
                    }
                }

                // MEDIA-LEAK GUARD. Short, low-speech-share transcripts captured
                // while media plays are probably lyrics or video dialogue. Long
                // dictation is never dropped (see SpeechPresenceGate).
                if !fileSegments.isEmpty {
                    let joinedForMedia = fileSegments.map { $0.text }
                        .joined(separator: " ")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if let reason = SpeechPresenceGate.mediaLeakDropReason(
                        joinedText: joinedForMedia,
                        voicedSeconds: voicedSeconds,
                        capturedSeconds: capturedSeconds,
                        peakRMS: peakRMS,
                        mediaPlaying: mediaPlaying,
                        recognitionConfidence: recognitionConfidence,
                        tokenConfidenceFloor: tokenConfidenceFloor
                    ) {
                        vlog("[VOICE-VAD] dropped media-leak transcript — \(reason)")
                        RecordingMarks.mark(audioURL, as: .rejected)
                        // Keep what was heard: a real sentence said over music must stay recoverable.
                        DictationTrainingLog.append(DictationTrainingRecord(kind: "dropped", id: sessionId.uuidString,
                            recordedAt: Date(), audioPath: audioURL.path, durationSeconds: Int(capturedSeconds),
                            asrRaw: joinedForMedia, fallbackReason: "media_leak"))
                        Telemetry.signal("transcribe.dropped", "media_leak", [
                            "session": String(sessionId.uuidString.prefix(8)),
                            "voiced_s": voicedSeconds,
                            "captured_s": capturedSeconds
                        ])
                        fileSegments = []
                    }
                }

                // Note: NO staleness gate here. If the user re-pressed the
                // hotkey while Parakeet was running, the prior transcript
                // MUST still reach the cursor — abandoning the pipeline here
                // is what caused the "lost dictation" bug. Both pipelines
                // run to completion; paste ordering is serialized upstream
                // (VoiceApp.swift pasteChain).
                _ = mySessionId  // intentionally unused — kept for log/debug parity

                let graniteResult: String? = nil
                let moonshineResult: String? = nil

                vlog("[VOICE] ASR timings — parakeet: \(parakeetMs)ms")
                vlog("[VOICE-RC] \(tag) phase=transcribe-done segments=\(fileSegments.count) active=\(isStillActive())")
                if !fileSegments.isEmpty {
                    // Mirror to shared state only when our session is still
                    // the active one. Stale (superseded) sessions still
                    // return their segments to the caller (paste path), but
                    // do not stomp on the new recording's state fields.
                    if isStillActive() {
                        state.graniteTranscript = graniteResult
                        state.moonshineTranscript = moonshineResult
                    }
                    segments = fileSegments
                    // PERSISTENCE: Audio file stays put. The polish stage
                    // (and any future re-transcribe pass) can re-read it
                    // at the same path; the Meeting row will reference it
                    // via `audioFilePath` below. Make the URL available
                    // to in-flight polish via `lastDictationAudioURL`,
                    // but do NOT arm the deletion task. Only update the
                    // singleton lastDictationAudioURL when we're the
                    // active session — otherwise a slow trailing session
                    // would overwrite the most recent recording's URL.
                    if isStillActive() {
                        lastDictationCleanupTask?.cancel()
                        lastDictationCleanupTask = nil
                        lastDictationAudioURL = audioURL
                    }
                } else {
                    vlog("[VOICE-RC] transcribeFile returned EMPTY result (voiced=\(voicedSeconds)s peakRMS=\(peakRMS) ready=\(transcription.isReady))")
                    // Empty transcript — KEEP audio on disk so the user
                    // can retry / re-process later. No DB row is written
                    // for the empty case, so the file becomes "orphaned"
                    // until the user reprocesses or the size-pruner reaps it.
                    // Name the real cause so the toast is accurate.
                    let notice: (kind: FlowPillNotice.Kind, message: String)
                    if !transcription.isReady {
                        let notReady = FlowPillNotice.speechNotReady(transcription.modelState)
                        notice = (notReady.kind, notReady.message)
                    } else if peakRMS == 0 && capturedSeconds >= 0.3 {
                        notice = (.microphone, "No sound reached Flow from the microphone. Check the input device in Sound settings.")
                    } else if discardedForLowInput {
                        notice = (.microphone, "Your microphone is too quiet. Move closer, raise its input level, or select another microphone in Sound settings.")
                    } else {
                        notice = (.noSpeech, "No speech heard. Try again, a little closer to the mic.")
                    }
                    // A capture with no speech ends quietly, as in the reference: the pill
                    // just returns to rest. Only real faults (model, microphone) are announced.
                    if notice.kind != .noSpeech {
                        NotificationCenter.default.post(
                            name: .voiceError,
                            object: nil,
                            userInfo: ["flowKind": notice.kind.rawValue, "message": notice.message]
                        )
                    }
                }
            } catch where error is CancellationError || Task.isCancelled {
                RecordingMarks.mark(audioURL, as: .cancelled)
                vlog("[VOICE-RC] transcription cancelled; audio kept")
            } catch {
                vlog("[VOICE-RC] transcribeFile FAILED: \(error.localizedDescription)")
                Telemetry.signal("transcribe.failure", "exception", [
                    "session": String(sessionId.uuidString.prefix(8)),
                    "error": error.localizedDescription,
                    "bytes": fileSize
                ])
                // The audio stays on disk and Flow keeps trying by itself. If it is quit first, the launch pass does.
                unfinished.insert(sessionId)
                rescue(sessionId, parts: parts, recordedAt: tCaptureStart)
                let notice: (kind: FlowPillNotice.Kind, message: String)
                if transcription.isReady {
                    notice = (.transcription, "Your recording is saved. Flow is trying the words again.")
                } else {
                    let notReady = FlowPillNotice.speechNotReady(transcription.modelState)
                    notice = (notReady.kind, notReady.message)
                }
                NotificationCenter.default.post(
                    name: .voiceError,
                    object: nil,
                    userInfo: ["flowKind": notice.kind.rawValue, "message": notice.message]
                )
            }
        } else {
            let exists = audioURL.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
            let size = audioURL.flatMap { (try? FileManager.default.attributesOfItem(atPath: $0.path)[.size] as? Int) ?? 0 } ?? 0
            vlog("[VOICE-RC] No audio to transcribe — url=\(audioURL?.lastPathComponent ?? "nil") exists=\(exists) size=\(size)")
            // Too-small clip (sub-300ms). Drop it — there's no meaningful
            // audio to preserve, and these add up fast on accidental taps.
            for part in parts {
                try? FileManager.default.removeItem(at: part)
            }
            // An accidental tap ends quietly; no notice.
        }
        vlog("[VOICE-RC] \(tag) phase=stopRecording-exit segments=\(segments.count) active=\(isStillActive())")
        Telemetry.signal("recording.stop", claiming != nil ? "claimed" : "normal", [
            "session": String(sessionId.uuidString.prefix(8)),
            "segments": segments.count,
            "bytes": fileSize,
            "active": isStillActive()
        ])

        // Replace any partial-derived segments with the engine's final view.
        // Only mirror to shared state when our session is still the active
        // one — otherwise a slow trailing transcribe would overwrite the new
        // recording's in-progress live transcript. The caller (VoiceApp) gets
        // the segments via the return value either way.
        if !segments.isEmpty && isStillActive() {
            state.currentTranscript = segments
        }

        if !segments.isEmpty {
            SpeakerSound.shared.askOnce(busy: { [state] in state.isRecording || state.isTranscribing })
        }

        // Save meeting record + auto-export.
        // Reuse `sessionId` as the Meeting primary key so the on-disk audio
        // at `audio/dictation-<id>.caf` is reachable via Meeting.audioFilePath.
        // Persist audioFilePath only when there's actually a file on disk
        // we expect to keep (segments produced → file is the canonical audio).
        let audioFilePathToSave: String? = {
            guard !segments.isEmpty, let url = audioURL,
                  FileManager.default.fileExists(atPath: url.path) else { return nil }
            return url.path
        }()
        // BUGFIX (double-paste race): persist THIS session's own `segments`,
        // not the shared `state.currentTranscript`. For a superseded session
        // the shared field holds a newer recording's text — saving that under
        // this session's `sessionId` would mislabel the Meeting row.
        // This is the dictation path, so the row is a dictation: PURE lists rows of that
        // kind, and they stay out of Meetings. A capture that produced no words is not
        // saved at all, so accidental taps leave nothing behind.
        if !segments.isEmpty {
            let meeting = Meeting(
                id: sessionId,
                title: generateMeetingTitle(),
                date: tCaptureStart,
                duration: TimeInterval(state.elapsedSeconds),
                segments: segments,
                audioFilePath: audioFilePathToSave,
                kind: .dictation,
                sourceApp: NSWorkspace.shared.frontmostApplication?.bundleIdentifier
            )
            do {
                try storage.saveMeeting(meeting)
            } catch {
                vlog("[VOICE] Storage error: \(error.localizedDescription)")
            }
        }

        // Structured per-stage timing summary (greppable: [VOICE TIMINGS]).
        // merge+polish+paste happen downstream in VoiceApp — they're not
        // reachable from here, so this line covers capture through transcribe.
        func ms(_ a: Date?, _ b: Date?) -> String {
            guard let a, let b else { return "—" }
            return "\(Int(b.timeIntervalSince(a) * 1000))ms"
        }
        let captureMs   = ms(tCaptureStart, tCaptureEnd)
        let parakeetMs2 = ms(tCaptureEnd, tParakeetDone)
        let totalMs     = Int(Date().timeIntervalSince(tCaptureStart) * 1000)
        vlog("[VOICE TIMINGS] capture: \(captureMs) | parakeet: \(parakeetMs2) | TOTAL: \(totalMs)ms")

        // BUGFIX (double-paste race — root cause): return THIS session's own
        // locally-transcribed `segments`, NOT the shared `state.currentTranscript`.
        //
        // The double-paste: with recordings A then B overlapping, A's finish task can pass VoiceApp's session guard
        // (its body started before B's press) and then call stopRecording(claiming: A). A transcribes A's audio into
        // the local `segments`, but if B's stopRecording wrote `state.currentTranscript = segmentsB` first (B is the
        // active session), returning the shared field handed A's finish task B's TEXT.
        //
        // The local `segments` is always exactly this audio file's transcript,
        // immune to any concurrent session's state mutation. Shared-state
        // mirroring above stays gated on isStillActive() for the live UI; the
        // return value is now decoupled from it.
        if !isStillActive() {
            vlog("[VOICE-RACE] stopRecording returning OWN segments for superseded session=\(sessTag(sessionId)) count=\(segments.count) (shared state.currentTranscript belongs to active session — not used)")
        }
        return segments
    }

    /// Pause/resume recording (keeps audio engine running but stops feeding).
    /// App is quitting: give back the output mute if a dictation still holds it.
    func restoreOutputAudio() {
        dictationAudioDucker.restore()
    }

    // MARK: - Fetch & Search

    func fetchAllMeetings() -> [Meeting] {
        (try? storage.fetchAllMeetings()) ?? []
    }

    /// Persist a Meeting created outside of the coordinator (e.g. from MeetingCaptureService).
    func saveMeeting(_ meeting: Meeting) throws {
        try storage.saveMeeting(meeting)
    }

    // MARK: - Private

    /// Transcribes a recording's parts in order and returns one timeline. Each part is decoded on its own,
    /// and its segments are shifted by the length of the parts before it. A part that is unreadable or
    /// too short is skipped and the rest still count. The error is rethrown when no usable segments survived.
    func transcribeAudioParts(_ parts: [URL]) async throws -> [TranscriptSegment] {
        guard let first = parts.first else { return [] }
        if !transcription.isReady {
            guard transcription.admitRetainedCapture() else { throw TranscriptionError.notInitialized }
            try await transcription.prepare()
        }
        if parts.count == 1 { return try await transcription.transcribeFile(url: first) }
        var merged: [TranscriptSegment] = []
        var offset: TimeInterval = 0
        var lastError: Error?
        for part in parts {
            let partOffset = offset
            offset += Self.audioDurationSeconds(of: part)
            do {
                var segments = try await transcription.transcribeFile(url: part)
                for index in segments.indices {
                    segments[index].startTime += partOffset
                    segments[index].endTime += partOffset
                }
                merged.append(contentsOf: segments)
            } catch {
                lastError = error
                vlog("[VOICE-RC] part \(part.lastPathComponent) did not transcribe: \(error.localizedDescription) — keeping the other parts")
            }
        }
        if merged.isEmpty, let lastError { throw lastError }
        return merged
    }

    /// Length of a 16 kHz capture file in seconds, read from its header. Zero when it cannot be opened.
    static func audioDurationSeconds(of url: URL) -> TimeInterval {
        guard let file = try? AVAudioFile(forReading: url) else { return 0 }
        let rate = file.processingFormat.sampleRate
        guard rate > 0 else { return 0 }
        return Double(file.length) / rate
    }

    /// Build the on-disk URL for the dictation-side retained audio.
    /// Lives next to meeting audio so the recovery scanner finds it.
    private func makeDictationAudioURL(id: UUID) -> URL {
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
        let dir = appSupport.appendingPathComponent("Voice/audio", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("dictation-\(id.uuidString).caf")
    }

    // NOTE: deferred-cleanup helper removed. Audio is now persistent —
    // a successful dictation keeps its file at the path stored on the
    // Meeting row. The size-based pruner (`StorageService.pruneAudioBySize`)
    // handles long-term disk pressure on app launch.

    /// Auto-generate a meeting title from the first 5 content words of the transcript.
    private func generateMeetingTitle() -> String {
        if let firstSegment = state.currentTranscript.first {
            let contentWords = stripFillerPrefix(firstSegment.text)
            let words = contentWords.split(separator: " ").prefix(5)
            if !words.isEmpty {
                return words.joined(separator: " ") + "..."
            }
        }

        let formatter = DateFormatter()
        formatter.dateFormat = "MMM d, h:mm a"
        return "Meeting \(formatter.string(from: recordingStartTime ?? Date()))"
    }

    /// Strip leading filler words from a transcript string, returning the
    /// remaining text with those words removed. Case-insensitive. Multi-word
    /// fillers ("you know", "i mean") are matched before single-word ones.
    private func stripFillerPrefix(_ text: String) -> String {
        // Ordered longest-first so multi-word phrases match before their subwords.
        let fillers: [String] = [
            "you know", "i mean", "you know what",
            "um", "uh", "uh so", "um so",
            "so", "like", "basically", "actually",
            "okay", "ok", "right", "well", "anyway",
            "i", "and",
        ]

        var remaining = text.trimmingCharacters(in: .whitespaces)
        var changed = true
        while changed {
            changed = false
            for filler in fillers {
                let lower = remaining.lowercased()
                let prefix = filler + " "
                if lower.hasPrefix(prefix) {
                    remaining = String(remaining.dropFirst(prefix.count))
                        .trimmingCharacters(in: .whitespaces)
                    changed = true
                    break
                }
            }
        }
        return remaining.isEmpty ? text : remaining
    }

    // MARK: - Crash Recovery

    /// Scan the audio directory for `dictation-<uuid>.caf` files whose UUID
    /// has NO matching Meeting row in the database — these are recordings
    /// that crashed during transcription. Re-transcribe them in the
    /// background and save as Meeting rows so the user doesn't lose their
    /// audio. Skips itself while a recording is active so it can't steal
    /// model time from the live path; re-checks every 2s.
    private func recoverOrphanRecordings() async {
        isRecoveringAudio = true
        defer { isRecoveringAudio = false }
        // Defer until any in-flight recording finishes.
        while state.isRecording || state.isTranscribing {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if Task.isCancelled { return }
        }

        // Build the set of audio file paths referenced by existing meetings.
        guard let meetings = try? storage.fetchAllMeetings() else {
            vlog("[VOICE-RC] history unavailable, leaving all audio untouched")
            return
        }
        await recoverWordlessEntries(meetings)
        let referencedPaths = Set(meetings.compactMap { $0.audioFilePath })
        let referencedNames = Set(referencedPaths.map { URL(fileURLWithPath: $0).lastPathComponent.lowercased() })
        let audioDir = storage.audioDirectoryURL
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: audioDir,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: .skipsHiddenFiles
        ) else {
            return
        }

        // Pre-filter bounds (Fix 1):
        //   minSize: 9 KB  ≈ ~280ms @ 16kHz 16-bit mono — below Parakeet's
        //   ~300ms minimum; transcribeFile would throw `invalidAudioData`.
        //   maxSize: 512 MB, over two hours of 32-bit 16 kHz audio. It was 50 MB,
        //   which left any dictation past 13.6 minutes unrecovered.
        let minSize = 9 * 1024
        let maxSize = 512 * 1024 * 1024
        // Quarantine root + age threshold for Fix 2.
        let quarantineRoot = audioDir.appendingPathComponent("quarantine", isDirectory: true)
        let staleThreshold: TimeInterval = 7 * 24 * 60 * 60 // 7 days
        let now = Date()

        // Orphan = file on disk, named `dictation-<uuid>.caf`, not referenced
        // by any Meeting row. We deliberately filter on the `dictation-`
        // prefix so we don't accidentally try to re-transcribe meeting
        // recordings whose row was deleted intentionally.
        struct OrphanCandidate {
            let url: URL          // the primary file
            let parts: [URL]      // primary first, then its `.partN` files in order
            let mtime: Date
            let size: Int         // summed over every part
        }
        // Write-failure parts (`dictation-<uuid>.partN.caf`) belong to their primary file. Gather them by
        // primary name so they are recovered with it. Skipping them lost everything after the failure.
        var partsByPrimary: [String: [(index: Int, url: URL)]] = [:]
        for url in entries {
            guard url.lastPathComponent.hasPrefix("dictation-"), url.pathExtension.lowercased() == "caf" else { continue }
            let pieces = url.deletingPathExtension().lastPathComponent.split(separator: ".", maxSplits: 1).map(String.init)
            guard pieces.count == 2, pieces[1].hasPrefix("part"), let index = Int(pieces[1].dropFirst(4)) else { continue }
            partsByPrimary[(pieces[0] + ".caf").lowercased(), default: []].append((index: index, url: url))
        }
        var candidates: [OrphanCandidate] = []
        var skippedSize = 0
        var skippedTooBig = 0
        for url in entries {
            let name = url.lastPathComponent
            // Compare by file name: the stored path and the listed path can differ only in
            // letter case ("Voice" / "VOICE"), which made every saved dictation look orphaned
            // and get transcribed a second time at each launch.
            guard name.hasPrefix("dictation-"),
                  url.pathExtension.lowercased() == "caf",
                  !referencedNames.contains(name.lowercased()) else { continue }
            // Part files (`dictation-<uuid>.partN.caf`) are reached through their primary file.
            if url.deletingPathExtension().lastPathComponent.contains(".") { continue }
            let siblings = (partsByPrimary[name.lowercased()] ?? []).sorted { $0.index < $1.index }.map(\.url)
            let parts = [url] + siblings
            var size = 0
            var mtime = Date.distantPast
            for part in parts {
                let attrs = try? FileManager.default.attributesOfItem(atPath: part.path)
                size += (attrs?[.size] as? Int) ?? 0
                mtime = max(mtime, (attrs?[.modificationDate] as? Date) ?? .distantPast)
            }
            // Fix 1: pre-filter by size.
            if size < minSize { skippedSize += 1; continue }
            if size > maxSize { skippedTooBig += 1; continue }
            candidates.append(OrphanCandidate(url: url, parts: parts, mtime: mtime, size: size))
        }

        // Fix 2: sort newest-first, cap at 20. Anything older than 7 days
        // goes to quarantine/<YYYY-MM-DD>/ instead of being re-processed.
        candidates.sort { $0.mtime > $1.mtime }
        let recoveryCap = 20
        let dateFormatter = DateFormatter()
        dateFormatter.dateFormat = "yyyy-MM-dd"
        var quarantinedStale = 0
        var quarantinedOverflow = 0
        var orphans: [OrphanCandidate] = []
        for candidate in candidates {
            let age = now.timeIntervalSince(candidate.mtime)
            if age > staleThreshold {
                let dayDir = quarantineRoot.appendingPathComponent(dateFormatter.string(from: candidate.mtime), isDirectory: true)
                if candidate.parts.map({ moveToQuarantine($0, dest: dayDir) }).allSatisfy({ $0 }) {
                    quarantinedStale += 1
                }
                continue
            }
            // Flow heard this one and threw it out as noise. It is not a crash, so it does not come back.
            if RecordingMarks.has(candidate.url, .rejected) { continue }
            if orphans.count >= recoveryCap {
                let dayDir = quarantineRoot.appendingPathComponent(dateFormatter.string(from: candidate.mtime), isDirectory: true)
                if candidate.parts.map({ moveToQuarantine($0, dest: dayDir) }).allSatisfy({ $0 }) {
                    quarantinedOverflow += 1
                }
                continue
            }
            orphans.append(candidate)
        }

        if skippedSize + skippedTooBig + quarantinedStale + quarantinedOverflow > 0 {
            vlog("[VOICE-RC] orphan recovery: pre-filter skipped=\(skippedSize) too-small, \(skippedTooBig) too-big; quarantined=\(quarantinedStale) stale, \(quarantinedOverflow) overflow")
        }

        guard !orphans.isEmpty else {
            vlog("[VOICE-RC] orphan recovery: none found")
            return
        }
        vlog("[VOICE-RC] orphan recovery: found \(orphans.count) crashed recording(s) — transcribing")

        var clipboardVersion: Int? = NSPasteboard.general.changeCount
        for orphan in orphans {
            let url = orphan.url
            // Defer per-file when the user starts using the app.
            while state.isRecording || state.isTranscribing {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                if Task.isCancelled { return }
            }
            if Task.isCancelled { return }

            // Parse UUID out of the filename so the recovered Meeting reuses
            // the original session ID (keeps the audio file's name-to-id
            // contract intact).
            let stem = url.deletingPathExtension().lastPathComponent
            let uuidString = String(stem.dropFirst("dictation-".count))
            let recoveredId = UUID(uuidString: uuidString) ?? UUID()

            do {
                let segments = try await transcribeAudioParts(orphan.parts)
                guard !segments.isEmpty else {
                    // Fix 3: an empty transcript means this file is silence /
                    // unintelligible. Move it (and its parts) to quarantine/empty/ so it
                    // doesn't haunt future launches.
                    let emptyDir = storage.audioDirectoryURL
                        .appendingPathComponent("quarantine", isDirectory: true)
                        .appendingPathComponent("empty", isDirectory: true)
                    if orphan.parts.map({ moveToQuarantine($0, dest: emptyDir) }).allSatisfy({ $0 }) {
                        vlog("[VOICE-RC] orphan recovery: \(url.lastPathComponent) → empty transcript, moved to quarantine/empty/")
                    } else {
                        vlog("[VOICE-RC] orphan recovery: \(url.lastPathComponent) → empty transcript, quarantine move FAILED")
                    }
                    continue
                }
                let modDate = orphan.mtime
                let rawFirst = segments.first?.text ?? ""
                let firstWords = stripFillerPrefix(rawFirst).split(separator: " ").prefix(5).joined(separator: " ")
                let title = firstWords.isEmpty ? "Recovered dictation" : firstWords + "…"
                let meeting = Meeting(
                    id: recoveredId,
                    title: title,
                    date: modDate,
                    duration: segments.last?.endTime ?? 0,
                    segments: segments,
                    audioFilePath: url.path,
                    kind: .dictation
                )
                guard try storage.insertRecoveredRecording(meeting) else { continue }
                vlog("[VOICE-RC] orphan recovery: saved \(url.lastPathComponent) (\(segments.count) segments)")
                let words = segments.map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
                if !words.isEmpty {
                    RecentDictations.add(raw: words, polished: words, durationSeconds: Int(meeting.duration), audioFilePath: url.path)
                    Telemetry.signal("recording.recovered", "orphan", ["words": words.split(separator: " ").count, "seconds": Int(meeting.duration)])
                    // Newest first. Never overwrite a newer copy or a prior recovery.
                    if Date().timeIntervalSince(modDate) < 30 * 60, !RecordingMarks.has(url, .cancelled),
                       let version = clipboardVersion, NSPasteboard.general.changeCount == version,
                       !state.isRecording, !state.isTranscribing {
                        clipboardVersion = nil
                        NSPasteboard.general.clearContents()
                        guard NSPasteboard.general.setString(words, forType: .string) else { continue }
                        let note = UNMutableNotificationContent()
                        note.title = "Dictation recovered"
                        note.body = "What you said before it stopped is on the clipboard. Paste it."
                        try? await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "recovered-" + recoveredId.uuidString, content: note, trigger: nil))
                    }
                }
            } catch {
                vlog("[VOICE-RC] orphan recovery: \(url.lastPathComponent) FAILED: \(error.localizedDescription) — leaving on disk")
            }
        }
        vlog("[VOICE-RC] orphan recovery: pass complete")
    }

    /// Recordings whose words could not be read yet. `VoiceApp` asks, so it never calls one of these silence.
    private(set) var unfinished: Set<UUID> = []

    private func rescue(_ id: UUID, parts: [URL], recordedAt: Date) {
        Task { @MainActor [weak self] in
            for wait in [5.0, 30, 120] {
                try? await Task.sleep(for: .seconds(wait))
                guard let self else { return }
                while self.state.isRecording || self.state.isTranscribing { try? await Task.sleep(for: .seconds(2)) }
                let clipboard = NSPasteboard.general.changeCount
                let words: String
                switch await self.recoverWords(id, parts: parts, recordedAt: recordedAt) {
                case .words(let found): words = found
                case .alreadyFilled: self.unfinished.remove(id); return
                case .failed: continue
                }
                self.unfinished.remove(id)
                Telemetry.signal("recording.recovered", "retry", ["words": words.split(separator: " ").count])
                await self.offerRecovered(words, id: id, clipboardVersion: clipboard)
                return
            }
        }
    }

    private enum Rescue { case words(String), alreadyFilled, failed }

    /// The words of a saved recording, put in its own history entry. `failed` when it still cannot be read or is
    /// silent, `alreadyFilled` when the entry has words by now: those always win.
    private func recoverWords(_ id: UUID, parts: [URL], recordedAt: Date) async -> Rescue {
        guard let first = parts.first else { return .failed }
        // Drawings give the dictation an entry of its own before the words are known. Fill that one in.
        if parts.count == 1, let entry = try? storage.fetchMeeting(id: id) {
            guard DictationRecoveryRules.isWordless(entry) else { return .alreadyFilled }
            switch await DictationRetryService.retry(id: id, storage: storage, transcription: transcription,
                                                     formatter: TextFormatter(), onlyIfWordless: true) {
            case .success(let words):
                RecentDictations.add(raw: words, polished: words, audioFilePath: first.path)
                return .words(words)
            case .failure(.alreadyFilled), .failure(.notFound): return .alreadyFilled
            case .failure: return .failed
            }
        }
        await CohereWarmServer.shared.loadedForSavedAudio()
        guard let segments = try? await transcribeAudioParts(parts), !segments.isEmpty else { return .failed }
        let words = segments.map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else { return .failed }
        let opening = stripFillerPrefix(words).split(separator: " ").prefix(5).joined(separator: " ")
        let meeting = Meeting(id: id, title: opening.isEmpty ? "Recovered dictation" : opening + "…", date: recordedAt,
                              duration: segments.last?.endTime ?? 0, segments: segments, audioFilePath: first.path,
                              kind: .dictation)
        guard (try? storage.insertRecoveredRecording(meeting)) == true else { return .failed }
        RecentDictations.add(raw: words, polished: words, durationSeconds: Int(meeting.duration), audioFilePath: first.path)
        return .words(words)
    }

    private func offerRecovered(_ words: String, id: UUID, clipboardVersion: Int) async {
        guard NSPasteboard.general.changeCount == clipboardVersion, !state.isRecording, !state.isTranscribing else { return }
        NSPasteboard.general.clearContents()
        guard NSPasteboard.general.setString(words, forType: .string) else { return }
        let note = UNMutableNotificationContent()
        note.title = "Dictation recovered"
        note.body = "What you said is on the clipboard. Paste it."
        try? await UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: "recovered-" + id.uuidString, content: note, trigger: nil))
    }

    /// Entries with drawings but no words, from the last week: read their sound again. One try per app build is
    /// enough for a silent one, so it is not decoded at every launch.
    private func recoverWordlessEntries(_ meetings: [Meeting]) async {
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        let key = "wordlessEntriesTried"
        var tried = UserDefaults.standard.dictionary(forKey: key) as? [String: String] ?? [:]
        let waiting = meetings.filter {
            DictationRecoveryRules.needsWords($0, now: Date(), audioFileExists: $0.audioFilePath.map(FileManager.default.fileExists) ?? false)
                && tried[$0.id.uuidString] != build
        }.prefix(20)
        for entry in waiting {
            while state.isRecording || state.isTranscribing { try? await Task.sleep(for: .seconds(2)) }
            guard !Task.isCancelled, let path = entry.audioFilePath else { return }
            tried[entry.id.uuidString] = build
            switch await recoverWords(entry.id, parts: [URL(fileURLWithPath: path)], recordedAt: entry.date) {
            case .words(let words):
                Telemetry.signal("recording.recovered", "wordless", ["words": words.split(separator: " ").count])
            case .alreadyFilled: Telemetry.signal("recording.recovered", "wordless_already_filled", [:])
            case .failed: Telemetry.signal("recording.recovered", "wordless_empty", ["words": 0])
            }
        }
        UserDefaults.standard.set(tried, forKey: key)
    }

    /// Move `url` into `dest`, creating `dest` if needed. On filename
    /// collision, appends a numeric suffix. Returns true on success.
    /// Used by orphan recovery to retire stale / empty / overflow files
    /// without deleting them — they remain recoverable from disk.
    private func moveToQuarantine(_ url: URL, dest: URL) -> Bool {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: dest, withIntermediateDirectories: true)
        } catch {
            vlog("[VOICE-RC] quarantine: mkdir failed for \(dest.path): \(error.localizedDescription)")
            return false
        }
        var target = dest.appendingPathComponent(url.lastPathComponent)
        var n = 1
        let stem = url.deletingPathExtension().lastPathComponent
        let ext = url.pathExtension
        while fm.fileExists(atPath: target.path) {
            let candidateName = ext.isEmpty ? "\(stem)-\(n)" : "\(stem)-\(n).\(ext)"
            target = dest.appendingPathComponent(candidateName)
            n += 1
            if n > 1000 { return false }
        }
        do {
            try fm.moveItem(at: url, to: target)
            return true
        } catch {
            vlog("[VOICE-RC] quarantine: move \(url.lastPathComponent) → \(target.path) failed: \(error.localizedDescription)")
            return false
        }
    }

    // MARK: - Live Partials (lock mode only)

    /// Start the sliding-window ASR manager for live preview during lock mode.
    /// Reuses already-loaded AsrModels from TranscriptionService — zero extra download.
    /// Audio is delivered via AudioCaptureService's onPCMBuffer secondary callback.
    func startLivePartials() {
        // Idempotent: if a previous sliding-window manager is still alive
        // (e.g. rapid lock-toggle re-entry), tear it down first. Without
        // this the prior manager remains subscribed to PCM buffers via a
        // stale closure capture and leaks until process exit.
        if slidingWindowManager != nil || livePartialsTask != nil {
            stopLivePartials()
        }

        // Clear any stale text from a prior session.
        state.livePartialText = ""
        state.livePartialIsVolatile = true

        // The recogniser that writes the text also says it live: the same words, sooner, and no second model in memory.
        if CohereWarmServer.enabled, CohereWarmServer.nativeInstalled, let url = currentAudioFileURL {
            livePartialsTask = LiveWords.follow(url) { [weak self] text in
                guard let self, self.state.isRecording, self.state.isLocked, self.currentAudioFileURL == url else { return }
                let changed = text != self.state.livePartialText
                if changed { self.state.livePartialText = text }
                self.postLivePreview(true, changed: changed)
                if changed { self.checkStopWord(in: text) }
            }
            vlog("[VOICE-LP] Live words started")
            return
        }

        guard let models = transcription.asrModels else {
            guard transcription.admitRetainedCapture(), let sessionID = currentSessionId else { return }
            livePartialsTask = Task { @MainActor [weak self] in
                guard let self else { return }
                do { try await self.transcription.prepare() } catch { return }
                guard !Task.isCancelled, self.currentSessionId == sessionID,
                      self.state.isRecording, self.state.isLocked else { return }
                self.livePartialsTask = nil
                self.startLivePartials()
            }
            return
        }

        let manager = SlidingWindowAsrManager(config: .streaming)
        slidingWindowManager = manager

        // Subscribe to transcription updates.
        livePartialsTask = Task { [weak self] in
            guard let self else { return }

            // Load models on the actor — uses shared AsrModels (no download).
            do {
                try await manager.loadModels(models)
                // Vocabulary biasing — wire merged starter+user dictionary
                // into CTC rescoring on the streaming path so live partials
                // surface correctly-spelled tech terms (ChatGPT, GitHub,
                // Anthropic, …) instead of phonetic mis-decodes. Requires
                // a separate CTC model (~110MB) that downloads on first use.
                // Failures here are non-fatal (path still works without it).
                do {
                    let ctcModels = try await CtcModels.downloadAndLoad()
                    try await manager.configureVocabularyBoosting(
                        vocabulary: CombinedDictionary.vocabularyContext(),
                        ctcModels: ctcModels
                    )
                    vlog("[VOICE-LP] vocabulary boosting configured (\(CombinedDictionary.terms().count) terms, \(ProperNounVocabulary.customTerms().count) user-learned with strong boost)")
                } catch {
                    vlog("[VOICE-LP] vocabulary boosting unavailable: \(error.localizedDescription)")
                }
                try await manager.startStreaming(source: .microphone)
            } catch {
                vlog("[VOICE-LP] Failed to start sliding window: \(error.localizedDescription)")
                return
            }

            // On each update, read the manager's authoritative confirmed + volatile
            // transcripts directly. This avoids double-counting from manual
            // accumulation — the manager handles the confirmed/volatile boundary.
            for await update in await manager.transcriptionUpdates {
                if Task.isCancelled { break }
                let confirmed = await manager.confirmedTranscript
                let volatile = await manager.volatileTranscript
                let isConfirmed = update.isConfirmed
                await MainActor.run {
                    var parts: [String] = []
                    if !confirmed.isEmpty { parts.append(confirmed) }
                    if !volatile.isEmpty && volatile != confirmed { parts.append(volatile) }
                    self.state.livePartialText = parts.joined(separator: " ")
                    self.state.livePartialIsVolatile = !update.isConfirmed
                    self.postLivePreview(update.isConfirmed)

                    // Stop-word detection. Check the COMBINED tail
                    // (confirmed + volatile), NOT just confirmed. The stop word
                    // is the LAST thing said, and in streaming ASR that final
                    // word lingers in `volatile` — there's no later audio to
                    // push it into `confirmed` — so checking only `confirmed`
                    // almost never sees the trailing stop word. THIS is why
                    // "finito" never fired. The trailing-edge + word-boundary
                    // fuzzy match inside checkStopWord still guards against
                    // mid-utterance mentions, and the 1.5s debounce guards
                    // against double-fires from volatile churn.
                    _ = isConfirmed
                    self.checkStopWord(in: self.state.livePartialText)
                }
            }
        }

        // Wire PCM buffers from the capture service into the sliding window.
        audioCapture.onPCMBuffer = { [weak manager] pcmBuffer in
            guard let manager else { return }
            Task { await manager.streamAudio(pcmBuffer) }
        }

        vlog("[VOICE-LP] Live partials started")
    }

    /// Runs the same no-model rules chain the final text gets (`finalize`), throttled to ~2 posts a second and only
    /// on change. Confirmed updates post at once; volatile-only churn waits for the throttle, so the preview grows
    /// steadily instead of flickering. The model polish still runs once, at the end, exactly as before. Main actor
    /// (called inside the partials' MainActor.run).
    @MainActor
    private func postLivePreview(_ confirmed: Bool, changed: Bool = true) {
        guard PillLivePolishSignal.flagEnabled else { return }
        let raw = state.livePartialText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard raw.count >= 3 else { return }
        let now = Date()
        guard confirmed || now.timeIntervalSince(livePreviewPostedAt) >= 0.6 else { return }
        // The same words again need no rules, but they do settle a correction.
        if changed || livePreviewHeard.isEmpty {
            let end = LiveWords.end(of: raw, from: &livePreviewFrom)
            livePreviewHeard = LiveWords.shown(DictationTextPreparation.finalize(polished: end, formatted: end))
        }
        let cleaned = LiveWords.shown(livePreviewSteady.take(livePreviewHeard))
        guard cleaned != livePreviewPostedText else { return }
        livePreviewPostedText = cleaned
        livePreviewPostedAt = now
        PillLivePolishSignal.post(text: cleaned)
    }

    /// Stop the sliding-window live preview and clear partial text.
    func stopLivePartials() {
        audioCapture.onPCMBuffer = nil

        livePartialsTask?.cancel()
        livePartialsTask = nil

        if let manager = slidingWindowManager {
            Task { await manager.cancel() }
            slidingWindowManager = nil
        }

        state.livePartialText = ""
        state.livePartialIsVolatile = true
        livePreviewPostedText = ""
        livePreviewFrom = 0
        livePreviewHeard = ""
        livePreviewSteady = LiveSteady()
        lastStopWordFireAt = nil

        vlog("[VOICE-LP] Live partials stopped")
    }

    // MARK: - Stop word

    /// Evaluate the confirmed live transcript for the trailing stop word and
    /// fire `onStopWordDetected` once (debounced). Gated to hands-free
    /// (locked) recordings — PTT stops on key release and needs no stop word.
    @MainActor
    private func checkStopWord(in confirmed: String) {
        guard state.isLocked, state.isRecording else { return }
        let enabled = UserDefaults.standard.object(forKey: "voice.stopWordEnabled") as? Bool ?? true
        guard enabled else { return }
        let stopWord = (UserDefaults.standard.string(forKey: "voice.stopWord") ?? "halt")
            .lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !stopWord.isEmpty, Self.endsWithStopWord(confirmed, stopWord: stopWord) else { return }
        if let last = lastStopWordFireAt, Date().timeIntervalSince(last) < 1.5 { return }
        lastStopWordFireAt = Date()
        vlog("[VOICE-STOPWORD] trailing stop word \"\(stopWord)\" detected — committing recording")
        // Only this session's end is a voice stop. Push-to-talk never sets it, so its text is never stripped.
        lastVoiceStopSession = state.recordingSessionID
        onStopWordDetected?()
    }

    /// True if `text`, ignoring trailing whitespace/punctuation, ends with
    /// `stopWord` as a whole word (the char before it is a boundary). Uses
    /// fuzzy matching on the trailing token(s) so ASR spelling variation of
    /// the stop word ("Finito", "finita", "fin neato", ...) still triggers.
    static func endsWithStopWord(_ text: String, stopWord: String) -> Bool {
        return matchTrailingStopWord(in: text, stopWord: stopWord) != nil
    }

    /// Characters trimmed from the end of a transcript before stop-word
    /// evaluation (whitespace + common trailing punctuation).
    private static let stopWordTrimSet = CharacterSet(charactersIn: " \t\n.,!?;:\"'")

    /// Curated accepted variants for the DEFAULT stop word "finito". Only used
    /// when the configured stop word is exactly "finito"; custom stop words
    /// rely on Levenshtein/normalization alone.
    private static let finitoVariants: Set<String> = [
        "finito", "finita", "finido", "fineto", "feenito",
        "finneato", "feeneato", "finhito", "vinito",
    ]

    /// Lowercase + strip every non-letter character (spaces, punctuation,
    /// digits) so "Fin neato!" → "finneato".
    private static func normalizeToken(_ s: String) -> String {
        s.lowercased().unicodeScalars.filter { CharacterSet.letters.contains($0) }
            .map(Character.init).reduce(into: "") { $0.append($1) }
    }

    /// True if a normalized ASR candidate should be accepted as `stopWord`.
    private static func fuzzyTokenMatches(_ candidate: String, stopWord: String) -> Bool {
        guard !candidate.isEmpty else { return false }
        let target = normalizeToken(stopWord)
        guard !target.isEmpty else { return false }
        if candidate == target { return true }
        // Curated variant set only applies to the default stop word.
        if stopWord == "finito",
           finitoVariants.contains(candidate) || finitoVariants.contains(normalizeToken(candidate)) {
            return true
        }
        // Length-scaled tolerance. Short words (5 letters or fewer) must match exactly:
        // one edit let real words through ("salt" for "halt", "ihalt" for "halt").
        // Longer phrases (normalized, e.g. "overandout") allow 2 or 3 edits.
        let tolerance = target.count <= 5 ? 0 : (target.count <= 11 ? 2 : 3)
        return levenshtein(candidate, target) <= tolerance
    }

    /// Locate the trailing stop-word span (in `text`'s own indices) when the text ends with a fuzzy-matched stop
    /// word/PHRASE at a word boundary. The matched window is normalized (spaces/punctuation stripped) and compared to
    /// the stop phrase with length-scaled fuzzy tolerance. Returns the range covering the matched word(s), or nil
    /// when there's no trailing match.
    private static func matchTrailingStopWord(in text: String, stopWord: String) -> Range<String.Index>? {
        let stop = stopWord.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !stop.isEmpty else { return nil }

        // Trim trailing whitespace/punctuation, tracking where the meaningful
        // text ends in the original string.
        var end = text.endIndex
        while end > text.startIndex {
            let prev = text.index(before: end)
            if String(text[prev]).rangeOfCharacter(from: stopWordTrimSet) != nil {
                end = prev
            } else { break }
        }
        guard end > text.startIndex else { return nil }

        func boundaryBefore(_ idx: String.Index) -> Bool {
            if idx == text.startIndex { return true }
            let before = text[text.index(before: idx)]
            return !before.isLetter && !before.isNumber
        }

        // Walk back exactly `count` word tokens from `end`. Returns the start
        // index of that window, or nil if the text has fewer than `count`
        // word tokens before `end`.
        func windowStart(tokenCount count: Int) -> String.Index? {
            var idx = end
            var tokens = 0
            while tokens < count {
                // Skip trailing separators (whitespace/punctuation).
                while idx > text.startIndex {
                    let prev = text.index(before: idx)
                    if text[prev].isLetter || text[prev].isNumber { break }
                    idx = prev
                }
                if idx == text.startIndex { return nil } // not enough tokens
                // Consume one whole word token.
                while idx > text.startIndex {
                    let prev = text.index(before: idx)
                    if text[prev].isLetter || text[prev].isNumber { idx = prev } else { break }
                }
                tokens += 1
            }
            return idx
        }

        let stopTokenCount = stop.split(separator: " ").count
        // Try the exact window first, then ±1 (ASR may merge "over and" or
        // split a word). Dedup + descending so the longest plausible match wins.
        let windows = Array(Set([stopTokenCount, stopTokenCount + 1, max(1, stopTokenCount - 1)]))
            .sorted(by: >)
        for w in windows {
            guard let start = windowStart(tokenCount: w), start < end, boundaryBefore(start) else { continue }
            let cand = normalizeToken(String(text[start..<end]))
            if fuzzyTokenMatches(cand, stopWord: stop) {
                return start..<end
            }
        }
        return nil
    }

    /// Session whose recording was ended by the spoken stop word. Read when that session is finished.
    /// Stop-word stripping runs only for that session.
    var lastVoiceStopSession: UUID?

    /// Remove a trailing stop-word command token (and any dangling
    /// punctuation/whitespace before it) from a FINAL transcript. Trailing
    /// only — a legitimately-dictated earlier mention is preserved. Removes
    /// whatever trailing token(s) matched, even ASR variants. Returns the
    /// text unchanged when the stop word is disabled or absent at the end.
    static func strippingTrailingStopWord(from text: String) -> String {
        let enabled = UserDefaults.standard.object(forKey: "voice.stopWordEnabled") as? Bool ?? true
        guard enabled else { return text }
        let stopWord = (UserDefaults.standard.string(forKey: "voice.stopWord") ?? "halt")
            .lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !stopWord.isEmpty else { return text }
        // Strip ALL trailing stop-word tokens, not just one. A clearly-spoken
        // "finito" is frequently transcribed doubled ("finito finito") or with
        // trailing punctuation/whitespace between repeats; we want NONE of them
        // left in the pasted message. Capped to avoid a pathological loop.
        var result = text
        var iterations = 0
        while iterations < 8, let range = matchTrailingStopWord(in: result, stopWord: stopWord) {
            result = String(result[..<range.lowerBound])
                .trimmingCharacters(in: CharacterSet(charactersIn: " \t\n.,!?;:"))
            iterations += 1
            if result.isEmpty { break }
        }
        return result
    }

    /// Iterative Levenshtein edit distance (rolling two-row DP).
    private static func levenshtein(_ a: String, _ b: String) -> Int {
        let s = Array(a)
        let t = Array(b)
        if s.isEmpty { return t.count }
        if t.isEmpty { return s.count }
        var prev = Array(0...t.count)
        var curr = Array(repeating: 0, count: t.count + 1)
        for i in 1...s.count {
            curr[0] = i
            for j in 1...t.count {
                let cost = s[i - 1] == t[j - 1] ? 0 : 1
                curr[j] = Swift.min(Swift.min(curr[j - 1] + 1, prev[j] + 1), prev[j - 1] + cost)
            }
            swap(&prev, &curr)
        }
        return prev[t.count]
    }
}
