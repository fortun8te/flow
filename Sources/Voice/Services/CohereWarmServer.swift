import Foundation
import Accelerate

/// Prefer the verified Nano Core ML runtime when present. The legacy 2B
/// Python runtime remains optional. A cold or unhealthy service must not
/// block the built-in recognizer or the microphone thread.
final class CohereWarmServer: @unchecked Sendable {
    static let shared = CohereWarmServer()
    static let idleSeconds: TimeInterval = 600
    /// The 2B Python server still rests.
    static func rests(native: Bool, idleFor seconds: TimeInterval) -> Bool { !native && seconds > idleSeconds }
    static let enabledKey = "voice.cohereASR"

    struct Result: Sendable {
        let text: String
        let words: [ASRWordConfidence]
        let milliseconds: Double
    }

    static var enabled: Bool {
        UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true
    }

    private let lock = NSLock()
    private var process: Process?
    private var port = 0
    private var ready = false
    private var lastUse = Date.distantPast
    /// Answers missed in a row. A server that hangs without quitting would otherwise be trusted for ever now that it never rests.
    private var misses = 0
    static func isStuck(misses: Int) -> Bool { misses >= 2 }
    private var idleTimer: DispatchSourceTimer?

    private static var voice: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/VOICE")
    }
    static var runtime: URL { voice.appendingPathComponent("Runtimes/cohere-asr") }
    static var model: URL { voice.appendingPathComponent("Models/ASR/Cohere-Transcribe-2-4bit") }
    private static var python: URL { runtime.appendingPathComponent("venv/bin/python") }
    private static var script: URL { runtime.appendingPathComponent("cohere_asr_server.py") }

    static var nativeRoot: URL { voice.appendingPathComponent("Runtimes/cohere-nano") }
    static var nativeExecutable: URL { nativeRoot.appendingPathComponent("serve") }
    static var nativeModel: URL { voice.appendingPathComponent("Models/ASR/Cohere-Nano-CoreML/q8") }
    static var nativeInstalled: Bool {
        let fm = FileManager.default
        return fm.isExecutableFile(atPath: nativeExecutable.path)
            && fm.fileExists(atPath: nativeRoot.appendingPathComponent("verified").path)
            && fm.fileExists(atPath: nativeModel.appendingPathComponent("vocab.json").path)
    }
    private var usingNative = false
    var nativeActive: Bool { lock.withLock { usingNative && process?.isRunning == true } }
    var recognizerID: String { nativeActive ? "cohere-2-nano-coreml" : "cohere-transcribe-2" }
    /// A server that died answers at once, so waiting only happens while it is working.
    static func nativeBudget(audioSeconds: Double) -> Double {
        min(8.0, 0.65 + 0.055 * max(0, audioSeconds))
    }

    static var installed: Bool {
        let files = FileManager.default
        return nativeInstalled || files.isExecutableFile(atPath: python.path) && files.fileExists(atPath: script.path)
            && files.fileExists(atPath: model.appendingPathComponent("config.json").path)
    }

    /// A second copy is never started: key-down prewarm joins the one running server
    /// (and refreshes its idle clock), so cold load overlaps the recording exactly once.
    static func shouldStartServer(enabled: Bool, installed: Bool, alreadyRunning: Bool) -> Bool {
        enabled && installed && !alreadyRunning
    }

    /// Called when a dictation starts. Cheap when already running.
    func prewarm() {
        guard Self.enabled, Self.installed else { return }
        lock.lock(); defer { lock.unlock() }
        lastUse = Date()
        guard Self.shouldStartServer(enabled: true, installed: true,
                                     alreadyRunning: process?.isRunning == true) else { return }
        let chosen = Int.random(in: 46_000...46_900)
        let p = Process()
        let native = Self.nativeInstalled
        p.executableURL = native ? Self.nativeExecutable : Self.python
        p.arguments = native ? [Self.nativeModel.path, String(chosen)] : ["-I", Self.script.path, Self.model.path, String(chosen)]
        // stdin is Flow's lifeline pipe: the server exits when it closes (Flow quit or crashed).
        p.standardInput = SharedLocalLlamaServer.lifeline.fileHandleForReading
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return }
        process = p; port = chosen; ready = false; usingNative = native
        if !native { scheduleIdleStop() }
        Telemetry.log("cohere.warm_start", properties: ["port": chosen, "native": native])
    }

    /// The server stops by itself 2.5 s after the last ask. An older server answers 404, which changes nothing.
    @discardableResult
    func keepWarm() -> Bool {
        guard nativeActive, isReady else { return false }
        lock.lock(); let p = port; lock.unlock()
        return Self.request(port: p, path: "/warm", body: nil, timeout: 0.5) != nil
    }

    /// True once the server has answered a health check (model loaded).
    var isReady: Bool {
        lock.lock()
        let running = process?.isRunning == true
        let known = ready
        let native = usingNative
        let p = port
        lock.unlock()
        guard running else { return false }
        if known { return true }
        guard let data = Self.request(port: p, path: "/health", body: nil, timeout: native ? 0.05 : 0.3),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              json["ready"] as? Bool == true else { return false }
        return lock.withLock {
            guard port == p, process?.isRunning == true else { return false }
            ready = true
            return true
        }
    }

    /// Waits up to `seconds` for the model to finish loading (a dictation shorter than the ~2 s load).
    func waitUntilReady(seconds: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        if seconds <= 0 { return isReady }
        repeat {
            if isReady { return true }
            lock.lock(); let running = process?.isRunning == true; lock.unlock()
            guard running else { return false }
            Thread.sleep(forTimeInterval: 0.1)
        } while Date() < deadline
        return isReady
    }

    /// For saved recordings, where nobody is waiting on the pill: start the server and give it time to load. Returns
    /// at once when Cohere is off, missing or already loaded.
    func loadedForSavedAudio(seconds: TimeInterval = 45) async {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                self.prewarm()
                _ = self.waitUntilReady(seconds: Self.enabled ? seconds : 0)
                continuation.resume()
            }
        }
    }

    /// Gently normalizes whispered / quiet speech so Cohere Transcribe 2 hears soft consonants cleanly.
    /// Leaves dead silence (<0.004 peak) and normal speech (>=0.18 peak) untouched; caps gain at 10x.
    static func normalizeQuietSpeech(_ samples: [Float]) -> [Float] {
        guard !samples.isEmpty else { return samples }
        let peak = vDSP.maximumMagnitude(samples)
        guard peak >= 0.004, peak < 0.18 else { return samples }
        // The largest scaled magnitude is at most 0.45, so no clipping is needed.
        return vDSP.multiply(min(10.0, 0.45 / peak), samples)
    }

    /// Speech that `normalizeQuietSpeech` would lift.
    static func isQuiet(_ samples: [Float]) -> Bool { samples.isEmpty || vDSP.maximumMagnitude(samples) < 0.18 }

    struct Answer: Sendable { let text: String; let words: [ASRWordConfidence]; let milliseconds: Double; let runaway: Bool }

    /// What the server heard, also when that was nothing. Nil: not ready, timed out or failed. Missing one on a busy
    /// Mac says nothing about the server.
    func ask(samples: [Float], timeout: TimeInterval, live: Bool = false) -> Answer? {
        guard isReady, let json = send(samples, timeout: timeout, live: live) else { return nil }
        guard json["runaway"] as? Bool != true else { return Answer(text: "", words: [], milliseconds: 0, runaway: true) }
        let heard = Self.parse(json)
        return Answer(text: heard?.text ?? "", words: heard?.words ?? [], milliseconds: heard?.milliseconds ?? 0, runaway: false)
    }

    /// The transcript of 16 kHz mono samples, or nil (not ready, timed out, error, empty, runaway).
    func transcribe(samples: [Float], timeout: TimeInterval) -> Result? {
        guard isReady, let json = send(samples, timeout: timeout) else { return nil }
        return Self.parse(json)
    }

    private func send(_ samples: [Float], timeout: TimeInterval, live: Bool = false) -> [String: Any]? {
        lock.lock(); let p = port; lastUse = Date(); lock.unlock()
        let prepared = Self.normalizeQuietSpeech(samples)
        let body = prepared.withUnsafeBufferPointer { Data(buffer: $0) }
        guard let data = Self.request(port: p, path: "/transcribe", body: body, timeout: timeout),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            guard !live else { return nil }
            Telemetry.log("cohere.fallback", properties: ["reason": "no-answer"])
            let stuck = lock.withLock { misses += 1; return Self.isStuck(misses: misses) && port == p }
            if stuck { stop() }   // the next key-down starts a fresh one
            return nil
        }
        lock.withLock { misses = 0 }
        return json
    }

    /// Decodes the server's answer. Internal for tests.
    static func parse(_ json: [String: Any]) -> Result? {
        if json["runaway"] as? Bool == true {
            Telemetry.log("cohere.fallback", properties: ["reason": "runaway"])
            return nil
        }
        let text = (json["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let words: [ASRWordConfidence] = (json["words"] as? [[Any]] ?? []).compactMap { item in
            guard item.count == 3, let word = item[0] as? String else { return nil }
            let start = (item[1] as? NSNumber)?.doubleValue
            let end = (item[2] as? NSNumber)?.doubleValue
            // No per-word confidence from this model: 1.0 keeps suspect-word and second-opinion paths quiet.
            return ASRWordConfidence(word: word, confidence: 1, start: start, end: end)
        }
        return Result(text: text, words: words, milliseconds: (json["ms"] as? NSNumber)?.doubleValue ?? 0)
    }

    private static func request(port: Int, path: String, body: Data?, timeout: TimeInterval) -> Data? {
        guard port > 0, let url = URL(string: "http://127.0.0.1:\(port)\(path)") else { return nil }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        if let body {
            request.httpMethod = "POST"
            request.httpBody = body
            request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        }
        let done = DispatchSemaphore(value: 0)
        var result: Data?
        let task = URLSession.shared.dataTask(with: request) { data, response, _ in
            if (response as? HTTPURLResponse)?.statusCode == 200 { result = data }
            done.signal()
        }
        task.resume()
        guard done.wait(timeout: .now() + timeout) == .success else { task.cancel(); return nil }
        return result
    }

    private func scheduleIdleStop() {
        idleTimer?.cancel()
        let t = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        t.schedule(deadline: .now() + 60, repeating: 60)
        t.setEventHandler { [weak self] in self?.stopIfIdle() }
        t.resume()
        idleTimer = t
    }

    private func stopIfIdle() {
        lock.lock(); defer { lock.unlock() }
        guard let p = process, Self.rests(native: usingNative, idleFor: Date().timeIntervalSince(lastUse)) else { return }
        p.terminate()
        process = nil; ready = false
        idleTimer?.cancel(); idleTimer = nil
        Telemetry.log("cohere.warm_stop", properties: [:])
    }

    func stop() {
        lock.lock(); defer { lock.unlock() }
        if let old = process, old.isRunning {
            old.terminate()
            let pid = old.processIdentifier
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 3) { if old.isRunning { kill(pid, SIGKILL) } }
        }
        process = nil; ready = false; misses = 0
        idleTimer?.cancel(); idleTimer = nil
    }
}
