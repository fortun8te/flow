import AVFoundation
import Foundation

/// An optional second recognizer for short drafts already held for review.
enum LocalDictationRecovery {
    private static let decoderLock = NSLock()
    private static let bucketDuration = 0.02

    static func suggest(audio: URL, original: String) -> String? {
        guard decoderLock.try() else { return nil }
        defer { decoderLock.unlock() }

        let files = FileManager.default
        let model = files.homeDirectoryForCurrentUser.appendingPathComponent(
            "Library/Application Support/VOICE/Models/ASR/Whisper-large-v3-turbo/ggml-large-v3-turbo-q5_0.bin"
        )
        guard (try? model.resourceValues(forKeys: [.fileSizeKey]).fileSize) == 574_041_195,
              let ffmpeg = executable("ffmpeg"), let whisper = executable("whisper-cli") else { return nil }
        let deadline = DispatchTime.now() + .seconds(5)
        let directory = files.temporaryDirectory.appendingPathComponent("flow-recovery-\(UUID().uuidString)")
        do {
            try files.createDirectory(at: directory, withIntermediateDirectories: false,
                                      attributes: [.posixPermissions: 0o700])
        } catch { return nil }
        defer { try? files.removeItem(at: directory) }

        let source = directory.appendingPathComponent("source.wav")
        let trimmed = directory.appendingPathComponent("trimmed")
        let slowed = directory.appendingPathComponent("slowed")
        let ffmpegBase = ["-nostdin", "-v", "error", "-protocol_whitelist", "file"]
        let pcm = ["-ac", "1", "-ar", "16000", "-c:a", "pcm_s16le"]
        guard run(ffmpeg, ffmpegBase + ["-i", audio.path, "-t", "4.6"] + pcm + [source.path], by: deadline),
              let onsetTrim = leadingQuietTrim(source) else { return nil }
        let offset = String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), onsetTrim)
        guard run(ffmpeg, ffmpegBase + [
            "-ss", offset, "-i", source.path, "-af", "adelay=120,apad=pad_dur=0.15",
            trimmed.appendingPathExtension("wav").path
        ], by: deadline),
        run(ffmpeg, ffmpegBase + [
            "-i", source.path, "-af", "atempo=0.8,volume=1.4,apad=pad_dur=0.17",
            slowed.appendingPathExtension("wav").path
        ], by: deadline),
        run(whisper, ["-t", "4", "-l", "auto", "-nt", "-oj", "-m", model.path,
                      "-f", trimmed.appendingPathExtension("wav").path, "-of", trimmed.path,
                      "-f", slowed.appendingPathExtension("wav").path, "-of", slowed.path], by: deadline),
        let first = transcript(trimmed), let second = transcript(slowed) else { return nil }
        return agreedSuggestion(first, second, original: original)
    }

    /// Second opinion for a clip the speech gate is about to drop as silent (28 Nov 2026). Quiet speech on the
    /// built-in mic ("Is it all working?" three times in a row, "How are you?", "Hello", a 7 s dictation) measured
    /// under the voiced-time floor and was thrown away, though Parakeet had decoded it. Silence and noise make
    /// recognizers invent different words, so Whisper agreeing with Parakeet means real speech. On 28 dropped
    /// clips this kept every clear one and none of the noise ("Illness fight", "It was": Whisper heard nothing).
    /// Runs only on would-be drops (a few a day), at most ~4 s.
    static func confirmsSpeech(audio: URL, heard: String) -> Bool {
        guard let other = secondOpinion(audio: audio) else { return false }
        return agreesAsSpeech(heard, other)
    }

    static func agreesAsSpeech(_ first: String, _ second: String) -> Bool {
        let a = SpeechPresenceGate.normalize(first).split(separator: " ").map(String.init)
        let b = SpeechPresenceGate.normalize(second).split(separator: " ").map(String.init)
        guard !a.isEmpty, !b.isEmpty else { return false }
        if a == b {
            if a.count >= 2 { return !SpeechPresenceGate.hallucinationPhrases.contains(a.joined(separator: " ")) }
            return a[0].count >= 4 && !SpeechPresenceGate.hallucinationPhrases.contains(a[0])
        }
        // Longest common subsequence of words: "how are we" / "are we", a garbled "is that all treaty perfects it
        // now" / "is it all trudy perfection now" still share most of their words.
        var lcs = [[Int]](repeating: [Int](repeating: 0, count: b.count + 1), count: a.count + 1)
        for i in 0..<a.count { for j in 0..<b.count {
            lcs[i + 1][j + 1] = a[i] == b[j] ? lcs[i][j] + 1 : max(lcs[i][j + 1], lcs[i + 1][j])
        } }
        let common = lcs[a.count][b.count]
        return common >= 3 || (common >= 2 && Double(common) / Double(max(a.count, b.count)) >= 0.6)
    }

    /// 16 kHz mono 16-bit WAV bytes for `samples` (floats in -1...1).
    static func wavData(_ samples: ArraySlice<Float>, sampleRate: Int = 16_000) -> Data {
        var data = Data(capacity: 44 + samples.count * 2)
        func append<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        data.append(contentsOf: Array("RIFF".utf8)); append(UInt32(36 + samples.count * 2))
        data.append(contentsOf: Array("WAVEfmt ".utf8)); append(UInt32(16)); append(UInt16(1)); append(UInt16(1))
        append(UInt32(sampleRate)); append(UInt32(sampleRate * 2)); append(UInt16(2)); append(UInt16(16))
        data.append(contentsOf: Array("data".utf8)); append(UInt32(samples.count * 2))
        for sample in samples { append(Int16(max(-1, min(1, sample)) * 32_767)) }
        return data
    }

    /// `language` is a hint for Whisper ("en", "nl") when the first recognizer's text makes it plain; nil lets
    /// Whisper detect it, which runs its encoder a second time.
    static func secondOpinion(audio: URL, language: String? = nil) -> String? {
        guard decoderLock.try() else { return nil }
        defer { decoderLock.unlock() }
        // Warm server: read and convert in this process. Starting ffmpeg for it cost a process launch on every
        // dictation, on the path the paste waits for.
        if WhisperWarmServer.shared.isRunning,
           let samples = try? TranscriptionService.readSamplesAt16kMono(url: audio), !samples.isEmpty,
           let warm = WhisperWarmServer.shared.transcribe(wavData: wavData(samples.prefix(15 * 16_000)), timeout: 3,
                                                          language: language) {
            return warm
        }
        let files = FileManager.default
        let model = files.homeDirectoryForCurrentUser.appendingPathComponent(
            "Library/Application Support/VOICE/Models/ASR/Whisper-large-v3-turbo/ggml-large-v3-turbo-q5_0.bin"
        )
        guard files.fileExists(atPath: model.path),
              let ffmpeg = executable("ffmpeg"), let whisper = executable("whisper-cli") else { return nil }
        let deadline = DispatchTime.now() + .seconds(4)
        let directory = files.temporaryDirectory.appendingPathComponent("flow-second-\(UUID().uuidString)")
        do {
            try files.createDirectory(at: directory, withIntermediateDirectories: false,
                                      attributes: [.posixPermissions: 0o700])
        } catch { return nil }
        defer { try? files.removeItem(at: directory) }
        let source = directory.appendingPathComponent("source")
        guard run(ffmpeg, ["-nostdin", "-v", "error", "-protocol_whitelist", "file", "-i", audio.path, "-t", "15",
                           "-ac", "1", "-ar", "16000", "-c:a", "pcm_s16le", source.appendingPathExtension("wav").path],
                  by: deadline) else { return nil }
        // The warm server (kept loaded while he dictates) answers in ~1 s; cold whisper-cli is the fallback.
        if let warm = WhisperWarmServer.shared.transcribe(wav: source.appendingPathExtension("wav"), timeout: 3,
                                                          language: language) {
            return warm
        }
        guard run(whisper, ["-t", "4", "-l", language ?? "auto", "-nt", "-oj", "-m", model.path,
                            "-f", source.appendingPathExtension("wav").path, "-of", source.path], by: deadline)
        else { return nil }
        return transcript(source)
    }

    static func agreedSuggestion(_ first: String, _ second: String, original: String) -> String? {
        func words(_ text: String) -> [Substring] {
            text.lowercased().replacingOccurrences(of: "’", with: "'")
                .split { !$0.isLetter && !$0.isNumber && $0 != "'" }
                .filter { $0.contains(where: { $0.isLetter || $0.isNumber }) }
        }
        let firstWords = words(first)
        guard (2...8).contains(firstWords.count), firstWords == words(second),
              firstWords != words(original) else { return nil }
        return first.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func leadingQuietTrim(rms: [Float]) -> TimeInterval? {
        guard let firstAudible = rms.firstIndex(where: { $0 >= 0.007 }), firstAudible >= 20 else { return nil }
        return Double(firstAudible - 15) * bucketDuration
    }

    private static func leadingQuietTrim(_ audio: URL) -> TimeInterval? {
        guard let file = try? AVAudioFile(forReading: audio),
              (1...72_000).contains(file.length),
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                             frameCapacity: AVAudioFrameCount(file.length)),
              (try? file.read(into: buffer)) != nil,
              let samples = buffer.floatChannelData?[0] else { return nil }
        let framesPerBucket = Int(file.processingFormat.sampleRate * bucketDuration)
        let rms = stride(from: 0, to: Int(buffer.frameLength), by: framesPerBucket).map { start in
            let end = min(start + framesPerBucket, Int(buffer.frameLength))
            let energy = (start..<end).reduce(Float(0)) { $0 + samples[$1] * samples[$1] }
            return sqrt(energy / Float(end - start))
        }
        return leadingQuietTrim(rms: rms)
    }

    private struct WhisperOutput: Decodable {
        struct Segment: Decodable { let text: String }
        let transcription: [Segment]
    }

    private static func transcript(_ base: URL) -> String? {
        guard let data = try? Data(contentsOf: base.appendingPathExtension("json")),
              let output = try? JSONDecoder().decode(WhisperOutput.self, from: data) else { return nil }
        return output.transcription.map(\.text).joined(separator: " ")
    }

    private static func executable(_ name: String) -> URL? {
        let files = FileManager.default
        return [files.homeDirectoryForCurrentUser.appendingPathComponent("homebrew/bin"),
                URL(fileURLWithPath: "/opt/homebrew/bin"), URL(fileURLWithPath: "/usr/local/bin")]
            .map { $0.appendingPathComponent(name) }
            .first { files.isExecutableFile(atPath: $0.path) }
    }

    private static func run(_ executable: URL, _ arguments: [String], by deadline: DispatchTime) -> Bool {
        guard DispatchTime.now() < deadline else { return false }
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        do { try process.run() } catch { return false }
        guard finished.wait(timeout: deadline) == .success else {
            process.terminate()
            return false
        }
        return process.terminationStatus == 0
    }
}
