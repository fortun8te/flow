import Foundation

/// The last, deterministic word pass on every dictation, after the cleanup model (DOSE1, WhisperNow, S1-mini, rules).
/// This pass makes the result fail-proof:
///
///
/// URLs, emails, paths and `code` are never touched. Numbers, names and negations are never removed:
/// only the listed filler tokens and exact repeats are dropped.
enum DictationFinalPass {

    /// The one shared final pass. Every path that produces dictated or polished text calls this, last: the cleanup
    /// model, the WhisperNow and rules fallbacks, the raw/rules-only text, the deadline partial, Option+1 and undo-
    /// after-cancel.
    static func apply(_ text: String, contextualHesitations: Bool = false) -> String {
        guard !text.isEmpty else { return text }
        var result = plainLists(text)
        // A line ending ",." / ",!" (a greeting line "Hey Noor," that a later pass gave a full stop) keeps its comma.
        result = preservingCode(in: result) {
            $0.replacingOccurrences(of: #"(?m),[.!](?=[ \t]*$)"#, with: ",", options: .regularExpression)
        }
        result = removeHesitations(result, contextual: contextualHesitations)
        result = removeFramedFillers(result)
        result = removeStutters(result)
        if result != text { result = tidy(result) }
        if !result.contains(where: { $0.isLetter || $0.isNumber }) {
            // Only hesitations (and the punctuation they left behind, "Uh, um." -> ".") were said: nothing to paste.
            // Text with no hesitation at all is kept as it was.
            return hasHesitation(text, contextual: contextualHesitations) ? "" : text
        }
        return preservingCode(in: result) { grammarWordPasses(strayLowercaseStarts(joinDottedAcronyms($0))) }
    }

    private static let imageLink = try! NSRegularExpression(pattern: #"!?\[[^\]\n]*\]\([^)\n]*\)"#)

    /// Ranges keep a hyphen or "to", other long dashes become a comma or full stop, a dash that starts a line in a
    /// list becomes "- ". Hyphens, code, links and file paths stay as they are.
    static func plainDashes(_ text: String) -> String {
        guard text.unicodeScalars.contains(where: { PolishNormalizer.dashLike.contains($0) }) else { return text }
        let ns = text as NSString
        let links = imageLink.matches(in: text, range: NSRange(location: 0, length: ns.length)).map(\.range)
        // A link can sit inside a span that is already protected: keep the outermost of each.
        var spans: [NSRange] = []
        for range in (protectedRanges(ns) + links).sorted(by: { ($0.location, -$0.length) < ($1.location, -$1.length) }) {
            if let last = spans.last, range.location < NSMaxRange(last) {
                spans[spans.count - 1] = NSUnionRange(last, range)
            } else { spans.append(range) }
        }
        let masked = NSMutableString(string: text)
        for (i, range) in spans.enumerated().reversed() { masked.replaceCharacters(in: range, with: "\u{E000}\(i)\u{E001}") }
        let lines = (masked as String).components(separatedBy: "\n")
        var result = lines.map { line -> String in
            let indent = line.prefix { $0 == " " || $0 == "\t" }
            var rest = String(line.dropFirst(indent.count))
            var bullet = ""
            if lines.count > 1, let r = rest.range(of: "^[\u{2012}-\u{2015}][ \\t]+", options: .regularExpression) {
                rest.removeSubrange(r)
                bullet = "- "
            }
            return indent + bullet + PolishNormalizer.normalizeDashes(rest)
        }.joined(separator: "\n")
        for (i, range) in spans.enumerated() {
            result = result.replacingOccurrences(of: "\u{E000}\(i)\u{E001}", with: ns.substring(with: range))
        }
        return result
    }

    /// "U.S." stays: "US" reads as "us".
    static func joinDottedAcronyms(_ text: String) -> String {
        let rx = try! NSRegularExpression(pattern: #"(?<![\p{L}.])((?:\p{Lu}\.){2,5}|(?:\p{Lu}\. ){2,4}\p{Lu}\.)(?![\p{L}])"#)
        let ns = text as NSString
        let out = NSMutableString(string: text)
        for m in rx.matches(in: text, range: NSRange(location: 0, length: ns.length)).reversed() {
            let found = ns.substring(with: m.range)
            if found == "U.S." { continue }
            let letters = found.filter { $0.isLetter }
            let after = m.range.location + m.range.length
            let atEnd = after >= ns.length || ns.substring(with: NSRange(location: after, length: 1)) == "\n"
            let keepStop = atEnd && text.trimmingCharacters(in: .whitespacesAndNewlines) != found
            out.replaceCharacters(in: m.range, with: String(letters) + (keepStop ? "." : ""))
        }
        return out as String
    }

    /// All-lowercase styles stay as they are.
    static func strayLowercaseStarts(_ text: String) -> String {
        guard let first = text.first(where: { $0.isLetter }), first.isUppercase else { return text }
        let rx = try! NSRegularExpression(pattern: #"([\p{L}.']+)([.!?])([ \t]+)(\p{Ll})"#)
        let ns = text as NSString
        let out = NSMutableString(string: text)
        for m in rx.matches(in: text, range: NSRange(location: 0, length: ns.length)).reversed() {
            let before = ns.substring(with: m.range(at: 1)).lowercased()
            let stop = ns.substring(with: m.range(at: 2))
            if stop == ".", before.contains(".") || PolishPostprocessor.lowercaseAbbreviations.contains(before + ".") { continue }
            out.replaceCharacters(in: m.range(at: 4), with: ns.substring(with: m.range(at: 4)).uppercased())
        }
        return out as String
    }

    /// True when the text has at least one hesitation token that is not a mention ("um" said as a hesitation).
    static func hasHesitation(_ text: String, contextual: Bool = false) -> Bool {
        classifiedFillers(text, contextual: contextual)?.contains { !$0.mention } ?? false
    }

    // MARK: - Protected spans

    private static let codeSpan = try! NSRegularExpression(pattern:
        #"(?m)^[ \t]{0,3}(`{3,}|~{3,})[^\r\n]*(?:\r?\n|\z)(?s:.*?)(?:^[ \t]{0,3}\1[ \t]*\r?$|\z)|`[^`\n]*`"#)

    private static let protectedPattern = try! NSRegularExpression(pattern:
        #"https?://\S+|www\.\S+|[\w.+-]+@[\w-]+(?:\.[\w-]+)+|(?<![\w])[~/][\w.\-/]+|\b[\w-]+\.(?:swift|py|js|ts|json|md|txt|html|css|sh|yml|yaml)\b"#,
        options: [.caseInsensitive])

    static func protectedRanges(_ ns: NSString) -> [NSRange] {
        let text = ns as String
        let bounds = NSRange(location: 0, length: ns.length)
        return (codeSpan.matches(in: text, range: bounds) + protectedPattern.matches(in: text, range: bounds)).map(\.range)
    }

    private static func overlaps(_ range: NSRange, _ protected: [NSRange]) -> Bool {
        protected.contains { NSIntersectionRange($0, range).length > 0 }
    }

    // MARK: - Hesitations

    /// Hesitation sounds only. Dutch "er" ("er is") and English "hmm"/"mhm" (they can answer) are not here.
    private static let hesitation = try! NSRegularExpression(pattern:
        #"(?<![\w'’-])(u+m+|u+h+m*|e+r+m+|a+h+m*|e+h+m*|e+u+h+|uhh?m+)(?![\w'’-])"#, options: [.caseInsensitive])

    /// Plural or possessive filler words are always a mention, never a hesitation.
    private static let mentionForm = try! NSRegularExpression(pattern:
        #"(?<![\w-])(?:u+m+s|u+h+s|u+h+m+s|e+h+m+s|a+h+s|u+m+['’]s|u+h+['’]s|e+r+s)(?![\w-])"#, options: [.caseInsensitive])

    private static let strongLead: Set<String> = ["word", "words", "say", "says", "saying", "said", "woord", "zeg"]
    private static let sayLead: Set<String> = ["say", "says", "saying", "said", "zeg"]
    private static let clauseStart: Set<String> = [
        "i", "i'm", "i’m", "i've", "i’ve", "i'd", "i’d", "we", "you", "he", "she", "they", "it", "it's", "it’s",
        "so", "and", "but", "like", "well", "yeah", "okay", "ok", "that", "this", "there", "ik", "je", "dat"
    ]
    private static let weakLead: Set<String> = [
        "the", "an", "a", "no", "any", "those", "these", "remove", "removes", "removing", "drop", "strip",
        "keep", "filler", "fillers", "about", "de", "het", "geen"
    ]

    private struct Token { let range: NSRange; var mention: Bool; let isForm: Bool }

    static func removeHesitations(_ text: String, contextual: Bool = false) -> String {
        let ns = text as NSString
        guard let tokens = classifiedFillers(text, contextual: contextual) else { return text }
        let protected = protectedRanges(ns)
        let output = NSMutableString(string: text)
        for token in tokens.reversed() where !token.isForm && !token.mention && !overlaps(token.range, protected) {
            removeToken(token.range, in: output)
        }
        return output as String
    }

    /// A cleanup that drops or changes one of these has changed what was said.
    static func fillerMentions(_ text: String) -> [String] {
        let ns = text as NSString
        return (classifiedFillers(text) ?? []).filter(\.mention).map { ns.substring(with: $0.range).lowercased() }
    }

    /// Every filler-shaped word, mention or not, lower-cased.
    static func fillerWords(_ text: String) -> [String] {
        let ns = text as NSString
        let whole = NSRange(location: 0, length: ns.length)
        return (hesitation.matches(in: text, range: whole) + mentionForm.matches(in: text, range: whole))
            .map { ns.substring(with: $0.range).lowercased() }
    }

    /// True when `output` lost or changed a filler word that `source` talks about.
    static func dropsFillerMention(source: String, output: String) -> Bool {
        let mentioned = fillerMentions(source)
        guard !mentioned.isEmpty else { return false }
        var available = Dictionary(fillerWords(output).map { ($0, 1) }, uniquingKeysWith: +)
        for word in mentioned {
            guard let count = available[word], count > 0 else { return true }
            available[word] = count - 1
        }
        return false
    }

    /// Hesitation tokens and their mention flags, or nil when the text has no hesitation-shaped word.
    private static func classifiedFillers(_ text: String, contextual: Bool = false) -> [Token]? {
        let ns = text as NSString
        let whole = NSRange(location: 0, length: ns.length)
        let hes = hesitation.matches(in: text, range: whole).map(\.range)
        let forms = mentionForm.matches(in: text, range: whole).map(\.range)
        guard !hes.isEmpty || !forms.isEmpty else { return nil }

        // Every filler-shaped word in order; plural/possessive forms are mentions from the start.
        var tokens = (hes.map { Token(range: $0, mention: false, isForm: false) }
                      + forms.map { Token(range: $0, mention: true, isForm: true) })
            .sorted { $0.range.location < $1.range.location }

        func previousWord(before location: Int) -> String? {
            let head = ns.substring(to: location)
            let trimmed = head.replacingOccurrences(of: #"[\s"“'‘]+$"#, with: "", options: .regularExpression)
            guard let word = trimmed.range(of: #"[\p{L}'’]+$"#, options: .regularExpression) else { return nil }
            return String(trimmed[word]).lowercased()
        }
        func quoted(_ r: NSRange) -> Bool {
            guard r.location > 0, r.location + r.length < ns.length else { return false }
            return "\"“'‘".contains(ns.substring(with: NSRange(location: r.location - 1, length: 1)))
                && "\"”'’".contains(ns.substring(with: NSRange(location: r.location + r.length, length: 1)))
        }
        func endsPhrase(_ r: NSRange) -> Bool {
            let tail = ns.substring(from: r.location + r.length)
            if tail.range(of: #"^[ \t]*(?:$|[.,!?;:)"”'’\n])"#, options: .regularExpression) != nil { return true }
            return tail.range(of: #"^[ \t]*(?:,[ \t]*)?(?:and|or|en|of)[ \t]+(?:u+m+|u+h+m*|e+h+m*|a+h+|e+r+m+)"#,
                              options: [.regularExpression, .caseInsensitive]) != nil
        }
        func nextWord(after r: NSRange) -> String? {
            let tail = ns.substring(from: r.location + r.length)
            guard let word = tail.range(of: #"^[ \t]*,?[ \t]*[\p{L}'’]+"#, options: .regularExpression) else { return nil }
            return String(tail[word]).trimmingCharacters(in: CharacterSet(charactersIn: " \t,")).lowercased()
        }
        for i in tokens.indices where !tokens[i].mention {
            let lead = previousWord(before: tokens[i].range.location) ?? ""
            if sayLead.contains(lead), !quoted(tokens[i].range),
               let next = nextWord(after: tokens[i].range), clauseStart.contains(next) { continue }
            // A comma can be the recognizer marking a hesitation inside a noun phrase.
            if contextual, ["the", "a", "an"].contains(lead), !quoted(tokens[i].range),
               let next = nextWord(after: tokens[i].range),
               !["please", "then", "and", "or", "as", "before", "after"].contains(next) {
                let range = tokens[i].range
                let tail = ns.substring(from: NSMaxRange(range))
                let prefix = ns.substring(to: range.location)
                let explicitMention = prefix.range(of: #"(?i)\b(?:remove|remove the word|say|type|word|quote|keep|drop|strip|about|mention|count)\s+(?:the|an?)\s*$"#,
                                                   options: .regularExpression) != nil
                if !explicitMention && tail.range(of: #"^[ \t]*,[ \t]+\p{L}"#, options: .regularExpression) != nil { continue }
            }
            if quoted(tokens[i].range) || strongLead.contains(lead)
                || (weakLead.contains(lead) && endsPhrase(tokens[i].range)) {
                tokens[i].mention = true
            }
        }
        let connector = try! NSRegularExpression(pattern: #"^[ \t]*(?:,[ \t]*)?(?:(?:and|or|en|of|plus)[ \t]+)?$"#,
                                                 options: [.caseInsensitive])
        func joined(_ a: NSRange, _ b: NSRange) -> Bool {
            let start = a.location + a.length
            guard b.location >= start else { return false }
            let gap = ns.substring(with: NSRange(location: start, length: b.location - start))
            guard !gap.isEmpty, gap.contains(where: { $0 == "," || $0.isLetter }) else { return false }
            return connector.firstMatch(in: gap, range: NSRange(location: 0, length: (gap as NSString).length)) != nil
        }
        var changed = true
        while changed {
            changed = false
            for i in tokens.indices.dropLast() where tokens[i].mention != tokens[i + 1].mention
                && joined(tokens[i].range, tokens[i + 1].range) {
                tokens[i].mention = true
                tokens[i + 1].mention = true
                changed = true
            }
        }

        return tokens
    }

    private static func removeToken(_ r: NSRange, in s: NSMutableString) {
        let length = s.length
        func char(_ i: Int) -> String { i >= 0 && i < length ? s.substring(with: NSRange(location: i, length: 1)) : "" }
        let tokenWasCapital = char(r.location).rangeOfCharacter(from: .uppercaseLetters) != nil
        // Trailing: commas, ellipsis and a following space.
        var end = r.location + r.length
        var trailingComma = false
        while end < length, ",…".contains(char(end)) || (char(end) == "." && char(end + 1) == "." ) {
            if char(end) == "," { trailingComma = true }
            end += 1
        }
        // A lone "Uh." or "Um?" as a whole sentence.
        if !trailingComma, end < length, ".?!".contains(char(end)) {
            var j = r.location - 1
            while j >= 0, char(j) == " " { j -= 1 }
            if j < 0 || ".!?\n".contains(char(j)) { end += 1 }
        }
        // Leading: the space before, and a comma before when the token also had one after.
        var start = r.location
        while start > 0, char(start - 1) == " " || char(start - 1) == "\t" { start -= 1 }
        let atSentenceStart = start == 0 || ".!?\n:;\"“(".contains(char(start - 1))
        if atSentenceStart {
            // Drop following spaces instead, so the next word moves into place.
            start = r.location
            while end < length, char(end) == " " { end += 1 }
        } else if trailingComma, char(start - 1) == "," {
        } else if trailingComma {
        } else if end < length, ".!?".contains(char(end)) {
            // "then um." -> "then."
        }
        s.replaceCharacters(in: NSRange(location: start, length: end - start), with: "")
        // Capitalise the word that now starts the sentence.
        if atSentenceStart, start < s.length, tokenWasCapital {
            let first = s.substring(with: NSRange(location: start, length: 1))
            if first.rangeOfCharacter(from: .lowercaseLetters) != nil {
                s.replaceCharacters(in: NSRange(location: start, length: 1), with: first.uppercased())
            }
        }
    }

    // MARK: - Comma-framed fillers

    /// Remove the supported filler forms. Keep mid-sentence "you know" because punctuation alone
    /// cannot distinguish a filler from a reference to what someone already knows.
    private static let framed: [(NSRegularExpression, String)] = [
        (try! NSRegularExpression(pattern: #",[ \t]+like[ \t]*,[ \t]+"#, options: [.caseInsensitive]), " "),
        (try! NSRegularExpression(pattern: #"[ \t]*,[ \t]+(?:you know|yk)(?=[.!?]|$)"#, options: [.caseInsensitive]), ""),
        (try! NSRegularExpression(pattern: #"(?m)(^|[.!?][ \t]+)(?:Like|You know|So like)[ \t]*,[ \t]+(\p{Ll})"#, options: []), "$1$2"),
        // A question tag ("but yeah?") is kept: it asks something.
        (try! NSRegularExpression(pattern: #"(?m)(^|[.!?][ \t]+)(?:So|But|And)[ \t]+yeah[ \t]*,[ \t]+(\p{L})"#, options: [.caseInsensitive]), "$1$2"),
        (try! NSRegularExpression(pattern: #"(?m)[ \t]*,[ \t]+(?:so|but)[ \t]+yeah(?=[.!]?[ \t]*$)"#, options: [.caseInsensitive]), ""),
        (try! NSRegularExpression(pattern: #"(?m)(?<=[.!?])[ \t]+(?:So|But)[ \t]+yeah[.!]?(?=[ \t]*$)"#, options: [.caseInsensitive]), "")
    ]

    static func removeFramedFillers(_ text: String) -> String {
        var result = text
        for (rx, template) in framed {
            let ns = result as NSString
            let protected = protectedRanges(ns)
            let out = NSMutableString(string: result)
            for m in rx.matches(in: result, range: NSRange(location: 0, length: ns.length)).reversed()
            where !overlaps(m.range, protected) {
                let replacement = rx.replacementString(for: m, in: result, offset: 0, template: template)
                out.replaceCharacters(in: m.range, with: replacement)
            }
            result = out as String
        }
        // Sentence-start forms leave the next word lowercase: capitalise it.
        return capitaliseSentenceStarts(result, onlyAfterEdit: text)
    }

    private static func capitaliseSentenceStarts(_ text: String, onlyAfterEdit original: String) -> String {
        guard text != original else { return text }
        let rx = try! NSRegularExpression(pattern: #"(?m)(^|[.!?][ \t]+)(\p{Ll})"#)
        let ns = text as NSString
        let out = NSMutableString(string: text)
        let protected = protectedRanges(ns)
        // Only capitalise starts that were not lowercase in the original (some styles keep lowercase).
        let originalLowerStarts = Set(rx.matches(in: original, range: NSRange(location: 0, length: (original as NSString).length))
            .map { (original as NSString).substring(from: $0.range(at: 2).location).prefix(24) })
        for m in rx.matches(in: text, range: NSRange(location: 0, length: ns.length)).reversed()
        where !overlaps(m.range, protected) {
            let tail = ns.substring(from: m.range(at: 2).location).prefix(24)
            guard !originalLowerStarts.contains(tail) else { continue }
            out.replaceCharacters(in: m.range(at: 2), with: ns.substring(with: m.range(at: 2)).uppercased())
        }
        return out as String
    }

    // MARK: - Stutters and repeated words

    /// Doubles that are real English or Dutch: "that that", "had had", "is is", "bye bye", "very very",
    /// "no no", number words, negations.
    private static let keepDoubles: Set<String> = [
        "that", "had", "is", "bye", "yada", "blah", "no", "nee", "yes", "ja", "yeah", "very", "really", "so",
        "ha", "haha", "la", "knock", "chop", "now", "well", "many", "more", "far", "again", "over", "round",
        "on", "out", "through", "go", "wait", "hey", "hi", "ok", "okay", "wow", "oh", "not", "never", "dont", "don't",
        "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten", "hundred", "thousand",
        "tick", "tock", "boom", "bang", "beep", "ding", "dong", "goody", "pretty", "super", "too", "heel",
        "tegen", "de", "die", "dat", "wee", "poo", "pee", "boo", "oui", "choo", "tsk", "mm", "ooh", "aww", "yum",
        "he", "hee", "ho", "na", "nah", "mama", "papa", "dada", "baba", "bla", "night", "aye", "cha", "tut", "fully",
        "much", "big", "best", "great", "please", "same", "little", "bit", "long", "way", "step", "side", "back"
    ]

    private static let doubledWord = try! NSRegularExpression(pattern:
        #"(?<![\w'’-])([\p{L}]+)([ \t]+)\1(?![\w'’-])"#, options: [.caseInsensitive])
    private static let pronounRestart = try! NSRegularExpression(pattern:
        #"(?<![\w'’-])(i|you|we|they|he|she|it|there)[ \t]+(\1['’][\p{L}]+)(?![\w'’-])"#, options: [.caseInsensitive])

    static func removeStutters(_ text: String) -> String {
        var result = text
        // Pronoun restarts first.
        do {
            let ns = result as NSString
            let protected = protectedRanges(ns)
            let out = NSMutableString(string: result)
            for m in pronounRestart.matches(in: result, range: NSRange(location: 0, length: ns.length)).reversed()
            where !overlaps(m.range, protected) {
                var contraction = ns.substring(with: m.range(at: 2))
                let first = ns.substring(with: m.range(at: 1))
                if first.first?.isUppercase == true { contraction = contraction.prefix(1).uppercased() + contraction.dropFirst() }
                out.replaceCharacters(in: m.range, with: contraction)
            }
            result = out as String
        }
        for _ in 0..<2 {
            let ns = result as NSString
            let protected = protectedRanges(ns)
            let out = NSMutableString(string: result)
            for m in doubledWord.matches(in: result, range: NSRange(location: 0, length: ns.length)).reversed()
            where !overlaps(m.range, protected) {
                let word = ns.substring(with: m.range(at: 1))
                guard !keepDoubles.contains(word.lowercased()) else { continue }
                // Both capitalised is a name or a title ("Bora Bora", "Sam Sam"): keep it.
                let second = ns.substring(with: NSRange(location: m.range.location + m.range.length - m.range(at: 1).length,
                                                        length: m.range(at: 1).length))
                if word != "I", word.first?.isUppercase == true, second.first?.isUppercase == true { continue }
                out.replaceCharacters(in: m.range, with: word)
            }
            result = out as String
        }
        return removeRepeatedPhrases(result)
    }

    static func removeRepeatedPhrases(_ text: String) -> String {
        guard !text.contains("`") else { return text }
        var lines: [String] = []
        for line in text.components(separatedBy: "\n") {
            var words = line.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
            func key(_ w: String) -> String {
                w.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ",;:"))
            }
            var changed = true
            var guardCount = 0
            while changed && guardCount < 8 {
                changed = false
                guardCount += 1
                outer: for k in stride(from: 6, through: 3, by: -1) where words.count >= 2 * k {
                    for i in 0...(words.count - 2 * k) {
                        let a = words[i..<(i + k)], b = words[(i + k)..<(i + 2 * k)]
                        // Inside one sentence: no sentence end inside the first copy.
                        guard !a.dropLast().contains(where: { $0.last.map { ".!?".contains($0) } ?? false }),
                              !(a.last?.last.map { ".!?".contains($0) } ?? false),
                              a.allSatisfy({ !$0.isEmpty }),
                              !a.allSatisfy({ $0.first?.isUppercase == true }),
                              Set(a.map(key)).count > 1,
                              !(a.last?.last.map { ",:;".contains($0) } ?? false),
                              zip(a, b).allSatisfy({ key($0) == key($1) }),
                              a.contains(where: { $0.rangeOfCharacter(from: .decimalDigits) == nil }) else { continue }
                        var replacement = Array(b)
                        if let firstA = a.first, firstA.first?.isUppercase == true, var firstB = replacement.first {
                            firstB = firstB.prefix(1).uppercased() + firstB.dropFirst()
                            replacement[0] = firstB
                        }
                        words.replaceSubrange(i..<(i + 2 * k), with: replacement)
                        changed = true
                        break outer
                    }
                }
            }
            lines.append(words.joined(separator: " "))
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Lists from model markup

    private static let listBlock = try! NSRegularExpression(pattern: #"(?is)<(ul|ol)\b[^>]*>(.*?)</\1>"#)
    private static let listItem = try! NSRegularExpression(pattern: #"(?is)<li\b[^>]*>(.*?)</li>"#)

    /// Text pasted into a plain field must never show tags.
    static func plainLists(_ text: String) -> String {
        guard text.range(of: "<li", options: .caseInsensitive) != nil
            || text.range(of: "<br", options: .caseInsensitive) != nil else { return text }
        return preservingCode(in: text, convertLists)
    }

    private static func convertLists(_ text: String) -> String {
        var result = text
        let ns = result as NSString
        let out = NSMutableString(string: result)
        for block in listBlock.matches(in: result, range: NSRange(location: 0, length: ns.length)).reversed() {
            let ordered = ns.substring(with: block.range(at: 1)).lowercased() == "ol"
            let body = ns.substring(with: block.range(at: 2)) as NSString
            let items = listItem.matches(in: body as String, range: NSRange(location: 0, length: body.length))
                .map { body.substring(with: $0.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            guard !items.isEmpty else { continue }
            let lines = items.enumerated().map { ordered ? "\($0.offset + 1). \($0.element)" : "- \($0.element)" }
            var replacement = lines.joined(separator: "\n")
            // Keep the list on its own lines.
            let before = block.range.location > 0 ? ns.substring(to: block.range.location) : ""
            let after = ns.substring(from: block.range.location + block.range.length)
            if !before.isEmpty && !before.hasSuffix("\n") { replacement = "\n" + replacement }
            if !after.isEmpty && !after.hasPrefix("\n") { replacement += "\n" }
            out.replaceCharacters(in: block.range, with: replacement)
        }
        result = out as String
        result = result.replacingOccurrences(of: #"(?i)<br\s*/?>"#, with: "\n", options: .regularExpression)
        return result
    }

    /// The grammar-aware word passes every result ends with. Both paths share them: dictation pastes
    /// through `apply`, and the Opt+1 result goes through `apply` too (VoiceApp's replacement step).
    /// Order matters: apostrophes first, so agreement sees "doesn't" rather than "doesnt".
    static func grammarWordPasses(_ text: String) -> String {
        var out = contractionApostrophes(text)
        out = grammarPhraseFixes(out)
        out = pronounAgreement(out)
        out = haveParticipleFixes(out)
        out = auxiliaryVerbFixes(out)
        return out
    }

    /// "dont" is never a word, so "don't" is always what was meant. TypoRepair's unambiguous list,
    /// minus "im": Dutch and German use "im" as a real word. The ambiguous forms ("its", "ill",
    /// "well") are not here and stay as written.
    static func contractionApostrophes(_ text: String) -> String {
        let ns = text as NSString
        let protected = protectedRanges(ns)
        let out = NSMutableString(string: text)
        for m in contractionWordPattern.matches(in: text, range: NSRange(location: 0, length: ns.length)).reversed()
        where !overlaps(m.range, protected) {
            let typed = ns.substring(with: m.range)
            guard let fixed = dictationContractions[typed.lowercased()] else { continue }
            out.replaceCharacters(in: m.range, with: typed.first?.isUppercase == true
                ? fixed.prefix(1).uppercased() + fixed.dropFirst() : fixed)
        }
        return out as String
    }

    /// TypoRepair's unambiguous contractions, minus "im" (a real Dutch and German word).
    private static let dictationContractions: [String: String] =
        TypoRepair.contractions.filter { $0.key != "im" }

    private static let contractionWordPattern: NSRegularExpression = {
        let keys = dictationContractions.keys.sorted { $0.count > $1.count }
        return try! NSRegularExpression(pattern: "(?i)\\b(?:" + keys.joined(separator: "|") + ")\\b")
    }()

    /// "could of" was never the intent, and these joined words are not words. Case is kept; code,
    /// links, emails and paths are never touched.
    static func grammarPhraseFixes(_ text: String) -> String {
        let ns = text as NSString
        let protected = protectedRanges(ns)
        let bounds = NSRange(location: 0, length: ns.length)
        // Both regexes refer to the original UTF-16 offsets.
        var edits: [(NSRange, String)] = []
        for m in modalOfPattern.matches(in: text, range: bounds).reversed() where !overlaps(m.range, protected) {
            edits.append((m.range(at: 3), "have"))
        }
        for m in joinedWordPattern.matches(in: text, range: bounds).reversed() where !overlaps(m.range, protected) {
            let typed = ns.substring(with: m.range)
            guard let fixed = joinedWordFixes[typed.lowercased()] else { continue }
            edits.append((m.range, typed.first?.isUppercase == true
                ? fixed.prefix(1).uppercased() + fixed.dropFirst() : fixed))
        }
        guard !edits.isEmpty else { return text }
        let out = NSMutableString(string: text)
        for (range, value) in edits.sorted(by: { $0.0.location > $1.0.location }) {
            out.replaceCharacters(in: range, with: value)
        }
        return out as String
    }

    private static let modalOfPattern = try! NSRegularExpression(
        pattern: #"(?i)\b(could|would|should|might|must)([ \t]+)(of)\b(?![ \t]+(?:course|necessity|itself|all|his|her|their|our|my|your|its|the|a|an)\b)"#)
    private static let joinedWordFixes: [String: String] = [
        "alot": "a lot", "eachother": "each other", "aswell": "as well", "atleast": "at least",
        "infront": "in front", "noone": "no one", "thankyou": "thank you",
    ]
    private static let joinedWordPattern = try! NSRegularExpression(
        pattern: #"(?i)\b(alot|eachother|aswell|atleast|infront|noone|thankyou)\b"#)

    /// Subject pronoun -> { never-correct verb form: correct form }, normalised (lowercase, apostrophes as ').
    static let agreementFixes: [String: [String: String]] = [
        "i": ["is": "am", "are": "am", "has": "have", "doesnt": "dont", "doesn't": "don't"],
        "he": singularAgreement, "she": singularAgreement, "it": singularAgreement,
        "they": pluralAgreement, "we": pluralAgreement, "you": pluralAgreement,
    ]
    private static let singularAgreement: [String: String] = [
        "are": "is", "dont": "doesnt", "don't": "doesn't",
        "havent": "hasnt", "haven't": "hasn't", "arent": "isnt", "aren't": "isn't",
    ]
    private static let pluralAgreement: [String: String] = [
        "is": "are", "was": "were", "has": "have",
        "doesnt": "dont", "doesn't": "don't",
        "isnt": "arent", "isn't": "aren't",
        "wasnt": "werent", "wasn't": "weren't",
        "hasnt": "havent", "hasn't": "haven't",
    ]

    static func pronounAgreement(_ text: String) -> String {
        fixingWordPairsInContext(in: text) { before, first, second in
            guard let fixes = agreementFixes[normalizedWord(first)], !objectBefore(before) else { return nil }
            return fixes[normalizedWord(second)]
        }
    }

    static let pastParticiples: [String: String] = [
        "went": "gone", "saw": "seen", "ate": "eaten", "did": "done", "wrote": "written",
        "spoke": "spoken", "took": "taken", "gave": "given", "knew": "known", "came": "come",
        "flew": "flown", "rode": "ridden", "drove": "driven", "threw": "thrown", "drew": "drawn",
        "grew": "grown", "broke": "broken", "chose": "chosen", "froze": "frozen",
    ]

    static func haveParticipleFixes(_ text: String) -> String {
        fixingWordPairs(in: text) { first, second in
            let a = normalizedWord(first)
            guard a == "have" || a == "has" || a == "had"
                || a.hasSuffix("'ve") || a.hasSuffix("'d") || a.hasSuffix("’ve") || a.hasSuffix("’d") else { return nil }
            return pastParticiples[normalizedWord(second)]
        }
    }

    private static let auxiliaryVerb = try! NSRegularExpression(pattern:
        #"(?i)\b(?:i|you|he|she|it|we|they|this|that)[ \t]+(?:should|would|could|can|must|might|will|shouldn['’]t|wouldn['’]t|couldn['’]t|can['’]t|won['’]t|doesn['’]t|don['’]t|didn['’]t)(?:[ \t]+(?:never|not|really|always|just|still|actually|even|also)){0,2}[ \t]+(happens|works|makes|looks|does|has|seems|gets|goes|needs|runs|takes|says|wants|means|knows|feels|keeps|comes|gives|shows|uses|tries|helps|changes|starts|stops|lets|saves|loads|fails)\b(?![-./_][\p{L}\p{N}])"#)

    static func auxiliaryVerbFixes(_ text: String) -> String {
        let ns = text as NSString
        let matches = auxiliaryVerb.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return text }
        let protected = protectedRanges(ns)
        let out = NSMutableString(string: text)
        let irregular = ["does": "do", "has": "have", "goes": "go", "tries": "try"]
        for m in matches.reversed() where !overlaps(m.range, protected) {
            let word = ns.substring(with: m.range(at: 1))
            guard word == word.lowercased() else { continue }
            out.replaceCharacters(in: m.range(at: 1), with: irregular[word] ?? String(word.dropLast()))
        }
        return out as String
    }

    private static let grammarWordPattern = try! NSRegularExpression(
        pattern: #"[\p{L}\p{N}]+(?:['’][\p{L}]+)*"#)

    /// Scans adjacent word pairs and replaces the second where `judge` returns a fix. Protected spans
    /// (code, links, emails, paths) are never touched, a pair must be adjacent (only whitespace or a
    /// line break between), ALL CAPS words stay, and case is kept.
    private static let prepositions: Set<String> = ["for", "to", "of", "with", "from", "about", "between", "by", "like", "than"]
    private static func objectBefore(_ word: String) -> Bool { prepositions.contains(word) }
    private static func fixingWordPairs(in text: String, _ judge: (String, String) -> String?) -> String {
        fixingWordPairsInContext(in: text) { judge($1, $2) }
    }
    private static func fixingWordPairsInContext(in text: String,
                                        _ judge: (_ before: String, _ first: String, _ second: String) -> String?) -> String {
        let ns = text as NSString
        let bounds = NSRange(location: 0, length: ns.length)
        let protected = protectedRanges(ns)
        let matches = grammarWordPattern.matches(in: text, range: bounds)
        var replacements: [(NSRange, String)] = []
        for i in 0..<max(0, matches.count - 1) {
            let second = ns.substring(with: matches[i + 1].range)
            guard !(second.count > 1 && second == second.uppercased()) else { continue }
            let gap = ns.substring(with: NSRange(location: NSMaxRange(matches[i].range),
                                                 length: matches[i + 1].range.location - NSMaxRange(matches[i].range)))
            guard gap.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
            let first = ns.substring(with: matches[i].range)
            let before = i > 0 ? normalizedWord(ns.substring(with: matches[i - 1].range)) : ""
            guard let fixed = judge(before, first, second), !overlaps(NSUnionRange(matches[i].range, matches[i + 1].range), protected) else { continue }
            // Keep the typed apostrophe style: a text typed with ’ does not come back with a mix.
            let surfaceFixed = second.contains("’") ? fixed.replacingOccurrences(of: "'", with: "’") : fixed
            let surface = second.first?.isUppercase == true
                ? surfaceFixed.prefix(1).uppercased() + surfaceFixed.dropFirst() : surfaceFixed
            replacements.append((matches[i + 1].range, surface))
        }
        let out = NSMutableString(string: text)
        for (range, surface) in replacements.reversed() {
            out.replaceCharacters(in: range, with: surface)
        }
        return out as String
    }

    private static func normalizedWord(_ w: String) -> String {
        w.lowercased().replacingOccurrences(of: "’", with: "'")
    }

    // MARK: - Tidy

    private static func tidy(_ text: String) -> String {
        preservingCode(in: text, tidySpacing)
    }

    /// Protect literal code while formatting the surrounding prose.
    private static func preservingCode(in text: String, _ transform: (String) -> String) -> String {
        let ns = text as NSString
        let spans = codeSpan.matches(in: text, range: NSRange(location: 0, length: ns.length)).map(\.range)
        guard !spans.isEmpty else { return transform(text) }
        let pieces = spans.map { ns.substring(with: $0) }
        let masked = NSMutableString(string: text)
        for (i, range) in spans.enumerated().reversed() {
            masked.replaceCharacters(in: range, with: "\u{E000}\(i)\u{E001}")
        }
        var r = transform(masked as String)
        for (i, piece) in pieces.enumerated() {
            r = r.replacingOccurrences(of: "\u{E000}\(i)\u{E001}", with: piece)
        }
        return r
    }

    private static func tidySpacing(_ text: String) -> String {
        var r = text
        r = r.replacingOccurrences(of: #"(?<=\S)[ \t]{2,}"#, with: " ", options: .regularExpression)
        r = r.replacingOccurrences(of: #"[ \t]+([,.!?;:])"#, with: "$1", options: .regularExpression)
        r = r.replacingOccurrences(of: #",{2,}"#, with: ",", options: .regularExpression)
        r = r.replacingOccurrences(of: #",([.!?])"#, with: "$1", options: .regularExpression)
        r = r.replacingOccurrences(of: #"(?m)^[ \t]*,[ \t]*"#, with: "", options: .regularExpression)
        r = r.replacingOccurrences(of: #"(?m)[ \t]+$"#, with: "", options: .regularExpression)
        return r
    }

    // MARK: - Broken sentence ends from the recogniser

    private static let brokenStop = try! NSRegularExpression(pattern:
        #"(?<![\d.]|\b(?:etc|vs|e\.g|i\.e|mr|mrs|ms|dr|st|no|approx|a\.m|p\.m|inc|ltd|jr|sr))\.[ \t]+(?=\p{Ll})(?![\p{Ll}\p{M}\p{N}]*\p{Lu})"#)

    /// A stop followed by a lowercase function word is joined back before the formatter capitalises it. Runs on the
    /// raw transcript.
    static func joinBrokenSentences(_ raw: String) -> String {
        let ns = raw as NSString
        let protected = protectedRanges(ns)
        let out = NSMutableString(string: raw)
        for m in brokenStop.matches(in: raw, range: NSRange(location: 0, length: ns.length)).reversed()
        where !overlaps(m.range, protected) {
            out.replaceCharacters(in: m.range, with: " ")
        }
        return out as String
    }
}
