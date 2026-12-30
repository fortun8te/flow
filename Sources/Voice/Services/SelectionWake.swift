// SelectionWake.swift
// ============================================================
// Selecting text is the moment before Option+1 or Option+2. When text is selected in a field and the editor has been
// resting, this wakes it while the hand is still moving to the keyboard.
//
// Reads only whether something is selected, never what. Off: `voice.wakeOnSelection` false.
// ============================================================

import AppKit
import ApplicationServices

final class SelectionWake: @unchecked Sendable {
    static let shared = SelectionWake()
    static let restsAfter: TimeInterval = 18

    private let queue = DispatchQueue(label: "flow.selection-wake", qos: .userInitiated)
    private var monitors: [Any] = []
    private var pressed: CGPoint?
    private var lastWake = Date.distantPast // queue only

    static var enabled: Bool { UserDefaults.standard.object(forKey: "voice.wakeOnSelection") as? Bool ?? true }

    func start() {
        guard monitors.isEmpty else { return }
        let mouse = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { [weak self] event in
            guard let self else { return }
            let at = NSEvent.mouseLocation
            if event.type == .leftMouseDown { self.pressed = at; return }
            defer { self.pressed = nil }
            let moved = self.pressed.map { hypot($0.x - at.x, $0.y - at.y) } ?? 0
            if Self.mouseSelects(moved: moved, clicks: event.clickCount) { self.check() }
        }
        let keys = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if Self.keySelects(code: event.keyCode, flags: event.modifierFlags) { self?.check() }
        }
        monitors = [mouse, keys].compactMap { $0 }
    }

    static func mouseSelects(moved: CGFloat, clicks: Int) -> Bool { moved > 6 || clicks >= 2 }

    /// Command+A, or Shift with an arrow, Home or End.
    static func keySelects(code: UInt16, flags: NSEvent.ModifierFlags) -> Bool {
        if code == 0 { return flags.contains(.command) && flags.isDisjoint(with: [.option, .control, .shift]) }
        return flags.contains(.shift) && [115, 119, 123, 124, 125, 126].contains(code)
    }

    /// The editor is loaded, and nothing has used it for long enough that it let go of its memory.
    static func isResting(lastUse: Date?, now: Date = Date()) -> Bool {
        guard let lastUse else { return false }
        return now.timeIntervalSince(lastUse) > restsAfter
    }

    private func check() {
        guard Self.enabled, Qwen4Local.backend == .mac else { return }
        queue.asyncAfter(deadline: .now() + 0.06) { [self] in
            guard Date().timeIntervalSince(lastWake) > Self.restsAfter, Qwen4Local.hasWorker,
                  Self.isResting(lastUse: Qwen4Local.lastUse), Self.somethingIsSelected() else { return }
            lastWake = Date()
            Qwen4Local.wake()
            Telemetry.log("qwen4.selection_wake", properties: [:])
        }
    }

    private static func somethingIsSelected() -> Bool {
        guard AXIsProcessTrusted() else { return false }
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.2)
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else { return false }
        let element = focused as! AXUIElement
        AXUIElementSetMessagingTimeout(element, 0.2)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXValueGetTypeID() else { return false }
        var range = CFRange()
        return AXValueGetValue(value as! AXValue, .cfRange, &range) && range.length > 0
    }
}
