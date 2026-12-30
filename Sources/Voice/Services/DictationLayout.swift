import Foundation

/// Layout belongs to the dictation, including a command whose entire payload is
/// a line break. Cleanup models edit the contents of lines, not their separators.
enum DictationLayout {
    /// Original separators stay outside every range. Fenced and indented code
    /// is copied verbatim, never submitted as isolated prose without its fence.
    static func cleanupSections(in text: String, limit: Int) -> [Range<String.Index>] {
        guard limit > 0 else { return [] }
        let fences = fencedCodeRanges(in: text)
        var fenceIndex = 0
        var ranges: [Range<String.Index>] = []
        for line in text.split(whereSeparator: \.isNewline) {
            while fenceIndex < fences.count && fences[fenceIndex].upperBound <= line.startIndex {
                fenceIndex += 1
            }
            if fenceIndex < fences.count && fences[fenceIndex].overlaps(line.startIndex..<line.endIndex) { continue }
            let indent = line.prefix(while: { $0 == " " || $0 == "\t" })
            if indent.count >= 4 || indent.contains("\t") { continue }
            var start = line.startIndex
            while start < line.endIndex {
                while start < line.endIndex && text[start].isWhitespace { text.formIndex(after: &start) }
                guard start < line.endIndex else { break }
                let limitIndex = text.index(start, offsetBy: limit, limitedBy: line.endIndex) ?? line.endIndex
                var end = limitIndex
                if limitIndex < line.endIndex {
                    let prefix = text[start...limitIndex]
                    let mid = text.index(start, offsetBy: limit / 2)
                    let sentenceEnd = prefix.indices.reversed().first { index in
                        index > mid && text[index].isWhitespace && ".!?".contains(text[text.index(before: index)])
                    }
                    if let boundary = sentenceEnd ?? prefix.lastIndex(where: \.isWhitespace) {
                        end = boundary
                    } else {
                        // Long unbroken identifiers/URLs are copied, not split.
                        start = text[limitIndex..<line.endIndex].firstIndex(where: \.isWhitespace) ?? line.endIndex
                        continue
                    }
                }
                var contentEnd = end
                while contentEnd > start && text[text.index(before: contentEnd)].isWhitespace {
                    text.formIndex(before: &contentEnd)
                }
                if start < contentEnd { ranges.append(start..<contentEnd) }
                start = end
            }
        }
        return ranges
    }

    /// Fenced code blocks (``` or ~~~) as ranges of whole lines, in order. An unclosed fence runs to the end.
    /// (Ported from PR #1; `DictationFinalPass` has no fence helper in this tree.)
    static func fencedCodeRanges(in text: String) -> [Range<String.Index>] {
        var ranges: [Range<String.Index>] = []
        var open: (marker: String, start: String.Index)?
        var lineStart = text.startIndex
        while lineStart < text.endIndex {
            let lineEnd = text[lineStart...].firstIndex(where: \.isNewline) ?? text.endIndex
            let trimmed = text[lineStart..<lineEnd].drop(while: { $0 == " " || $0 == "\t" })
            if let marker = ["```", "~~~"].first(where: { trimmed.hasPrefix($0) }) {
                if let current = open, current.marker == marker {
                    ranges.append(current.start..<lineEnd)
                    open = nil
                } else if open == nil {
                    open = (marker, lineStart)
                }
            }
            guard lineEnd < text.endIndex else { break }
            lineStart = text.index(after: lineEnd)
        }
        if let open { ranges.append(open.start..<text.endIndex) }
        return ranges
    }

    private static let structuredLine = try! NSRegularExpression(
        pattern: #"^[ \t]*(?:(?:[-+*•>]|#{1,6}|[0-9]{1,3}[.)])[ \t]+|`{3,}|~{3,}|(?:let|var|const|func|def|class|struct|import|return)[ \t]+.*[;=()])"#)

}
