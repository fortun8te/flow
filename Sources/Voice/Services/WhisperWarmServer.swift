import Foundation

/// Whisper large-v3-turbo kept loaded only while he is dictating (28 Nov 2026). The second opinion
/// (`ShortClipSecondOpinion`, `LocalDictationRecovery.confirmsSpeech`) needs an answer within ~1 s; a cold
/// whisper-cli spends most of its ~1.5 s reloading the 574 MB model. The server starts when a dictation starts,
/// answers in ~1 s, and stops 10 minutes after the last use (same window as the mic pre-roll), so it holds
/// ~0.8 GB only during active use. It runs under a shell watchdog that ends it if Flow dies.
final class WhisperWarmServer: @unchecked Sendable {
    static let shared = WhisperWarmServer()
    static let idleSeconds: TimeInterval = 600

    private let lock = NSLock()
    private var process: Process?
    private var port = 0
    private var ready = false
    private var lastUse = Date.distantPast
    private var idleTimer: DispatchSourceTimer?

    private var model: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
            "Library/Application Support/VOICE/Models/ASR/Whisper-large-v3-turbo/ggml-large-v3-turbo-q5_0.bin")
    }

    private static func binary() -> URL? {
        let files = FileManager.default
        return [files.homeDirectoryForCurrentUser.appendingPathComponent("homebrew/bin"),
                URL(fileURLWithPath: "/opt/homebrew/bin"), URL(fileURLWithPath: "/usr/local/bin")]
            .map { $0.appendingPathComponent("whisper-server") }
            .first { files.isExecutableFile(atPath: $0.path) }
    }

    /// Runs `$0 "$@"` (whisper-server) and ends it on TERM, INT, EXIT, or when Flow is gone.
    static func wrapperScript(flowPID: pid_t) -> String {
        """
        exec 3<&0
        "$0" "$@" 3<&- & c=$!
        watcher=
        trap 'kill $c 2>/dev/null; [ -n "$watcher" ] && kill "$watcher" 2>/dev/null' EXIT TERM INT
        if [ -p /dev/fd/3 ]; then
          \(SharedLocalLlamaServer.lifelineWatcher)
          wait $c
        else
          while kill -0 \(flowPID) 2>/dev/null && kill -0 $c 2>/dev/null; do sleep 1; done
        fi
        """
    }

    /// Called when a dictation starts. Cheap when already running.
    func prewarm() {
        // 7 Dec 2026: also in Low Power Mode ("yo" -> "Yeah" on battery)
        guard ShortClipSecondOpinion.enabled else { return }
        lock.lock(); defer { lock.unlock() }
        lastUse = Date()
        if let process, process.isRunning { return }
        guard FileManager.default.fileExists(atPath: model.path), let bin = Self.binary() else { return }
        let chosen = Int.random(in: 47_000...48_900)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        let flowPID = ProcessInfo.processInfo.processIdentifier
        // The child dies with Flow: stdin is Flow's lifeline pipe, which closes when Flow is gone, and the shell
        // sleeps in `wait` until then (see `SharedLocalLlamaServer.lifeline`; it used to start `sleep` every second).
        p.arguments = ["-c", Self.wrapperScript(flowPID: flowPID),
                       bin.path, "-m", model.path, "-t", "4", "--host", "127.0.0.1", "--port", "\(chosen)",
                       "-l", "auto", "-nt"]
        p.standardInput = SharedLocalLlamaServer.lifeline.fileHandleForReading
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return }
        process = p; port = chosen; ready = false
        scheduleIdleStop()
        Telemetry.log("whisper.warm_start", properties: ["port": chosen])
    }

    /// True while the server process is alive. It may still be loading the model.
    var isRunning: Bool { lock.withLock { process?.isRunning == true } }

    /// The transcript of a 16 kHz mono WAV, or nil when the server is not up yet or does not answer in time.
    func transcribe(wav: URL, timeout: TimeInterval, language: String? = nil) -> String? {
        guard isRunning, let data = try? Data(contentsOf: wav) else { return nil }
        return transcribe(wavData: data, timeout: timeout, language: language)
    }

    /// The same for WAV bytes already in memory. `language` ("en", "nl") skips Whisper's own language pass,
    /// which costs a second run of the encoder; nil leaves detection to Whisper.
    func transcribe(wavData data: Data, timeout: TimeInterval, language: String? = nil) -> String? {
        lock.lock()
        let running = process?.isRunning == true
        let p = port
        lastUse = Date()
        lock.unlock()
        guard running else { return nil }
        let boundary = "flow-\(UUID().uuidString)"
        var body = Data()
        func field(_ name: String, _ value: String) {
            body.append("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".data(using: .utf8)!)
        }
        field("response_format", "text"); field("temperature", "0")
        if let language { field("language", language) }
        body.append("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"a.wav\"\r\nContent-Type: audio/wav\r\n\r\n".data(using: .utf8)!)
        body.append(data)
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(p)/inference")!, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        let done = DispatchSemaphore(value: 0)
        var text: String?
        URLSession.shared.dataTask(with: request) { data, response, _ in
            if (response as? HTTPURLResponse)?.statusCode == 200, let data { text = String(data: data, encoding: .utf8) }
            done.signal()
        }.resume()
        guard done.wait(timeout: .now() + timeout) == .success else { return nil }
        if text != nil { lock.withLock { ready = true } }
        return text?.trimmingCharacters(in: .whitespacesAndNewlines)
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
        guard let p = process, Date().timeIntervalSince(lastUse) > Self.idleSeconds else { return }
        p.terminate()
        process = nil; ready = false
        idleTimer?.cancel(); idleTimer = nil
        Telemetry.log("whisper.warm_stop", properties: [:])
    }

    func stop() {
        lock.lock(); defer { lock.unlock() }
        process?.terminate(); process = nil; ready = false
        idleTimer?.cancel(); idleTimer = nil
    }
}
