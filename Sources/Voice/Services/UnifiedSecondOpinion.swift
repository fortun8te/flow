import FluidAudio
import Foundation

/// A low-confidence word can be checked against a different recognizer while cleanup runs.
/// Whisper remains available when the English Core ML model is unavailable or still loading.
final class UnifiedSecondOpinion: @unchecked Sendable {
    static let shared = UnifiedSecondOpinion()
    /// "auto" (default: Unified when installed, else Whisper), "whisper" or "unified".
    static let engineKey = "voice.secondOpinionEngine"
    static let idleSeconds: TimeInterval = 600
    /// Longest audio handed over: `ShortClipSecondOpinion.wanted` asks for nothing longer.
    static let maxSeconds = 25

    private let lock = NSLock()
    private var manager: UnifiedAsrManager?
    private var loading = false
    private var lastUse = Date.distantPast
    private var idleTimer: DispatchSourceTimer?

    /// Whether Unified may serve as the second opinion for this primary model. Pure, for tests.
    static func eligible(setting: String?, installed: Bool, primary: SpeechModelID?) -> Bool {
        guard installed, primary != .parakeetUnified else { return false }
        return (setting ?? "auto") != "whisper"
    }

    private static var installed: Bool {
        SpeechModelLoader.unifiedArtifactsPresent(in: SpeechModelCatalog.descriptor(for: .parakeetUnified).directory)
    }

    /// True once the model is loaded and may be asked.
    var isReady: Bool { lock.withLock { manager != nil } }

    /// Called when a dictation starts. Loads the model in the background the first time; cheap afterwards.
    /// Returns true when Unified is ready. Keep Whisper available for the cold recording.
    @discardableResult
    func prewarm(primary: SpeechModelID?) -> Bool {
        guard ShortClipSecondOpinion.enabled,

              Self.eligible(setting: UserDefaults.standard.string(forKey: Self.engineKey), installed: Self.installed,
                            primary: primary) else {
            release()
            return false
        }
        let needsLoad = lock.withLock {
            lastUse = Date()
            guard manager == nil, !loading else { return false }
            loading = true
            return true
        }
        guard needsLoad else { return isReady }
        let directory = SpeechModelCatalog.descriptor(for: .parakeetUnified).directory
        Task.detached(priority: .utility) { [weak self] in
            let started = CFAbsoluteTimeGetCurrent()
            let loaded = UnifiedAsrManager()
            do {
                try await loaded.loadModels(from: directory)
                _ = try await loaded.transcribe([Float](repeating: 0, count: 16_000))
            } catch {
                self?.lock.withLock { self?.loading = false }
                Telemetry.log("second_opinion.unified_load_failed", properties: [:])
                return
            }
            guard let self else { return }
            self.lock.withLock { self.manager = loaded; self.loading = false }
            self.scheduleIdleRelease()
            Telemetry.log("second_opinion.unified_ready",
                          properties: ["ms": Int((CFAbsoluteTimeGetCurrent() - started) * 1000)])
        }
        return false
    }

    /// Unified's transcript of the clip, or nil when it is not loaded (the caller then asks Whisper).
    func transcribe(audio: URL, primary: SpeechModelID?) async -> String? {
        // Wait up to 1.2 s for a load already under way.
        let waitStart = CFAbsoluteTimeGetCurrent()
        while !isReady, lock.withLock({ loading }), CFAbsoluteTimeGetCurrent() - waitStart < 1.2 {
            try? await Task.sleep(nanoseconds: 30_000_000)
        }
        guard ShortClipSecondOpinion.enabled,

              Self.eligible(setting: UserDefaults.standard.string(forKey: Self.engineKey),
                            installed: isReady, primary: primary) else { return nil }
        let manager: UnifiedAsrManager? = lock.withLock { lastUse = Date(); return self.manager }
        guard let manager, let samples = try? TranscriptionService.readSamplesAt16kMono(url: audio), !samples.isEmpty,
              let text = try? await manager.transcribe(Array(samples.prefix(Self.maxSeconds * 16_000)))
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else { return nil }
        return text
    }

    /// The same for a stretch of samples already in memory. An empty answer is an answer: it heard no words there.
    /// Nil only when the model is not loaded or failed.
    func transcribe(samples: [Float], primary: SpeechModelID?) async -> String? {
        guard ShortClipSecondOpinion.enabled,
              Self.eligible(setting: UserDefaults.standard.string(forKey: Self.engineKey),
                            installed: isReady, primary: primary) else { return nil }
        let manager: UnifiedAsrManager? = lock.withLock { lastUse = Date(); return self.manager }
        guard let manager else { return nil }
        return try? await manager.transcribe(Array(samples.prefix(Self.maxSeconds * 16_000)))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func scheduleIdleRelease() {
        lock.lock(); defer { lock.unlock() }
        idleTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now() + 60, repeating: 60)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let idle = self.lock.withLock { Date().timeIntervalSince(self.lastUse) > Self.idleSeconds }
            if idle { self.release() }
        }
        timer.resume()
        idleTimer = timer
    }

    /// Drops the model. The next dictation loads it again.
    func release() {
        lock.lock(); defer { lock.unlock() }
        guard manager != nil || idleTimer != nil else { return }
        manager = nil
        idleTimer?.cancel(); idleTimer = nil
        Telemetry.log("second_opinion.unified_released", properties: [:])
    }
}
