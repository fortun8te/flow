import Foundation
import os

/// A 575 s dictation took 15.7 s to land: 4.0 s of recognition and 10.7 s of cleanup, all after the key came up.
/// The recogniser cuts long audio into pieces of 30 to 35 s at the quietest moment and hears each piece on its own,
/// so a piece that is complete can be heard at once and comes out word for word the same. The same goes for the parts
/// the clean-up works in. Whatever does not match exactly at the end is simply done the usual way.
enum SpeechPieces {
    /// Cohere's own cutting rule (`Engine.split`): 35 s pieces, cut in their last 5 s where 100 ms is quietest.
    static let length = 560_000, tail = 80_000, window = 1_600, hop = 160

    /// Where the piece starting at `start` ends, or nil while more sound could still change that.
    static func end(of start: Int, in samples: [Float]) -> Int? {
        guard start + length < samples.count else { return nil }
        let from = start + length - tail
        var best = Float.infinity, cut = from, offset = 0
        samples.withUnsafeBufferPointer { sound in
            while offset < tail - window {
                var energy: Float = 0
                for index in (from + offset)..<(from + offset + window) { energy += sound[index] * sound[index] }
                energy = (energy / Float(window)).squareRoot()
                if energy < best { best = energy; cut = from + offset }
                offset += window
            }
        }
        return max(start + 1, cut)
    }
}

/// The pieces of one recording that were heard before it ended.
final class SpeechWorkAhead: @unchecked Sendable {
    typealias Hear = @Sendable ([Float], TimeInterval) -> CohereWarmServer.Answer?

    struct Piece: Sendable {
        var range: Range<Int>
        var print: Int
        var text: String
        var words: [ASRWordConfidence]
    }

    private let hear: Hear
    /// A stretch of the recording as the recogniser should get it (`SpeakerSound`). Pieces are cut and compared on the
    /// recording itself, so that is always the same sound.
    private let prepare: @Sendable ([Float], Range<Int>) -> [Float]
    private let lock = NSLock()
    private var pieces: [Piece] = []
    private var gaveUp = false
    /// One request at a time, and the end of the recording waits for the one under way.
    private let work = NSLock()

    init(prepare: @escaping @Sendable ([Float], Range<Int>) -> [Float] = { Array($0[$1]) }, hear: @escaping Hear) {
        self.prepare = prepare
        self.hear = hear
    }

    var heard: [Piece] { lock.withLock { pieces } }

    /// Hears every piece that is complete in the sound so far. Returns true when it heard a new one.
    @discardableResult
    func advance(_ samples: [Float], stopped: () -> Bool = { false }) -> Bool {
        work.lock(); defer { work.unlock() }
        // Quiet recordings are lifted as a whole before recognition, by an amount only known at the end.
        guard !lock.withLock({ gaveUp }), !CohereWarmServer.isQuiet(samples) else { return false }
        var new = false
        while !stopped() {
            let start = heard.last?.range.upperBound ?? 0
            guard let end = SpeechPieces.end(of: start, in: samples) else { break }
            guard let answer = hear(prepare(samples, start..<end), 6), !answer.runaway else {
                lock.withLock { gaveUp = true }
                break
            }
            let piece = Piece(range: start..<end, print: Self.fingerprint(samples, start..<end), text: answer.text,
                              words: Self.shifted(answer.words, by: heard))
            lock.withLock { pieces.append(piece) }
            new = true
        }
        return new
    }

    /// The whole transcript, hearing only what is left. Nil when the pieces are not exactly this sound, or the rest
    /// could not be heard: the caller then sends everything.
    func finish(_ samples: [Float], timeout: (Double) -> TimeInterval) -> CohereWarmServer.Result? {
        work.lock(); defer { work.unlock() }
        let began = CFAbsoluteTimeGetCurrent()
        let done = heard
        guard let last = done.last, last.range.upperBound < samples.count, !CohereWarmServer.isQuiet(samples),
              done.allSatisfy({ Self.fingerprint(samples, $0.range) == $0.print }) else { return nil }
        let rest = prepare(samples, last.range.upperBound..<samples.count)
        guard let answer = hear(rest, timeout(Double(rest.count) / 16_000)), !answer.runaway else { return nil }
        let text = (done.map(\.text) + [answer.text]).filter { !$0.isEmpty }.joined(separator: " ")
        guard !text.isEmpty else { return nil }
        return .init(text: text, words: done.flatMap(\.words) + Self.shifted(answer.words, by: done),
                     milliseconds: (CFAbsoluteTimeGetCurrent() - began) * 1000)
    }

    /// Everything heard so far as one text.
    var text: String { heard.map(\.text).filter { !$0.isEmpty }.joined(separator: " ") }

    /// Word times start where the 10 ms frames of the pieces before end, as the recogniser counts them itself.
    private static func shifted(_ words: [ASRWordConfidence], by before: [Piece]) -> [ASRWordConfidence] {
        let offset = Double(before.reduce(0) { $0 + $1.range.count / SpeechPieces.hop }) * Double(SpeechPieces.hop) / 16_000
        return words.map { word in
            var moved = word
            moved.start = word.start.map { $0 + offset }
            moved.end = word.end.map { $0 + offset }
            return moved
        }
    }

    private static func fingerprint(_ samples: [Float], _ range: Range<Int>) -> Int {
        guard range.upperBound <= samples.count else { return 0 }
        var hasher = Hasher()
        samples.withUnsafeBytes { hasher.combine(bytes: UnsafeRawBufferPointer(rebasing: $0[(range.lowerBound * 4)..<(range.upperBound * 4)])) }
        return hasher.finalize()
    }
}

/// Follows the recordings under way. Costs nothing until one passes 35 s, then a few short bursts a minute.
final class WorkAhead: @unchecked Sendable {
    static let shared = WorkAhead()
    static let enabledKey = "voice.workAhead"
    static var enabled: Bool { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }

    private struct Session { var speech: SpeechWorkAhead; var task: Task<Void, Never> }
    private let lock = NSLock()
    private var sessions: [URL: Session] = [:]

    /// `cleaning`: the finished text will go through the editor, so its complete parts may go there early too.
    func begin(_ url: URL, cleaning: Bool) {
        guard Self.enabled, CohereWarmServer.enabled, CohereWarmServer.nativeInstalled else { return }
        EditAhead.shared.forget()
        let speech = SpeechWorkAhead(prepare: { SpeakerSound.shared.clean(url, $0, $1) },
                                     hear: { CohereWarmServer.shared.ask(samples: $0, timeout: $1) })
        let task = Task.detached(priority: .utility) {
            var wait = Double(SpeechPieces.length) / 16_000 + 0.5
            var still = 0, count = 0
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(wait)) } catch { return }
                // Three hours is the longest recording; a file that stopped growing long ago was abandoned.
                guard let samples = try? TranscriptionService.readRawCaptureCAF(url: url) else { return }
                still = samples.count == count ? still + 1 : 0
                count = samples.count
                guard still < 60 else { return }
                if speech.advance(samples, stopped: { Task.isCancelled }), cleaning, !Task.isCancelled {
                    EditAhead.shared.follow(speech.text)
                }
                let next = (speech.heard.last?.range.upperBound ?? 0) + SpeechPieces.length
                // Still behind (a very quiet start, or a server that is loading): look again in a while.
                wait = next > samples.count ? max(1, Double(next - samples.count) / 16_000 + 0.3) : 10
            }
        }
        lock.withLock {
            // A cancelled recording is never collected. Its sound is not kept here, only a few words.
            for (old, session) in sessions where sessions.count > 3 && old != url { session.task.cancel(); sessions[old] = nil }
            sessions[url] = Session(speech: speech, task: task)
        }
    }

    /// The key is up: nothing new is started, and what was heard is handed over once.
    func collect(_ url: URL) -> SpeechWorkAhead? {
        guard let session = lock.withLock({ sessions.removeValue(forKey: url) }) else { return nil }
        session.task.cancel()
        EditAhead.shared.stop()
        return session.speech.heard.isEmpty ? nil : session.speech
    }
}

/// The editor's answers for parts of a dictation that were complete before it ended, by their exact text. The same
/// text gets the same answer from this editor, and every check still runs on it at the end.
final class EditAhead: @unchecked Sendable {
    static let shared = EditAhead()

    private let lock = NSLock()
    private var answers: [String: Task<String?, Never>] = [:]
    private var asked = Set<String>()
    private var queue: Task<Void, Never>?

    func forget() {
        lock.withLock { answers = [:]; asked = []; queue?.cancel(); queue = nil }
    }

    /// No new parts after this. The one under way finishes, because it is wanted next.
    func stop() { lock.withLock { queue?.cancel(); queue = nil } }

    /// The parts of `heard` that more words cannot change any more: all but the last.
    static func settled(_ heard: String) -> [String] {
        guard let source = HediDraft.source(raw: heard, formatted: heard) else { return [] }
        return DictationLayout.cleanupSections(in: source, limit: HediDraft.sectionLimit).dropLast().map { String(source[$0]) }
    }

    func follow(_ heard: String) {
        let new = lock.withLock { () -> [String] in
            let parts = Self.settled(heard).filter { !asked.contains($0) }
            asked.formUnion(parts)
            return parts
        }
        guard !new.isEmpty else { return }
        lock.withLock {
            let before = queue
            queue = Task.detached(priority: .utility) {
                await before?.value
                for part in new where !Task.isCancelled {
                    // The same steps as the real pass, halves included, so those answers are there too.
                    _ = await HediDraft.clean(part, secondsLeft: { 20 }, rules: { $0 },
                                              model: { text, _ in Task.isCancelled ? nil : await Qwen4Local.dictation(text, seconds: 15) })
                }
            }
        }
    }

    /// The editor's answer for `text`: one that is ready or under way, else a new one. Only while a recording is
    /// being followed are answers kept.
    func answer(_ text: String, seconds: Double, run: @escaping @Sendable () async -> String?) async -> String? {
        let known = lock.withLock { answers[text] }
        if let known {
            let began = CFAbsoluteTimeGetCurrent()
            if let ready = await DictationDeadline.run(seconds: seconds, { await known.value }) ?? nil { return ready }
            guard seconds - (CFAbsoluteTimeGetCurrent() - began) > 0.3 else { return nil }
            return await run()
        }
        guard lock.withLock({ asked.contains(where: { $0 == text || $0.contains(text) }) }) else { return await run() }
        // Its own task: when the recording ends in the middle of it, the final pass picks it up.
        let task = Task.detached(priority: .userInitiated) { await run() }
        lock.withLock { answers[text] = task }
        return await task.value
    }
}
