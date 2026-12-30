import AppKit
import ApplicationServices

/// Purely a picture on top: it never takes focus, mouse or keys, and never changes the text. When the app does not
/// tell where the words are, nothing is drawn: a glow in the wrong place is worse than none. Off switch: defaults
/// write com.fortun8te.flow voice.landingGlow -bool false
enum LandingGeometry {
    /// Accessibility counts from the top left of the first screen, AppKit from its bottom left.
    static func flipped(_ rect: CGRect, primaryHeight: CGFloat) -> CGRect {
        CGRect(x: rect.minX, y: primaryHeight - rect.maxY, width: rect.width, height: rect.height)
    }

    /// The lines of new text worth lighting up, clipped to what is visible.
    static func targets(lines: [CGRect], field: CGRect?, screen: CGRect) -> [CGRect] {
        lines.compactMap { line in
            guard usable(line) else { return nil }
            var area = line.intersection(screen)
            if let field, usable(field) { area = area.intersection(field.insetBy(dx: -2, dy: -2)) }
            return usable(area) ? area.insetBy(dx: -3, dy: -1) : nil
        }
    }

    private static func usable(_ r: CGRect) -> Bool {
        !r.isNull && r.width >= 6 && r.height >= 6 && r.width.isFinite && r.height.isFinite
    }

    struct Part: Equatable { let run: Int, range: NSRange }

    /// Where the pasted text sits in a field made of separate runs: the last place it occurs, paragraph by
    /// paragraph. Empty when it is not all there, because then the place is a guess.
    static func lastMatch(of pasted: String, in runs: [String]) -> [Part] {
        let paragraphs = pasted.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard !paragraphs.isEmpty else { return [] }
        var parts: [Part] = [], before = runs.count
        for paragraph in paragraphs.reversed() {
            var hit: Part?
            var index = min(before, runs.count - 1)
            while index >= 0 {
                let ns = runs[index] as NSString
                let limit = parts.last.map { $0.run == index ? $0.range.location : ns.length } ?? ns.length
                let range = ns.range(of: paragraph, options: .backwards, range: NSRange(location: 0, length: limit))
                if range.location != NSNotFound { hit = Part(run: index, range: range); break }
                index -= 1
            }
            guard let hit else { return [] }
            parts.append(hit)
            before = hit.run
        }
        return parts.reversed()
    }

    static func range(caret: Int, length: Int) -> CFRange? {
        guard length > 0, caret >= length else { return nil }
        return CFRange(location: caret - length, length: length)
    }
}

@MainActor
final class LandingGlow {
    static let shared = LandingGlow()
    static var isEnabled: Bool { UserDefaults.standard.object(forKey: "voice.landingGlow") as? Bool ?? true }

    private static let reader = DispatchQueue(label: "flow.landing-glow", qos: .userInteractive)
    private var panel: NSPanel?
    private var serial = 0

    /// Call right after the paste keystroke. `delay` gives the app time to insert the text.
    func play(for text: String, delay: TimeInterval = 0.07) {
        guard Self.isEnabled, AXIsProcessTrusted(), !NSWorkspace.shared.isVoiceOverEnabled else { return }
        let length = text.utf16.count
        guard length > 0 else { return }
        serial += 1
        let ticket = serial
        // Another app answers these questions. Never on the main thread, and never for long.
        Self.reader.asyncAfter(deadline: .now() + delay) {
            let found = Self.locate(text: text, length: length)
            Task { @MainActor [weak self] in
                guard let self, ticket == self.serial, let found else { return }
                self.show(lines: found.lines, field: found.field)
            }
        }
    }

    private struct Place: Sendable { let lines: [CGRect], field: CGRect? }

    private nonisolated static func locate(text: String, length: Int) -> Place? {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.12)
        guard let focused = value(system, kAXFocusedUIElementAttribute), CFGetTypeID(focused) == AXUIElementGetTypeID() else { return nil }
        let element = focused as! AXUIElement
        AXUIElementSetMessagingTimeout(element, 0.12)
        if (value(element, kAXSubroleAttribute) as? String) == kAXSecureTextFieldSubrole { return nil }
        guard let role = value(element, kAXRoleAttribute) as? String,
              [kAXTextAreaRole, kAXTextFieldRole, kAXComboBoxRole, "AXSearchField"].contains(role) else { return nil }
        var field: CGRect?
        if let p = value(element, kAXPositionAttribute), let s = value(element, kAXSizeAttribute),
           CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() {
            var origin = CGPoint.zero, size = CGSize.zero
            if AXValueGetValue(p as! AXValue, .cgPoint, &origin), AXValueGetValue(s as! AXValue, .cgSize, &size) {
                field = CGRect(origin: origin, size: size)
            }
        }
        // In web editors (T3 Code, chat apps) the caret position leaves out line breaks, so asking by position lit
        // the wrong words. Their runs of text are matched by what they say instead.
        if value(element, "ChromeAXNodeId") != nil || value(element, "AXDOMIdentifier") != nil {
            let runs = textRuns(in: element, matching: text)
            return runs.isEmpty ? nil : Place(lines: runs, field: field)
        }
        var lines: [CGRect] = []
        if let raw = value(element, kAXSelectedTextRangeAttribute), CFGetTypeID(raw) == AXValueGetTypeID() {
            var caret = CFRange()
            if AXValueGetValue(raw as! AXValue, .cfRange, &caret), caret.length == 0,
               let range = LandingGeometry.range(caret: caret.location, length: length) {
                lines = lineRects(element, range)
            }
        }
        return lines.isEmpty ? nil : Place(lines: lines, field: field)
    }

    /// One rectangle per line, so a short last line is not lit across the whole width.
    private nonisolated static func lineRects(_ element: AXUIElement, _ range: CFRange) -> [CGRect] {
        func ask(_ name: String, _ parameter: CFTypeRef) -> CFTypeRef? {
            var out: CFTypeRef?
            return AXUIElementCopyParameterizedAttributeValue(element, name as CFString, parameter, &out) == .success ? out : nil
        }
        func bounds(_ part: CFRange) -> CGRect? {
            var part = part, rect = CGRect.zero
            guard let parameter = AXValueCreate(.cfRange, &part), let answer = ask(kAXBoundsForRangeParameterizedAttribute, parameter),
                  CFGetTypeID(answer) == AXValueGetTypeID(), AXValueGetValue(answer as! AXValue, .cgRect, &rect), rect.width > 0 else { return nil }
            return rect
        }
        let end = range.location + range.length
        if let first = ask(kAXLineForIndexParameterizedAttribute, range.location as CFNumber) as? Int,
           let last = ask(kAXLineForIndexParameterizedAttribute, max(range.location, end - 1) as CFNumber) as? Int,
           last > first, last - first < 24 {
            let rects: [CGRect] = (first...last).compactMap { line in
                var whole = CFRange()
                guard let answer = ask(kAXRangeForLineParameterizedAttribute, line as CFNumber), CFGetTypeID(answer) == AXValueGetTypeID(),
                      AXValueGetValue(answer as! AXValue, .cfRange, &whole) else { return nil }
                let from = max(whole.location, range.location), to = min(whole.location + whole.length, end)
                return to > from ? bounds(CFRange(location: from, length: to - from)) : nil
            }
            if !rects.isEmpty { return rects }
        }
        return bounds(range).map { [$0] } ?? []
    }

    private nonisolated static func textRuns(in root: AXUIElement, matching text: String) -> [CGRect] {
        var runs: [(element: AXUIElement, text: String)] = [], stack = [root], seen = 0
        let until = Date().addingTimeInterval(0.15)
        // Document order, so the newest words can be found from the end.
        while let element = stack.popLast(), seen < 240, Date() < until {
            seen += 1
            if (value(element, kAXRoleAttribute) as? String) == kAXStaticTextRole {
                if let piece = value(element, kAXValueAttribute) as? String { runs.append((element, piece)) }
            } else if let children = value(element, kAXChildrenAttribute) as? [AXUIElement] {
                stack.append(contentsOf: children.reversed())
            }
        }
        let parts = LandingGeometry.lastMatch(of: text, in: runs.map(\.text))
        return parts.flatMap { part -> [CGRect] in
            let run = runs[part.run]
            let exact = lineRects(run.element, CFRange(location: part.range.location, length: part.range.length))
            if !exact.isEmpty { return exact }
            // Only the whole run can be measured: fine when it is all new, otherwise rather nothing.
            guard part.range.length >= run.text.utf16.count - 1,
                  let p = value(run.element, kAXPositionAttribute), let s = value(run.element, kAXSizeAttribute),
                  CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() else { return [] }
            var origin = CGPoint.zero, size = CGSize.zero
            guard AXValueGetValue(p as! AXValue, .cgPoint, &origin), AXValueGetValue(s as! AXValue, .cgSize, &size) else { return [] }
            return [CGRect(origin: origin, size: size)]
        }
    }

    private nonisolated static func value(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var out: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &out) == .success ? out : nil
    }

    private func show(lines: [CGRect], field: CGRect?) {
        guard let primary = NSScreen.screens.first else { return }
        let height = primary.frame.height
        let here = lines.map { LandingGeometry.flipped($0, primaryHeight: height) }
        let whole = here.reduce(CGRect.null) { $0.union($1) }
        guard let screen = NSScreen.screens.max(by: { $0.frame.intersection(whole).area < $1.frame.intersection(whole).area }) else { return }
        let targets = LandingGeometry.targets(lines: here, field: field.map { LandingGeometry.flipped($0, primaryHeight: height) },
                                              screen: screen.frame)
        guard !targets.isEmpty else { return }
        draw(lines: targets)
    }

    private func draw(lines: [CGRect]) {
        let area = lines.reduce(CGRect.null) { $0.union($1) }
        panel?.close()
        let panel = NSPanel(contentRect: area, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.isReleasedWhenClosed = false
        let view = NSView(frame: CGRect(origin: .zero, size: area.size))
        view.wantsLayer = true
        let shape = CGMutablePath()
        for line in lines {
            shape.addPath(CGPath(roundedRect: line.offsetBy(dx: -area.minX, dy: -area.minY), cornerWidth: 5, cornerHeight: 5, transform: nil))
        }
        let mask = CAShapeLayer()
        mask.path = shape
        view.layer?.mask = mask
        panel.contentView = view
        self.panel = panel

        // Core Animation runs this on its own: no timer, no per-frame work in Flow.
        let calm = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        // The pill's own warm white light. On a light page white cannot show, so a soft shade carries it.
        let dark = NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let tint = dark ? NSColor(srgbRed: 1, green: 0.97, blue: 0.92, alpha: 1) : NSColor(srgbRed: 0.30, green: 0.27, blue: 0.22, alpha: 1)
        let core = dark ? NSColor(srgbRed: 1, green: 0.995, blue: 0.985, alpha: 1) : tint
        let strength: CGFloat = 0.36 * (dark ? 1 : 0.55)
        let duration: TimeInterval = calm ? 0.3 : min(0.62, 0.36 + Double(area.width) / 4000)
        let light = CAGradientLayer()
        light.startPoint = CGPoint(x: 0, y: 0.5)
        light.endPoint = CGPoint(x: 1, y: 0.5)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if calm {
            light.frame = view.bounds
            light.colors = [tint.withAlphaComponent(strength * 0.7).cgColor, tint.withAlphaComponent(strength * 0.7).cgColor]
        } else {
            let band = max(90, area.width * 0.55)
            light.frame = CGRect(x: 0, y: 0, width: band, height: area.height)
            light.colors = [tint.withAlphaComponent(0).cgColor, tint.withAlphaComponent(strength * 0.55).cgColor,
                            core.withAlphaComponent(strength).cgColor, tint.withAlphaComponent(0).cgColor]
            light.locations = [0, 0.55, 0.86, 1]
        }
        light.opacity = 0
        view.layer?.addSublayer(light)
        CATransaction.commit()
        panel.orderFrontRegardless()

        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self, weak panel] in
            MainActor.assumeIsolated {
                panel?.close()
                if self?.panel === panel { self?.panel = nil }
            }
        }
        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.values = [0, 1, 1, 0]
        fade.keyTimes = calm ? [0, 0.2, 0.4, 1] : [0, 0.15, 0.7, 1]
        var parts: [CAAnimation] = [fade]
        if !calm {
            let sweep = CABasicAnimation(keyPath: "position.x")
            sweep.fromValue = -light.bounds.width / 2
            sweep.toValue = area.width + light.bounds.width * 0.35
            parts.append(sweep)
        }
        let group = CAAnimationGroup()
        group.animations = parts
        group.duration = duration
        group.timingFunction = CAMediaTimingFunction(controlPoints: 0.25, 0.7, 0.3, 1)
        light.add(group, forKey: "land")
        CATransaction.commit()
    }
}

private extension CGRect {
    var area: CGFloat { isNull ? 0 : width * height }
}
