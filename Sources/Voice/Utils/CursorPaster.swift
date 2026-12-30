// VOICE — Cursor Paster
// ============================================================
// Pastes transcribed text at the current cursor position,
// Superwhisper-style. Works in any app that supports Cmd+V.
//
// UNDO GUARANTEE
//   After VOICE pastes, the user can hit Cmd+Z (or the target app's
//   undo equivalent) to remove the pasted text in one step.
//
//   How this works:
//     * The paste is delivered as a real Cmd+V key event via
//       CGEvent.post(tap: .cghidEventTap), which target apps register
//       in their undo stack exactly the same as a user-typed Cmd+V.
//     * Only ONE paste method fires per call (CGEvent OR AppleScript,
//       never both) — so the target app sees a single undoable paste.
//     * Clipboard restoration (when enabled) is deferred 0.6s AFTER
//       the paste, so it cannot race with the target app reading the
//       clipboard. The restore only mutates clipboard contents — it
//       does NOT affect the target app's internal undo stack, which
//       was recorded the moment Cmd+V was delivered.
//     * The AppleScript fallback uses `keystroke "v" using command down`
//       which is also a real synthesized keystroke → also undoable.
//
//   If you change paste mechanics, preserve these invariants or the
//   single-press undo will silently break.
//
// Flow:
//   1. Read the current selection and the text on either side
//   2. Adjust dictation spacing at the edit boundary
//   3. Save current clipboard contents
//   4. Write adjusted text to clipboard
//   5. Simulate Cmd+V via CGEvent (if Accessibility granted)
//      OR AppleScript / System Events (if not)
//   6. Restore original clipboard after a delay
//
// Insertion context rules (Wispr Flow / SuperWhisper approach):
//   fresh / startOfLine  → no leading space, keep capitalization
//   afterTerminal (.!?)  → add space, keep capitalization, keep period
//   midSentence          → add space, lowercase first word (not "I"),
//                          strip formatter's trailing period
//   Messaging apps       → strip trailing period in all contexts
//   Code editors         → strip trailing period, lowercase first char after .!?
//                          (matches `foo.bar` natural code patterns)
//
//
// Requires Accessibility permission (System Settings → Privacy
// → Accessibility) for the CGEvent path. Falls back to AppleScript
// (System Events → Automation permission) automatically.
// ============================================================

import Foundation
import AppKit
import Carbon
import ApplicationServices

class CursorPaster {
    enum PasteDispatchResult { case eventSent, skipped, failed }
    /// `notConfirmed`: the paste was sent but the field did not confirm it, or nothing focused accepted it. The text
    /// is on the clipboard and the caller shows the calm "Copied" notice. `appChanged`: another app was in front.
    enum PasteFailure: Equatable { case unavailable, secureField, notConfirmed, appChanged }
    // TWEAK: Delay before simulating paste (seconds).
    // 0.2s covers Electron apps (VS Code, Slack, Discord, Notion) that need
    // slightly longer to regain focus after the hotkey releases.
    // Kept as a documented fallback; live window comes from prePasteWindow(slowApp:).
    private let prePasteDelay: TimeInterval = 0.2

    // Bundle-ID substrings for apps that genuinely need ~200ms before paste.
    // Mostly Electron / Chromium-based shells whose focus restoration after a
    // global hotkey release is sluggish. Everyone else gets ~80ms.
    private static let slowPasteAppHints: [String] = [
        "slack", "discord", "notion", "vscode", "code", "figma", "obsidian",
        "linear", "chrome", "safari", "firefox", "arc", "electron",
        "whatsapp", "telegram", "teams", "cursor", "atom", "spotify",
        "codex", "claude"
    ]

    /// The user's clipboard, held while our own text is still on the pasteboard.
    /// A second paste that starts before the restore reuses it instead of
    /// saving our previous dictation as if it were the user's clipboard.
    private var pendingClipboardRestore: (contents: ClipboardContents, changeCount: Int)? = nil

    /// The last text Flow pasted: app, field and its final character. Used only when the field
    /// cannot be read, so back-to-back dictations get a space between them.
    private struct RecentPaste {
        let bundleId: String?
        let element: AXUIElement?
        let windowTitle: String?
        let box: CGRect?
        let interactionSerial: Int
        /// The end of what was pasted: how the next dictation finds the same spot again in a field it can read.
        let tail: String
        let lastCharacter: Character
        let at: Date
    }
    private var recentPaste: RecentPaste?

    init() {
        PasteInteractionTracker.shared.start()
    }

    private func rememberedPasteEnd(for target: PasteTargetSnapshot, now: Date = Date()) -> Character? {
        guard let recent = recentPaste else { return nil }
        var sameField: Bool? = nil
        if let a = recent.element, let b = target.focusedElement { sameField = CFEqual(a, b) }
        var sameTitle: Bool? = nil
        if let title = recent.windowTitle, let current = Self.windowTitle(of: target.focusedElement) {
            sameTitle = title == current
        }
        guard Self.rememberedPasteApplies(
            recordedBundle: recent.bundleId, currentBundle: target.bundleId,
            age: now.timeIntervalSince(recent.at), sameField: sameField, sameWindowTitle: sameTitle,
            interactionSincePaste: PasteInteractionTracker.shared.serial != recent.interactionSerial,
            sameBox: Self.sameBox(recent.box, Self.box(of: target.focusedElement)),
            typedSincePaste: PasteInteractionTracker.shared.typedSincePaste) else { return nil }
        return recent.lastCharacter
    }

    /// The end of the last paste, when it went into this app a moment ago and no key was pressed since.
    private func rememberedTail(for target: PasteTargetSnapshot, now: Date = Date()) -> String? {
        guard let recent = recentPaste, recent.bundleId == target.bundleId, !PasteInteractionTracker.shared.typedSincePaste,
              now.timeIntervalSince(recent.at) <= Self.rememberedPasteWindow else { return nil }
        return recent.tail
    }

    private static func box(of element: AXUIElement?) -> CGRect? {
        guard let element, let position = AccessibilityBudget.copyAttribute(element, kAXPositionAttribute),
              let size = AccessibilityBudget.copyAttribute(element, kAXSizeAttribute),
              CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
        var box = CGRect.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &box.origin),
              AXValueGetValue(size as! AXValue, .cgSize, &box.size) else { return nil }
        return box
    }

    /// The same column of the same window. A chat box grows upwards with its text, so its height and top say nothing.
    static func sameBox(_ a: CGRect?, _ b: CGRect?) -> Bool? {
        guard let a, let b else { return nil }
        return abs(a.minX - b.minX) <= 2 && abs(a.width - b.width) <= 2
    }

    /// Title of the window that holds the element, nil when the app exposes none.
    private static func windowTitle(of element: AXUIElement?) -> String? {
        guard let element,
              let window = AccessibilityBudget.copyAttribute(element, kAXWindowAttribute),
              CFGetTypeID(window) == AXUIElementGetTypeID() else { return nil }
        return AccessibilityBudget.copyAttribute(window as! AXUIElement, kAXTitleAttribute) as? String
    }

    static func isSlowPasteApp(_ bundleID: String?) -> Bool {
        guard let id = bundleID?.lowercased() else { return true } // unknown: be safe (long window)
        return slowPasteAppHints.contains { id.contains($0) }
    }

    /// Pre-paste settle window: proceed at `floor` once the target is frontmost with a focused
    /// field, otherwise wait until `cap`. Slow (Electron/Chromium) apps keep a longer floor.
    static func prePasteWindow(slowApp: Bool) -> (floor: TimeInterval, cap: TimeInterval) {
        slowApp ? (0.08, 0.20) : (0.03, 0.08)
    }

    /// Shorter settle window when the target app already stayed frontmost through ASR + cleanup
    /// (Flow's non-activating overlay never stole focus), avoiding the 200 ms Electron cap.
    static func settleWindow(slowApp: Bool, alreadyFrontmost: Bool) -> (floor: TimeInterval, cap: TimeInterval) {
        guard alreadyFrontmost else { return prePasteWindow(slowApp: slowApp) }
        return slowApp ? (0.015, 0.045) : (0.010, 0.025)
    }

    static func pasteReadyToProceed(elapsed: TimeInterval, floor: TimeInterval, cap: TimeInterval,
                                    frontmostMatches: Bool, hasFocusedElement: Bool) -> Bool {
        if elapsed >= cap { return true }
        return elapsed >= floor && frontmostMatches && hasFocusedElement
    }

    /// Restore the saved clipboard only when it is still the one this paste wrote and the
    /// readback did not clearly fail. A user copy (or a newer paste) bumps changeCount, so
    /// their contents are never overwritten.
    static func shouldRestoreClipboard(mayRestore: Bool, currentChangeCount: Int, ownedCount: Int) -> Bool {
        mayRestore && currentChangeCount == ownedCount
    }

    // TWEAK: Delay before restoring original clipboard (seconds).
    private let clipboardRestoreDelay: TimeInterval = 0.6

    // TWEAK: Whether to restore the original clipboard after paste.
    private let shouldRestoreClipboard: Bool = false

    // TWEAK: Maximum clipboard content size to save/restore (bytes).
    private let maxClipboardSaveSize: Int = 50_000_000 // 50MB

    // Cache for AXIsProcessTrusted() — re-checked at most every 10s to avoid
    // OS daemon round-trips on every paste while preventing stale reads.
    private var cachedTrust: Bool? = nil
    private var trustCheckedAt: Date? = nil
    private var submissionGeneration = 0
    /// Bumped by Escape. A paste captures the value when it is issued and is dropped if it changes before
    /// the keystroke goes out. Pastes issued after the cancel are unaffected, so FIFO order is kept.
    private var cancelEpoch = 0

    /// Escape: every paste already issued and not yet dispatched is cancelled (sol/01 finding 6).
    func cancelPendingSubmission() {
        submissionGeneration &+= 1
        cancelEpoch &+= 1
    }

    /// True when this paste was cancelled after it was issued, or the caller's own gate says to stop.
    private func deliveryCancelled(since epoch: Int, _ mayDeliver: (() -> Bool)?) -> Bool {
        cancelEpoch != epoch || mayDeliver?() == false
    }

    // MARK: - Public API

    /// Paste at the current selection. Preformatted text keeps its casing and
    /// punctuation, while spacing at the live field boundary is resolved here.
    func pasteAtCursor(_ text: String, restoreClipboard: Bool = false, preFormatted: Bool = false,
                       expectedTarget: PasteTargetSnapshot? = nil, requireCapturedTarget: Bool = false,
                       submitAfterVerifiedPaste: Bool = false, maySubmit: (() -> Bool)? = nil,
                       mayDeliver: (() -> Bool)? = nil,
                       completion: ((PasteDispatchResult) -> Void)? = nil,
                       onDispatched: (() -> Void)? = nil,
                       onReadback: ((PasteVerdict) -> Void)? = nil,
                       onSettled: (() -> Void)? = nil,
                       onFailure: ((PasteFailure) -> Void)? = nil) {
        submissionGeneration &+= 1
        let submissionID = submissionGeneration
        guard !text.isEmpty else { completion?(.skipped); return }

        // A caller that owns the result can present its own recovery UI. Legacy
        // callers still get the existing notice, without putting the result in it.
        func notifyFailure(_ message: String, reason: PasteFailure = .unavailable) {
            if let onFailure {
                onFailure(reason)
            } else {
                NotificationCenter.default.post(name: .voiceError, object: nil,
                    userInfo: ["flowKind": "paste", "message": message])
            }
        }

        // When recording has a captured destination, refusing an unknown target
        // is safer than guessing which field the user intended.
        if requireCapturedTarget && (expectedTarget?.bundleId == nil || expectedTarget?.focusedElement == nil) {
            // Text is never lost: a paste that cannot land leaves the dictation on the clipboard.
            Self.keepForManualPaste(text)
            notifyFailure("Couldn't find the original field. Text copied so you can paste it.")
            completion?(.skipped)
            return
        }

        // Standardized paste-lifecycle logging. Grep for `[VOICE-PASTE]` to
        // reconstruct what happened on any given paste.
        let targetBundle = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "unknown"
        print("[VOICE-PASTE] start: textLength=\(text.count) target=\(targetBundle) preFormatted=\(preFormatted)")

        // SECURITY: never paste into a password field. macOS exposes the
        // subrole `AXSecureTextField` on focused secure inputs (1Password,
        // Keychain, login forms, sudo prompts). If we'd be pasting into one,
        // ABORT — write to clipboard only and toast the user. This MUST run
        // before we touch the system pasteboard so we don't poison it on
        // accident (we still write the polished text below so the user can
        // Cmd+V manually if they confirm they actually want it there).
        if isFocusedElementSecure() {
            Self.keepForManualPaste(text)
            print("[VOICE] ⚠️ refusing to paste into AXSecureTextField — text copied to clipboard")
            notifyFailure("Skipped password field. Text is on your clipboard.", reason: .secureField)
            completion?(.skipped)
            return
        }

        // Capture the intended application before scheduling the system-wide paste.
        let targetSnapshot = expectedTarget ?? currentPasteTargetSnapshot()

        let willUseCGEvent = isAccessibilityTrusted()
        let frontmostBundle = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let alreadyFrontmost = targetSnapshot.bundleId != nil && frontmostBundle == targetSnapshot.bundleId
        let window = Self.settleWindow(slowApp: Self.isSlowPasteApp(frontmostBundle),
                                       alreadyFrontmost: alreadyFrontmost)
        let pasteboard = NSPasteboard.general

        // All context-sensitive work (AX read, text adjustment, clipboard write, keystrokes)
        // happens inside the dispatch block. By the time this fires, the pre-paste delay has
        // elapsed and the target app's focus is settled — so AX reads return valid results.
        // Previously, the AX read ran immediately at call-time (before focus was restored),
        // returning nil and falling back to .afterTerminalWS (no space added). Moving it here
        // fixes back-to-back dictations that were jamming words together without spaces.
        let cancelEpochAtCall = cancelEpoch
        dispatchAfterPasteReady(window: window, targetBundleID: targetSnapshot.bundleId,
                                startedAt: CFAbsoluteTimeGetCurrent()) { [weak self] in
            guard let self else { notifyFailure("Couldn’t paste."); completion?(.failed); return }
            // Escape or a cancel during the delay stops this paste before the clipboard
            // or any keystroke changes (sol/01 finding 6). The session check is made here, not earlier.
            if self.deliveryCancelled(since: cancelEpochAtCall, mayDeliver) {
                print("[VOICE-PASTE] cancelled during the pre-paste delay — nothing pasted")
                completion?(.skipped)
                return
            }

            // A new AX element can represent the same editor in Electron. Keep
            // ordinary pastes in the original app and require exact field identity
            // when an automatic Enter command is verified below.
            func targetAppStillActive(preparedFor bundleId: String? = nil) -> Bool {
                let current = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
                return Self.canPasteInApp(captured: targetSnapshot.bundleId, current: current)
                    && Self.canPasteInApp(captured: bundleId, current: current)
            }
            func skipChangedApp() {
                self.pendingClipboardRestore = nil
                let copied = Self.keepForManualPaste(text, pasteboard: pasteboard)
                Telemetry.signal("paste.skipped", "target_app_changed")
                notifyFailure(copied ? "You switched apps. Dictation copied." : "You switched apps. Dictation is in history.",
                              reason: .appChanged)
                completion?(.skipped)
            }
            guard targetAppStillActive() else { skipChangedApp(); return }
            let liveTarget = self.currentPasteTargetSnapshot()
            if self.isSecureField(liveTarget.focusedElement) {
                Self.keepForManualPaste(text, pasteboard: pasteboard)
                notifyFailure("Skipped password field. Text is on your clipboard.", reason: .secureField)
                completion?(.skipped)
                return
            }

            // Read the live selection once for both spacing and paste verification.
            // A field/range captured at key-down can be stale by the time cleanup ends.
            var resolvedFieldValue = self.currentText(of: liveTarget).flatMap { $0.utf16.count <= 1_048_576 ? $0 : nil }
            var resolvedSelectionRange = self.selectedRange(of: liveTarget)
            let receiptValue = resolvedFieldValue
            let receiptRange = resolvedSelectionRange
            if resolvedFieldValue == nil, let sel = receiptRange,
               let bounded = self.boundedContext(of: liveTarget, selection: sel) {
                resolvedFieldValue = bounded.field
                resolvedSelectionRange = bounded.localSelection
            }
            if let field = resolvedFieldValue, let selection = resolvedSelectionRange, let element = liveTarget.focusedElement,
               AccessibilityBudget.copyAttribute(element, "ChromeAXNodeId", app: liveTarget.bundleId) != nil {
                resolvedSelectionRange = Self.webCaret(selection, in: field)
            }
            let tail = self.rememberedTail(for: liveTarget)
            if PasteInteractionTracker.shared.onNewLine, let field = resolvedFieldValue, let selection = resolvedSelectionRange,
               let line = Self.newLineEnd(selection, in: field) {
                resolvedFieldValue = line.field
                resolvedSelectionRange = line.selection
                Telemetry.signal("paste.join", "new_line")
            } else if let field = resolvedFieldValue, let selection = resolvedSelectionRange,
               let end = Self.pastedEnd(selection, in: field, tail: tail) {
                resolvedFieldValue = end.field
                resolvedSelectionRange = end.selection
                Telemetry.signal("paste.join", "end_found")
            } else {
                Telemetry.signal("paste.join", resolvedFieldValue == nil || resolvedSelectionRange == nil ? "unreadable" : "read",
                                 ["remembered": self.rememberedPasteEnd(for: liveTarget) != nil])
            }
            // What kind of field this is (one line, or paragraphs and lists), from its role and app.
            let fieldKind = self.fieldKind(of: liveTarget, value: resolvedFieldValue)
            let pasteText = Self.resolvedInsertion(text, field: resolvedFieldValue, selection: resolvedSelectionRange,
                                                   preFormatted: preFormatted, bundleID: liveTarget.bundleId,
                                                   rememberedEnd: self.rememberedPasteEnd(for: liveTarget),
                                                   fieldKind: fieldKind,
                                                   isProperNoun: Self.knownProperNoun)
            if fieldKind != .unknown || pasteText.contains(where: \.isNewline) {
                print("[VOICE-PASTE] field=\(fieldKind.rawValue) lines=\(pasteText.split(separator: "\n", omittingEmptySubsequences: false).count)")
            }
            guard !pasteText.isEmpty else {
                Self.keepForManualPaste(text, pasteboard: pasteboard)
                notifyFailure("Couldn’t paste. Text is on your clipboard."); completion?(.skipped); return
            }
            let originalFieldMatches = Self.samePasteField(targetSnapshot, liveTarget)

            // A prior Flow paste may restore the clipboard during our delay.
            // Save what the user actually has when this paste takes ownership.
            let originalChangeCount = pasteboard.changeCount
            let savedContents = restoreClipboard
                ? self.clipboardToRestore(pasteboard, changeCount: originalChangeCount) : nil
            guard targetAppStillActive() else { skipChangedApp(); return }
            if restoreClipboard && (pasteboard.changeCount != originalChangeCount || savedContents == nil) {
                Telemetry.signal("paste.skipped", "clipboard_snapshot_unavailable")
                Self.keepForManualPaste(text, pasteboard: pasteboard)
                notifyFailure("Couldn’t paste. Text is on your clipboard.")
                completion?(.skipped)
                return
            }
            let wroteText = DictationPasteboard.write(pasteText, to: pasteboard)
            let ownedChangeCount = pasteboard.changeCount
            func ownsWrittenClipboard() -> Bool {
                guard pasteboard.changeCount == ownedChangeCount,
                      let observed = pasteboard.string(forType: .string),
                      observed.utf16.elementsEqual(pasteText.utf16) else { return false }
                return pasteboard.changeCount == ownedChangeCount
            }
            func restoreIfOwned() {
                if let savedContents, ownsWrittenClipboard() {
                    self.restoreClipboard(pasteboard, from: savedContents)
                }
            }
            func skipWrittenPaste(_ message: String, detail: String, reason: PasteFailure = .unavailable) {
                // Leave the dictation on the clipboard (it is already there) unless someone else
                // wrote to it meanwhile; never put the old clipboard back over the only copy.
                if !ownsWrittenClipboard() && detail != "clipboard_changed" { Self.keepForManualPaste(text, pasteboard: pasteboard) }
                Telemetry.signal("paste.skipped", detail)
                notifyFailure(message, reason: reason)
                completion?(.skipped)
            }
            guard wroteText else {
                print("[VOICE-PASTE] result: failed reason=clipboard-write-failed")
                restoreIfOwned()
                Telemetry.signal("paste.failure", "clipboard_write_failed")
                notifyFailure("Paste failed — could not write to clipboard.")
                completion?(.failed)
                return
            }

            // Clipboard I/O can give another app time to change focus or claim
            // the clipboard. Recheck after writing, before sending any keys.
            if self.isFocusedElementSecure() {
                skipWrittenPaste("Skipped password field. Find your text in Recent Dictations.",
                                 detail: "secure_field", reason: .secureField)
                return
            }
            guard targetAppStillActive(preparedFor: liveTarget.bundleId) else {
                skipWrittenPaste("You switched apps. Dictation copied.", detail: "target_app_changed", reason: .appChanged)
                return
            }
            guard ownsWrittenClipboard() else {
                skipWrittenPaste("The clipboard changed. Dictation wasn’t pasted.", detail: "clipboard_changed")
                return
            }
            // Last cancellation check, immediately before the keystroke.
            if self.deliveryCancelled(since: cancelEpochAtCall, mayDeliver) {
                restoreIfOwned()
                Telemetry.signal("paste.skipped", "cancelled")
                completion?(.skipped)
                return
            }

            // Spacing travels with the text in one paste. A separate space key
            // can replace the selected text before the paste and leave a stray edit.
            let dispatched = willUseCGEvent ? self.simulatePaste() : self.pasteViaSystemEvents()
            // The keystroke is out. Sound and timing hang here via `onDispatched`; completion
            // also fires now, while the clipboard restore (0.6 s) runs in the background.
            if dispatched { onDispatched?() }
            if dispatched { Task { @MainActor in LandingGlow.shared.play(for: pasteText) } }
            if dispatched, let landedEnd = pasteText.last {
                // Remember where this paste ended, for the next dictation in the same field.
                self.recentPaste = RecentPaste(bundleId: liveTarget.bundleId, element: liveTarget.focusedElement,
                                               windowTitle: Self.windowTitle(of: liveTarget.focusedElement),
                                               box: Self.box(of: liveTarget.focusedElement),
                                               interactionSerial: PasteInteractionTracker.shared.serial,
                                               tail: String(pasteText.suffix(48)), lastCharacter: landedEnd, at: Date())
                PasteInteractionTracker.shared.watchTyping()
            }
            // It still runs in the background and only touches the pasteboard when our text is still there
            // (`shouldRestoreClipboard`), so a user copy or a newer paste in that window is never overwritten; a
            // newer paste reuses the saved contents via `clipboardToRestore` while the restore is pending.
            if dispatched {
                var finalReadback: PasteVerdict?
                if let savedContents {
                    self.scheduleClipboardRestore(pasteboard, from: savedContents, ownedCount: ownedChangeCount,
                                                  delay: self.clipboardRestoreDelay,
                                                  undecided: { finalReadback == nil },
                                                  mayRestore: { finalReadback != .notLanded })
                    // Put the user's clipboard back unless the paste clearly failed. The text is still in Recent
                    // Dictations.
                }
                if let onSettled {
                    self.whenWordsAreIn(before: PasteFieldLook(value: receiptValue, caret: receiptRange, sameTarget: true),
                                        expected: liveTarget, inserted: pasteText, range: receiptRange, since: Date(), then: onSettled)
                }
                // The readback may type the text once, or paste it once more, if it clearly did not land.
                self.readBackPaste(before: PasteFieldLook(value: receiptValue, caret: receiptRange, sameTarget: true),
                    expected: liveTarget, inserted: pasteText, range: receiptRange,
                    firstVerdict: nil, editableAtPaste: self.isEditableTextElement(liveTarget.focusedElement),
                    mayType: { [weak self] in
                        self?.submissionGeneration == submissionID && mayDeliver?() != false
                            && targetAppStillActive(preparedFor: liveTarget.bundleId)
                    }, pasteAgain: { [weak self] in
                        guard let self, ownsWrittenClipboard() else { return false }
                        return willUseCGEvent ? self.simulatePaste() : self.pasteViaSystemEvents()
                    }, onVerdict: {
                        finalReadback = $0
                        onReadback?(originalFieldMatches ? $0 : .unknown)
                    }, onFailure: {
                        // Recovery already lives on the clipboard while this paste owns it.
                        // A late readback must not overwrite the next paste or a user's copy.
                        if ownsWrittenClipboard() {
                            notifyFailure("Copied — press ⌘V", reason: .notConfirmed)
                        } else {
                            notifyFailure("Dictation wasn’t confirmed. Find it in Recent Dictations.")
                        }
                    })
            } else {
                Self.keepForManualPaste(text, pasteboard: pasteboard)
                onReadback?(.unknown)
                notifyFailure("Copied — press ⌘V", reason: .notConfirmed)
            }
            if submitAfterVerifiedPaste {
                if dispatched, originalFieldMatches, let original = receiptValue, let range = receiptRange {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                        guard let self else { return }
                        let now = self.currentPasteTargetSnapshot()
                        let sameTarget = Self.samePasteField(targetSnapshot, now)
                        guard self.submissionGeneration == submissionID, maySubmit?() == true, !self.isFocusedElementSecure(),
                              let observed = self.currentText(of: now), let caret = self.selectedRange(of: now),
                              TrailingPressEnter.insertionVerified(original: original, replacedRange: range,
                                  inserted: pasteText, observed: observed, caret: caret, sameTarget: sameTarget),
                              let down = CGEvent(keyboardEventSource: self.makeIsolatedEventSource(), virtualKey: 36, keyDown: true),
                              let up = CGEvent(keyboardEventSource: self.makeIsolatedEventSource(), virtualKey: 36, keyDown: false) else {
                            NotificationCenter.default.post(name: .voiceError, object: nil,
                                userInfo: ["flowKind": "paste", "message": "Enter skipped. Check the text before sending."])
                            return
                        }
                        down.post(tap: .cghidEventTap)
                        up.post(tap: .cghidEventTap)
                    }
                } else {
                    NotificationCenter.default.post(name: .voiceError, object: nil,
                        userInfo: ["flowKind": "paste", "message": "Enter skipped because the field could not be verified."])
                }
            }
            // Sending an event is not proof that the target accepted it; `.eventSent` only
            // means dispatched. Completion fires now so the dictation is done and the next
            // paste can proceed while any clipboard restore finishes in the background.
            completion?(dispatched ? .eventSent : .failed)
        }
    }

    /// Wait for the target app to be frontmost with a focused field (at least `floor`, at most
    /// `cap`), then run the paste. The checks inside the block still refuse a changed app, a
    /// secure field or a user copy at the last moment.
    private func dispatchAfterPasteReady(window: (floor: TimeInterval, cap: TimeInterval), targetBundleID: String?,
                                         startedAt: CFAbsoluteTime, block: @escaping () -> Void) {
        let elapsed = CFAbsoluteTimeGetCurrent() - startedAt
        let frontmost = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let matches = targetBundleID == nil || frontmost == targetBundleID
        let focused = elapsed >= window.floor && matches
            && currentPasteTargetSnapshot().focusedElement != nil
        if Self.pasteReadyToProceed(elapsed: elapsed, floor: window.floor, cap: window.cap,
                                    frontmostMatches: matches, hasFocusedElement: focused) {
            block()
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.01) { [weak self] in
            self?.dispatchAfterPasteReady(window: window, targetBundleID: targetBundleID,
                                          startedAt: startedAt, block: block)
        }
    }

    static func canPasteInApp(captured: String?, current: String?) -> Bool {
        captured == nil || current == captured
    }

    /// A dictation that could not be pasted stays on the clipboard so Cmd-V still works
    /// (it is also in history). This wins over keeping the user's old clipboard.
    @discardableResult
    static func keepForManualPaste(_ text: String, pasteboard: NSPasteboard = .general) -> Bool {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        if pasteboard.string(forType: .string) == text { return true }
        return DictationPasteboard.write(text, to: pasteboard)
    }

    /// Which app a dictation goes to. Flow's own windows never count as the new target.
    static func targetForDelivery(started: PasteTargetSnapshot?, stopped: PasteTargetSnapshot?,
                                  ownBundleID: String? = Bundle.main.bundleIdentifier) -> PasteTargetSnapshot? {
        guard let stopped, let stoppedApp = stopped.bundleId, stoppedApp != ownBundleID else { return started }
        guard let started, let startedApp = started.bundleId else { return stopped }
        return startedApp == stoppedApp ? started : stopped
    }

    static func targetWithDrawings(started: PasteTargetSnapshot?, stopped: PasteTargetSnapshot?, front: String?) -> PasteTargetSnapshot? {
        guard let front, let app = started?.bundleId, app == front, stopped?.bundleId != front else { return stopped }
        return started
    }

    private static func samePasteField(_ first: PasteTargetSnapshot, _ second: PasteTargetSnapshot) -> Bool {
        guard let bundleID = first.bundleId, bundleID == second.bundleId,
              let a = first.focusedElement, let b = second.focusedElement else { return false }
        return CFEqual(a, b)
    }

    /// Paste with the TextFormatter applied first.
    func pasteFormatted(_ text: String, formatter: TextFormatter, restoreClipboard: Bool = false) {
        let formatted = formatter.format(text)
        pasteAtCursor(formatted, restoreClipboard: restoreClipboard)
    }

    // MARK: - Field kind

    /// The focused field's kind from its Accessibility role (one budgeted read), its value and the app.
    /// Secure fields never get here (the paste refuses them first).
    func fieldKind(of target: PasteTargetSnapshot, value: String?) -> PasteFieldKind {
        var role: String?
        if let element = target.focusedElement, isAccessibilityTrusted() {
            role = AccessibilityBudget.copyAttribute(element, kAXRoleAttribute, app: target.bundleId) as? String
        }
        return PasteFieldContext.kind(PasteFieldTraits(role: role, bundleID: target.bundleId,
                                                       valueHasLineBreak: value?.contains(where: \.isNewline) ?? false))
    }

    static func knownProperNoun(_ word: String) -> Bool {
        guard word.count > 1 else { return false }
        return ProperNounVocabulary.current().contains(word)
    }

    /// An Opt+1 result shaped for the field it replaces text in (see `PasteFieldContext.replacement`).
    func replacementForSelection(_ candidate: String, selection: SelectionSnapshot) -> String {
        let value = selection.fullText.isEmpty ? selection.text : selection.fullText
        let kind = fieldKind(of: selection.target, value: value)
        return PasteFieldContext.replacement(candidate, original: selection.polishText, kind: kind,
                                             context: selection.context, isProperNoun: Self.knownProperNoun)
    }

    // MARK: - Cursor context reading

    /// Sample the text before the actual selection at recording start.
    func sampleFieldContextBeforeCursor(length: Int = 24) -> String? {
        let target = currentPasteTargetSnapshot()
        guard let element = target.focusedElement, !isSecureField(element) else { return nil }
        guard let range = selectedRange(of: target) else {
            return currentText(of: target) == "" ? "" : nil
        }
        let readLength = min(max(0, length), range.location)
        guard readLength > 0 else { return "" }

        var before = CFRange(location: range.location - readLength, length: readLength)
        if let rangeValue = AXValueCreate(.cfRange, &before) {
            var value: CFTypeRef?
            if AXUIElementCopyParameterizedAttributeValue(element,
                kAXStringForRangeParameterizedAttribute as CFString, rangeValue, &value) == .success,
                let text = value as? String {
                return text
            }
        }
        guard let value = currentText(of: target), let edit = Range(range, in: value) else { return nil }
        return String(value[..<edit.lowerBound].suffix(readLength))
    }

    // MARK: - Spacing at the live edit boundary

    /// `rememberedEnd`: the last character Flow itself pasted into this app and field, used only when the field or
    /// caret cannot be read (no readback, e.g. Electron).
    ///
    /// `fieldKind` shapes the text for the field first (`PasteFieldContext.adapt`): one line in a single-line field,
    /// tidy paragraphs and lists elsewhere. `isProperNoun` keeps a known name's capital when the dictation continues
    /// a sentence.
    func returnForDrawings(started: PasteTargetSnapshot?) async {
        guard AXIsProcessTrusted(), let home = started?.bundleId, isEditableTextElement(started?.focusedElement),
              NSWorkspace.shared.frontmostApplication?.bundleIdentifier != home,
              !isEditableTextElement(currentPasteTargetSnapshot().focusedElement), !isFocusedElementSecure(),
              let app = NSRunningApplication.runningApplications(withBundleIdentifier: home).first, !app.isTerminated else { return }
        app.activate()
        for _ in 0..<20 {
            try? await Task.sleep(for: .milliseconds(50))
            if NSWorkspace.shared.frontmostApplication?.bundleIdentifier == home { break }
        }
        // The window's own field needs a moment to have the keyboard again.
        try? await Task.sleep(for: .milliseconds(150))
        Telemetry.signal("draw.returned", NSWorkspace.shared.frontmostApplication?.bundleIdentifier == home ? "ok" : "refused")
    }

    /// A caret that sits short of the end by no more than the number of line breaks in the text is at the end.
    static func webCaret(_ selection: NSRange, in field: String) -> NSRange {
        let ns = field as NSString
        let breaks = field.utf16.filter { $0 == 10 || $0 == 13 }.count
        let end = ns.length - field.utf16.reversed().prefix(while: { $0 == 10 || $0 == 13 }).count
        let missing = end - selection.location
        guard selection.length == 0, selection.location >= 0, missing > 0, missing <= breaks,
              !ns.substring(with: NSRange(location: selection.location, length: missing)).contains(where: \.isNewline) else { return selection }
        return NSRange(location: end, length: 0)
    }

    static func newLineEnd(_ selection: NSRange, in field: String) -> (field: String, selection: NSRange)? {
        let words = String(field.reversed().drop(while: \.isNewline).reversed())
        let end = words.utf16.count
        let breaks = field.utf16.filter { $0 == 10 || $0 == 13 }.count
        guard selection.length == 0, end > 0, selection.location >= end - breaks else { return nil }
        return (words + "\n", NSRange(location: end + 1, length: 0))
    }

    /// The spot right after the last paste, in a field that still ends with it. Web editors report the caret a few
    /// characters short, or after a line break of their own that is not in the text. `nil` when the text ends
    /// differently or the caret is really somewhere else.
    static func pastedEnd(_ selection: NSRange, in field: String, tail: String?) -> (field: String, selection: NSRange)? {
        guard let tail, selection.length == 0, selection.location >= 0 else { return nil }
        let trimmed = String(field.reversed().drop(while: \.isNewline).reversed())
        // Line breaks inside the text come back in different numbers, so only the words are compared.
        let words = { (value: String) in String(value.filter { !$0.isWhitespace }.suffix(24)) }
        let wanted = words(tail)
        guard wanted.count >= 3, words(String(trimmed.suffix(200))).hasSuffix(wanted) else { return nil }
        let end = trimmed.utf16.count
        let extra = field.utf16.count - end
        let breaks = trimmed.utf16.filter { $0 == 10 || $0 == 13 }.count
        guard selection.location >= end - breaks - 8, extra <= 1 || selection.location <= end else { return nil }
        return (trimmed, NSRange(location: end, length: 0))
    }

    static func resolvedInsertion(_ text: String, field: String?, selection: NSRange?,
                                  preFormatted: Bool, bundleID: String?, rememberedEnd: Character? = nil,
                                  fieldKind: PasteFieldKind = .unknown,
                                  isProperNoun: (String) -> Bool = { _ in false }) -> String {
        let code = bundleID.map(isCodeEditor(bundleID:)) ?? false
        let messaging = bundleID.map(isMessagingApp(bundleID:)) ?? false
        let shaped = PasteFieldContext.adapt(text, kind: fieldKind, code: code)
        func isHorizontalSpace(_ c: Character) -> Bool { c.isWhitespace && !c.isNewline && c != "\t" }
        func trimHorizontalSpaces(_ s: String) -> String {
            let lead = s.drop(while: isHorizontalSpace)
            return String(lead.reversed().drop(while: isHorizontalSpace).reversed())
        }
        func hasAbbreviationEnding(_ s: String) -> Bool {
            guard let token = s.split(whereSeparator: \.isWhitespace).last else { return false }
            let pieces = token.split(separator: ".", omittingEmptySubsequences: false)
            if pieces.count >= 3, pieces.last?.isEmpty == true,
               pieces.dropLast().allSatisfy({ $0.count == 1 && $0.first?.isLetter == true }) { return true }
            if pieces.count == 2, pieces.last?.isEmpty == true,
               pieces.first?.count == 1, pieces.first?.first?.isUppercase == true { return true }
            return ["mr.", "mrs.", "ms.", "dr.", "prof.", "sr.", "jr.", "etc.", "vs."].contains(token.lowercased())
        }
        func withoutFinalPeriod(_ value: String) -> String {
            value.hasSuffix(".") && !value.hasSuffix("..") && !value.hasSuffix("\u{2026}") && !hasAbbreviationEnding(value)
                ? String(value.dropLast()) : value
        }
        /// Several sentences are a thought of their own: their last full stop stays.
        func hasInnerSentenceEnd(_ value: String) -> Bool {
            value.range(of: #"[.!?…]\s+\S"#, options: .regularExpression) != nil
        }
        func isOpeningDelimiter(_ ch: Character) -> Bool {
            let cat = ch.unicodeScalars.first?.properties.generalCategory
            return cat == .openPunctuation || cat == .initialPunctuation
        }
        func isClosingDelimiter(_ ch: Character) -> Bool {
            let cat = ch.unicodeScalars.first?.properties.generalCategory
            return cat == .closePunctuation || cat == .finalPunctuation
        }
        func isQuotationMark(_ ch: Character) -> Bool {
            ch.unicodeScalars.first?.properties.isQuotationMark == true
        }
        func isBlockLine(_ line: String) -> Bool {
            if PasteFieldContext.listItem(line) != nil { return true }
            return blockPrefixRegex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil
        }

        let edit = field.flatMap { value in
            selection.flatMap { Range($0, in: value) } ?? (value.isEmpty ? value.startIndex..<value.endIndex : nil)
        }
        guard let field, let edit else {
            let trimmed = trimHorizontalSpaces(shaped)
            let base = !preFormatted && (code || messaging) && !trimmed.contains(where: \.isNewline)
                ? withoutFinalPeriod(trimmed) : trimmed
            return boundarySpaced(base, after: rememberedEnd, allowBlocks: !code)
        }

        let before = field[..<edit.lowerBound]
        let after = field[edit.upperBound...]
        let selected = field[edit]
        let left = before.last
        let right = after.first
        let connector = "-_@/\\"
        let sentenceEnd = ".!?…"

        var body = trimHorizontalSpaces(shaped)
        guard !body.isEmpty else { return body }

        let firstLine = String(body.prefix(while: { !$0.isNewline }))
        let lastNonEmptyLine = body.split(separator: "\n", omittingEmptySubsequences: true).last.map(String.init) ?? ""
        let startsList = !code && PasteFieldContext.listItem(firstLine) != nil
        let endsList = !code && PasteFieldContext.listItem(lastNonEmptyLine) != nil

        let beforeQuote = before.dropLast().last
        let afterQuote = after.dropFirst().first
        let leftOpensQuote = left.map(isQuotationMark) == true
            && (left.map(isOpeningDelimiter) == true || beforeQuote == nil || beforeQuote!.isWhitespace || isOpeningDelimiter(beforeQuote!))
        let rightClosesQuote = right.map(isQuotationMark) == true
            && (right.map(isClosingDelimiter) == true || afterQuote == nil || afterQuote!.isWhitespace || isClosingPunctuation(afterQuote!))

        func tokenCharacter(_ c: Character?) -> Bool {
            c.map { $0.isLetter || $0.isNumber || $0 == "_" } ?? false
        }
        func apostrophe(_ c: Character?) -> Bool { c == "'" || c == "’" }
        let insideContraction = (apostrophe(left) && tokenCharacter(before.dropLast().last) && tokenCharacter(selected.first ?? right))
            || (apostrophe(right) && tokenCharacter(after.dropFirst().first) && tokenCharacter(selected.last ?? left))
        let token = String(before.suffix(256).reversed().prefix(while: { !$0.isWhitespace }).reversed())
            + String(selected.prefix(256)) + String(after.prefix(256).prefix(while: { !$0.isWhitespace }))
        let insideLiteral = left.map { !$0.isWhitespace } == true
            && right.map { !$0.isWhitespace } == true
            && (token.contains("://") || token.contains("@"))

        let startsBlock = !code && !insideLiteral && !insideContraction && isBlockLine(firstLine)
        let endsBlock = !code && !insideLiteral && !insideContraction && isBlockLine(lastNonEmptyLine)

        let currentLineBefore = String(before.reversed().prefix(while: { !$0.isNewline }).reversed())
        let leftHasText = currentLineBefore.contains { !$0.isWhitespace }
        let rightHasText = after.prefix(while: { !$0.isNewline }).contains { !$0.isWhitespace }
        if startsList && !leftHasText && !currentLineBefore.isEmpty && body.contains("\n") {
            let lines = body.components(separatedBy: "\n")
            if let head = lines.first {
                let indented = [head] + lines.dropFirst().map { $0.isEmpty ? "" : currentLineBefore + $0 }
                body = indented.joined(separator: "\n")
            }
        }

        let proseCaretSplit = edit.isEmpty && !code && !insideLiteral && !insideContraction
            && (left?.isLowercase == true) && (right?.isLowercase == true)
            && (body.contains(where: \.isWhitespace) || body.first?.isLowercase == true)
        let joinsLeft = !proseCaretSplit && tokenCharacter(left) && tokenCharacter(selected.first ?? right)
        let joinsRight = !proseCaretSplit && tokenCharacter(right) && tokenCharacter(selected.last ?? left)

        let lastMeaningful = before.reversed()
            .drop(while: { isHorizontalSpace($0) || "”’'\")]}»›".contains($0) }).first
        let continuesSentence = lastMeaningful.map { !$0.isNewline && !sentenceEnd.contains($0) } ?? false
        if !preFormatted && !insideLiteral && !insideContraction {
            if !body.contains(where: \.isNewline) && !startsBlock && !endsBlock
                && (messaging || code || (continuesSentence && !hasInnerSentenceEnd(body))) {
                body = withoutFinalPeriod(body)
            }
            if edit.isEmpty && !joinsLeft && !startsBlock {
                if continuesSentence || (code && lastMeaningful != nil) {
                    if let first = body.first,
                       !PasteFieldContext.keepsCapital(body, isProperNoun: isProperNoun) {
                        body = first.lowercased() + body.dropFirst()
                    }
                } else if !code && !messaging && PasteFieldContext.capitalizableFirstWord(body),
                          let first = body.first {
                    body = first.uppercased() + body.dropFirst()
                }
            }
        }

        guard let first = body.first else { return body }
        if !endsBlock, let last = body.last, let right, ".,!?;:…".contains(right) {
            if right == last {
                let overlap = min(body.reversed().prefix(while: { $0 == last }).count,
                                  after.prefix(while: { $0 == last }).count)
                if overlap < body.count { body.removeLast(overlap) }
            } else if last == ".", ",;:".contains(right), !body.hasSuffix(".."), !hasAbbreviationEnding(body) {
                body.removeLast()
            }
        }
        guard let actualLast = body.last else { return body }
        func isClosingPunctuation(_ ch: Character) -> Bool {
            ".,!?;:%".contains(ch) || isClosingDelimiter(ch)
        }
        let prefix = left.map {
            !$0.isWhitespace && !first.isWhitespace && !isOpeningDelimiter($0) && !isClosingPunctuation(first)
                && !connector.contains($0) && !connector.contains(first) && !joinsLeft
                && !insideLiteral && !insideContraction && !leftOpensQuote
                && !(code && $0 == ".")
        } ?? false
        let suffix = right.map {
            !$0.isWhitespace && !actualLast.isWhitespace && !isOpeningDelimiter(actualLast) && !isClosingPunctuation($0)
                && !connector.contains(actualLast) && !connector.contains($0) && !joinsRight
                && !insideLiteral && !insideContraction && !rightClosesQuote
        } ?? false
        let leading = (startsBlock && leftHasText && !leftOpensQuote && !(body.first?.isNewline == true)) ? "\n" : (prefix ? " " : "")
        let trailing = (endsBlock && rightHasText && !rightClosesQuote && !(body.last?.isNewline == true)) ? "\n" : (suffix ? " " : "")
        return leading + body + trailing
    }

    private static let blockPrefixRegex = try! NSRegularExpression(
        pattern: #"^[ \t]*(?:(?:[-+*•>]|#{1,6}|[0-9]{1,3}[.)])[ \t]+|`{3,}|~{3,})"#)

    /// Pure rule for inserting after text Flow cannot read. A single space goes between an
    /// ending of sentence punctuation (. ! ? : ;) or a letter/digit and new text that starts with a
    /// letter or digit. Markdown blocks start on their own newline unless inside quotes.
    static func boundarySpaced(_ text: String, after previousEnd: Character?, allowBlocks: Bool = true) -> String {
        guard let previousEnd, let first = text.first else { return text }
        let isClosing = previousEnd.unicodeScalars.first?.properties.generalCategory
        let closesDelimiter = isClosing == .closePunctuation || isClosing == .finalPunctuation
        let isQuote = previousEnd.unicodeScalars.first?.properties.isQuotationMark == true
        let endsWordOrSentence = previousEnd.isLetter || previousEnd.isNumber
            || ".!?:;…\"".contains(previousEnd) || closesDelimiter
        let firstLine = String(text.prefix(while: { !$0.isNewline }))
        let startsBlock = PasteFieldContext.listItem(firstLine) != nil
            || blockPrefixRegex.firstMatch(in: firstLine, range: NSRange(firstLine.startIndex..., in: firstLine)) != nil
        if allowBlocks, endsWordOrSentence, !isQuote, startsBlock {
            return "\n" + text
        }
        guard endsWordOrSentence, !previousEnd.isWhitespace, !first.isWhitespace, !first.isPunctuation, !first.isSymbol else {
            return text
        }
        return " " + text
    }

    /// The remembered paste applies only within this window, in the same app.
    static let rememberedPasteWindow: TimeInterval = 600

    /// A pressed key ends it: the text may have been sent or changed.
    static func rememberedPasteApplies(recordedBundle: String?, currentBundle: String?, age: TimeInterval,
                                       sameField: Bool?, sameWindowTitle: Bool?, interactionSincePaste: Bool,
                                       sameBox: Bool? = nil, typedSincePaste: Bool = false) -> Bool {
        guard let recordedBundle, recordedBundle == currentBundle, age >= 0, age <= rememberedPasteWindow,
              !typedSincePaste else { return false }
        return sameField == true || (sameWindowTitle == true && (!interactionSincePaste || sameBox == true))
    }

    // MARK: - Messaging app detection

    // Bundle IDs and substrings for apps where trailing periods look wrong
    // (chat bubbles, comments). Keep the list narrow — false positives add
    // periods where they're wanted (email, document editors).
    private static let messagingBundleIds: Set<String> = [
        "com.apple.MobileSMS",          // Messages
        "com.tinyspeck.slackmacgap",    // Slack
        "com.discord.discord",           // Discord
        "com.hnc.Discord",
        "com.microsoft.teams",
        "com.microsoft.teams2",
        "com.whatsapp.desktop",
        "com.facebook.archon",          // Messenger
        "com.telegram.desktop",
        "ru.keepcoder.Telegram",
        "com.linear.app",
    ]

    static func isMessagingApp(bundleID id: String) -> Bool {
        if messagingBundleIds.contains(id) { return true }
        return id.contains("slack") || id.contains("discord") ||
               id.contains("telegram") || id.contains("whatsapp") ||
               id.contains("teams")
    }

    // Bundle IDs for code editors / terminals where dictation usually goes into
    // comments or shells — neither wants auto-capitalized sentences ending with periods.
    private static let codeEditorBundleIds: Set<String> = [
        "com.apple.dt.Xcode",
        "com.microsoft.VSCode",
        "com.todesktop.230313mzl4w4u92",  // Cursor
        "com.todesktop.230313mzl4w4u92.cursor",
        "com.apple.Terminal",
        "com.googlecode.iterm2",
        "co.zeit.hyper",
        "dev.warp.Warp-Stable",
        "com.jetbrains.intellij",
        "com.jetbrains.pycharm",
        "com.jetbrains.WebStorm",
        "com.jetbrains.AppCode",
        "com.jetbrains.goland",
        "com.sublimetext.4",
        "com.sublimetext.3",
        "com.github.atom",
        "com.panic.Nova",
        "com.zedindustries.zed",
    ]

    /// Detect the polish context for the frontmost app so the LLM polisher
    /// can bias its cleanup (or skip entirely for code).
    func currentPolishContext() -> LLMPolisher.PolishContext {
        Self.polishContext(forBundleID: NSWorkspace.shared.frontmostApplication?.bundleIdentifier)
    }

    /// Pure form of `currentPolishContext()` for a known bundle ID. Also used
    /// by the headless `--cleanup-prepare` / `--cleanup-run` replay.
    static func polishContext(forBundleID id: String?) -> LLMPolisher.PolishContext {
        guard let id else { return .default }
        if isCodeEditor(bundleID: id) { return .code }
        if isMessagingApp(bundleID: id) { return .messaging }
        let lower = id.lowercased()
        if lower.contains("mail") || lower.contains("spark") || lower.contains("outlook") {
            return .email
        }
        return .default
    }

    static func isCodeEditor(bundleID id: String) -> Bool {
        if codeEditorBundleIds.contains(id) { return true }
        let lower = id.lowercased()
        return lower.contains("xcode") || lower.contains("vscode") ||
               lower.contains("cursor") || lower.contains("terminal") ||
               lower.contains("iterm") || lower.contains("jetbrains") ||
               lower.contains("sublime") || lower.contains("zed")
    }

    // MARK: - Accessibility check (cached)

    private func isAccessibilityTrusted() -> Bool {
        let now = Date()
        if let cached = cachedTrust,
           let checkedAt = trustCheckedAt,
           now.timeIntervalSince(checkedAt) < 10 {
            return cached
        }
        let trusted = AXIsProcessTrusted()
        cachedTrust = trusted
        trustCheckedAt = now
        return trusted
    }

    // MARK: - Clipboard Save/Restore

    struct ClipboardContents: Equatable {
        var items: [[NSPasteboard.PasteboardType: Data]]
    }

    /// Every item and every type on the pasteboard, or nil when it is too large to put back.
    static func snapshotPasteboard(_ pasteboard: NSPasteboard, maxBytes: Int = 50_000_000) -> ClipboardContents? {
        var items: [[NSPasteboard.PasteboardType: Data]] = []
        var totalSize = 0
        for item in pasteboard.pasteboardItems ?? [] {
            var types: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types {
                // A promised or empty type must not make the whole dictation unpasteable.
                guard let data = item.data(forType: type) else { continue }
                totalSize += data.count
                guard totalSize <= maxBytes else { return nil }
                types[type] = data
            }
            items.append(types)
        }
        return ClipboardContents(items: items)
    }

    static func restorePasteboard(_ pasteboard: NSPasteboard, from saved: ClipboardContents) {
        pasteboard.clearContents()
        let items: [NSPasteboardItem] = saved.items.map { types in
            let item = NSPasteboardItem()
            for (type, data) in types { item.setData(data, forType: type) }
            return item
        }
        if !items.isEmpty { pasteboard.writeObjects(items) }
    }

    /// Reads a selection by asking the app to copy it, then puts the clipboard back exactly as it was.
    /// `prior` is what the user had before (taken by the caller). Nil when the app copied nothing,
    /// the selection was only whitespace, or the scope changed while waiting.
    /// Chromium and Electron may write in more than one step, so any change counts as the copy
    /// and the clipboard is given a moment to settle before it is read.
    static func copySelectionText(pasteboard pb: NSPasteboard, prior: ClipboardContents,
                                  timeout: TimeInterval = 0.6, settle: TimeInterval = 0.03,
                                  sendCopy: () -> Bool, stillInScope: () -> Bool = { true },
                                  sleep: (TimeInterval) -> Void = { usleep(useconds_t($0 * 1_000_000)) }) -> String? {
        let priorCount = pb.changeCount
        guard sendCopy() else { return nil }
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline, pb.changeCount == priorCount { sleep(0.01) }
        guard pb.changeCount != priorCount else { return nil }
        if settle > 0 { sleep(settle) }
        let copied = pb.string(forType: .string)
        let inScope = stillInScope()
        // The change was caused by this copy: always put the user's clipboard back.
        restorePasteboard(pb, from: prior)
        guard inScope, let copied, !copied.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return copied
    }

    private func clipboardToRestore(_ pasteboard: NSPasteboard, changeCount: Int) -> ClipboardContents? {
        if let pending = pendingClipboardRestore, pending.changeCount == changeCount {
            return pending.contents
        }
        return saveClipboard(pasteboard)
    }

    private func scheduleClipboardRestore(_ pasteboard: NSPasteboard, from saved: ClipboardContents,
                                          ownedCount: Int, delay: TimeInterval,
                                          undecided: @escaping () -> Bool = { false },
                                          mayRestore: @escaping () -> Bool = { true },
                                          onFinished: @escaping () -> Void = {}) {
        pendingClipboardRestore = (saved, ownedCount)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            // Not known yet whether the paste landed: the words stay on the clipboard until the last look.
            if undecided(), let self, pasteboard.changeCount == ownedCount {
                self.scheduleClipboardRestore(pasteboard, from: saved, ownedCount: ownedCount,
                                              delay: max(0.2, PasteReadback.lastLookDelay - delay + 0.1),
                                              undecided: undecided, mayRestore: mayRestore, onFinished: onFinished)
                return
            }
            // Runs whether the clipboard was restored, superseded, or the paste was abandoned.
            defer { onFinished() }
            guard let self else { return }
            if self.pendingClipboardRestore?.changeCount == ownedCount { self.pendingClipboardRestore = nil }
            guard Self.shouldRestoreClipboard(mayRestore: mayRestore(),
                                              currentChangeCount: pasteboard.changeCount,
                                              ownedCount: ownedCount) else { return }
            self.restoreClipboard(pasteboard, from: saved)
        }
    }

    private func saveClipboard(_ pasteboard: NSPasteboard) -> ClipboardContents? {
        Self.snapshotPasteboard(pasteboard, maxBytes: maxClipboardSaveSize)
    }

    private func restoreClipboard(_ pasteboard: NSPasteboard, from saved: ClipboardContents) {
        Self.restorePasteboard(pasteboard, from: saved)
    }

    // MARK: - Simulate Paste (Cmd+V)

    /// Build a CGEventSource that does NOT inherit the user's currently-held
    /// physical modifier flags. We use `.privateState` (fresh state pool not
    /// shared with the system input state) so when the user is still holding
    /// the hotkey's modifier keys at paste time, our synthesized Cmd+V is
    /// pure Cmd+V — not Cmd+Opt+V / Cmd+Fn+V / Cmd+Space etc. Without this,
    /// the global hotkey's release race produced phantom Cmd+Opt+V combos in
    /// apps like Chrome, Cursor, and any electron shell with a debug shortcut
    /// on those bindings. Also explicitly zero local-mod suppression flags so
    /// the OS doesn't merge held modifiers into our keystrokes.
    ///
    /// The private state pool and the explicit flags on each event already keep held modifiers out of our keystrokes.
    private func makeIsolatedEventSource() -> CGEventSource? { Self.isolatedEventSource() }

    static func isolatedEventSource() -> CGEventSource? {
        guard let src = CGEventSource(stateID: .privateState) else { return nil }
        src.localEventsSuppressionInterval = 0
        for state in [CGEventSuppressionState.eventSuppressionStateSuppressionInterval,
                      .eventSuppressionStateRemoteMouseDrag] {
            src.setLocalEventsFilterDuringSuppressionState(
                [.permitLocalMouseEvents, .permitLocalKeyboardEvents, .permitSystemDefinedEvents], state: state)
        }
        return src
    }

    /// One ⌘V for a Draw picture that is already on the clipboard. Never into a password field.
    func pressPasteForDrawing() -> Bool {
        guard AXIsProcessTrusted(), !isFocusedElementSecure() else { return false }
        return simulatePaste()
    }

    private func simulatePaste() -> Bool {
        let source = makeIsolatedEventSource()
        let keyDown = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: true)
        let keyUp   = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: false)
        guard let keyDown, let keyUp else { return false }
        keyDown.flags = .maskCommand
        keyUp.flags   = .maskCommand
        keyDown.post(tap: .cghidEventTap)
        keyUp.post(tap: .cghidEventTap)
        return true
    }

    /// Synthesize Cmd+Z to undo the most recent text insertion. Used by the
    /// optimistic-paste swap path: after pasting unpolished TextFormatter
    /// output, we Cmd+Z it and paste the polished version.
    /// Falls back to AppleScript when Accessibility isn't granted.
    /// Virtual key 6 = Z.
    func undoLastPaste() {
        if isAccessibilityTrusted() {
            let source = makeIsolatedEventSource()
            let keyDown = CGEvent(keyboardEventSource: source, virtualKey: 6, keyDown: true)
            let keyUp   = CGEvent(keyboardEventSource: source, virtualKey: 6, keyDown: false)
            keyDown?.flags = .maskCommand
            keyUp?.flags   = .maskCommand
            keyDown?.post(tap: .cghidEventTap)
            keyUp?.post(tap: .cghidEventTap)
        } else {
            let script = """
            tell application "System Events"
                keystroke "z" using command down
            end tell
            """
            if let appleScript = NSAppleScript(source: script) {
                var error: NSDictionary?
                appleScript.executeAndReturnError(&error)
                if let error = error {
                    print("[VOICE] AppleScript undo error: \(error)")
                }
            }
        }
    }

    /// AppleScript paste — requires Automation permission for System Events.
    /// When AppleScript fails (most commonly: user denied Automation
    /// permission for System Events, or Accessibility is also denied),
    /// we surface a `voiceError` toast — otherwise the user has no idea
    /// why their text didn't appear. The polished text is still on the
    /// clipboard, so Cmd+V manually still works.
    private func pasteViaSystemEvents() -> Bool {
        let script = """
        tell application "System Events"
            keystroke "v" using command down
        end tell
        """
        guard let appleScript = NSAppleScript(source: script) else {
            print("[VOICE-PASTE] result: failed reason=applescript-compile-failed")
            NotificationCenter.default.post(
                name: .voiceError,
                object: nil,
                userInfo: ["flowKind": "paste", "message": "Paste failed. Text copied — press Cmd+V to paste."]
            )
            return false
        }
        var error: NSDictionary?
        appleScript.executeAndReturnError(&error)
        if let error = error {
            print("[VOICE-PASTE] result: failed reason=applescript error=\(error)")
            NotificationCenter.default.post(
                name: .voiceError,
                object: nil,
                userInfo: ["flowKind": "paste", "message": "Paste failed (Automation permission missing?). Text copied — press Cmd+V to paste."]
            )
            return false
        }
        return true
    }

    // MARK: - Accessibility Permission

    // MARK: - Paste verification & secure-field detection

    /// Snapshot of (frontmost app bundle id, focused AX element identity)
    /// taken just before paste, so we can detect mid-flight focus loss.
    /// Exposed (not private) so the CorrectionLearner can re-read the same
    /// element's text value a few seconds after paste to detect user fixes.
    struct PasteTargetSnapshot {
        let bundleId: String?
        let focusedElement: AXUIElement?
    }

    /// Public snapshot of the current paste target. Call this right after a
    /// successful auto-paste so the learner can re-read the same element later.
    /// Mirrors `currentPasteTargetSnapshot()` (which is taken pre-paste); a
    /// post-paste sample is what we want for correction tracking because the
    /// focus is settled and the element identity matches what the user edits.
    func captureTargetSnapshot() -> PasteTargetSnapshot {
        return currentPasteTargetSnapshot()
    }

    /// Re-read the current full text value of a previously-snapshotted element
    /// via kAXValueAttribute. Returns nil when AX is not trusted, the snapshot
    /// has no element, or the element is stale / doesn't expose a string value.
    /// Reuses the exact attribute read used everywhere else in this file.
    func currentText(of snapshot: PasteTargetSnapshot) -> String? {
        guard AXIsProcessTrusted() else { return nil }
        guard let element = snapshot.focusedElement else { return nil }
        guard let text = AccessibilityBudget.copyAttribute(element, kAXValueAttribute, app: snapshot.bundleId) as? String else { return nil }
        return text
    }

    private func boundedContext(of snapshot: PasteTargetSnapshot, selection: NSRange) -> (field: String, localSelection: NSRange)? {
        guard AXIsProcessTrusted(), let element = snapshot.focusedElement,
              let countNumber = AccessibilityBudget.copyAttribute(element, kAXNumberOfCharactersAttribute, app: snapshot.bundleId) as? NSNumber,
              let window = SmartInsertion.contextRange(selection: selection, fieldLength: countNumber.intValue) else {
            return nil
        }
        var cfWindow = CFRange(location: window.location, length: window.length)
        guard let rangeValue = AXValueCreate(.cfRange, &cfWindow) else { return nil }
        var ref: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(
            element, kAXStringForRangeParameterizedAttribute as CFString, rangeValue, &ref
        ) == .success, let snippet = ref as? String,
              (snippet as NSString).length == window.length else { return nil }
        return (snippet, NSRange(location: selection.location - window.location, length: selection.length))
    }

    private func selectedRange(of snapshot: PasteTargetSnapshot) -> NSRange? {
        guard AXIsProcessTrusted(), let element = snapshot.focusedElement else { return nil }
        guard let ref = AccessibilityBudget.copyAttribute(element, kAXSelectedTextRangeAttribute, app: snapshot.bundleId),
              CFGetTypeID(ref) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(ref as! AXValue, .cfRange, &range), range.location >= 0, range.length >= 0 else { return nil }
        return NSRange(location: range.location, length: range.length)
    }

    private func currentPasteTargetSnapshot() -> PasteTargetSnapshot {
        let bundleId = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        var focused: AXUIElement? = nil
        if AXIsProcessTrusted() {
            let sys = AccessibilityBudget.bind(AXUIElementCreateSystemWide())
            if let r = AccessibilityBudget.copyAttribute(sys, kAXFocusedUIElementAttribute, app: bundleId) {
                focused = AccessibilityBudget.bind(r as! AXUIElement)
            }
        }
        return PasteTargetSnapshot(bundleId: bundleId, focusedElement: focused)
    }

    private func whenWordsAreIn(before: PasteFieldLook, expected: PasteTargetSnapshot, inserted: String, range: NSRange?,
                                since: Date, then: @escaping () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + PasteReadback.settleLook) { [weak self] in
            guard let self else { return then() }
            let now = self.currentPasteTargetSnapshot(), same = Self.samePasteField(expected, now)
            let after = PasteFieldLook(value: same ? self.currentText(of: now) : nil,
                                       caret: same ? self.selectedRange(of: now) : nil, sameTarget: same)
            let verdict = PasteReadback.verdict(before: before, after: after, inserted: inserted, replacing: range)
            if PasteReadback.clipboardFree(verdict, after: Date().timeIntervalSince(since)) { return then() }
            self.whenWordsAreIn(before: before, expected: expected, inserted: inserted, range: range, since: since, then: then)
        }
    }

    func borrowedClipboard() -> ClipboardContents? {
        pendingClipboardRestore.flatMap { $0.changeCount == NSPasteboard.general.changeCount ? $0.contents : nil }
    }

    /// A verified or unknown result inserts nothing.
    private func readBackPaste(before: PasteFieldLook, expected: PasteTargetSnapshot, inserted: String,
                               range: NSRange?, firstVerdict: PasteVerdict?, look: Int = 0, editableAtPaste: Bool,
                               mayType: @escaping () -> Bool, pasteAgain: (() -> Bool)?,
                               onVerdict: ((PasteVerdict) -> Void)?, onFailure: @escaping () -> Void) {
        let times = [0, PasteReadback.firstLookDelay, PasteReadback.secondLookDelay, PasteReadback.lastLookDelay,
                     PasteReadback.lastLookDelay + PasteReadback.repeatLookDelay]
        let delay = times[look + 1] - times[look]
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            let now = self.currentPasteTargetSnapshot()
            let sameTarget = Self.samePasteField(expected, now)
            // Focus moved away: another app, or no focused element any more. An element swap inside
            // the same app is not counted, since Electron re-wraps the same editor.
            let focusAway = now.bundleId != expected.bundleId || now.focusedElement == nil
            // Focus that is gone by the second look means the paste had nowhere to go.
            let lastLook = look >= 2 || (look == 1 && focusAway)
            let after = PasteFieldLook(value: sameTarget ? self.currentText(of: now) : nil,
                                       caret: sameTarget ? self.selectedRange(of: now) : nil, sameTarget: sameTarget)
            let verdict = PasteReadback.verdict(before: before, after: after, inserted: inserted, replacing: range)
            // Checked only when a typed fallback could actually run.
            let mayInsert = lastLook && pasteAgain != nil && firstVerdict == .notLanded && verdict == .notLanded
                && !self.isFocusedElementSecure() && mayType()
            let step = PasteReadback.nextStep(verdict: verdict, firstVerdict: firstVerdict,
                                              canType: mayInsert && PasteReadback.canType(inserted), canPaste: mayInsert, lastLook: lastLook)
            switch step {
            case .lookAgain:
                print("[VOICE-PASTE] readback: \(verdict) at look \(look + 1), looking again")
                // One look that was not "nothing changed" is enough to never type.
                let soFar = firstVerdict == nil || verdict != .notLanded ? verdict : firstVerdict
                self.readBackPaste(before: before, expected: expected, inserted: inserted, range: range,
                                   firstVerdict: soFar, look: look + 1, editableAtPaste: editableAtPaste, mayType: mayType,
                                   pasteAgain: pasteAgain, onVerdict: onVerdict, onFailure: onFailure)
            case .pasteOnce:
                let sent = pasteAgain?() ?? false
                print("[VOICE-PASTE] readback: not landed after every look; pasted once more ok=\(sent)")
                Telemetry.signal("paste.readback", "pasted_again", ["sent": sent, "chars": inserted.count])
                guard sent else { onVerdict?(.notLanded); onFailure(); return }
                self.readBackPaste(before: before, expected: expected, inserted: inserted, range: range,
                                   firstVerdict: .notLanded, look: 3, editableAtPaste: editableAtPaste, mayType: mayType,
                                   pasteAgain: nil, onVerdict: onVerdict, onFailure: onFailure)
            case .typeOnce:
                // Typing does not write the clipboard, so the restore timer is not affected.
                let typed = self.typeText(inserted)
                print("[VOICE-PASTE] readback: not landed after every look; typed once ok=\(typed)")
                Telemetry.signal("paste.readback", "typed_fallback", ["typed": typed, "chars": inserted.count])
                // A typed insertion is not verified, so nothing is learned from it.
                onVerdict?(.unknown)
                if !typed { onFailure() }
            case .finish(let final):
                print("[VOICE-PASTE] readback: \(final)")
                Telemetry.signal("paste.readback", "\(final)")
                onVerdict?(final)
                let appVerifiedBefore = PasteReadback.appHasVerified(bundleID: expected.bundleId)
                if final == .verified { PasteReadback.recordVerified(bundleID: expected.bundleId) }
                // Say so, once, only when the outcome is a likely failure (see needsCopiedNotice).
                let movedOn = look == 2 && focusAway && firstVerdict != .notLanded
                if !movedOn, PasteReadback.needsCopiedNotice(final: final, typed: false, editableAtPaste: editableAtPaste,
                                                   focusAway: focusAway, appVerifiedBefore: appVerifiedBefore) {
                    onFailure()
                }
            }
        }
    }

    /// Types text as keystrokes without the clipboard. Used once, as the fallback
    /// after a paste that clearly did not land. Returns false if an event could not be made.
    private func typeText(_ text: String) -> Bool {
        let source = makeIsolatedEventSource()
        for chunk in PasteReadback.typingChunks(text) {
            let units = Array(chunk.utf16)
            guard let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
                  let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) else { return false }
            down.flags = []
            up.flags = []
            down.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            up.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
        }
        return true
    }

    // MARK: - Selection Read / Replace

    /// Read the currently selected text from the frontmost app via AX API.
    /// Returns nil if nothing is selected, AX is unavailable, or the frontmost
    /// app doesn't expose selected text.
    func getSelectedText() -> String? {
        guard AXIsProcessTrusted() else {
            print("[VOICE-CP] getSelectedText: AX not trusted")
            return nil
        }
        guard let app = NSWorkspace.shared.frontmostApplication else {
            print("[VOICE-CP] getSelectedText: no frontmost app")
            return nil
        }
        print("[VOICE-CP] getSelectedText: app=\(app.bundleIdentifier ?? "?")")

        // Each AX read is budgeted: a slow app times out here and we take the Cmd+C fallback.
        let bundle = app.bundleIdentifier
        let axApp = AccessibilityBudget.bind(AXUIElementCreateApplication(app.processIdentifier))
        guard let focusedRef = AccessibilityBudget.copyAttribute(axApp, kAXFocusedUIElementAttribute, app: bundle) else {
            print("[VOICE-CP] getSelectedText: no focused element (AX empty or timed out)")
            return nil
        }
        let focused = AccessibilityBudget.bind(focusedRef as! AXUIElement)  // swiftlint:disable:this force_cast

        if let txt = AccessibilityBudget.copyAttribute(focused, kAXSelectedTextAttribute, app: bundle) as? String, !txt.isEmpty {
            print("[VOICE-CP] getSelectedText AX → \(txt.count) chars")
            return txt
        }
        print("[VOICE-CP] getSelectedText: AX returned empty — falling back to copy-via-Cmd+C")

        // Fallback: copy via Cmd+C then read clipboard.
        let pb = NSPasteboard.general
        let priorChangeCount = pb.changeCount
        guard let prior = saveClipboard(pb), pb.changeCount == priorChangeCount else { return nil }

        // Use isolated source so held hotkey modifiers don't pollute Cmd+C.
        let src = makeIsolatedEventSource()
        let cDown = CGEvent(keyboardEventSource: src, virtualKey: 8, keyDown: true)   // C = 8
        let cUp   = CGEvent(keyboardEventSource: src, virtualKey: 8, keyDown: false)
        cDown?.flags = .maskCommand
        cUp?.flags   = .maskCommand
        cDown?.post(tap: .cghidEventTap)
        cUp?.post(tap: .cghidEventTap)

        // Wait for clipboard to update (max 250ms, poll every 15ms).
        let deadline = Date().addingTimeInterval(0.25)
        while Date() < deadline {
            if pb.changeCount != priorChangeCount { break }
            usleep(15_000)
        }

        // If copy did not change the clipboard, never return stale content or
        // rewrite the pasteboard. Keep all original representations, not just text.
        let copiedChangeCount = pb.changeCount
        guard copiedChangeCount != priorChangeCount else { return nil }
        let copied = pb.string(forType: .string)
        let captured: String? = copied?.isEmpty == false ? copied : nil
        if pb.changeCount == copiedChangeCount {
            restoreClipboard(pb, from: prior)
        }

        print("[VOICE-CP] getSelectedText Cmd+C fallback → \(captured?.count ?? 0) chars")
        return captured
    }

    /// Replace the current selection in the frontmost app with newText.
    /// Writes newText to the clipboard, sends Cmd+V (paste-over-selection),
    /// then restores the prior clipboard contents after a short delay.
    ///
    /// Assumes the frontmost app has a text selection active — the selection
    /// will be replaced by the paste. If there is no selection the text is
    /// inserted at the cursor instead (standard paste behavior).
    struct SelectionSnapshot {
        let target: PasteTargetSnapshot
        let text: String
        let fullText: String
        let range: CFRange
        /// Copy-only selections have no verifiable replacement range.
        var viaCopy: Bool = false
        /// How the text was read, for telemetry: ax, ax_text, edit_menu or cmd_c.
        var method: String = "ax"
        /// The app process that held the selection, for the paste-over check.
        var pid: pid_t = 0
        /// Surrounding characters around the selection for mid-sentence casing & boundary spacing.
        var context: PasteFieldContext.SelectionContext = PasteFieldContext.SelectionContext()
        /// The app's own copy when it holds blank lines that Accessibility dropped (Chromium paragraph editors).
        var layoutText: String? = nil
        var polishText: String { layoutText ?? text }

        static func sliceContext(in fullText: String, nsRange: NSRange,
                                 source: PasteFieldContext.SelectionContext.Source) -> PasteFieldContext.SelectionContext {
            let ns = fullText as NSString
            let loc = max(0, min(nsRange.location, ns.length))
            let end = max(loc, min(NSMaxRange(nsRange), ns.length))
            let beforeLen = min(80, loc)
            let afterLen = min(40, ns.length - end)
            return PasteFieldContext.SelectionContext(
                before: ns.substring(with: NSRange(location: loc - beforeLen, length: beforeLen)),
                after: ns.substring(with: NSRange(location: end, length: afterLen)),
                source: source
            )
        }

        func expectedFullText(replacingWith text: String) -> String? {
            guard !viaCopy else { return nil }
            return PolishTransaction.expectedFullText(before: fullText,
                range: NSRange(location: range.location, length: range.length), replacement: text)
        }
    }

    func captureSelection() -> SelectionSnapshot? {
        let target = currentPasteTargetSnapshot()
        guard target.bundleId != nil, let element = target.focusedElement,
              !isFocusedElementSecure(), let fullText = currentText(of: target) else { return nil }
        guard let text = AccessibilityBudget.copyAttribute(element, kAXSelectedTextAttribute, app: target.bundleId) as? String,
              !text.isEmpty,
              let rangeRef = AccessibilityBudget.copyAttribute(element, kAXSelectedTextRangeAttribute, app: target.bundleId),
              CFGetTypeID(rangeRef) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(rangeRef as! AXValue, .cfRange, &range), range.length > 0 else { return nil }
        let utf16 = fullText as NSString
        guard range.location >= 0, range.location <= utf16.length,
              range.length <= utf16.length - range.location else { return nil }
        let atRange = utf16.substring(with: NSRange(location: range.location, length: range.length))
        // Electron and contenteditable editors may store a space as a no-break space, or a line break
        // differently, in the value than in the selected text. Same length and the same text otherwise:
        // the range still points at the selection (it used to fall to the unverifiable copy route).
        guard PasteFieldContext.selectionLinesUp(rangeText: atRange, selectedText: text) else {
            Telemetry.log("polish.selection_mismatch", properties: [
                "app": target.bundleId ?? "unknown", "sameLength": atRange.utf16.count == text.utf16.count,
                "comparableEqual": PasteFieldContext.comparable(atRange) == PasteFieldContext.comparable(text),
                "selectedUnits": text.utf16.count, "valueUnits": utf16.length,
                "selectedHasBreak": text.contains(where: \.isNewline)])
            return nil
        }
        let ctx = SelectionSnapshot.sliceContext(in: fullText, nsRange: NSRange(location: range.location, length: range.length),
                                                 source: .exact)
        return SelectionSnapshot(target: target, text: text, fullText: fullText, range: range, context: ctx)
    }

    static func selectionMatches(originalText: String, currentText: String, originalRange: CFRange, currentRange: CFRange, originalSelection: String, currentSelection: String) -> Bool {
        PasteFieldContext.sameFieldText(originalText, currentText) && originalRange.location == currentRange.location &&
            originalRange.length == currentRange.length && PasteFieldContext.selectionLinesUp(rangeText: originalSelection, selectedText: currentSelection)
    }

    /// Prefer Accessibility. Chrome, Electron and web editors often expose no selected text (or a
    /// value that does not line up with the range), so fall back to the app's own copy: first
    /// Edit > Copy, then a synthetic Cmd-C. Both put the whole clipboard back afterwards.
    func captureSelectionForPolish() -> SelectionSnapshot? {
        guard !fnSecureInputOn() else { return nil }
        if var viaAX = captureSelection() {
            if Self.flattensBlankLines(bundleID: viaAX.target.bundleId), viaAX.text.contains(where: \.isNewline),
               let menuScope = copySelectionScope(), let copied = copySelectionViaEditMenu(in: menuScope),
               let layout = PasteFieldContext.richerLayout(copied: copied, axText: viaAX.text) {
                viaAX.layoutText = layout
                Telemetry.log("polish.layout_from_copy", properties: ["app": viaAX.target.bundleId ?? "unknown"])
            }
            Telemetry.log("polish.selection_read", properties: ["method": "ax", "app": viaAX.target.bundleId ?? "unknown"])
            return viaAX
        }
        guard let read = readSelectionWithoutRange() else {
            Telemetry.log("polish.selection_read", properties: [
                "method": "none", "app": NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "unknown"])
            return nil
        }
        var ctx = PasteFieldContext.SelectionContext()
        if let fieldValue = currentText(of: read.target), fieldValue.utf16.count <= 65_536 {
            let hint = selectedRange(of: read.target)?.location
            if let located = PasteFieldContext.locateSelection(read.text, in: fieldValue, near: hint) {
                ctx = SelectionSnapshot.sliceContext(in: fieldValue, nsRange: located, source: .located)
            }
        }
        Telemetry.log("polish.selection_read", properties: ["method": read.method, "app": read.target.bundleId ?? "unknown"])
        return SelectionSnapshot(target: read.target, text: read.text, fullText: "",
                                 range: CFRange(location: -1, length: 0), viaCopy: true,
                                 method: read.method, pid: read.pid, context: ctx)
    }

    /// The frontmost app and its focused field, when it is safe to copy from. The field may be
    /// missing (Electron without an accessibility tree); a password field never qualifies.
    private func looseCopyScope() -> (target: PasteTargetSnapshot, pid: pid_t)? {
        guard AXIsProcessTrusted(), !fnSecureInputOn(),
              let front = NSWorkspace.shared.frontmostApplication, front.bundleIdentifier != nil,
              front.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return nil }
        let target = currentPasteTargetSnapshot()
        guard target.bundleId == front.bundleIdentifier, !isSecureField(target.focusedElement) else { return nil }
        // An explicit empty selection means there is nothing to copy (Cmd-C would copy a whole line in code editors).
        if target.focusedElement != nil, selectedRange(of: target)?.length == 0 { return nil }
        return (target, front.processIdentifier)
    }

    /// Selected text without a replacement range: the AX selected-text attribute on its own,
    /// then Edit > Copy, then Cmd-C. Multi-line Chromium/Electron selections try Edit > Copy first
    /// because kAXSelectedTextAttribute flattens `<br>` line breaks between DOM lines.
    private func readSelectionWithoutRange() -> (text: String, method: String, target: PasteTargetSnapshot, pid: pid_t)? {
        guard let scope = looseCopyScope() else { return nil }
        let axText: String? = scope.target.focusedElement.flatMap { element in
            guard let text = AccessibilityBudget.copyAttribute(element, kAXSelectedTextAttribute, app: scope.target.bundleId) as? String,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return text
        }
        let isBrowserOrElectron = scope.target.bundleId.map { id in
            PasteFieldContext.multiLineComposerBundles.contains(id)
                || Self.slowPasteAppHints.contains { id.lowercased().contains($0) }
        } ?? false
        if let axText {
            let fieldHasBreak = isBrowserOrElectron && (currentText(of: scope.target)?.contains(where: \.isNewline) ?? false)
            if isBrowserOrElectron && (axText.contains(where: \.isNewline) || fieldHasBreak),
               let menuScope = copySelectionScope(), let copied = copySelectionViaEditMenu(in: menuScope) {
                return (copied, "edit_menu", scope.target, scope.pid)
            }
            return (axText, "ax_text", scope.target, scope.pid)
        }
        // Code editors copy the whole line when nothing is selected; without a known non-empty
        // range there, a copy could polish (and paste over) text that was never selected.
        if let id = scope.target.bundleId, Self.isCodeEditor(bundleID: id),
           (selectedRange(of: scope.target)?.length ?? 0) == 0 { return nil }
        if let menuScope = copySelectionScope(), let copied = copySelectionViaEditMenu(in: menuScope) {
            return (copied, "edit_menu", scope.target, scope.pid)
        }
        if let copied = copySelectionViaKeystroke(pid: scope.pid) {
            return (copied, "cmd_c", scope.target, scope.pid)
        }
        return nil
    }

    /// Synthetic Cmd-C into the frontmost app. The clipboard is snapshotted first (every item and
    /// type) and restored exactly afterwards.
    private func copySelectionViaKeystroke(pid: pid_t) -> String? {
        let pb = NSPasteboard.general
        guard let prior = clipboardToRestore(pb, changeCount: pb.changeCount) else { return nil }
        let stillFront = { NSWorkspace.shared.frontmostApplication?.processIdentifier == pid && !fnSecureInputOn() }
        // Opt+1 fires on key-down, so Option is usually still held here, and some apps (Electron) then see
        // Opt-Cmd-C and copy nothing. Wait a moment for the keys to come up first.
        let released = Self.waitForModifiersUp(flags: { CGEventSource.flagsState(.hidSystemState) })
        if !released { print("[VOICE-CP] Cmd+C fallback: modifiers still held, sending anyway") }
        let text = Self.copySelectionText(pasteboard: pb, prior: prior, sendCopy: { [weak self] in
            guard let self, stillFront(),
                  let down = CGEvent(keyboardEventSource: self.makeIsolatedEventSource(), virtualKey: 8, keyDown: true),
                  let up = CGEvent(keyboardEventSource: self.makeIsolatedEventSource(), virtualKey: 8, keyDown: false) else { return false }
            down.flags = .maskCommand
            up.flags = .maskCommand
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
            return true
        }, stillInScope: stillFront)
        print("[VOICE-CP] polish selection Cmd+C fallback → \(text?.count ?? 0) chars")
        return text
    }

    /// True once Option, Shift, Control, Command and fn are all up, or false after `timeout`.
    static func waitForModifiersUp(timeout: TimeInterval = 0.4, flags: () -> CGEventFlags,
                                   sleep: (TimeInterval) -> Void = { usleep(useconds_t($0 * 1_000_000)) }) -> Bool {
        let held: CGEventFlags = [.maskAlternate, .maskShift, .maskControl, .maskCommand, .maskSecondaryFn]
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if flags().intersection(held).isEmpty { return true }
            if Date() >= deadline { return false }
            sleep(0.01)
        }
    }

    /// Paste-over for a selection read without a range (Chrome, Electron, web editors).
    /// The selection is read again first and must still be exactly the original text in the
    /// same app, so a click elsewhere during polish can never receive the text.
    func replaceUnverifiedSelection(with newText: String, expected: SelectionSnapshot) -> Bool {
        guard expected.viaCopy, !newText.isEmpty,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == expected.pid,
              let again = readSelectionWithoutRange(), again.pid == expected.pid,
              Self.sameSelectionText(expected.text, again.text),
              !isFocusedElementSecure() else { return false }
        submissionGeneration &+= 1
        let pb = NSPasteboard.general
        let initialCount = pb.changeCount
        guard let prior = clipboardToRestore(pb, changeCount: initialCount), pb.changeCount == initialCount,
              DictationPasteboard.write(newText, to: pb) else { return false }
        let ownedCount = pb.changeCount
        usleep(20_000)
        guard pb.changeCount == ownedCount,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == expected.pid,
              simulatePaste() else {
            if pb.changeCount == ownedCount { restoreClipboard(pb, from: prior) }
            return false
        }
        scheduleClipboardRestore(pb, from: prior, ownedCount: ownedCount, delay: 0.8)
        return true
    }

    /// Copy can normalise line endings and a trailing newline; compare without those.
    static func sameSelectionText(_ a: String, _ b: String) -> Bool {
        func norm(_ s: String) -> String {
            s.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
                .trimmingCharacters(in: .newlines)
        }
        return norm(a) == norm(b)
    }

    private struct CopySelectionScope {
        let target: PasteTargetSnapshot
        let app: AXUIElement
        let pid: pid_t
        let window: AXUIElement
    }

    private func copySelectionScope() -> CopySelectionScope? {
        guard AXIsProcessTrusted(), !fnSecureInputOn(),
              let front = NSWorkspace.shared.frontmostApplication, let bundleID = front.bundleIdentifier,
              front.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return nil }
        let target = currentPasteTargetSnapshot()
        guard target.bundleId == bundleID, !isSecureField(target.focusedElement) else { return nil }
        var fieldPID: pid_t = front.processIdentifier
        if let field = target.focusedElement {
            guard AXUIElementGetPid(field, &fieldPID) == .success, fieldPID == front.processIdentifier else { return nil }
        }
        let app = AccessibilityBudget.bind(AXUIElementCreateApplication(fieldPID))
        guard let windowRef = AccessibilityBudget.copyAttribute(app, kAXFocusedWindowAttribute, app: bundleID),
              CFGetTypeID(windowRef) == AXUIElementGetTypeID(),
              NSWorkspace.shared.frontmostApplication?.processIdentifier == fieldPID,
              !fnSecureInputOn() else { return nil }
        return CopySelectionScope(target: target, app: app, pid: fieldPID, window: windowRef as! AXUIElement)
    }

    private func copySelectionStillInScope(_ expected: CopySelectionScope) -> Bool {
        guard let current = copySelectionScope(), current.pid == expected.pid,
              CFEqual(current.window, expected.window) else { return false }
        return Self.sameOptionalField(current.target.focusedElement, expected.target.focusedElement, equal: { CFEqual($0, $1) })
    }

    /// Both missing (an Electron window without its web tree) counts as the same place; one missing does not.
    static func sameOptionalField<T>(_ a: T?, _ b: T?, equal: (T, T) -> Bool) -> Bool {
        switch (a, b) {
        case (nil, nil): return true
        case let (x?, y?): return equal(x, y)
        default: return false
        }
    }

    /// Copies the selection through the frontmost app's Edit > Copy item, reads it, then puts the clipboard
    /// back when this copy changed it. Returns nil when there is no such item, nothing was copied, or the
    /// clipboard could not be saved first (too large to restore), so an old clipboard is never reused.
    private func copySelectionViaEditMenu(in scope: CopySelectionScope) -> String? {
        let bundleId = scope.target.bundleId
        guard let barRef = AccessibilityBudget.copyAttribute(scope.app, kAXMenuBarAttribute, app: bundleId),
              CFGetTypeID(barRef) == AXUIElementGetTypeID(),
              let copyItem = Self.findMenuItem(in: AccessibilityBudget.bind(barRef as! AXUIElement), menuTitle: "Edit", itemTitle: "Copy", bundleId: bundleId),
              (AccessibilityBudget.copyAttribute(copyItem, kAXEnabledAttribute, app: bundleId) as? Bool) != false else { return nil }

        let pb = NSPasteboard.general
        let priorCount = pb.changeCount
        guard let prior = clipboardToRestore(pb, changeCount: priorCount),
              selectedRange(of: scope.target)?.length != 0,
              copySelectionStillInScope(scope),
              pb.changeCount == priorCount else { return nil }
        guard AXUIElementPerformAction(copyItem, kAXPressAction as CFString) == .success else { return nil }

        let deadline = ContinuousClock.now + .milliseconds(600)
        while ContinuousClock.now < deadline, pb.changeCount == priorCount { usleep(10_000) }
        guard pb.changeCount != priorCount else { return nil }
        // Chromium can write in two steps; let it settle before reading.
        usleep(30_000)
        let copied = pb.string(forType: .string)
        let inScope = copySelectionStillInScope(scope)
        restoreClipboard(pb, from: prior)
        guard inScope, let copied, !copied.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return copied
    }

    /// Walks menu bar > menu > item by title. Titles are matched exactly, as English app menus show them.
    private static func findMenuItem(in bar: AXUIElement, menuTitle: String, itemTitle: String, bundleId: String?) -> AXUIElement? {
        func title(_ element: AXUIElement) -> String? {
            AccessibilityBudget.copyAttribute(element, kAXTitleAttribute, app: bundleId) as? String
        }
        func children(_ element: AXUIElement) -> [AXUIElement] {
            AccessibilityBudget.copyAttribute(element, kAXChildrenAttribute, app: bundleId) as? [AXUIElement] ?? []
        }
        guard let menu = children(bar).first(where: { title($0) == menuTitle }),
              let submenu = children(menu).first else { return nil }
        return children(submenu).first(where: { title($0) == itemTitle })
    }

    /// Puts the Accessibility selection on `range` of the target's field. False when the field refuses it.
    func selectRange(_ range: CFRange, in target: PasteTargetSnapshot) -> Bool {
        let current = currentPasteTargetSnapshot()
        guard AXIsProcessTrusted(), current.bundleId == target.bundleId,
              let element = target.focusedElement, let focused = current.focusedElement, CFEqual(element, focused),
              !isFocusedElementSecure() else { return false }
        var value = range
        guard let axValue = AXValueCreate(.cfRange, &value) else { return false }
        return AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, axValue) == .success
    }

    /// Undo for an applied polish. Writes `original` back over `candidateRange`, but only when the field still
    /// holds exactly `expectedFullText` (what Flow wrote) and the same field has focus. Otherwise nothing changes.
    func restorePolish(target: PasteTargetSnapshot, original: String, candidate: String,
                       candidateRange: CFRange, expectedFullText: String) -> Bool {
        let now = currentPasteTargetSnapshot()
        guard now.bundleId == target.bundleId, let a = now.focusedElement, let b = target.focusedElement, CFEqual(a, b),
              let full = currentText(of: target),
              PolishTransaction.mayUndo(currentFullText: full, expectedAfterPolish: expectedFullText),
              selectRange(candidateRange, in: target) else { return false }
        let selection = SelectionSnapshot(target: target, text: candidate, fullText: expectedFullText, range: candidateRange)
        return replaceSelection(with: original, expected: selection)
    }

    /// The Accessibility route's check: same app, field, full text, range and selected text.
    private func axSelectionStillMatches(_ expected: SelectionSnapshot) -> Bool {
        guard !fnSecureInputOn(), let current = captureSelection(),
              current.target.bundleId == expected.target.bundleId,
              let a = current.target.focusedElement, let b = expected.target.focusedElement,
              CFEqual(a, b),
              Self.selectionMatches(originalText: expected.fullText, currentText: current.fullText,
                  originalRange: expected.range, currentRange: current.range,
                  originalSelection: expected.text, currentSelection: current.text) else { return false }
        return true
    }

    func canReviewPolishSelection(_ expected: SelectionSnapshot) -> Bool {
        !expected.viaCopy && axSelectionStillMatches(expected)
    }

    /// Read the original field even if the user switched apps while the paste settled.
    /// Check sooner in responsive editors and give slower editors time to apply the event.
    @MainActor
    func waitForPolishText(_ expectedFullText: String, in target: PasteTargetSnapshot) async -> Bool {
        await readBackPolishText(expectedFullText, in: target) != nil
    }

    /// The field's text once it holds `expectedFullText`, or nil. A paragraph editor reports blank lines one
    /// short through Accessibility, so a read that differs only in how many breaks sit together also counts.
    @MainActor
    func readBackPolishText(_ expectedFullText: String, in target: PasteTargetSnapshot) async -> String? {
        guard target.focusedElement != nil else { return nil }
        let clock = ContinuousClock()
        let started = clock.now
        let deadline = started.advanced(by: .milliseconds(500))
        for milliseconds in [35, 90, 170, 290, 450] {
            do { try await clock.sleep(until: started.advanced(by: .milliseconds(milliseconds))) }
            catch { return nil }
            guard !Task.isCancelled, clock.now < deadline else { return nil }
            if let current = currentText(of: target), PasteFieldContext.sameIgnoringBlankLines(current, expectedFullText) {
                return current
            }
        }
        return nil
    }

    /// Web and Electron editors whose Accessibility text drops empty paragraphs (Chromium).
    static func flattensBlankLines(bundleID: String?) -> Bool {
        guard let id = bundleID, !id.hasPrefix("com.apple.") else { return false }
        let lower = id.lowercased()
        return PasteFieldContext.multiLineComposerBundles.contains(id) || slowPasteAppHints.contains { lower.contains($0) }
    }

    /// After a paste over a selection read without a range (Electron, Chrome): true once the field's value
    /// holds the new text, false when the value stayed readable and still holds only the old text, nil when
    /// the field cannot be read. Spaces and line breaks are compared the way the editor may store them.
    @MainActor
    func waitForPastedText(_ text: String, replacing original: String, in target: PasteTargetSnapshot) async -> Bool? {
        guard target.focusedElement != nil else { return nil }
        let wanted = PasteFieldContext.comparable(text).trimmingCharacters(in: .whitespacesAndNewlines)
        let old = PasteFieldContext.comparable(original).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !wanted.isEmpty else { return nil }
        let clock = ContinuousClock()
        let started = clock.now
        var lastRead: String?
        for milliseconds in [60, 150, 300, 450] {
            do { try await clock.sleep(until: started.advanced(by: .milliseconds(milliseconds))) } catch { return nil }
            guard !Task.isCancelled else { return nil }
            guard let value = currentText(of: target) else { continue }
            let comparable = PasteFieldContext.comparable(value)
            if comparable.contains(wanted) { return true }
            lastRead = comparable
        }
        guard let lastRead, !old.isEmpty, !wanted.contains(old) else { return nil }
        return lastRead.contains(old) ? false : nil
    }

    func replaceSelection(with newText: String, expected: SelectionSnapshot) -> Bool {
        guard !expected.viaCopy, axSelectionStillMatches(expected), !isFocusedElementSecure() else { return false }
        // A newer edit supersedes delayed typing fallback or automatic Enter from dictation.
        submissionGeneration &+= 1
        print("[VOICE-CP] replaceSelection: \(newText.count) chars")
        let pb = NSPasteboard.general
        let initialCount = pb.changeCount
        guard let prior = clipboardToRestore(pb, changeCount: initialCount),
              pb.changeCount == initialCount else { return false }
        let clearedCount = pb.clearContents()
        guard pb.setString(newText, forType: .string) else {
            if pb.changeCount == clearedCount { restoreClipboard(pb, from: prior) }
            return false
        }
        let ownedCount = pb.changeCount

        // Tiny delay so target app's run loop sees the new pasteboard before Cmd+V.
        usleep(20_000)

        let stillSame = axSelectionStillMatches(expected)
        guard pb.string(forType: .string) == newText, pb.changeCount == ownedCount else { return false }
        guard stillSame else {
            if pb.changeCount == ownedCount { restoreClipboard(pb, from: prior) }
            return false
        }

        // Use isolated source so held hotkey modifiers don't pollute Cmd+V.
        let src = makeIsolatedEventSource()
        guard let vDown = CGEvent(keyboardEventSource: src, virtualKey: 9, keyDown: true),
              let vUp = CGEvent(keyboardEventSource: src, virtualKey: 9, keyDown: false),
              Self.canPasteInApp(captured: expected.target.bundleId,
                                 current: NSWorkspace.shared.frontmostApplication?.bundleIdentifier),
              pb.changeCount == ownedCount else {
            if pb.changeCount == ownedCount { restoreClipboard(pb, from: prior) }
            return false
        }
        vDown.flags = .maskCommand
        vUp.flags   = .maskCommand
        vDown.post(tap: .cghidEventTap)
        vUp.post(tap: .cghidEventTap)

        scheduleClipboardRestore(pb, from: prior, ownedCount: ownedCount, delay: 0.8)
        return true // Event dispatched, not proof the application accepted it.
    }

    /// Returns true when the currently focused AX element is a secure text
    /// input (password field). Uses kAXSubroleAttribute — value
    /// `AXSecureTextField` is the standard macOS marker. When AX isn't
    /// trusted we conservatively return false (can't tell, don't block).
    func isFocusedElementSecure() -> Bool {
        guard AXIsProcessTrusted() else { return false }
        return isSecureField(currentPasteTargetSnapshot().focusedElement)
    }

    func editableTargetNow() -> PasteTargetSnapshot? {
        let now = currentPasteTargetSnapshot()
        guard isEditableTextElement(now.focusedElement), !isSecureField(now.focusedElement) else { return nil }
        return now
    }

    /// Whether a focused element takes typed text: a text role, or a settable value or selection.
    /// Used before a paste in apps whose readback never works (Electron, T3 Code and similar).
    private func isEditableTextElement(_ element: AXUIElement?) -> Bool {
        guard let element else { return false }
        let textRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"]
        if let role = AccessibilityBudget.copyAttribute(element, kAXRoleAttribute) as? String,
           textRoles.contains(role) { return true }
        for attribute in [kAXValueAttribute, kAXSelectedTextRangeAttribute] {
            var settable = DarwinBoolean(false)
            if AXUIElementIsAttributeSettable(element, attribute as CFString, &settable) == .success,
               settable.boolValue { return true }
        }
        return false
    }

    private func isSecureField(_ element: AXUIElement?) -> Bool {
        guard let element else { return false }
        // Check subrole first — that's where AXSecureTextField appears.
        if let subrole = AccessibilityBudget.copyAttribute(element, kAXSubroleAttribute) as? String,
           subrole == (kAXSecureTextFieldSubrole as String) {
            return true
        }
        // Some Electron / web apps don't set the subrole; fall through.
        return false
    }
}
