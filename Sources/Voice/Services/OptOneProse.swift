import Foundation

/// A paragraph-level edit for rough, unstructured selections. Normal copy edits still go through the referee.
enum OptOneProse {
    private static let quotedDraft = try! NSRegularExpression(pattern: #""([^"\r\n]+)"|“([^“”\r\n]+)”"#)

    static func repeatedQuotes(in text: String) -> [Range<String.Index>] {
        let matches = quotedDraft.matches(in: text, range: NSRange(text.startIndex..., in: text))
        guard matches.count >= 2 else { return [] }
        var cursor = text.startIndex
        var ranges: [Range<String.Index>] = []
        for match in matches {
            guard let whole = Range(match.range, in: text),
                  text[cursor..<whole.lowerBound].allSatisfy(\.isWhitespace),
                  let body = Range(match.range(at: match.range(at: 1).location == NSNotFound ? 2 : 1), in: text),
                  ranges.first.map({ text[$0] == text[body] }) ?? true else { return [] }
            ranges.append(body)
            cursor = whole.upperBound
        }
        return text[cursor...].allSatisfy(\.isWhitespace) ? ranges : []
    }

    static func repeatsListQuantities(_ edit: String, source: String) -> Bool {
        guard DictationParagraphs.hasListCue(source), !keepsQuantityOrder(edit, source: source) else { return false }
        func numbers(_ text: String) -> [String] {
            let ns = text as NSString
            return numericItem.matches(in: text, range: NSRange(text.startIndex..., in: text))
                .map { ns.substring(with: $0.range(at: 1)) }
        }
        let lines = edit.split(whereSeparator: \.isNewline).map(String.init)
        let bullets = lines.filter { $0.hasPrefix("- ") || $0.hasPrefix("* ") }
        let prose = lines.filter { !$0.hasPrefix("- ") && !$0.hasPrefix("* ") }
        let expected = numbers(source)
        let repeated = Set(numbers(bullets.joined(separator: "\n"))).intersection(numbers(prose.joined(separator: "\n")))
        return numbers(edit).count > expected.count && !repeated.isDisjoint(with: expected)
    }

    // Drop a whole redundant sentence only when it says exactly what the bullets say.
    // Keep sentences with any extra words, including dates, modifiers and negations.
    private static let enumerationSentence = try! NSRegularExpression(
        pattern: #"(?im)(?:^|(?<=[.!?])[ \t]+)(?:pack|bring|include|add|buy|get)[ \t]+([^.!?\r\n]+)[.!?](?=[ \t]|\r?$)"#)

    static func removeDuplicateEnumeration(_ edit: String, source: String) -> String {
        guard repeatsListQuantities(edit, source: source) else { return edit }
        let suffix = trailingBullets(edit)
        let items = suffix.filter { !$0.isEmpty }.map { String($0.dropFirst(2)) }
        guard items.count >= 2 else { return edit }
        func words(_ text: String) -> [String] {
            Sanitizer.wordTokens(text).filter { $0 != "and" }
        }
        let expected = words(items.joined(separator: " "))
        for match in enumerationSentence.matches(in: edit, range: NSRange(edit.startIndex..., in: edit)) {
            guard let body = Range(match.range(at: 1), in: edit), words(String(edit[body])) == expected,
                  let sentence = Range(match.range, in: edit) else { continue }
            let revised = edit.replacingCharacters(in: sentence, with: "")
            if keepsQuantityOrder(revised, source: source) { return revised }
        }
        return edit
    }

    private static func trailingBullets(_ edit: String) -> [Substring] {
        let lines = edit.split(separator: "\n", omittingEmptySubsequences: false)
        return Array(lines.reversed().drop(while: { $0.isEmpty }).prefix(while: {
            $0.hasPrefix("- ") || $0.hasPrefix("* ") || $0.isEmpty
        }).reversed())
    }

    static func splitListRevision(_ edit: String, source: String) -> (opening: String, bullets: String)? {
        let items = trailingBullets(edit).filter { !$0.isEmpty }
        let bullets = items.joined(separator: "\n")
        guard items.count >= 2, keepsQuantityOrder(bullets, source: source),
              let first = numericItem.firstMatch(in: source, range: NSRange(source.startIndex..., in: source)),
              let boundary = Range(first.range, in: source)?.lowerBound else { return nil }
        let opening = source[..<boundary].trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ",;")))
        guard DictationParagraphs.hasListCue(opening) else { return nil }
        return (opening, bullets)
    }

    private static let quantityRestart = try! NSRegularExpression(pattern:
        #"(?i)(?<![\w./+-])(?<old>[0-9]+)[ \t]+(?<oldItem>[a-z][a-z-]{2,}(?:[ \t]+[a-z][a-z-]{2,}){0,2})[ \t]*[,;][ \t]*(?:(?:and|like|maybe|u[hmn]{1,4}|erm)[ \t,]+){0,6}(?:no[ \t,]+wait|wait[ \t,]+no|no[ \t,]+I meant)[ \t,]+(?<new>[0-9]+)[ \t]+(?<newItem>[a-z][a-z-]{2,}(?:[ \t]+[a-z][a-z-]{2,}){0,2})\b"#)
    private static let numericItem = try! NSRegularExpression(pattern:
        #"(?<![\p{L}\d])(\d+(?:[.,]\d+)?)(?:[ \t]*([a-zA-Z]+)\b)?"#)
    private static let internalQuote = try! NSRegularExpression(pattern: #"["“”]"#)
    private static let extraListItem = try! NSRegularExpression(pattern:
        #"(?i)[ \t,]+(?:(?:and|as well)[ \t,]+)?that['’]?s[ \t]+not[ \t]+all[ \t,.;]+(?:also[ \t]+|and[ \t]+also[ \t]+|there['’]?s[ \t]+also[ \t]+)"#)
    private static let calendarContext = try! NSRegularExpression(pattern:
        #"(?i)\b(?:on|by|until|next|last|this)[ \t]+([a-z]{6,9})\b"#)
    private static let weekdays = ["Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday"]
    private static let ordinaryWords: Set<String> = [
        "about", "after", "again", "also", "and", "anyway", "around", "because", "before", "been",
        "being", "but", "could", "from", "have", "here", "into", "just", "like", "more", "really",
        "some", "than", "that", "their", "them", "then", "there", "these", "they", "this", "those",
        "very", "want", "were", "what", "whatever", "when", "where", "which", "will", "with", "would",
        "your"
    ]

    static func prepare(_ text: String, protectedTerms: [String]) -> String? {
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.contains(where: \.isNewline), !OptOneLayout.looksLikeCode(body),
              internalQuote.firstMatch(in: body, range: NSRange(body.startIndex..., in: body)) == nil,
              !body.hasPrefix("- "), !body.hasPrefix("> "), !body.hasPrefix("# "),
              let lexicon = TypoRepair.shared.lexicon(wait: false) else { return nil }
        let words = Sanitizer.wordTokens(body)
        guard (32...240).contains(words.count) else { return nil }
        let keys = TypoRepair.shared.userKeyMap(protectedTerms)
        let unknown = words.lazy.filter {
            $0.count >= 4 && $0.allSatisfy(\.isLetter) && !TypoRepair.shared.isKnown($0, lexicon: lexicon, userKeys: keys)
        }.prefix(3).count
        let corrected = resolveQuantityRestarts(text)
        guard unknown >= 3 || corrected != text else { return nil }
        return TypoRepair.outsideLinks(corrected) { chunk in
            let fixed = repairWeekdays(chunk)
            // A list continuation carries the same meaning after the spoken connective is shortened.
            guard DictationParagraphs.hasListCue(body) else { return fixed }
            return extraListItem.stringByReplacingMatches(in: fixed, range: NSRange(fixed.startIndex..., in: fixed),
                                                          withTemplate: " and ")
        }
    }

    private static func repairWeekdays(_ text: String) -> String {
        let source = text as NSString
        let result = NSMutableString(string: text)
        for match in calendarContext.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
            let span = match.range(at: 1)
            let word = source.substring(with: span)
            let options = weekdays.filter { $0.count == word.count && TypoRepair.typoCost(word, $0) == 1.2 }
            if options.count == 1 { result.replaceCharacters(in: span, with: options[0]) }
        }
        return result as String
    }

    static func resolveQuantityRestarts(_ text: String) -> String {
        let source = text as NSString
        let protected = TypoRepair.linkSpans(in: text)
        let result = NSMutableString(string: text)
        for match in quantityRestart.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
            guard !protected.contains(where: { NSIntersectionRange($0, match.range).length > 0 }) else { continue }
            let old = match.range(withName: "old")
            let new = match.range(withName: "new")
            let oldWords = Sanitizer.wordTokens(source.substring(with: match.range(withName: "oldItem")))
            let newWords = Sanitizer.wordTokens(source.substring(with: match.range(withName: "newItem")))
            guard newWords.count >= oldWords.count, zip(oldWords, newWords).allSatisfy(sameItemWord) else { continue }
            let prefix = source.substring(to: old.location).split(whereSeparator: { ".!?\n:;".contains($0) }).last ?? ""
            let preceding = Sanitizer.wordTokens(String(prefix)).suffix(8)
            guard Qwen3Polisher.selectedNegationWords.isDisjoint(with: preceding) else { continue }
            result.deleteCharacters(in: NSRange(location: old.location, length: new.location - old.location))
        }
        return result as String
    }

    private static func sameItemWord(_ old: String, _ new: String) -> Bool {
        if old == new { return true }
        guard old.count >= 4, old.first == new.first,
              let lexicon = TypoRepair.shared.lexicon(wait: false),
              !TypoRepair.shared.isKnown(old, lexicon: lexicon, userKeys: [:]),
              TypoRepair.shared.isKnown(new, lexicon: lexicon, userKeys: [:]) else { return false }
        return TypoRepair.typoCost(old, new) <= 2.4
    }

    static func keepsQuantityOrder(_ text: String, source: String) -> Bool {
        func items(_ value: String) -> [(String, String)] {
            let bytes = value as NSString
            return numericItem.matches(in: value, range: NSRange(value.startIndex..., in: value)).map {
                let noun = $0.range(at: 2)
                return (bytes.substring(with: $0.range(at: 1)),
                        noun.location == NSNotFound ? "" : bytes.substring(with: noun).lowercased())
            }
        }
        let before = items(source), after = items(text)
        return before.count == after.count && zip(before, after).allSatisfy { old, new in
            guard old.0 == new.0 else { return false }
            if old.1.count < 3 || ordinaryWords.contains(old.1) { return true }
            return old.1 == new.1 || (old.1.first == new.1.first && TypoRepair.typoCost(old.1, new.1) <= 3.5)
        }
    }

    private static let aside = try! NSRegularExpression(
        pattern: #"(?i)\b(?:like|or)\s+(idk)\b(?![ \t,]+(?:if|whether|how|why|when|where|who|what|which|about)\b)"#)

    /// Keep a detached "idk" on the item the writer qualified. The full meaning check still runs afterward.
    static func restoreListAsides(_ text: String, source: String) -> String {
        guard !MeaningIntegrity.selectedNegationsKept(original: source, candidate: text)
                || MeaningIntegrity.fillerShorthandDropped(original: source, candidate: text),
              keepsQuantityOrder(text, source: source) else { return text }
        let before = source as NSString, after = text as NSString
        let sourceItems = numericItem.matches(in: source, range: NSRange(location: 0, length: before.length))
        let editedItems = numericItem.matches(in: text, range: NSRange(location: 0, length: after.length))
        let result = NSMutableString(string: text)
        var touched = Set<Int>()
        for index in sourceItems.indices.reversed() {
            let start = NSMaxRange(sourceItems[index].range)
            let end = index + 1 < sourceItems.count ? sourceItems[index + 1].range.location : before.length
            let tail = before.substring(with: NSRange(location: start, length: end - start))
            let asides = aside.matches(in: tail, range: NSRange(tail.startIndex..., in: tail))
            guard asides.count == 1 else { continue }
            let line = after.lineRange(for: editedItems[index].range)
            let item = after.substring(with: line).trimmingCharacters(in: .whitespacesAndNewlines)
            guard item.hasPrefix("- ") || item.hasPrefix("* "),
                  !Sanitizer.wordTokens(item).contains("idk"),
                  !touched.contains(line.location) else { continue }
            let tokens = Sanitizer.wordTokens(item)
            guard !tokens.contains("know"), !tokens.contains("sure") else { continue }
            let context = Sanitizer.wordTokens((tail as NSString).substring(from: NSMaxRange(asides[0].range)))
                .prefix(8).filter { $0.count >= 4 && !ordinaryWords.contains($0) }
            guard !context.isEmpty, context.contains(where: tokens.contains) else { continue }
            let marker = (tail as NSString).substring(with: asides[0].range(at: 1))
            let ending = after.substring(with: line).reversed().prefix { ".?! \t\r\n".contains($0) }
            let offset = NSMaxRange(line) - String(ending).utf16.count
            result.insert(", " + marker, at: offset)
            touched.insert(line.location)
        }
        return result as String
    }

    private static let internalCapital = try! NSRegularExpression(pattern: #"\b[A-Za-z][a-z]+[A-Z][A-Za-z]+\b"#)
    private static let strandedComma = try! NSRegularExpression(pattern: #"[,;][ \t]*(?=[.!?])"#)
    private static let repeatedPurpose = try! NSRegularExpression(
        pattern: #"(?i)\b(seeing|checking|testing)[ \t]+to[ \t]+(?:see|check|test)(?=[ \t]+(?:if|whether)\b)"#)

    static func tidyProse(_ text: String) -> String {
        TypoRepair.outsideLinks(text) { chunk in
            let source = chunk as NSString
            let result = NSMutableString(string: chunk)
            for match in repeatedPurpose.matches(in: chunk, range: NSRange(location: 0, length: source.length)).reversed() {
                let verb = source.substring(with: match.range(at: 1))
                let phrase = source.substring(with: match.range)
                guard phrase.lowercased().hasSuffix(" " + verb.lowercased().dropLast(3)) else { continue }
                result.replaceCharacters(in: match.range, with: verb)
            }
            let cleaned = result as String
            return strandedComma.stringByReplacingMatches(in: cleaned, range: NSRange(cleaned.startIndex..., in: cleaned),
                                                           withTemplate: "")
        }
    }

    private static func preserveUnfamiliarTerms(_ text: String, source: String, lexicon: TypoRepair.Lexicon) -> String {
        let words = Set(Sanitizer.wordTokens(source).filter {
            $0.count >= 5 && !TypoRepair.shared.isKnown($0, lexicon: lexicon, userKeys: [:])
        })
        guard !words.isEmpty else { return text }
        return TypoRepair.outsideLinks(text) { chunk in
            let input = chunk as NSString
            let result = NSMutableString(string: chunk)
            for match in internalCapital.matches(in: chunk, range: NSRange(location: 0, length: input.length)).reversed() {
                let word = input.substring(with: match.range)
                guard !words.contains(word.lowercased()), !TypoRepair.shared.isKnown(word, lexicon: lexicon, userKeys: [:]) else { continue }
                let close = words.filter { $0.count == word.count && TypoRepair.typoCost($0, word) == 1.2 }
                if close.count == 1, let original = close.first { result.replaceCharacters(in: match.range, with: original) }
            }
            return result as String
        }
    }

    @MainActor static func checked(_ edit: String, source: String, protectedTerms: [String]) -> String? {
        guard let lexicon = TypoRepair.shared.lexicon(wait: false) else { return nil }
        let clean = removeDuplicateEnumeration(tidyProse(TypoRepair.removeFillers(edit)), source: source)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let result = preserveUnfamiliarTerms(restoreListAsides(clean, source: source), source: source, lexicon: lexicon)
        guard Qwen3Polisher.selectedTextResultIsSafe(result, original: source),
              Qwen3Polisher.reviewIdentifiersPreserved(result, original: source),
              Qwen3Polisher.reviewPerspectivePreserved(result, original: source),
              Qwen3Polisher.reviewAcronymsGrounded(result, original: source),
              keepsQuantityOrder(result, source: source) else { return nil }
        let words = Sanitizer.wordTokens(source), edited = Sanitizer.wordTokens(result)
        guard edited.count * 3 >= words.count * 2, edited.count * 5 <= words.count * 6 else { return nil }
        // Require independent anchors from the source, with room for grammar and harmless glue words.
        let keys = TypoRepair.shared.userKeyMap(protectedTerms)
        let anchors = Set(words.filter {
            $0.count >= 4 && !ordinaryWords.contains($0) && !TypoRepair.slang.contains($0)
                && TypoRepair.shared.isKnown($0, lexicon: lexicon, userKeys: keys)
        })
        let retained = anchors.intersection(edited)
        guard retained.count >= 5, retained.count * 5 >= anchors.count * 4 else { return nil }
        if !DictationParagraphs.hasListCue(source), DictationParagraphs.flattenHallucinatedBullets(candidate: result, original: source) != result {
            return nil
        }
        return OptOneReferee.finalize(result, source: source)
    }
}
