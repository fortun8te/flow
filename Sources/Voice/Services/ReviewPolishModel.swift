import Foundation

/// Local copy editor for longer selections. Its llama-server is the shared one for these weights (SharedLocalLlamaServer),
/// kept warm for 45 s after its last use, or for as long as another client needs it.
actor ReviewPolishModel {
    static let shared = ReviewPolishModel()

    /// This client's name in SharedLocalLlamaServer.
    static let role = "review"
    private static let idleLifetimeSeconds: Double = 45

    /// One edit at a time: a second one is refused with `busy`. A cancelled caller keeps the lease until its request ends.
    private let lease = ModelWorkLease()

    private let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: configuration)
    }()

    nonisolated static var modelFile: URL? {
        installedModel("qwen35-4b-instruct-q4_k_m.gguf", bytes: 2_740_937_888)
    }

    nonisolated static let ornithFileName = "Ornith-1.5-9B-Q4_K_M.gguf"

    nonisolated static var ornithModelFile: URL? {
        installedModel(ornithFileName, bytes: 5_780_090_816)
    }

    nonisolated static var detailedModelFile: URL? {
        ornithModelFile ?? installedModel("Qwen3.5-9B-Q4_K_M.gguf", bytes: 5_680_522_464)
    }

    /// Dedicated MLX-DSpark OpenAI-compatible server shim (`flow-mlx-server`), if installed.
    nonisolated static func mlxServerBinary() -> URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let candidate = home.appendingPathComponent("Library/Application Support/VOICE/Runtimes/mlx-dspark/flow-mlx-server")
        return FileManager.default.isExecutableFile(atPath: candidate.path) ? candidate : nil
    }

    /// First installed MiniCPM5-15B-A2.5B 4-bit MLX checkpoint directory.
    nonisolated static var miniCPM5ModelDirectory: URL? {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        let modelsRoot = WhisperNowTunedPolisher.modelDirectory.deletingLastPathComponent()
        var candidates: [URL] = [
            modelsRoot.appendingPathComponent("MiniCPM5/MiniCPM5-15B-A2.5B-MLX", isDirectory: true),
        ]
        let hfSnaps = home.appendingPathComponent(".cache/huggingface/hub/models--openbmb--MiniCPM5-15B-A2.5B-MLX/snapshots", isDirectory: true)
        if let entries = try? fm.contentsOfDirectory(at: hfSnaps, includingPropertiesForKeys: nil) {
            candidates.append(contentsOf: entries.sorted { $0.lastPathComponent > $1.lastPathComponent })
        }
        for dir in candidates where SharedLocalLlamaServer.isMLXModel(dir) {
            if let bytes = SharedLocalLlamaServer.modelWeightBytes(at: dir.path), bytes > 1_000_000_000 {
                return dir
            }
        }
        return nil
    }

    /// Picks the right local server executable for `model` (`flow-mlx-server` for MLX directories, else `llama-server`).
    nonisolated static func serverBinary(for model: URL) -> URL? {
        if SharedLocalLlamaServer.isMLXModel(model) {
            return mlxServerBinary()
        }
        return WhisperNowTunedPolisher.serverBinary()
    }

    /// Opt+1's typing-repair model: honors `voice.typingModel` ("minicpm5", "typing1", "ornith"),
    /// falling back cleanly to Ornith 1.5 9B Q4_K_M or Qwen3.5-9B.
    nonisolated static var typoFixModelFile: URL? {
        let choice = UserDefaults.standard.string(forKey: "voice.typingModel")
        if choice == "typing1", let own = ownTypingModelFile { return own }
        if choice == "minicpm5", mlxServerBinary() != nil, let minicpm = miniCPM5ModelDirectory { return minicpm }
        // 4-bit: the 8-bit build (9.8 GB) ran at ~9 tok/s on this 32 GB Mac next to the dictation model and
        // timed out on long messages (22 Nov 2026). Q4_K_M is about twice as fast with near-identical edits.
        return installedModel(ornithFileName, bytes: 5_780_090_816) ?? detailedModelFile
    }

    nonisolated static var ownTypingModelFile: URL? {
        let path = WhisperNowTunedPolisher.modelDirectory.deletingLastPathComponent()
            .appendingPathComponent("Typing1", isDirectory: true).appendingPathComponent("typing1-Q8_0.gguf")
        return FileManager.default.fileExists(atPath: path.path) ? path : nil
    }

    private nonisolated static func installedModel(_ name: String, bytes: Int64) -> URL? {
        let path = WhisperNowTunedPolisher.modelDirectory.deletingLastPathComponent()
            .appendingPathComponent("PolishReview", isDirectory: true).appendingPathComponent(name)
        guard let size = (try? FileManager.default.attributesOfItem(atPath: path.path))?[.size] as? NSNumber,
              size.int64Value == bytes else { return nil }
        return path
    }

    func edit(_ source: String, instruction: String, delimitDraft: Bool, timeout: TimeInterval = 14,
              modelFile: URL? = ReviewPolishModel.modelFile,
              example: (draft: String, edit: String)? = nil,
              onlyIfWarm: Bool = false,
              deadline: ContinuousClock.Instant? = nil) async throws -> WhisperNowTunedPolisher.Reply {
        guard let token = lease.claim() else { throw WhisperNowTunedPolisher.Failure.busy }
        defer { lease.release(token) }
        guard S1MiniPolisher.validateInput(source, maximumCharacters: PolishTransaction.maxCharacters) == nil else {
            throw WhisperNowTunedPolisher.Failure.invalidInput
        }
        try Task.checkCancellation()
        guard let model = modelFile, let binary = Self.serverBinary(for: model) else {
            throw WhisperNowTunedPolisher.Failure.modelMissing
        }
        let port = try await endpoint(binary: binary, model: model, onlyIfWarm: onlyIfWarm, deadline: deadline)
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/chat/completions")!)
        request.httpMethod = "POST"
        if let deadline {
            let remaining = ContinuousClock.now.duration(to: deadline).components
            let seconds = Double(remaining.seconds) + Double(remaining.attoseconds) / 1e18
            guard seconds >= 0.25 else { throw WhisperNowTunedPolisher.Failure.timeout }
            request.timeoutInterval = min(timeout, seconds)
        } else {
            request.timeoutInterval = timeout
        }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let draft = delimitDraft ? "<draft>\n" + source + "\n</draft>" : source
        var messages = [["role": "system", "content": instruction]]
        if let example {
            messages.append(["role": "user", "content": example.draft])
            messages.append(["role": "assistant", "content": example.edit])
        }
        messages.append(["role": "user", "content": draft])
        let words = source.split(whereSeparator: \.isWhitespace).count
        let outputBudget = max(96, words * 4, source.utf8.count / 2 + 32)
        let body: [String: Any] = [
            "messages": messages,
            "temperature": 0, "repeat_penalty": 1.0,
            "max_tokens": min(3_500, outputBudget),
            // The shared slots reuse the prompt prefix (the instruction and example are the same on every edit).
            "cache_prompt": true, "chat_template_kwargs": ["enable_thinking": false]
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await session.data(for: request)
        try Task.checkCancellation()
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw WhisperNowTunedPolisher.Failure.httpError }
        SharedLocalLlamaServer.logTimings(LlamaTimings.parse(reply: data), event: "review.timings",
                                          properties: ["words": words])
        return try WhisperNowTunedPolisher.parseReply(data)
    }

    /// The port of the shared server for `model`: ready now (`onlyIfWarm`), or started within the caller's deadline
    /// (at most 9 s, as before). A start another client began is joined, not repeated.
    private func endpoint(binary: URL, model: URL, onlyIfWarm: Bool,
                          deadline: ContinuousClock.Instant?) async throws -> Int {
        if onlyIfWarm {
            guard let port = await SharedLocalLlamaServer.shared.readyPort(binary: binary, model: model, role: Self.role,
                                                                           idleSeconds: Self.idleLifetimeSeconds) else {
                throw WhisperNowTunedPolisher.Failure.notReady
            }
            return port
        }
        var seconds = 9.0
        if let deadline {
            let remaining = ContinuousClock.now.duration(to: deadline).components
            seconds = min(seconds, Double(remaining.seconds) + Double(remaining.attoseconds) / 1e18)
        }
        guard seconds >= 0.25 else { throw WhisperNowTunedPolisher.Failure.timeout }
        let outcome = await DictationDeadline.run(seconds: seconds) {
            await SharedLocalLlamaServer.shared.acquire(binary: binary, model: model, role: Self.role,
                                                        idleSeconds: Self.idleLifetimeSeconds)
        }
        switch outcome {
        case .success(let endpoint)?:
            return endpoint.port
        case .failure(let failure)?:
            throw Self.error(for: failure)
        case nil:
            throw WhisperNowTunedPolisher.Failure.timeout
        }
    }

    private static func error(for failure: SharedLocalLlamaServer.Failure) -> WhisperNowTunedPolisher.Failure {
        switch failure {
        case .binaryMissing: return .serverMissing
        case .modelMissing: return .modelMissing
        case .lowMemory, .startFailed: return .startFailed
        case .cancelled: return .cancelled
        }
    }
}
