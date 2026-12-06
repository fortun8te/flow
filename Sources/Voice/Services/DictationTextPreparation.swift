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
        let result = WisprImportService.applyReplacements(to: AmericanSpelling.apply(DictationSoundAlikes.apply(DictationFinalPass.apply(nonempty))))
        return preservingFilenameCase(result, original: formatted)
    }

    /// Last word pass for live dictation. T2/T4 receive raw ASR, so their fallback can
    /// still contain literal line commands or an explicitly replaced date/number.
    static func finishAutomaticDictation(_ candidate: String, original: String,
                                         formatter: TextFormatter, cleanupEnabled: Bool, isCode: Bool,
                                         targetBundleID: String? = nil) -> String {
        var text = DictationFinalPass.apply(candidate, contextualHesitations: !isCode && formatter.config.removeFillers)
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
        // A model's bullets for plain prose go, whatever else the dictation contains (27 Nov 2026).
        text = DictationParagraphs.flattenHallucinatedBullets(candidate: text, original: original)
        // Quotes, links and paths are protected per spoken command, not by skipping the whole dictation:
        // "Check https://x.com/a. First, fix X. Second, fix Y." still becomes a list (28 Nov 2026).
        if formatter.config.interpretVoiceCommands {
            text = repairExplicitScalarCorrection(text)
            text = applyRepeatedLineCommands(text)
        }
        if formatter.config.detectLists {
            text = formatter.detectAndFormatLists(text, explicitMarkersOnly: true)
        }
        return repairT3Terms(text, targetBundleID: targetBundleID)
    }

    static func repairT3Terms(_ text: String, targetBundleID: String?) -> String {
        repairConversationTerms(repairT3Spelling(text, targetBundleID: targetBundleID),
                                targetBundleID: targetBundleID)
    }

    private static let t3Spelling: [String: String] = [
        "ahdn": "and", "andsd": "and", "beter": "better", "betteer": "better", "benchmrak": "benchmark",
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
        for (span, replacement) in edits.sorted(by: { $0.0.location > $1.0.location }) {
            guard !overlaps(span, spans) else { continue }
            let keepsCapital = source.substring(with: span).first?.isUppercase == true
            let fix = keepsCapital ? replacement.prefix(1).uppercased() + replacement.dropFirst() : replacement
            result.replaceCharacters(in: span, with: fix)
        }
        return TypoRepair.applyPersonalDictionary(result as String, dictionary: t3Spelling)
    }

    private static let t3SpeechPhrases: [(NSRegularExpression, String)] = [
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
        let names = ["Quenchmark", "Zephyr", "OpenCode", "Qwen", "PURE"]
        func words(_ text: String) -> [String] {
            text.split { !$0.isLetter && !$0.isNumber && $0 != "_" }.map(String.init)
        }
        let source = words(original), result = words(candidate)
        return names.allSatisfy { name in
            // Common English words identify the apps only with their project capitalization.
            let count = source.filter { word in
                name == "PURE" || name == "Zephyr" ? word == name : word.caseInsensitiveCompare(name) == .orderedSame
            }.count
            return count <= result.filter { $0.caseInsensitiveCompare(name) == .orderedSame }.count
        }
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
        #"(?i)[ \t]+(?:(?:new|next)[ \t]+line)\b(?:[.,:;][ \t]*|[ \t]+)"#)
    private static let mentionsLine = try! NSRegularExpression(pattern:
        #"(?i)\b(?:say|said|type|typed|write|wrote|word|words|phrase|literal|a|the)[ \t]+(?:new|next)[ \t]+line\b"#)
    private static let scalarCorrection: NSRegularExpression = {
        let value = #"(?:Monday|Tuesday|Wednesday|Thursday|Friday|Saturday|Sunday|[0-9]+(?:[.,][0-9]+)?)"#
        return try! NSRegularExpression(pattern:
            #"(?i)(?<![\w.'’/+\-])("# + value +
            #")[ \t]*[,;][ \t]*(?:oh[ \t]+)?no[ \t]*,[ \t]*I[ \t]+meant[ \t]+("# +
            value + #")(?=[ \t]*(?:[.!?]?[ \t]*$|[,;]))"#)
    }()

    private static let negatedClause = try! NSRegularExpression(pattern:
        #"(?i)\b(?:not|never|[\p{L}]+n['’]t)\b"#)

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

    /// "new line" used as an idiom ("a new line of code", "the next line is") is text, not a break.
    private static let lineIdiom = try! NSRegularExpression(pattern: #"\A[ \t]*(?:of|in|is|at|for|with)\b"#,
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

    /// Spoken "new line" / "next line" become breaks. One spoken break counts only after a finished sentence
    /// ("Check the light. New line. Test the mic."); two or more need a body before each. Mentions, idioms and
    /// commands inside links, code or quotes stay text (28 Nov 2026: a single break was ignored).
    private static func applyRepeatedLineCommands(_ text: String) -> String {
        guard !text.contains(where: \.isNewline) else { return text }
        let range = NSRange(text.startIndex..., in: text)
        guard mentionsLine.firstMatch(in: text, range: range) == nil else { return text }
        let source = text as NSString
        let spans = protectedSpans(text)
        let breaks = spokenLine.matches(in: text, range: range).filter { marker in
            guard !overlaps(marker.range, spans) else { return false }
            let after = source.substring(from: NSMaxRange(marker.range))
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
            output.replaceCharacters(in: marker.range, with: "\n")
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
                              using cleanup: @escaping @Sendable (String) async -> String?,
                              sectionTimeout: @escaping @Sendable (String) -> TimeInterval = { WhisperNowTunedPolisher.timeout(for: $0) }) async
        -> (text: String, timedOut: Bool) {
        guard !ranges.isEmpty else { return (source, false) }
        let originals = ranges.map { String(source[$0]) }
        let concurrency = max(1, min(maxConcurrency, ranges.count))
        var outcomes = [String?](repeating: nil, count: ranges.count)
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
                    outcomes[idx] = original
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
                    return (idx, original, false)
                }
            }
            for _ in 0..<concurrency { scheduleNext() }
            for await (idx, text, missed) in group {
                if missed {
                    timedOut = true
                    outcomes[idx] = originals[idx]
                } else {
                    outcomes[idx] = text ?? originals[idx]
                }
                scheduleNext()
            }
        }
        // Any sections not scheduled after deadline/cancellation remain verbatim and mark timedOut.
        for idx in ranges.indices where outcomes[idx] == nil {
            outcomes[idx] = originals[idx]
            timedOut = true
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
