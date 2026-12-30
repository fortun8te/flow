import AppKit
import SwiftUI

extension Notification.Name {
    /// Posted by the Changes window: undo the last Opt+1 polish, or undo it and polish the original again.
    static let flowUndoLastPolish = Notification.Name("flow.undoLastPolish")
    static let flowRetryLastPolish = Notification.Name("flow.retryLastPolish")
}

/// A compact confirmation. There is a separate explicit review action.
enum PolishPillWords {
    static let line = "Polished"
}

/// What a polish changed in the selected text.
struct PolishDiff: Equatable, Identifiable {
    let id = UUID()
    let original: String
    let polished: String
    var mode: PillPolishMode = .normal
    var autoCleanup = false
    var undoAvailable = true
    /// Who made this edit, in a few plain words ("Ornith 9B", "Basic fixes"). Shown quietly on the card.
    var model: String? = nil
    /// What each step did ("Ornith 9B 4", "rules 1", "2 held back"). Empty when unknown.
    var parts: [PolishPart] = []

    /// Wispr's rule (main process, AutoCleanupV0): medium or high cleanup, more than 30 words
    /// heard, more than 5 changed word runs, and only the first five times ever.
    static let autoCleanupShownKey = "flow.autoCleanupDiffShownCount"
    static func autoCleanupNudge(raw: String, final: String, level: String,
                                 defaults: UserDefaults = .standard) -> PolishDiff? {
        guard level == "medium" || level == "high" else { return nil }
        let words = raw.split(whereSeparator: { $0.isWhitespace }).count
        guard words > 30 else { return nil }
        let changed = pieces(from: raw, to: final).filter { $0.kind != .same }.count
        guard changed > 5 else { return nil }
        guard defaults.integer(forKey: autoCleanupShownKey) < 5 else { return nil }
        return PolishDiff(original: raw, polished: final, autoCleanup: true)
    }

    enum Kind: Equatable { case same, removed, added }
    struct Piece: Equatable {
        let text: String
        let kind: Kind
    }

    struct Comparison {
        let original: [Piece]
        let edited: [Piece]
        let removedWords: Int
        let addedWords: Int
        let layoutOnly: Bool
    }

    func canUndo(inDraftReview: Bool) -> Bool {
        undoAvailable && !autoCleanup && !inDraftReview
    }

    /// Word-level changes, in reading order: kept words, then removed and added runs where they differ.
    var pieces: [Piece] { Self.pieces(from: original, to: polished) }

    /// Keep each pane's spacing and paragraphs exactly. Diff the words without
    /// their trailing whitespace so a new paragraph doesn't look like a rewrite.
    var comparison: Comparison {
        let originalTokens = Self.tokens(original)
        let editedTokens = Self.tokens(polished)
        func word(_ token: String) -> String { String(token.prefix { !$0.isWhitespace }) }
        let originalWords = originalTokens.map(word)
        let editedWords = editedTokens.map(word)
        var removed = IndexSet(), added = IndexSet()
        for change in editedWords.difference(from: originalWords) {
            switch change {
            case .remove(let offset, let value, _) where !value.isEmpty: removed.insert(offset)
            case .insert(let offset, let value, _) where !value.isEmpty: added.insert(offset)
            default: break
            }
        }

        func runs(_ tokens: [String], words: [String], marked: IndexSet, kind: Kind) -> [Piece] {
            var pieces: [Piece] = []
            for (index, token) in tokens.enumerated() {
                if marked.contains(index) {
                    pieces.append(Piece(text: words[index], kind: kind))
                    let spacing = token.dropFirst(words[index].count)
                    if !spacing.isEmpty { pieces.append(Piece(text: String(spacing), kind: .same)) }
                } else {
                    pieces.append(Piece(text: token, kind: .same))
                }
            }
            return pieces
        }
        return Comparison(original: runs(originalTokens, words: originalWords, marked: removed, kind: .removed),
            edited: runs(editedTokens, words: editedWords, marked: added, kind: .added),
            removedWords: removed.count, addedWords: added.count,
            layoutOnly: original != polished && removed.isEmpty && added.isEmpty)
    }

    /// Splits text into words with their trailing spaces, so joining the pieces gives the text back.
    static func tokens(_ text: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var inSpace = false
        for character in text {
            let space = character.isWhitespace
            if !current.isEmpty && inSpace && !space {
                tokens.append(current); current = ""
            }
            current.append(character)
            inSpace = space
        }
        if !current.isEmpty { tokens.append(current) }
        return tokens
    }

    static func pieces(from original: String, to polished: String) -> [Piece] {
        let old = tokens(original), new = tokens(polished)
        let difference = new.difference(from: old)
        var removed = Set<Int>(), inserted = Set<Int>()
        for change in difference {
            switch change {
            case .remove(let offset, _, _): removed.insert(offset)
            case .insert(let offset, _, _): inserted.insert(offset)
            }
        }
        var result: [Piece] = []
        func append(_ text: String, _ kind: Kind) {
            if let last = result.last, last.kind == kind {
                result[result.count - 1] = Piece(text: last.text + text, kind: kind)
            } else {
                result.append(Piece(text: text, kind: kind))
            }
        }
        var i = 0, j = 0
        while i < old.count || j < new.count {
            if i < old.count, removed.contains(i) { append(old[i], .removed); i += 1; continue }
            if j < new.count, inserted.contains(j) { append(new[j], .added); j += 1; continue }
            if j < new.count { append(new[j], .same) }
            i += 1; j += 1
        }
        return result
    }
}

/// One step of an edit and how much it changed.
struct PolishPart: Equatable {
    let name: String
    let count: Int
    /// Changes the checker refused, so the words stayed as typed.
    var held = false

    init(_ name: String, _ count: Int, held: Bool = false) {
        self.name = name
        self.count = count
        self.held = held
    }

    /// Runs of changed words between two versions.
    static func changes(_ before: String, _ after: String) -> Int {
        before == after ? 0 : max(1, PolishDiff(original: before, polished: after).fixCount)
    }

    var words: String {
        if name == "layout" { return "layout" }
        return held ? "\(count) kept as typed" : "\(name) \(count)"
    }

    static func line(_ parts: [PolishPart]) -> String? {
        parts.isEmpty ? nil : parts.map(\.words).joined(separator: "  ·  ")
    }
}

enum ModelLabel {
    static func short(_ engine: String?) -> String? {
        guard var name = engine, !name.isEmpty else { return nil }
        if name.hasPrefix("rules") { return "Basic rules" }
        if name.hasPrefix("cloud") { return "Cloud" }
        if name.hasPrefix("local:") { name = String(name.dropFirst(6)) }
        let lower = name.lowercased()
        if lower.hasPrefix("t4") || lower.hasPrefix("t5") || lower.hasPrefix("dose1") || lower.hasPrefix("whispernow") {
            return "DOSE1"
        }
        if lower.hasPrefix("ornith") { return "Ornith 9B" }
        if lower.hasPrefix("typing1") { return "Your typing model" }
        if lower.hasPrefix("qwen3.5-9b") { return "Qwen 9B" }
        if lower == "s1-mini" { return "S1-mini" }
        if lower == "qwen4-mac" { return Qwen4Local.editorName }
        if lower == "qwen3" { return "Qwen3" }
        return GeneralCleanupModel.entry(id: name)?.name ?? name
    }

    /// Opt+1: the typing-repair model when it answered, else the rules that stood in for it.
    static func optOne(route: String?, modelFile: URL?) -> String? {
        switch route {
        case "model": return short(modelFile?.lastPathComponent)
        case "rules:model-timeout", "rules:model-cold": return "Basic fixes"
        default: return nil
        }
    }
}

extension PolishDiff {
    /// Runs of changed words (a removal and the addition that replaces it count once).
    var fixCount: Int {
        var count = 0
        var inChange = false
        for piece in pieces {
            if piece.kind == .same {
                inChange = false
            } else if !inChange {
                count += 1
                inChange = true
            }
        }
        return count
    }
}
