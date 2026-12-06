import Foundation

/// Two spoken words that both recognizers hear as one (found 5 Dec 2026): a spoken "and do a
/// Zephyr PR" can come out merged ("Undo a zephyr PR") with low confidence from Parakeet and
/// Whisper, while a real "undo" is heard with high confidence.
/// A word is split back only when Parakeet was unsure of it and the next word is one that follows the two-word
/// form and not the single word, and only where a new clause starts ("undo a" is rare, "and do a" is common), so a sure "undo that" stays.
enum SplitWordRepair {
    struct Rule: Sendable {
        let heard: String
        let spoken: String
        let followers: Set<String>
    }

    static let maxConfidence: Float = 0.6

    static let rules: [Rule] = [
        Rule(heard: "undo", spoken: "and do",
             followers: ["a", "an", "another", "some", "more", "both", "whatever", "everything", "all", "any",
                         "anything", "something", "stuff", "those", "these", "them", "what", "whatever's"]),
    ]

    /// Unsure words from Parakeet, lowercased without punctuation.
    static func unsureWords(_ words: [ASRWordConfidence]) -> Set<String> {
        Set(words.filter { $0.confidence < maxConfidence }.map { key($0.word) })
    }

    static func apply(_ text: String, unsure: Set<String>) -> (text: String, changes: [(String, String)]) {
        guard !unsure.isEmpty else { return (text, []) }
        var out = text
        var changes: [(String, String)] = []
        for rule in rules where unsure.contains(rule.heard) {
            // Only at the start of a sentence or clause: "to undo some tests" stays, "and undo" never becomes "and and do".
            let pattern = "(?:^|(?<=[.!?,;:\\n]\\s)|(?<=[.!?,;:\\n]))\\b(" + NSRegularExpression.escapedPattern(for: rule.heard) + ")\\b(\\s+)([A-Za-z']+)"
            guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { continue }
            let ns = out as NSString
            for m in re.matches(in: out, range: NSRange(location: 0, length: ns.length)).reversed() {
                let next = ns.substring(with: m.range(at: 3)).lowercased()
                guard rule.followers.contains(next) else { continue }
                let word = ns.substring(with: m.range(at: 1))
                let replacement = word.first!.isUppercase
                    ? rule.spoken.prefix(1).uppercased() + rule.spoken.dropFirst()
                    : rule.spoken
                out = (out as NSString).replacingCharacters(in: m.range(at: 1), with: replacement)
                changes.append((word, replacement))
            }
        }
        return (out, changes.reversed())
    }

    private static func key(_ word: String) -> String {
        word.lowercased().trimmingCharacters(in: .punctuationCharacters)
    }
}
