// PasteReadback.swift
// ============================================================
// Decides whether a dictation paste landed, from two Accessibility looks at the
// field after the paste. Pure functions only: CursorPaster reads the field and
// acts on the answer.
//
// Verdicts
//   verified   The field holds exactly the intended edit, and the caret sits
//              right after the inserted text; or our words are in the field once
//              more than before, spaces and line breaks aside.
//   notLanded  The field text and the caret are both exactly as they were before
//              the paste, both were readable, and the target is the same element.
//   unknown    Anything else: no readable text, a different element, a changed
//              field that is not our edit (the user typed, or the app rewrote it).
//              Unknown never triggers a second insertion.
//
// Fallback rule
//   Only a notLanded verdict on every look may trigger one more insertion: typed, or, for text that is long or has
//   line breaks, the same paste once more. After that nothing is inserted any more.
//   The last look is late on purpose: on a busy Mac, Electron apps show a paste
//   to Accessibility well after it is on screen, and typing then doubles it.
//
// Text is compared in UTF-16 units, as Accessibility ranges are.
// ============================================================

import Foundation

enum PasteVerdict: Equatable {
    case verified
    case notLanded
    case unknown
}

/// One Accessibility look at the paste target.
struct PasteFieldLook: Equatable {
    /// Whole field text, nil when the app exposes none.
    var value: String?
    /// Selection in UTF-16 units, nil when the app exposes none.
    var caret: NSRange?
    /// True when the focused app and element still match the paste target.
    var sameTarget: Bool
}

enum PasteReadbackStep: Equatable {
    case lookAgain
    case typeOnce
    case pasteOnce
    case finish(PasteVerdict)
}

enum PasteReadback {
    /// Delay from the paste to the first look, in seconds.
    static let firstLookDelay: TimeInterval = 0.2
    /// Delay from the paste to the second look, in seconds. Ends the readback window.
    static let secondLookDelay: TimeInterval = 0.3
    /// The last look, for a paste the first two did not confirm. Nothing is typed or announced before it.
    static let lastLookDelay: TimeInterval = 1.2
    /// From the repeated paste to the look at it.
    static let repeatLookDelay: TimeInterval = 0.5
    static let settleLook: TimeInterval = 0.04

    /// Whether the clipboard may be used again after a paste. At once when the words are in the field. A field that
    /// cannot be read gets the time every paste gets. One that can, and still lacks them, gets until after the repeated
    /// paste: on a busy Mac the drawings used to take the clipboard before the app had read the words from it.
    static func clipboardFree(_ verdict: PasteVerdict, after seconds: TimeInterval) -> Bool {
        switch verdict {
        case .verified: true
        case .unknown: seconds >= 0.6
        case .notLanded: seconds >= lastLookDelay + repeatLookDelay + 0.1
        }
    }

    /// Longest insertion, in UTF-16 units, that the typed fallback may send.
    static let maxTypedUnits = 500

    static func needsCopiedNotice(final verdict: PasteVerdict, typed: Bool, editableAtPaste: Bool,
                                  focusAway: Bool, appVerifiedBefore: Bool) -> Bool {
        if typed || verdict == .verified { return false }
        if focusAway || !editableAtPaste { return true }
        if verdict == .notLanded { return true }
        return appVerifiedBefore
    }

    /// Per-app memory: bundle IDs whose paste has been verified by a readback at least once.
    static let verifiedAppsKey = "voice.pasteReadbackVerifiedApps"

    static func appHasVerified(bundleID: String?, defaults: UserDefaults = .standard) -> Bool {
        guard let bundleID else { return false }
        return (defaults.stringArray(forKey: verifiedAppsKey) ?? []).contains(bundleID)
    }

    static func recordVerified(bundleID: String?, defaults: UserDefaults = .standard) {
        guard let bundleID else { return }
        var apps = defaults.stringArray(forKey: verifiedAppsKey) ?? []
        guard !apps.contains(bundleID) else { return }
        apps.append(bundleID)
        defaults.set(apps, forKey: verifiedAppsKey)
    }

    /// Classifies one look against the state before the paste.
    static func verdict(before: PasteFieldLook, after: PasteFieldLook,
                        inserted: String, replacing range: NSRange?) -> PasteVerdict {
        guard after.sameTarget, !inserted.isEmpty,
              let beforeValue = before.value, let afterValue = after.value,
              let beforeCaret = before.caret, let afterCaret = after.caret else { return .unknown }

        // Verified: exactly our edit, caret directly after the inserted text.
        let edit = range ?? beforeCaret
        let beforeLength = (beforeValue as NSString).length
        if edit.location != NSNotFound, edit.location >= 0, edit.length >= 0,
           edit.location <= beforeLength, edit.length <= beforeLength - edit.location {
            let expected = (beforeValue as NSString).replacingCharacters(in: edit, with: inserted)
            let insertedLength = (inserted as NSString).length
            let tailLength = beforeLength - edit.location - edit.length
            let afterLength = (afterValue as NSString).length
            if expected.utf16.elementsEqual(afterValue.utf16),
               afterCaret.length == 0, afterCaret.location == edit.location + insertedLength {
                return .verified
            }
            // Electron/contenteditable may store spaces as NBSP, line breaks as CRLF/\u{2028}, or strip
            // zero-width characters while still preserving the exact characters and post-insertion caret offset.
            if PasteFieldContext.comparable(expected).utf16.elementsEqual(PasteFieldContext.comparable(afterValue).utf16),
               afterCaret.length == 0,
               afterCaret.location == edit.location + insertedLength || afterCaret.location == max(0, afterLength - tailLength) {
                return .verified
            }
        }

        let words = bare(inserted)
        if words.utf16.count >= 3, copies(of: words, in: bare(afterValue)) > copies(of: words, in: bare(beforeValue)) {
            return .verified
        }

        // Not landed: nothing moved. Same text, same caret, same element.
        if beforeValue.utf16.elementsEqual(afterValue.utf16), beforeCaret == afterCaret {
            return .notLanded
        }
        return .unknown
    }

    /// The text without any spaces, line breaks or invisible characters.
    private static func bare(_ text: String) -> String {
        String(String.UnicodeScalarView(PasteFieldContext.comparable(text).unicodeScalars.filter {
            !CharacterSet.whitespacesAndNewlines.contains($0)
        }))
    }

    private static func copies(of words: String, in text: String) -> Int {
        let ns = text as NSString
        var count = 0, from = 0
        while from < ns.length {
            let found = ns.range(of: words, options: .literal, range: NSRange(location: from, length: ns.length - from))
            guard found.location != NSNotFound else { break }
            count += 1
            from = found.location + 1
        }
        return count
    }

    /// A later look may confirm a paste, but may only authorize typing when
    /// every look confirms the field stayed unchanged.
    static func nextStep(verdict: PasteVerdict, firstVerdict: PasteVerdict?, canType: Bool, canPaste: Bool = false,
                         lastLook: Bool = true) -> PasteReadbackStep {
        if verdict == .verified { return .finish(.verified) }
        guard let firstVerdict, lastLook else { return .lookAgain }
        guard verdict == .notLanded else { return .finish(.unknown) }
        guard firstVerdict == .notLanded else { return .finish(.notLanded) }
        return canType ? .typeOnce : canPaste ? .pasteOnce : .finish(.notLanded)
    }

    /// Whether the typed fallback may run for this insertion. Newlines and tabs are
    /// never typed, because a typed Return can send a message in chat apps.
    static func canType(_ text: String) -> Bool {
        guard !text.isEmpty, text.utf16.count <= maxTypedUnits else { return false }
        // Checked per scalar: "\r\n" is one Character, so a Character comparison would miss it.
        return !text.unicodeScalars.contains { CharacterSet.newlines.contains($0) || $0 == "\t" }
    }

    /// Splits text into pieces of at most `maxUnits` UTF-16 units without splitting
    /// a Character. A single Character longer than the limit gets its own piece.
    static func typingChunks(_ text: String, maxUnits: Int = 20) -> [String] {
        var chunks: [String] = []
        var current = ""
        var units = 0
        for character in text {
            let width = String(character).utf16.count
            if units + width > maxUnits, !current.isEmpty {
                chunks.append(current)
                current = ""
                units = 0
            }
            current.append(character)
            units += width
        }
        if !current.isEmpty { chunks.append(current) }
        return chunks
    }
}
