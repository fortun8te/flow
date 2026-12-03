import AVFoundation
import CoreML
import Darwin
import FluidAudio
import Foundation

// asrbench <model> <manifest.jsonl> <out.jsonl> [--limit N] [--language English]
//
// model:  v3 | ultra | redux | phonon2 | phonon25 | bark3 | bark3clean | tdtctc110m
//         local:<dir>        a v3-contract Core ML folder already on disk (for example Fluid Speech Pro)
//         unified            Parakeet Unified 0.6B (English, punctuation and capitals)
//         nemotron[-en|-nl]  Nemotron Unified ASR 0.6B (25 European languages; language auto or named)
//         lfm3               LFM3-Audio-2B (offline ASR)
// manifest: one JSON object per line with "id" and "audio" (a 16 kHz mono WAV path). Other keys are ignored.
// out: one JSON object per line: id, text, ms (decode time), seconds (audio length).
//
// Decode time excludes file reading and model loading. One short warm-up call runs before the first clip.

struct Clip: Decodable { let id: String; let audio: String }
struct Word: Encodable { let word: String; let confidence: Float }
struct Row: Encodable {
    let id: String; let text: String; let ms: Double; let seconds: Double; let error: String?
    /// Per-word confidence (the lowest of the word's pieces), when the recognizer reports token scores.
    let words: [Word]?
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(2)
}

func samples(_ path: String) throws -> [Float] {
    try AudioConverter().resampleAudioFile(URL(fileURLWithPath: path))
}

let args = CommandLine.arguments
guard args.count >= 4 else { fail("usage: asrbench <model> <manifest.jsonl> <out.jsonl> [--limit N] [--language NAME]") }
let model = args[1]
var limit = Int.max
var language: String? = "English"
var index = 4
while index < args.count {
    let flag = args[index]
    guard index + 1 < args.count else { fail("missing value for \(flag)") }
    let value = args[index + 1]
    switch flag {
    case "--limit":
        guard let count = Int(value), count > 0 else { fail("--limit must be a positive integer") }
        limit = count
    case "--language":
        language = value == "auto" ? nil : value
    default:
        fail("unknown option \(flag)")
    }
    index += 2
}

guard let manifest = try? String(contentsOfFile: args[2], encoding: .utf8) else { fail("cannot read manifest") }
let decoder = JSONDecoder()
let clips: [Clip] = manifest.split(whereSeparator: \.isNewline).prefix(limit).enumerated().map { index, line in
    guard let clip = try? decoder.decode(Clip.self, from: Data(line.utf8)),
          !clip.id.isEmpty, !clip.audio.isEmpty else { fail("invalid clip on manifest row \(index + 1)") }
    return clip
}
guard !clips.isEmpty else { fail("no clips in manifest") }
guard Set(clips.map(\.id)).count == clips.count else { fail("duplicate clip IDs") }

typealias Transcriber = ([Float]) async throws -> (String, [Word]?)

/// Words from the decoder's pieces, each with the lowest confidence of its pieces. Same grouping as Flow's
/// `TranscriptionService.wordConfidences`.
func words(from timings: [TokenTiming]?) -> [Word]? {
    guard let timings, !timings.isEmpty else { return nil }
    var out: [Word] = []
    var current = "", low: Float = 1
    func flush() {
        let word = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if !word.isEmpty { out.append(Word(word: word, confidence: (low * 1000).rounded() / 1000)) }
        current = ""; low = 1
    }
    for timing in timings {
        let piece = timing.token
        if piece.hasPrefix("\u{2581}") || piece.first?.isWhitespace == true { flush() }
        current += piece.drop(while: { $0 == "\u{2581}" || $0.isWhitespace })
        if timing.confidence.isFinite, (0...1).contains(timing.confidence) { low = min(low, timing.confidence) }
    }
    flush()
    return out.isEmpty ? nil : out
}

func tdt(_ models: AsrModels) async throws -> Transcriber {
    let manager = AsrManager(config: .default)
    try await manager.loadModels(models)
    let layers = await manager.decoderLayerCount
    return { audio in
        var state = TdtDecoderState.make(decoderLayers: layers)
        let result = try await manager.transcribe(audio, decoderState: &state, language: nil)
        return (result.text, words(from: result.tokenTimings))
    }
}

/// Older v3-contract folders ship `JointDecision.mlmodelc` (no "v3" suffix). Loaded the way Flow loads them.
func legacyV3(_ directory: URL) throws -> AsrModels {
    let bytes = try Data(contentsOf: directory.appendingPathComponent("parakeet_vocab.json"))
    guard let raw = try JSONSerialization.jsonObject(with: bytes) as? [String: String] else { fail("bad vocabulary") }
    let vocabulary = Dictionary(uniqueKeysWithValues: raw.compactMap { key, value in Int(key).map { ($0, value) } })
    func component(_ name: String, units: MLComputeUnits = .cpuAndNeuralEngine) throws -> MLModel {
        let config = MLModelConfiguration()
        config.computeUnits = units
        return try MLModel(contentsOf: directory.appendingPathComponent(name), configuration: config)
    }
    let config = MLModelConfiguration()
    config.computeUnits = .cpuAndNeuralEngine
    return AsrModels(encoder: try component("Encoder.mlmodelc"),
                     preprocessor: try component("Preprocessor.mlmodelc", units: .cpuOnly),
                     decoder: try component("Decoder.mlmodelc"), joint: try component("JointDecision.mlmodelc"),
                     configuration: config, vocabulary: vocabulary, version: .v3)
}

func makeTranscriber(model: String, language: String?) async throws -> Transcriber {
    let versions: [String: AsrModelVersion] = [
        "v3": .v3, "ultra": .ultra, "redux": .redux, "phonon2": .phonon2, "phonon25": .phonon25,
        "bark3": .bark3, "bark3clean": .bark3Clean, "tdtctc110m": .tdtCtc110m,
    ]
    if let version = versions[model] {
        return try await tdt(try await AsrModels.downloadAndLoad(version: version))
    }
    if model.hasPrefix("local:") {
        let directory = URL(fileURLWithPath: String(model.dropFirst(6)), isDirectory: true)
        if FileManager.default.fileExists(atPath: directory.appendingPathComponent("JointDecisionv3.mlmodelc").path) {
            return try await tdt(try AsrModels.loadLocal(from: directory, version: .v3,
                                                        encoderComputeUnits: .cpuAndNeuralEngine))
        }
        return try await tdt(try legacyV3(directory))
    }
    if model == "unified" {
        let manager = UnifiedAsrManager()
        try await manager.loadModels()
        return { audio in
            let result = try await manager.transcribeDetailed(audio)
            return (result.text, words(from: result.tokenTimings))
        }
    }
    if model.hasPrefix("nemotron") {
        // nemotron (language auto), nemotron-en, nemotron-nl: Nemotron Unified ASR 0.6B, 25 European languages.
        let code = model.split(separator: "-").dropFirst().first.map(String.init) ?? "auto"
        guard let prompt = NemotronUnifiedLanguage(rawValue: code) else { fail("unknown language \(code)") }
        let manager = UnifiedAsrManager(config: UnifiedConfig(family: .nemotronMultilingual(prompt)),
                                        encoderPrecision: .fp16)
        try await manager.loadModels()
        return { audio in
            let result = try await manager.transcribeDetailed(audio)
            return (result.text, words(from: result.tokenTimings))
        }
    }
    if model == "lfm3" {
        let manager = try await LFM3AudioManager.downloadAndLoad(includeSpeech: false)
        let hint = language
        return { audio in (try await manager.transcribe(audio, language: hint).text, nil) }
    }
    fail("unknown model \(model)")
}

// Reserve a fresh, private output file. A partial result after interruption stays available for inspection.
let descriptor = open(args[3], O_WRONLY | O_CREAT | O_EXCL, 0o600)
guard descriptor >= 0 else { fail("cannot create output file: \(String(cString: strerror(errno)))") }
let out = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
let clock = ContinuousClock()
let loadStart = clock.now
func seconds(since start: ContinuousClock.Instant) -> Double {
    let parts = start.duration(to: clock.now).components
    return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
}
let transcribe = try await makeTranscriber(model: model, language: language)
_ = try? await transcribe([Float](repeating: 0, count: 16_000))
FileHandle.standardError.write(Data(String(format: "loaded %@ in %.1f s, %d clips\n", model,
                                           seconds(since: loadStart), clips.count).utf8))

let encoder = JSONEncoder()
var audioSeconds = 0.0, decodeSeconds = 0.0
for clip in clips {
    var row: Row
    do {
        let audio = try samples(clip.audio)
        guard !audio.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        let duration = Double(audio.count) / 16_000
        let start = clock.now
        let (text, wordScores) = try await transcribe(audio)
        let elapsed = seconds(since: start)
        audioSeconds += duration
        decodeSeconds += elapsed
        row = Row(id: clip.id, text: text, ms: elapsed * 1000, seconds: duration, error: nil, words: wordScores)
    } catch {
        row = Row(id: clip.id, text: "", ms: 0, seconds: 0, error: String(describing: error), words: nil)
    }
    try out.write(contentsOf: encoder.encode(row) + Data("\n".utf8))
}
try out.close()
FileHandle.standardError.write(Data(String(format: "done: %.0f s audio in %.1f s (RTFx %.1f)\n", audioSeconds,
                                           decodeSeconds, decodeSeconds > 0 ? audioSeconds / decodeSeconds : 0).utf8))
