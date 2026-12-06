// PasteFieldContext.swift
// ============================================================
// What kind of text field a dictation or an Opt+1 result goes into, and how the text is shaped
// for it (27 Nov 2026: "smarter paste, with like analysing the text box").
//
//   single line   AXTextField, AXSearchField, AXComboBox (search boxes, address bars, rename
//                 fields, web <input>). Line breaks become spaces and list markers go: a browser
//                 drops pasted line breaks without a space ("less.Figure out").
//   multi line    AXTextArea (text views, <textarea>, contenteditable composers), and chat or
//                 Electron composers that expose no field. Paragraphs and real lists stay:
//                 one item per line, one marker style, at most one blank line, no double spaces.
//   unknown       Anything else: the text is only tidied (never in code editors).
//
// Chat apps where Enter sends get multi-line text as one pasted block (Cmd+V). No path types a
// Return key for a line break: the typed fallback refuses any text with a line break
// (`PasteReadback.canType`), and Return is sent only for an explicit "press enter" command.
//
// Pure functions; CursorPaster reads the field and calls these.
// ============================================================

import Foundation

enum PasteFieldKind: String, Equatable {
    case singleLine, multiLine, unknown
}

/// What Accessibility said about the focused field. Every value may be missing.
struct PasteFieldTraits: Equatable {
    var role: String?
    var subrole: String?
    var bundleID: String?
    /// The field's current value already holds a line break (then it is not single-line).
    var valueHasLineBreak = false
}

enum PasteFieldContext {
    // MARK: Field kind

    static let singleLineRoles: Set<String> = ["AXTextField", "AXSearchField", "AXComboBox"]
    static let multiLineRoles: Set<String> = ["AXTextArea"]

    /// Composers that take line breaks even when they expose no field (Electron without its web tree).
    static let multiLineComposerBundles: Set<String> = [
        "com.t3tools.t3code", "com.openai.codex", "com.anthropic.claudefordesktop",
        "com.tinyspeck.slackmacgap", "com.hnc.Discord", "com.discord.discord",
        "net.whatsapp.WhatsApp", "com.whatsapp.desktop", "desktop.WhatsApp",
        "com.apple.MobileSMS", "ru.keepcoder.Telegram", "com.telegram.desktop",
        "com.microsoft.teams", "com.microsoft.teams2", "com.facebook.archon",
        "notion.id", "md.obsidian", "com.apple.Notes", "com.apple.TextEdit", "com.apple.mail",
        // Editors whose composer is a web or Electron view (28 Nov 2026: a line break was flattened in Cursor and VS Code).
        "com.microsoft.VSCode", "com.todesktop.230313mzl4w4u92", "com.linear",
    ]

    /// Apps where Enter sends the message. Multi-line text there must arrive as one paste.
    static func enterSends(bundleID: String?) -> Bool {
        guard let id = bundleID else { return false }
        let chats: Set<String> = [
            "com.apple.MobileSMS", "net.whatsapp.WhatsApp", "com.whatsapp.desktop", "desktop.WhatsApp",
            "com.tinyspeck.slackmacgap", "com.hnc.Discord", "com.discord.discord", "ru.keepcoder.Telegram",
            "com.telegram.desktop", "com.t3tools.t3code", "com.openai.codex", "com.anthropic.claudefordesktop",
            "com.microsoft.teams", "com.microsoft.teams2", "com.facebook.archon",
        ]
        if chats.contains(id) { return true }
        let lower = id.lowercased()
        return ["whatsapp", "slack", "discord", "telegram", "signal", "messenger"].contains { lower.contains($0) }
    }

    static func kind(_ traits: PasteFieldTraits) -> PasteFieldKind {
        if let role = traits.role {
            if singleLineRoles.contains(role) || traits.subrole == "AXSearchField" {
                // A value that already holds a line break shows the field takes them.
                if traits.valueHasLineBreak { return .multiLine }
                // A chat or composer app's text field is its message box, not a search or address bar: it takes
                // line breaks (Slack, Discord, T3 Code, Codex, Notes...). A search field stays single-line.
                if role == "AXTextField", traits.subrole != "AXSearchField",
                   let id = traits.bundleID, multiLineComposerBundles.contains(id) || enterSends(bundleID: id) {
                    return .multiLine
                }
                return .singleLine
            }
            if multiLineRoles.contains(role) { return .multiLine }
        }
        if traits.valueHasLineBreak { return .multiLine }
        if let id = traits.bundleID, multiLineComposerBundles.contains(id) || enterSends(bundleID: id) { return .multiLine }
        return .unknown
    }

    // MARK: Shaping the text

    /// The dictation shaped for the field: one line for a single-line field, tidy lines elsewhere.
    /// Code editors keep their text exactly (indentation and spacing can matter there).
    static func adapt(_ text: String, kind: PasteFieldKind, code: Bool = false) -> String {
        switch kind {
        case .singleLine: return oneLine(text)
        case .multiLine, .unknown: return code ? text : tidyLines(text)
        }
    }

    /// Every line break as "\n" (CRLF, CR, Unicode line and paragraph separators).
    static func unixLineBreaks(_ text: String) -> String {
        guard text.unicodeScalars.contains(where: { $0 == "\r" || $0 == "\u{2028}" || $0 == "\u{2029}" }) else { return text }
        return text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\u{2029}", with: "\n\n").replacingOccurrences(of: "\u{2028}", with: "\n")
    }

    /// One list item line: indentation, marker ("-", "*", "•", "–", "1.", "1)"), body.
    struct ListItem: Equatable {
        let indent: String
        let marker: String
        let body: String
        var number: Int? { Int(marker.dropLast()) }
        var isNumbered: Bool { number != nil }
    }

    private static let itemPattern = try! NSRegularExpression(pattern: #"^([ \t]*)([-*•–]|\d{1,3}[.)])[ \t]+(\S.*)$"#)

    static func listItem(_ line: String) -> ListItem? {
        let ns = line as NSString
        guard let m = itemPattern.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) else { return nil }
        return ListItem(indent: ns.substring(with: m.range(at: 1)), marker: ns.substring(with: m.range(at: 2)),
                        body: ns.substring(with: m.range(at: 3)))
    }

    /// Paragraphs and lists kept, mess removed: no trailing spaces, no double spaces inside a line,
    /// at most one blank line in a row, list items on consecutive lines with one marker style per list
    /// (the first item's) and numbers counted up from the first. Indentation stays.
    static func tidyLines(_ text: String) -> String {
        let unified = unixLineBreaks(text)
        guard unified.contains("\n") || unified.contains("  ") else { return unified }
        var lines = unified.components(separatedBy: "\n").map(tidyLine)
        // Line breaks before the first and after the last line are deliberate ("new paragraph"): kept, at most two.
        let leadBreaks = min(2, lines.prefix { $0.isEmpty }.count)
        let trailBreaks = min(2, lines.reversed().prefix { $0.isEmpty }.count)
        guard lines.contains(where: { !$0.isEmpty }) else { return String(repeating: "\n", count: min(2, lines.count - 1)) }
        lines = Array(lines.drop { $0.isEmpty }.reversed().drop { $0.isEmpty }.reversed())

        // Lists: tighten spacing within a list, preserving a numbered restart after a blank line.
        var out: [String] = []
        var listMarker: (indent: String, marker: String, numbered: Bool, next: Int)?
        var pendingBlank = 0
        for line in lines {
            if line.isEmpty { pendingBlank += 1; continue }
            if let item = listItem(line) {
                let restartsNumbering = pendingBlank > 0 && item.number == 1
                if var list = listMarker, list.indent == item.indent, list.numbered == item.isNumbered,
                   !restartsNumbering {
                    // Same list: no blank line between items.
                    pendingBlank = 0
                    let marker = list.numbered ? "\(list.next)\(list.marker.last!)" : list.marker
                    out.append(item.indent + marker + " " + item.body)
                    list.next += 1
                    listMarker = list
                    continue
                }
                if listMarker != nil, item.indent.count > (listMarker?.indent.count ?? 0) {
                    // A nested item: keep the outer list going.
                    pendingBlank = 0
                    out.append(line)
                    continue
                }
                flushBlank(&out, &pendingBlank)
                listMarker = (item.indent, item.marker, item.isNumbered, (item.number ?? 0) + 1)
                out.append(line)
                continue
            }
            // A nested (indented) non-item line inside a list keeps the list open.
            if let list = listMarker, line.hasPrefix(list.indent + " ") || line.hasPrefix(list.indent + "\t"), pendingBlank == 0 {
                out.append(line)
                continue
            }
            listMarker = nil
            flushBlank(&out, &pendingBlank)
            out.append(line)
        }
        return String(repeating: "\n", count: leadBreaks) + out.joined(separator: "\n")
            + String(repeating: "\n", count: trailBreaks)
    }

    private static func flushBlank(_ out: inout [String], _ pending: inout Int) {
        if pending > 0, !out.isEmpty { out.append("") }
        pending = 0
    }

    /// Trailing spaces off; runs of spaces inside the line become one (leading indentation stays).
    private static func tidyLine(_ line: String) -> String {
        let indent = line.prefix { $0 == " " || $0 == "\t" }
        var body = String(line.dropFirst(indent.count))
        while let last = body.last, last == " " || last == "\t" || last == "\u{00A0}" { body.removeLast() }
        if body.isEmpty { return "" }
        if body.contains("  ") {
            body = body.replacingOccurrences(of: #"(?<=\S) {2,}(?=\S)"#, with: " ", options: .regularExpression)
        }
        return String(indent) + body
    }

    /// Everything on one line for a single-line field. Paragraphs and lines join with one space (a
    /// period first when a line ended without punctuation and the next starts a sentence); list items
    /// lose their markers and join with ", " (with "; " when an item has its own comma, with a space
    /// when the items are whole sentences).
    static func oneLine(_ text: String) -> String {
        let unified = unixLineBreaks(text)
        guard unified.contains("\n") || unified.contains("\t") || unified.contains("  ") else { return unified }
        struct Segment { var text: String; var item: Bool }
        let segments: [Segment] = unified.components(separatedBy: "\n").compactMap { raw in
            let line = tidyLine(raw).trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { return nil }
            if let item = listItem(line) { return Segment(text: item.body.trimmingCharacters(in: .whitespaces), item: true) }
            return Segment(text: line, item: false)
        }
        guard !segments.isEmpty else { return "" }
        let closers = "\"'”’)]}»›"
        func lastMeaningful(_ s: String) -> Character? { s.reversed().first { !closers.contains($0) } }
        func endsSentence(_ s: String) -> Bool { lastMeaningful(s).map { ".!?…".contains($0) } ?? false }
        func endsWithJoiner(_ s: String) -> Bool { lastMeaningful(s).map { ",;:-–(/".contains($0) } ?? false }
        func startsSentence(_ s: String) -> Bool {
            guard let first = s.first, first.isUppercase else { return false }
            return true
        }

        var result = ""
        var index = 0
        while index < segments.count {
            let segment = segments[index]
            if segment.item {
                // A run of items.
                var run: [String] = []
                while index < segments.count, segments[index].item { run.append(segments[index].text); index += 1 }
                let sentences = run.allSatisfy(endsSentence)
                let separator = sentences ? " " : (run.contains { $0.contains(",") } ? "; " : ", ")
                let joined = run.map { sentences ? $0 : String($0.reversed().drop { $0 == "," || $0 == ";" }.reversed()) }
                    .joined(separator: separator)
                result = join(result, joined, endsSentence: endsSentence, endsWithJoiner: endsWithJoiner, startsSentence: startsSentence)
                continue
            }
            result = join(result, segment.text, endsSentence: endsSentence, endsWithJoiner: endsWithJoiner, startsSentence: startsSentence)
            index += 1
        }
        return result.replacingOccurrences(of: "\t", with: " ")
            .replacingOccurrences(of: #" {2,}"#, with: " ", options: .regularExpression)
    }

    private static func join(_ head: String, _ next: String, endsSentence: (String) -> Bool,
                             endsWithJoiner: (String) -> Bool, startsSentence: (String) -> Bool) -> String {
        guard !head.isEmpty else { return next }
        guard !next.isEmpty else { return head }
        if endsSentence(head) || endsWithJoiner(head) { return head + " " + next }
        // A line that ended without punctuation and a new sentence after it: the break was a full stop.
        // Not after a word that cannot end a sentence ("We met with\nJohn"): that line was wrapped.
        let lastWord = head.split(whereSeparator: { !$0.isLetter && $0 != "'" }).last.map { $0.lowercased() } ?? ""
        if startsSentence(next), !continuationWords.contains(lastWord) { return head + ". " + next }
        return head + " " + next
    }

    private static let continuationWords: Set<String> = [
        "a", "an", "the", "and", "or", "but", "nor", "so", "to", "of", "for", "in", "on", "at", "by", "from", "with",
        "about", "into", "onto", "than", "that", "this", "these", "those", "is", "are", "was", "were", "be", "my",
        "your", "our", "their", "his", "her", "its", "if", "as", "like", "dear", "via", "per",
    ]

    // MARK: Opt+1 replacement & selection context

    enum SelectionPosition: Equatable { case start, mid, unknown }

    struct SelectionContext: Equatable, Sendable {
        enum Source: Equatable, Sendable { case exact, located, unknown }
        var before: String = ""
        var after: String = ""
        var source: Source = .unknown
    }

    private static let locatedListLinePattern = try! NSRegularExpression(
        pattern: #"^[ \t]*(?:[-*•+]|\d{1,3}[.)])[ \t]+$"#)

    /// Locate `selected` in `fullText` (handling Electron no-break spaces at 1-to-1 UTF-16 length).
    /// Returns a range only when unique or uniquely nearest within `maxDistance` UTF-16 units of `hintUTF16`.
    static func locateSelection(_ selected: String, in fullText: String,
                                near hintUTF16: Int? = nil, maxDistance: Int = 256) -> NSRange? {
        guard !selected.isEmpty, !fullText.isEmpty else { return nil }
        func normSpaces(_ s: String) -> String {
            s.replacingOccurrences(of: "\u{00A0}", with: " ")
                .replacingOccurrences(of: "\u{202F}", with: " ")
                .replacingOccurrences(of: "\u{2007}", with: " ")
        }
        func findRanges(of needle: String, in haystack: String) -> [NSRange] {
            let ns = haystack as NSString
            let nLen = (needle as NSString).length
            guard nLen > 0, ns.length >= nLen else { return [] }
            var matches: [NSRange] = []
            var pos = 0
            while pos <= ns.length - nLen {
                let r = ns.range(of: needle, options: [], range: NSRange(location: pos, length: ns.length - pos))
                if r.location == NSNotFound { break }
                matches.append(r)
                pos = r.location + max(1, r.length)
            }
            return matches
        }
        var candidates = findRanges(of: selected, in: fullText)
        if candidates.isEmpty {
            let normFull = normSpaces(fullText), normSel = normSpaces(selected)
            if (normFull as NSString).length == (fullText as NSString).length {
                candidates = findRanges(of: normSel, in: normFull)
            }
        }
        guard !candidates.isEmpty else { return nil }
        if candidates.count == 1 { return candidates[0] }
        guard let hintUTF16 else { return nil }
        let nearby = candidates
            .map { (range: $0, dist: abs($0.location - hintUTF16)) }
            .filter { $0.dist <= maxDistance }
            .sorted { $0.dist < $1.dist }
        guard let best = nearby.first else { return nil }
        if nearby.count > 1, nearby[1].dist == best.dist { return nil }
        return best.range
    }

    static func sentencePosition(before: String, source: SelectionContext.Source) -> SelectionPosition {
        guard source != .unknown else { return .unknown }
        if before.isEmpty { return .start }
        let currentLine = String(before.reversed().prefix(while: { !$0.isNewline }).reversed())
        let trimmed = currentLine.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return .start }
        let lineNS = currentLine as NSString
        if locatedListLinePattern.firstMatch(in: currentLine, range: NSRange(location: 0, length: lineNS.length)) != nil {
            return .start
        }
        if trimmed.allSatisfy({ "\"'“‘([{«‹".contains($0) }) { return .start }
        var stripped = Substring(currentLine)
        while let last = stripped.last,
              last == " " || last == "\t" || last == "\u{00A0}" || "\"'”’)]}»›".contains(last) {
            stripped = stripped.dropLast()
        }
        guard let prev = stripped.last else { return .mid }
        return ".!?…".contains(prev) ? .start : .mid
    }

    /// Block/list formatting in Opt+1 only when the selection spans whole lines.
    static func allowsBlockLayout(context: SelectionContext) -> Bool {
        guard context.source != .unknown else { return true }
        let startsLine = context.before.isEmpty || context.before.last?.isNewline == true
        let endsLine = context.after.isEmpty || context.after.first?.isNewline == true
        return startsLine && endsLine
    }

    /// An Opt+1 result laid out like the selection it replaces: the same line-ending style (CRLF,
    /// CR or LF) and exactly the same leading and trailing whitespace (a trailing space or newline
    /// left out of the edit would glue the next word on). A single-line field gets one line.
    static func replacement(_ candidate: String, original: String, kind: PasteFieldKind = .unknown,
                            context: SelectionContext = SelectionContext(),
                            isProperNoun: (String) -> Bool = { _ in false }) -> String {
        var core = unixLineBreaks(candidate).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !core.isEmpty else { return candidate }
        if kind == .singleLine && !original.contains(where: \.isNewline) { core = oneLine(core) }

        let origTrim = unixLineBreaks(original).trimmingCharacters(in: .whitespacesAndNewlines)
        let pos = sentencePosition(before: context.before, source: context.source)
        let shouldCheckMidCase = (pos == .mid)
            || (pos == .unknown && origTrim.split(whereSeparator: \.isWhitespace).count == 1
                && !original.contains(where: \.isNewline) && !origTrim.contains(where: { ".!?".contains($0) }))
        if shouldCheckMidCase, origTrim.first?.isLowercase == true, let first = core.first, first.isUppercase,
           !keepsCapital(core, isProperNoun: isProperNoun) {
            core = first.lowercased() + core.dropFirst()
        }

        if context.source != .unknown {
            let afterTrim = context.after.drop(while: { $0 == " " || $0 == "\t" || $0 == "\u{00A0}" })
            if afterTrim.first?.isLowercase == true, let last = core.last, "?!".contains(last), origTrim.last != last {
                core.removeLast()
            }
        }

        var lead = String(original.prefix { $0.isWhitespace })
        var trail = String(original.reversed().prefix { $0.isWhitespace }.reversed())
        if context.source != .unknown {
            if !lead.contains(where: \.isNewline),
               let lf = lead.first, lf == " " || lf == "\u{00A0}",
               let bl = context.before.last, bl == " " || bl == "\u{00A0}" {
                lead = String(lead.drop(while: { $0 == " " || $0 == "\u{00A0}" }))
            }
            if !trail.contains(where: \.isNewline),
               let tl = trail.last, tl == " " || tl == "\u{00A0}",
               let af = context.after.first, af == " " || af == "\u{00A0}" {
                trail = String(trail.reversed().drop(while: { $0 == " " || $0 == "\u{00A0}" }).reversed())
            }
        }
        let style = lineBreakStyle(original)
        if style != "\n" { core = core.replacingOccurrences(of: "\n", with: style) }
        return lead + core + trail
    }

    /// The selection's line break: "\r\n", "\r", "\u{2028}" or "\n".
    static func lineBreakStyle(_ text: String) -> String {
        let scalars = text.unicodeScalars
        if text.contains("\r\n") { return "\r\n" }
        if scalars.contains("\r") { return "\r" }
        if scalars.contains("\u{2028}") && !scalars.contains("\n") { return "\u{2028}" }
        return "\n"
    }

    // MARK: Comparing field text

    /// Field text as an editor may report it back: line breaks unified, no-break and odd spaces as
    /// spaces, zero-width characters gone. Electron and contenteditable editors store a trailing or
    /// double space as a no-break space, so an exact comparison missed pastes that landed.
    static func comparable(_ text: String) -> String {
        var s = unixLineBreaks(text)
        if s.unicodeScalars.contains(where: { $0 == "\u{00A0}" || $0 == "\u{202F}" || $0 == "\u{2007}" || $0 == "\u{200B}" || $0 == "\u{FEFF}" }) {
            s = s.replacingOccurrences(of: "\u{00A0}", with: " ").replacingOccurrences(of: "\u{202F}", with: " ")
                .replacingOccurrences(of: "\u{2007}", with: " ").replacingOccurrences(of: "\u{200B}", with: "")
                .replacingOccurrences(of: "\u{FEFF}", with: "")
        }
        return s
    }

    static func sameFieldText(_ a: String, _ b: String) -> Bool {
        a == b || comparable(a) == comparable(b)
    }

    // MARK: Blank lines Chromium's Accessibility drops (29 Nov 2026)
    //
    // In a paragraph editor (T3 Code, Codex, Claude, Slack: one <p> per line) Chromium reports an empty
    // paragraph as nothing: "a\n\nb" reads back "a\nb" from kAXValue and kAXSelectedText. Opt+1 polished that
    // flattened text and pasted it over the selection, so every blank line the user typed was removed.

    /// The text with every run of line breaks (and the spaces around them) as one "\n".
    static func lineBreakInsensitive(_ text: String) -> String {
        comparable(text)
            .replacingOccurrences(of: #"[ \t]*\n[\n \t]*"#, with: "\n", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Same field text apart from how many line breaks sit together (blank lines an editor reports differently).
    static func sameIgnoringBlankLines(_ a: String, _ b: String) -> Bool {
        sameFieldText(a, b) || lineBreakInsensitive(a) == lineBreakInsensitive(b)
    }

    /// The app's own copy of a selection when it is the Accessibility text with more line breaks (the blank
    /// lines AX dropped). The selection's outer whitespace stays as Accessibility read it. Nil otherwise.
    static func richerLayout(copied: String, axText: String) -> String? {
        let copy = unixLineBreaks(copied)
        let ax = unixLineBreaks(axText)
        guard copy != ax, copy.filter(\.isNewline).count > ax.filter(\.isNewline).count,
              lineBreakInsensitive(copy) == lineBreakInsensitive(ax) else { return nil }
        let core = copy.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !core.isEmpty else { return nil }
        let lead = String(ax.prefix { $0.isWhitespace })
        let trail = String(ax.reversed().prefix { $0.isWhitespace }.reversed())
        return lead + core + trail
    }

    /// The selected text and the value's text at the selected range differ only in how spaces or line
    /// breaks are stored, at the same length: the range still points at the selection.
    static func selectionLinesUp(rangeText: String, selectedText: String) -> Bool {
        rangeText == selectedText
            || (rangeText.utf16.count == selectedText.utf16.count && comparable(rangeText) == comparable(selectedText))
    }

    // MARK: Casing at the join

    /// Casual words that stay as dictated, also at the start of a field.
    static let lowercaseSlang: Set<String> = ["idk", "lol", "lmao", "tbh", "ngl", "imo", "imho", "btw", "rn", "fr",
                                               "omg", "pls", "plz", "ty", "thx", "np", "jk", "smh", "fyi", "ok", "k",
                                               "ya", "yk", "ikr", "bc", "cuz", "tho", "lowkey", "highkey"]

    /// Whether the first word may be capitalised at a sentence start: a plain lowercase word, not slang,
    /// a link, a handle, a path or code.
    static func capitalizableFirstWord(_ body: String) -> Bool {
        guard let first = body.first, first.isLowercase, first.isLetter else { return false }
        // The whole token up to a space, less closing punctuation: "https://x" or "a.b" is not a word.
        let token = body.prefix { !$0.isWhitespace }
        let word = String(token.reversed().drop { ",.!?;:)\"”’".contains($0) }.reversed())
        guard !word.isEmpty, word.allSatisfy({ $0.isLetter || $0 == "'" || $0 == "’" }) else { return false }
        guard !word.dropFirst().contains(where: \.isUppercase) else { return false }
        return !lowercaseSlang.contains(word.lowercased())
    }

    /// Whether a capitalised first word must keep its capital mid-sentence: "I", a word with inner
    /// capitals or all capitals (iPhone, PURE), dotted initialisms/honorifics (U.S., Dr.), a known name,
    /// or a word the dictation itself capitalises again later, away from a sentence start.
    static func keepsCapital(_ body: String, isProperNoun: (String) -> Bool = { _ in false }) -> Bool {
        let rawToken = String(body.prefix { !$0.isWhitespace }
            .reversed().drop { ",!?;:)\"”’".contains($0) }.reversed())
        if rawToken.contains("."), rawToken.filter(\.isUppercase).count >= 2
            || ["dr.", "mr.", "mrs.", "ms.", "prof.", "sr.", "jr.", "st.", "rev."].contains(rawToken.lowercased()) {
            return true
        }
        let word = String(body.prefix { $0.isLetter || $0 == "'" || $0 == "’" })
        guard let first = word.first, first.isUppercase else { return true }
        let rest = word.dropFirst()
        if word == "I" || word.hasPrefix("I'") || word.hasPrefix("I’") { return true }
        if rest.contains(where: \.isUppercase) { return true }
        if isProperNoun(word) { return true }
        // The same capitalised word again, not after a sentence end.
        let ns = body as NSString
        let pattern = "(?<![.!?]\\s)(?<![.!?]\\s\\s)(?<=\\s)" + NSRegularExpression.escapedPattern(for: word) + "\\b"
        if let regex = try? NSRegularExpression(pattern: pattern),
           regex.firstMatch(in: body, range: NSRange(location: word.utf16.count, length: max(0, ns.length - word.utf16.count))) != nil {
            return true
        }
        return false
    }
}
