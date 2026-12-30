import Foundation
import os

/// One user-owned editor backend (Mac llama.cpp worker, or PC Qwen4 Swift over the
/// 18893 bridge) for Mac chat and the three Flow editors.
/// The switch is fixed for the process lifetime. Missing files never select a different model.
/// Backend is chosen with `voice.editorBackend` ("mac" | "swift" | "off"); unset keeps
/// the legacy `voice.qwen4Only` (Mac) / FLOW_QWEN4_TEST behaviour.
enum Qwen4Local {
    enum Backend: String { case mac, swift, off }

    static var backend: Backend {
        if let raw = UserDefaults.standard.string(forKey: "voice.editorBackend"),
           let value = Backend(rawValue: raw) {
            return value
        }
        return legacyEnabled ? .mac : .off
    }

    private static var legacyEnabled: Bool {
        ProcessInfo.processInfo.environment["FLOW_QWEN4_TEST"] == "1"
            || (NSClassFromString("XCTestCase") == nil && UserDefaults.standard.bool(forKey: "voice.qwen4Only"))
    }

    static var enabled: Bool { backend != .off }

    static let swiftBaseURL = "http://127.0.0.1:18893/v1"
    static let swiftModel = "qwen4-35b-a3b-swift"
    /// Flow is started by PURE without it, so the live engine always uses ~/bin/qwen4-flow.
    static let launcher = ProcessInfo.processInfo.environment["FLOW_QWEN4_LAUNCHER"].map { URL(fileURLWithPath: $0) }
        ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("bin/qwen4-flow")
    static let directory = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Qwen4-Flow")
    static var installed: Bool {
        if backend == .swift {
            // The Swift path only needs the shared editor prompts; the PC server is
            // reached per request and may be asleep (a failed request returns nil).
            return FileManager.default.isReadableFile(atPath: profilesPath.path)
        }
        let fm = FileManager.default
        return fm.isExecutableFile(atPath: launcher.path)
            && fm.isExecutableFile(atPath: directory.appendingPathComponent("editor18").path)
            && fm.isExecutableFile(atPath: directory.appendingPathComponent("llama-b13375/llama-server").path)
    }
    static var hasWorker: Bool {
        backend == .swift || miniOn || bigLoaded
    }
    /// HEDI-1's own server is loaded. Mini hands it rewrites over 120 words.
    private static var bigLoaded: Bool {
        FileManager.default.fileExists(atPath: directory.appendingPathComponent("edit.sock").path)
    }
    /// The editor's name on Flow's own cards.
    static var editorName: String { miniOn ? "HEDI-1 Mini" : "Qwen 4" }
    /// The launcher starts it; HEDI-1 stays behind it. Off: rename mini/mini.json.
    static var miniOn: Bool {
        ProcessInfo.processInfo.environment["FLOW_QWEN4_LAUNCHER"] == nil
            && FileManager.default.fileExists(atPath: directory.appendingPathComponent("mini/mini.json").path)
    }
    static var profilesPath: URL {
        // The long-message bench runs a candidate editor with candidate prompts (QWEN_EDIT_PROFILES); read the same
        // file then, so the format settings match. PURE starts Flow without either variable.
        let env = ProcessInfo.processInfo.environment
        if env["FLOW_QWEN4_LAUNCHER"] != nil, let path = env["QWEN_EDIT_PROFILES"] { return URL(fileURLWithPath: path) }
        return directory.appendingPathComponent("profiles18.json")
    }

    /// A string setting from profiles18.json (re-read only when the file changes), e.g. "opt2Format": "items".
    static func profileSetting(_ key: String) -> String? {
        let path = profilesPath.path
        let stamp = (try? FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date) ?? nil
        return settingsCache.withLock { cache in
            if cache.stamp != stamp || cache.values == nil {
                cache.stamp = stamp
                let object = (try? Data(contentsOf: profilesPath))
                    .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
                cache.values = object.compactMapValues { $0 as? String }
            }
            return cache.values?[key]
        }
    }
    private struct SettingsCache: Sendable { var stamp: Date?; var values: [String: String]? }
    private static let settingsCache = OSAllocatedUnfairLock(initialState: SettingsCache())

    static var opt2Items: Bool { enabled && profileSetting("opt2Format") == "items" }

    /// Short label for status UI, e.g.
    static var backendLabel: String {
        switch backend {
        case .swift: return "Qwen 4 Swift (PC)"
        case .mac: return miniOn ? "HEDI-1 Mini" : "Qwen 4 (Mac)"
        case .off: return "Off"
        }
    }
    enum Mode: String { case dictation, opt1, opt2, warm }

    /// Explicit shortcuts can wait through one cold Mac load. Dictation keeps its own deadline.
    static func selectionBudget(_ base: Double, coldMac: Bool) -> Double {
        coldMac ? min(45, base + 22) : base
    }

    static func selectionBudget(for text: String) -> Double {
        selectionBudget(PolishTransaction.shortcutBudgetSeconds(for: text),
                        coldMac: backend == .mac && installed && !bigLoaded
                            && (!miniOn || text.split(whereSeparator: \.isWhitespace).count > 120))
    }

    /// Option+1 now never waits for a cold editor and gives a warm one 2.5 s, plus 0.02 s a word past 40 words for
    /// long selections (the fix list grows with the typos), at most 6 s. `voice.opt1CapSeconds` overrides the 2.5 s
    /// base.
    static func opt1CapSeconds(for text: String) -> Double {
        let set = UserDefaults.standard.double(forKey: "voice.opt1CapSeconds")
        let base = set > 0 ? set : 2.5
        let words = Double(text.split(whereSeparator: \.isWhitespace).count)
        return min(max(base, 6), base + max(0, words - 40) * 0.02)
    }

    // Launch, wake and Fn can all ask for the same cold load. A duplicate
    // launcher queues behind real edits on edit.lock. Share only pending
    // warm-ups, never edits or successful results after the worker can exit.
    struct WarmFlight: Sendable {
        private let pending = OSAllocatedUnfairLock(initialState: Task<Bool, Never>?.none)

        func start(_ load: @escaping @Sendable () async -> Bool) -> Task<Bool, Never> {
            pending.withLock { task in
                if let task { return task }
                let started = Task.detached(priority: .userInitiated) {
                    defer { pending.withLock { $0 = nil } }
                    return await load()
                }
                task = started
                return started
            }
        }
    }

    private static let macWarm = WarmFlight()
    private static let swiftWarm = WarmFlight()

    @discardableResult
    static func warm() -> Task<Bool, Never>? {
        let selected = backend
        guard selected != .off else { return nil }
        // run() checks the executables on a background task, off the key-down path.
        return (selected == .mac ? macWarm : swiftWarm).start {
            guard backend == selected else { return false }
            return await run(.warm, "", deadline: .now + .seconds(45)) != nil
        }
    }

    static func warmForCapture() {
        let began = ContinuousClock.now
        guard let task = warm() else { return }
        if miniOn { return } // its warm request already touches every weight
        Task.detached(priority: .utility) {
            // A cold startup primes its own slots. Only nudge an already-running
            // Mac worker, and only while there is still a head start on speech.
            guard await task.value, began.duration(to: .now) < .seconds(1),
                  backend == .mac, ProcessInfo.processInfo.environment["FLOW_QWEN4_LAUNCHER"] == nil,
                  NSClassFromString("XCTestCase") == nil else { return }
            let job = Process()
            job.executableURL = directory.appendingPathComponent("editor18")
            job.arguments = ["prime"]
            job.standardInput = FileHandle.nullDevice
            job.standardOutput = FileHandle.nullDevice
            job.standardError = FileHandle.nullDevice
            try? job.run()
        }
    }

    /// When the editor last answered; nil when it is not loaded (`editor18 stop` removes the file).
    static var lastUse: Date? {
        (try? FileManager.default.attributesOfItem(atPath: directory.appendingPathComponent(miniOn ? "mini/last-use" : "last-use").path))?[.modificationDate] as? Date
    }

    /// Pulls a resting editor's weights back in with one token. Returns at once; see `SelectionWake`.
    static func wake() {
        guard ProcessInfo.processInfo.environment["FLOW_QWEN4_LAUNCHER"] == nil, NSClassFromString("XCTestCase") == nil else { return }
        if miniOn { warm(); return }
        let job = Process()
        job.executableURL = directory.appendingPathComponent("editor18")
        job.arguments = ["wake"]
        job.standardInput = FileHandle.nullDevice
        job.standardOutput = FileHandle.nullDevice
        job.standardError = FileHandle.nullDevice
        try? job.run()
    }

    static func run(_ mode: Mode, _ text: String, deadline: ContinuousClock.Instant) async -> String? {
        guard installed, !Task.isCancelled, text.count <= 6000, !text.contains("\0"),
              mode == .warm || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let seconds = PromptRefinement.remaining(deadline)
        guard seconds > 0.05 else { return nil }
        if backend == .swift {
            return await runSwift(mode, text, seconds: seconds)
        }
        let job = Process()
        let stdin = Pipe(), stdout = Pipe()
        job.executableURL = launcher
        job.arguments = [mode.rawValue]
        job.standardInput = stdin
        job.standardOutput = stdout
        job.standardError = FileHandle.nullDevice
        let start = ContinuousClock.now
        let result: String? = await DictationDeadline.run(seconds: seconds) {
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    DispatchQueue.global(qos: .userInitiated).async {
                        guard ContinuousClock.now < deadline else { continuation.resume(returning: nil); return }
                        do { try job.run() } catch { continuation.resume(returning: nil); return }
                        if ContinuousClock.now >= deadline, job.isRunning { job.terminate() }
                        try? stdin.fileHandleForWriting.write(contentsOf: Data(text.utf8))
                        try? stdin.fileHandleForWriting.close()
                        let data = stdout.fileHandleForReading.readDataToEndOfFile()
                        job.waitUntilExit()
                        let value = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
                        continuation.resume(returning: job.terminationStatus == 0 ? value : nil)
                    }
                }
            } onCancel: {
                if job.isRunning { job.terminate() }
            }
        } ?? nil
        guard !Task.isCancelled else { return nil }
        let elapsed = start.duration(to: .now).components
        Telemetry.log("qwen4.edit", properties: ["mode":mode.rawValue, "ms":Int(elapsed.seconds*1000 + elapsed.attoseconds/1_000_000_000_000_000), "completed":result != nil])
        if mode == .warm, result != nil { return "ready" }
        guard let result, !result.isEmpty else { return nil }
        return result
    }

    /// Shared editor prompts (system + few-shot) from profiles18.json.
    private static func profileMessages(_ mode: Mode) -> [[String: String]]? {
        guard let data = try? Data(contentsOf: profilesPath),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let raw = object[mode.rawValue] as? [[String: Any]] else { return nil }
        return raw.compactMap { entry in
            guard let role = entry["role"] as? String, let content = entry["content"] as? String else { return nil }
            return ["role": role, "content": content]
        }
    }

    /// Replicates editor18's wrapping so Swift sees the same prompts as the Mac worker:
    /// opt2 wrapped in <draft> (keeping a leading "Requirements:" line outside it),
    /// opt1 bare (profiles18 has bareOpt1 true), dictation raw.
    private static func swiftUserContent(_ mode: Mode, _ text: String) -> (content: String, raw: String) {
        switch mode {
        case .opt2:
            var reqLine: String?
            var raw = text
            if text.hasPrefix("Requirements: "), let nl = text.firstIndex(of: "\n") {
                reqLine = String(text[..<nl])
                raw = String(text[text.index(after: nl)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            let wrapped = (reqLine.map { $0 + "\n" } ?? "") + "<draft>\n" + raw + "\n</draft>"
            return (wrapped.isEmpty ? text : wrapped, raw)
        case .opt1:
            // Selection/vocabulary scaffolding rides in the payload; size the reply
            // from the selection itself like editor18 does.
            if let open = text.range(of: "<selection>"), let close = text.range(of: "</selection>"),
               open.upperBound <= close.lowerBound {
                let inner = String(text[open.upperBound..<close.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                return (text, inner)
            }
            return (text, text)
        default:
            return (text, text)
        }
    }

    private static func runSwift(_ mode: Mode, _ text: String, seconds: Double) async -> String? {
        let start = ContinuousClock.now
        defer {
            let elapsed = start.duration(to: .now).components
            Telemetry.log("qwen4.edit", properties: ["mode": mode.rawValue, "backend": "swift",
                "ms": Int(elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000)])
        }
        guard !Task.isCancelled, seconds > 0.05 else { return nil }
        let session = URLSession(configuration: {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = max(0.1, seconds)
            config.timeoutIntervalForResource = max(0.1, seconds)
            config.requestCachePolicy = .reloadIgnoringLocalCacheData
            return config
        }())
        do {
            if mode == .warm {
                var request = URLRequest(url: URL(string: swiftBaseURL + "/models")!)
                request.httpMethod = "GET"
                _ = try await session.data(for: request)
                return "warm"
            }
            guard var messages = profileMessages(mode) else { return nil }
            let (content, raw) = swiftUserContent(mode, text)
            messages.append(["role": "user", "content": content])
            let body: [String: Any] = [
                "model": swiftModel,
                "messages": messages,
                "temperature": 0,
                "stream": false,
                "max_tokens": min(1800, max(128, raw.count * 2)),
                "chat_template_kwargs": ["enable_thinking": false] as [String: Any],
                "stop": ["</draft>", "</selection>", "\n\nNote:", "\n\nExplanation:"],
            ]
            var request = URLRequest(url: URL(string: swiftBaseURL + "/chat/completions")!)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let choices = object["choices"] as? [[String: Any]],
                  let message = choices.first?["message"] as? [String: Any],
                  let answer = message["content"] as? String else { return nil }
            let value = answer.trimmingCharacters(in: .whitespacesAndNewlines)
            return value.isEmpty ? nil : value
        } catch {
            return nil
        }
    }

    static func accepts(_ text: String, _ answer: String) -> Bool {
        guard PolishIntent.literalTokens(text) == PolishIntent.literalTokens(answer) else { return false }
        let verdict = DictationReferee.cleanup(source: text, output: answer)
        if verdict.guardVerdict.action == .keep, verdict.safety?.action == .keep,
           PolishIntent.scopeKept(text, answer, strict: true) || PolishIntent.spokenScopeKept(text, answer) { return true }
        switch WhisperNowContentGuard.hardTrip(source: text, output: answer) {
        case nil, .number: return HediDraft.appliedCorrection(text, answer)
        default: return false
        }
    }

    static func dictation(_ text: String, seconds: Double) async -> String? {
        // HEDI-1 was trained on straight quotes.
        let text = HediDraft.straight(text)
        guard let answer = await EditAhead.shared.answer(text, seconds: seconds, run: {
            await run(.dictation, text, deadline: .now + .seconds(seconds))
        }) else { return nil }
        let tidied = PauseMarks.undo(answer, source: text)
        guard accepts(text, tidied) else { return nil }
        return tidied
    }
}
