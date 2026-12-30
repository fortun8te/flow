import Foundation

/// They came from a second, older recogniser that ran seconds behind and heard other words than the ones that were
/// pasted. Now the recogniser that writes the text also hears the last seconds of the recording again and again, about
/// four times a second. It is loaded already, so this takes no extra memory.
final class LiveWords: @unchecked Sendable {
    typealias Hear = @Sendable ([Float]) -> CohereWarmServer.Answer?

    /// Past this many seconds the front of the stretch is settled and left alone, so one look stays short.
    static let longest = 12.0
    /// The newest words can still change, so they are never settled.
    static let open = 3.0
    static let interval = 0.22

    private let hear: Hear
    private(set) var settled = ""
    /// The first sample that is still heard again.
    private(set) var start = 0

    init(hear: @escaping Hear) { self.hear = hear }

    /// `samples`: the recording from `start` on. The whole text so far, or nil when there is nothing to say.
    func take(_ samples: [Float]) -> String? {
        guard samples.count >= 16_000 * 4 / 10, let answer = hear(samples), !answer.runaway else { return nil }
        let text = Self.joined(settled, answer.text)
        let seconds = Double(samples.count) / 16_000
        if seconds > Self.longest, let cut = Self.cut(answer.words, before: seconds - Self.open, must: seconds > Self.longest * 2) {
            settled = Self.joined(settled, answer.words[..<cut.word].map(\.word).joined(separator: " "))
            start += Int(cut.time * 16_000)
        } else if seconds > Self.longest * 2.5, answer.words.isEmpty {
            // A long silence: nothing in it needs hearing again.
            start += samples.count - Int(Self.open * 16_000)
        }
        return text.isEmpty ? nil : text
    }

    /// Where the front can be let go: after the last finished sentence, else in the widest pause.
    static func cut(_ words: [ASRWordConfidence], before limit: Double, must: Bool) -> (word: Int, time: Double)? {
        var best: (word: Int, time: Double, worth: Double)?
        for index in words.indices.dropFirst() {
            guard let ended = words[index - 1].end, let began = words[index].start, began <= limit, began >= ended else { continue }
            let pause = began - ended
            let sentence = words[index - 1].word.last.map { ".?!".contains($0) } ?? false
            guard sentence || pause >= 0.2 || must else { continue }
            let worth = (sentence ? 1 : 0) + min(pause, 1)
            if worth >= (best?.worth ?? -1) { best = (index, ended + pause / 2, worth) }
        }
        return best.map { ($0.word, $0.time) }
    }

    /// What the pill shows.
    static func shown(_ text: String) -> String {
        var text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while let last = text.last, ".,…-?!".contains(last) { text.removeLast() }
        return text
    }

    /// The last few sentences. The pill holds a few words, and the rules over minutes of text, four times a second, kept
    /// the main thread busy. `from` only moves once in a while, so the line does not change at its front all the time.
    static func end(of text: String, from: inout Int) -> String {
        if from > text.count { from = 0 }
        if text.count - from > 600 { from = text.count - 300 }
        guard from > 0 else { return text }
        let rest = text.dropFirst(from)
        return rest.firstIndex(of: " ").map { String(rest[rest.index(after: $0)...]) } ?? String(rest)
    }

    private static func joined(_ a: String, _ b: String) -> String {
        a.isEmpty ? b : b.isEmpty ? a : a + " " + b
    }

    /// Follows one recording until the task is cancelled. `say` gets the text of every look, also when it is the same
    /// again: that is how `LiveSteady` knows a correction is meant.
    static func follow(_ url: URL, say: @escaping @MainActor (String) -> Void) -> Task<Void, Never> {
        Task.detached(priority: .userInitiated) {
            let words = LiveWords { CohereWarmServer.shared.ask(samples: $0, timeout: 1.5, live: true) }
            var heardTo = 0
            while !Task.isCancelled {
                let began = CFAbsoluteTimeGetCurrent()
                let from = words.start
                if let part = try? TranscriptionService.readRawCaptureCAF(url: url, from: from), from + part.count > heardTo {
                    heardTo = from + part.count
                    let text = await Self.offPool { words.take(SpeakerSound.shared.cleanLive(url, part, from: from)) }
                    if Task.isCancelled { return }
                    if let text { await say(text) }
                }
                // On a busy Mac it looks less often, so it never stands in the way of the text itself.
                let took = CFAbsoluteTimeGetCurrent() - began
                do { try await Task.sleep(for: .seconds(max(interval - took, took, 0.1))) } catch { return }
            }
        }
    }

    /// The recogniser is asked with a blocking call, which may not sit on Swift's own few threads.
    private static func offPool<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { done in
            DispatchQueue.global(qos: .userInitiated).async { done.resume(returning: work()) }
        }
    }
}

/// New words are shown at once. A change to words that are on the pill already waits until two looks in a row agree,
/// so a doubt is never shown, and older words keep their commas. The text that is pasted is not touched by this.
struct LiveSteady {
    private(set) var text = ""
    private var before: [Substring] = []
    private var waited = 0

    struct Match { var old: Int; var new: Int; var added: Int }

    static func key(_ word: Substring) -> String {
        let bare = word.lowercased().filter { $0.isLetter || $0.isNumber }
        return bare.isEmpty ? String(word) : bare
    }

    /// `old` and `new` are the number of words up to and with the last one both have. A word at the end that is heard
    /// differently is a correction and not a new word.
    static func match(_ old: [Substring], _ new: [Substring]) -> Match {
        let a = old.map(key), b = new.map(key)
        var gone = Set<Int>(), came = Set<Int>()
        for change in b.difference(from: a) {
            switch change {
            case .remove(let at, _, _): gone.insert(at)
            case .insert(let at, _, _): came.insert(at)
            }
        }
        let i = (a.indices.last { !gone.contains($0) } ?? -1) + 1, j = (b.indices.last { !came.contains($0) } ?? -1) + 1
        return Match(old: i, new: j, added: min(b.count, j + a.count - i))
    }

    mutating func take(_ next: String) -> String {
        let new = next.split(separator: " "), shown = text.split(separator: " "), last = before
        before = new
        guard !new.isEmpty else { return text }
        guard !shown.isEmpty else {
            // The first half second is often heard as something else entirely.
            if new.count >= 3 || last.first.map(Self.key) == Self.key(new[0]) { text = next }
            return text
        }
        let same = zip(shown, new).prefix { Self.key($0.0) == Self.key($0.1) }.count
        let agreed = zip(last, new).prefix { Self.key($0.0) == Self.key($0.1) }.count
        var words: [Substring]
        if same == shown.count || (same == shown.count - 1 && new.count >= shown.count) {
            words = new
            waited = 0
        } else if agreed > same || (new.count == same && last.count == same) || waited >= 3 {
            words = new
            waited = 0
        } else {
            waited += 1
            let match = Self.match(shown, new)
            guard match.old == shown.count, match.new > 0, match.new < new.count else { return text }
            text = (shown + new[match.new...]).joined(separator: " ")
            return text
        }
        // Commas and capitals come and go for seconds. Only the last two words still get theirs: "weird" becomes "weird."
        // when the next sentence starts.
        for at in 0..<min(same, max(0, shown.count - 2)) { words[at] = shown[at] }
        text = words.joined(separator: " ")
        return text
    }
}
