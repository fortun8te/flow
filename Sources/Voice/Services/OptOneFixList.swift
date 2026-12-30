import Foundation

/// Why: the editor (Qwen 4 35B-A3B on the M1 Max) decodes about 50 tokens a second whatever the settings (speculative
/// depth, a prediction of the text, two parallel slots: all measured, none faster). Retyping a 155-word message is
/// about 285 tokens, so 6 s warm. The list for the same messages is 2 to 120 tokens.
///
/// Every fix must look like a typing slip of the same word: same digits, same negations, no slang or real word
/// swapped for another word, and a small letter distance. Anything else is dropped before the usual referee runs.
enum OptOneFixList {
    struct Fix: Equatable, Sendable {
        let typed: String
        let fixed: String
    }

    /// The fixes in an editor reply. Nil when the reply is not a fix list (an older prompt that retypes the text,
    /// or the editor's own quick answer for a short acknowledgement): the caller then treats it as the whole text.
    static func parse(_ reply: String) -> [Fix]? {
        let body = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        if body.trimmingCharacters(in: CharacterSet(charactersIn: ".")).uppercased() == "NONE" { return [] }
        var fixes: [Fix] = []
        for raw in body.split(whereSeparator: \.isNewline) {
            let line = String(raw)
            guard let range = line.range(of: "=>") else { continue }
            let typed = clean(String(line[..<range.lowerBound]), leading: true)
            let fixed = clean(String(line[range.upperBound...]), leading: false)
            guard !typed.isEmpty, !fixed.isEmpty else { continue }
            fixes.append(Fix(typed: typed, fixed: fixed))
        }
        return fixes.isEmpty ? nil : fixes
    }

    /// The text with every acceptable fix applied (all occurrences of the typed form, never inside links or code).
    static func apply(_ fixes: [Fix], to text: String, isKnownWord: ((String) -> Bool)? = nil) -> String {
        let safe = fixes.filter { acceptable($0, isKnownWord: isKnownWord) }
        guard !safe.isEmpty else { return text }
        return PolishIntent.outsideLiterals(text) { prose in
            TypoRepair.outsideLinks(prose) { part in
                safe.reduce(part) { replace($1, in: $0) }
            }
        }
    }

    /// Reply -> corrected text, or nil when the reply is not a fix list.
    static func candidate(_ reply: String, source: String, isKnownWord: ((String) -> Bool)? = nil) -> String? {
        guard let fixes = parse(reply) else { return nil }
        return apply(fixes, to: source, isKnownWord: isKnownWord)
    }

    // MARK: Rules

    static let shorthand: Set<String> = TypoRepair.slang.union([
        "ikd", "idek", "obv", "obvs", "shi", "af", "ahh", "em", "sm", "smth", "w", "bs", "rly", "prob", "probs",
        "ofc", "ig", "istg", "fs", "ts", "lmk", "wdym", "abt", "tmr", "rlly", "srsly", "def", "defo", "kinda", "cuz",
        "shit", "shits", "shitty", "fuck", "fucking", "fucked", "damn", "hell", "crap", "ass"
    ])

    private static let negations: Set<String> = [
        "not", "no", "never", "without", "nothing", "none", "neither", "nor", "cannot", "dont", "doesnt", "didnt",
        "cant", "wont", "isnt", "arent", "wasnt", "werent", "shouldnt", "wouldnt", "couldnt", "havent", "hasnt",
        "hadnt", "aint", "mustnt", "neednt"
    ]

    static func acceptable(_ fix: Fix, isKnownWord: ((String) -> Bool)? = nil) -> Bool {
        let typed = fix.typed, fixed = fix.fixed
        guard typed != fixed, typed.count <= 48, fixed.count <= 56,
              !typed.contains(where: \.isNewline), !fixed.contains(where: \.isNewline) else { return false }
        let typedWords = words(typed), fixedWords = words(fixed)
        guard !typedWords.isEmpty, typedWords.count <= 4, abs(typedWords.count - fixedWords.count) <= 1 else { return false }
        // Numbers and negations never change.
        guard typed.filter(\.isNumber) == fixed.filter(\.isNumber) else { return false }
        guard typedWords.filter(negations.contains).count == fixedWords.filter(negations.contains).count else { return false }
        let a = letters(typed), b = letters(fixed)
        // Spacing, apostrophes or capitals only (iwth => with is not this; dont => don't and i => I are).
        if a == b { return true }
        let fixedIsShorthand = fixedWords.count == 1 && shorthand.contains(fixedWords[0])
        if !fixedIsShorthand, typedWords.contains(where: shorthand.contains) { return false }
        let longest = max(a.count, b.count)
        let allowed = longest <= 4 ? 1 : (longest <= 8 ? 2 : 3)
        let slip = distance(a, b)
        guard slip <= allowed else { return false }
        // A real word becomes another word only by a single slip ("thew" => "the", "form" => "from"); anything
        // further is a different word, not a typo ("shits" => "stuff", "plane" => "planner").
        if slip >= 2, typedWords.count == 1, let isKnownWord, isKnownWord(typedWords[0]) { return false }
        return true
    }

    // MARK: Helpers

    private static func clean(_ side: String, leading: Bool) -> String {
        var s = side.trimmingCharacters(in: .whitespaces)
        if leading {
            // "- teh", "* teh", "3. teh", "3) teh"
            s = s.replacingOccurrences(of: #"^(?:[-*•]|\d+[.)])\s+"#, with: "", options: .regularExpression)
        }
        let quotes = CharacterSet(charactersIn: "\"'`“”‘’")
        if let first = s.unicodeScalars.first, let last = s.unicodeScalars.last, s.count >= 2,
           quotes.contains(first), quotes.contains(last), first == last || (first == "“" && last == "”") {
            s = String(s.dropFirst().dropLast())
        }
        return s.trimmingCharacters(in: .whitespaces)
    }

    private static func words(_ text: String) -> [String] {
        text.lowercased().replacingOccurrences(of: "’", with: "'").replacingOccurrences(of: "'", with: "")
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
    }

    private static func letters(_ text: String) -> String {
        String(text.lowercased().filter { $0.isLetter || $0.isNumber })
    }

    /// Damerau-Levenshtein (optimal string alignment): a swapped pair of letters is one slip.
    static func distance(_ a: String, _ b: String) -> Int {
        let x = Array(a), y = Array(b)
        if x.isEmpty { return y.count }
        if y.isEmpty { return x.count }
        var d = Array(repeating: Array(repeating: 0, count: y.count + 1), count: x.count + 1)
        for i in 0...x.count { d[i][0] = i }
        for j in 0...y.count { d[0][j] = j }
        for i in 1...x.count {
            for j in 1...y.count {
                let cost = x[i - 1] == y[j - 1] ? 0 : 1
                d[i][j] = min(d[i - 1][j] + 1, d[i][j - 1] + 1, d[i - 1][j - 1] + cost)
                if i > 1, j > 1, x[i - 1] == y[j - 2], x[i - 2] == y[j - 1] {
                    d[i][j] = min(d[i][j], d[i - 2][j - 2] + 1)
                }
            }
        }
        return d[x.count][y.count]
    }

    /// Every whole-word occurrence of the typed form. An exact-case match wins; otherwise a case-insensitive one, and
    /// a capital the typed word had at that spot is kept ("Teh" => "The").
    private static func replace(_ fix: Fix, in text: String) -> String {
        let escaped = NSRegularExpression.escapedPattern(for: fix.typed)
        let pattern = #"(?<![\p{L}\p{N}'’])"# + escaped + #"(?![\p{L}\p{N}]|['’]\p{L})"#
        let exact = try? NSRegularExpression(pattern: pattern)
        let loose = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
        let ns = text as NSString
        let all = NSRange(location: 0, length: ns.length)
        let regex = (exact?.firstMatch(in: text, range: all) != nil) ? exact : loose
        guard let regex else { return text }
        let matches = regex.matches(in: text, range: all)
        guard !matches.isEmpty else { return text }
        let out = NSMutableString(string: text)
        for match in matches.reversed() {
            let found = ns.substring(with: match.range)
            var replacement = fix.fixed
            if let first = found.first, first.isUppercase, let lead = replacement.first, lead.isLowercase {
                replacement = lead.uppercased() + replacement.dropFirst()
            }
            out.replaceCharacters(in: match.range, with: replacement)
        }
        return out as String
    }
}
