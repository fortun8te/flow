import Foundation

/// Words the recognizer commonly hears wrong in dictation, fixed from the words around them.
/// Dictation only: Opt+1 keeps what was typed.
///
/// - "property" for "properly": fixed when a verb or "-ing" word follows ("all property working");
///   a real property ("the property", "her property tax") keeps its word.
/// - "Loki" for "lowkey": fixed from the words around it; the show or the logging tool keeps a
///   real "Loki".
/// - "quality laws" for "quality loss": air/water/food quality laws stay laws.
enum DictationSoundAlikes {
    static func apply(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        var out = text
        // Cheap substring prefilter, then the guarded regex pass per rule.
        if out.range(of: "propert", options: .caseInsensitive) != nil { out = applyProperly(out) }
        if out.range(of: "oki", options: .caseInsensitive) != nil { out = applyLowkey(out) }
        if out.range(of: "uality", options: .caseInsensitive) != nil { out = applyQualityLoss(out) }
        return out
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

    // MARK: - loki → lowkey

    /// The recognizer often hears the adverb "lowkey" as the name Loki. Fixed when the words around it read as the adverb: a lowkey-style word follows ("Loki fire",
    /// "Loki hate it", "Loki be"), or a speaker word comes before and no name-style verb follows
    /// ("I Loki can't", "it's Loki fine"). The show or the logging tool anywhere in the dictation
    /// keeps every "Loki" ("the TVA", "Grafana Loki"), as do determiners, causatives and "Loki's".
    /// Mid-sentence the replacement is lowercase "lowkey"; a sentence start keeps its capital.
    private static func applyLowkey(_ text: String) -> String {
        let lower = text.lowercased()
        if lokiNameTopics.contains(where: { lower.contains($0) }) { return text }
        let ns = text as NSString
        let out = NSMutableString(string: text)
        for m in lokiPattern.matches(in: text, range: NSRange(location: 0, length: ns.length)).reversed() {
            guard m.range(at: 3).location == NSNotFound else { continue }          // "Loki's": the name
            let before = m.range(at: 1).location == NSNotFound ? "" : ns.substring(with: m.range(at: 1)).lowercased()
            let after = m.range(at: 4).location == NSNotFound ? "" : ns.substring(with: m.range(at: 4)).lowercased()
            guard !lokiNameGuards.contains(before) else { continue }
            let adverb = lokiLowkeyFollowers.contains(after)
                || (lokiSpeakerBefore.contains(before) && !lokiNameFollowers.contains(after))
            guard adverb else { continue }
            let prefix = ns.substring(to: m.range(at: 2).location).trimmingCharacters(in: .whitespacesAndNewlines)
            let atSentenceStart = prefix.isEmpty || prefix.hasSuffix(".") || prefix.hasSuffix("!") || prefix.hasSuffix("?")
            out.replaceCharacters(in: m.range(at: 2), with: atSentenceStart ? "Lowkey" : "lowkey")
        }
        return out as String
    }

    private static let lokiPattern = try! NSRegularExpression(
        pattern: #"(?:([\p{L}'’]+)[ \t]+)?\b([Ll]oki)\b(['’]s\b)?(?:[ \t]+([\p{L}'’]+))?"#)
    /// Words that only follow the adverb "lowkey" in speech, never the name Loki.
    private static let lokiLowkeyFollowers: Set<String> = [
        "be", "want", "need", "wanna", "gonna", "gotta", "love", "hate", "like", "think", "feel", "miss",
        "wish", "hope", "prefer", "regret", "enjoy", "agree", "can't", "can’t", "don't", "don’t", "didn't",
        "didn’t", "fire", "cool", "good", "great", "nice", "funny", "crazy", "insane", "wild", "sick",
        "scary", "scared", "sad", "tired", "hungry", "obsessed", "annoying", "annoyed", "mid", "bad",
        "kinda", "sorta", "pretty", "so", "really", "just"
    ]
    /// Speaker words before "Loki" that make it the adverb ("I Loki", "that's Loki").
    private static let lokiSpeakerBefore: Set<String> = [
        "i", "i'm", "i’m", "im", "we", "you", "they", "it's", "it’s", "its", "that's", "that’s", "thats",
        "is", "was", "so", "also", "just", "really", "kinda", "honestly", "ngl"
    ]
    /// Verbs and links that follow the name ("Loki is", "Loki met", "Loki does").
    private static let lokiNameFollowers: Set<String> = [
        "is", "was", "has", "had", "and", "or", "said", "says", "met", "meets", "told", "tells", "tried",
        "tries", "wants", "needs", "went", "goes", "does", "did", "will", "would", "could", "should",
        "can", "gets", "got", "makes", "made", "from", "of", "in", "at", "on", "with", "to", "the", "a",
        "an", "who", "which", "realized", "escaped", "returns", "returned", "cloud", "logs", "query"
    ]
    /// The show or the logging tool anywhere in the dictation: every Loki is the name.
    private static let lokiNameTopics: [String] = [
        "marvel", "mcu", "tva", "thor", "odin", "asgard", "sylvie", "mobius", "avengers", "hiddleston",
        "laufeyson", "variant", "season", "episode", "grafana", "promtail", "god of mischief"
    ]
    /// Preceding words that make "Loki" the name: determiners, possessives and causatives.
    private static let lokiNameGuards: Set<String> = [
        "the", "a", "an", "his", "her", "my", "our", "your", "its", "this", "that", "these", "those",
        "make", "makes", "made", "making", "let", "lets", "letting", "get", "gets", "got", "getting",
        "help", "helps", "helped", "helping", "see", "sees", "saw", "seen", "watch", "watches", "watched",
        "keep", "keeps", "kept", "keeping"
    ]

    // MARK: - quality laws → quality loss

    /// "without any quality laws" is nearly always "quality loss". Real laws keep their word:
    /// "air quality laws", "water quality law". The first word keeps its case.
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
}
