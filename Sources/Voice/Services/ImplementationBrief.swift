import Foundation

/// Option+2 only. The model's prose must pass the usual prompt checks before
/// the user's preferred verification method can be added to an implementation brief.
enum ImplementationBrief {
    static func eligible(_ source: String) -> Bool {
        let words = Set(Sanitizer.wordTokens(source))
        guard source.split(whereSeparator: \.isWhitespace).count >= 55,
              !PromptRefinement.looksDutch(source), !OptOneLayout.looksLikeCode(source),
              !source.contains("?"), !source.contains("`"), !source.contains("\""), !source.contains("“"),
              !words.isDisjoint(with: ["app","software","interface","workflow","feature","dashboard","ui","ux","website","editor","codebase"]),
              !words.isDisjoint(with: ["fix","improve","optimize","redesign","implement","rework","polish","build","repair","optimise"]),
              words.isDisjoint(with: ["only","unless","except","never","research","investigate","proposal","draft","translate","summarize","email","message","quote","plan","later","maybe","might","possibly","probably"]) else { return false }
        let plain = source.lowercased().replacingOccurrences(of: "’", with: "'")
            .replacingOccurrences(of: #"\bdon'?t get me (?:wrong|wronb)\b"#, with: "", options: .regularExpression)
        // A request to explain or plan work may contain imperative phrases as examples.
        // Leave those, scoped prohibitions and previously expanded briefs on the copy-edit path.
        let boundaries = [
            #"\b(?:avoid|skip|forbid|forbidden|permission|consent|approval|unless|refrain|defer|postpone|untouched|prohibited|disallowed|discuss|explain|describe|outline|evaluate|critique|brainstorm|assess|audit)\b"#,
            #"\b(?:out of scope|off[ -]limits|hold off|read[ -]only|wait for|ask me|before (?:you|we)|leave .{0,30} alone|just (?:look|review|think)|how (?:to|you would)|i (?:tried|was trying|wanted) to)\b"#,
            #"\b(?:don'?t|can'?t|cannot|shouldn'?t|mustn'?t|won'?t|wouldn'?t|isn'?t|aren'?t)\b"#,
            #"\b(?:no (?!weird |awkward |visual |bugs?\b)|not (?!perfect|great|good|easy|clear|clean|working)|without (?:a |any )?(?:test|run|demo|bench|edit|chang))"#,
            #"\b(?:briefly restate|try to break the fixes|anything you couldn'?t verify|show a short demo|run identical idle and active workloads)\b"#
        ]
        let normalized = plain.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return !boundaries.contains { normalized.range(of: $0, options: .regularExpression) != nil }
    }

    static func compose(_ edit: String, source: String) -> String? {
        guard eligible(source), PromptRefinement.valid(edit, source: source) else { return nil }
        let words = Set(Sanitizer.wordTokens(source))
        let performance = !words.isDisjoint(with: ["optimize","optimise","faster","performance","reduce","lower"])
            && !words.isDisjoint(with: ["cpu","gpu","ram","memory","latency","fps","speed"])
        let navigation = !words.isDisjoint(with: ["tabs","tab","navigation","navigate","discoverable","menus"])
        let bugs = !words.isDisjoint(with: ["bug","bugs","glitches","broken","crash","crashes","flicker","freezes","stutters","fails","failure","failures"])
        let device = !words.isDisjoint(with: ["microphone","mic","headphones","speaker","speakers","display","monitor"])
            && !words.isDisjoint(with: ["connected","connect","reconnect","switch","preferred"])
        let tracking = !words.isDisjoint(with: ["stats","statistics","metrics","readings","tracking"])
        let design = !words.isDisjoint(with: ["ux","ui","design","redesign","layout","visual","interface"])
        guard [performance,navigation,bugs,device,tracking,design].filter({$0}).count >= 2 else { return nil }

        var paragraphs = [String]()
        let intro = bugs && words.contains("app") ? "Briefly restate what I’m trying to achieve, then run the app, reproduce the friction and fix it."
                         : "Briefly restate the outcome I’m after, then try the current workflow before changing it."
        if !words.contains("restate") { paragraphs.append(intro) }

        let allowsRewrite = PolishIntent.literalTokens(source).isEmpty
        let body = edit
        var chunks = body.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let separateBugRequest = chunks.contains("Fix all bugs.")
        if allowsRewrite, separateBugRequest, bugs && !words.contains("regression") {
            chunks.removeAll { $0 == "Fix all bugs." }
        }
        var pendingNavigation = navigation, pendingPerformance = performance, pendingDevice = device, pendingTracking = tracking
        for chunk in chunks {
            var line = chunk
            let terms = Set(Sanitizer.wordTokens(chunk))
            if pendingNavigation && !words.contains("discoverable") && !terms.isDisjoint(with: ["tabs","navigation","find","tab"]) {
                line += " On my first visit I should find the main views without guessing what’s clickable."
                pendingNavigation = false
            }
            if pendingTracking && !terms.isDisjoint(with: ["stats","statistics","metrics","readings","tracking"]) {
                line += " Show what changed, over which period and what I’m comparing it with."
                pendingTracking = false
            }
            if pendingPerformance && !terms.isDisjoint(with: ["cpu","gpu","memory","ram","latency","fps","speed"]) {
                if words.isDisjoint(with: ["benchmark","benchmarks","runs","median","medians","once","twice","repetitions","trials","average","mean","percentile"]) {
                    line += " Keep features and responsiveness intact. Run identical idle and active workloads three times before and after. Report the median for each metric."
                }
                pendingPerformance = false
            }
            if pendingDevice && !terms.isDisjoint(with: ["mic","microphone","headphones","speaker","speakers","display","monitor"]) && !terms.isDisjoint(with: ["preferred","connect","connected","switch","reconnect","device"]) {
                let mic = !terms.isDisjoint(with: ["mic","microphone"])
                line += mic ? " Verify which mic actually captures audio at launch, on unplug, fallback, reconnect and sleep/wake, including mid-recording."
                            : " Check the active device at launch, after disconnecting and reconnecting, and on wake."
                pendingDevice = false
            }
            if design && !terms.isDisjoint(with: ["layout","interface","ui","ux"]) &&
                !words.isDisjoint(with: ["resizing","resize","scalable","responsive","clipped","overlap"]) &&
                !paragraphs.contains(where: { $0.contains("narrowest") }) {
                line += " Check the narrowest and widest supported layouts. Labels should stay readable and primary actions reachable."
            }
            paragraphs.append(line)
        }
        if bugs && !words.contains("regression") {
            let focus = separateBugRequest ? "Fix all bugs in scope." : "Reproduce the failures in scope."
            paragraphs.append(focus + " Trace each to its root cause and add regression tests. Try to break the fixes in the running app and correct what still fails.")
        }
        if !words.contains("demo") {
            paragraphs.append(performance ? "Come back with a short demo, before/after numbers and anything you couldn’t verify." : "Show a short demo and flag anything you couldn’t verify.")
        }
        guard !chunks.isEmpty else { return nil }
        let result = paragraphs.joined(separator: "\n\n")
        guard result.count <= 6000, result.count <= max(900, source.count * 3), PolishIntent.promptLiteralsMatch(source, result),
              OptOneReferee.protectedTokens(source) == OptOneReferee.protectedTokens(result) else { return nil }
        return result
    }
}
