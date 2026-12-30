// VOICE — Last finished dictation, kept in memory only.
// ============================================================
// Owned by AppDelegate and updated at the single place where a dictation's final text is decided, so the value is the
// text that was (or was meant to be) pasted. Not persisted: it is lost on quit, by design, to keep transcripts off
// disk here.
// ============================================================

import Foundation

struct LastTranscriptStore {
    /// The most recent non-empty final text. Empty or whitespace-only results never replace it.
    private(set) var text: String?
    private(set) var raw: String?
    /// True once the raw text has replaced the polish, so a second press does nothing.
    private(set) var swappedToRaw = false
    private(set) var rememberedAt: Date?
    /// Command+Z only reliably undoes the paste right after it, before more typing.
    static let useRawWindow: TimeInterval = 90

    mutating func remember(_ finalText: String, raw rawText: String? = nil) {
        guard !finalText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        text = finalText
        let r = rawText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        raw = (r.isEmpty || rawText == finalText) ? nil : rawText
        swappedToRaw = false
        rememberedAt = Date()
        pastedAt = nil
        pastedApp = nil
    }

    private(set) var pastedAt: Date?
    private(set) var pastedApp: String?

    mutating func markPasted(app: String?, now: Date = Date()) { pastedApp = app; pastedAt = app == nil ? nil : now }
    mutating func markUndone() { pastedAt = nil; pastedApp = nil }

    func canUndoPaste(isRecording: Bool, frontApp: String?, sinceTyping: TimeInterval, now: Date = Date()) -> Bool {
        guard !isRecording, let at = pastedAt, let app = pastedApp, app == frontApp else { return false }
        let age = now.timeIntervalSince(at)
        return age >= 0 && age <= Self.useRawWindow && sinceTyping >= age
    }

    mutating func markSwappedToRaw() { swappedToRaw = true; if let raw { text = raw } }

    /// Control+Command+Z: only when the last dictation was changed by polish and not swapped yet.
    func shouldHandleUseRaw(isRecording: Bool, now: Date = Date()) -> Bool {
        guard !isRecording, raw != nil, !swappedToRaw, let at = rememberedAt else { return false }
        return now.timeIntervalSince(at) <= Self.useRawWindow
    }

    /// Pure decision: handle Control+Command+V only when there is text to paste
    /// and no recording is in progress. Otherwise the key must pass through.
    func shouldHandlePasteLast(isRecording: Bool) -> Bool {
        !isRecording && text != nil
    }
}
