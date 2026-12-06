import Foundation

/// Layout for an Opt+1 result (22 Nov 2026: "it still really doesn't do proper line breaks"; 28 Nov 2026: any
/// line break in the selection used to switch the whole layout off, so a trailing "\n" killed every list).
///
/// - The typed outer whitespace (leading spaces, a trailing "\n" or "\n\n") is kept exactly.
/// - A single-line selection gets the dictation layout (DictationParagraphs), as before.
/// - A selection with line breaks keeps every line he laid out: fenced and indented code, list and heading
///   lines, quotes and lines he split himself are copied verbatim. Only a prose line that is a wall of text
///   (40+ words) or carries an inline enumeration ("First, ... Second, ...", "1) ... 2) ...",
///   "Three things: a, b and c") is laid out, and its list markers are normalised.
/// - 28 Nov 2026: a model that joined the lines he broke on purpose gets them back (LineBreakRestoration)
///   before any layout runs; only when they cannot be aligned safely does its joined line stand.
/// - Only line breaks and list markers may change: the words must be the same, or the edit is returned as is.
///
/// Deterministic and cheap (no model call): a few regex passes over the edited text.
enum OptOneLayout {
    static func apply(source: String, edited: String) -> String {
        let sourceCore = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let core = LineBreakRestoration.restore(source: sourceCore,
                                                edited: edited.trimmingCharacters(in: .whitespacesAndNewlines))
        let multiline = core.contains(where: \.isNewline)
        guard !core.isEmpty, (multiline || !looksLikeCode(core)) else { return edited }
        // Lines he split himself are not re-wrapped: when the join cannot be aligned back, the model keeps its edit as is.
        if sourceCore.contains(where: \.isNewline), !multiline { return edited }
        // The outer whitespace belongs to what he typed, not to the model.
        let lead = String(source.prefix { $0.isWhitespace })
        let trail = String(source.reversed().prefix { $0.isWhitespace }.reversed())
        let laidOut = multiline
            ? layoutLines(core)
            : DictationParagraphs.formatDictation(core)
        // A blank line the user typed between their own list items is their layout (29 Nov 2026): only tidy lists he did not lay out.
        let typedListGaps = DictationParagraphs.normalizeLists(sourceCore) != sourceCore
        let normalized = typedListGaps ? laidOut : DictationParagraphs.normalizeLists(laidOut)
        // Only line breaks and list markers may change: the words must be the same.
        guard sameWords(core, normalized) else { return edited }
        return lead + normalized + trail
    }

    static func looksLikeCode(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") { return true }
        if text.contains("{") || text.contains("}") || text.contains("</") || text.contains("=>") { return true }
        let semicolons = text.filter { $0 == ";" }.count
        return semicolons >= 2
    }

    /// Lays out only the prose lines that need it. Every separator is copied from the input, so the lines he
    /// typed keep their breaks.
    static func layoutLines(_ text: String) -> String {
        var result = ""
        var cursor = text.startIndex
        var fence: String?
        for span in text.split(whereSeparator: \.isNewline) {
            result += text[cursor..<span.startIndex]
            let line = String(span)
            let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
            if let marker = ["```", "~~~"].first(where: { trimmed.hasPrefix($0) }) {
                if fence == nil { fence = marker } else if fence == marker { fence = nil }
                result += line
            } else if fence != nil || !needsLayout(line) {
                result += line
            } else {
                result += DictationParagraphs.formatDictation(line)
            }
            cursor = span.endIndex
        }
        result += text[cursor...]
        return result
    }

    private static let structuredLine = try! NSRegularExpression(
        pattern: #"\A(?:[-+*•>]|[0-9]{1,3}[.)]|#{1,6})[\t ]+"#)

    /// A prose line that may be laid out: not indented (code, continuation), not already a list, heading or quote,
    /// and either a wall of text or a list written inline.
    static func needsLayout(_ line: String) -> Bool {
        guard let first = line.first, !first.isWhitespace else { return false }
        if looksLikeCode(line) { return false }
        if structuredLine.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil { return false }
        return line.split(whereSeparator: \.isWhitespace).count >= 40 || DictationParagraphs.hasInlineList(line)
    }

    private static let listMarker = try! NSRegularExpression(pattern: #"(?m)^[ \t]*(?:[-*+•]|[0-9]{1,3}[.)])(?=[ \t])"#)

    /// Same words in the same order, ignoring list markers ("1.", "1)", "-", "*") and the spoken ordinals a list replaced.
    static func sameWords(_ a: String, _ b: String) -> Bool {
        let markers: Set<String> = ["first", "firstly", "second", "secondly", "third", "thirdly", "fourth", "fifth",
                                    "sixth", "seventh", "eighth", "ninth", "lastly", "finally", "number", "one", "two",
                                    "three", "four", "five", "six", "seven", "eight", "nine", "and", "of", "all"]
        func words(_ s: String) -> [String] {
            let bare = listMarker.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "")
            return bare.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "'" && $0 != "’" })
                .map(String.init).filter { Int($0) == nil && !markers.contains($0) }
        }
        return words(a) == words(b)
    }
}
