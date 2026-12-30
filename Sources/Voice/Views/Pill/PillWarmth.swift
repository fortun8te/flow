import Foundation
import Observation

// After the engine starts (PURE launch, engine relaunch) the resting pill stays hidden until the
// models a dictation needs are actually loaded, read from the engines themselves, never a timer:
// - Speech: `TranscriptionService.modelState == .ready` (the service itself, not the RecordingState
//   mirror, which misses on-demand loads).
// - Cleanup: when the automatic cleanup is the Qwen 4 Mac editor and its worker is not up yet, the
//   gate asks for one warm load as soon as speech is ready and waits for that load to finish
//   (`Qwen4Local.run(.warm)` returns when the worker answers, or fails). A finished load, a failed
//   one, or a cleanup that is off / not installed / on the PC all settle the gate: rules-only paste is
//   the designed fallback, so a broken cleanup never keeps the pill away.
//
// From then on the older readiness rule applies (speech ready, loading, or loadable on press).
//
// The hotkey is never blocked by this gate: `admitRetainedCapture` records while speech loads and the
// live pill shows over the gate. If a dictation ends while speech is still loading, the pill shows the
// `.warming` face ("Warming up") instead of a plain spinner, so a slow first paste explains itself.

/// Pure decisions, so tests pin every combination without loading a model.
enum PillWarmth {
    enum Cleanup: Equatable {
        /// Nothing to wait for: off, not installed, per-request on the PC, or already loaded.
        case settled
        /// One warm load is running (or about to start) for the launch.
        case warming
    }

    /// Whether the resting pill may show.
    /// - Parameters:
    ///   - everWarm: the pill has been warm once since the engine started (then it stays).
    ///   - speech: the recognizer's own state.
    ///   - cleanup: the launch cleanup warm.
    ///   - legacyReady: the older rule (speech ready, loading, or loadable on press), used after the
    ///     first warm so idle unloads never hide the resting pill.
    static func restingAllowed(everWarm: Bool, speech: ModelState, cleanup: Cleanup, legacyReady: Bool) -> Bool {
        if everWarm { return legacyReady }
        return speech == .ready && cleanup == .settled
    }

    /// A press while the recognizer is still loading: the working face says so.
    static func speechWarming(_ speech: ModelState) -> Bool {
        switch speech {
        case .loading, .downloading: return true
        case .ready, .notDownloaded, .error: return false
        }
    }

    /// Whether the launch should warm the cleanup editor (and wait for it) before the pill shows.
    static func cleanupNeedsLaunchWarm(cleanupOn: Bool, qwen4Mac: Bool, installed: Bool, hasWorker: Bool) -> Bool {
        cleanupOn && qwen4Mac && installed && !hasWorker
    }
}

/// The live gate. One per engine process; the pill and the panel read it.
@MainActor @Observable
final class PillWarmGate {
    static let shared = PillWarmGate()

    /// The recognizer is loading right now (drives the `.warming` working face).
    private(set) var speechWarming = false
    private(set) var everWarm = false
    private(set) var cleanup: PillWarmth.Cleanup = .settled

    @ObservationIgnored private var speech: ModelState = .notDownloaded
    @ObservationIgnored private weak var transcription: TranscriptionService?
    @ObservationIgnored private var onChange: (() -> Void)?
    @ObservationIgnored private var cleanupStarted = false
    @ObservationIgnored private let startedAt = Date()

    /// Starts following the recognizer. `onChange` runs on the main actor whenever the resting
    /// pill may need to appear (the panel re-checks readiness then); nothing polls.
    func start(transcription: TranscriptionService, onChange: @escaping () -> Void) {
        self.transcription = transcription
        self.onChange = onChange
        follow()
    }

    /// The resting-pill rule. `legacyReady` is the caller's older check (see `PillWarmth`).
    func restingAllowed(legacyReady: Bool) -> Bool {
        // Not started (previews, tests, harnesses): keep the older behaviour.
        guard transcription != nil else { return legacyReady }
        let allowed = PillWarmth.restingAllowed(everWarm: everWarm, speech: speech, cleanup: cleanup, legacyReady: legacyReady)
        if allowed && !everWarm {
            everWarm = true
            Telemetry.log("pill.warm", properties: ["ms": Int(Date().timeIntervalSince(startedAt) * 1000)])
        }
        return allowed
    }

    private func follow() {
        guard let transcription else { return }
        let state = withObservationTracking { transcription.modelState } onChange: {
            Task { @MainActor [weak self] in self?.follow() }
        }
        guard state != speech else { return }
        speech = state
        speechWarming = PillWarmth.speechWarming(state)
        if state == .ready { warmCleanupOnce() }
        onChange?()
    }

    /// One warm load for the launch, awaited, so the pill appears when the editor really answers.
    private func warmCleanupOnce() {
        guard !cleanupStarted else { return }
        cleanupStarted = true
        let needed = PillWarmth.cleanupNeedsLaunchWarm(
            cleanupOn: Qwen3Polisher.isEnabled && CleanupLevel.current != .none,
            qwen4Mac: Qwen4Local.backend == .mac, installed: Qwen4Local.installed, hasWorker: Qwen4Local.hasWorker)
        guard needed else { cleanup = .settled; return }
        cleanup = .warming
        Task { @MainActor [weak self] in
            let started = Date()
            let ready = await Qwen4Local.warm()?.value ?? false
            guard let self else { return }
            Telemetry.log("pill.warm_cleanup", properties: ["ms": Int(Date().timeIntervalSince(started) * 1000),
                                                             "ok": ready])
            self.cleanup = .settled
            self.onChange?()
        }
    }
}

// MARK: - Live words while dictating

struct PillLivePolishSignal: Equatable {
    static let notification = Notification.Name("flow.pillLivePolish")
    static let textKey = "text"
    static let flagKey = "voice.pillLivePolish"

    var text: String

    init(text: String) {
        self.text = text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    init(notification note: Notification) {
        self.init(text: note.userInfo?[Self.textKey] as? String ?? "")
    }

    /// The preview only ever shows the no-model rules chain (`DictationTextPreparation.finalize`) on confirmed-or-
    /// throttled partials, never raw streaming fragments.
    static var flagEnabled: Bool { UserDefaults.standard.object(forKey: flagKey) as? Bool ?? true }

    /// The newest words, more than the pill can hold, from a whole word on. The pill fades the front out.
    static func tail(_ text: String, maxCharacters: Int = 90) -> String {
        guard text.count > maxCharacters else { return text }
        let cut = text.suffix(maxCharacters)
        return cut.firstIndex(of: " ").map { String(cut[cut.index(after: $0)...]) } ?? String(cut)
    }

    /// Posts on the main queue, where the pill listens. Safe to call from any thread or actor.
    static func post(text: String) {
        let info = [textKey: text]
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: notification, object: nil, userInfo: info)
        }
    }
}
