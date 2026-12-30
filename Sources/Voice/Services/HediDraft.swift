import Foundation

enum HediDraft {
    /// Spoken layout and key commands belong to the rules, which carry them out exactly.
    private static let commands = try! NSRegularExpression(pattern:
        #"(?i)\b(?:new ?line|next line|(?:new|next) paragraph|bullet(?: point)?s?|numbered list|(?:open|close|end)[ -]?(?:quote|paren|bracket)\w*|quote unquote|"#
        + #"(?:forward |back)slash|underscore|press enter|all caps|(?:exclamation|question) (?:mark|point)|full stop|semicolon|at sign|hashtag|"#
        + #"scratch that|delete that|(?:number|point|step) one)\b"#)
    private static let rows = try! NSRegularExpression(pattern: #"(?m)^\s*(?:[-•*]|\d+[.)])\s"#)

    /// The text HEDI should clean, or nil when the rules text must be used.
    static func source(raw: String, formatted: String) -> String? {
        let text = straight(raw).replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty, !formatted.isEmpty else { return nil }
        func hit(_ expression: NSRegularExpression, _ value: String) -> Bool {
            expression.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) != nil
        }
        guard !hit(commands, text), !hit(rows, formatted), !formatted.contains("`") else { return nil }
        // An address, path or handle the rules put together from speech stays with the rules.
        let built = Set(PolishIntent.literalTokens(straight(formatted)).map { $0.lowercased() })
        guard built.isSubset(of: Set(PolishIntent.literalTokens(text).map { $0.lowercased() })),
              hasDomain(formatted) == hasDomain(text) else { return nil }
        return text
    }

    private static func hasDomain(_ text: String) -> Bool {
        text.range(of: #"\b[\w-]+\.(?:com|net|org|io|ai|nl|co|dev|app)\b"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    static func straight(_ text: String) -> String {
        var result = text
        for (curly, plain) in [("\u{2019}", "'"), ("\u{2018}", "'"), ("\u{201C}", "\""), ("\u{201D}", "\"")] {
            result = result.replacingOccurrences(of: curly, with: plain)
        }
        return result
    }

    /// Parts are longer than the rules route's: the model needs the surrounding thought to place full stops.
    static let sectionLimit = 1_200

    /// On a loaded one 72 words held the paste up for nine seconds and it came out uncleaned anyway. Past this the
    /// rules text is the better answer.
    static func budgetSeconds(words: Int, resting: Bool) -> Double {
        min(10, 1.6 + 0.02 * Double(max(0, words))) + (resting ? 0.8 : 0)
    }

    /// One refused detail used to throw away a whole part. The part is tried again in two halves, so only the half
    /// with the problem gets the rules text. Nil when neither half came through.
    @MainActor static func clean(_ part: String, secondsLeft: () -> Double, rules: (String) -> String,
                                 model: (String, Double) async -> String?) async -> String? {
        func checked(_ text: String) async -> String? {
            guard let edited = await model(text, secondsLeft()), contentKept(text, edited),
                  !WhisperNowContentGuard.shortened(source: text, output: edited),
                  Qwen3Polisher.reviewIdentifiersPreserved(edited, original: text) else { return nil }
            return edited
        }
        if let whole = await checked(part) { return whole }
        guard part.count >= 240, secondsLeft() > 2, !Task.isCancelled else { return nil }
        let halves = DictationTextPreparation.cleanupSections(in: part, limit: max(160, part.count * 3 / 5)).map { String(part[$0]) }
        guard halves.count > 1 else { return nil }
        var out: [String] = [], kept = 0
        for half in halves {
            if secondsLeft() > 1, let edited = await checked(half) { out.append(edited); kept += 1 }
            else { out.append(rules(half)) }
        }
        return kept > 0 ? out.joined(separator: " ") : nil
    }

    static func contentKept(_ source: String, _ output: String) -> Bool {
        switch WhisperNowContentGuard.trip(source: source, output: output) {
        case nil: return true
        // These two see the retracted words vanish. Every other check stays absolute.
        case .number, .coverage: return appliedCorrection(source, output)
        default: return false
        }
    }

    private static let cue = try! NSRegularExpression(pattern:
        #"\b(?:no,? wait|wait,? no|no,? actually|actually|sorry|or rather|i mean|make that|scratch that|correction|hmm,? no)\b"#)
    private static let leadIns: Set<String> = ["make", "it", "that", "lets", "to", "just", "um", "uh", "no", "wait"]

    static func appliedCorrection(_ source: String, _ output: String) -> Bool {
        let text = straight(source.lowercased())
        guard let match = cue.matches(in: text, range: NSRange(text.startIndex..., in: text)).last,
              let range = Range(match.range, in: text) else { return false }
        // "lets" and "let's" are one word here; a lost negation is still caught by the list below.
        func bare(_ value: String) -> [String] { WhisperNowContentGuard.words(value).map { $0.replacingOccurrences(of: "'", with: "") } }
        let before = bare(String(text[..<range.lowerBound]))
        let after = bare(String(text[range.upperBound...])).filter { !leadIns.contains($0) }
        let written = bare(straight(output))
        guard !before.isEmpty, !after.isEmpty, !written.isEmpty else { return false }
        let said = Set(bare(text))
        let values = WhisperNowContentGuard.spokenValues(text)
        func isNumber(_ word: String) -> Bool { Int(word.replacingOccurrences(of: ",", with: "")).map(values.contains) == true }
        guard written.allSatisfy({ said.contains($0) || isNumber($0) }) else { return false }
        var left: [String: Int] = [:]
        for word in written { left[word, default: 0] += 1 }
        func kept(_ word: String) -> Bool {
            var keys = [word]
            if let value = WhisperNowContentGuard.units[word] ?? WhisperNowContentGuard.tens[word] { keys.append(String(value)) }
            for key in keys where left[key, default: 0] > 0 { left[key]! -= 1; return true }
            return false
        }
        // The replacement claims its words first, so a repeated word counts for it and not for what was taken back.
        guard kept(after[0]) else { return false }
        guard after.dropFirst().filter({ !kept($0) }).count <= 2 else { return false }
        let gone = before.filter { !kept($0) }
        let negations = Set(WhisperNowContentGuard.negations.map { $0.replacingOccurrences(of: "'", with: "") })
        return gone.count <= 6 && gone.allSatisfy { !negations.contains($0) }
    }

    static func isResting(lastUse: Date?, now: Date = Date()) -> Bool {
        lastUse.map { now.timeIntervalSince($0) > 20 } ?? true
    }
}

extension PolishIntent {
    /// The scope check for speech. Every other negation, limit and action still has to survive in order.
    static func spokenScopeKept(_ source: String, _ candidate: String) -> Bool {
        let hedges: Set<String> = ["maybe", "probably", "possibly"]
        let left = spokenCore(source), right = spokenCore(candidate)
        func words(_ list: [String]) -> Set<String> { Set(list).intersection(hedges) }
        guard words(left).isSubset(of: words(right)) else { return false }
        return scopeKept(left.filter { !hedges.contains($0) }.joined(separator: " "),
                         right.filter { !hedges.contains($0) }.joined(separator: " "), strict: true)
    }

    private static func spokenCore(_ text: String) -> [String] {
        var plain = HediDraft.straight(text.lowercased())
        for pattern in [#"\bi (?:really )?(?:don't|do not) know\b(?! (?:if|how|what|why|where|when|who|whether|that|the|a|about)\b)"#,
                        #"\byou know\b"#, #"\b(?:yeah,? no|no,? yeah)\b"#, #"\b(?:uh|um|erm|uhm|like|well)\b"#] {
            plain = plain.replacingOccurrences(of: pattern, with: " ", options: .regularExpression)
        }
        var out: [String] = []
        for word in plain.split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "'" }).map(String.init) {
            out.append(word)
            for size in stride(from: 5, through: 1, by: -1) where out.count >= size * 2 {
                if Array(out.suffix(size)) == Array(out.dropLast(size).suffix(size)) { out.removeLast(size); break }
            }
        }
        return out
    }
}
