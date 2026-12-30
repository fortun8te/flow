import Foundation

/// Whisper runs beside the cleanup model, only for short dictations that have an unsure word, and holds no memory
/// between dictations. Only unsure words that line up one to one are swapped; every word Parakeet was sure of stays,
/// so Whisper can never rewrite the sentence.
enum ShortClipSecondOpinion {
    static let enabledKey = "voice.shortClipSecondOpinion"
    /// Short dictations: any word under 95% sure.
    static let shortSeconds = 4.0, shortWords = 8, shortUnsure: Float = 0.95
    static let longSeconds = 25.0, longUnsure: Float = 0.6

    /// Whisper's answer, filled in from its own task; read without waiting.
    final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private let started = CFAbsoluteTimeGetCurrent()
        private var done = false, text: String?, ms = -1, source = "none"
        func finish(_ value: String?, engine: String = "whisper") {
            lock.withLock {
                text = value; done = true; source = engine
                ms = Int((CFAbsoluteTimeGetCurrent() - started) * 1000)
            }
        }
        /// Which recognizer answered: "unified", "whisper", or "none" while still waiting.
        func waitForResult(seconds: Double) async {
            let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
            while !isDone && !Task.isCancelled {
                let remaining = ContinuousClock.now.duration(to: deadline)
                guard remaining > .zero else { return }
                do { try await Task.sleep(for: min(remaining, .milliseconds(10))) }
                catch { return }
            }
        }

        var engine: String { lock.withLock { source } }
        var isDone: Bool { lock.withLock { done } }
        var result: String? { lock.withLock { text } }
        var elapsedMs: Int { lock.withLock { ms } }
    }

    static var enabled: Bool { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }

    private static func threshold(words: Int) -> Float { words <= shortWords ? shortUnsure : longUnsure }

    static func wanted(duration: Double, words: [ASRWordConfidence]) -> Bool {
        guard enabled, duration > 0, duration <= longSeconds, !words.isEmpty else { return false }
        let limit = duration <= shortSeconds && words.count <= shortWords ? shortUnsure : longUnsure
        guard words.contains(where: { $0.confidence < limit }) else { return false }
        // Only a unique, replaceable word can be changed by swaps(). Cohere
        // supplies confidence 1, so it returns before normalizing any words.
        let keys = words.map { key($0.word) }
        let counts = keys.reduce(into: [String: Int]()) { $0[$1, default: 0] += 1 }
        return words.indices.contains { i in
            words[i].confidence < limit && counts[keys[i]] == 1 && canReplace(keys[i])
        }
    }

    /// The most common English words. A transcript made mostly of these is English.
    private static let englishMarkers: Set<String> = [
        "the", "a", "and", "i", "you", "that", "is", "it", "to", "of", "this", "so", "for", "we", "do", "in", "on",
        "not", "can", "have", "be", "with", "just", "like", "what", "if", "but", "are", "yes", "no", "my", "your",
        "it's", "i'm", "don't", "that's", "was", "how", "there", "they", "make", "sure", "also", "should", "would",
    ]
    /// Dutch words that are not also English ones. One of these keeps the hint off.
    private static let dutchMarkers: Set<String> = [
        "het", "een", "ik", "je", "dat", "niet", "maar", "ook", "wel", "naar", "voor", "zijn", "nog", "wat", "hij",
        "ze", "ja", "nee", "dit", "moet", "heb", "hebt", "heeft", "echt", "gewoon", "dus", "omdat", "hoe", "waar",
        "goed", "kan", "weet", "doen", "gaan", "wij", "jij", "mij", "zo", "weer",
    ]

    /// "en" when the first recognizer's words are plainly English, else nil (Whisper then detects the language
    /// itself, at the cost of a second encoder run). Mixed Dutch and English stays nil. A wrong hint is safe:
    /// Whisper's words then differ from Parakeet's and `swaps` returns nothing.
    static func languageHint(words: [ASRWordConfidence]) -> String? {
        let keys = words.map { key($0.word) }.filter { !$0.isEmpty }
        guard !keys.isEmpty, !keys.contains(where: dutchMarkers.contains) else { return nil }
        let english = keys.filter(englishMarkers.contains).count
        return english >= max(1, (keys.count + 5) / 6) ? "en" : nil
    }

    /// How long the paste may still wait for Whisper once cleanup has finished. In a short dictation one wrong word
    /// is most of the message, so it gets a little longer; a long one is not held up for a single word.
    static func waitAfterCleanup(duration: Double, wordCount: Int) -> Double {
        duration <= shortSeconds && wordCount <= shortWords ? shortWait : longWait
    }
    static let shortWait = 0.35, longWait = 0.12

    private static func key(_ w: String) -> String {
        w.lowercased().replacingOccurrences(of: "’", with: "'").filter { $0.isLetter || $0.isNumber || $0 == "'" }
    }

    // A second opinion comes after the meaning checks. Never let it reverse a
    // decision or silently replace a spoken quantity.
    private static let protectedWords: Set<String> = [
        "yes", "no", "not", "never", "without", "cannot", "dont", "cant", "wont", "none",
        "zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten",
        "eleven", "twelve", "thirteen", "fourteen", "fifteen", "sixteen", "seventeen", "eighteen",
        "nineteen", "twenty", "thirty", "forty", "fifty", "sixty", "seventy", "eighty", "ninety",
        "hundred", "thousand", "million", "billion", "half", "double", "percent"
    ]

    private static func canReplace(_ token: String) -> Bool {
        !token.isEmpty && !token.contains(where: \.isNumber)
            && !protectedWords.contains(token) && !token.hasSuffix("n't")
    }

    /// (heard, better) pairs: unsure Parakeet words that Whisper heard as one different word in the same place.
    static func swaps(parakeet: [ASRWordConfidence], whisper: String) -> [(String, String)] {
        let p = parakeet.map { (key($0.word), $0.confidence) }.filter { !$0.0.isEmpty }
        let w = whisper.split(whereSeparator: { $0.isWhitespace }).map { key(String($0)) }.filter { !$0.isEmpty }
        guard !p.isEmpty, !w.isEmpty else { return [] }
        let unsure = threshold(words: p.count)
        // Longest common subsequence: agreeing words anchor, the blocks between them are compared.
        let n = p.count, m = w.count
        var lcs = [[Int]](repeating: [Int](repeating: 0, count: m + 1), count: n + 1)
        for i in stride(from: n - 1, through: 0, by: -1) {
            for j in stride(from: m - 1, through: 0, by: -1) {
                lcs[i][j] = p[i].0 == w[j] ? lcs[i + 1][j + 1] + 1 : max(lcs[i + 1][j], lcs[i][j + 1])
            }
        }
        let common = lcs[0][0]
        // Mostly the same words, or a single word against a single word.
        guard (n == 1 && m == 1) || (Double(common) / Double(max(n, m)) >= (n <= shortWords ? 0.5 : 0.6) && common >= 1) else { return [] }
        var out: [(String, String)] = []
        var i = 0, j = 0, bi = 0, bj = 0
        func closeBlock() {
            if i - bi == 1, j - bj == 1 {
                let a = p[bi], b = w[bj]
                // A different ending ("make" / "makes") is grammar, which cleanup decides, not a mishearing.
                let inflection = (b.hasPrefix(a.0) || a.0.hasPrefix(b)) && abs(a.0.count - b.count) <= 3
                if a.1 < unsure, !inflection, canReplace(a.0), canReplace(b), b.count >= 2, b.count <= 12, b.allSatisfy({ $0.isLetter || $0 == "'" }) {
                    out.append((a.0, b))
                }
            }
        }
        while i < n && j < m {
            if p[i].0 == w[j] { closeBlock(); i += 1; j += 1; bi = i; bj = j }
            else if lcs[i + 1][j] >= lcs[i][j + 1] { i += 1 } else { j += 1 }
        }
        i = n; j = m; closeBlock()
        // Only words heard once can be placed safely in the cleaned text.
        out = out.filter { pair in p.filter { $0.0 == pair.0 }.count == 1 }
        guard out.count <= (n <= shortWords ? 2 : 3) else { return [] }
        return out
    }

    /// Applies the swaps to the cleaned text, keeping its capitalisation and punctuation. A word the cleanup
    /// removed or repeated is left alone.
    static func apply(_ swaps: [(String, String)], to text: String) -> String {
        var result = text
        for (heard, better) in swaps {
            let pattern = "(?i)(?<![\\p{L}\\p{N}_/@'’])" + NSRegularExpression.escapedPattern(for: heard) + "(?![\\p{L}\\p{N}_/@'’])"
            guard let rx = try? NSRegularExpression(pattern: pattern) else { continue }
            let matches = rx.matches(in: result, range: NSRange(result.startIndex..., in: result))
            guard matches.count == 1, let r = Range(matches[0].range, in: result) else { continue }
            guard !DictationFinalPass.protectedRanges(result as NSString).contains(where: {
                NSIntersectionRange($0, matches[0].range).length > 0
            }) else { continue }
            let original = result[r]
            let replacement = original.first?.isUppercase == true ? better.prefix(1).uppercased() + better.dropFirst() : better
            result.replaceSubrange(r, with: replacement)
        }
        return result
    }
}
