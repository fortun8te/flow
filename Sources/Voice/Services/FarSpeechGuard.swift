import Foundation

/// Measured on all 1,057 saved dictations: the 40 real quiet phrases fail at least one of the three. No answer keeps
/// the words, and what was left out stays in the run record.
enum FarSpeechGuard {
    static let quieter = -9.0, aboveBackground = 11.0
    static let agreementNeeded = 0.5
    static let minimumWords = 3, minimumOwnWords = 12
    /// Checking is capped: a recording with more doubtful places than this is left alone.
    static let maximumChecks = 4

    struct Block: Equatable, Sendable {
        var words: Range<Int>
        var start: Double, end: Double
        var relative = 0.0, above = 0.0
    }

    /// Runs of words without a pause over a second.
    static func blocks(_ words: [ASRWordConfidence]) -> [Block] {
        var out: [Block] = []
        for (index, word) in words.enumerated() {
            guard let start = word.start, let end = word.end else { return [] }
            if let last = out.last, start - last.end <= 1 {
                out[out.count - 1].words = last.words.lowerBound..<(index + 1)
                out[out.count - 1].end = max(last.end, end)
            } else {
                out.append(Block(words: index..<(index + 1), start: start, end: end))
            }
        }
        return out
    }

    /// The places quiet enough to doubt. Neighbours under 3 s apart are one place.
    static func suspects(words: [ASRWordConfidence], samples: [Float]) -> [Block] {
        var all = blocks(words)
        guard all.count > 1 else { return [] }
        let frames = levels(samples)
        guard frames.count > 20 else { return [] }
        let floor = percentile(frames, 0.10)
        let loud = all.map { block -> Double in
            let from = min(frames.count, max(0, Int(block.start * 10)))
            let to = min(frames.count, max(from, Int((block.end * 10).rounded(.up)) + 1))
            return from < to ? percentile(Array(frames[from..<to]), 0.80) : -100
        }
        let order = all.indices.sorted { loud[$0] < loud[$1] }
        var seen = 0
        var typical = loud[order[order.count - 1]]
        for index in order {
            seen += all[index].words.count
            if Double(seen) >= Double(words.count) * 0.6 { typical = loud[index]; break }
        }
        for index in all.indices {
            all[index].relative = loud[index] - typical
            all[index].above = loud[index] - floor
        }
        var out: [Block] = []
        for block in all where block.words.count >= minimumWords && block.end > block.start
            && block.relative <= quieter && block.above <= aboveBackground {
            if let last = out.last, last.words.upperBound == block.words.lowerBound, block.start - last.end < 3 {
                out[out.count - 1].words = last.words.lowerBound..<block.words.upperBound
                out[out.count - 1].end = block.end
            } else { out.append(block) }
        }
        let doubted = out.reduce(0) { $0 + $1.words.count }
        guard out.count <= maximumChecks, words.count - doubted >= minimumOwnWords, doubted * 3 <= words.count else { return [] }
        return out
    }

    /// How much of the line the second recogniser also heard, in order, from 0 to 1.
    static func agreement(_ line: [String], _ heard: String) -> Double {
        let left = line.flatMap(tokens), right = tokens(heard)
        guard !left.isEmpty else { return 1 }
        var row = [Int](repeating: 0, count: right.count + 1)
        for word in left {
            var diagonal = 0
            for index in right.indices {
                let above = row[index + 1]
                row[index + 1] = word == right[index] ? diagonal + 1 : max(above, row[index])
                diagonal = above
            }
        }
        return Double(row[right.count]) / Double(left.count)
    }

    /// The segments without the words at `dropped` (positions over all segments' words), or nil when a segment's
    /// words do not spell its text: then nothing is touched.
    static func removing(_ dropped: [Range<Int>], from segments: [TranscriptSegment]) -> [TranscriptSegment]? {
        func compact(_ text: String) -> String { text.lowercased().filter { !$0.isWhitespace } }
        var out: [TranscriptSegment] = [], offset = 0
        for var segment in segments {
            let words = segment.wordConfidences ?? []
            let kept = words.indices.filter { index in !dropped.contains { $0.contains(offset + index) } }.map { words[$0] }
            offset += words.count
            guard kept.count < words.count else { out.append(segment); continue }
            guard compact(words.map(\.word).joined()) == compact(segment.text) else { return nil }
            guard !kept.isEmpty else { continue }
            segment.text = kept.map(\.word).joined(separator: " ")
            segment.wordConfidences = kept
            segment.startTime = kept.first?.start ?? segment.startTime
            segment.endTime = kept.last?.end ?? segment.endTime
            out.append(segment)
        }
        return out
    }

    /// The transcript without far speech. `second` hears a stretch of samples again, or answers nil.
    static func clean(_ segments: [TranscriptSegment], samples: () -> [Float]?,
                      second: ([Float]) async -> String?) async -> (segments: [TranscriptSegment], dropped: [String]) {
        let words = segments.flatMap { $0.wordConfidences ?? [] }
        // Without a pause of a second there is nothing to compare, and the file is not read.
        guard words.count >= minimumOwnWords + minimumWords, blocks(words).count > 1, let samples = samples() else { return (segments, []) }
        var ranges: [Range<Int>] = [], lines: [String] = []
        for block in suspects(words: words, samples: samples) {
            let line = words[block.words].map(\.word)
            var best = 0.0, answered = false
            // Close up first, then with what surrounds it: a mumble is often only understood in its sentence.
            for margin in [1.0, 8.0] {
                let from = max(0, Int((block.start - margin) * 16_000))
                let to = min(samples.count, Int((block.end + margin) * 16_000), from + UnifiedSecondOpinion.maxSeconds * 16_000)
                guard to - from > 8_000, let heard = await second(Array(samples[from..<to])) else { continue }
                answered = true
                best = max(best, agreement(line, heard))
                if best >= agreementNeeded { break }
            }
            guard answered, best < agreementNeeded else { continue }
            ranges.append(block.words)
            lines.append(line.joined(separator: " "))
        }
        guard !ranges.isEmpty, let kept = removing(ranges, from: segments) else { return (segments, []) }
        return (kept, lines)
    }

    /// Level of every 100 ms, in dB.
    private static func levels(_ samples: [Float]) -> [Double] {
        stride(from: 0, to: samples.count - samples.count % 1_600, by: 1_600).map { start in
            var sum: Float = 0
            for index in start..<(start + 1_600) { sum += samples[index] * samples[index] }
            return 20 * log10(Double((sum / 1_600).squareRoot()) + 1e-7)
        }
    }

    private static func percentile(_ values: [Double], _ share: Double) -> Double {
        let sorted = values.sorted()
        guard let last = sorted.last else { return -100 }
        let place = share * Double(sorted.count - 1), low = Int(place)
        return low + 1 < sorted.count ? sorted[low] + (sorted[low + 1] - sorted[low]) * (place - Double(low)) : last
    }

    private static func tokens(_ text: String) -> [String] {
        text.lowercased().split { !$0.isLetter && !$0.isNumber && $0 != "'" && $0 != "\u{2019}" }
            .map { $0.replacingOccurrences(of: "\u{2019}", with: "'") }
    }
}
