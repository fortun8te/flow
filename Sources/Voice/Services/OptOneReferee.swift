import Foundation

/// Opt+1's referee. A model edit is never taken or thrown away whole: it is aligned with what was typed
/// (word groups, so splits and joins line up: "figu rei tout" <-> "Figure it out") and each group is
/// judged on its own. Spelling, casing, apostrophes, split and joined words pass; a changed number,
/// link, name or negation, an added or dropped word, or a reworded phrase goes back to what was typed.
/// The deterministic repair then finishes what the model left ("Odenst" -> "doesn't").
enum OptOneReferee {
    struct Result: Equatable {
        let text: String
        /// Model groups taken back to the typed words, with a short reason each.
        let reverted: [String]
        let modelGroupsKept: Int
        /// The model's accepted changes alone, before the conservative repair (for the card's "who did what").
        var merged: String = ""
    }

    // MARK: Entry points

    /// The fast path on its own: deterministic repair of the typed text.
    static func deterministic(_ source: String, protectedTerms: [String], wait: Bool = false,
                              deadline: ContinuousClock.Instant? = nil, startsSentence: Bool = true) -> String {
        let repaired = TypoRepair.shared.repair(TypoRepair.removeFillers(normalizeTypedSource(source)), protectedTerms: protectedTerms,
                                                conservative: false, wait: wait, deadline: deadline).text
        let adjusted = startsSentence ? repaired : preservingMidSentenceStart(repaired, original: source, protectedTerms: protectedTerms)
        return finalize(TypoRepair.capitalizeSentences(adjusted, startsSentence: startsSentence), source: source) ?? source
    }

    /// The model's edit, judged group by group, then the conservative repair of what is left.
    static func finish(source: String, model: String, protectedTerms: [String], wait: Bool = false,
                       deadline: ContinuousClock.Instant? = nil, startsSentence: Bool = true) -> Result {
        let typed = normalizeTypedSource(source)
        // A model that made bullets out of plain prose is corrected before the words are judged (27 Nov 2026).
        let flattened = DictationParagraphs.flattenHallucinatedBullets(candidate: model, original: source)
        let merged = merge(source: typed, candidate: flattened, protectedTerms: protectedTerms)
        let unfilled = TypoRepair.removeFillers(merged.text)
        let post = TypoRepair.shared.repair(unfilled, protectedTerms: protectedTerms, conservative: true,
                                            wait: wait, deadline: deadline, typedText: source).text
        let adjustedPost = startsSentence ? post : preservingMidSentenceStart(post, original: source, protectedTerms: protectedTerms)
        let adjustedUnfilled = startsSentence ? unfilled : preservingMidSentenceStart(unfilled, original: source, protectedTerms: protectedTerms)
        let text = finalize(TypoRepair.capitalizeSentences(adjustedPost, startsSentence: startsSentence), source: source)
            ?? finalize(TypoRepair.capitalizeSentences(adjustedUnfilled, startsSentence: startsSentence), source: source) ?? source
        return Result(text: text, reverted: merged.reverted, modelGroupsKept: merged.modelGroupsKept, merged: merged.text)
    }

    /// For mid-sentence selections, restore a lowercase opening if the speaker typed lowercase and the
    /// result is not a proper noun, initialism, honorific or "I".
    static func preservingMidSentenceStart(_ text: String, original: String, protectedTerms: [String] = []) -> String {
        let origTrim = original.trimmingCharacters(in: .whitespacesAndNewlines)
        guard origTrim.first?.isLowercase == true else { return text }
        guard let firstVisible = text.firstIndex(where: { !$0.isWhitespace }) else { return text }
        let core = String(text[firstVisible...])
        guard let ch = core.first, ch.isUppercase else { return text }
        let userKeys = TypoRepair.shared.userKeyMap(protectedTerms)
        let isProper: (String) -> Bool = { word in
            userKeys[TypoRepair.key(word)] != nil || ProperNounVocabulary.current().contains(word)
        }
        guard !PasteFieldContext.keepsCapital(core, isProperNoun: isProper) else { return text }
        return String(text[..<firstVisible]) + ch.lowercased() + text[text.index(after: firstVisible)...]
    }

    /// Resolve confirmed keyboard slips before a model or the lexicon can guess at their meaning.
    static func normalizeTypedSource(_ source: String) -> String {
        let corrected = TypoRepair.outsideLinks(source) { text in
            let spaced = confirmedSpacing.reduce(text) { text, fix in
                fix.pattern.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text),
                                                     withTemplate: fix.replacement)
            }
            return TypoRepair.applyPersonalDictionary(spaced, dictionary: confirmedTyping)
        }
        return repairExtendFurther(corrected)
    }

    private static let confirmedTyping = [
        "rly": "really",
        "theiongs": "the things",
        "itjoieljdoes": "it does",
        "arehjsut": "are just",
        "fucikingwerid": "fucking weird",
        "gmraemerimporvmenets": "grammar improvements",
    ]

    private static let confirmedSpacing: [(pattern: NSRegularExpression, replacement: String)] = [
        (#"\b([Jj])us[ \t]+tsome\b"#, "$1ust some"),
        (#"\b([Mm])akes[ \t]+ure\b"#, "$1ake sure"),
        (#"\b([Ee])nve[ \t]+imores\b"#, "$1ven more"),
        (#"\bpsellingim[ \t]+piorveoments\b"#, "spelling improvements"),
        (#"\bPsellingim[ \t]+piorveoments\b"#, "Spelling improvements"),
    ].map { (try! NSRegularExpression(pattern: $0.0), $0.1) }

    /// After "extend", the typed "i" can own the leading "t" of a misspelling of "further".
    /// Resolve this before either route judges the words independently.
    private static func repairExtendFurther(_ source: String) -> String {
        TypoRepair.outsideLinks(source) { text in
            let original = text as NSString
            let result = NSMutableString(string: text)
            let matches = extendFurtherPattern.matches(in: text, range: NSRange(location: 0, length: original.length))
            for match in matches.reversed() {
                let missingBoundary = original.substring(with: match.range(at: 2))
                guard missingBoundary.lowercased() == "furheter"
                    || TypoRepair.typoCost(missingBoundary, "further") <= 4.25 else { continue }
                result.replaceCharacters(in: match.range(at: 1), with: "it further")
            }
            return result as String
        }
    }
    private static let extendFurtherPattern = try! NSRegularExpression(pattern: #"\b(?i:extend) (i t(fur\p{L}*))\b"#)

    /// What every Opt+1 result ends with (also after the name and layout passes): the user's links exactly as typed, their
    /// shorthand in their casing (idk, lol, pls), no double spaces inside a line and no new run of blank lines.
    static func keepTyped(_ text: String, source: String) -> String {
        var out = TypoRepair.keepTypedSlangCasing(TypoRepair.restoreTypedLinks(text, typed: source), typed: source)
        // Restore Markdown image syntax `![alt](url)` if a model split `!` from `[alt](url)` ("properly! [Screenshot...]").
        out = restoreMarkdownImages(out, source: source)
        out = out.replacingOccurrences(of: #"(?<=\S)[ \t]{2,}(?=\S)"#, with: " ", options: .regularExpression)
        out = matchingApostrophes(out, source: source)
        if !source.contains("\n\n\n") {
            out = out.replacingOccurrences(of: #"\n[ \t]*\n(?:[ \t]*\n)+"#, with: "\n\n", options: .regularExpression)
        }
        return out
    }

    private static let markdownImagePattern = try! NSRegularExpression(pattern: #"!\[[^\]\n]+\]\([^\)\n]+\)"#)

    /// Repairs Markdown image attachments `![alt](url)` when an edit inserted whitespace between `!` and `[alt](url)`.
    static func restoreMarkdownImages(_ text: String, source: String) -> String {
        let srcNS = source as NSString
        let matches = markdownImagePattern.matches(in: source, range: NSRange(location: 0, length: srcNS.length))
        guard !matches.isEmpty else { return text }
        var result = text
        for m in matches {
            let full = srcNS.substring(with: m.range)
            guard !result.contains(full) else { continue }
            let bracketed = String(full.dropFirst()) // "[alt](url)"
            let brokenPattern = #"![ \t]+"# + NSRegularExpression.escapedPattern(for: bracketed)
            result = result.replacingOccurrences(of: brokenPattern, with: full, options: .regularExpression)
        }
        return result
    }

    /// Keeps the typed apostrophe style inside words: a text typed with ’ (I’m, don’t) does not come back
    /// with a mix of ’ and ' (28 Nov 2026, "don’t" -> "don't" beside "I’m"). Mixed or no apostrophes: unchanged.
    static func matchingApostrophes(_ text: String, source: String) -> String {
        let curly = source.range(of: #"\p{L}’\p{L}"#, options: .regularExpression) != nil
        let straight = source.range(of: #"\p{L}'\p{L}"#, options: .regularExpression) != nil
        guard curly != straight else { return text }
        let (from, to) = curly ? ("'", "’") : ("’", "'")
        return TypoRepair.outsideLinks(text) {
            $0.replacingOccurrences(of: "(?<=\\p{L})" + from + "(?=\\p{L})", with: to, options: .regularExpression)
        }
    }

    /// Restores the typed outer whitespace and checks that no link or number went missing.
    static func finalize(_ text: String, source: String) -> String? {
        let lead = String(source.prefix { $0.isWhitespace })
        let trail = String(source.reversed().prefix { $0.isWhitespace }.reversed())
        let core = keepTyped(text, source: source).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !core.isEmpty else { return nil }
        let result = lead + core + trail
        for token in protectedTokens(source) where !result.contains(token) { return nil }
        return result
    }

    /// Links and anything with a digit, as typed. These must come through untouched.
    static func protectedTokens(_ text: String) -> [String] {
        let ns = text as NSString
        return protectedTokenPattern.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range) }
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: ".,!?;:)\"'")) }
            .filter { !$0.isEmpty && !$0.allSatisfy(\.isLetter) }
    }
    private static let protectedTokenPattern = try! NSRegularExpression(pattern: #"!?\[[^\]\n]+\]\([^\)\n]+\)|(?:https?|t3-context|file)://\S+|www\.\S+|\d+(?:[.,:]\d+)*"#)

    // MARK: Alignment

    private static let wordPattern = try! NSRegularExpression(pattern: #"!?\[[^\]\n]+\]\([^\)\n]+\)|(?:https?|t3-context|file)://\S+|www\.\S+|[\p{L}\p{N}]+(?:['’][\p{L}]+)*"#)

    private struct Word {
        let text: String
        let range: NSRange
        let letters: String
    }

    private static func words(_ s: String) -> [Word] {
        let ns = s as NSString
        return wordPattern.matches(in: s, range: NSRange(location: 0, length: ns.length)).map { m in
            let t = ns.substring(with: m.range)
            return Word(text: t, range: m.range,
                        letters: t.lowercased().replacingOccurrences(of: "'", with: "").replacingOccurrences(of: "’", with: ""))
        }
    }

    /// Groups of (source a..<b, candidate c..<d): exact matches anchor, the gaps between are aligned with
    /// up to three words a side by keyboard cost.
    private static func align(_ s: [Word], _ t: [Word]) -> [(Int, Int, Int, Int)] {
        let n = s.count, m = t.count
        // Longest common subsequence of exact (case- and apostrophe-free) words.
        var lcs = [Int](repeating: 0, count: (n + 1) * (m + 1))
        if n > 0 && m > 0 {
            for i in stride(from: n - 1, through: 0, by: -1) {
                for j in stride(from: m - 1, through: 0, by: -1) {
                    lcs[i * (m + 1) + j] = s[i].letters == t[j].letters
                        ? lcs[(i + 1) * (m + 1) + j + 1] + 1
                        : max(lcs[(i + 1) * (m + 1) + j], lcs[i * (m + 1) + j + 1])
                }
            }
        }
        var anchors: [(Int, Int)] = []
        var i = 0, j = 0
        while i < n && j < m {
            if s[i].letters == t[j].letters { anchors.append((i, j)); i += 1; j += 1 }
            else if lcs[(i + 1) * (m + 1) + j] >= lcs[i * (m + 1) + j + 1] { i += 1 } else { j += 1 }
        }
        var groups: [(Int, Int, Int, Int)] = []
        var si = 0, tj = 0
        for (ai, aj) in anchors + [(n, m)] {
            if ai > si || aj > tj { groups += alignGap(s, si, ai, t, tj, aj) }
            if ai < n { groups.append((ai, ai + 1, aj, aj + 1)) }
            si = ai + 1; tj = aj + 1
        }
        return groups
    }

    private static func alignGap(_ s: [Word], _ s0: Int, _ s1: Int, _ t: [Word], _ t0: Int, _ t1: Int) -> [(Int, Int, Int, Int)] {
        let n = s1 - s0, m = t1 - t0
        if n == 0 || m == 0 { return [(s0, s1, t0, t1)] }
        if n > 40 || m > 40 { return [(s0, s1, t0, t1)] }
        let inf = Float.greatestFiniteMagnitude
        var d = [Float](repeating: inf, count: (n + 1) * (m + 1))
        var back = [(Int, Int)](repeating: (0, 0), count: (n + 1) * (m + 1))
        d[0] = 0
        for i in 0...n {
            for j in 0...m {
                let here = d[i * (m + 1) + j]
                guard here < inf else { continue }
                for a in 0...3 {
                    for b in 0...3 {
                        guard a + b > 0, i + a <= n, j + b <= m, !((a == 0 || b == 0) && a + b > 1) else { continue }
                        let cost: Float
                        if a == 0 || b == 0 {
                            cost = 6
                        } else {
                            let src = s[(s0 + i)..<(s0 + i + a)], tgt = t[(t0 + j)..<(t0 + j + b)]
                            let ls = src.map(\.letters).joined(), lt = tgt.map(\.letters).joined()
                            let rawCost = TypoRepair.typoCost(src.map(\.letters).joined(separator: " "),
                                                              tgt.map(\.letters).joined(separator: " "))
                            cost = ls == lt ? 0 : ((a == 1 && b == 1) ? min(rawCost, 9) : rawCost) + Float(a + b - 2)
                        }
                        let k = (i + a) * (m + 1) + j + b
                        if here + cost < d[k] { d[k] = here + cost; back[k] = (i, j) }
                    }
                }
            }
        }
        var groups: [(Int, Int, Int, Int)] = []
        var i = n, j = m
        while i > 0 || j > 0 {
            let (pi, pj) = back[i * (m + 1) + j]
            groups.append((s0 + pi, s0 + i, t0 + pj, t0 + j))
            i = pi; j = pj
        }
        return groups.reversed()
    }

    // MARK: Judging a group

    private static let negations: Set<String> = ["not", "no", "never", "nothing", "nobody", "none", "nor", "cannot", "without"]
    private static func isNegation(_ w: String) -> Bool {
        let l = w.lowercased().replacingOccurrences(of: "’", with: "'")
        return negations.contains(l) || l.hasSuffix("n't") || ["dont", "doesnt", "didnt", "cant", "wont", "isnt", "arent",
            "wasnt", "werent", "havent", "hasnt", "shouldnt", "wouldnt", "couldnt"].contains(l)
    }
    private static let expansions: [String: Set<String>] = ["u": ["you"], "ur": ["your", "you're"], "im": ["i'm"], "ive": ["i've"]]

    private static let singleGlueWords: Set<String> = [
        "a", "an", "the", "to", "is", "are", "was", "were", "be", "am", "of", "in", "on", "for"
    ]
    private static let grammarSinglePairs: [String: Set<String>] = [
        "was": ["were"], "were": ["was"],
        "is": ["are"], "are": ["is"],
        "am": ["is", "are"],
        "has": ["have"], "have": ["has"],
        "does": ["do"], "do": ["does"],
        "a": ["an"], "an": ["a"],
        "their": ["there", "they're"], "there": ["their", "they're"], "they're": ["their", "there"], "theyre": ["they're", "their", "there"],
        "your": ["you're"], "you're": ["your"], "youre": ["your", "you're"],
        "its": ["it's"], "it's": ["its"],
        "then": ["than"], "than": ["then"],
        "to": ["too"], "too": ["to"],
        "lose": ["loose"], "loose": ["lose"],
        "affect": ["effect"], "effect": ["affect"],
        "whose": ["who's"], "who's": ["whose"], "whos": ["whose", "who's"],
        "whether": ["weather"], "weather": ["whether"],
        "hear": ["here"], "here": ["hear"]
    ]
    private static let grammarPhrasePairs: [String: Set<String>] = [
        "could of": ["could have"], "would of": ["would have"], "should of": ["should have"],
        "must of": ["must have"], "might of": ["might have"],
        "alot": ["a lot"], "aswell": ["as well"], "atleast": ["at least"],
        "infront": ["in front"], "eachother": ["each other"], "noone": ["no one"],
        "thankyou": ["thank you"],
        "everyday": ["every day"], "every day": ["everyday"],
        "anymore": ["any more"], "any more": ["anymore"],
    ]
    private static let inflectionSuffixes = ["ies", "ied", "ing", "es", "ed", "er", "est", "s", "d"]

    /// Safe grammar, confusable and inflection repairs allowed even when keyboard edit distance is larger.
    /// Never changes numbers, links, negations or protected user dictionary entries.
    static func isGrammarRepair(_ src: [String], _ tgt: [String], lexicon: TypoRepair.Lexicon?,
                                userKeys: [String: String]) -> Bool {
        func hasDigitOrLink(_ w: String) -> Bool { w.contains(where: \.isNumber) || w.hasPrefix("http") || w.hasPrefix("www.") }
        if src.contains(where: hasDigitOrLink) || tgt.contains(where: hasDigitOrLink) { return false }
        if src.filter(isNegation).count != tgt.filter(isNegation).count { return false }
        for w in src where w.count >= 3 && userKeys[TypoRepair.key(w)] != nil { return false }

        if src.isEmpty && tgt.count == 1 {
            return singleGlueWords.contains(tgt[0].lowercased())
        }
        let sLower = src.map { $0.lowercased().replacingOccurrences(of: "’", with: "'") }
        let tLower = tgt.map { $0.lowercased().replacingOccurrences(of: "’", with: "'") }
        if sLower.count == 1 && tLower.count == 1 {
            let a = sLower[0], b = tLower[0]
            if let allowed = grammarSinglePairs[a], allowed.contains(b) { return true }
            if a.count >= 3, b.count >= 3, a != b, let lex = lexicon,
               TypoRepair.shared.isKnown(src[0], lexicon: lex, userKeys: userKeys),
               TypoRepair.shared.isKnown(tgt[0], lexicon: lex, userKeys: userKeys) {
                for suf in inflectionSuffixes {
                    if a + suf == b || b + suf == a { return true }
                }
                if a.hasSuffix("y"), (a.dropLast() + "ies" == b || a.dropLast() + "ied" == b) { return true }
                if b.hasSuffix("y"), (b.dropLast() + "ies" == a || b.dropLast() + "ied" == a) { return true }
            }
        }
        if let allowed = grammarPhrasePairs[sLower.joined(separator: " ")],
           allowed.contains(tLower.joined(separator: " ")) { return true }
        // "doesn't works" -> "doesn't work", "don't knows" -> "don't know"
        if sLower.count == 2, tLower.count == 2,
           ["dont", "don't", "doesnt", "doesn't", "didnt", "didn't"].contains(tLower[0]),
           ["dont", "don't", "doesnt", "doesn't", "didnt", "didn't"].contains(sLower[0]),
           sLower[1].count >= 4,
           (sLower[1] == tLower[1] + "s" || sLower[1] == tLower[1] + "es" || tLower[1] == sLower[1] + "s") {
            return true
        }
        return false
    }

    static func groupVerdict(_ src: [String], _ tgt: [String], protectedTerms: [String] = []) -> (ok: Bool, reason: String) {
        func letters(_ ws: [String]) -> String {
            ws.map { $0.lowercased().replacingOccurrences(of: "'", with: "").replacingOccurrences(of: "’", with: "") }.joined()
        }
        if src.isEmpty && tgt.isEmpty { return (true, "") }
        let ls = letters(src), lt = letters(tgt)
        if ls == lt {
            if src.count + tgt.count > 2, src.map({ letters([$0]) }) != tgt.map({ letters([$0]) }),
               let lex = TypoRepair.shared.lexicon(wait: true) {
                let keys = TypoRepair.shared.userKeyMap(protectedTerms)
                func known(_ word: String) -> Bool { TypoRepair.shared.isKnown(word, lexicon: lex, userKeys: keys) }
                if src.allSatisfy(known), !tgt.allSatisfy(known) {
                    return (false, "broke a valid word boundary")
                }
            }
            // The user's shorthand in capitals ("idk" -> "IDK") is not a fix (27 Nov 2026: 71 times in 50 runs).
            if src.count == tgt.count {
                for (a, b) in zip(src, tgt) where a == a.lowercased() && b.count > 1 && b == b.uppercased() && a != b {
                    let l = a.lowercased()
                    if TypoRepair.typedCaseInitialisms.contains(l) || TypoRepair.typedCaseShortWords.contains(l) {
                        return (false, "slang casing")
                    }
                }
            }
            return (true, "case")
        }
        let sl = src.joined(separator: " ").lowercased().replacingOccurrences(of: "’", with: "'")
        let tl = tgt.joined(separator: " ").lowercased().replacingOccurrences(of: "’", with: "'")
        if let allowed = expansions[sl], allowed.contains(tl) { return (true, "expand") }
        if semanticConfusions[sl] == tl { return (false, "changed meaning") }
        func hasDigitOrLink(_ w: String) -> Bool { w.contains(where: \.isNumber) || w.hasPrefix("http") || w.hasPrefix("www.") }
        for w in src where hasDigitOrLink(w) && !tgt.contains(w) { return (false, "number or link") }
        for w in tgt where hasDigitOrLink(w) && !src.contains(w) { return (false, "new number") }
        let userKeys = TypoRepair.shared.userKeyMap(protectedTerms)
        // A name or dictionary entry typed right stays as typed.
        for w in src where w.count >= 3 {
            let k = TypoRepair.key(w)
            if userKeys[k] != nil, !tgt.contains(where: { TypoRepair.key($0) == k }) { return (false, "dictionary word") }
        }
        let lex = TypoRepair.shared.lexicon(wait: true)
        if isGrammarRepair(src, tgt, lexicon: lex, userKeys: userKeys) {
            return (true, "grammar")
        }
        if src.isEmpty { return (false, "added words") }
        if tgt.isEmpty {
            if src.count == 1, src[0].count == 1, !["a", "i"].contains(src[0].lowercased()) { return (true, "stray letter") }
            if src.allSatisfy({ TypoRepair.fillerWords.contains($0.lowercased()) }) { return (true, "filler") }
            return (false, "dropped words")
        }
        let cost = TypoRepair.typoCost(src.joined(separator: " "), tgt.joined(separator: " "))
        let length = Float(max(ls.count, 1))
        var garbled = false
        var targetKnown = true
        if let lex {
            garbled = src.contains { !TypoRepair.shared.isKnown($0, lexicon: lex, userKeys: userKeys) }
            targetKnown = tgt.allSatisfy { TypoRepair.shared.isKnown($0, lexicon: lex, userKeys: userKeys) || $0.first?.isUppercase == true }
        }
        var limit = garbled && targetKnown ? 2.5 + 0.9 * length : 1.6 + 0.55 * length
        if !garbled, src.count == tgt.count { limit = min(limit, 3.5) }
        // One word to several ("blal's" -> "bla balls", 28 Nov 2026) needs letters that are almost the same.
        // A missing space after a contraction is a plain split: "let’say" -> "let's say" (28 Nov 2026).
        let contractionSplit = src.count == 1 && tgt.count == 2
            && src[0].contains(where: { $0 == "'" || $0 == "’" }) && tgt[0].contains(where: { $0 == "'" || $0 == "’" })
            && lt.count == ls.count + 1 && lt.indices.contains(where: { var c = lt; c.remove(at: $0); return c == ls })
        if contractionSplit { return (true, "contraction split") }
        if src.count == 1, tgt.count >= 2, cost > 1.5 {
            let split = tgt.map { $0.lowercased() }
            if garbled, split.count == 2, let lex,
               split.allSatisfy({ TypoRepair.shared.isKnown($0, lexicon: lex, userKeys: userKeys) }),
               hasAnchoredSplit(ls, first: split[0], second: split[1]) {
                return (true, "spelling and spacing")
            }
            return (false, "one word split")
        }
        if !garbled, !targetKnown { return (false, "introduced unknown words") }
        // Two or more typed words merging into one ("ah shi" -> "Shi", "sm wwierd" -> "weird") is only allowed
        // when the joined letters are genuinely a split single word ("some thnig" -> "something"), not a dropped word.
        if src.count >= 2, tgt.count == 1 {
            let nonFillers = src.filter { !TypoRepair.fillerWords.contains($0.lowercased()) }
            if nonFillers.count >= 2, TypoRepair.typoCost(ls, lt) > 2.5 {
                return (false, "merged distinct words")
            }
        }
        // Collapsing elongated consecutive duplicate letters ("idkkk" -> "idk", "sooooo" -> "so") is safe when target is known.
        if src.count == 1, tgt.count == 1, garbled, targetKnown, isRepeatedLetterReduction(ls, to: lt) {
            return (true, "repeat")
        }
        // Heavily scrambled long unknown words ("reocngizgealbiy" -> "recognizably", "descirpions" -> "descriptions"):
        // safe when the first letter matches and >=75% of the letters overlap as a multiset, with no negation flip.
        if src.count == 1, tgt.count == 1, garbled, targetKnown,
           src.filter(isNegation).count == tgt.filter(isNegation).count,
           isScrambledLongWordMatch(ls, to: lt) {
            return (true, "scrambled")
        }
        // A short garbled word is a wild guess unless it is a near miss: "fovic" -> "Office" changes the first letter
        // to one that is not next to it on the keyboard, so it is refused. Other short garbles get a tight limit.
        if src.count == 1, tgt.count == 1, garbled, ls.count <= 5 {
            limit = min(limit, 2.0)
            if let a = ls.first, let b = lt.first, a != b, !keyboardNeighbours(a, b) {
                return (false, "short word, first letter changed")
            }
        }
        guard cost <= limit else { return (false, String(format: "reworded %.1f/%.1f", cost, limit)) }
        if src.filter(isNegation).count != tgt.filter(isNegation).count, cost > 2.5 + 0.25 * length {
            return (false, "negation")
        }
        return (true, String(format: "typo %.1f", cost))
    }

    private static let semanticConfusions = [
        "really": "rally", "rally": "really",
        "things": "songs", "songs": "things",
        "even": "eve",
    ]

    /// One half must already be present in the joined token (with one close typo on the other), OR both halves
    /// are known words whose concatenation is within tight keyboard edit distance of the garbled single token
    /// ("makesure" -> "make sure", "itsnot" -> "it's not", "reallymaek" -> "really make").
    private static func hasAnchoredSplit(_ joined: String, first: String, second: String) -> Bool {
        let fClean = first.replacingOccurrences(of: "'", with: "").replacingOccurrences(of: "’", with: "")
        let sClean = second.replacingOccurrences(of: "'", with: "").replacingOccurrences(of: "’", with: "")
        if fClean.count >= 2, sClean.count >= 2, joined.count >= 5,
           joined.first == fClean.first,
           TypoRepair.typoCost(joined, fClean + sClean) <= 2.2 {
            return true
        }
        guard fClean.count >= 4, sClean.count >= 4, joined.count >= 8 else { return false }
        func close(_ typed: Substring, to word: String) -> Bool {
            typed.count >= 3 && typed.first == word.first && TypoRepair.typoCost(String(typed), word) <= 2.4
        }
        return (joined.hasPrefix(fClean) && close(joined.dropFirst(fClean.count), to: sClean))
            || (joined.hasSuffix(sClean) && close(joined.dropLast(sClean.count), to: fClean))
    }

    /// True when a long garbled token (>=8 letters) shares its opening letter, similar length, and >=75%
    /// letter-multiset overlap with a known target word (catches heavy keyboard scrambling like "reocngizgealbiy").
    static func isScrambledLongWordMatch(_ typed: String, to target: String) -> Bool {
        guard typed.count >= 8, target.count >= 7,
              abs(typed.count - target.count) <= 3,
              typed.first == target.first else { return false }
        var counts: [Character: Int] = [:]
        for ch in typed { counts[ch, default: 0] += 1 }
        var shared = 0
        for ch in target {
            if let c = counts[ch], c > 0 {
                shared += 1
                counts[ch] = c - 1
            }
        }
        let denom = max(typed.count, target.count)
        return Double(shared) / Double(denom) >= 0.75
    }

    private static func isRepeatedLetterReduction(_ typed: String, to target: String) -> Bool {
        let a = Array(typed), b = Array(target)
        guard a.count > b.count, b.count >= 2 else { return false }
        var ai = 0, bi = 0
        while ai < a.count, bi < b.count {
            if a[ai] == b[bi] {
                ai += 1; bi += 1
            } else if ai > 0 && a[ai] == a[ai - 1] {
                ai += 1
            } else {
                return false
            }
        }
        guard bi == b.count else { return false }
        while ai < a.count {
            guard ai > 0 && a[ai] == a[ai - 1] else { return false }
            ai += 1
        }
        return true
    }

    // MARK: Merge

    static func merge(source: String, candidate raw: String, protectedTerms: [String] = []) -> Result {
        let candidate = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let sw = words(source), tw = words(candidate)
        guard !tw.isEmpty, !sw.isEmpty else { return Result(text: source, reverted: ["empty"], modelGroupsKept: 0) }
        let src = source as NSString, cand = candidate as NSString
        let groups = align(sw, tw)
        var out = ""
        var reverted: [String] = []
        var kept = 0
        var candCursor = 0   // utf16 offset in candidate already emitted
        // Text before the first word: the candidate's, unless it added words there (it cannot: no words).
        if let first = tw.first { out += cand.substring(to: first.range.location); candCursor = first.range.location }
        // "i tfurheter" -> model "I further": the typed "t" belongs to "i" ("it further", 27 Nov 2026).
        var shiftedBody: [Int: String] = [:]
        var prevDroppedLineOpener = false
        var prevRevertedDrop = false
        let mergeUserKeys = TypoRepair.shared.userKeyMap(protectedTerms)
        let mergeProperNouns = ProperNounVocabulary.current()
        if groups.count > 1 {
            for g in 1..<groups.count {
                let (a0, a1, b0, b1) = groups[g - 1], (i0, i1, j0, j1) = groups[g]
                guard a1 - a0 == 1, b1 - b0 == 1, i1 - i0 == 1, j1 - j0 == 1 else { continue }
                let p = sw[a0], s = sw[i0], pt = tw[b0], t = tw[j0]
                let typedGap = src.substring(with: NSRange(location: NSMaxRange(p.range), length: s.range.location - NSMaxRange(p.range)))
                guard typedGap == " ", p.letters == pt.letters, s.letters != t.letters else { continue }
                let leftStart = max(0, pt.range.location - 80)
                let left = cand.substring(with: NSRange(location: leftStart, length: pt.range.location - leftStart))
                let rightEnd = min(cand.length, NSMaxRange(t.range) + 60)
                let right = cand.substring(with: NSRange(location: NSMaxRange(t.range), length: rightEnd - NSMaxRange(t.range)))
                if let p2 = TypoRepair.shiftedBoundary(previous: p.text, shown: pt.text, typed: s.text, fixed: t.text,
                                                        left: left, right: right) {
                    shiftedBody[g - 1] = p2
                }
            }
        }
        for (g, (i0, i1, j0, j1)) in groups.enumerated() {
            let sWords = sw[i0..<i1].map(\.text), tWords = tw[j0..<j1].map(\.text)
            var verdict = groupVerdict(sWords, tWords, protectedTerms: protectedTerms)
            // When "could"/"would"/"should"/"must"/"might" stays anchored before "of" -> "have", allow the pair repair.
            if !verdict.ok, i0 > 0, sWords.count == 1, tWords.count == 1,
               sWords[0].lowercased() == "of", tWords[0].lowercased() == "have",
               ["could", "would", "should", "must", "might"].contains(sw[i0 - 1].letters) {
                verdict = (true, "grammar")
            }
            // Context-aware grammar (4 Dec 2026): these fixes need the word before the group, which only
            // the alignment knows. The model saw the sentence; each is a combination never correct as typed,
            // and DictationFinalPass fixes the same ones when the model route is cold.
            if !verdict.ok, sWords.count == 1, tWords.count == 1, i0 > 0 {
                let prev = sw[i0 - 1].text.lowercased()
                let s = sWords[0].lowercased().replacingOccurrences(of: "'", with: "").replacingOccurrences(of: "’", with: "")
                let t = tWords[0].lowercased().replacingOccurrences(of: "'", with: "").replacingOccurrences(of: "’", with: "")
                if prev == "i", (s == "is" || s == "are"), t == "am" {
                    verdict = (true, "grammar")
                } else if ["have", "has", "had"].contains(prev) || prev.hasSuffix("'ve") || prev.hasSuffix("'d")
                            || prev.hasSuffix("’ve") || prev.hasSuffix("’d"),
                          let fixed = DictationFinalPass.pastParticiples[s], t == fixed {
                    verdict = (true, "grammar")
                } else if ["he", "she", "it"].contains(prev), s == "dont", t == "doesnt" {
                    verdict = (true, "grammar")
                } else if ["they", "we", "you", "i"].contains(prev), s == "doesnt", t == "dont" {
                    verdict = (true, "grammar")
                }
            }
            // A "/" or "&" between two words is a separator, not content (4 Dec 2026, the
            // "grammer/ actual" run where the model correctly wrote "and" and the referee blocked
            // it): writing it out as "and" or "or" keeps the list or the choice. Without the
            // separator an inserted word is still an added word and goes back to what was typed.
            if !verdict.ok, verdict.reason == "added words", i1 == i0, i0 > 0,
               tWords.count == 1, ["and", "or"].contains(tWords[0].lowercased()) {
                let gapStart = sw[i0 - 1].range.location + sw[i0 - 1].range.length
                let gap = src.substring(with: NSRange(location: gapStart, length: sw[i0].range.location - gapStart))
                if gap.contains("/") || gap.contains("&") {
                    verdict = (true, "grammar")
                }
            }
            // Separator before this group: the candidate's, with the typed line breaks.
            var sep = ""
            if j1 > j0 { sep = cand.substring(with: NSRange(location: candCursor, length: tw[j0].range.location - candCursor)) }
            else { sep = " " }
            if i1 > i0, i0 > 0 {
                let gapStart = sw[i0 - 1].range.location + sw[i0 - 1].range.length
                let gap = src.substring(with: NSRange(location: gapStart, length: sw[i0].range.location - gapStart))
                if let breakStart = gap.firstIndex(where: \.isNewline) {
                    // Only sentence punctuation from the model's side of the break: a list marker it pulled onto the
                    // line ("pill - add tests") belongs to the typed next line, which keeps its own.
                    var punctuation = String(sep.prefix { !$0.isNewline }.filter { ".,;:!?…)]\"”’'".contains($0) })
                    // A line he ended without punctuation keeps it that way: no added "." or "," (21 of 230 runs).
                    if gap[..<breakStart].trimmingCharacters(in: .whitespaces).isEmpty {
                        punctuation = String(punctuation.filter { !Self.addedLineEndMarks.contains($0) })
                    }
                    sep = punctuation + gap[breakStart...]
                } else if sep.contains(where: \.isNewline) {
                    // A break the model added where he typed none: kept only where it is clearly a paragraph or a
                    // cued list. Any other break is flattened to a space.
                    if let kept = allowedModelBreak(sep, previous: out, nextWord: tw[j0].text, source: source) {
                        sep = kept
                    } else {
                        sep = String(sep.map { $0.isNewline ? " " : $0 }).replacingOccurrences(of: "  ", with: " ")
                        if sep.trimmingCharacters(in: .whitespaces).isEmpty { sep = " " }
                    }
                }
            }
            if i0 == 0, j0 == 0 { sep = "" }
            var body: String
            // "the word um": a filler he is talking about stays.
            if verdict.reason == "filler", i1 > i0,
               TypoRepair.fillerIsMentioned(src, at: sw[i0].range) { verdict = (false, "filler mentioned") }
            if verdict.ok || (j1 > j0 && i1 == i0 && false) {
                body = j1 > j0 ? cand.substring(with: NSRange(location: tw[j0].range.location,
                    length: tw[j1 - 1].range.location + tw[j1 - 1].range.length - tw[j0].range.location)) : ""
                if j1 > j0 { kept += 1 }
                if prevRevertedDrop, verdict.reason == "case", sWords.count == 1, tWords.count == 1,
                   sWords[0].first?.isLowercase == true, body.first?.isUppercase == true,
                   !sep.contains(where: \.isNewline),
                   !PasteFieldContext.keepsCapital(body, isProperNoun: { word in
                       mergeUserKeys[TypoRepair.key(word)] != nil || mergeProperNouns.contains(word)
                   }) {
                    body = sWords[0]
                }
                if j1 == j0 {
                    // Dropping a line-opening filler or stray letter must keep typed line breaks intact.
                    if let nl = sep.firstIndex(where: \.isNewline) {
                        sep = String(sep[nl...])
                        while sep.last == " " || sep.last == "\t" { sep.removeLast() }
                        prevDroppedLineOpener = true
                    } else {
                        sep = ""
                    }
                } else if prevDroppedLineOpener {
                    sep = String(sep.drop(while: { $0 == " " || $0 == "\t" }))
                    prevDroppedLineOpener = false
                }
                if j1 > j0 { prevRevertedDrop = false }
                if let shifted = shiftedBody[g] { body = shifted }
            } else if i1 - i0 == j1 - j0, i1 - i0 > 1, verdict.reason != "broke a valid word boundary" {
                // Same number of words: judge each pair on its own.
                var pieces: [String] = []
                for k in 0..<(i1 - i0) {
                    let pair = groupVerdict([sw[i0 + k].text], [tw[j0 + k].text], protectedTerms: protectedTerms)
                    pieces.append(pair.ok ? tw[j0 + k].text : sw[i0 + k].text)
                    if pair.ok { kept += 1 }
                }
                // Keep the candidate's separators between the pair words.
                body = ""
                for k in 0..<pieces.count {
                    if k > 0 {
                        let a = tw[j0 + k - 1].range, b = tw[j0 + k].range
                        body += cand.substring(with: NSRange(location: a.location + a.length, length: b.location - a.location - a.length))
                    }
                    body += pieces[k]
                }
                prevRevertedDrop = false
                reverted.append(verdict.reason + ": " + sWords.joined(separator: " ") + " -> " + tWords.joined(separator: " ") + " (per word)")
            } else {
                body = i1 > i0 ? src.substring(with: NSRange(location: sw[i0].range.location,
                    length: sw[i1 - 1].range.location + sw[i1 - 1].range.length - sw[i0].range.location)) : ""
                if i1 == i0 { sep = "" }   // added words dropped
                else if prevDroppedLineOpener {
                    sep = String(sep.drop(while: { $0 == " " || $0 == "\t" }))
                    prevDroppedLineOpener = false
                }
                prevRevertedDrop = (i1 > i0 && j1 == j0)
                reverted.append(verdict.reason + ": " + sWords.joined(separator: " ") + " -> " + tWords.joined(separator: " "))
            }
            out += sep + body
            if j1 > j0 { candCursor = tw[j1 - 1].range.location + tw[j1 - 1].range.length }
        }
        var tail = cand.substring(from: candCursor)
        if let last = sw.last {
            let typedTail = src.substring(from: NSMaxRange(last.range))
            if !typedTail.contains(where: { Self.addedLineEndMarks.contains($0) }) {
                tail = String(tail.filter { !Self.addedLineEndMarks.contains($0) })
            }
        }
        out += tail
        out = out.replacingOccurrences(of: #"(?<=\S) {2,}(?=\S)"#, with: " ", options: .regularExpression)
        out = out.replacingOccurrences(of: " \n", with: "\n").replacingOccurrences(of: " ,", with: ",")
        let typed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        if let pair = enclosingQuotes(in: typed) {
            let polished = out.trimmingCharacters(in: .whitespacesAndNewlines)
            let inside = enclosingQuotes(in: polished) == nil ? polished : String(polished.dropFirst().dropLast())
            out = String(pair.open) + inside + String(pair.close)
        }
        return Result(text: out, reverted: reverted, modelGroupsKept: kept)
    }

    /// The break a model added where he typed none. Kept at a sentence end before a capital (a new paragraph) once
    /// the paragraph so far has 20 words; or before a list marker after a colon or a sentence end (keeping its list
    /// marker!), when he cued a list or had a colon + comma list. Nil means flatten it to a space.
    static func allowedModelBreak(_ sep: String, previous: String, nextWord: String, source: String) -> String? {
        let punctuation = String(sep.prefix { !$0.isNewline }.filter { ".,;:!?…)]\"”’'".contains($0) })
        let breaks = sep.filter(\.isNewline).count
        let lastLine = sep.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).last.map(String.init) ?? ""
        let marker = lastLine.trimmingCharacters(in: .whitespaces)
        let listStart = marker.range(of: #"^(?:[-*•]|[0-9]{1,3}[.)])$"#, options: .regularExpression) != nil
        let listLead = listStart ? marker + " " : ""
        let before = punctuation.last ?? previous.last(where: { !$0.isWhitespace })
        let sentenceEnd = before.map { ".!?".contains($0) } ?? false
        if breaks >= 2 {
            let chunk = previous.split(whereSeparator: \.isNewline).last ?? ""
            let words = chunk.split(whereSeparator: \.isWhitespace).count
            let startsParagraph = nextWord.first?.isUppercase == true || listStart
            guard (sentenceEnd || (listStart && before == ":")), startsParagraph, words >= 20 else { return nil }
            return punctuation + "\n\n" + listLead
        }
        guard listStart, DictationParagraphs.hasListCue(source) || (before == ":" && source.contains(",")) else { return nil }
        return punctuation + "\n" + listLead
    }

    /// Two letters next to each other on a QWERTY keyboard: a slip of the finger, not a different word.
    static func keyboardNeighbours(_ a: Character, _ b: Character) -> Bool {
        let rows = ["qwertyuiop", "asdfghjkl", "zxcvbnm"]
        func position(_ c: Character) -> (row: Int, x: Double)? {
            for (row, keys) in rows.enumerated() {
                if let index = keys.firstIndex(of: c) {
                    return (row, Double(keys.distance(from: keys.startIndex, to: index)) + Double(row) * 0.5)
                }
            }
            return nil
        }
        guard let p = position(a.lowercased().first ?? a), let q = position(b.lowercased().first ?? b) else { return false }
        return abs(p.row - q.row) <= 1 && abs(p.x - q.x) <= 1.0 && (p.row != q.row || p.x != q.x)
    }

    /// Marks a copy edit may not add where he ended a line or the text without one (a "?" or "!" may stay).
    static let addedLineEndMarks: Set<Character> = [".", ",", ";", ":", "…"]

    private static func enclosingQuotes(in text: String) -> (open: Character, close: Character)? {
        guard text.count > 2, let first = text.first, let last = text.last else { return nil }
        let body = text.dropFirst().dropLast()
        return PolishPostprocessor.wrappingQuotePairs.first {
            first == $0.open && last == $0.close && !body.contains($0.open) && !body.contains($0.close)
        }
    }
}
