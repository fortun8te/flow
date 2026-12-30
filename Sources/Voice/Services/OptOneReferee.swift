import Foundation

/// Opt+1's referee. Spelling, casing, apostrophes, split and joined words pass; a changed number, link, name or
/// negation, an added or dropped word, or a reworded phrase goes back to what was typed. The deterministic repair
/// then finishes what the model left ("Odenst" -> "doesn't").
enum OptOneReferee {
    struct Result: Equatable {
        let text: String
        /// Model groups taken back to the typed words, with a short reason each.
        let reverted: [String]
        let modelGroupsKept: Int
        var merged: String = ""
    }

    // MARK: Entry points

    /// The fast path on its own: deterministic repair of the typed text.
    static func deterministic(_ source: String, protectedTerms: [String], wait: Bool = false,
                              deadline: ContinuousClock.Instant? = nil, startsSentence: Bool = true) -> String {
        let repaired = TypoRepair.shared.repair(TypoRepair.removeFillers(normalizeTypedSource(source)), protectedTerms: protectedTerms,
                                                conservative: false, wait: wait, deadline: deadline,
                                                keyboardVote: UserDefaults.standard.object(forKey: "voice.opt1KeyboardS4") as? Bool ?? true).text
        let adjusted = startsSentence ? repaired : preservingMidSentenceStart(repaired, original: source, protectedTerms: protectedTerms)
        return finalize(TypoRepair.capitalizeSentences(closeUpCommas(adjusted), startsSentence: startsSentence), source: source) ?? source
    }

    /// What Opt+1 applies when no model edit is usable. `prepared` (OptOneProse) only tidies layout; it goes out on
    /// its own only if the repair fails. Runs off the main actor: a long garbled draft takes about a second and the
    /// pill keeps moving.
    static func fallback(_ original: String, prepared: String?, protectedTerms: [String],
                         deadline: ContinuousClock.Instant, startsSentence: Bool) async -> String {
        let draft = residualSpelling(prepared ?? original)
        return await Task.detached(priority: .userInitiated) {
            let repaired = deterministic(draft, protectedTerms: protectedTerms, wait: true, deadline: deadline,
                                         startsSentence: startsSentence)
            return finalize(repaired, source: original) ?? prepared.flatMap { finalize($0, source: original) } ?? original
        }.value
    }

    /// Only between words on one line, never in links or code.
    static func closeUpCommas(_ text: String) -> String {
        guard !OptOneLayout.looksLikeCode(text) else { return text }
        return TypoRepair.outsideLinks(text) {
            $0.replacingOccurrences(of: #"(?<=[\p{L}\p{N}])[ \t]+,(?=[ \t]+\p{L})"#, with: ",", options: .regularExpression)
        }
    }

    /// The model's edit, judged group by group, then the conservative repair of what is left.
    static func finish(source: String, model: String, protectedTerms: [String], wait: Bool = false,
                       deadline: ContinuousClock.Instant? = nil, startsSentence: Bool = true) -> Result {
        let typed = normalizeTypedSource(source)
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
        return repairExtendFurther(repairProjectPhrases(corrected))
    }

    /// Keep a product name plus a glued function word separate. Never split arbitrary English,
    /// or touch a literal, a quote, a filename, or an identifier containing the same letters.
    private static let projectPhrases: [(NSRegularExpression, String)] = [
        (#"(?i)(?<![\w@./-])(quenchmark|opencode|qwen|zephyr|inkling|nemotron)(is|has|was|and|with|for)(?=\s+\p{L})"#, "$1 $2"),
        (#"(?i)\bquenchmark\b(?=[ \t]+(?:is|has|was)[ \t]+artific\w+)"#, "Quenchmark"),
        (#"(?i)\b(artificial|artificail|artifical)[ \t]+(?:annlsysi[ \t]+s|anlay[s]is|analys[iy]s|analsysis|anlysis|analaysis)(?=[ \t]*\+|[ \t]+(?:index|score|benchmark|leaderboard|website)\b)"#, "Artificial Analysis"),
        (#"(?i)\bArtificial Analysis[ \t]*\+[ \t]*(?=\p{L})"#, "Artificial Analysis + "),
        (#"\bflow([’']s)[ \t]+(?=opt(?:ion)?[ \t]*[+]?\s*[12]\b)"#, "Flow$1 "),
        (#"\bopt[ \t]+([12])\b(?=[ \t]+(?:polish\w*|shortcut\w*|and|for|to|in|is)\b)"#, "Opt $1"),
        (#"\b([Ss])te(?=[ \t]+(?:it|this|that|them)[ \t]+(?:all[ \t]+)?up\b)"#, "$1et"),
        (#"\b(?:whateever|hwateever|whatever)i[ \t]+dk\b"#, "whatever idk"),
        (#"\b([Ii])ts(?=[ \t]+not\b)"#, "$1t's"),
        (#"\btoo[ \t]+(it['’]s not)\b"#, "too. $1")
    ].map { (try! NSRegularExpression(pattern: $0.0), $0.1) }

    private static let quotedProjectText = try! NSRegularExpression(pattern: #""[^"\n]*"|“[^”\n]*”|(?<!\w)'[^'\n]+'(?!\w)"#)
    static func repairProjectPhrases(_ source: String) -> String {
        guard !OptOneLayout.looksLikeCode(source) else { return source }
        let ns = source as NSString
        let spans = (DictationFinalPass.protectedRanges(ns) + quotedProjectText.matches(in: source, range: NSRange(location: 0, length: ns.length)).map(\.range)).sorted { $0.location < $1.location }
        func edit(_ text: String) -> String {
            projectPhrases.reduce(text) { raw, rule in
                rule.0.stringByReplacingMatches(in: raw, range: NSRange(raw.startIndex..., in: raw), withTemplate: rule.1)
            }
        }
        var result = "", cursor = 0
        for span in spans {
            if span.location > cursor { result += edit(ns.substring(with: NSRange(location: cursor, length: span.location - cursor))) }
            if NSMaxRange(span) > cursor {
                let from = max(cursor, span.location)
                result += ns.substring(with: NSRange(location: from, length: NSMaxRange(span) - from))
                cursor = NSMaxRange(span)
            }
        }
        return result + edit(ns.substring(from: cursor))
    }

    /// One recognized typo has no sentence to rewrite. Never short-circuit
    /// inside a URL, identifier or inline code, or override a vocabulary conflict.
    static func confirmedSingleCorrection(_ source: String, startsSentence: Bool,
                                          before: String = "", after: String = "",
                                          protectedTerms: [String] = []) -> String? {
        let word = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard word.count >= 3, word.allSatisfy(\.isLowercase),
              before.last.map({ $0.isWhitespace }) ?? true,
              after.first.map({ $0.isWhitespace || ",!?;".contains($0) }) ?? true,
              !protectedTerms.contains(where: { $0.caseInsensitiveCompare(word) == .orderedSame }) else { return nil }
        let corrected: String
        if let known = confirmedTyping[word] {
            corrected = known
        } else {
            // Require identical letters, even for dictionary entries. This excludes
            // regional variants, added words and grammar that depends on context.
            guard let fix = TypoRepair.personalDictionary[word], fix != word,
                  fix.sorted() == word.sorted(), TypoRepair.currentPersonalDictionary()[word] == fix else { return nil }
            corrected = fix
        }
        return finalize(TypoRepair.capitalizeSentences(corrected, startsSentence: startsSentence), source: source)
    }

    // Also runs after a model veto. Leave literal spans and the user's uncertainty intact.
    static func residualSpelling(_ source: String) -> String {
        let ns = source as NSString
        let protected = DictationFinalPass.protectedRanges(ns)
        let result = NSMutableString(string: source)
        let words = residualWord.matches(in: source, range:NSRange(location:0,length:ns.length))
        for word in words.reversed() {
            let r = word.range
            guard !protected.contains(where: { NSIntersectionRange($0,r).length > 0 }) else { continue }
            let value = ns.substring(with:r)
            guard value == value.lowercased() || value == value.capitalized,
                  let fix = residual[value.lowercased()] else { continue }
            result.replaceCharacters(in:r,with:value.first?.isUppercase == true ? fix.capitalized : fix)
        }
        return result as String
    }
    private static let residualWord = try! NSRegularExpression(pattern:#"(?<![\w@./-])[A-Za-z]+(?![\w/-]|\.\w)"#)
    private static let residual = ["boht":"both","amchines":"machines","acros":"across","teh":"the",
        "shist":"shit","bettter":"better","proeprly":"properly","porperly":"properly","clena":"clean",
        "imrpove":"improve","osmeitmes":"sometimes","compmletely":"completely","movning":"moving",
        "ocmplicated":"complicated","planenr":"planner","htings":"things","liek":"like","jsut":"just",
        "ismpel":"simple","furhter":"further","realy":"really","truely":"truly","polishign":"polishing"]

    private static let confirmedTyping = [
        "rly": "really",
        "updateing": "updating", "ingelince": "intelligence", "cageotirzianot": "categorization",
        "compolicated": "complicated", "abnehcmark": "benchmark",
        "resturcure": "restructure", "itme": "time", "rlealy": "really",
        "polsihing": "polishing", "whatevver": "whatever",
        "essentailaly": "essentially", "poroeprly": "properly", "whoel": "whole", "lcoal": "local",
        "intelijgeince": "intelligence",
        "preoprlry": "properly",
        "makesure": "make sure",
        "polishign": "polishing",
        "beetter": "better",
        "autodiciaton": "auto dictation",
        "theiongs": "the things",
        "itjoieljdoes": "it does",
        "arehjsut": "are just",
        "fucikingwerid": "fucking weird",
        "gmraemerimporvmenets": "grammar improvements",
    ]

    private static let confirmedSpacing: [(pattern: NSRegularExpression, replacement: String)] = [
        (#"(?<![\w@./-])([Pp])erfectand(?=[ \t]+[A-Za-z])"#, "$1erfect and"),
        (#"(?<![\w@./-])([Mm])[ \t]+ake(?=[ \t]+[A-Za-z])"#, "$1ake"),
        (#"\b([Ww])ont(?=[ \t]+(?:make|be|have|cause|break|work|do|change|delete|run|let|start|stop|open|close|go|affect)\b)"#, "$1on't"),
        (#"\b([Ii])ts(?=[ \t]+(?:perfect|ready|working|finished|done|fixed)[ \t]+and[ \t]+(?:won't|doesn't|will|can|should)\b)"#, "$1t's"),
        (#"\b([Ii])nt[ \t]+eh(?=[ \t]+(?:meeting|call|office|morning|evening|middle|same|next)\b)"#, "$1n the"),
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

    static func keepTyped(_ text: String, source: String) -> String {
        var out = TypoRepair.keepTypedSlangCasing(TypoRepair.restoreTypedLinks(text, typed: source), typed: source)
        // Restore Markdown image syntax `![alt](url)` if a model split `!` from `[alt](url)` ("properly! [Screenshot...]").
        out = restoreMarkdownImages(out, source: source)
        if !source.contains("I doesn") {
            out = out.replacingOccurrences(of: #"\bI (doesn['’]?t|isn['’]?t|hasn['’]?t|wasn['’]?t)\b"#, with: "it $1", options: .regularExpression)
        }
        if source.range(of: #"(?<=[a-z,] )It\b"#, options: .regularExpression) == nil {
            out = out.replacingOccurrences(of: #"(?<=[a-z,] )It\b"#, with: "it", options: .regularExpression)
        }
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

    /// Mixed or no apostrophes: unchanged.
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
        // Match whole tokens in order. Substring searches let "5" survive as
        // "50" and counted a single surviving link or amount more than once.
        // Whole-draft edits can bypass groupVerdict. Keep repeated names in order here too.
        let terms = technicalTerms(in: source)
        guard terms.isEmpty || technicalTerms(in: result) == terms else { return nil }
        let required = protectedTokens(source)
        if !required.isEmpty {
            var next = 0
            for token in protectedTokens(result) where next < required.count {
                if token == required[next] { next += 1 }
            }
            guard next == required.count else { return nil }
        }
        return result
    }

    private static func technicalTerms(in text: String) -> [String] {
        words(text).map(\.letters).filter(TypoRepair.technicalTerms.contains)
    }

    /// Links and anything with a digit, as typed. These must come through untouched.
    static func protectedTokens(_ raw: String) -> [String] {
        let text = PolishIntent.numberListsSpaced(raw)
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
        // A common prefix always takes the diagonal. Skip it before allocating
        // the table, including the common punctuation-only case.
        var prefix = 0
        while prefix < min(n, m), s[prefix].letters == t[prefix].letters { prefix += 1 }
        var anchors = (0..<prefix).map { ($0, $0) }
        if prefix < n && prefix < m {
            // A suffix can only be peeled when its words cannot match earlier
            // unmatched tokens. This preserves the old tie-break on repeated words.
            var endS = n, endT = m
            while endS > prefix && endT > prefix && s[endS - 1].letters == t[endT - 1].letters {
                endS -= 1
                endT -= 1
            }
            if endS < n {
                let left = Set(s[prefix..<endS].map(\.letters) + t[prefix..<endT].map(\.letters))
                if s[endS...].contains(where: { left.contains($0.letters) }) {
                    endS = n
                    endT = m
                }
            }
            let width = endT - prefix + 1
            var lcs = [Int](repeating: 0, count: (endS - prefix + 1) * width)
            for i in stride(from: endS - 1, through: prefix, by: -1) {
                for j in stride(from: endT - 1, through: prefix, by: -1) {
                    let k = (i - prefix) * width + j - prefix
                    lcs[k] = s[i].letters == t[j].letters
                        ? lcs[k + width + 1] + 1 : max(lcs[k + width], lcs[k + 1])
                }
            }
            var i = prefix, j = prefix
            while i < endS && j < endT {
                let k = (i - prefix) * width + j - prefix
                if s[i].letters == t[j].letters { anchors.append((i, j)); i += 1; j += 1 }
                else if lcs[k + width] >= lcs[k + 1] { i += 1 } else { j += 1 }
            }
            for k in 0..<(n - endS) { anchors.append((endS + k, endT + k)) }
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
            if src.count == tgt.count {
                for (a, b) in zip(src, tgt) where a == a.lowercased() && b.count > 1 && b == b.uppercased() && a != b {
                    let l = a.lowercased()
                    if TypoRepair.typedCaseInitialisms.contains(l) || TypoRepair.typedCaseShortWords.contains(l) {
                        return (false, "slang casing")
                    }
                }
            }
            if src.count == 1, tgt.count == 1, !src[0].contains("-"), tgt[0].contains("-") { return (false, "hyphen added") }
            return (true, "case")
        }
        let sl = src.joined(separator: " ").lowercased().replacingOccurrences(of: "’", with: "'")
        let tl = tgt.joined(separator: " ").lowercased().replacingOccurrences(of: "’", with: "'")
        if let allowed = expansions[sl], allowed.contains(tl) { return (true, "expand") }
        let names = src.map { $0.lowercased() }.filter(TypoRepair.technicalTerms.contains)
        if !names.isEmpty, names != tgt.map({ $0.lowercased() }).filter(TypoRepair.technicalTerms.contains) {
            return (false, "technical term")
        }
        if semanticConfusions[sl] == tl { return (false, "changed meaning") }
        if changesPronoun(src, tgt) { return (false, "pronoun swap") }
        if src.count == 1, isExpressive(src[0], becoming: tgt) { return (false, "expressive word") }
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
        // Not a word, and only its letters are in another order ("hte" -> "the", "cnat" -> "can't") or one letter is
        // off ("oand" -> "and", "ake" -> "take"): a slip, never a guess.
        if src.count == 1, tgt.count == 1, garbled, targetKnown, isOneSlip(ls, from: lt),
           ls.filter(\.isLetter).count == lt.filter(\.isLetter).count && ls.filter(\.isLetter).sorted() == lt.filter(\.isLetter).sorted()
            || src.filter(isNegation).count == tgt.filter(isNegation).count {
            return (true, "one slip")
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

    private static let apostropheVerbs: Set<String> = [
        "dont", "doesnt", "didnt", "isnt", "wasnt", "arent", "werent", "hasnt", "havent", "hadnt",
        "cant", "wont", "wouldnt", "couldnt", "shouldnt"
    ]

    /// "doesnt" -> "doesn't" in the typed casing; nil for any other word.
    static func apostrophed(_ word: String) -> String? {
        guard apostropheVerbs.contains(word.lowercased()), word.count > 2 else { return nil }
        var out = word
        out.insert("'", at: out.index(before: out.endIndex))
        return out
    }

    private static let interjections: Set<String> = [
        "argh", "aargh", "agh", "ugh", "ughh", "urgh", "gah", "bah", "meh", "hmm", "hm", "mhm", "mm", "uhh", "ahh", "ohh",
        "aww", "aw", "oof", "oops", "whoa", "woah", "yay", "yikes", "eh", "nah", "yeah", "yep", "yup", "nope", "ew", "eww",
        "phew", "pfft", "psst", "shh", "tsk", "duh", "huh", "wow", "damn", "dang", "jeez", "sheesh", "bleh", "blah", "grr",
        "bru", "bruh", "bro", "blud", "bluddy", "fam", "innit", "omg", "lmao", "lol", "haha", "hahaha", "hehe", "ffs", "wtf",
    ]

    /// True when a typed sound or stretched word ("aaargh", "noooo", "omggg") would become a different word.
    /// A stretched typo that only loses repeated letters ("reallly" -> "really") is still a fix.
    static func isExpressive(_ word: String, becoming tgt: [String]) -> Bool {
        func squeeze(_ text: String) -> String {
            var out = ""
            for ch in text.lowercased() where ch.isLetter && out.last != ch { out.append(ch) }
            return out
        }
        let lower = word.lowercased().filter(\.isLetter)
        guard !lower.isEmpty else { return false }
        let target = squeeze(tgt.joined())
        if squeeze(lower) == target { return false }
        if interjections.contains(lower) || interjections.contains(squeeze(lower)) { return true }
        var run = 1, previous: Character?
        for ch in lower {
            run = ch == previous ? run + 1 : 1
            if run >= 3 { return true }
            previous = ch
        }
        return false
    }

    private static let protectedPronouns: Set<String> = [
        "i", "it", "you", "we", "he", "she", "they",
        "me", "him", "her", "us", "them"
    ]

    private static func changesPronoun(_ src: [String], _ tgt: [String]) -> Bool {
        let s = src.map { $0.lowercased().replacingOccurrences(of: "’", with: "'") }
        let t = tgt.map { $0.lowercased().replacingOccurrences(of: "’", with: "'") }
        if let firstS = s.first, let firstT = t.first,
           protectedPronouns.contains(firstS), protectedPronouns.contains(firstT),
           firstS != firstT {
            return true
        }
        return false
    }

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
    /// Same letters in another order, or one letter added, missing or wrong. One wrong letter in a word of three or
    /// fewer says too little ("fro" -> "for" is an order slip and passes, "teh" -> "ten" does not).
    static func isOneSlip(_ typed: String, from target: String) -> Bool {
        let a = typed.filter { $0.isLetter || $0.isNumber }, b = target.filter { $0.isLetter || $0.isNumber }
        guard a.count >= 2, b.count >= 2, a != b else { return false }
        if a.count == b.count {
            if a.sorted() == b.sorted() { return a.count <= 6 }
            return a.count >= 4 && zip(a, b).filter { $0 != $1 }.count == 1
        }
        let (short, long) = a.count < b.count ? (Array(a), Array(b)) : (Array(b), Array(a))
        guard long.count - short.count == 1, long.count >= 3 else { return false }
        return long.indices.contains { i in Array(long[..<i]) + Array(long[(i + 1)...]) == short }
    }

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
        var keptPronounEnd: Int?
        for (g, (i0, i1, j0, j1)) in groups.enumerated() {
            let sWords = sw[i0..<i1].map(\.text), tWords = tw[j0..<j1].map(\.text)
            var verdict = groupVerdict(sWords, tWords, protectedTerms: protectedTerms)
            // When "could"/"would"/"should"/"must"/"might" stays anchored before "of" -> "have", allow the pair repair.
            if !verdict.ok, i0 > 0, sWords.count == 1, tWords.count == 1,
               sWords[0].lowercased() == "of", tWords[0].lowercased() == "have",
               ["could", "would", "should", "must", "might"].contains(sw[i0 - 1].letters) {
                verdict = (true, "grammar")
            }
            // The model saw the sentence; each is a combination never correct as typed, and DictationFinalPass fixes
            // the same ones when the model route is cold.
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
            // Without the separator an inserted word is still an added word and goes back to what was typed.
            if !verdict.ok, verdict.reason == "added words", i1 == i0, i0 > 0,
               tWords.count == 1, ["and", "or"].contains(tWords[0].lowercased()) {
                let gapStart = sw[i0 - 1].range.location + sw[i0 - 1].range.length
                let gap = src.substring(with: NSRange(location: gapStart, length: sw[i0].range.location - gapStart))
                if gap.contains("/") || gap.contains("&") {
                    verdict = (true, "grammar")
                }
            }
            let verbAfterKeptPronoun = keptPronounEnd == i0 && sWords.count == 1 && tWords.count == 1
            if verbAfterKeptPronoun { verdict = (false, "verb for kept pronoun") }
            keptPronounEnd = !verdict.ok && verdict.reason == "pronoun swap" ? i1 : nil
            // Separator before this group: the candidate's, with the typed line breaks.
            var sep = ""
            if j1 > j0 { sep = cand.substring(with: NSRange(location: candCursor, length: tw[j0].range.location - candCursor)) }
            else { sep = " " }
            if i1 > i0, i0 > 0 {
                let gapStart = sw[i0 - 1].range.location + sw[i0 - 1].range.length
                let gap = src.substring(with: NSRange(location: gapStart, length: sw[i0].range.location - gapStart))
                if let breakStart = gap.firstIndex(where: \.isNewline) {
                    var punctuation = String(sep.prefix { !$0.isNewline }.filter { ".,;:!?…)]\"”’'".contains($0) })
                    if gap[..<breakStart].trimmingCharacters(in: .whitespaces).isEmpty {
                        punctuation = String(punctuation.filter { !Self.addedLineEndMarks.contains($0) })
                    }
                    sep = punctuation + gap[breakStart...]
                } else if sep.contains(where: \.isNewline) {
                    // Any other break is flattened to a space.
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
                if sWords.count == 1, !sWords[0].contains("-"), body.contains("-"),
                   body.lowercased().filter(\.isLetter) == sWords[0].lowercased().filter(\.isLetter) {
                    let ownWord = TypoRepair.shared.lexicon(wait: true).map {
                        TypoRepair.shared.isKnown(sWords[0], lexicon: $0, userKeys: mergeUserKeys)
                    } ?? true
                    body = ownWord ? sWords[0] : body.replacingOccurrences(of: "-", with: " ")
                }
            } else if i1 - i0 == j1 - j0, i1 - i0 > 1, verdict.reason != "broke a valid word boundary" {
                // Same number of words: judge each pair on its own.
                var pieces: [String] = []
                var afterKeptPronoun = false
                for k in 0..<(i1 - i0) {
                    if afterKeptPronoun {
                        afterKeptPronoun = false
                        let typed = sw[i0 + k].text
                        pieces.append(Self.apostrophed(typed) ?? typed)
                        continue
                    }
                    let pair = groupVerdict([sw[i0 + k].text], [tw[j0 + k].text], protectedTerms: protectedTerms)
                    pieces.append(pair.ok ? tw[j0 + k].text : sw[i0 + k].text)
                    afterKeptPronoun = !pair.ok && pair.reason == "pronoun swap"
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
                if verbAfterKeptPronoun, let fixed = Self.apostrophed(sWords[0]) { body = fixed }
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
        if let first = source.first(where: { !$0.isWhitespace }), !",;:.".contains(first) {
            out = String(out.drop(while: { ",;:. \t".contains($0) }))
        }
        let typed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        if let pair = enclosingQuotes(in: typed) {
            let polished = out.trimmingCharacters(in: .whitespacesAndNewlines)
            let inside = enclosingQuotes(in: polished) == nil ? polished : String(polished.dropFirst().dropLast())
            out = String(pair.open) + inside + String(pair.close)
        }
        return Result(text: out, reverted: reverted, modelGroupsKept: kept)
    }

    /// Nil means flatten it to a space.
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

    static let addedLineEndMarks: Set<Character> = [".", ",", ";", ":", "…"]

    private static func enclosingQuotes(in text: String) -> (open: Character, close: Character)? {
        guard text.count > 2, let first = text.first, let last = text.last else { return nil }
        let body = text.dropFirst().dropLast()
        return PolishPostprocessor.wrappingQuotePairs.first {
            first == $0.open && last == $0.close && !body.contains($0.open) && !body.contains($0.close)
        }
    }
}
