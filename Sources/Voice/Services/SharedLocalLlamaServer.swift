// Flow: one warm llama-server per (binary, model), shared by Opt+1's typo fixer, the review editor and the general
// dictation cleaner. Also the pidfiles that let the next Flow launch clear up servers a crashed Flow left behind.
//
//
// Claims: each client names its role ("opt1", "review", "general") and how long the server stays warm for it after
// its last use. The server stops once no role claims it, or once nothing has used it for the longest idle time any
// claim asked for. A role that moves to another model drops its claim on the old server, which stops when nothing
// else claims it.
//
// Watched children: every server runs under a /bin/sh wrapper. The wrapper writes
// `VOICE/run/llama-<role>-<flowPid>-<seq>.pid` (JSON: flowPid, wrapperPid, childPid, port, model), stops llama-server
// when Flow exits or the wrapper gets TERM, INT or HUP, and removes the pidfile.

import Darwin
import Foundation

actor SharedLocalLlamaServer {
    static let shared = SharedLocalLlamaServer()
    private let plannerDirectory: URL
    init(plannerDirectory: URL = SharedLocalLlamaServer.runDirectory) {
        self.plannerDirectory = plannerDirectory
    }

    /// Parallel slots per server. Opt+1 sends up to three chunks at once; the other clients send one request.
    static let slots = 3
    /// How long a new server may take to answer /health. Cold 9B loads took 8 to 13 s on this Mac.
    static let healthTimeoutSeconds: Double = 60
    /// Where the wrappers keep their pidfiles.
    static let runDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/VOICE/run", isDirectory: true)
    /// PURE's `voice.opt1SpecType`: "draft-mtp" (default), "ngram-simple" or "none". See `ornithSpecArguments`.
    static let specTypeKey = "voice.opt1SpecType"
    static let draftMTPArguments = ["--spec-type", "draft-mtp", "--spec-draft-n-max", "3"]
    static let ngramSimpleArguments = ["--spec-type", "ngram-simple", "--spec-ngram-simple-size-n", "4",
                                       "--spec-ngram-simple-size-m", "12", "--spec-draft-n-max", "12"]

    enum Failure: String, Error, Sendable {
        case binaryMissing, modelMissing, lowMemory, startFailed, cancelled
    }

    struct Endpoint: Equatable, Sendable {
        let port: Int
        /// True when this call started the server, so the caller may warm its slots.
        let freshlyStarted: Bool
    }

    /// What one client needs from the server it uses. The first start of a (binary, model) pair decides the arguments.
    struct Profile: Equatable, Sendable {
        var contextSize: Int
        var extraArguments: [String]

        init(contextSize: Int = 12288, extraArguments: [String] = []) {
            self.contextSize = contextSize
            self.extraArguments = extraArguments
        }
    }

    struct Key: Hashable, Sendable {
        let binary: String
        let model: String
    }

    private struct Claim {
        let key: Key
        let idleSeconds: Double
        /// Called when the server a claim relied on stops by itself (idle, or it exited), so the client can forget it.
        let onStop: (@Sendable () -> Void)?
    }

    private final class Running {
        let key: Key
        let generation: UInt64
        let watched: WatchedProcess
        let port: Int
        var ready = false
        var lastUse = ContinuousClock.now
        var startTask: Task<Bool, Never>?
        var idleTask: Task<Void, Never>?

        init(key: Key, generation: UInt64, watched: WatchedProcess, port: Int) {
            self.key = key
            self.generation = generation
            self.watched = watched
            self.port = port
        }
    }

    // Covers the entire cold start, including the gap between speculative and plain startup attempts.
    private var starts: [Key: Task<Result<Endpoint, Failure>, Never>] = [:]
    private var running: [Key: Running] = [:]
    private var claims: [String: Claim] = [:]
    private var generation: UInt64 = 0
    /// Keys whose start failed with their extra arguments: later starts leave those arguments out.
    private var startedWithoutExtras: Set<Key> = []

    private static let helpCache = ServerHelpCache()
    private static let sequenceLock = NSLock()
    nonisolated(unsafe) private static var sequence = 0

    private static let healthSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 2
        return URLSession(configuration: configuration)
    }()

    // MARK: Clients

    /// The planner owns this process. Never put it in running, reap it or stop it on release.
    static func plannerRecord(_ data: Data, filename: String, model: String) -> (pid: pid_t, port: Int)? {
        guard let info = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let raw = info["model"] as? String, path(URL(fileURLWithPath: raw)) == model,
              let child = pid(info["childPid"]), pid(info["wrapperPid"]) == child,
              let port = info["port"] as? Int, (1024...65535).contains(port),
              filename == "llama-minicpm5-\(port).pid" else { return nil }
        return (child, port)
    }

    private static func plannerPort(key: Key, role: String, directory: URL) async -> Int? {
        guard role == "opt1" || role == "review",
              key.binary.hasSuffix("/flow-mlx-server"), key.model.lowercased().contains("minicpm5"),
              let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        else { return nil }
        for file in files where file.lastPathComponent.hasPrefix("llama-minicpm5-") && file.pathExtension == "pid" {
            guard let data = try? Data(contentsOf: file),
                  let record = plannerRecord(data, filename: file.lastPathComponent, model: key.model),
                  isAlive(record.pid), let cmd = commandLine(of: record.pid),
                  cmd.contains("mlx-dspark serve "), cmd.contains("--host 127.0.0.1 "),
                  (cmd + " ").contains("--port \(record.port) ") else { continue }
            var req = URLRequest(url: URL(string: "http://127.0.0.1:\(record.port)/health")!)
            req.timeoutInterval = 0.6
            guard let (body, response) = try? await healthSession.data(for: req),
                  (response as? HTTPURLResponse)?.statusCode == 200,
                  response.url == req.url,
                  let h = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                  h["status"] as? String == "ok", let target = h["target"] as? String,
                  path(URL(fileURLWithPath: target)) == key.model,
                  (h["context_window"] as? Int ?? 0) >= 12288,
                  isAlive(record.pid), (try? Data(contentsOf: file)) == data else { continue }
            return record.port
        }
        return nil
    }

    /// The port of a ready server for these weights, or nil. Claims the server for `role` either way, so it is kept warm
    /// for `idleSeconds` after its last use. Never starts a server.
    func readyPort(binary: URL, model: URL, role: String, idleSeconds: Double,
                   onStop: (@Sendable () -> Void)? = nil) async -> Int? {
        let key = Key(binary: Self.path(binary), model: Self.path(model))
        claim(role: role, Claim(key: key, idleSeconds: idleSeconds, onStop: onStop))
        guard let entry = running[key], entry.ready else {
            guard running[key] == nil, starts[key] == nil,
                  let port = await Self.plannerPort(key: key, role: role, directory: plannerDirectory),
                  claims[role]?.key == key, running[key] == nil else { return nil }
            return port
        }
        entry.lastUse = ContinuousClock.now
        return entry.port
    }

    /// Starts the server for these weights, or joins the start already under way, and claims it for `role`.
    /// Every start checks free memory first. Never throws: the result says why a server could not start.
    func acquire(binary: URL, model: URL, role: String, idleSeconds: Double, profile: Profile = Profile(),
                 onStop: (@Sendable () -> Void)? = nil) async -> Result<Endpoint, Failure> {
        let key = Key(binary: Self.path(binary), model: Self.path(model))
        claim(role: role, Claim(key: key, idleSeconds: idleSeconds, onStop: onStop))
        if let entry = running[key], entry.ready {
            entry.lastUse = ContinuousClock.now
            return .success(Endpoint(port: entry.port, freshlyStarted: false))
        }
        if let pending = starts[key] {
            return await pending.value.map { Endpoint(port: $0.port, freshlyStarted: false) }
        }
        if let port = await Self.plannerPort(key: key, role: role, directory: plannerDirectory) {
            guard claims[role]?.key == key else { return .failure(.cancelled) }
            return .success(Endpoint(port: port, freshlyStarted: false))
        }
        // Another client can complete or start an acquisition during the health check.
        guard claims[role]?.key == key else { return .failure(.cancelled) }
        if let entry = running[key], entry.ready {
            entry.lastUse = .now
            return .success(Endpoint(port: entry.port, freshlyStarted: false))
        }
        if let pending = starts[key] {
            return await pending.value.map { Endpoint(port: $0.port, freshlyStarted: false) }
        }
        let start = Task { await self.start(key: key, role: role, profile: profile) }
        starts[key] = start
        let result = await start.value
        starts[key] = nil
        return result
    }

    /// Drops `role`'s claim. The server stops unless another role still claims it.
    func release(role: String) async {
        guard let claim = claims.removeValue(forKey: role) else { return }
        await stopIfUnclaimed(claim.key, reason: "released")
    }

    /// Stops every shared server (app quit).
    func stopAll() async {
        claims = [:]
        for key in Array(running.keys) {
            await stopServer(key, reason: "quit")
        }
    }

    // MARK: Starting and stopping

    /// True when `url` is a directory-backed MLX checkpoint (contains `config.json`).
    nonisolated static func isMLXModel(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
            return false
        }
        return FileManager.default.fileExists(atPath: url.appendingPathComponent("config.json").path)
    }

    /// Total weight bytes for either a single GGUF file or an MLX model directory (resolving symlinks).
    nonisolated static func modelWeightBytes(at path: String) -> Int64? {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: path, isDirectory: &isDir) else { return nil }
        if !isDir.boolValue {
            guard let size = (try? fm.attributesOfItem(atPath: path))?[.size] as? NSNumber else { return nil }
            return size.int64Value
        }
        let dir = URL(fileURLWithPath: path, isDirectory: true)
        guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return nil }
        let weightExts: Set<String> = ["safetensors", "bin", "gguf", "npz"]
        var weightTotal: Int64 = 0
        var allTotal: Int64 = 0
        for item in items {
            let resolved = item.resolvingSymlinksInPath()
            var itemIsDir: ObjCBool = false
            guard fm.fileExists(atPath: resolved.path, isDirectory: &itemIsDir), !itemIsDir.boolValue,
                  let size = (try? fm.attributesOfItem(atPath: resolved.path))?[.size] as? NSNumber else { continue }
            allTotal += size.int64Value
            if weightExts.contains(resolved.pathExtension.lowercased()) {
                weightTotal += size.int64Value
            }
        }
        let total = weightTotal > 0 ? weightTotal : allTotal
        return total > 0 ? total : nil
    }

    private func start(key: Key, role: String, profile: Profile) async -> Result<Endpoint, Failure> {
        guard claims.values.contains(where: { $0.key == key }) else { return .failure(.cancelled) }
        guard FileManager.default.isExecutableFile(atPath: key.binary) else { return .failure(.binaryMissing) }
        guard let size = Self.modelWeightBytes(at: key.model) else {
            return .failure(.modelMissing)
        }
        // The weights plus about 2 GB of working space must fit without pushing the Mac into swap. Every start is checked.
        let need = UInt64(max(size, 0)) + 2 * 1024 * 1024 * 1024
        guard VoiceMemoryHeadroom.allowsModelLoad(floor: need) else {
            Telemetry.log("cleanup.shared_server", properties: ["event": "low_memory", "role": role])
            return .failure(.lowMemory)
        }
        let plain = Self.withoutSpeculation(profile.extraArguments)
        let preferred = startedWithoutExtras.contains(key) ? plain : profile.extraArguments
        let first = await launchAndWait(key: key, role: role, contextSize: profile.contextSize, extra: preferred)
        guard case .failure(.startFailed) = first, preferred != plain else { return first }
        // The extra flags may not suit this build or these weights (draft-mtp needs MTP tensors): start once without them.
        guard claims.values.contains(where: { $0.key == key }) else { return .failure(.cancelled) }
        startedWithoutExtras.insert(key)
        return await launchAndWait(key: key, role: role, contextSize: profile.contextSize, extra: plain)
    }

    private func launchAndWait(key: Key, role: String, contextSize: Int, extra: [String]) async -> Result<Endpoint, Failure> {
        guard let port = WhisperNowTunedPolisher.freeLocalPort() else { return .failure(.startFailed) }
        let arguments = ["-m", key.model, "--jinja", "--host", "127.0.0.1", "--port", String(port),
                         "-c", String(contextSize), "-np", String(Self.slots), "-ngl", "99", "-fa", "on", "--no-webui"]
            + extra
        generation &+= 1
        let gen = generation
        let watched: WatchedProcess
        do {
            watched = try Self.launch(binary: URL(fileURLWithPath: key.binary), arguments: arguments, role: role,
                                      port: port, model: URL(fileURLWithPath: key.model), log: nil,
                                      onExit: {
                                          Task { await SharedLocalLlamaServer.shared.noteExit(key, generation: gen) }
                                      })
        } catch {
            return .failure(.startFailed)
        }
        let entry = Running(key: key, generation: gen, watched: watched, port: port)
        running[key] = entry
        let health = Task<Bool, Never> { await Self.waitUntilHealthy(port: port, watched: watched) }
        entry.startTask = health
        let healthy = await health.value
        entry.startTask = nil
        guard running[key] === entry else {
            // Stopped while it was loading (idle, released, or quit).
            await Self.terminate(watched)
            return .failure(.cancelled)
        }
        guard healthy, watched.process.isRunning else {
            running[key] = nil
            await Self.terminate(watched)
            Telemetry.log("cleanup.shared_server", properties: ["event": "start_failed", "role": role,
                          "model": URL(fileURLWithPath: key.model).lastPathComponent, "extra_args": extra.count])
            return .failure(.startFailed)
        }
        entry.ready = true
        entry.lastUse = ContinuousClock.now
        armIdle(key, after: idleSeconds(for: key))
        Telemetry.log("cleanup.shared_server", properties: ["event": "ready", "role": role,
                      "model": URL(fileURLWithPath: key.model).lastPathComponent, "extra_args": extra.count])
        return .success(Endpoint(port: port, freshlyStarted: true))
    }

    /// A role moved to another model: the server it left stops, unless another role claims it.
    private func claim(role: String, _ claim: Claim) {
        let previous = claims.updateValue(claim, forKey: role)
        guard let previous, previous.key != claim.key else { return }
        Task { await self.stopIfUnclaimed(previous.key, reason: "switched") }
    }

    private func stopIfUnclaimed(_ key: Key, reason: String) async {
        guard !claims.values.contains(where: { $0.key == key }) else { return }
        await stopServer(key, reason: reason)
    }

    private func stopServer(_ key: Key, reason: String) async {
        guard let entry = running.removeValue(forKey: key) else { return }
        entry.idleTask?.cancel()
        entry.startTask?.cancel()
        let ended = claims.filter { $0.value.key == key }
        claims = claims.filter { $0.value.key != key }
        for (_, ending) in ended { ending.onStop?() }
        Telemetry.log("cleanup.shared_server", properties: ["event": "stopped", "reason": reason,
                      "model": URL(fileURLWithPath: key.model).lastPathComponent])
        await Self.terminate(entry.watched)
    }

    /// llama-server died after it was ready (the wrapper reports it through `onExit`). A server that dies while it
    /// starts is left to `launchAndWait`, which keeps the claims for its retry.
    private func noteExit(_ key: Key, generation gen: UInt64) {
        guard let entry = running[key], entry.generation == gen, entry.ready else { return }
        running.removeValue(forKey: key)
        entry.idleTask?.cancel()
        let ended = claims.filter { $0.value.key == key }
        claims = claims.filter { $0.value.key != key }
        for (_, ending) in ended { ending.onStop?() }
        entry.watched.removePidfile()
        Telemetry.log("cleanup.shared_server", properties: ["event": "exited",
                      "model": URL(fileURLWithPath: key.model).lastPathComponent])
    }

    // MARK: Idle stop

    private func idleSeconds(for key: Key) -> Double {
        claims.values.filter { $0.key == key }.map { $0.idleSeconds }.max() ?? 60
    }

    private func armIdle(_ key: Key, after seconds: Double) {
        guard let entry = running[key] else { return }
        entry.idleTask?.cancel()
        let gen = entry.generation
        let wait = max(0.5, seconds)
        entry.idleTask = Task {
            do { try await Task.sleep(for: .seconds(wait)) } catch { return }
            await SharedLocalLlamaServer.shared.idleCheck(key, generation: gen)
        }
    }

    /// Stops the server when nothing has used it for the longest idle time any claim asked for; otherwise waits again.
    private func idleCheck(_ key: Key, generation gen: UInt64) async {
        guard let entry = running[key], entry.generation == gen, entry.ready else { return }
        let idle = idleSeconds(for: key)
        let quiet = Self.seconds(entry.lastUse.duration(to: ContinuousClock.now))
        if quiet + 0.05 < idle {
            armIdle(key, after: idle - quiet)
            return
        }
        if Self.needsPlanSlotCheck(modelPath: key.model, hasPlanClaim: claims["plan"]?.key == key) {
            // Plan can borrow an Opt+1 server through its pidfile without acquiring a "plan"
            // claim. Its direct HTTP prefill and generation never touch the actor's lastUse.
            let previousUse = entry.lastUse
            let idleSlots = await Self.planSlotsIdle(port: entry.port)
            guard running[key] === entry, entry.ready else { return }
            if entry.lastUse != previousUse || idleSlots != true {
                // A busy slot is positive evidence of use. Give follow-up turns the same
                // warm interval as a local call. Unknown status retries without refreshing it.
                if idleSlots == false { entry.lastUse = ContinuousClock.now }
                armIdle(key, after: idleSlots == false ? idleSeconds(for: key) : 60)
                return
            }
        }
        await stopServer(key, reason: "idle")
    }

    static func needsPlanSlotCheck(modelPath: String, hasPlanClaim: Bool) -> Bool {
        // Check the whole path since a resolved Hugging Face snapshot ends in a hash.
        hasPlanClaim || modelPath.lowercased().contains("minicpm5")
    }

    private static func planSlotsIdle(port: Int) async -> Bool? {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/slots")!)
        request.timeoutInterval = 2
        guard let (data, response) = try? await healthSession.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return planSlotsIdle(data)
    }

    static func planSlotsIdle(_ data: Data) -> Bool? {
        guard let rows = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
              !rows.isEmpty else { return nil }
        let busy = rows.compactMap { $0["is_processing"] as? Bool }
        guard busy.count == rows.count else { return nil }
        return !busy.contains(true)
    }

    private static func waitUntilHealthy(port: Int, watched: WatchedProcess) async -> Bool {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/health")!)
        request.timeoutInterval = 1
        let deadline = ContinuousClock.now + .seconds(healthTimeoutSeconds)
        while watched.process.isRunning, ContinuousClock.now < deadline {
            if Task.isCancelled { return false }
            if let (data, response) = try? await healthSession.data(for: request),
               (response as? HTTPURLResponse)?.statusCode == 200 {
                if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let status = json["status"] as? String {
                    if status == "ok" { return true }
                } else {
                    return true
                }
            }
            do { try await Task.sleep(for: .milliseconds(150)) } catch { return false }
        }
        return false
    }

    // MARK: Process control

    /// Stops a watched server and waits for it: TERM to the wrapper (which stops llama-server and removes the
    /// pidfile), then KILL to both after 1.5 s if they are still running.
    static func terminate(_ watched: WatchedProcess) async {
        let process = watched.process
        guard process.isRunning else {
            watched.removePidfile()
            return
        }
        process.terminate()
        let deadline = ContinuousClock.now + .milliseconds(1500)
        while process.isRunning, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
        if process.isRunning {
            if let child = watched.childPid() { _ = kill(child, SIGKILL) }
            _ = kill(process.processIdentifier, SIGKILL)
        }
        watched.removePidfile()
    }

    /// Non-blocking stop for synchronous callers: TERM now, the escalation to KILL runs in the background.
    static func terminateInBackground(_ watched: WatchedProcess) {
        Task.detached(priority: .utility) {
            await SharedLocalLlamaServer.terminate(watched)
        }
    }

    /// Starts llama-server under the watchdog wrapper and writes its pidfile. Throws when the process cannot start.
    static func launch(binary: URL, arguments: [String], role: String, port: Int, model: URL,
                       log: FileHandle? = nil, onExit: (@Sendable () -> Void)? = nil) throws -> WatchedProcess {
        try FileManager.default.createDirectory(at: runDirectory, withIntermediateDirectories: true)
        sequenceLock.lock()
        sequence += 1
        let number = sequence
        sequenceLock.unlock()
        let safeRole = String(role.filter { $0.isLetter || $0.isNumber })
        let pidfile = runDirectory.appendingPathComponent("llama-\(safeRole)-\(getpid())-\(number).pid")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", watchdogScript(flowPid: getpid(), port: port), binary.path] + arguments
        var environment = ProcessInfo.processInfo.environment
        environment["VOICE_LLAMA_PIDFILE"] = pidfile.path
        environment["VOICE_LLAMA_MODEL_JSON"] = jsonString(model.path)
        process.environment = environment
        process.standardInput = lifeline.fileHandleForReading
        process.standardOutput = log ?? FileHandle.nullDevice
        process.standardError = log ?? FileHandle.nullDevice
        process.qualityOfService = .userInitiated
        if let onExit {
            process.terminationHandler = { _ in onExit() }
        }
        try process.run()
        return WatchedProcess(process: process, pidfile: pidfile)
    }

    /// One pipe for every wrapper Flow starts. Flow holds the write end and never writes to it or closes it, so the
    /// read end, a wrapper's stdin, reaches end-of-file at the moment Flow is gone, however it went. A wrapper waits
    /// on that in the kernel.
    static let lifeline: Pipe = {
        let pipe = Pipe()
        // Not inherited by anything else Flow starts: a stray holder of the write end would keep servers alive.
        _ = fcntl(pipe.fileHandleForWriting.fileDescriptor, F_SETFD, FD_CLOEXEC)
        _ = fcntl(pipe.fileHandleForReading.fileDescriptor, F_SETFD, FD_CLOEXEC)
        return pipe
    }()

    /// Shell for a wrapper whose descriptor 3 is the lifeline: a small watcher that sleeps until the lifeline
    /// closes, then stops the wrapper (`$$` there). It checks the wrapper is still its parent first, so a pid
    /// that was handed to another process is never signalled. Sets `watcher` to its pid.
    static let lifelineWatcher = #"""
        /bin/sh -c 'read -r _; [ "$(ps -o ppid= -p $$ | tr -d " ")" = "$0" ] && kill -TERM "$0" 2>/dev/null' "$$" <&3 3<&- & watcher=$!
        """#

    /// The wrapper: runs `$0 "$@"` (llama-server), records its pid, and stops it on TERM, INT, HUP, EXIT, or when Flow
    /// (`flowPid`) is gone. The model path reaches the shell as JSON in VOICE_LLAMA_MODEL_JSON.
    ///
    /// With the lifeline as stdin the wrapper sleeps in `wait` until the server exits or a signal arrives, and
    /// starts nothing while it waits. Started any other way (stdin is not a pipe) it polls as it always did.
    static func watchdogScript(flowPid: pid_t, port: Int) -> String {
        """
        exec 3<&0
        "$0" "$@" 3<&- & child=$!
        watcher=
        cleanup() {
          trap - EXIT TERM INT HUP
          [ -n "$watcher" ] && kill "$watcher" 2>/dev/null
          if kill -0 "$child" 2>/dev/null; then
            kill -TERM "$child" 2>/dev/null
            n=0
            while kill -0 "$child" 2>/dev/null && [ "$n" -lt 10 ]; do sleep 0.1; n=$((n + 1)); done
            kill -KILL "$child" 2>/dev/null
          fi
          wait "$child" 2>/dev/null
          rm -f "$VOICE_LLAMA_PIDFILE" 2>/dev/null
          exit 0
        }
        trap cleanup EXIT TERM INT HUP
        printf '{"flowPid":%s,"wrapperPid":%s,"childPid":%s,"port":%s,"model":%s}\\n' \(flowPid) "$$" "$child" \(port) "$VOICE_LLAMA_MODEL_JSON" > "$VOICE_LLAMA_PIDFILE" 2>/dev/null
        if [ -p /dev/fd/3 ]; then
          \(lifelineWatcher)
          wait "$child"
        else
          while kill -0 \(flowPid) 2>/dev/null && kill -0 "$child" 2>/dev/null; do sleep 0.5; done
        fi
        cleanup
        """
    }

    // MARK: Orphans

    /// Clears llama-server processes that a Flow which died left behind. Each pidfile in `directory` whose flowPid is
    /// gone has its childPid stopped when that process is llama-server; then the pidfile is removed. A live Flow
    /// (this one included) is never touched. Runs off the main thread; a few `ps` calls at most.
    static func reapOrphanedServers(in directory: URL = runDirectory) async -> Int {
        await Task.detached(priority: .utility) {
            SharedLocalLlamaServer.reapNow(in: directory)
        }.value
    }

    nonisolated static func reapNow(in directory: URL) -> Int {
        let fileManager = FileManager.default
        guard let names = try? fileManager.contentsOfDirectory(atPath: directory.path) else { return 0 }
        var reaped = 0
        for name in names where name.hasPrefix("llama-") && name.hasSuffix(".pid") {
            let file = directory.appendingPathComponent(name)
            let size = (try? fileManager.attributesOfItem(atPath: file.path))?[.size] as? NSNumber
            guard let size, size.intValue <= 4096, let data = try? Data(contentsOf: file),
                  let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let flowPid = pid(json["flowPid"]) else { continue }
            if isAlive(flowPid) { continue }
            if let childPid = pid(json["childPid"]), isAlive(childPid),
               let cmd = commandLine(of: childPid),
               cmd.contains("llama-server") || cmd.contains("flow-mlx-server") || cmd.contains("mlx-dspark") {
                stopOrphan(childPid)
                reaped += 1
            }
            if let wrapperPid = pid(json["wrapperPid"]), isAlive(wrapperPid),
               commandLine(of: wrapperPid)?.hasPrefix("/bin/sh") == true {
                _ = kill(wrapperPid, SIGTERM)
            }
            try? fileManager.removeItem(at: file)
        }
        return reaped
    }

    private nonisolated static func stopOrphan(_ pid: pid_t) {
        _ = kill(pid, SIGTERM)
        let deadline = Date().addingTimeInterval(1.5)
        while isAlive(pid), Date() < deadline {
            _ = usleep(50_000)
        }
        if isAlive(pid) { _ = kill(pid, SIGKILL) }
    }

    nonisolated static func isAlive(_ pid: pid_t) -> Bool {
        kill(pid, 0) == 0 || errno == EPERM
    }

    nonisolated static func commandLine(of pid: pid_t) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-o", "command=", "-p", String(pid)]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    nonisolated static func pid(_ value: Any?) -> pid_t? {
        guard let number = value as? NSNumber else { return nil }
        let raw = number.int64Value
        guard raw > 0, raw <= Int64(Int32.max) else { return nil }
        return pid_t(raw)
    }

    // MARK: Flags

    /// `voice.opt1SpecType` = "none" or "ngram-simple" overrides it for an A/B test.
    static func ornithSpecArguments(binary: URL) -> [String] {
        switch UserDefaults.standard.string(forKey: specTypeKey) ?? "draft-mtp" {
        case "none":
            return []
        case "ngram-simple":
            return ngramSimpleArguments
        default:
            return helpCache.supportsDraftMTP(binary) ? draftMTPArguments : ngramSimpleArguments
        }
    }

    /// PURE's `voice.cleanupSpecType`: "ngram-simple" (default) or "none".
    static let cleanupSpecTypeKey = "voice.cleanupSpecType"
    /// Dictation cleanup mostly repeats its input, so the server guesses the next words from the prompt and the model
    /// checks a run of them in one pass. Long dictations were the ones that missed the cleanup deadline and were
    /// pasted with rules only.
    static let cleanupNgramArguments = ["--spec-type", "ngram-simple", "--spec-ngram-simple-size-n", "2",
                                        "--spec-ngram-simple-size-m", "12"]

    /// The flags for the dictation cleanup server, or none when switched off or this llama-server build predates them.
    static func cleanupSpecArguments(binary: URL) -> [String] {
        guard (UserDefaults.standard.string(forKey: cleanupSpecTypeKey) ?? "ngram-simple") != "none",
              helpCache.mentions("--spec-ngram-simple-size-n", binary: binary) else { return [] }
        return cleanupNgramArguments
    }

    /// `arguments` without the speculative-decoding flags (each `--spec-*` flag and its value).
    static func withoutSpeculation(_ arguments: [String]) -> [String] {
        var kept: [String] = []
        var skippingValue = false
        for token in arguments {
            if token.hasPrefix("--spec-") {
                skippingValue = true
                continue
            }
            if skippingValue, !token.hasPrefix("-") { continue }
            skippingValue = false
            kept.append(token)
        }
        return kept
    }

    // MARK: Timings

    /// Logs one call's timings (llama-server's `timings` block) to Telemetry as `event`, and into the run log.
    static func logTimings(_ timings: LlamaTimings?, event: String, properties: [String: Any] = [:]) {
        guard let timings else { return }
        var fields = properties
        fields.merge(timings.fields) { _, new in new }
        Telemetry.log(event, properties: fields)
        noteRun(timings, stage: event)
    }

    /// The run log's view of one call's timings (FlowRunCollector: a no-op outside a recorded run).
    static func noteRun(_ timings: LlamaTimings?, stage: String) {
        guard let timings else { return }
        FlowRunCollector.note(stage, [
            "prompt_n": String(timings.promptTokens),
            "cache_n": String(timings.cachedTokens),
            "predicted_n": String(timings.predictedTokens),
            "predicted_per_second": timings.predictedPerSecond.map { String(format: "%.1f", $0) } ?? ""
        ])
    }

    // MARK: Paths and helpers

    static func path(_ url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path
    }

    static func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }

    /// `text` as a JSON string literal, quotes included. Written by hand: JSONSerialization escapes "/".
    static func jsonString(_ text: String) -> String {
        var out = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if scalar.value < 0x20 {
                    out += String(format: "\\u%04x", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return out + "\""
    }
}

/// A llama-server started under the watchdog wrapper, with the pidfile the wrapper writes.
final class WatchedProcess: @unchecked Sendable {
    let process: Process
    let pidfile: URL

    init(process: Process, pidfile: URL) {
        self.process = process
        self.pidfile = pidfile
    }

    /// The llama-server pid the wrapper recorded, once it has written the pidfile.
    func childPid() -> pid_t? {
        guard let data = try? Data(contentsOf: pidfile),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        return SharedLocalLlamaServer.pid(json["childPid"])
    }

    func removePidfile() {
        try? FileManager.default.removeItem(at: pidfile)
    }
}

/// llama-server's `timings` block: in every chat reply, and in the last chunk of a streamed reply.
struct LlamaTimings: Equatable, Sendable {
    let promptTokens: Int
    let cachedTokens: Int
    let predictedTokens: Int
    let predictedPerSecond: Double?

    init?(object: [String: Any]) {
        guard let predicted = (object["predicted_n"] as? NSNumber)?.intValue else { return nil }
        promptTokens = (object["prompt_n"] as? NSNumber)?.intValue ?? 0
        cachedTokens = (object["cache_n"] as? NSNumber)?.intValue ?? 0
        predictedTokens = predicted
        predictedPerSecond = (object["predicted_per_second"] as? NSNumber)?.doubleValue
    }

    static func parse(reply data: Data) -> LlamaTimings? {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let object = json["timings"] as? [String: Any] else { return nil }
        return LlamaTimings(object: object)
    }

    /// Telemetry fields: prompt_n, cache_n, predicted_n and predicted_per_second (one decimal place).
    var fields: [String: Any] {
        var out: [String: Any] = ["prompt_n": promptTokens, "cache_n": cachedTokens, "predicted_n": predictedTokens]
        if let rate = predictedPerSecond {
            out["predicted_per_second"] = (rate * 10).rounded() / 10
        }
        return out
    }
}

/// Which flags a llama-server build knows, read once per binary from its `--help`.
private final class ServerHelpCache: @unchecked Sendable {
    private let lock = NSLock()
    private var draftMTP: [String: Bool] = [:]

    func supportsDraftMTP(_ binary: URL) -> Bool { mentions("draft-mtp", binary: binary) }

    /// True when the binary's `--help` text contains `text`. Asked once per binary and text.
    func mentions(_ text: String, binary: URL) -> Bool {
        let key = binary.path + "\u{0}" + text
        if let known = lock.withLock({ draftMTP[key] }) { return known }
        let known = Self.helpMentions(text, binary: binary)
        lock.withLock { draftMTP[key] = known }
        return known
    }

    private static func helpMentions(_ text: String, binary: URL) -> Bool {
        let process = Process()
        process.executableURL = binary
        process.arguments = ["--help"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do { try process.run() } catch { return false }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self).contains(text)
    }
}
