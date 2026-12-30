// PasteInteractionTracker.swift
// ============================================================
// Counts the moments the user may have moved to another spot: a mouse-down anywhere, or an app becoming active.
// CursorPaster stores the count at each paste. It also notes that a key was pressed since the paste, and whether the
// last one was Return, never which key.
// ============================================================

import AppKit

final class PasteInteractionTracker {
    static let shared = PasteInteractionTracker()

    /// Increases on every mouse-down or app activation seen since startup.
    private(set) var serial = 0
    private var started = false

    func start() {
        guard !started else { return }
        started = true
        _ = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] _ in
            self?.bump()
            self?.onNewLine = false
        }
        watchKeys()
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                                                          object: nil, queue: .main) { [weak self] _ in
            self?.bump()
        }
    }

    private func bump() { serial &+= 1 }

    /// A key was pressed since the last paste, so the end of the field may have changed or been sent.
    private(set) var typedSincePaste = false
    private(set) var onNewLine = false
    private var keys: Any?
    private var pasted = Date.distantPast

    func watchTyping() {
        typedSincePaste = false
        onNewLine = false
        pasted = Date()
    }

    private func watchKeys() {
        keys = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            // Our own paste keystroke, copying and other shortcuts leave the text alone. Command+Return sends it.
            let shortcut = !event.modifierFlags.intersection([.command, .control]).isEmpty
            guard let self, Date().timeIntervalSince(self.pasted) > 0.15 || !shortcut,
                  !shortcut || [36, 76, 0, 6, 7, 9].contains(event.keyCode) else { return }
            self.typedSincePaste = true
            self.onNewLine = !shortcut && [36, 76].contains(event.keyCode)
        }
    }
}
