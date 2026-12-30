import Foundation

/// The recognizer is sure of them, so only the words around them can tell. Each needs its own context, and one word
/// from the other world ("gateway", "car", "database") in the same sentence keeps what was heard.
enum HeardNames {
    private struct Rule {
        /// A cheap look first: nearly every dictation has none of these.
        let hint: String
        let heard: NSRegularExpression
        let name: String
        let unless: NSRegularExpression?
        /// One of these has to be in the sentence.
        let only: NSRegularExpression?

        init(_ hint: String, _ heard: String, _ name: String, unless: String? = nil, only: String? = nil) {
            self.hint = hint
            self.heard = try! NSRegularExpression(pattern: heard)
            self.name = name
            func anyOf(_ words: String?) -> NSRegularExpression? { words.map { try! NSRegularExpression(pattern: #"(?i)\b(?:"# + $0 + #")\b"#) } }
            self.unless = anyOf(unless)
            self.only = anyOf(only)
        }
    }

    private static let rules: [Rule] = [
        Rule("nat", #"(?<=\b(?:on|to|from|off|in|onto|and|about) )(?:(?i:the|my) )NAT\b(?! (?i:gateway|table|type|rule|traversal|network|router|port))"#, "the NAS",
             unless: "routers?|firewalls?|ip|ips|ipv4|ipv6|subnets?|gateways?|port|ports|packets?|vpn|vpc|docker|tailscale"),
        Rule("pacing", #"(?<=\b(?i:smart|auto|automatic) )(?i:pacing)\b"#, "pasting",
             unless: "run|runs|runner|running|race|marathon|workout|training|heart|whoop|budget|spend|ads?|campaigns?|bids?"),
        Rule("axe", #"(?<=\b(?:on|from|via|across|through|check|search) )(?i:axe)\b(?! (?i:throwing|body|handle|head|murder))"#, "X",
             unless: "wood|chop|chopping|trees?|throw|deodorant|shower|spray|guitar|viking|weapons?|sword|game|damage"),
        Rule("threat", #"\b(?i:threat)(?=s?\b)"#, "thread",
             unless: "security|safety|death|kill|bomb|cyber|attack|attacks|danger|dangerous|military|terror|violence|hack|hackers?|malware|risks?|triple|legal|to",
             only: "read|open|over|messages?|chats?|t3|agents?|codex|claude|send|reply|continue|archive|settle|pin|new|other|old|previous"),
        Rule("life", #"\b(?i:life)(?= (?i:dictation|transcri\w+|previews?|captions?|words|stream|demo|translation)\b)"#, "live"),
        Rule("life", #"(?<=\b(?i:okay|ok|well|now), (?i:it['’]s) )life(?=[.,!]| now\b)|(?<=\b(?i:is|it['’]s) )life(?= or not\b)"#, "live"),
        Rule("get", #"(?<=\b(?i:upload|publish|commit|release|push)(?: (?i:it|this|that|all|everything|them|the code|the fix)){0,2} (?i:to) )(?i:get (?:up|hub))\b"#, "GitHub"),
        Rule("in to", #"\b(?i:further|deeper|deep|built|integrated?|turn(?:ed|s|ing)?|convert(?:ed|s|ing)?|merged?|look(?:ed|s|ing)?) in to(?= (?i:the|a|an|my|your|our|this|that|these|those|it|one|all)\b)"#, "into")
    ]

    static func apply(_ text: String) -> String {
        var out = text
        for rule in rules where out.range(of: rule.hint, options: .caseInsensitive) != nil {
            let ns = out as NSString
            let found = rule.heard.matches(in: out, range: NSRange(location: 0, length: ns.length))
            guard !found.isEmpty else { continue }
            let protected = DictationFinalPass.protectedRanges(ns)
            let next = NSMutableString(string: out)
            for match in found.reversed() where !protected.contains(where: { NSIntersectionRange($0, match.range).length > 0 }) {
                let sentence = Self.sentence(around: match.range, in: ns)
                if let unless = rule.unless, unless.firstMatch(in: sentence, range: NSRange(sentence.startIndex..., in: sentence)) != nil { continue }
                if let only = rule.only, only.firstMatch(in: sentence, range: NSRange(sentence.startIndex..., in: sentence)) == nil { continue }
                let heard = ns.substring(with: match.range)
                var name = rule.name
                if name == "thread", heard.first?.isUppercase == true { name = "Thread" }
                if name == "into" { name = heard.replacingOccurrences(of: " in to", with: " into") }
                // At the start of a sentence it keeps its capital.
                if name == "the NAS", heard.first?.isUppercase == true { name = name.prefix(1).uppercased() + name.dropFirst() }
                next.replaceCharacters(in: match.range, with: name)
            }
            out = next as String
        }
        return out
    }

    private static func sentence(around range: NSRange, in text: NSString) -> String {
        let ends = CharacterSet(charactersIn: ".!?\n")
        let before = text.rangeOfCharacter(from: ends, options: .backwards, range: NSRange(location: 0, length: range.location))
        let from = before.location == NSNotFound ? 0 : NSMaxRange(before), tail = NSMaxRange(range)
        let after = text.rangeOfCharacter(from: ends, options: [], range: NSRange(location: tail, length: text.length - tail))
        return text.substring(with: NSRange(location: from, length: (after.location == NSNotFound ? text.length : after.location) - from))
    }
}
