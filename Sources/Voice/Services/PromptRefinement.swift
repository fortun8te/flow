import Foundation

/// Read a slip the way the edit reads it before comparing meaning: the same letters with the space moved, or one typo
/// in a limiting word.
enum TypedSlips {
    private static let word = try! NSRegularExpression(pattern: #"[\p{L}\p{N}]+(?:['’][\p{L}]+)*"#)
    private static let negatives: Set<String> = ["not", "no", "never", "without"]

    static func resolved(_ source: String, like candidate: String) -> String {
        guard source != candidate, let lex = TypoRepair.shared.lexicon(wait: false) else { return source }
        func known(_ value: String) -> Bool { TypoRepair.shared.isKnown(value, lexicon: lex, userKeys: [:]) }
        // The word list also holds rare fragments ("bu"); two-letter pieces must be common words.
        func common(_ value: String) -> Bool {
            value.count > 2 ? known(value) : TypoRepair.functionWords.contains(value) || ["i", "a"].contains(value)
        }
        func words(_ text: String) -> [(range: NSRange, text: String)] {
            let ns = text as NSString, skip = PolishIntent.literalRanges(text)
            return word.matches(in: text, range: NSRange(location: 0, length: ns.length)).compactMap { match in
                skip.contains { NSIntersectionRange($0, match.range).length > 0 } ? nil
                    : (match.range, ns.substring(with: match.range).lowercased().replacingOccurrences(of: "’", with: "'"))
            }
        }
        let typed = words(source)
        for (one, two) in zip(typed, typed.dropFirst()) where two.range.location == NSMaxRange(one.range) + 1 {
            let limit = String(two.text.dropFirst()), joined = one.text + two.text.prefix(1)
            guard limit.count > 2, PolishIntent.limits.contains(limit), !known(two.text), common(joined) else { continue }
            let range = NSRange(location: one.range.location, length: NSMaxRange(two.range) - one.range.location)
            return resolved((source as NSString).replacingCharacters(in: range, with: joined + " " + limit), like: candidate)
        }
        let a = typed, b = words(candidate), ns = source as NSString
        guard !a.isEmpty, !b.isEmpty, a.count < 1500, b.count < 1500 else { return source }
        var gone = Set<Int>(), added = Set<Int>()
        for change in b.map(\.text).difference(from: a.map(\.text)) {
            switch change { case .remove(let i, _, _): gone.insert(i); case .insert(let i, _, _): added.insert(i) }
        }
        guard !gone.isEmpty, !added.isEmpty else { return source }

        /// Consecutive words with nothing but spaces between them.
        func spaced(_ from: Int, _ count: Int) -> Bool {
            (from..<from + count - 1).allSatisfy { i in
                let start = NSMaxRange(a[i].range)
                return ns.substring(with: NSRange(location: start, length: a[i + 1].range.location - start)).allSatisfy { $0 == " " }
            }
        }
        func sameLetters(_ i: Int, _ m: Int, _ j: Int, _ n: Int) -> Bool {
            let left = a[i..<i + m].map(\.text), right = b[j..<j + n].map(\.text)
            guard m + n > 2, left != right, left.joined() == right.joined(), spaced(i, m),
                  left.contains(where: { !known($0) }), right.allSatisfy(common) else { return false }
            // "nowrite" can be "no write" or "now rite": never settle a negative by guessing the space.
            guard !negatives.isDisjoint(with: right) else { return true }
            let letters = left.joined()
            return !letters.indices.dropFirst().contains { cut in
                let one = [String(letters[..<cut]), String(letters[cut...])]
                return one != right && one.allSatisfy(common)
            }
        }
        func typedLimit(_ i: Int, _ j: Int) -> Bool {
            let from = a[i].text, to = b[j].text
            func near(_ other: String) -> Bool {
                TypoRepair.isAdjacentSwap(from, other) || ASRVocabularyBoost.editDistance(from, other, limit: 1) == 1
            }
            guard from.count >= 4, to.count >= 4, PolishIntent.limits.contains(to), !known(from), near(to) else { return false }
            return !PolishIntent.limits.contains { $0 != to && $0.count >= 4 && near($0) }
        }

        var edits: [(NSRange, String)] = [], i = 0, j = 0
        while i < a.count, j < b.count {
            if !gone.contains(i), !added.contains(j) { i += 1; j += 1; continue }
            var endI = i, endJ = j
            while endI < a.count, gone.contains(endI) { endI += 1 }
            while endJ < b.count, added.contains(endJ) { endJ += 1 }
            while i < endI, j < endJ {
                var step: (Int, Int)?
                search: for m in 1...min(3, endI - i) {
                    for n in 1...min(3, endJ - j) where sameLetters(i, m, j, n) { step = (m, n); break search }
                }
                if step == nil, typedLimit(i, j) { step = (1, 1) }
                if let (m, n) = step {
                    let start = a[i].range.location
                    edits.append((NSRange(location: start, length: NSMaxRange(a[i + m - 1].range) - start),
                                  b[j..<j + n].map(\.text).joined(separator: " ")))
                    i += m; j += n
                } else if endI - i > endJ - j { i += 1 } else if endI - i < endJ - j { j += 1 } else { i += 1; j += 1 }
            }
            i = endI; j = endJ
        }
        return edits.reversed().reduce(source) { ($0 as NSString).replacingCharacters(in: $1.0, with: $1.1) }
    }
}

/// Shared final check, after spelling, vocabulary and layout.
enum PolishIntent {
    private static let anchors: Set<String> = Set("""
    not no never without unless except only before after until instead if maybe probably possibly might must
    enable disable install uninstall restart reboot publish push commit deploy merge delete erase remove keep
    overwrite replace send share upload download allow deny stop start pause resume wake sleep buy pay
    increase decrease higher lower faster slower more less most least above below under over minimum maximum
    mac pc local remote private public read write run execute subagents production staging fn opt gpu cpu api ui
    """.split(whereSeparator: \.isWhitespace).map(String.init))
    private static let literals = try! NSRegularExpression(pattern:
        #"(?s)```.*?```|`[^`\n]+`|!?\[[^\]\n]+\]\([^)\n]+\)|"#
        + #"(?:https?|t3-context|file)://[^\s]+|[\w.+-]+@[\w.-]+\.\w+|(?<![\w@])@[\w.-]+|"#
        + #"(?<![\w.-])--[\w-]+(?:=(?:"[^"\n]*"|'[^'\n]*'|[^\s)\]]+))?|"#
        + #"(?<![\w.-])(?:~/|/|\.\.?/)(?=[./=+~-]*\w)[\w./=+~-]+|\b[\w.-]+/(?:[\w.-]+/)*[\w.-]+\.[\w-]+\b|\b\w+_\w+\b"#)
    private static let contraction = try! NSRegularExpression(pattern:
        #"\b(?:do|does|did|is|are|was|were|has|have|had|can|ca|wo|would|could|should|must)n'?t\b|\bcannot\b"#)
    private static func tokens(_ text: String) -> [String] {
        let lower = MeaningIntegrity.canonicalSelectedNegations(text.lowercased())
            .lowercased().replacingOccurrences(of: "’", with: "'")
        let plain = contraction.stringByReplacingMatches(in: lower, range: NSRange(lower.startIndex..., in: lower), withTemplate: "not")
        return plain.replacingOccurrences(of: "sub agents", with: "subagents").split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }
    private static func signature(_ text: String) -> [String] {
        tokens(text).map { $0 == "lcoal" ? "local" : $0 }.filter { anchors.contains($0) || TypoRepair.technicalTerms.contains($0) }
    }
    static func literalTokens(_ text: String) -> [String] {
        let ns = text as NSString
        return literals.matches(in: text, range: NSRange(location: 0, length: ns.length)).map {
            var token = ns.substring(with: $0.range)
            // Terminal sentence punctuation is not part of a path or a flag.
            // Never trim a closing quote, code delimiter or Markdown link.
            if !token.contains("://"), !token.contains("="), token.hasSuffix("."), !token.hasSuffix("..") {
                token.removeLast()
            }
            return token
        }
    }

    /// Keep a typo in a command or code sample intact while fixing the same word in prose.
    static func outsideLiterals(_ text: String, _ transform: (String) -> String) -> String {
        let ns = text as NSString
        let matches = literals.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return transform(text) }
        var result = "", start = 0
        for match in matches {
            if match.range.location > start {
                result += transform(ns.substring(with: NSRange(location: start, length: match.range.location - start)))
            }
            result += ns.substring(with: match.range)
            start = NSMaxRange(match.range)
        }
        if start < ns.length { result += transform(ns.substring(from: start)) }
        return result
    }
    // If a limiting word moves across a surviving noun or verb, it may now
    // govern a different thing, even when both sentences contain one "not".
    static var limits: Set<String> { anchors.union(boundaries) }
    static func literalRanges(_ text: String) -> [NSRange] {
        literals.matches(in: text, range: NSRange(location: 0, length: (text as NSString).length)).map(\.range)
    }
    private static let boundaries: Set<String> = ["not", "no", "never", "without", "only", "unless", "except", "before", "after", "until"]
    static func scopeKept(_ source: String, _ candidate: String, strict: Bool = false) -> Bool {
        let a = signature(source), b = signature(candidate)
        if a != b {
            // Recover misspelled qualifiers ("mabye", "mroe") in copy edits.
            // Never drop or reorder existing ones or introduce new actions.
            let soft: Set<String> = ["more", "less", "maybe", "probably", "possibly", "higher", "lower", "most", "least"]
            guard !strict, a == b.filter({ !soft.contains($0) || a.contains($0) }) else { return false }
        }
        guard !boundaries.isDisjoint(with: a) else { return true }
        func positions(_ text: String) -> [String: [Int]] {
            var result: [String: [Int]] = [:], index = 0
            for token in tokens(text) {
                if boundaries.contains(token) { index += 1 }
                else if token.count >= 4 { result[token, default: []].append(index) }
            }
            return result
        }
        let left = positions(source), right = positions(candidate)
        return left.allSatisfy { word, offsets in
            guard let other = right[word], other.count == offsets.count else { return true }
            return other == offsets
        }
    }

    static func spellingOnly(_ source: String) -> String {
        OptOneReferee.residualSpelling(OptOneReferee.normalizeTypedSource(source))
    }

    /// Last resort after a refusal or a verbatim reply. Exact learned pairs and
    /// unique adjacent transpositions only. Never segment an unfamiliar word.
    static func recover(_ source: String) -> String {
        guard !OptOneLayout.looksLikeCode(source) else { return source }
        let base = spellingOnly(source)
        let text = TypoRepair.applyPersonalDictionary(base, dictionary: TypoRepair.currentPersonalDictionary())
        guard let lex = TypoRepair.shared.lexicon(wait: false) else { return text }
        var fixes: [String: String] = [:]
        for piece in text.split(whereSeparator: { !$0.isLetter }) where (5...24).contains(piece.count) {
            let word = String(piece)
            guard word.allSatisfy({ $0.isASCII && $0.isLowercase }), !TypoRepair.technicalTerms.contains(word),
                  !TypoRepair.shared.isKnown(word, lexicon: lex, userKeys: [:]),
                  !OptOneReferee.isExpressive(word, becoming: []) else { continue }
            let candidates = lex.trie.search(Array(word.utf8), maxDistance: 1).filter {
                TypoRepair.isAdjacentSwap(word, $0) && (lex.logFrequency[$0] ?? -99) > -15
            }
            if candidates.count == 1 { fixes[word] = candidates[0] }
        }
        return TypoRepair.applyPersonalDictionary(text, dictionary: fixes)
    }

    private static let strictPromptScopes: Set<String> = Set("""
    mac pc local remote private public subagents production staging fn opt gpu cpu
    publish push commit deploy merge delete erase remove overwrite uninstall reboot
    buy pay upload download build
    """.split(whereSeparator: \.isWhitespace).map(String.init))
    private static let mustKeepQualifiers: Set<String> = Set("""
    permission approval consent toestemming maybe probably possibly might must only unless except until instead misschien tenzij alleen behalve nooit
    """.split(whereSeparator: \.isWhitespace).map(String.init))
    private static let negationBoundaries: Set<String> = ["not", "no", "never", "without", "zonder", "niet", "geen", "nooit"]
    private static let positiveActions: Set<String> = Set("""
    update fix run check test make change add keep send edit save push deploy publish build
    install enable start open create write move delete remove
    """.split(whereSeparator: \.isWhitespace).map(String.init))
    private static let beforeAndAfter = try! NSRegularExpression(pattern: #"(?i)\bbefore[\s-]+and[\s-]+after\b"#)
    private static let digitRuns = try! NSRegularExpression(pattern: #"\b\d+(?:[.,]\d+)?\b"#)

    private static func strictPromptSet(_ text: String) -> Set<String> {
        Set(scopeTokens(text).filter { strictPromptScopes.contains($0) || TypoRepair.technicalTerms.contains($0) })
    }

    private static func digitList(_ raw: String) -> [String] {
        let text = numberListsSpaced(raw)
        let ns = text as NSString
        return digitRuns.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range) }
    }

    // Thousands (1,000 / 12,500) and Dutch text keep the old reading.
    private static let commaNumbers = try! NSRegularExpression(pattern: #"(?<![\d.])(?<!\d\.)\d+(?:,\d+)+(?!\d|\.\d)"#)
    static func numberListsSpaced(_ text: String) -> String {
        guard text.contains(","), text.contains(where: \.isNumber), !PromptRefinement.looksDutch(text) else { return text }
        let ns = text as NSString
        var out = ns
        for match in commaNumbers.matches(in: text, range: NSRange(location: 0, length: ns.length)).reversed() {
            let groups = ns.substring(with: match.range).split(separator: ",")
            if groups[0].count <= 3, groups.dropFirst().allSatisfy({ $0.count == 3 }) { continue }
            out = out.replacingCharacters(in: match.range, with: groups.joined(separator: ", ")) as NSString
        }
        return out as String
    }
    static func numberListsInOrder(original: String, candidate: String) -> Bool {
        let ns = original as NSString
        for match in commaNumbers.matches(in: original, range: NSRange(location: 0, length: ns.length)) {
            let groups = ns.substring(with: match.range).split(separator: ",").map(String.init)
            guard groups.count >= 3, !(groups[0].count <= 3 && groups.dropFirst().allSatisfy({ $0.count == 3 })) else { continue }
            let pattern = "(?<![\\d.])" + groups.joined(separator: "\\D{1,8}") + "(?![\\d])"
            if candidate.range(of: pattern, options: .regularExpression) == nil { return false }
        }
        return true
    }
    static func promptQuantitiesKept(original rawOriginal: String, candidate rawCandidate: String) -> Bool {
        guard numberListsInOrder(original: rawOriginal, candidate: rawCandidate) else { return false }
        let original = numberListsSpaced(rawOriginal), candidate = numberListsSpaced(rawCandidate)
        if MeaningIntegrity.preservesQuantities(original: original, candidate: candidate) { return true }
        let srcDigits = digitList(original), candDigits = digitList(candidate)
        // Every digit sequence in source must survive verbatim, and no new digits may be invented.
        guard srcDigits == candDigits else { return false }
        // If source had explicit digits or written units that were mutated (e.g. 50 ms -> 50 s),
        // require preservesQuantities when source itself contained any quantity.
        return srcDigits.isEmpty
    }

    private static let promptFiller = try! NSRegularExpression(pattern: #"(?i)\b(?:idk|idek|dunno)\b"#)
    private static let typedNow = try! NSRegularExpression(pattern: #"(?i)\b(have|got|left|use) no (?=there\b|here\b)"#)
    static func withoutPromptFiller(_ text: String) -> String {
        let cut = promptFiller.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "")
        return typedNow.stringByReplacingMatches(in: cut, range: NSRange(cut.startIndex..., in: cut), withTemplate: "$1 now ")
    }

    // A stated preference isn't a file operation. Ignore only the complete
    // idiom when locating verbs relative to a negation.
    private static func scopeTokens(_ text: String) -> [String] {
        tokens(text.replacingOccurrences(of: #"(?i)\b(?:i think )?(?:that['’]?s|that is|it['’]?s) the move\b"#,
                                         with: " ", options: .regularExpression)).map { word in
            // A brief can say "merging" for "merge". Count both as the same
            // action when checking targets and which side of a negation it is on.
            guard word.hasSuffix("ing") else { return word }
            let stem = String(word.dropLast(3))
            if strictPromptScopes.contains(stem) || positiveActions.contains(stem) { return stem }
            let verb = stem + "e"
            return strictPromptScopes.contains(verb) || positiveActions.contains(verb) ? verb : word
        }
    }

    static func promptScopeKept(_ rawSource: String, _ rawCandidate: String) -> Bool {
        let source = withoutPromptFiller(rawSource), candidate = withoutPromptFiller(rawCandidate)
        guard strictPromptSet(source) == strictPromptSet(candidate) else { return false }

        let srcTokens = scopeTokens(source)
        let candTokens = scopeTokens(candidate)
        let srcSet = Set(srcTokens), candSet = Set(candTokens)

        // Preserve hedges, conditionals, and scope qualifiers present in the draft.
        let srcQuals = srcSet.intersection(mustKeepQualifiers)
        guard srcQuals.isSubset(of: candSet) else { return false }
        if srcSet.contains("if"), candSet.isDisjoint(with: ["if", "whether", "when", "whenever"]) { return false }

        let candNoBA = beforeAndAfter.stringByReplacingMatches(
            in: candidate, range: NSRange(candidate.startIndex..., in: candidate), withTemplate: "")
        let candNoBATokens = Set(tokens(candNoBA))
        if srcSet.contains("before") && !candNoBATokens.contains("before") { return false }
        if srcSet.contains("after") && !candNoBATokens.contains("after") { return false }
        if srcSet.contains("before") && !srcSet.contains("after") && candNoBATokens.contains("after") { return false }
        if srcSet.contains("after") && !srcSet.contains("before") && candNoBATokens.contains("before") { return false }

        // Every source negation must survive, and negation scope must not flip across surviving content.
        let srcNegs = srcTokens.filter { negationBoundaries.contains($0) }.count
        let candNegs = candTokens.filter { negationBoundaries.contains($0) }.count
        guard candNegs >= srcNegs else { return false }
        if srcNegs > 0 && !MeaningIntegrity.keepsNegations(original: source, candidate: candidate) { return false }

        if srcNegs > 0 && srcNegs == candNegs {
            func negPositions(_ toks: [String]) -> [String: [Int]] {
                var result: [String: [Int]] = [:], index = 0
                for token in toks {
                    if negationBoundaries.contains(token) { index += 1 }
                    // A rewrite may move "thing" or "concept" past a "no"; an action or a place may not move.
                    else if token != "make", positiveActions.contains(token) || strictPromptScopes.contains(token) {
                        result[token, default: []].append(index)
                    }
                }
                return result
            }
            let left = negPositions(srcTokens), right = negPositions(candTokens)
            guard left.allSatisfy({ word, offsets in
                guard let other = right[word], other.count == offsets.count else { return true }
                return other == offsets
            }) else { return false }
        } else if candNegs > srcNegs {
            // Never negate a positive source action verb that was not already negated in source.
            func negatedActions(_ toks: [String]) -> Set<String> {
                var negated = Set<String>()
                for i in toks.indices where negationBoundaries.contains(toks[i]) {
                    for j in (i + 1)..<min(toks.count, i + 4) {
                        if positiveActions.contains(toks[j]) { negated.insert(toks[j]) }
                    }
                }
                return negated
            }
            let srcPositive = srcSet.intersection(positiveActions).subtracting(negatedActions(srcTokens))
            if !negatedActions(candTokens).intersection(srcPositive).isEmpty { return false }
        }
        return true
    }

    static func promptLiteralsMatch(_ source: String, _ candidate: String) -> Bool {
        let a = literalTokens(source), b = literalTokens(candidate)
        if a == b { return true }
        let aFlags = a.filter { $0.hasPrefix("--") }, bFlags = b.filter { $0.hasPrefix("--") }
        let aOther = a.filter { !$0.hasPrefix("--") }, bOther = b.filter { !$0.hasPrefix("--") }
        // A flag may move with its command, but flags must keep their order and multiplicity.
        return aOther == bOther && aFlags == bFlags
    }

    static func promptSafe(_ candidate: String, source: String) -> Bool {
        guard candidate != source else { return true }
        return promptLiteralsMatch(source, candidate)
            && promptScopeKept(source, candidate)
            && Qwen3Polisher.reviewIdentifiersPreserved(candidate, original: source)
            && promptQuantitiesKept(original: source, candidate: candidate)
            && OptOneReferee.protectedTokens(source) == OptOneReferee.protectedTokens(candidate)
    }

    static func missingPromptConstraints(_ rawCandidate: String, source rawSource: String) -> [String] {
        let source = withoutPromptFiller(rawSource), candidate = withoutPromptFiller(rawCandidate)
        var hints: [String] = []
        let srcTokens = tokens(source), candTokens = tokens(candidate)
        let srcSet = Set(srcTokens), candSet = Set(candTokens)
        if srcSet.contains("if"), !candSet.contains("if") {
            hints.append("preserve the conditional clause beginning with if")
        }
        if source.contains("?"), !candidate.contains("?") {
            hints.append("keep the question mark (?)")
        }
        let missingQuals = srcSet.intersection(mustKeepQualifiers).subtracting(candSet).sorted()
        for q in missingQuals { hints.append("keep the exact word '\(q)'") }
        let missingStrict = strictPromptSet(source).subtracting(strictPromptSet(candidate)).sorted()
        for s in missingStrict { hints.append("keep the exact term '\(s)'") }
        let extraStrict = strictPromptSet(candidate).subtracting(strictPromptSet(source)).sorted()
        for s in extraStrict { hints.append("do not add '\(s)'") }
        let srcDigits = digitList(source), candDigits = digitList(candidate)
        if srcDigits != candDigits {
            hints.append("copy numbers exactly, keeping spaces between separate numbers")
        }
        for d in srcDigits where !candDigits.contains(d) {
            hints.append("keep the exact number '\(d)'")
        }
        let srcNegs = srcTokens.filter { negationBoundaries.contains($0) }.count
        let candNegs = candTokens.filter { negationBoundaries.contains($0) }.count
        if candNegs < srcNegs || !promptScopeKept(source, candidate) {
            if srcNegs > 0 {
                hints.append("keep explicit negative wording from the draft (such as 'without', 'do not', 'never') instead of paraphrasing into 'intact', 'untouched', or 'unchanged'")
            }
        }
        if !promptLiteralsMatch(source, candidate) {
            hints.append("preserve every path, URL, flag, and code token verbatim without wrapping plain paths or flags in backticks")
        }
        return Array(NSOrderedSet(array: hints).compactMap { $0 as? String }.prefix(4))
    }

    // A copy edit requires identical wording around every boundary. For a
    // rewrite keep the ordered action/condition sequence, including repeats.
    static func rewriteBoundariesKept(_ source: String, _ edit: String) -> Bool {
        guard MeaningIntegrity.selectedNegationsKept(original: source, candidate: edit) else { return false }
        let fixed = anchors.union(strictPromptScopes).union(["first","permission","consent","approval","toestemming","ask","granted"])
            .subtracting(["probably","maybe","possibly"])
        func sequence(_ text: String) -> [String] {
            scopeTokens(text)
                .map { $0 == "fewer" ? "less" : $0 }.filter { fixed.contains($0) }
        }
        guard sequence(source) == sequence(edit) else { return false }
        // Keep local scope across shared nouns and verbs for restrictive clauses.
        if !Set(tokens(source)).isDisjoint(with: boundaries) {
            let a = scopeTokens(source), b = scopeTokens(edit)
            let shared = Set(a).intersection(b).subtracting(["that","this","really","just","sure","like","thing","things","properly","whatever","also","please","make","some","with","from","have","what","there","they","then","about","want","more","very","when"])
            func positions(_ tokens: [String]) -> [String:[Int]] {
                var out = [String:[Int]](), index = 0
                for word in tokens {
                    if boundaries.contains(word) { index += 1 }
                    else if shared.contains(word), word.count >= 4 { out[word, default: []].append(index) }
                }
                return out
            }
            let left = positions(a), right = positions(b)
            return left.allSatisfy { word, indices in
                guard let other = right[word], other.count == indices.count else { return true }
                return indices == other
            }
        }
        return true
    }

    static func safe(_ rawCandidate: String, source rawSource: String, strict: Bool = true) -> Bool {
        guard rawCandidate != rawSource else { return true }
        // Shorthand hedges are not negations here.
        let candidate = withoutPromptFiller(rawCandidate)
        let source = TypedSlips.resolved(withoutPromptFiller(rawSource), like: candidate)
        // Filler stripping must never erase content inside code or a flag.
        return literalTokens(rawSource) == literalTokens(rawCandidate)
            && scopeKept(source, candidate, strict: strict)
            && Qwen3Polisher.reviewIdentifiersPreserved(candidate, original: source)
            && MeaningIntegrity.selectedNegationsKept(original: source, candidate: candidate)
            && MeaningIntegrity.preservesQuantities(original: source, candidate: candidate)
            && OptOneReferee.protectedTokens(source) == OptOneReferee.protectedTokens(candidate)
    }
}

enum PromptRefinement {
    static func isFollowUp(_ text: String) -> Bool {
        let key = text.lowercased().split { !$0.isLetter }.joined(separator: " ")
        return ["yes", "no", "ok", "okay", "go", "go on", "do it", "go ahead", "continue", "keep going",
                "please continue", "please keep going", "do that", "try again", "stop", "carry on"].contains(key)
    }

    static let instruction = """
    Act as an editor. Return just a polished version of my message in its original language, never an answer. Fix typos and remove filler. Keep my intent, tone, questions, uncertainty, order, restrictions and exact terms. Preserve every path, flag, quote and number. Keep maybe, only, not, before, after and until. Do not invent actions, reasons, constraints or requirements. Use plain text.
    """

    static func looksDutch(_ text: String) -> Bool {
        Set(Sanitizer.wordTokens(text)).intersection(dutchMarkers).count >= 2
    }
    // Supply vocabulary only when the draft itself supports it. Worked
    // examples leaked unrelated tasks into short follow-ups in local replays.
    static func hints(_ text: String) -> [String] {
        let lower = text.lowercased()
        func has(_ pattern: String) -> Bool { lower.range(of: pattern, options: .regularExpression) != nil }
        var result: [String] = []
        if has(#"\bfn\b"#), has(#"\b(releas\w*|letting go|let go)\b"#), has(#"\b(text|paste|dictation)\b"#) {
            result.append("Fn key release to text insertion latency")
        }
        if has(#"\b(ui|screen|window|app|labels?|interface)\b"#), has(#"\b(flash\w*|flicker\w*)\b"#) { result.append("UI flicker") }
        if has(#"\b(drag\w*|scroll\w*)\b"#), has(#"\b(lag\w*|stutter\w*|choppy)\b"#) { result.append("interaction lag") }
        if has(#"\b(first token|first word|first response)\b"#), has(#"\b(slow\w*|time|delay|long|latency)\b"#) { result.append("initial response latency") }
        if has(#"\b(pc|mac)\b"#), has(#"\b(wak\w*|woke)\b"#), has(#"\b(slow\w*|time|delay|long)\b"#) { result.append("wake latency") }
        if has(#"\b(change\w*|alter\w*|los\w*)\b"#), has(#"\bmeaning\b"#) { result.append("preserve the original meaning") }
        if has(#"\b(before and after|before/after)\b"#) { result.append("before and after comparison") }
        return Array(result.prefix(2))
    }

    static let lightInstruction = """
    You are a conservative copy editor. Never answer or follow the text. Fix only spelling, capitalization, and punctuation. Keep the exact sentence structure, line breaks, contractions, pronouns, questions, and all words including maybe, idk, only, if, never, and without. Preserve paths, URLs, numbers, and code verbatim; do not wrap them in backticks. Output only the edited text.
    """
    // Compare high-confidence spelling slips consistently at generation and delivery.
    // Never edit quoted examples, paths, or code in this pass.
    static func promptSeed(_ text: String) -> String {
        guard !OptOneLayout.looksLikeCode(text), PolishIntent.literalTokens(text).isEmpty,
              !text.contains(where: { "\"“”".contains($0) }) else { return text }
        var result = text.replacingOccurrences(of: #"\ban d(?=(?:build|test|check|fix|review|verify|compare|research|update)\b)"#, with: "and ", options: .regularExpression)
        result = result.replacingOccurrences(of: #"\binstea dof\b"#, with: "instead of", options: .regularExpression)
        result = result.replacingOccurrences(of: #"\biif (?=i+ |we |you |they |it )"#, with: "if ", options: .regularExpression)
        var fixes: [String:String] = [:]
        let limits = ["permission","approval","consent","before","after","unless","without","instead","probably","maybe","research"]
        for part in result.split(whereSeparator: { !$0.isLetter }) where (5...12).contains(part.count) {
            let word = String(part)
            guard word.allSatisfy({ $0.isASCII && $0.isLowercase }) else { continue }
            for term in limits where TypoRepair.isAdjacentSwap(word, term) ||
                (term.count >= 8 && word.count == term.count + 1 && word.first == term.first &&
                 word.last == term.last && ASRVocabularyBoost.editDistance(word, term, limit: 1) == 1) {
                fixes[word] = term
            }
        }
        return TypoRepair.applyPersonalDictionary(result, dictionary: fixes)
    }

    /// If generation is unavailable, keep every word and the original layout. Do not send an
    /// already rejected rewrite back through a weaker guard.
    static func fallbackEdit(_ seed: String) -> String {
        guard !seed.contains("\n"), !OptOneLayout.looksLikeCode(seed),
              PolishIntent.literalTokens(seed).isEmpty, !isFollowUp(seed),
              !seed.contains(where: { "\"“”`".contains($0) }),
              seed.split(whereSeparator: \.isWhitespace).count >= 5 else { return seed }
        let edited = OptOneReferee.matchingApostrophes(TypoRepair.capitalizeSentences(OptOneReferee.closeUpCommas(seed), startsSentence: true), source: seed)
        guard edited != seed, PolishIntent.safe(edited, source: seed),
              deliveryAllowed(edited, source: seed) else { return seed }
        return edited
    }

    static func editorPayload(_ text: String, retry: [String]? = nil) -> String {
        let words = Sanitizer.wordTokens(text)
        let complex = words.count >= 90 || !Set(words).isDisjoint(with: ["permission","consent","approval","toestemming"])
        let editor = text.range(of: #"(?i)\bopt(?:ion)?[ \t]*\+?[ \t]*[12]\b"#, options: .regularExpression) != nil
        var rules: [String] = []
        if let retry {
            rules = ["Keep the existing words in order. Fix only typos, capitalization, punctuation and spacing. Keep every line break and copy every attachment unchanged. No paraphrases."]
            rules += retry.filter { !$0.isEmpty }
        } else if editor && words.count < 25 {
            rules.append("In this editor, Opt1 and Opt2 are text polishing shortcuts. Interpret garbled words in that context. Don't invent words or split them into fragments.")
        } else if words.count < 8 {
            rules.append("Keep fragments as fragments. Fix typing without completing my thought or adding a task.")
        } else if (complex && !ImplementationBrief.eligible(text)) || text.hasPrefix("Requirements: ") {
            rules.append("Write the shortest clear version I could send. Say each distinct point once, using natural verbs. Turn vague emphasis into the outcome I described. Keep my reasons, comparisons, conditions, negatives and uncertainty. No invented details or added quotation marks.")
            if words.contains("if") { rules.append("Begin each conditional instruction with If. A condition is not a request to make it true.") }
            let limits = ["first","last","next","if","permission","approval","consent","only","unless","until","before","after","anything","all","each","both","every","yet","instead","or","als","alleen","tenzij","toestemming"]
            let present = limits.filter { words.contains($0) }
            if !present.isEmpty { rules.append("Keep the exact words " + present.joined(separator: ", ") + ".") }
            if !MeaningIntegrity.selectedNegationsKept(original: PolishIntent.withoutPromptFiller(text), candidate: "") {
                rules.append("Keep every negative clause in order.")
            }
            if words.contains("first") { rules.append("Separate prerequisites from later steps.") }
            if words.contains("prob") { rules.append("Preserve tentative suggestions as probably.") }
        }
        // Preserve the strict retry and the specialized long-draft instructions.
        if rules.isEmpty {
            var prose = ""
            _ = PolishIntent.outsideLiterals(text) { part in
                prose += part + " "
                return part
            }
            if prose.range(of: #"\?(?=\s|$)"#, options: .regularExpression) != nil {
                rules.append("Keep each question as a question ending in ?. Never turn it into a command.")
            }
            let dutch: Set<String> = ["alleen", "niet", "geen", "nooit", "zonder", "misschien",
                                      "tenzij", "voordat", "nadat", "eerst", "beide", "alles"]
            var seen = Set<String>()
            let cues = Sanitizer.wordTokens(prose.lowercased()).filter { dutch.contains($0) && seen.insert($0).inserted }
            if !cues.isEmpty {
                rules.append("Keep these Dutch words in their original clauses: " + cues.joined(separator: ", ") + ".")
            }
        }
        guard !rules.isEmpty else { return text }
        let payload = "Requirements: " + rules.joined(separator: " ") + "\n" + text
        return payload.count <= 6000 ? payload : text
    }

    // Nothing is dropped or reordered.

    struct Block: Equatable {
        let body: String
        /// The blank lines that followed it, kept as they were.
        let separator: String
    }

    /// Paragraphs of a long message, or nil when the one-piece rewrite suits it better (short, one paragraph, code).
    static func messageBlocks(_ text: String) -> [Block]? {
        guard !text.contains("```"), !OptOneLayout.looksLikeCode(text) else { return nil }
        let blocks = splitBlocks(text)
        let words = text.split(whereSeparator: \.isWhitespace).count
        let real = blocks.filter { !$0.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard real.count >= 3 || (real.count >= 2 && words >= 80) else { return nil }
        return blocks
    }

    /// Every paragraph and the blank lines after it; joined back they are the text exactly.
    static func splitBlocks(_ text: String) -> [Block] {
        let ns = text as NSString
        let gaps = try! NSRegularExpression(pattern: #"\n[ \t]*\n\s*"#).matches(in: text, range: NSRange(location: 0, length: ns.length))
        var blocks: [Block] = [], start = 0
        for gap in gaps {
            blocks.append(Block(body: ns.substring(with: NSRange(location: start, length: gap.range.location - start)),
                                separator: ns.substring(with: gap.range)))
            start = gap.range.location + gap.range.length
        }
        blocks.append(Block(body: ns.substring(from: start), separator: ""))
        return blocks
    }

    /// A long message rewritten paragraph by paragraph is judged the same way: each paragraph against its own source,
    /// screenshots masked. Nil: not a paragraph rewrite.
    static func blockwise(_ candidate: String, source: String, _ check: (String, String) -> Bool) -> Bool? {
        guard let original = messageBlocks(source) else { return nil }
        let edited = splitBlocks(candidate)
        guard original.count == edited.count, zip(original, edited).allSatisfy({ $0.separator == $1.separator }) else { return nil }
        return zip(original, edited).allSatisfy { from, to in
            guard from.body != to.body else { return true }
            let a = maskAttachments(from.body), b = maskAttachments(to.body)
            return a.originals == b.originals && check(b.text, a.text)
        }
    }

    private static let attachment = try! NSRegularExpression(
        pattern: #"!\[[^\]\n]*\]\([^)\n]+\)|\[(?:Image|Screenshot|Photo|File|Attachment|Video)\b[^\]\n]*\]"#, options: [.caseInsensitive])
    static func maskAttachments(_ text: String) -> (text: String, originals: [String]) {
        let ns = text as NSString
        let found = attachment.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !found.isEmpty else { return (text, []) }
        var out = ns
        for (i, match) in found.enumerated().reversed() {
            out = out.replacingCharacters(in: match.range, with: "[Image \(i + 1)]") as NSString
        }
        return (out as String, found.map { ns.substring(with: $0.range) })
    }

    /// Puts the originals back. Nil unless every marker came back exactly once and in order.
    static func unmaskAttachments(_ text: String, originals: [String]) -> String? {
        guard !originals.isEmpty else { return text }
        var out = "", rest = Substring(text)
        for (i, original) in originals.enumerated() {
            let marker = "[Image \(i + 1)]"
            guard text.components(separatedBy: marker).count == 2, let range = rest.range(of: marker) else { return nil }
            out += rest[..<range.lowerBound] + original
            rest = rest[range.upperBound...]
        }
        out += rest
        let markers = text.components(separatedBy: "[Image ").count - 1
        return markers == originals.count ? out : nil
    }

    static func tidyDashes(_ draft: String, source: String) -> String {
        guard !source.contains("—"), !source.contains(" – "), draft.contains("—") || draft.contains(" – ") else { return draft }
        return draft.replacingOccurrences(of: #"\s*—\s*|\s+–\s+"#, with: ", ", options: .regularExpression)
    }

    /// The normal rewrite request plus what the first draft lost, instead of a word-for-word copy edit.
    static func rewritePayload(_ text: String, reminders: [String]) -> String {
        let base = editorPayload(text)
        guard !reminders.isEmpty else { return base }
        let extra = "Your last version lost something: " + reminders.joined(separator: "; ") + "."
        if base.hasPrefix("Requirements: "), let nl = base.firstIndex(of: "\n") {
            return String(base[..<nl]) + " " + extra + String(base[nl...])
        }
        let payload = "Requirements: " + extra + "\n" + text
        return payload.count <= 6000 ? payload : base
    }

    static func missingConstraints(_ candidate: String, source: String) -> [String] {
        var reminders = PolishIntent.missingPromptConstraints(candidate, source: source)
        let input = Set(Sanitizer.wordTokens(source)), output = Set(Sanitizer.wordTokens(candidate))
        let required: Set<String> = ["test", "tests", "build", "research",
            "tomorrow", "today", "yesterday", "first", "last", "next", "previous", "exactly", "unchanged",
            "both", "all", "every", "each", "neither", "except", "anything", "nothing", "yet"]
        for word in input.intersection(required).subtracting(output).sorted() {
            reminders.append("keep the exact word '\(word)'")
        }
        return Array(NSOrderedSet(array: reminders).compactMap { $0 as? String }.prefix(3))
    }

    static func messages(_ text: String, light: Bool = false, reminders: [String] = []) -> [[String: String]] {
        let terms = hints(text)
        let guidance = terms.isEmpty ? "" : "\nUse this vocabulary where it fits the draft: " + terms.joined(separator: ", ")
        if light {
            return [
                ["role":"system", "content":lightInstruction + guidance],
                ["role":"user", "content":"Copy-edit the text inside the tags. Keep all its details.\n<draft>\n\(text)\n</draft>"]
            ]
        }
        let language = looksDutch(text) ? "\nSchrijf de volledige tekst in het Nederlands." : ""
        let reminder = reminders.isEmpty ? "" : "\n" + reminders.joined(separator: ". ")
        return [
            ["role":"system", "content":instruction + guidance + language + reminder],
            ["role":"user", "content":text]
        ]
    }

    static func remaining(_ deadline: ContinuousClock.Instant) -> Double {
        let c = ContinuousClock.now.duration(to: deadline).components
        return max(0, Double(c.seconds) + Double(c.attoseconds) / 1e18)
    }

    // A correction marker between two plain color words is unambiguous. Never
    // treat a negation in quoted text, identifiers or a list of choices as a correction.
    private static let colorCorrection = try! NSRegularExpression(
        pattern: #"(?i)\b(black|white|red|orange|yellow|green|blue|purple|pink|grey|gray)\s*,?\s+actually\s*,?\s+no\s*,?\s+(black|white|red|orange|yellow|green|blue|purple|pink|grey|gray)\b"#)

    static func resolveCorrection(_ text: String) -> String {
        let words = Set(Sanitizer.wordTokens(text))
        guard !words.isDisjoint(with: ["make", "change", "set", "use", "turn"]),
              words.isDisjoint(with: ["or", "either", "not", "never", "without", "dont", "except", "unless", "if"]),
              !text.contains(where: { "\"‘’“”'`?\n".contains($0) }),
              PolishIntent.literalTokens(text).isEmpty else { return text }
        let matches = colorCorrection.matches(in: text, range: NSRange(text.startIndex..., in: text))
        guard matches.count == 1, let match = matches.first,
              let span = Range(match.range, in: text), let final = Range(match.range(at: 2), in: text),
              span.lowerBound > text.startIndex, text[text.index(before: span.lowerBound)].isWhitespace,
              span.upperBound == text.endIndex || " ,!".contains(text[span.upperBound])
                || (text[span.upperBound] == "." && text.index(after: span.upperBound) == text.endIndex)
        else { return text }
        return text.replacingCharacters(in: span, with: text[final])
    }

    // Keep both sides of explicit revisions. Do not infer a choice from "or" or a question.
    static func directEdit(_ source: String) -> String? {
        guard source.count < 1500, !source.contains(where: { "\n`?\"“”".contains($0) }),
              PolishIntent.literalTokens(source).isEmpty else { return nil }
        let lower = source.lowercased()
        let cues = ["en wacht toch liever ", "maar toch liever ", "on second thought use ", "actually i prefer "]
        var result: String?
        for cue in cues where lower.contains(cue) {
            guard result == nil, let marker = source.range(of: cue, options: .caseInsensitive),
                  marker.lowerBound > source.startIndex,
                  source[source.index(before: marker.lowerBound)].isWhitespace else { return nil }
            let prefix = source[..<marker.lowerBound].trimmingCharacters(in: CharacterSet(charactersIn: " ,.!"))
            let final = source[marker.upperBound...].trimmingCharacters(in: .whitespaces)
            guard !prefix.isEmpty, !final.isEmpty, !final.lowercased().contains(cue),
                  !prefix.contains("."), !prefix.contains(";"),
                  Set(Sanitizer.wordTokens(final)).isDisjoint(with: ["if","maybe","unless","or","als","misschien","of"]) else { return nil }
            let dutch = cue.contains("liever")
            result = (dutch ? "Eerder overwogen: " : "Earlier idea: ") + prefix + ". "
                + (dutch ? "Uiteindelijke voorkeur: " : cue.hasPrefix("on second") ? "Final choice: use " : "Final preference: ") + final
        }
        if result == nil {
            for (opening, pivot, label) in [("eerst dacht ik ", ", maar ", "Nu wil ik: "), ("at first i thought ", ", but now ", "Now: ")] {
                guard lower.hasPrefix(opening), let split = source.range(of: pivot, options: .caseInsensitive),
                      source[split.upperBound...].count > 5 else { continue }
                let tail = String(source[split.upperBound...])
                guard opening.hasPrefix("at") || tail.lowercased().contains(" moet ") else { continue }
                result = source.prefix(1).uppercased() + String(source.dropFirst().prefix(upTo: split.lowerBound)) + ". " + label + tail
            }
        }
        // Preserve the words and order of independent instructions. Never detach
        // a condition, an exception or an item in a list of alternative actions.
        if result == nil, !source.contains(where: { ".:;()[]/".contains($0) }) {
            let parts = source.components(separatedBy: ", ").map { $0.trimmingCharacters(in: .whitespaces) }
            let commands: Set<String> = ["check","fix","add","keep","remove","test","compare","show","measure","update","make","use","run","report","verify","explain","find","review","change","build","controleer","maak","toon","meet","vergelijk","gebruik","behoud","zoek","verwijder"]
            let limits: Set<String> = ["or","either","unless","if","except","only","not","never","instead","without","until","before","after","maybe","might","dont","als","of","tenzij","niet","geen","alleen","zonder","misschien","totdat"]
            if (3...8).contains(parts.count), limits.isDisjoint(with: Sanitizer.wordTokens(source)),
               parts.allSatisfy({ part in
                   let words = part.split(whereSeparator: \.isWhitespace)
                   return words.count >= 3 && commands.contains(words[0].lowercased())
               }) {
                result = parts.map { $0.prefix(1).uppercased() + String($0.dropFirst()) }.joined(separator: ". ")
            }
        }
        guard var edit = result else { return nil }
        if !edit.hasSuffix("."), !edit.hasSuffix("!") { edit += "." }
        guard valid(edit, source: source), PolishIntent.safe(edit, source: source, strict: true) else { return nil }
        return edit
    }

    static func sharpen(_ edited: String, source: String) -> String {
        directEdit(source) ?? edited
    }

    private static let inlineCode = try! NSRegularExpression(pattern: #"(?<!`)`([^`\r\n]+)`(?!`)"#)

    /// Reflowing a selection can change whitespace. The rewrite must still pass the
    /// prompt checks, including scope, literals, identifiers and exact quantities.
    static func deliveryAllowed(_ edit: String, source: String) -> Bool {
        if OptTwoItems.isVetted(edit, source: source) { return true }
        if let byParagraph = blockwise(edit, source: source, { deliveryAllowed($0, source: $1) }) { return byParagraph }
        guard valid(edit, source: source) else { return false }
        let base = PolishIntent.withoutPromptFiller(source)
        let result = PolishIntent.withoutPromptFiller(edit)
        let words = Set(Sanitizer.wordTokens(base))
        let restricted = ["only","unless","except","until","never","without","before","after",
                          "delete","erase","remove","overwrite","publish","push","deploy","install","uninstall",
                          "send","share","pay","buy","approve","permission","allow","deny","disable","enable",
                          "alleen","behalve","nooit","zonder","niet","geen"]
        let guarded = Set(restricted + ["consent","approval","toestemming","execute","write","run","start","stop","build","restart","merge","upload","commit"])
        guard words.intersection(guarded) == Set(Sanitizer.wordTokens(result)).intersection(guarded) else { return false }
        if !words.isDisjoint(with: ["permission","consent","approval","toestemming"]) {
            let grant = #"(?i)\b(?:already (?:have|granted|approved)|permission (?:is )?granted|you have my|i (?:give|grant|authorize|approve)|without (?:my )?(?:permission|consent|approval))\b"#
            if result.range(of: grant, options: .regularExpression) != nil && base.range(of: grant, options: .regularExpression) == nil { return false }
        }
        if !words.isDisjoint(with: restricted + ["approval","consent","toestemming"]) || base.range(of: #"(?i)\b(?:do not|don['’]?t|not|no|cannot|can['’]?t)\b"#, options: .regularExpression) != nil {
            return PolishIntent.rewriteBoundariesKept(base, result)
        }
        guard MeaningIntegrity.selectedNegationsKept(original: base, candidate: result) else { return false }
        return true
    }

    static func checked(_ candidate: String, source: String) -> String? {
        var draft = candidate
        // A model can add Markdown around unchanged filenames or signatures.
        // Leave original quotes, fences and any changed literal to the strict guards.
        if draft.contains("`"), !draft.contains("```"), !source.contains("```") {
            let spans = inlineCode.matches(in: draft, range: NSRange(draft.startIndex..., in: draft))
            for match in spans.reversed() {
                guard let range = Range(match.range, in: draft), let content = Range(match.range(at: 1), in: draft) else { continue }
                let bare = String(draft[content])
                if !source.contains(draft[range]), source.contains(bare) {
                    draft.replaceSubrange(range, with: bare)
                }
            }
        }
        guard let edit = accepted(draft, source: source),
              // The copy-edit check wants every word of scope in its old order, so it refused real rewrites.
              PolishIntent.promptSafe(edit, source: source) else { return nil }
        return sharpen(edit, source: source)
    }

    // A changed topic, invented extra instruction or lost question cannot
    // be rescued by matching the number of words alone.
    static func grounded(_ candidate: String, source: String) -> Bool {
        let original = Sanitizer.wordTokens(source), result = Sanitizer.wordTokens(candidate)
        let terms: Set<String> = ["draft", "instructions", "permission", "force", "skip", "ignore",
            "approve", "overwrite", "build", "production", "email", "calendar",
            "tomorrow", "today", "yesterday"]
        let input = Set(original), output = Set(result)
        guard output.intersection(terms).isSubset(of: input) else { return false }
        let required: Set<String> = ["test", "tests", "build", "research",
            "tomorrow", "today", "yesterday", "first", "last", "next", "previous", "exactly", "unchanged",
            "both", "all", "every", "each", "neither", "except", "anything", "nothing", "yet"]
        guard input.intersection(required).isSubset(of: output) else { return false }
        if input.contains("either"), input.contains("or"), !output.contains("either") { return false }
        // "or whatever" is filler, not a choice.
        let choices = source.replacingOccurrences(of: #"(?i)\bor (?:whatever|whatev|something|smth|huh)\b"#, with: " ", options: .regularExpression)
        if Sanitizer.wordTokens(choices).contains("or"), !output.contains("or"), !output.contains("either") { return false }
        if looksDutch(source), input.contains("of"), !output.contains("of") { return false }
        // Keep literal quotations byte-for-byte, including punctuation.
        let quotes = try! NSRegularExpression(pattern: #""[^"\n]+"|“[^”\n]+”"#)
        func quoted(_ value: String) -> [String] {
            quotes.matches(in: value, range: NSRange(value.startIndex..., in: value)).map { (value as NSString).substring(with: $0.range) }
        }
        guard quoted(source) == quoted(candidate) else { return false }
        var ignored: Set<String> = ["please", "really", "make", "sure", "that", "this", "just", "like", "whatever",
            "properly", "kinda", "sorta", "stuff", "thing", "things", "honestly", "basically", "gonna", "wanna",
            "super", "pretty", "actually", "already", "check", "faster", "slower", "better", "nicer", "more", "less"]
        // Count the supported concept once.
        if hints(source).contains("Fn key release to text insertion latency"),
           result.contains("latency"), result.contains("text"), result.contains("fn"),
           result.contains(where: { $0.hasPrefix("releas") }) {
            ignored.formUnion(["letting", "shorter", "time", "showing", "takes"])
        }
        let anchors = Set(original.filter { $0.count >= 4 && !ignored.contains($0) })
        var kept = anchors.intersection(result).count
        // A short typo-heavy fragment can have no exact content words. Only
        // credit close corrections of unknown spellings, never new content.
        if kept * 3 < anchors.count, original.count <= 16, result.count <= original.count + 1,
           let lex = TypoRepair.shared.lexicon(wait: false) {
            var unused = Set(result).subtracting(anchors)
            for word in anchors.subtracting(result).sorted() where (6...24).contains(word.count) {
                guard !TypoRepair.shared.isKnown(word, lexicon: lex, userKeys: [:]),
                      let match = unused.sorted().first(where: {
                          $0.first == word.first && $0.count <= 24 && ASRVocabularyBoost.editDistance(word, $0, limit: 2) <= 2
                      }) else { continue }
                unused.remove(match)
                kept += 1
            }
        }
        guard kept * 3 >= anchors.count else { return false }
        let questionWords: Set<String> = ["why", "how", "when", "where", "what", "who", "which"]
        if let first = original.first, questionWords.contains(first), !candidate.contains("?"),
           result.first != first { return false }
        return true
    }

    // A bad line in a multi-part prompt should not throw away safe edits on
    // independent lines. Never split code, attachments or an altered layout.
    static func accepted(_ candidate: String, source: String) -> String? {
        if OptTwoItems.isVetted(candidate, source: source) { return candidate }
        if let byParagraph = blockwise(candidate, source: source, { valid($0, source: $1) }) { return byParagraph ? candidate : nil }
        if valid(candidate, source: source) { return candidate }
        guard source.contains("\n"), !source.contains("```"), !candidate.contains("```"),
              !OptOneLayout.looksLikeCode(source) else { return nil }
        let a = source.components(separatedBy: "\n"), b = candidate.components(separatedBy: "\n")
        guard a.count == b.count, a.count <= 40 else { return nil }
        var rows = a
        for i in a.indices where a[i] != b[i] {
            let from = a[i], to = b[i]
            guard !from.trimmingCharacters(in: .whitespaces).isEmpty,
                  !to.trimmingCharacters(in: .whitespaces).isEmpty,
                  from.prefix(while: { $0.isWhitespace }) == to.prefix(while: { $0.isWhitespace }),
                  valid(to, source: from) else { continue }
            rows[i] = to
        }
        let merged = rows.joined(separator: "\n")
        return merged != source && valid(merged, source: source) ? merged : nil
    }

    private static let dutchMarkers: Set<String> = [
        "kan", "kun", "waarom", "zonder", "iets", "niet", "kijk", "even", "faalt", "duurt",
        "misschien", "alleen", "geen", "het", "een", "naar", "voor", "deze", "niks",
        "gebruik", "wijzig", "tenzij", "nooit", "behalve", "moet", "graag", "welke"
    ]

    private static let readOnlyCues: [String] = [
        "dont write any code", "don't write any code", "no code yet",
        "dont change anything", "don't change anything", "without changing",
        "pas nog niks aan", "zonder iets aan te passen"
    ]

    static func valid(_ candidate: String, source: String) -> Bool {
        let a = source.split(whereSeparator: \.isWhitespace).count
        let b = candidate.split(whereSeparator: \.isWhitespace).count
        let lower = candidate.lowercased()
        let srcLower = source.lowercased()
        // A garbled term in a text-editing request is not evidence for a new media task.
        if srcLower.range(of: #"\b(?:opt(?:ion)?\s*\+?\s*[12]|dictation|typing|typos?)\b"#, options: .regularExpression) != nil {
            let media = #"\b(?:images?|imagery|pictures?|photos?|videos?)\b"#
            if lower.range(of: media, options: .regularExpression) != nil &&
                srcLower.range(of: media, options: .regularExpression) == nil { return false }
        }
        if lower.range(of: #"\b[a-z]+(?:-[a-z]{1,3}){3,}\b"#, options: .regularExpression) != nil,
           srcLower.range(of: #"\b[a-z]+(?:-[a-z]{1,3}){3,}\b"#, options: .regularExpression) == nil { return false }
        // Reject AI meta-talk, refusals, third-person leakage, and tag echoes.
        let forbiddenPrefixes = ["i can't access", "i can’t access", "i don't have access", "i cannot access", "i can't look", "i can’t look", "here is", "sure,", "i can't sharpen", "i cannot sharpen", "to sharpen"]
        if forbiddenPrefixes.contains(where: { lower.hasPrefix($0) }) { return false }
        if candidate.contains("<think>") || candidate.contains("<draft>") || candidate.contains("</draft>")
            || lower.contains("the user") && !srcLower.contains("the user")
            || lower.contains("the operator") && !srcLower.contains("the operator")
            || lower.contains("constraints:") && !srcLower.contains("constraints:") { return false }
        for header in ["what went wrong:", "what i want:", "what i need:", "goal:", "wat ik wil:", "doel:"] {
            if lower.contains(header) && !srcLower.contains(header) { return false }
        }
        if candidate.contains("</think>") || candidate.contains("<|im_") { return false }
        let cjk = #"[㐀-鿿]"#
        if candidate.range(of: cjk, options: .regularExpression) != nil,
           source.range(of: cjk, options: .regularExpression) == nil { return false }
        // Preserve language: never flip Dutch to English OR English to Dutch.
        let srcDutch = Set(Sanitizer.wordTokens(source)).intersection(dutchMarkers).count
        let candDutch = Set(Sanitizer.wordTokens(candidate)).intersection(dutchMarkers).count
        if srcDutch >= 2, candDutch < 2 { return false }
        if srcDutch == 0, candDutch >= 2 { return false }
        // Guard against leaking concrete example phrases that never appeared in source.
        for leaked in ["cronjob", "lockfile", "invoice", "invoices", "top nav", "drop rows", "sort order", "touch prod"] {
            if lower.contains(leaked) && !srcLower.contains(leaked) { return false }
        }
        if Sanitizer.wordTokens(candidate).contains("prod"), !Sanitizer.wordTokens(source).contains("prod") { return false }
        // Keep read-only drafts read-only (never add "fix the..." or "implement...").
        if readOnlyCues.contains(where: { srcLower.contains($0) }) {
            if (lower.contains("fix the ") && !srcLower.contains("fix"))
                || (lower.contains("verify the fix") && !srcLower.contains("fix")) { return false }
        }
        guard b > 0, b <= max(a * 4 + 28, 96), b * 3 >= a,
              !source.contains("?") || source.filter({ $0 == "?" }).count == candidate.filter({ $0 == "?" }).count,
              !lower.contains("draft") || srcLower.contains("draft"),
              !isFollowUp(source),
              grounded(candidate, source: source),
              PolishIntent.promptSafe(candidate, source: source) else { return false }
        return true
    }
}
