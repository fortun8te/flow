import XCTest
@testable import Voice

/// Opt-in replay of saved clips through the real loader and `TranscriptionService.transcribeFile`, for any
/// model in the catalog. Skipped unless the environment names a manifest, so the normal test run never loads
/// a speech model.
///
///     FLOW_ASR_REPLAY=/path/manifest.jsonl FLOW_ASR_MODEL=parakeet-unified FLOW_ASR_REPLAY_OUT=/path/out.jsonl \
///         swift test --filter SpeechModelReplayTests
///
/// The manifest has one JSON object per line with "id" and "audio" (see `bench/asr`). The output has the same
/// shape as `asrbench`, so `bench/asr/score.py` reads both.
final class SpeechModelReplayTests: XCTestCase {
    private struct Clip: Decodable { let id: String; let audio: String }
    private struct Word: Encodable { let word: String; let confidence: Float }
    private struct Row: Encodable {
        let id: String; let text: String; let ms: Double; let seconds: Double; let words: [Word]
    }

    func testCatalogListsParakeetUnifiedAsEnglishOnly() {
        let model = SpeechModelCatalog.descriptor(for: .parakeetUnified)
        XCTAssertEqual(model.name, "Parakeet Unified")
        XCTAssertTrue(model.languages.isEnglishOnly)
        XCTAssertTrue(SpeechModelCatalog.models().contains { $0.id == .parakeetUnified })
        // The default stays what it was: a new model is never switched on by being added.
        XCTAssertEqual(SpeechModelCatalog.defaultID, .parakeetV3)
    }

    func testUnifiedArtifactsNeedEveryBundleAndTheVocabulary() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("unified-\(UUID().uuidString)")
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        XCTAssertFalse(SpeechModelLoader.unifiedArtifactsPresent(in: directory))
        for bundle in SpeechModelLoader.unifiedComponents {
            let folder = directory.appendingPathComponent(bundle)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data().write(to: folder.appendingPathComponent("coremldata.bin"))
        }
        // Bundles without the vocabulary are not a usable model.
        XCTAssertFalse(SpeechModelLoader.unifiedArtifactsPresent(in: directory))
        try Data("{}".utf8).write(to: directory.appendingPathComponent("vocab.json"))
        XCTAssertTrue(SpeechModelLoader.unifiedArtifactsPresent(in: directory))
        try FileManager.default.removeItem(at: directory.appendingPathComponent(SpeechModelLoader.unifiedComponents[0]))
        XCTAssertFalse(SpeechModelLoader.unifiedArtifactsPresent(in: directory))
    }

    @MainActor
    func testReplaySavedClipsThroughTheSelectedModel() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let manifestPath = environment["FLOW_ASR_REPLAY"], let outPath = environment["FLOW_ASR_REPLAY_OUT"],
              let model = SpeechModelID(rawValue: environment["FLOW_ASR_MODEL"] ?? "") else {
            throw XCTSkip("Set FLOW_ASR_REPLAY, FLOW_ASR_MODEL and FLOW_ASR_REPLAY_OUT to replay saved clips.")
        }
        let descriptor = SpeechModelCatalog.descriptor(for: model)
        guard SpeechModelLoader.artifactsPresent(descriptor) else { throw XCTSkip("\(model.rawValue) is not installed.") }
        let limit = Int(environment["FLOW_ASR_REPLAY_LIMIT"] ?? "") ?? Int.max
        let clips = try String(contentsOfFile: manifestPath, encoding: .utf8).split(separator: "\n").prefix(limit)
            .compactMap { try? JSONDecoder().decode(Clip.self, from: Data($0.utf8)) }
        XCTAssertFalse(clips.isEmpty)

        let transcription = TranscriptionService()
        // Boosting needs its own model and the user's dictionary; the replay measures the recognizer alone.
        transcription.vocabularyBoostOverride = false
        let prepared = try await SpeechModelLoader.prepare(descriptor)
        XCTAssertTrue(transcription.installPreparedModel(prepared))
        XCTAssertEqual(transcription.activeModelID, model)

        FileManager.default.createFile(atPath: outPath, contents: nil, attributes: [.posixPermissions: 0o600])
        let out = try XCTUnwrap(FileHandle(forWritingAtPath: outPath))
        defer { try? out.close() }
        var empty = 0, withWordScores = 0
        for clip in clips {
            let url = URL(fileURLWithPath: clip.audio)
            let seconds = (try? TranscriptionService.readSamplesAt16kMono(url: url)).map { Double($0.count) / 16_000 } ?? 0
            let started = CFAbsoluteTimeGetCurrent()
            let segments = try await transcription.transcribeFile(url: url)
            let ms = (CFAbsoluteTimeGetCurrent() - started) * 1000
            let text = segments.map(\.text).joined(separator: " ")
            let words = segments.flatMap { $0.wordConfidences ?? [] }.map { Word(word: $0.word, confidence: $0.confidence) }
            if text.isEmpty { empty += 1 }
            if !words.isEmpty { withWordScores += 1 }
            out.write(try JSONEncoder().encode(Row(id: clip.id, text: text, ms: ms, seconds: seconds, words: words)))
            out.write(Data("\n".utf8))
        }
        // Every clip in a replay set holds speech, and the pipeline downstream relies on per-word scores.
        XCTAssertLessThanOrEqual(empty, clips.count / 20, "\(empty) of \(clips.count) clips came back empty")
        XCTAssertGreaterThanOrEqual(withWordScores, clips.count - empty, "word scores missing")
    }
}
