// VOICE — Last finished dictation, kept in memory only.
// ============================================================
// Backs Control+Command+V ("paste last transcript"). Owned by AppDelegate and
// updated at the single place where a dictation's final text is decided, so
// the value is the text that was (or was meant to be) pasted. Not persisted:
// it is lost on quit, by design, to keep transcripts off disk here.
// ============================================================

import Foundation

struct LastTranscriptStore {
    /// The most recent non-empty final text. Empty or whitespace-only results never replace it.
    private(set) var text: String?
    /// What the speaker said before polish, for Control+Command+Z ("use what I said").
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
