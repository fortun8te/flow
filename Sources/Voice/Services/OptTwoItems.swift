import Foundation
import os

enum OptTwoItems {
    struct Item: Equatable, Sendable {
        var ask: String
        var images: [Int]
    }

    // MARK: Extract

    /// The items in an editor reply, or nil when it is not the JSON list.
    static func parse(_ reply: String) -> [Item]? {
        guard let open = reply.firstIndex(of: "{"), let close = reply.lastIndex(of: "}"), open < close,
              let data = String(reply[open...close]).data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = object["items"] as? [Any] else { return nil }
        var items: [Item] = []
        for row in rows {
            guard let row = row as? [String: Any] else { continue }
            let ask = ((row["ask"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            var images: [Int] = []
            for value in (row["images"] as? [Any]) ?? [] {
                if let n = value as? Int { images.append(n) }
                else if let s = value as? String, let n = Int(s.filter(\.isNumber)) { images.append(n) }
            }
            if !ask.isEmpty || !images.isEmpty { items.append(Item(ask: ask, images: images)) }
        }
        return items.isEmpty ? nil : items
    }

    // MARK: Write

    private static let marker = try! NSRegularExpression(pattern: #"\s*\[Image (\d+)\]"#)

    /// One paragraph per item; each screenshot once, after the request it belongs to. Markers the model left inside
    /// an ask count as that item's screenshots. A screenshot no item claimed stays out, and the check asks for it.
    static func render(_ items: [Item], originals: [String]) -> String {
        var used = Set<Int>()
        var paragraphs: [String] = []
        for item in items {
            let ns = item.ask as NSString
            var inline: [Int] = []
            for m in marker.matches(in: item.ask, range: NSRange(location: 0, length: ns.length)) {
                if let n = Int(ns.substring(with: m.range(at: 1))) { inline.append(n) }
            }
            var text = marker.stringByReplacingMatches(in: item.ask, range: NSRange(location: 0, length: ns.length), withTemplate: "")
            text = PolishIntent.outsideLiterals(text) { prose in
                PromptRefinement.tidyDashes(prose, source: "")
                    .replacingOccurrences(of: #"[ \t]{2,}"#, with: " ", options: .regularExpression)
            }.trimmingCharacters(in: .whitespacesAndNewlines)
            var refs: [String] = []
            for n in inline + item.images where n >= 1 && n <= originals.count && !used.contains(n) {
                used.insert(n)
                refs.append(originals[n - 1])
            }
            let paragraph = ([text] + refs).filter { !$0.isEmpty }.joined(separator: " ")
            if !paragraph.isEmpty { paragraphs.append(paragraph) }
        }
        return paragraphs.joined(separator: "\n\n")
    }

    // MARK: Check

    private static let hedgeInSource = try! NSRegularExpression(pattern:
        #"(?i)\b(?:maybe|probably|prob|might|possibly|perhaps|not sure|unsure|or whatever|or something|or just|idk|i don'?t know|uh sure|if (?:you|u) (?:think|want)|up to you|either)\b"#)
    private static let hedgeInBrief = try! NSRegularExpression(pattern:
        #"(?i)\b(?:maybe|probably|might|possibly|perhaps|not sure|unsure|or whatever|or just|if you think|if (?:that|it) (?:works|helps|makes sense|is easier)|up to you|your call|either|is fine too|also fine|optional|whatever works|i don'?t know|your judg(?:e)?ment)\b"#)
    private static let strongHedges = ["maybe", "probably", "might", "possibly", "perhaps"]
    private static let negation = try! NSRegularExpression(pattern:
        #"(?i)\b(?:not|never|without|nothing|don'?t|doesn'?t|didn'?t|can'?t|cannot|won'?t|isn'?t|aren'?t|shouldn'?t|wouldn'?t|no)\b"#)
    /// Requirements an editor tends to add on its own.
    private static let inventedTerms = ["test", "benchmark", "documentation", "docs", "accessibility", "deadline",
                                        "acceptance criteria", "regression", "security", "mobile", "notification",
                                        "analytics", "dark mode", "unit test", "stakeholder", "edge case"]
    private static let meta = try! NSRegularExpression(pattern: #"(?i)^\s*(?:here(?:'s| is)|the user\b|sure[,!]|okay[,!]|certainly)"#)
    private static let number = try! NSRegularExpression(pattern: #"(?<![\w.])\d+(?:[.,:]\d+)*(?![\w])"#)
    private static let filler = try! NSRegularExpression(pattern: #"(?i)\b(?:idk|idek|ikd|dunno|i don'?t know)\b"#)

    private static func count(_ regex: NSRegularExpression, _ text: String) -> Int {
        regex.numberOfMatches(in: text, range: NSRange(location: 0, length: (text as NSString).length))
    }

    private static func numbers(_ text: String) -> [String] {
        let ns = text as NSString
        return number.matches(in: text, range: NSRange(location: 0, length: ns.length)).flatMap { m -> [String] in
            // "1,8,2,3" is four numbers; "3.8" and "10:30" stay one.
            let token = ns.substring(with: m.range)
            return token.contains(",") ? token.split(separator: ",").map(String.init) : [token]
        }
    }

    /// What the brief lost or added, in words the repair call can act on. Empty: it passes.
    static func problems(_ brief: String, masked: String, originals: [String]) -> [String] {
        var out: [String] = []
        let bare = brief.replacingOccurrences(of: #"!\[[^\]\n]*\]\([^)\n]+\)|\[(?:Image|Screenshot)[^\]\n]*\]"#,
                                              with: " ", options: [.regularExpression, .caseInsensitive])
        let source = marker.stringByReplacingMatches(in: masked, range: NSRange(location: 0, length: (masked as NSString).length), withTemplate: " ")
        if count(meta, brief) > 0 { out.append("Start with my first request; no preface.") }
        for (i, original) in originals.enumerated() where brief.components(separatedBy: original).count - 1 != 1 {
            out.append("Put [Image \(i + 1)] in the images of exactly one item, the request it belongs to.")
        }
        var have = numbers(bare)
        var missing: [String] = []
        for n in numbers(source) {
            if let at = have.firstIndex(of: n) { have.remove(at: at) } else { missing.append(n) }
        }
        if !have.isEmpty { out.append("Remove numbers that were not in the original.") }
        if !PolishIntent.promptLiteralsMatch(source, bare) { out.append("Keep the exact paths, links, code and flags in their original order.") }
        // Vetted items bypass the later paragraph checks.
        if !PolishIntent.promptScopeKept(source, bare) {
            out.append("Keep the same actions, targets and conditions. Preserve what each negation or approval applies to.")
        }
        if !missing.isEmpty { out.append("Keep the numbers " + missing.joined(separator: ", ") + " exactly as I typed them.") }
        if !PolishIntent.numberListsInOrder(original: source, candidate: bare) {
            out.append("Keep each list of numbers in my order.")
        }
        let lostLiterals = PolishIntent.literalTokens(source).filter { !bare.contains($0) }
        if !lostLiterals.isEmpty { out.append("Copy exactly: " + lostLiterals.prefix(6).joined(separator: ", ") + ".") }
        let plain = filler.stringByReplacingMatches(in: source, range: NSRange(location: 0, length: (source as NSString).length), withTemplate: " ")
        if count(negation, bare) < count(negation, plain) {
            out.append("Keep every not, never, don't, no and without from my message.")
        }
        let lowSource = source.lowercased(), lowBrief = bare.lowercased()
        for word in strongHedges where lowSource.range(of: "\\b\(word)\\b", options: .regularExpression) != nil
            && lowBrief.range(of: "\\b\(word)\\b", options: .regularExpression) == nil {
            out.append("Keep \"\(word)\" where I said it.")
        }
        if count(hedgeInSource, source) > 0, count(hedgeInBrief, bare) == 0 {
            out.append("Keep my uncertainty where I was unsure or left the choice open.")
        }
        let added = inventedTerms.filter {
            lowBrief.range(of: "\\b\($0)", options: .regularExpression) != nil && lowSource.range(of: "\\b\($0)", options: .regularExpression) == nil
        }
        if !added.isEmpty { out.append("Remove what I did not ask for: " + added.joined(separator: ", ") + ".") }
        let sourceWords = Sanitizer.wordTokens(plain).count, briefWords = Sanitizer.wordTokens(bare).count
        if sourceWords >= 12, briefWords * 10 < sourceWords * 3 { out.append("Keep every request; you left some out.") }
        return out
    }

    // MARK: Run

    static func refine(_ text: String, deadline: ContinuousClock.Instant) async -> String? {
        let masked = PromptRefinement.maskAttachments(text)
        guard let first = await Qwen4Local.run(.opt2, masked.text, deadline: deadline) else {
            Telemetry.log("opt2.items", properties: ["result": "no-answer"])
            return nil
        }
        var brief = parse(first).map { render($0, originals: masked.originals) }
        var issues = brief.map { problems($0, masked: masked.text, originals: masked.originals) } ?? ["Answer with the JSON list only."]
        var repaired = false
        if !issues.isEmpty, PromptRefinement.remaining(deadline) > 2, !Task.isCancelled {
            repaired = true
            let payload = "Requirements: Your last list had problems. " + issues.joined(separator: " ")
                + " Return the complete JSON for the whole message again.\n" + masked.text
            if let second = await Qwen4Local.run(.opt2, payload, deadline: deadline),
               let items = parse(second) {
                brief = render(items, originals: masked.originals)
                issues = problems(brief!, masked: masked.text, originals: masked.originals)
            }
        }
        Telemetry.log("opt2.items", properties: ["result": issues.isEmpty ? "ok" : "failed", "repaired": repaired,
                                                 "problems": issues.count])
        guard issues.isEmpty, let brief, brief != text else { return nil }
        vet(brief, source: text)
        return brief
    }

    // MARK: Vetted briefs

    /// Briefs that passed this check.
    private struct Vetted: Equatable, Sendable {
        let source: String
        let edit: String
        let literals: [String]

        init(source: String, edit: String) {
            self.source = source
            self.edit = OptTwoItems.normalized(edit)
            // Paragraph flattening is safe only outside literal spans.
            self.literals = PolishIntent.literalTokens(edit)
        }
    }
    private static let vetted = OSAllocatedUnfairLock(initialState: [Vetted]())

    static func vet(_ brief: String, source: String) {
        let key = Vetted(source: source, edit: brief)
        vetted.withLock { list in
            list.removeAll { $0 == key }
            list.append(key)
            if list.count > 8 { list.removeFirst(list.count - 8) }
        }
    }

    static func isVetted(_ text: String, source: String) -> Bool {
        let key = Vetted(source: source, edit: text)
        return vetted.withLock { $0.contains(key) }
    }

    private static func normalized(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
