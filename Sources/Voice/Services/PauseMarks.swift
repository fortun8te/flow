import Foundation

enum PauseMarks {
    private static func regex(_ pattern: String) -> NSRegularExpression { try! NSRegularExpression(pattern: pattern) }

    /// These never end a phrase, so a comma after one is only a breath.
    private static let breath = regex(#"(?i)\b(the|a|an|my|your|our|their|of|to),[ \t]+(?!(?:uh|um|like|say|you know|i mean|well|for|as|if|or|and|perhaps|maybe|in)\b)(?=[a-z])"#)
    private static let subject = regex(#"\b(I|[Ww]e|[Tt]hey),[ \t]+(?=(?:don['’]t|didn['’]t|can['’]t|won['’]t|wasn['’]t|haven['’]t|couldn['’]t|wouldn['’]t|have|had|am|was|were|want|need|think)\b)"#)
    private static let capital = regex(#"\b([Bb]ecause|[Aa]nd|[Bb]ut|or|so|if|when|that|the|a|to|of|with),?[ \t]+(Is|Are|Was|Were|Do|Does|Did|Can|Could|Would|Should|Will|It|It['’]s|We|You|He|She|They|This|That|There|What|Why|How|If|When)\b(?![ \t]+[A-Z])"#)

    static func tidy(_ text: String) -> String {
        guard text.contains(",") || text.contains(where: \.isUppercase) else { return text }
        var out = text
        for (rule, lower) in [(breath, false), (subject, false), (capital, true)] {
            let ns = out as NSString
            let found = rule.matches(in: out, range: NSRange(location: 0, length: ns.length))
            guard !found.isEmpty else { continue }
            let protected = DictationFinalPass.protectedRanges(ns)
            let next = NSMutableString(string: out)
            for match in found.reversed() where !protected.contains(where: { NSIntersectionRange($0, match.range).length > 0 }) {
                let first = ns.substring(with: match.range(at: 1))
                next.replaceCharacters(in: match.range, with: first + " " + (lower ? ns.substring(with: match.range(at: 2)).lowercased() : ""))
            }
            out = next as String
        }
        return out
    }

    private static let beforeNot = regex(#"(?i)\b((?:can|could|do|does|did|is|are|was|were|will|would|should|have|has|am) (?:i|you|we|they|he|she|it|that|this|things)|like|also|(?:it|that|he|she|thing)['’]s|(?:we|they|you)['’]re|i['’]m),([ \t]+not)\b"#)
    private static let twice = regex(#"(?i)\bthat (that)\b"#)

    static func undo(_ answer: String, source: String) -> String {
        var out = answer
        let said = source.lowercased().replacingOccurrences(of: "\u{2019}", with: "'")
        let ns = out as NSString
        let commas = NSMutableString(string: out)
        for match in beforeNot.matches(in: out, range: NSRange(location: 0, length: ns.length)).reversed() {
            let words = ns.substring(with: match.range(at: 1)), rest = ns.substring(with: match.range(at: 2))
            guard !said.contains((words + ",").lowercased().replacingOccurrences(of: "\u{2019}", with: "'")) else { continue }
            commas.replaceCharacters(in: match.range, with: words + rest)
        }
        out = commas as String
        if twice.firstMatch(in: source, range: NSRange(source.startIndex..., in: source)) == nil {
            out = twice.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "$1")
        }
        return out
    }
}
