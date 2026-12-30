import Foundation

enum DictationSoundAlikes {
    static func apply(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        var out = PauseMarks.tidy(HeardNames.apply(applyModelNames(text)))
        // Cheap substring prefilter, then the guarded regex pass per rule.
        if out.range(of: "propert", options: .caseInsensitive) != nil { out = applyProperly(out) }
        if out.range(of: "oki", options: .caseInsensitive) != nil { out = applyLowkey(out) }
        if out.range(of: "low", options: .caseInsensitive) != nil { out = joinLowkey(out) }
        if out.range(of: "uality", options: .caseInsensitive) != nil { out = applyQualityLoss(out) }
        if out.range(of: "zefer", options: .caseInsensitive) != nil { out = applyZephyr(out) }
        if out.range(of: "oop", options: .caseInsensitive) != nil { out = applyWhoop(out) }
        if out.range(of: "uenchmarc", options: .caseInsensitive) != nil { out = applyQuenchmark(out) }
        return out
    }

    // Product aliases need local evidence, never just a tech word elsewhere in a long dictation.
    private static let modelNames = try! NSRegularExpression(pattern:
        #"(?i)(?<![\w./@-])(nan[ \t]+beige|nanbage|qwen[ \t]+435b|mini[ \t]+c[ \t]*p[ \t]*m(?:[ \t]*5)?|mini[ \t]*cam|open[ \t]+code)(?![\w/@-]|\.\w)"#)
    private static let modelCue = try! NSRegularExpression(pattern:
        #"(?i)\b(?:qwen|inkling|inference|llm|language models?|nan[ \t]*beige|mini[ \t]*cpm|mlx|llama|quant|hill[ \t]+climb|fine[ -]?tune)\b"#)
    private static let toolCue = try! NSRegularExpression(pattern:
        #"(?i)\b(?:qwen|inkling|harness|codex|claude code|t3|free tier|muse|provider)\b"#)

    private static func applyModelNames(_ text: String) -> String {
        let ns = text as NSString
        let matches = modelNames.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return text }
        let protected = DictationFinalPass.protectedRanges(ns)
        let out = NSMutableString(string: text)
        for m in matches.reversed() where !protected.contains(where: { NSIntersectionRange($0, m.range).length > 0 }) {
            let alias = ns.substring(with: m.range).lowercased().filter { !$0.isWhitespace }
            let start = max(0, m.range.location - 70)
            let end = min(ns.length, NSMaxRange(m.range) + 70)
            let boundary = CharacterSet(charactersIn: ".?!;\r\n")
            let left = ns.substring(with: NSRange(location: start, length: m.range.location - start))
                .components(separatedBy: boundary).last ?? ""
            let right = ns.substring(with: NSRange(location: NSMaxRange(m.range), length: end - NSMaxRange(m.range)))
                .components(separatedBy: boundary).first ?? ""
            let nearby = left + " " + right
            let range = NSRange(nearby.startIndex..., in: nearby)
            let name: String
            switch alias {
            case "qwen435b":
                name = "Qwen 4 35B"
            case "nanbage":
                guard nearby.range(of: #"(?i)\b(pc|mac|model|mlx|llm)\b"#, options: .regularExpression) != nil else { continue }
                name = "Nanbeige"
            case "nanbeige", "minicam":
                guard modelCue.firstMatch(in: nearby, range: range) != nil else { continue }
                if alias == "minicam", nearby.range(of: #"(?i)\b(camera|webcam|video|footage|record|lens|photo|security|filmen|foto|opnemen|beveiliging)\b"#, options: .regularExpression) != nil { continue }
                name = alias == "nanbeige" ? "Nanbeige" : "MiniCPM"
            case "opencode":
                guard right.range(of: #"(?i)^\s+(?:in|with|from|on|for|using|files?|editor|voor|met|van|uit|op|bestanden)\b"#, options: .regularExpression) == nil,
                      toolCue.firstMatch(in: nearby, range: range) != nil ||
                      left.range(of: #"(?i)\bvia\s+$"#, options: .regularExpression) != nil ||
                      (ns.substring(with: m.range) == "Open Code" &&
                          right.range(of: #"(?i)^\s+(?:thing|actually works)\b"#, options: .regularExpression) != nil) ||
                      right.range(of: #"(?i)^\s+(?:free|harness|provider|plugin|agent)\b"#, options: .regularExpression) != nil else { continue }
                name = "OpenCode"
            default: name = alias == "minicpm5" ? "MiniCPM5" : "MiniCPM"
            }
            out.replaceCharacters(in: m.range, with: name)
        }
        return out as String
    }

    // MARK: - property → properly

    private static func applyProperly(_ text: String) -> String {
        let ns = text as NSString
        let out = NSMutableString(string: text)
        for m in propertyPattern.matches(in: text, range: NSRange(location: 0, length: ns.length)).reversed() {
            let before = m.range(at: 1).location == NSNotFound ? "" : ns.substring(with: m.range(at: 1)).lowercased()
            let after = m.range(at: 3).location == NSNotFound ? "" : ns.substring(with: m.range(at: 3)).lowercased()
            let word = ns.substring(with: m.range(at: 2))
            guard meansProperly(before: before, after: after) else { continue }
            out.replaceCharacters(in: m.range(at: 2), with: word.first?.isUppercase == true ? "Properly" : "properly")
        }
        return out as String
    }

    static func meansProperly(before: String, after: String) -> Bool {
        if after.hasSuffix("ing") || after.hasSuffix("ed") || properlyVerbs.contains(after) { return true }
        if nounContext.contains(before) || before.hasSuffix("'s") || before.hasSuffix("’s") { return false }
        if propertyNouns.contains(after) { return false }
        return true
    }

    private static let propertyPattern = try! NSRegularExpression(
        pattern: #"(?:([\p{L}'’]+)[ \t]+)?\b([Pp]roperty)\b(?:[ \t]+([\p{L}]+))?"#)
    private static let properlyVerbs: Set<String> = [
        "work", "works", "give", "do", "does", "make", "fix", "set", "check", "test", "run", "build", "think",
        "look", "go", "get", "use", "handle", "follow", "show", "load", "and", "now", "please", "pls"
    ]
    private static let nounContext: Set<String> = [
        "the", "a", "my", "your", "his", "her", "our", "their", "this", "that", "its", "private", "real", "rental",
        "new", "old", "intellectual", "css", "swift", "json", "class", "object", "computed", "stored", "own"
    ]
    private static let propertyNouns: Set<String> = [
        "tax", "taxes", "value", "values", "owner", "owners", "name", "names", "list", "panel", "wrapper",
        "management", "manager", "line", "market", "price", "prices", "law", "rights", "of", "in", "on", "for", "is"
    ]

    // MARK: - low key → lowkey

    private static let lowKey = try! NSRegularExpression(pattern:
        #"(?i)(?<!\b(?:a|an|the|very|pretty|quite|fairly|more|so|it|this|that|things|something|stay|be|was|is)[ \t])\b(l)ow[- ]key\b(?=[ \t]+\w)"#)

    private static func joinLowkey(_ text: String) -> String {
        lowKey.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "$1owkey")
    }

    // MARK: - loki → lowkey

    /// The recognizer hears "lowkey" as the name Loki. Mid-sentence the replacement is lowercase "lowkey"; a sentence
    /// start keeps its capital.
    private static func applyLowkey(_ text: String) -> String {
        // Whole words: "author" and "authority" are not Thor.
        let said = Set(text.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init))
        guard said.isDisjoint(with: lokiNameTopics) else { return text }
        let ns = text as NSString
        let out = NSMutableString(string: text)
        for m in lokiPattern.matches(in: text, range: NSRange(location: 0, length: ns.length)).reversed() {
            func word(_ group: Int) -> String {
                m.range(at: group).location == NSNotFound ? "" : ns.substring(with: m.range(at: group)).lowercased()
                    .replacingOccurrences(of: "’", with: "'")
            }
            let before = word(1), after = word(4), next = word(5)
            guard !lokiNameGuards.contains(before) else { continue }
            let contracted = m.range(at: 3).location != NSNotFound
            if contracted {
                guard lokiIsFollowers.contains(after) else { continue }
            } else if after.isEmpty {
                let rest = ns.substring(from: NSMaxRange(m.range(at: 2)))
                guard lokiSpeakerBefore.contains(before) || rest.hasPrefix(",") && before.isEmpty else { continue }
            } else {
                guard !lokiNameFollowers.contains(after) else { continue }
                if ["is", "was"].contains(after), lokiNameComplements.contains(next) { continue }
            }
            let prefix = ns.substring(to: m.range(at: 2).location).trimmingCharacters(in: .whitespacesAndNewlines)
            let atSentenceStart = prefix.isEmpty || prefix.hasSuffix(".") || prefix.hasSuffix("!") || prefix.hasSuffix("?")
            let whole = contracted ? NSUnionRange(m.range(at: 2), m.range(at: 3)) : m.range(at: 2)
            out.replaceCharacters(in: whole, with: atSentenceStart ? "Lowkey" : "lowkey")
        }
        return out as String
    }

    /// Never learned as names (AutoDictionary): "Loki" was one sighting on its way to being protected as somebody's
    /// name.
    static let misheardNames: Set<String> = ["loki"]

    private static let lokiPattern = try! NSRegularExpression(
        pattern: #"(?:([\p{L}'’]+)[ \t]+)?\b([Ll]oki)\b(['’]s\b)?(?:[ \t]+([\p{L}'’]+))?(?:[ \t]+([\p{L}'’]+))?"#)
    private static let lokiIsFollowers: Set<String> = [
        "already", "pretty", "so", "really", "not", "kinda", "kind", "sort", "sorta", "actually", "getting", "just",
        "very", "too", "still", "like", "good", "bad", "cool", "great", "fire", "crazy", "insane", "annoying",
        "better", "worse", "fine", "nice", "sick", "wild", "always", "been", "gonna", "going"
    ]
    private static let lokiSpeakerBefore: Set<String> = [
        "i", "i'm", "im", "we", "you", "they", "it's", "its", "that's", "thats",
        "is", "was", "are", "so", "also", "just", "really", "kinda", "honestly", "ngl", "but", "actually"
    ]
    /// What only a person (or the logging tool) does or is joined to.
    private static let lokiNameFollowers: Set<String> = [
        "and", "or", "said", "says", "met", "meets", "told", "tells", "tried", "tries", "went", "goes",
        "from", "of", "who", "whose", "realized", "realised", "escaped", "returns", "returned", "fights", "fought",
        "died", "dies", "killed", "kills", "asked", "asks", "logs", "query", "queries"
    ]
    private static let lokiNameComplements: Set<String> = [
        "my", "his", "her", "our", "your", "the", "a", "an", "in", "from", "dead", "alive", "back", "called", "played"
    ]
    /// The show or the logging tool anywhere in the dictation: every Loki is the name.
    private static let lokiNameTopics: Set<String> = [
        "marvel", "mcu", "tva", "thor", "thanos", "tesseract", "odin", "asgard", "sylvie", "mobius", "avengers",
        "hiddleston", "laufeyson", "variant", "season", "episode", "grafana", "promtail", "mischief"
    ]
    /// Preceding words that make "Loki" the name: determiners, possessives, causatives, and talk about the word.
    private static let lokiNameGuards: Set<String> = [
        "the", "a", "an", "his", "her", "my", "our", "your", "its", "this", "that", "these", "those",
        "make", "makes", "made", "making", "let", "lets", "letting", "get", "gets", "got", "getting",
        "help", "helps", "helped", "helping", "see", "sees", "saw", "seen", "watch", "watches", "watched",
        "keep", "keeps", "kept", "keeping", "did", "do", "word", "write", "wrote", "writes", "written", "type",
        "typed", "hear", "heard", "hears", "spell", "spelled", "called", "named", "say", "says", "said", "as", "to"
    ]

    // MARK: - quality laws → quality loss

    /// The first word keeps its case.
    private static func applyQualityLoss(_ text: String) -> String {
        let ns = text as NSString
        let out = NSMutableString(string: text)
        for m in qualityLawPattern.matches(in: text, range: NSRange(location: 0, length: ns.length)).reversed() {
            let before = m.range(at: 1).location == NSNotFound ? "" : ns.substring(with: m.range(at: 1)).lowercased()
            guard !qualityLawSubjects.contains(before) else { continue }
            out.replaceCharacters(in: m.range(at: 3), with: "loss")
        }
        return out as String
    }

    private static let qualityLawPattern = try! NSRegularExpression(
        pattern: #"(?:([\p{L}'’]+)[ \t]+)?\b([Qq]uality)[ \t]+(laws?)\b"#)
    private static let qualityLawSubjects: Set<String> = [
        "air", "water", "food", "data", "environmental", "product", "drinking", "safety", "housing", "soil"
    ]

    private static func applyZephyr(_ text: String) -> String {
        let ns = text as NSString
        let out = NSMutableString(string: text)
        for m in zeferPattern.matches(in: text, range: NSRange(location: 0, length: ns.length)).reversed() {
            let after = m.range(at: 2).location == NSNotFound ? "" : ns.substring(with: m.range(at: 2)).lowercased()
            guard !zeferOtherWords.contains(after) else { continue }
            let word = ns.substring(with: m.range(at: 1))
            out.replaceCharacters(in: m.range(at: 1), with: word.first?.isUppercase == true ? "Zephyr" : "zephyr")
        }
        return out as String
    }
    private static let zeferPattern = try! NSRegularExpression(pattern: #"\b([Zz]efer)\b(?:[ \t]+([\p{L}]+))?"#)
    private static let zeferOtherWords: Set<String> = [
        "metabolic", "metabolism", "rate", "insulin", "cell", "cells", "ganglia", "ganglion", "body",
        "temperature", "temp", "thermometer", "layer", "dose", "area", "joint", "lamina", "membrane"
    ]

    private static func applyWhoop(_ text: String) -> String {
        replaceWordMatches(in: text, pattern: woopPattern) { _ in "WHOOP" }
    }
    private static let woopPattern = try! NSRegularExpression(pattern: #"\b[Ww]oop\b"#)

    private static func applyQuenchmark(_ text: String) -> String {
        replaceWordMatches(in: text, pattern: quenchmarcPattern) { word in
            word.first?.isUppercase == true ? "Quenchmark" : "quenchmark"
        }
    }
    private static let quenchmarcPattern = try! NSRegularExpression(pattern: #"\b[Qq]uenchmarc\b"#)

    private static func replaceWordMatches(in text: String, pattern: NSRegularExpression,
                                           replacement: (String) -> String) -> String {
        let ns = text as NSString
        let out = NSMutableString(string: text)
        for m in pattern.matches(in: text, range: NSRange(location: 0, length: ns.length)).reversed() {
            let word = ns.substring(with: m.range)
            out.replaceCharacters(in: m.range, with: replacement(word))
        }
        return out as String
    }
}