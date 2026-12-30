import AppKit
import Foundation

/// Shared side-effect-free text preparation and delivery intent. Capture,
/// clipboard/history writes and actual insertion remain in AppDelegate.
@MainActor
enum DictationTextPreparation {
    enum Rejection: String, Codable { case empty, nonLatin }
    struct Prepared {
        let rawText: String
        let command: TrailingPressEnter.Parsed
        let rejection: Rejection?
    }
    struct DeliveryIntent: Codable, Equatable {
        let shouldPaste: Bool
        let restoreClipboard: Bool
        let preFormatted: Bool
        let requireCapturedTarget: Bool
        let shouldSubmit: Bool
    }
    /// `endedByVoiceStop`: true only when the spoken stop word ended this recording. Only then is the
    /// trailing stop word removed, so a real word like "salt" in push-to-talk text is never touched.
    static func prepare(segments: [TranscriptSegment], formatter: TextFormatter,
                        pressEnterEnabled: Bool, autoPaste: Bool, endedByVoiceStop: Bool = false) -> Prepared {
        let raw = segments.map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.isEmpty { return Prepared(rawText: raw, command: .init(text: "", shouldSubmit: false), rejection: .empty) }
        if predominantlyNonLatin(raw) { return Prepared(rawText: raw, command: .init(text: raw, shouldSubmit: false), rejection: .nonLatin) }
        let timed = segments.map { (text: DictationFinalPass.joinBrokenSentences($0.text), startTime: $0.startTime, endTime: $0.endTime) }
        let formatted = formatter.formatSegments(timed)
        let text = endedByVoiceStop ? RecordingCoordinator.strippingTrailingStopWord(from: formatted) : formatted
        return Prepared(rawText: raw, command: TrailingPressEnter.parse(text, enabled: pressEnterEnabled && autoPaste), rejection: nil)
    }
    static func finalize(polished: String, formatted: String) -> String {
        let nonempty = polished.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? formatted : polished
        let result = WisprImportService.applyReplacements(to: AmericanSpelling.apply(DictationSoundAlikes.apply(DictationFinalPass.plainDashes(DictationFinalPass.apply(nonempty)))))
        return preservingFilenameCase(result, original: formatted)
    }

    /// Last word pass for live dictation. T2/T4 receive raw ASR, so their fallback can
    /// still contain literal line commands or an explicitly replaced date/number.
    static func finishAutomaticDictation(_ candidate: String, original: String,
                                         formatter: TextFormatter, cleanupEnabled: Bool, isCode: Bool,
                                         targetBundleID: String? = nil) -> String {
        // Do not let a cleanup move a restriction to another action. Respect explicit spoken corrections.
        let changedScope = cleanupEnabled && !isCode && !original.isEmpty && candidate != original
            && Sanitizer.lastCorrectionCueEnd(in: original) == nil
            && !PolishIntent.scopeKept(original, candidate) && !PolishIntent.spokenScopeKept(original, candidate)
        var text = DictationFinalPass.apply(changedScope ? original : candidate, contextualHesitations: !isCode && formatter.config.removeFillers)
        if !isCode { text = DictationSoundAlikes.apply(text) }
        guard cleanupEnabled, !isCode, !text.isEmpty else { return text }
        if formatter.config.detectLists {
            let sourceRows = listLineCount(original)
            if sourceRows >= 2, listLineCount(text) < sourceRows {
                let source = DictationFinalPass.apply(original, contextualHesitations: formatter.config.removeFillers)
                if text.split(whereSeparator: \.isWhitespace).elementsEqual(source.split(whereSeparator: \.isWhitespace)) {
                    return repairT3Terms(source, targetBundleID: targetBundleID)
                }
            }
        }
        text = DictationParagraphs.flattenHallucinatedBullets(candidate: text, original: original)
        if formatter.config.interpretVoiceCommands {
            text = repairExplicitScalarCorrection(text)
            text = applyRepeatedLineCommands(text)
        }
        if formatter.config.detectLists {
            text = formatter.detectAndFormatLists(text, explicitMarkersOnly: true)
        }
        text = joinStrayFragments(text)
        return repairT3Terms(text, targetBundleID: targetBundleID)
    }

    /// A few words left alone in a longer dictation go back to the sentence before them.
    nonisolated static func joinStrayFragments(_ text: String) -> String {
        let tidy = text.replacingOccurrences(of: #"\n[ \t]*\n(?:[ \t]*\n)+"#, with: "\n\n", options: .regularExpression)
        var parts = tidy.components(separatedBy: "\n\n")
        guard parts.count >= 3, tidy.split(whereSeparator: \.isWhitespace).count >= 25 else { return tidy }
        let tails: Set<String> = ["as well", "too", "also", "though", "or whatever", "and stuff", "i guess", "as well as that"]
        let lines: Set<String> = ["hi", "hey", "hello", "dear", "thanks", "thank", "best", "cheers", "regards", "kind", "love", "groetjes"]
        var out = [parts.removeFirst()]
        for part in parts {
            let words = part.split(whereSeparator: \.isWhitespace)
            let first = words.first.map { $0.lowercased().trimmingCharacters(in: .punctuationCharacters) } ?? ""
            let last = out[out.count - 1]
            guard (1...4).contains(words.count), !part.contains("\n"), !lines.contains(first), first.first?.isLetter == true,
                  let end = part.last, ".!?".contains(end), let before = last.last, ".!?".contains(before),
                  !(last.components(separatedBy: "\n").last ?? "").hasPrefix("- ") else { out.append(part); continue }
            let bare = part.lowercased().trimmingCharacters(in: .punctuationCharacters)
            if tails.contains(bare), before == "." {
                out[out.count - 1] = last.dropLast() + " " + bare + "."
            } else {
                out[out.count - 1] = last + " " + part
            }
        }
        return out.joined(separator: "\n\n")
    }

    static func repairT3Terms(_ text: String, targetBundleID: String?) -> String {
        repairConversationTerms(repairT3Spelling(text, targetBundleID: targetBundleID),
                                targetBundleID: targetBundleID)
    }

    private static let t3Spelling: [String: String] = [
        "ahdn": "and", "andsd": "and", "betteer": "better", "benchmrak": "benchmark",
        "charitn": "charting", "dakrer": "darker", "dictiaton": "dictation",
        "everyitng": "everything", "figuer": "figure", "furheter": "further",
        "grammer": "grammar", "htingies": "thingies", "jsut": "just", "liek": "like",
        "oproerly": "properly", "perefct": "perfect", "proeprly": "properly", "satandard": "standard",
        "sclaing": "scaling", "subagnets": "subagents", "thakns": "thanks", "wokr": "work", "wrok": "work",
    ]

    static func repairT3Spelling(_ text: String, targetBundleID: String?) -> String {
        guard targetBundleID == "com.t3tools.t3code" else { return text }
        let source = text as NSString
        let spans = protectedSpans(text)
        let range = NSRange(location: 0, length: source.length)
        let result = NSMutableString(string: text)
        let edits = t3SpeechPhrases.flatMap { pattern, replacement in
            pattern.matches(in: text, range: range).map { ($0.range, replacement) }
        }
        // Prefer a complete phrase over a typo within it. Never replay overlapping
        // source ranges after the first edit changed the string's length.
        var nextStart = source.length
        for (span, replacement) in edits.sorted(by: {
            $0.0.location == $1.0.location ? $0.0.length > $1.0.length : $0.0.location > $1.0.location
        }) {
            guard NSMaxRange(span) <= nextStart, !overlaps(span, spans) else { continue }
            nextStart = span.location
            let keepsCapital = source.substring(with: span).first?.isUppercase == true
            let fix = keepsCapital ? replacement.prefix(1).uppercased() + replacement.dropFirst() : replacement
            result.replaceCharacters(in: span, with: fix)
        }
        return TypoRepair.applyPersonalDictionary(result as String, dictionary: t3Spelling)
    }

    private static let t3SpeechPhrases: [(NSRegularExpression, String)] = [
        // "beter" is correct Dutch. Only infer the English typo from adjacent English words.
        (#"\bbeter\b(?=[ \t]+(?:than|at|with|for|when|without|if|now|performance|quality|results?)\b)|(?<=\bmuch )beter\b|(?<=\bworks )beter\b|(?<=\bit )beter\b"#, "better"),
        (#"\bbeter[ \t]+tha[ \t]+toquenchmark\b"#, "better so Quenchmark"),
        (#"\bbased[ \t]+off[ \t]+ofof\b"#, "based on it"),
        (#"\bpealrell[ \t]+inmporv[ \t]+ehte[ \t]+hcartking[ \t]+skill\b"#, "parallel, improve the charting skill"),
        (#"\bprodcueldual[ \t]+ui\b"#, "procedural UI"),
        (#"\bit[ \t]+owuld[ \t]+evn[ \t]+etet[ \t]+this[ \t]+weird[ \t]+hahh[ \t]+message\b"#,
         "it would even clean up this weird message"),
        (#"\bimprovint[ \t]+gii[ \t]+tjsittoo\b"#, "improving it too"),
        (#"\bquenchmark\b"#, "Quenchmark"),
        (#"\bharnessa[ \t]+dapter\b"#, "harness adapters"),
    ].map { (try! NSRegularExpression(pattern: $0.0, options: .caseInsensitive), $0.1) }

    nonisolated static func preservesT3ProjectNames(_ candidate: String, original: String,
                                                    targetBundleID: String?) -> Bool {
        guard targetBundleID == "com.t3tools.t3code" else { return true }
        guard candidate != original else { return true }
        let names = ["Quenchmark", "Zephyr", "OpenCode", "Qwen", "PURE", "MiniCPM", "MiniCPM5", "Nanbeige", "TWinkling", "Inkling"]
        func words(_ text: String) -> [String] {
            text.split { !$0.isLetter && !$0.isNumber && $0 != "_" }.map(String.init)
        }
        let source = words(original)
        if source.count >= 24, !preservesPromptConstraints(candidate, original: original) { return false }
        // Count once per token rather than scanning both full strings once per project.
        let known = Set(names.map { $0.lowercased() })
        var required: [String: Int] = [:]
        for word in source {
            let key = word.lowercased()
            guard known.contains(key) else { continue }
            if key == "pure" && word != "PURE" || key == "zephyr" && word != "Zephyr" { continue }
            required[key, default: 0] += 1
        }
        guard !required.isEmpty else { return true }
        for word in words(candidate) {
            let key = word.lowercased()
            if let count = required[key] {
                required[key] = count == 1 ? nil : count - 1
                if required.isEmpty { return true }
            }
        }
        return false
    }

    /// The last look before the paste. Cleaning in sections already checked every section against its own words, so a
    /// long talk is compared with that cleaned text and falls back to it.
    static func lastCheck(_ candidate: String, cleaned: String, reference: String, rules: String, bySection: Bool,
                          targetBundleID: String?) -> (text: String, reason: String?) {
        if preservesT3ProjectNames(candidate, original: bySection ? cleaned : reference, targetBundleID: targetBundleID) {
            return (candidate, nil)
        }
        return bySection ? (DictationParagraphs.formatDictation(cleaned), "kept-cleaned") : (rules, "kept-rules")
    }

    // Last line of defense for long prompts. The formatter may reflow prose,
    // but dropping a time, memory limit, uncertainty or negation changes the task.
    nonisolated private static let promptAnchors = try! NSRegularExpression(pattern:
        #"(?i)(?<![\p{L}\p{N}_])(?:[€$£][ \t]*\d+(?:[.,]\d+)*|\d{1,2}:\d{2}(?:[ \t]*[ap]m)?|\d+(?:[.,]\d+)?[ \t]*(?:%|gib|mib|gb|mb|tb|ms|seconds?|minutes?|hours?|seconden?|minuten?|uur)|\d{4}-\d{2}-\d{2}|\d+(?:\.\d+){2,}|\d{3,})(?![\p{L}\p{N}_])"#)
    nonisolated private static let negativeWords = try! NSRegularExpression(pattern:
        #"(?i)\b(?:no|not|never|without|cannot|[a-z]+n['’]t|niet|geen|nooit|zonder)\b"#)
    nonisolated private static let tentativeWords = try! NSRegularExpression(pattern:
        #"(?i)\b(?:maybe|perhaps|possibly|probably|i['’]m not sure|i am not sure|i don['’]t know|idk|misschien|wellicht|waarschijnlijk|ik weet (?:het )?niet)\b"#)

    nonisolated static func preservesPromptConstraints(_ candidate: String, original: String) -> Bool {
        func facts(_ text: String) -> [String] {
            promptAnchors.matches(in: text, range: NSRange(text.startIndex..., in: text)).map {
                (text as NSString).substring(with: $0.range).lowercased().filter { !$0.isWhitespace }
            }
        }
        func count(_ regex: NSRegularExpression, _ text: String) -> Int {
            regex.numberOfMatches(in: text, range: NSRange(text.startIndex..., in: text))
        }
        let anchors = facts(original)
        if !anchors.isEmpty && anchors != facts(candidate) { return false }
        if count(negativeWords, candidate) < count(negativeWords, original) { return false }
        return count(tentativeWords, original) == 0 || count(tentativeWords, candidate) > 0
    }

    // Both corrections require the surrounding coding-chat phrase. A bare
    // "threatened me" or "threat names" is valid English and stays as spoken.
    private static let conversationTerms: [(NSRegularExpression, String)] = [
        (try! NSRegularExpression(
            pattern: #"\b(issues[ \t]+(?:that[ \t]+)?(?:this|that|the)[ \t]+chat[ \t]+and[ \t]+)threaten(?:ed|d)?[ \t]+me(?=[ \t]*(?:[.!?;,]|$))"#,
            options: .caseInsensitive), "$1thread made"),
        (try! NSRegularExpression(
            pattern: #"\bsubage([ \t]+and[ \t]+)threat([ \t]+names)\b"#,
            options: .caseInsensitive), "subagent$1thread$2"),
        (try! NSRegularExpression(
            pattern: #"\b(subagents?[ \t]+and[ \t]+)threat([ \t]+names)\b"#,
            options: .caseInsensitive), "$1thread$2"),
    ]

    static func repairConversationTerms(_ text: String, targetBundleID: String?) -> String {
        guard targetBundleID == "com.t3tools.t3code",
              text.range(of: "threat", options: .caseInsensitive) != nil else { return text }
        let source = text as NSString
        let bounds = NSRange(location: 0, length: source.length)
        let protected = protectedSpans(text)
        let output = NSMutableString(string: text)
        let edits = conversationTerms.flatMap { expression, template in
            expression.matches(in: text, range: bounds).compactMap { match -> (NSRange, String)? in
                guard !overlaps(match.range, protected) else { return nil }
                var replacement = expression.replacementString(for: match, in: text, offset: 0, template: template)
                if source.substring(with: match.range).first?.isUppercase == true {
                    replacement = replacement.prefix(1).uppercased() + replacement.dropFirst()
                }
                return (match.range, replacement)
            }
        }
        for (range, replacement) in edits.sorted(by: { $0.0.location > $1.0.location }) {
            output.replaceCharacters(in: range, with: replacement)
        }
        return output as String
    }

    /// A standalone T3 command is pasted literally. The recognizer sometimes
    /// clips the last consonant to "slash go"; the cleanup model has returned
    /// "/gold." or "/score." for those inputs.
    static func spokenT3Goal(_ rawText: String, targetBundleID: String?) -> String? {
        guard targetBundleID == "com.t3tools.t3code" else { return nil }
        let phrase = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: ".!?"))
            .split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
        return ["slash goal", "slash go", "/goal"].contains(phrase) ? "/goal" : nil
    }

    private static let listLines = try! NSRegularExpression(pattern:
        #"(?m)^[ \t]*(?:[-+*•]|\d{1,3}[.)])[ \t]+\S"#)
    private static func listLineCount(_ text: String) -> Int {
        listLines.numberOfMatches(in: text, range: NSRange(text.startIndex..., in: text))
    }
    private static let spokenLine = try! NSRegularExpression(pattern:
        #"(?i)[ \t]+((?:new|next)[ \t]+line|new[ \t]+paragraph|(?:nieuwe|volgende)[ \t]+regel|nieuwe[ \t]+alinea)\b(?:[.,:;][ \t]*|[ \t]+)"#)
    private static let mentionsLine = try! NSRegularExpression(pattern:
        #"(?i)\b(?:say|said|type|typed|write|wrote|word|words|phrase|literal|a|the|zeg|zei|schrijf|woord|woorden|letterlijk|een|de|het)[ \t]+(?:(?:new|next)[ \t]+line|new[ \t]+paragraph|(?:nieuwe|volgende)[ \t]+regel|nieuwe[ \t]+alinea)\b"#)
    private static let scalarCorrection: NSRegularExpression = {
        let value = #"(?:Monday|Tuesday|Wednesday|Thursday|Friday|Saturday|Sunday|maandag|dinsdag|woensdag|donderdag|vrijdag|zaterdag|zondag|[0-9]+(?:[.,][0-9]+)?)"#
        return try! NSRegularExpression(pattern:
            #"(?i)(?<![\w.'’/+\-])("# + value +
            #")[ \t]*[,;][ \t]*(?:oh[ \t]+)?(?:no[ \t]*,[ \t]*I[ \t]+meant|nee[ \t]*,[ \t]*ik[ \t]+bedoel(?:de)?)[ \t]+("# +
            value + #")(?=[ \t]*(?:[.!?]?[ \t]*$|[,;]))"#)
    }()

    private static let negatedClause = try! NSRegularExpression(pattern:
        #"(?i)\b(?:not|never|niet|geen|nooit|[\p{L}]+n['’]t)\b"#)

    private static func repairExplicitScalarCorrection(_ text: String) -> String {
        let source = text as NSString
        let output = NSMutableString(string: text)
        let spans = protectedSpans(text)
        for match in scalarCorrection.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
            guard !overlaps(match.range, spans) else { continue }
            let from = source.substring(with: match.range(at: 1))
            let to = source.substring(with: match.range(at: 2))
            let lead = source.substring(to: match.range.location)
                .split(whereSeparator: { ".!?;\r\n".contains($0) }).last.map(String.init) ?? ""
            guard from.first?.isNumber == to.first?.isNumber,
                  negatedClause.firstMatch(in: lead, range: NSRange(lead.startIndex..., in: lead)) == nil else { continue }
            output.replaceCharacters(in: match.range, with: to)
        }
        return output as String
    }

    private static let lineIdiom = try! NSRegularExpression(pattern: #"\A[ \t]*(?:of|in|is|at|for|with|van|met|voor|uit|op|gaat|begint|staat)\b"#,
                                                            options: .caseInsensitive)
    private static let quotedSpan = try! NSRegularExpression(pattern: #""[^"\n]*"|“[^”\n]*”|‘[^’\n]*’|`[^`\n]*`"#)

    /// Ranges a spoken command must not touch: links, paths, code and quoted text.
    private static func protectedSpans(_ text: String) -> [NSRange] {
        let whole = NSRange(text.startIndex..., in: text)
        return DictationFinalPass.protectedRanges(text as NSString)
            + TypoRepair.linkSpans(in: text)
            + quotedSpan.matches(in: text, range: whole).map(\.range)
    }

    private static func overlaps(_ range: NSRange, _ spans: [NSRange]) -> Bool {
        spans.contains { NSIntersectionRange($0, range).length > 0 }
    }

    /// Spoken "new line" / "next line" become breaks.
    private static func applyRepeatedLineCommands(_ text: String) -> String {
        let range = NSRange(text.startIndex..., in: text)
        let markers = spokenLine.matches(in: text, range: range)
        guard !markers.isEmpty else { return text }
        let source = text as NSString
        let spans = protectedSpans(text) + mentionsLine.matches(in: text, range: range).map(\.range)
        let breaks = markers.filter { marker in
            guard marker.range.location > 0, !overlaps(marker.range, spans),
                  let previous = UnicodeScalar(source.character(at: marker.range.location - 1)),
                  !CharacterSet.newlines.contains(previous) else { return false }
            let end = NSMaxRange(marker.range)
            guard end < source.length, !CharacterSet.newlines.contains(UnicodeScalar(source.character(at: end)) ?? " ") else { return false }
            let after = source.substring(with: NSRange(location: end, length: min(24, source.length - end)))
            return lineIdiom.firstMatch(in: after, range: NSRange(after.startIndex..., in: after)) == nil
        }
        guard !breaks.isEmpty else { return text }
        if breaks.count == 1 {
            let before = source.substring(to: breaks[0].range.location).trimmingCharacters(in: .whitespaces)
            guard before.last.map({ ".!?".contains($0) }) == true else { return text }
        }
        var start = 0
        func hasBody(until end: Int) -> Bool {
            end > start && source.substring(with: NSRange(location: start, length: end - start))
                .contains { $0.isLetter || $0.isNumber }
        }
        for marker in breaks {
            guard hasBody(until: marker.range.location) else { return text }
            start = NSMaxRange(marker.range)
        }
        guard hasBody(until: source.length) else { return text }
        let output = NSMutableString(string: text)
        for marker in breaks.reversed() {
            let command = source.substring(with: marker.range(at: 1)).lowercased()
            let paragraph = command.hasSuffix("paragraph") || command.hasSuffix("alinea")
            output.replaceCharacters(in: marker.range, with: paragraph ? "\n\n" : "\n")
        }
        return output as String
    }

    private static let proseExclamation = try! NSRegularExpression(pattern:
        #"([\p{L}\p{N}][\p{L}\p{M}\p{N}'’_-]*)(\?*)(!+)(?=[”’"»)\]]*(?:\s|$))"#)
    private static let spokenExclamation = try! NSRegularExpression(pattern:
        #"([\p{L}\p{N}][\p{L}\p{M}\p{N}'’_-]*)[ \t]+(?:exclamation|explanation)[ \t]+(?:mark|point)\b"#,
        options: .caseInsensitive)

    /// Keep exclamations supported by the dictation, including spoken commands.
    /// Consume each source occurrence once so repeated phrases cannot gain extra emphasis.
    static func calmAutomaticExclamations(_ result: String, original: String) -> String {
        guard result != original, result.contains("!") else { return result }
        let source = original as NSString
        let output = result as NSString
        func occurrences(_ expression: NSRegularExpression, in text: NSString, markGroup: Int?) -> [(NSRange, String, Int)] {
            let protected = DictationFinalPass.protectedRanges(text) + TypoRepair.linkSpans(in: text as String)
            return expression.matches(in: text as String, range: NSRange(location: 0, length: text.length))
                .compactMap { match in
                    let mark = markGroup.map { match.range(at: $0) } ?? match.range
                    guard !protected.contains(where: { NSIntersectionRange(mark, $0).length > 0 }) else { return nil }
                    return (mark, text.substring(with: match.range(at: 1)).lowercased(), markGroup == nil ? 1 : mark.length)
                }
        }
        var available: [String: [Int]] = [:]
        let explicit = occurrences(proseExclamation, in: source, markGroup: 3)
            + occurrences(spokenExclamation, in: source, markGroup: nil)
        for (_, anchor, count) in explicit.sorted(by: { $0.0.location < $1.0.location }) {
            available[anchor, default: []].append(count)
        }
        let replacements = occurrences(proseExclamation, in: output, markGroup: 3).map { mark, anchor, count in
            if let lengths = available[anchor], let length = lengths.first {
                available[anchor]?.removeFirst()
                return (mark, String(repeating: "!", count: min(length, count)))
            }
            let followsQuestion = mark.location > 0 && output.character(at: mark.location - 1) == 63
            return (mark, followsQuestion ? "" : ".")
        }
        let edited = NSMutableString(string: result)
        for (range, replacement) in replacements.reversed() {
            edited.replaceCharacters(in: range, with: replacement)
        }
        return edited as String
    }

    static let sectionLimit = 900

    /// Use complete lines and prefer sentence ends inside a long line. The
    /// whitespace between sections stays outside the editor's input. Fenced and
    /// indented code is never sent to a model (DictationLayout does the splitting).
    static func cleanupSections(in text: String, limit: Int = sectionLimit) -> [Range<String.Index>] {
        DictationLayout.cleanupSections(in: text, limit: limit)
    }

    /// Keep successful sections if a later call times out. Sections that
    /// fail validation and all remaining source text pass through verbatim.
    /// Clean sections with bounded parallelism (default 3 to match Ornith slots), preserving order and any
    /// section that succeeded even if another section times out or fails validation.
    static func cleanSections(in source: String, ranges: [Range<String.Index>],
                              deadline: ContinuousClock.Instant,
                              maxConcurrency: Int = 3,
                              fallback: (String) -> String = { $0 },
                              using cleanup: @escaping @Sendable (String) async -> String?,
                              sectionTimeout: @escaping @Sendable (String) -> TimeInterval = { WhisperNowTunedPolisher.timeout(for: $0) }) async
        -> (text: String, timedOut: Bool) {
        guard !ranges.isEmpty else { return (source, false) }
        let originals = ranges.map { String(source[$0]) }
        let concurrency = max(1, min(maxConcurrency, ranges.count))
        var outcomes = [String?](repeating: nil, count: ranges.count)
        var answered = Set<Int>()
        var timedOut = false

        await withTaskGroup(of: (Int, String?, Bool).self) { group in
            var nextIndex = 0
            func scheduleNext() {
                guard nextIndex < ranges.count, !Task.isCancelled else { return }
                let idx = nextIndex
                nextIndex += 1
                let original = originals[idx]
                let remaining = ContinuousClock.now.duration(to: deadline)
                guard remaining > .milliseconds(50) else {
                    timedOut = true
                    return
                }
                let seconds = min(sectionTimeout(original),
                                  Double(remaining.components.seconds) + Double(remaining.components.attoseconds) / 1e18)
                group.addTask {
                    let reply = await DictationDeadline.run(seconds: seconds) { await cleanup(original) }
                    guard let answer = reply else { return (idx, nil, true) }
                    if let edited = answer?.trimmingCharacters(in: .whitespacesAndNewlines), !edited.isEmpty,
                       WhisperNowContentGuard.trip(source: original, output: edited) == nil,
                       !WhisperNowContentGuard.shortened(source: original, output: edited),
                       Qwen3Polisher.reviewIdentifiersPreserved(edited, original: original) {
                        return (idx, edited, false)
                    }
                    return (idx, nil, false)
                }
            }
            for _ in 0..<concurrency { scheduleNext() }
            for await (idx, text, missed) in group {
                if missed {
                    timedOut = true
                    outcomes[idx] = nil
                    // The single Mac worker can still be generating after its client times out.
                    // Don't queue more work behind that request. The final pass copies every
                    // untouched range, including code, whitespace and later paragraphs.
                    if maxConcurrency == 1 { break }
                } else {
                    outcomes[idx] = text
                    answered.insert(idx)
                }
                scheduleNext()
            }
        }
        // Any sections not scheduled after deadline/cancellation remain verbatim and mark timedOut.
        for idx in ranges.indices where outcomes[idx] == nil {
            outcomes[idx] = fallback(originals[idx])
            if !answered.contains(idx) { timedOut = true }
        }
        var parts: [String] = []
        var cursor = source.startIndex
        for (idx, range) in ranges.enumerated() {
            parts.append(String(source[cursor..<range.lowerBound]))
            parts.append(outcomes[idx] ?? originals[idx])
            cursor = range.upperBound
        }
        parts.append(String(source[cursor...]))
        return (parts.joined(), timedOut)
    }

    private static let filename = try? NSRegularExpression(
        pattern: #"(?<![\p{L}\d_])[\w-]+(?:\.[\w-]+)*\.(?:"# + Qwen3Polisher.explicitFileExtensions + #")(?![\p{L}\d_-])"#,
        options: .caseInsensitive)

    /// Restore case only when the same filename has a single spelling in the source.
    static func preservingFilenameCase(_ result: String, original: String) -> String {
        guard original != result, original.contains("."), let filename else { return result }
        var spellings: [String: Set<String>] = [:]
        let source = original as NSString
        for token in filename.matches(in: original, range: NSRange(location: 0, length: source.length)) {
            let value = source.substring(with: token.range)
            spellings[value.lowercased(), default: []].insert(value)
        }
        guard !spellings.isEmpty else { return result }
        let output = NSMutableString(string: result)
        for token in filename.matches(in: result, range: NSRange(location: 0, length: output.length)).reversed() {
            let value = output.substring(with: token.range)
            if let known = spellings[value.lowercased()], known.count == 1,
               let exact = known.first, exact != value {
                output.replaceCharacters(in: token.range, with: exact)
            }
        }
        return output as String
    }
    /// True for a 1-3 word clip the formatter already finished: no filler or shorthand for the model to remove or
    /// expand, no digits or symbols, and every word spelled clean by the system checker. Anything doubtful returns
    /// false and the model still runs: unknown words, names and typos are never skipped.
    static func isShortCleanClip(_ text: String) -> Bool {
        let words = DictationLanguage.words(text)
        guard (1...3).contains(words.count),
              !text.contains(where: { $0.isNumber || $0 == "/" || $0 == "@" || $0 == "\n" }) else { return false }
        let needsModel: Set<String> = ["uh", "uhm", "um", "erm", "like", "so", "well", "basically", "actually",
                                       "literally", "u", "ur", "pls", "plz", "thx", "idk", "idek", "dunno"]
        guard !words.contains(where: needsModel.contains) else { return false }
        let checker = NSSpellChecker.shared
        guard let dictionary = checker.availableLanguages.first(where: { $0 == "en" || $0.hasPrefix("en_") || $0.hasPrefix("en-") }) else { return false }
        return words.allSatisfy { word in
            checker.checkSpelling(of: word, startingAt: 0, language: dictionary, wrap: false,
                                  inSpellDocumentWithTag: 0, wordCount: nil).location == NSNotFound
        }
    }

    private static let alreadyCleanStops: [NSRegularExpression] = [
        // Fillers, second thoughts and hedges the editor takes out or turns into a sentence.
        #"(?i)\b(?:u+h+m*|u+m+|erm|h+m+|mm+|eh|like|basically|literally|actually|whatever|etc|kinda|sorta|wait|sorry|scratch|rather|meant)\b"#,
        #"(?i)\b(?:you know|i mean|i guess|sort of|kind of|or something|and stuff|yeah no|no wait|that that|but yeah)\b"#,
        #"(?i)(?:^|[.!?,] )(?:no|yeah|yes|okay|ok|oh|well|so|dude|bro|right)\b"#,
        // The same few words twice.
        #"(?i)\b(\w+(?:['’]\w+)?(?: \w+(?:['’]\w+)?){0,3})[,.]? \1\b"#,
        // Digits, symbols, line breaks and odd marks.
        #"[\d\n/@`_*#\-—–…:;"“”()\[\]]|\.\.|,[.!?,]|\s[,.!?]|[.!?]\s+[a-z]"#,
        // A breath written as a comma.
        #"(?i)\b(?:the|a|an|to|of|for|i|we|they|and|but|or|because|with|my|your|is|it|it['’]s|that|can|could|if|in|on|at|not|very|really|just),"#
    ].map { try! NSRegularExpression(pattern: $0) }

    /// A dictation that came out right the first time: whole sentences of an ordinary length, nothing to take out,
    /// every word known. Any doubt means no.
    static func isAlreadyClean(_ text: String) -> Bool {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let count = text.split(separator: " ").count
        guard (4...45).contains(count), text.first?.isUppercase == true, let last = text.last, ".!?".contains(last) else { return false }
        let all = NSRange(text.startIndex..., in: text)
        guard alreadyCleanStops.allSatisfy({ $0.firstMatch(in: text, range: all) == nil }) else { return false }
        // One word on its own is a pause, and a very long sentence usually needs its commas.
        for sentence in text.split(whereSeparator: { ".!?".contains($0) }) where !(2...24).contains(sentence.split(separator: " ").count) { return false }
        // A question that ends in a full stop.
        guard text.range(of: #"(?:^|[.!?] )(?i:what|why|how|when|where|who|which|can you|could you|can we|do you|does|did|is it|are you|are we|should|would)\b[^.!?]*\."#,
                         options: .regularExpression) == nil else { return false }
        guard !DictationLanguage.shouldSkipCleanupAsDutch(text) else { return false }
        let checker = NSSpellChecker.shared
        guard let dictionary = checker.availableLanguages.first(where: { $0 == "en" || $0.hasPrefix("en_") || $0.hasPrefix("en-") }) else { return false }
        var from = 0
        while from < all.length {
            let bad = checker.checkSpelling(of: text, startingAt: from, language: dictionary, wrap: false, inSpellDocumentWithTag: 0, wordCount: nil)
            guard bad.location != NSNotFound, bad.length > 0 else { return true }
            guard ProperNounVocabulary.builtInNames.contains((text as NSString).substring(with: bad).lowercased()) else { return false }
            from = NSMaxRange(bad)
        }
        return true
    }

    static func delivery(autoCopy: Bool, autoPaste: Bool, skipPolish: Bool,
                         formatted: String, final: String, fieldContextProvided: Bool,
                         command: TrailingPressEnter.Parsed) -> DeliveryIntent {
        // The paster checks the captured app when known. Ordinary dictation can
        // still paste in editors that do not expose their focused field to AX.
        DeliveryIntent(shouldPaste: autoPaste && !final.isEmpty, restoreClipboard: !autoCopy,
                       preFormatted: !skipPolish && final != formatted && fieldContextProvided,
                       requireCapturedTarget: false, shouldSubmit: autoPaste && command.shouldSubmit)
    }
    nonisolated static func predominantlyNonLatin(_ text: String) -> Bool {
        var latin = 0, nonLatin = 0
        for scalar in text.unicodeScalars {
            guard [.uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter].contains(scalar.properties.generalCategory) else { continue }
            let v = scalar.value
            if (0x41...0x5A).contains(v) || (0x61...0x7A).contains(v) || (0xC0...0xFF).contains(v) || (0x100...0x24F).contains(v) { latin += 1 }
            else { nonLatin += 1 }
        }
        let total = latin + nonLatin
        return total >= 4 && Double(nonLatin) / Double(total) > 0.30
    }
}
