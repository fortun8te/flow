import Foundation

/// 28 Nov 2026: the cleanup models join lines the speaker broke on purpose — a spoken
/// "new line" in dictation or a break in the selected text. The break is the user's, not the
/// model's. Every break he typed that the polished text lost (or a blank line it
/// shrank) is put back by word alignment, tolerating corrected typos around it: only
/// newlines go back, never a word changes. When the words around a break no longer
/// resemble the user's, the model restructured and that spot stays as it wrote it.
enum LineBreakRestoration {
    /// Above this many word tokens the O(n·m) alignment is not worth the wait.
    private static let maxWords = 900
    /// Tenths of the source's words the model must still carry unchanged, in order, to align.
    private static let minimumMatchRatio = 4
    /// Longest run of changed characters around one break that is still compared.
    private static let maxRegion = 80

    struct Token {
        let word: String
        let range: Range<String.Index>
    }

    static func restore(source: String, edited: String) -> String {
        guard nonEmptyLineCount(source) >= 2 else { return edited }

        let src = tokens(source)
        let edit = tokens(edited)
        guard src.count >= 2, edit.count >= 2, src.count <= maxWords, edit.count <= maxWords else { return edited }
        let matched = align(src, edit)
        // Typos change words, so only a minority has to match exactly; each break is checked on its own below.
        guard matched.count >= max(2, src.count * minimumMatchRatio / 10) else { return edited }

        // Walk the user's line breaks. Each one is placed between the nearest exactly matched words; when a word
        // next to the break was corrected ("tihisis" -> "this is"), the closest spelling decides the spot.
        var replacements: [(gap: Range<String.Index>, newlines: Int)] = []
        var usedBoundaries = Set<Int>()
        var anchor = 0
        for k in 1..<src.count {
            let breaks = source[src[k - 1].range.upperBound..<src[k].range.lowerBound].lazy.filter(\.isNewline).count
            guard breaks > 0 else { continue }
            while anchor < matched.count, matched[anchor].0 < k { anchor += 1 }
            let previous = anchor > 0 ? matched[anchor - 1] : (-1, -1)
            let next = anchor < matched.count ? matched[anchor] : (src.count, edit.count)
            let left = src[(previous.0 + 1)..<k].map(\.word).joined()
            let right = src[k..<next.0].map(\.word).joined()
            let middle = edit[(previous.1 + 1)..<next.1].map(\.word)
            guard let split = bestSplit(left: left, right: right, edited: middle) else { continue }
            // `boundary` is the edited word that starts the new line.
            let boundary = previous.1 + 1 + split
            guard boundary > 0, boundary < edit.count, usedBoundaries.insert(boundary).inserted else { continue }

            let gapRange = edit[boundary - 1].range.upperBound..<edit[boundary].range.lowerBound
            let wanted = min(2, breaks)
            let present = edited[gapRange].filter(\.isNewline).count
            guard present < wanted, !isInsideFencedBlock(edited, at: gapRange.upperBound) else { continue }
            if let firstNewline = edited[gapRange].firstIndex(where: \.isNewline) {
                // A blank line shrunk to a single break: add the missing one, leaving list markers alone.
                replacements.append((firstNewline..<firstNewline, wanted - present))
            } else if let last = edited[gapRange].lastIndex(where: { $0 == " " || $0 == "\t" }) {
                // The break replaces the last run of spaces, so quotes and brackets move down with their word.
                var first = last
                while first > gapRange.lowerBound {
                    let before = edited.index(before: first)
                    guard edited[before] == " " || edited[before] == "\t" else { break }
                    first = before
                }
                replacements.append((first..<edited.index(after: last), wanted))
            }
        }
        guard !replacements.isEmpty else { return edited }

        var result = edited
        for replacement in replacements.reversed() {
            result.replaceSubrange(replacement.gap, with: String(repeating: "\n", count: replacement.newlines))
        }
        return result
    }

    /// How many of the edited words between two anchors belong above the break: the split whose two halves
    /// are spelled closest to what he typed on each side. Nil when neither half resembles it (a rewrite).
    private static func bestSplit(left: String, right: String, edited: [String]) -> Int? {
        // The next line's first word matched exactly: the break goes right before it. Otherwise, if the
        // previous line's last word matched exactly: the break goes right after it.
        if right.isEmpty { return edited.count }
        if left.isEmpty { return 0 }
        let typed = left.count + right.count
        let replaced = edited.reduce(0) { $0 + $1.count }
        guard typed <= maxRegion, replaced <= maxRegion * 2 else { return nil }
        var best: (split: Int, cost: Int)?
        for split in 0...edited.count {
            let cost = distance(left, edited[0..<split].joined()) + distance(right, edited[split...].joined())
            if best == nil || cost < best!.cost { best = (split, cost) }
        }
        guard let found = best, found.cost * 10 <= max(typed, replaced) * 6 else { return nil }
        return found.split
    }

    /// Levenshtein distance.
    private static func distance(_ a: String, _ b: String) -> Int {
        let x = Array(a), y = Array(b)
        if x.isEmpty || y.isEmpty { return max(x.count, y.count) }
        var row = Array(0...y.count)
        for i in 1...x.count {
            var diagonal = row[0]
            row[0] = i
            for j in 1...y.count {
                let above = row[j]
                row[j] = min(above + 1, row[j - 1] + 1, diagonal + (x[i - 1] == y[j - 1] ? 0 : 1))
                diagonal = above
            }
        }
        return row[y.count]
    }

    private static func nonEmptyLineCount(_ text: String) -> Int {
        text.components(separatedBy: .newlines)
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.count
    }

    /// Words as alignment anchors: letters, digits and apostrophes, lowercased.
    private static func tokens(_ text: String) -> [Token] {
        var result: [Token] = []
        var start: String.Index?
        func flush(_ end: String.Index) {
            guard let begin = start, begin < end else { return }
            result.append(Token(word: text[begin..<end].lowercased(), range: begin..<end))
        }
        for index in text.indices {
            let character = text[index]
            if character.isLetter || character.isNumber || character == "'" || character == "’" {
                if start == nil { start = index }
            } else {
                flush(index)
                start = nil
            }
        }
        flush(text.endIndex)
        return result
    }

    /// Longest common word subsequence as index pairs, in order.
    private static func align(_ a: [Token], _ b: [Token]) -> [(Int, Int)] {
        let n = a.count, m = b.count
        var table = [[Int]](repeating: [Int](repeating: 0, count: m + 1), count: n + 1)
        for i in 0..<n {
            let word = a[i].word
            for j in 0..<m {
                table[i + 1][j + 1] = word == b[j].word ? table[i][j] + 1 : max(table[i][j + 1], table[i + 1][j])
            }
        }
        var pairs: [(Int, Int)] = []
        var i = n, j = m
        while i > 0, j > 0 {
            if a[i - 1].word == b[j - 1].word, table[i][j] == table[i - 1][j - 1] + 1 {
                pairs.append((i - 1, j - 1))
                i -= 1
                j -= 1
            } else if table[i - 1][j] >= table[i][j - 1] {
                i -= 1
            } else {
                j -= 1
            }
        }
        return pairs.reversed()
    }

    /// True when the position sits inside a ``` or ~~~ fenced block, where layout is the author's.
    private static func isInsideFencedBlock(_ text: String, at position: String.Index) -> Bool {
        var open: Character?
        for line in text[text.startIndex..<position].components(separatedBy: .newlines) {
            let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
            guard let marker = trimmed.first, marker == "`" || marker == "~" else { continue }
            let count = trimmed.prefix(while: { $0 == marker }).count
            guard count >= 3 else { continue }
            if open == nil { open = marker }
            else if open == marker { open = nil }
        }
        return open != nil
    }
}
