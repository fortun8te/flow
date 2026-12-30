import AppKit
import ImageIO
import SwiftUI

/// From then until the dictation ends, holding Left Shift is a pen and letting go takes a picture of that part. As
/// many as you like. Moving the pointer draws; pressing the mouse button draws only while it is down, for several
/// separate lines. Shift again within a moment, at the same place, adds to the last picture. Every picture shows
/// small at the top of the screen with its number, and a click there takes it out again. Double-tap Left Shift once
/// more: Draw is off. Each one is marked in the words where it was made, "[drawing 1]", and the pictures are pasted
/// after them. Off switch: defaults write com.fortun8te.flow voice.drawEnabled -bool false

/// The key gesture on its own, so it can be tested without a keyboard.
struct DrawGesture: Equatable {
    static let tapGap: TimeInterval = 0.35     // first tap up to second press
    static let tapLength: TimeInterval = 0.25  // a longer first press is ordinary Shift use
    static let holdDelay: TimeInterval = 0.14  // second press must last this long
    static let talkDelay: TimeInterval = 0.24

    static let shortcutWindow: TimeInterval = 0.8  // a key this soon after Draw began a dictation: it was a shortcut

    private(set) var isDown = false
    private var startedAt: TimeInterval?
    private var downAt: TimeInterval = 0
    private var tapEndedAt: TimeInterval?
    private var candidate = false
    private var intact = false

    /// Returns true when this press may become a drawing once `holdDelay` has passed.
    mutating func shiftDown(at now: TimeInterval) -> Bool {
        // A second "down" with no "up" between means the key-up was lost: count it as a fresh press.
        guard !(isDown && candidate) else { return false }
        isDown = true
        intact = true
        startedAt = nil
        downAt = now
        candidate = tapEndedAt.map { now >= $0 && now - $0 <= Self.tapGap } ?? false
        tapEndedAt = nil
        return candidate
    }

    /// Returns true when this release completes a quick double tap.
    @discardableResult
    mutating func shiftUp(at now: TimeInterval) -> Bool {
        guard isDown else { return false }
        let doubleTap = candidate && now - downAt <= Self.tapLength
        isDown = false
        startedAt = nil
        // A drawing, a slow press or a Shift used with another key is not the first half of a new double tap.
        tapEndedAt = intact && !candidate && now - downAt <= Self.tapLength ? now : nil
        candidate = false
        return doubleTap
    }

    /// This press turned Draw on and began a dictation that was not running.
    mutating func startedDictation(at now: TimeInterval) { startedAt = now }

    /// Another key while the pen is down. True when it was a shortcut all along, so the dictation this press began has to go.
    mutating func keyMeansShortcut(at now: TimeInterval) -> Bool {
        defer { startedAt = nil }
        return isDown && startedAt.map { now - $0 < Self.shortcutWindow } ?? false
    }

    mutating func interrupted() {
        intact = false
        tapEndedAt = nil
        candidate = false
    }

    /// `on`: Draw is already on, so any plain hold draws.
    func mayBegin(at now: TimeInterval, on: Bool = false) -> Bool {
        isDown && (candidate || (on && intact)) && now - downAt >= Self.holdDelay * 0.9
    }

    /// Flow is listening but Draw is off: holding Shift and moving is enough, no double tap first.
    func mayBeginTalking(at now: TimeInterval, moved: CGFloat) -> Bool {
        isDown && intact && now - downAt >= Self.talkDelay && moved >= 14
    }
}

/// Geometry of the picture, in points with the origin at the top left of the screen.
enum DrawFrame {
    static func isDrawing(_ points: [CGPoint]) -> Bool {
        let box = bounds(points)
        return points.count >= 3 && max(box.width, box.height) >= 24
    }

    static func bounds(_ points: [CGPoint]) -> CGRect {
        guard let first = points.first else { return .zero }
        var low = first, high = first
        for p in points {
            low = CGPoint(x: min(low.x, p.x), y: min(low.y, p.y))
            high = CGPoint(x: max(high.x, p.x), y: max(high.y, p.y))
        }
        return CGRect(x: low.x, y: low.y, width: high.x - low.x, height: high.y - low.y)
    }

    /// Something added to a picture may be small: a tick, a dot, an arrow head.
    static func isMark(_ points: [CGPoint]) -> Bool {
        let box = bounds(points)
        return points.count >= 3 && max(box.width, box.height) >= 8
    }

    /// The circled part with what stands around it, at least 420 by 280, kept inside the screen.
    static func crop(_ points: [CGPoint], screen: CGSize) -> CGRect {
        let box = bounds(points)
        let pad = min(170, max(60, max(box.width, box.height) * 0.28))
        let width = min(screen.width, max(420, box.width + pad * 2))
        let height = min(screen.height, max(280, box.height + pad * 2))
        let x = min(max(0, box.midX - width / 2), screen.width - width)
        let y = min(max(0, box.midY - height / 2), screen.height - height)
        return CGRect(x: x, y: y, width: width, height: height).integral
            .intersection(CGRect(origin: .zero, size: screen))
    }

    /// `moments` are 0...1 through the dictation.
    static func mark(_ text: String, moments: [Double]) -> String {
        guard !moments.isEmpty, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return text }
        let all = Array(text)
        var ends: [Int] = []
        for i in all.indices where ".!?\n".contains(all[i]) {
            guard i + 1 == all.count || all[i + 1].isWhitespace, i > 0, !".!?\n".contains(all[i - 1]) else { continue }
            ends.append(i)
        }
        if ends.last.map({ all[$0...].contains { $0.isLetter || $0.isNumber } }) ?? true {
            ends.append(all.count - all.reversed().prefix(while: \.isWhitespace).count)
        }
        var labels: [Int: String] = [:]
        for (n, moment) in moments.enumerated() {
            let at = Int(min(1, max(0, moment)) * Double(all.count))
            let end = ends.first { $0 >= at } ?? ends[ends.count - 1]
            labels[end, default: ""] += " [drawing \(n + 1)]"
        }
        var out = ""
        for i in 0...all.count {
            if let label = labels[i] { out += label }
            if i < all.count { out.append(all[i]) }
        }
        return out
    }

    /// A line meant to be straight (an underline, a pointer to something) becomes straight. Anything that bends stays as drawn.
    static func straighten(_ points: [CGPoint]) -> [CGPoint] {
        guard points.count > 2, let a = points.first, let b = points.last else { return points }
        let length = hypot(b.x - a.x, b.y - a.y)
        guard length >= 60 else { return points }
        var low: CGFloat = 0, high: CGFloat = length, off: CGFloat = 0
        for p in points {
            let along = ((p.x - a.x) * (b.x - a.x) + (p.y - a.y) * (b.y - a.y)) / length
            low = min(low, along); high = max(high, along)
            off = max(off, abs((p.x - a.x) * (b.y - a.y) - (p.y - a.y) * (b.x - a.x)) / length)
        }
        // Back over itself is scribbling or an arrow head, not one line.
        guard off <= max(3, length * 0.03), low > -6, high < length + 6 else { return points }
        return [a, CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2), b]
    }

    /// When the line crosses itself around most of its length, only the loop stays.
    static func tidy(_ points: [CGPoint]) -> [CGPoint] {
        guard points.count > 12 else { return points }
        // A long, slow line has far more points than its shape needs for finding the crossing.
        let stride = max(1, points.count / 400)
        let picks = Array(Swift.stride(from: 0, to: points.count, by: stride)) + [points.count - 1]
        var walked: [CGFloat] = [0]
        for k in 1..<picks.count {
            let a = points[picks[k - 1]], b = points[picks[k]]
            walked.append(walked[k - 1] + hypot(b.x - a.x, b.y - a.y))
        }
        let total = walked[walked.count - 1]
        guard total > 60 else { return points }
        var best: (from: Int, to: Int, length: CGFloat)?
        for i in 0..<(picks.count - 1) {
            // A loop that starts here cannot beat the one already found.
            if let best, total - walked[i] <= best.length { break }
            var j = picks.count - 2
            while j > i + 2 {
                let length = walked[j] - walked[i + 1]
                if length <= (best?.length ?? total * 0.55) { break }
                if cross(points[picks[i]], points[picks[i + 1]], points[picks[j]], points[picks[j + 1]]) { best = (i, j + 1, length); break }
                j -= 1
            }
        }
        guard let best else { return points }
        return Array(points[picks[best.from]...picks[best.to]])
    }

    private static func cross(_ a: CGPoint, _ b: CGPoint, _ c: CGPoint, _ d: CGPoint) -> Bool {
        func side(_ p: CGPoint, _ q: CGPoint, _ r: CGPoint) -> CGFloat { (q.x - p.x) * (r.y - p.y) - (q.y - p.y) * (r.x - p.x) }
        return side(a, b, c) * side(a, b, d) < 0 && side(c, d, a) * side(c, d, b) < 0
    }

    static func path(_ strokes: [[CGPoint]]) -> CGPath {
        let path = CGMutablePath()
        strokes.forEach { path.addPath(self.path($0)) }
        return path
    }

    static func path(_ points: [CGPoint]) -> CGPath {
        let path = CGMutablePath()
        guard let first = points.first else { return path }
        path.move(to: first)
        guard points.count > 2 else {
            points.dropFirst().forEach { path.addLine(to: $0) }
            return path
        }
        for i in 1..<(points.count - 1) {
            let a = points[i], b = points[i + 1]
            path.addQuadCurve(to: CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2), control: a)
        }
        path.addLine(to: points[points.count - 1])
        return path
    }
}

@MainActor
final class DrawCapture {
    static let shared = DrawCapture()

    /// One finished picture on disk: the full PNG, and the light copy that is pasted.
    struct Picture: Sendable {
        let file: URL
        var light: URL
        var bytes: Int { (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int) ?? 0 }

        init(file: URL, light: URL? = nil) {
            self.file = file
            let beside = file.deletingLastPathComponent().appendingPathComponent("paste/\(file.deletingPathExtension().lastPathComponent).jpg")
            self.light = light ?? (FileManager.default.fileExists(atPath: beside.path) ? beside : file)
        }
    }

    /// On disk from the first moment: a crash or a restart loses nothing, and thirty of them no longer hold half a
    /// gigabyte of memory.
    struct Shot: Sendable {
        let plain: URL
        /// With the number it had when it was made, which is nearly always the one it keeps.
        let ready: URL
        let number: Int
        let crop: CGRect
        let scale: CGFloat
        /// The app under the line, so the picture says where it was made.
        let app: String?
    }

    @MainActor
    final class Entry: Identifiable {
        nonisolated let id = UUID()
        let time = Date()
        /// Seconds of speech so far.
        let spoken: Double?
        let screen: NSScreen
        fileprivate(set) var strokes: [[CGPoint]]
        fileprivate(set) var ended = ProcessInfo.processInfo.systemUptime
        fileprivate(set) var job: Task<Shot?, Never>
        /// How its place looked, to see whether the next line still belongs there.
        fileprivate(set) var view: DrawView?
        init(strokes: [[CGPoint]], screen: NSScreen, spoken: Double?, job: Task<Shot?, Never>) {
            self.strokes = strokes; self.screen = screen; self.spoken = spoken; self.job = job
        }
        var last: DrawJoin.Last { .init(display: screen.displayID, strokes: strokes, ended: ended, screen: screen.frame.size) }
    }

    /// The pictures of one dictation.
    @MainActor
    final class Batch {
        fileprivate(set) var entries: [Entry] = []
        /// One folder per dictation, so the files can carry the same names as the words.
        fileprivate let spool = DrawCapture.folder.appendingPathComponent("draw-\(UUID().uuidString)", isDirectory: true)
        private var archiveDirectory: URL?
        private var archived = false

        func archive(in storage: StorageService, dictationID: UUID, started: Date, duration: TimeInterval,
                     audioPath: String?, sourceApp: String?) async throws {
            archiveDirectory = storage.drawingsDirectoryURL.appendingPathComponent(dictationID.uuidString, isDirectory: true)
            let pictures = await pictures()
            guard !archived else { return }
            let rows = pictures.compactMap { picture -> StorageService.DictationDrawing? in
                let stem = picture.file.deletingPathExtension().lastPathComponent
                guard let number = Int(stem.dropFirst("drawing-".count)) else { return nil }
                return .init(number: number, relativePath: "drawings/\(dictationID.uuidString)/\(picture.file.lastPathComponent)",
                             byteCount: picture.bytes)
            }
            try storage.saveDrawings(rows, dictationID: dictationID, started: started, duration: duration,
                                     audioPath: audioPath, sourceApp: sourceApp)
            archived = !rows.isEmpty
            // The spool is only a second copy now.
            if archived, pictures.allSatisfy({ !$0.file.path.hasPrefix(spool.path) }) { try? FileManager.default.removeItem(at: spool) }
        }
        fileprivate(set) var delivered = false
        fileprivate(set) var following = false
        func moments(started: Date, duration: Double, spoken: Double?) -> [Double] {
            entries.map { entry in
                if let at = entry.spoken, let spoken, spoken > 0.5 { return min(1, at / spoken) }
                return duration > 0 ? entry.time.timeIntervalSince(started) / duration : 1
            }
        }
        var isEmpty: Bool { entries.isEmpty }
        /// Waits for the last picture. One that never came is out before the words are numbered, so no "[drawing 4]"
        /// points at nothing.
        func settle() async {
            for entry in entries where await entry.job.value == nil { entries.removeAll { $0 === entry } }
        }
        private var ready: Task<[Picture], Never>?
        fileprivate func pictures() async -> [Picture] {
            if let ready { return await ready.value }
            let work = Task<[Picture], Never> {
                await settle()
                var shots: [(Int, Shot)] = []
                for (n, entry) in entries.enumerated() { if let shot = await entry.job.value { shots.append((n + 1, shot)) } }
                return await DrawCapture.build(shots, in: archiveDirectory ?? spool.appendingPathComponent("done", isDirectory: true))
            }
            ready = work
            return await work.value
        }
    }

    /// Names, numbers and light copies for these pictures, a few at a time.
    nonisolated static func build(_ shots: [(Int, Shot)], in home: URL) async -> [Picture] {
        let budget = DrawLight.budget(shots.count)
        return await withTaskGroup(of: (Int, Picture?).self) { group in
            var waiting = shots[...], out: [(Int, Picture)] = []
            func next() {
                guard let (number, shot) = waiting.popFirst() else { return }
                group.addTask(priority: .userInitiated) { (number, finish(shot, number: number, in: home, budget: budget)) }
            }
            for _ in 0..<4 { next() }
            for await (number, picture) in group {
                if let picture { out.append((number, picture)) }
                next()
            }
            return out.sorted { $0.0 < $1.0 }.map(\.1)
        }
    }

    private nonisolated static func finish(_ shot: Shot, number: Int, in home: URL, budget: Int) -> Picture? {
        let files = FileManager.default
        let file = home.appendingPathComponent("drawing-\(number).png"), paste = home.appendingPathComponent("paste", isDirectory: true)
        do {
            try files.createDirectory(at: paste, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            if shot.number != number {
                guard let plain = image(at: shot.plain), let png = numbered(plain, crop: shot.crop, scale: shot.scale, app: shot.app, number).flatMap(png) else { return nil }
                try png.write(to: file, options: .atomic)
            } else {
                try? files.removeItem(at: file)
                try files.copyItem(at: shot.ready, to: file)
            }
            try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        } catch { return nil }
        // No light copy is no reason to lose the picture: then the full one is pasted.
        let light = paste.appendingPathComponent("drawing-\(number).jpg")
        guard let whole = image(at: file), let data = DrawLight.encode(whole, budget: budget),
              (try? data.write(to: light, options: .atomic)) != nil else { return Picture(file: file, light: file) }
        try? files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: light.path)
        return Picture(file: file, light: light)
    }

    nonisolated static func image(at file: URL, side: Int? = nil) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil) else { return nil }
        guard let side else { return CGImageSourceCreateImageAtIndex(source, 0, nil) }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                                              kCGImageSourceThumbnailMaxPixelSize: side] as CFDictionary)
    }

    nonisolated static func png(_ image: CGImage) -> Data? {
        NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
    }

    /// Starts a hands-free dictation if none is running. False when Flow cannot record now.
    var ensureRecording: (() -> Bool)?
    var notify: ((String) -> Void)?
    var discardStarted: (() -> Void)?
    /// Flow is listening right now, however it was started.
    var isListening: (() -> Bool)?
    /// Seconds of speech in the dictation that is running.
    var spokenSeconds: (() -> Double)?

    private var gesture = DrawGesture()
    private var monitors: [Any] = []
    private var current = Batch()
    private var overlay: DrawOverlay?
    private var sampler: Timer?
    private var isOn = false
    private let tray = DrawTray()
    /// Looks at the screen for as long as the pen is down.
    private var camera: DrawCamera?

    /// A cancelled dictation's pictures, until the next one starts: Undo brings the words back and these with them.
    private var cancelled: Batch?
    private var last: (words: String, pictures: [Picture])?
    private struct Following { let batch: Batch; let words: String; let press: () -> Bool; let until: Date }
    private var following: Following?

    static var isEnabled: Bool { UserDefaults.standard.object(forKey: "voice.drawEnabled") as? Bool ?? true }

    // MARK: Keys

    func start() {
        guard monitors.isEmpty else { return }
        let mask: NSEvent.EventTypeMask = [.flagsChanged, .keyDown, .leftMouseDown, .rightMouseDown]
        if let global = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] event in
            MainActor.assumeIsolated { self?.handle(event) }
        }) { monitors.append(global) }
        if let local = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { [weak self] event in
            MainActor.assumeIsolated { self?.handle(event) }
            return event
        }) { monitors.append(local) }
    }

    private func handle(_ event: NSEvent) {
        guard Self.isEnabled else { return }
        if event.cgEvent?.getIntegerValueField(.eventSourceUnixProcessID) == Int64(ProcessInfo.processInfo.processIdentifier) { return }
        if event.type == .keyDown, event.keyCode == 9, event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command { pastedByHand() }
        let now = event.timestamp
        guard event.type == .flagsChanged, event.keyCode == 56 else {
            // Fn is Flow's own key: holding it to talk must not cancel a drawing.
            if event.type == .flagsChanged, event.keyCode == 63 { return }
            // Right click while the pen is down takes the last line back. The overlay catches it, so no menu opens underneath.
            if event.type == .rightMouseDown, let overlay { overlay.undo(); return }
            gesture.interrupted()
            // Pressing the mouse while drawing is natural and harmless: the overlay catches it. Typing ends it without a picture.
            if overlay != nil, event.type == .keyDown || event.type == .flagsChanged {
                let shortcut = gesture.keyMeansShortcut(at: now)
                endDrawing(keep: false)
                if shortcut { cancelStarted() }
            }
            return
        }
        let otherModifiers = event.modifierFlags.intersection([.command, .option, .control])
        let isDown = event.modifierFlags.rawValue & 0x2 != 0  // left Shift only
        if isDown {
            guard otherModifiers.isEmpty else { gesture.interrupted(); return }
            guard gesture.shiftDown(at: now) || isOn || isListening?() == true else { return }
            waitForHold()
        } else {
            let doubleTap = gesture.shiftUp(at: now)
            if overlay != nil {
                endDrawing(keep: true)
            } else if doubleTap {
                if isOn { switchOff() } else { _ = turnOn() }
            }
        }
    }

    /// The pointer from the moment Shift went down.
    private var lead: [CGPoint] = []
    private var holding: Timer?

    private func waitForHold() {
        holding?.invalidate()
        lead = [NSEvent.mouseLocation]
        let timer = Timer(timeInterval: 1.0 / 120, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self, self.overlay == nil, self.gesture.isDown, self.lead.count < 1200 else { timer.invalidate(); return }
                let now = ProcessInfo.processInfo.systemUptime, here = NSEvent.mouseLocation
                if let last = self.lead.last, last != here { self.lead.append(here) }
                let moved = self.lead.map { hypot($0.x - self.lead[0].x, $0.y - self.lead[0].y) }.max() ?? 0
                guard self.gesture.mayBegin(at: now, on: self.isOn)
                        || (self.isListening?() == true && self.gesture.mayBeginTalking(at: now, moved: moved)) else { return }
                timer.invalidate()
                self.beginDrawing()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        holding = timer
    }

    /// Starts listening if needed and keeps Draw on until the dictation ends.
    private func turnOn() -> Bool {
        guard CGPreflightScreenCaptureAccess() else {
            _ = CGRequestScreenCaptureAccess()
            notify?("Allow Screen Recording for Flow to use Draw.")
            return false
        }
        guard ensureRecording?() == true else { return false }
        if !isOn {
            isOn = true
            following = nil
            cancelled = nil
            tray.start(.init(remove: { [weak self] in self?.remove($0) }, retry: { [weak self] in self?.retry($0) },
                             copy: { [weak self] in self?.copyNow($0) }, open: { [weak self] in self?.openNow($0) },
                             large: { [weak self] in await self?.large($0) }))
            Telemetry.signal("draw.on")
        }
        return true
    }

    private func turnOff() {
        isOn = false
        tray.close()
    }

    /// Double-tap again: the pen is put away, the dictation and the drawings so far go on.
    private func switchOff() {
        isOn = false
        if current.isEmpty { tray.close() } else { tray.say(nil, resting: true) }
        Telemetry.signal("draw.off")
    }

    private func remove(_ id: UUID) {
        guard !current.delivered, let at = current.entries.firstIndex(where: { $0.id == id }) else { return }
        current.entries.remove(at: at)
        tray.remove(id)
        Telemetry.signal("draw.removed")
    }

    // MARK: Drawing

    /// The picture the line being drawn may add to, and whether its place still looks the same (nil: not seen yet).
    private var joining: Entry?
    private var viewChanged: Bool?

    private func cancelStarted() {
        turnOff()
        current = Batch()
        discardStarted?()
    }

    private func beginDrawing() {
        let wasListening = isListening?() == true
        guard turnOn() else { return }
        if !wasListening { gesture.startedDictation(at: ProcessInfo.processInfo.systemUptime) }
        let mouse = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) ?? NSScreen.main else { return }
        let from = lead.first ?? mouse
        let start = CGPoint(x: from.x - screen.frame.minX, y: screen.frame.maxY - from.y)
        joining = current.entries.last.flatMap { last in
            DrawJoin.mayAdd(to: last.last, display: screen.displayID, start: start, now: ProcessInfo.processInfo.systemUptime) ? last : nil
        }
        tray.dim(true)
        let points = lead.filter { NSMouseInRect($0, screen.frame, false) }
        lead = []
        penDown(on: screen, points: points)
        overlay?.add(mouse, pressed: NSEvent.pressedMouseButtons & 1 != 0)
        // The panel catches the mouse, so nothing underneath is clicked. The timer only runs while Shift is down.
        let timer = Timer(timeInterval: 1.0 / 120, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.sample() }
        }
        RunLoop.main.add(timer, forMode: .common)
        sampler = timer
        Telemetry.signal("draw.begin")
    }

    private func penDown(on screen: NSScreen, points: [CGPoint]) {
        let overlay = DrawOverlay(screen: screen)
        self.overlay = overlay
        for point in points { overlay.add(point, pressed: false) }
        viewChanged = nil
        let camera = DrawCamera(screen: screen)
        self.camera = camera
        camera.onFrame = { [weak self, weak overlay] frame in
            guard let self, let overlay, let joining = self.joining, let before = joining.view else { return }
            Task { @MainActor in
                let changed = await Task.detached(priority: .userInitiated) {
                    DrawView(screen: frame.image, crop: before.crop, scale: frame.scale)?.changed(from: before) ?? true
                }.value
                guard self.overlay === overlay, self.joining === joining else { return }
                if self.viewChanged == nil, !changed { overlay.adopt(joining.strokes) } else if changed { overlay.adopt([]) }
                self.viewChanged = changed
            }
        }
        camera.start { [weak self, weak overlay] in overlay.flatMap { self?.ownWindows(under: $0.strokes, on: screen, tray: false) } ?? [] }
    }

    private func ownWindows(under strokes: [[CGPoint]], on screen: NSScreen, tray withTray: Bool = true) -> Set<CGWindowID> {
        let box = DrawFrame.bounds(strokes.flatMap { $0 })
        guard box.width > 0 || box.height > 0 else { return [] }
        let line = CGRect(x: screen.frame.minX + box.minX, y: screen.frame.maxY - box.maxY, width: box.width, height: box.height)
        var out = Set(NSApp.windows.filter { $0 is OverlayPanel && $0.isVisible && $0.windowNumber > 0 && $0.frame.intersects(line) }
            .map { CGWindowID($0.windowNumber) })
        if withTray, let id = tray.windowID, tray.frame?.intersects(line) == true { out.insert(id) }
        return out
    }

    private func sample() {
        // A key-up can be lost to a secure field or a switch of user. The hardware state decides.
        guard CGEventSource.keyState(.combinedSessionState, key: 56) else {
            gesture.shiftUp(at: ProcessInfo.processInfo.systemUptime)
            endDrawing(keep: true)
            return
        }
        let mouse = NSEvent.mouseLocation, pressed = NSEvent.pressedMouseButtons & 1 != 0
        guard let overlay else { return }
        if !NSMouseInRect(mouse, overlay.screen.frame, false) {
            guard let there = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) else { return }
            guard DrawCrossing.restarts(overlay.strokes, pressing: overlay.pressing) else { return }
            overlay.fade(quick: true)
            camera?.stop()
            joining = nil
            penDown(on: there, points: [])
            Telemetry.signal("draw.other_display")
        }
        self.overlay?.add(mouse, pressed: pressed)
    }

    private func endDrawing(keep: Bool) {
        sampler?.invalidate()
        sampler = nil
        let camera = self.camera, joined = joining, changed = viewChanged
        self.camera = nil
        joining = nil
        viewChanged = nil
        tray.dim(false)
        guard let overlay, let camera else { return }
        self.overlay = nil
        let drawn = overlay.finish()
        let erased = overlay.erased
        if let joined, erased, overlay.before.isEmpty, !drawn.contains(where: { DrawFrame.isMark($0) }) {
            camera.stop()
            overlay.fade(quick: true)
            remove(joined.id)
            return
        }
        let verdict = joined.map { DrawJoin.verdict(drawn, to: $0.last, viewChanged: changed) }
        let adds = verdict == .adds || (erased && joined != nil)
        let mark = erased && joined != nil ? true : adds ? drawn.contains { DrawFrame.isMark($0) } : DrawFrame.isDrawing(drawn.flatMap { $0 })
        guard keep, mark else {
            camera.stop()
            overlay.fade(quick: true)
            // Resting on Shift without moving is not a try, so it needs no answer.
            if keep, drawn.contains(where: { $0.count >= 3 }) { tray.say("Too Small, Try Again") }
            Telemetry.signal("draw.ignored", keep ? "small" : "interrupted")
            return
        }
        let screen = overlay.screen
        let strokes = adds ? overlay.before + drawn : drawn
        overlay.show(strokes, crop: DrawFrame.crop(strokes.flatMap { $0 }, screen: screen.frame.size))
        overlay.fade()
        let entry: Entry
        if adds, let joined, current.entries.contains(where: { $0 === joined }) {
            entry = joined
        } else {
            entry = Entry(strokes: strokes, screen: screen, spoken: spokenSeconds?(), job: Task { nil })
            current.entries.append(entry)
        }
        tray.add(entry.id)
        take(entry, strokes: strokes, camera: camera, adds: adds)
        Telemetry.signal(adds ? "draw.joined" : "draw.captured", verdict?.rawValue ?? "")
    }

    // MARK: Picture

    /// Makes the picture for these lines. The number in the tray is there at once, the picture a moment later.
    private func take(_ entry: Entry, strokes: [[CGPoint]], camera: DrawCamera, adds: Bool = false) {
        let batch = current, number = (batch.entries.firstIndex { $0 === entry } ?? 0) + 1
        let own = ownWindows(under: strokes, on: entry.screen), size = entry.screen.frame.size, spool = batch.spool
        let earlier = adds ? entry.job : nil, id = entry.id
        entry.strokes = strokes
        entry.ended = ProcessInfo.processInfo.systemUptime
        entry.job = Task { [weak self, weak entry] () -> Shot? in
            guard let frame = await camera.finish(own: own),
                  let made = await Task.detached(priority: .userInitiated, operation: { Self.draw(strokes, on: frame, screen: size) }).value else {
                if let kept = await earlier?.value { return kept }
                Telemetry.signal("draw.failed", "capture")
                self?.tray.fail(id)
                return nil
            }
            entry?.view = made.view
            if let small = made.small { self?.tray.picture(NSImage(cgImage: small, size: .zero), for: id) }
            let app = frame.app(at: { CGPoint(x: $0.midX, y: $0.midY) }(DrawFrame.bounds(strokes.flatMap { $0 })))
            let shot = await Task.detached(priority: .userInitiated) { Self.store(made, app: app, number: number, in: spool) }.value
            if shot == nil { self?.tray.fail(id) }
            return shot
        }
    }

    /// "Retry" on a picture that did not come: the same lines at the same place, on the screen as it is now.
    private func retry(_ id: UUID) {
        guard !current.delivered, let entry = current.entries.first(where: { $0.id == id }) else { return }
        tray.add(id)
        take(entry, strokes: entry.strokes, camera: DrawCamera(screen: entry.screen))
    }

    struct Drawn: @unchecked Sendable { let image: CGImage; let small: CGImage?; let crop: CGRect; let scale: CGFloat; let view: DrawView? }

    nonisolated static func draw(_ strokes: [[CGPoint]], on frame: DrawCamera.Frame, screen: CGSize) -> Drawn? {
        let crop = DrawFrame.crop(strokes.flatMap { $0 }, screen: screen)
        // Sharp enough to read, small enough to paste: at most 2000 pixels on the long side.
        let scale = min(frame.scale, 2000 / max(crop.width, crop.height))
        let part = CGRect(x: crop.minX * frame.scale, y: crop.minY * frame.scale, width: crop.width * frame.scale, height: crop.height * frame.scale)
        guard let cut = frame.image.cropping(to: part),
              let image = render(cut, strokes: strokes, crop: crop, scale: scale) else { return nil }
        let down = min(1, 420 / CGFloat(max(image.width, image.height)))
        let small = CGContext(data: nil, width: max(1, Int(CGFloat(image.width) * down)), height: max(1, Int(CGFloat(image.height) * down)),
                              bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        small?.interpolationQuality = .high
        small.map { $0.draw(image, in: CGRect(x: 0, y: 0, width: $0.width, height: $0.height)) }
        return Drawn(image: image, small: small?.makeImage(), crop: crop, scale: scale, view: DrawView(screen: frame.image, crop: crop, scale: frame.scale))
    }

    private nonisolated static func store(_ made: Drawn, app: String?, number: Int, in spool: URL) -> Shot? {
        let files = FileManager.default, name = UUID().uuidString
        do {
            if !files.fileExists(atPath: spool.path) {
                try files.createDirectory(at: spool, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                tidyLoose()
            }
            guard let plain = png(made.image),
                  let ready = numbered(made.image, crop: made.crop, scale: made.scale, app: app, number).flatMap(png) else { return nil }
            let shot = Shot(plain: spool.appendingPathComponent("plain-\(name).png"), ready: spool.appendingPathComponent("shot-\(number)-\(name).png"),
                            number: number, crop: made.crop, scale: made.scale, app: app)
            for (data, file) in [(ready, shot.ready), (plain, shot.plain)] {
                try data.write(to: file, options: .atomic)
                try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            }
            return shot
        } catch { return nil }
    }

    /// The picture with the number the words use.
    nonisolated static func numbered(_ image: CGImage, crop: CGRect, scale: CGFloat, app: String? = nil, _ number: Int) -> CGImage? {
        render(image, strokes: [], crop: crop, scale: scale, label: ["\(number)", app].compactMap(\.self).joined(separator: "  "))
    }

    /// `shot` shows `crop`, at any size. The result has `scale` pixels per point.
    nonisolated static func render(_ shot: CGImage, strokes: [[CGPoint]], crop: CGRect, scale: CGFloat, label: String? = nil) -> CGImage? {
        let width = Int((crop.width * scale).rounded()), height = Int((crop.height * scale).rounded())
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(shot, in: CGRect(x: 0, y: 0, width: width, height: height))
        // Points count from the top left, the context from the bottom left.
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: scale, y: -scale)
        context.translateBy(x: -crop.minX, y: -crop.minY)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        for (color, width) in DrawOverlay.strokes where !strokes.isEmpty {
            context.addPath(DrawFrame.path(strokes))
            context.setStrokeColor(color)
            context.setLineWidth(width)
            context.strokePath()
        }
        if let label { badge(label, in: context, crop: crop, scale: scale) }
        return context.makeImage()
    }

    /// The number from the words and the app it was made in, in the top left corner of the picture.
    private nonisolated static func badge(_ label: String, in context: CGContext, crop: CGRect, scale: CGFloat) {
        // Same size on every picture, whatever part of the screen it shows.
        let unit = max(1, min(2.2, max(crop.width, crop.height) / 700))
        let words = NSAttributedString(string: label, attributes: [
            .font: NSFont.systemFont(ofSize: 13 * unit, weight: .bold), .foregroundColor: NSColor.white])
        let line = CTLineCreateWithAttributedString(words)
        let text = CTLineGetBoundsWithOptions(line, .useOpticalBounds)
        let height = 22 * unit, width = max(height, text.width + 12 * unit)
        let box = CGRect(x: crop.minX + 6 * unit, y: crop.minY + 6 * unit, width: width, height: height)
        context.addPath(CGPath(roundedRect: box, cornerWidth: height / 2, cornerHeight: height / 2, transform: nil))
        context.setFillColor(strokeInk)
        context.fillPath()
        context.saveGState()
        context.translateBy(x: box.midX - text.width / 2, y: box.midY + 4.6 * unit)
        context.scaleBy(x: 1, y: -1)
        context.textMatrix = .identity
        context.textPosition = .zero
        CTLineDraw(line, context)
        context.restoreGState()
    }

    private nonisolated static var strokeInk: CGColor { DrawOverlay.strokes[1].0 }

    nonisolated static var folder: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/VOICE/captures", isDirectory: true)
    }

    /// Only the loose ones that belong to no dictation go after three days.
    private nonisolated static func tidyLoose() {
        let files = FileManager.default
        for file in (try? files.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        where file.lastPathComponent.hasPrefix("draw-") {
            let date = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if let date, Date().timeIntervalSince(date) > 3 * 86_400 { try? files.removeItem(at: file) }
        }
    }

    private func shots(_ ids: [UUID]) async -> [(Int, Shot)] {
        var out: [(Int, Shot)] = []
        for (n, entry) in current.entries.enumerated() where ids.contains(entry.id) {
            if let shot = await entry.job.value { out.append((n + 1, shot)) }
        }
        return out
    }

    private func copyNow(_ ids: [UUID]) {
        let home = current.spool.appendingPathComponent("copy-\(UUID().uuidString)", isDirectory: true)
        Task { @MainActor in
            let pictures = await Self.build(await shots(ids), in: home)
            guard !pictures.isEmpty else { return }
            Self.write(pictures, asPath: false, to: .general)
            Telemetry.signal("draw.copied_by_hand", "\(pictures.count)")
        }
    }

    private func openNow(_ id: UUID) {
        let home = current.spool.appendingPathComponent("open-\(UUID().uuidString)", isDirectory: true)
        Task { @MainActor in
            if let picture = await Self.build(await shots([id]), in: home).first { NSWorkspace.shared.open(picture.file) }
        }
    }

    private func large(_ id: UUID) async -> NSImage? {
        guard let shot = await shots([id]).first?.1 else { return nil }
        let file = shot.plain
        return await Task.detached(priority: .userInitiated) { Self.image(at: file).map { NSImage(cgImage: $0, size: .zero) } }.value
    }

    /// The strip stays a moment with everything to copy or open again.
    private func showPasted(_ pictures: [Picture]) {
        Task { @MainActor in
            let small = await Task.detached(priority: .utility) {
                pictures.map { Self.image(at: $0.light, side: 420).map { NSImage(cgImage: $0, size: .zero) } }
            }.value
            guard !isOn, overlay == nil else { return }
            let items = small.map { DrawTray.Item(id: UUID(), image: $0) }
            let find: (UUID) -> Picture? = { id in items.firstIndex { $0.id == id }.map { pictures[$0] } }
            tray.finish(items, actions: .init(
                copy: { ids in Self.write(ids.compactMap(find), asPath: false, to: .general) },
                open: { id in find(id).map { _ = NSWorkspace.shared.open($0.file) } },
                large: { id in find(id).flatMap { Self.image(at: $0.file) }.map { NSImage(cgImage: $0, size: .zero) } }))
        }
    }

    // MARK: Delivery

    /// Stop talking: these pictures belong to that dictation. A new one starts empty.
    func claim() -> Batch {
        if overlay != nil { endDrawing(keep: true) }
        turnOff()
        defer { current = Batch() }
        return current
    }

    func discard() {
        following = nil
        if overlay != nil { endDrawing(keep: false) }
        turnOff()
        cancelled = current.isEmpty ? nil : current
        current = Batch()
    }

    func restoreCancelled(words: String, press: @escaping () -> Bool) {
        guard let batch = cancelled else { return }
        cancelled = nil
        Task { @MainActor in
            if words.isEmpty { await rescue(batch) } else {
                await deliver(batch, words: words, wordsSettled: 0.9, press: press, mayDeliver: { true })
            }
        }
    }

    func rescue(_ batch: Batch) async {
        guard !batch.isEmpty, !batch.delivered, !batch.following else { return }
        let pictures = await batch.pictures()
        guard !pictures.isEmpty, !batch.delivered, !batch.following else { return }
        batch.delivered = true
        last = ("", pictures)
        Self.write(pictures, asPath: false, to: .general)
        tray.wait(pictures.count == 1 ? "Press ⌘V for the drawing" : "Press ⌘V for \(pictures.count) drawings", for: 12)
    }

    func follow(_ batch: Batch, words: String, press: @escaping () -> Bool) {
        guard !batch.isEmpty, !batch.delivered else { return }
        batch.following = true
        Task { last = (words, await batch.pictures()) }
        following = Following(batch: batch, words: words, press: press, until: Date().addingTimeInterval(1800))
        let n = batch.entries.count
        tray.wait("Press ⌘V for your words and \(n == 1 ? "the drawing" : "\(n) drawings")", for: 20)
        Telemetry.signal("draw.following")
    }

    private func pastedByHand() {
        guard let waiting = following, NSPasteboard.general.string(forType: .string) == waiting.words else { return }
        wordsPasted()
    }

    func wordsPasted(again: String? = nil, press: (() -> Bool)? = nil) {
        guard let waiting = following else {
            // Pasted before, maybe in the wrong place or lost: the same words bring the same pictures.
            guard let again, let press, let last, last.words == again else { return }
            let there = last.pictures.filter { FileManager.default.fileExists(atPath: $0.file.path) }
            Task { @MainActor in await paste(there, wordsSettled: 0.9, press: press, mayDeliver: { true }) }
            return
        }
        following = nil
        tray.close()
        guard Date() < waiting.until, !waiting.batch.delivered else { return }
        Task { @MainActor in
            await deliver(waiting.batch, words: waiting.words, wordsSettled: 0.9, press: waiting.press, mayDeliver: { true })
        }
    }

    var lastDrawingCount: Int { lastFiles.count }
    /// The newest drawings in the history. Memory is empty after a restart; the pictures are not gone.
    var archivedFiles: (() -> [URL])?

    private var lastFiles: [URL] {
        let here = lastPictures.map(\.file)
        return here.isEmpty ? archivedFiles?() ?? [] : here
    }

    private var lastPictures: [Picture] {
        (last?.pictures ?? []).filter { FileManager.default.fileExists(atPath: $0.file.path) }
    }

    func copyLast(to board: NSPasteboard = .general) {
        var pictures = lastPictures
        if pictures.isEmpty {
            pictures = (archivedFiles?() ?? []).map { Picture(file: $0) }
        }
        guard !pictures.isEmpty else { return }
        Self.write(pictures, asPath: false, to: board)
        notify?(pictures.count == 1 ? "Drawing Copied" : "\(pictures.count) Drawings Copied")
    }

    static let terminals: Set<String> = ["com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty",
                                         "net.kovidgoyal.kitty", "dev.warp.Warp-Stable", "com.github.wez.wezterm", "org.alacritty"]

    /// `wordsSettled` is how long the text paste still needs its own clipboard. `press` sends one ⌘V and returns
    /// false when it is not allowed.
    func deliver(_ batch: Batch, words: String, wordsSettled: TimeInterval, press: @escaping () -> Bool,
                 mayDeliver: @escaping () -> Bool) async {
        guard !batch.isEmpty, !batch.delivered else { return }
        batch.delivered = true
        let pictures = await batch.pictures()
        last = (words, pictures)
        await paste(pictures, wordsSettled: wordsSettled, press: press, mayDeliver: mayDeliver)
    }

    private func paste(_ pictures: [Picture], wordsSettled: TimeInterval, press: () -> Bool, mayDeliver: () -> Bool) async {
        guard !pictures.isEmpty else { return }
        let app = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        try? await Task.sleep(for: .seconds(wordsSettled))
        guard mayDeliver() else { return }
        let board = NSPasteboard.general
        let saved = Self.snapshot(board)
        Self.write(pictures, asPath: app.map(Self.terminals.contains) ?? false, to: board)
        let owned = board.changeCount
        guard NSWorkspace.shared.frontmostApplication?.bundleIdentifier == app, press() else {
            // All of them stay on the clipboard, not only the last.
            tray.wait(pictures.count == 1 ? "Press ⌘V for the drawing" : "Press ⌘V for \(pictures.count) drawings", for: 12)
            Telemetry.signal("draw.copied", "\(pictures.count)")
            return
        }
        Telemetry.signal("draw.pasted", "\(pictures.count)")
        // Browsers read the pictures a moment after the keystroke, more of them take a little longer.
        try? await Task.sleep(for: .seconds(min(4, 0.9 + 0.15 * Double(pictures.count))))
        if board.changeCount == owned { Self.restore(saved, to: board) }
        showPasted(pictures)
    }

    /// One paste carries every picture, as files named the way the words name them ("drawing 3").
    static func items(_ pictures: [Picture], asPath: Bool) -> [NSPasteboardItem] {
        if asPath {
            // A terminal cannot take an image, an agent running in it can open the files.
            let item = NSPasteboardItem()
            item.setString(pictures.map { "'\($0.file.path)' " }.joined(), forType: .string)
            return [item]
        }
        return pictures.map { picture in
            let item = NSPasteboardItem()
            item.setString(picture.light.absoluteString, forType: .fileURL)
            if pictures.count == 1, let png = try? Data(contentsOf: picture.file) { item.setData(png, forType: .png) }
            return item
        }
    }

    private static func write(_ pictures: [Picture], asPath: Bool, to board: NSPasteboard) {
        board.clearContents()
        let items = items(pictures, asPath: asPath)
        items.first?.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
        board.writeObjects(items)
    }

    private static func snapshot(_ board: NSPasteboard) -> [[NSPasteboard.PasteboardType: Data]] {
        (board.pasteboardItems ?? []).map { item in
            var out: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types { out[type] = item.data(forType: type) }
            return out
        }
    }

    private static func restore(_ saved: [[NSPasteboard.PasteboardType: Data]], to board: NSPasteboard) {
        board.clearContents()
        board.writeObjects(saved.map { types in
            let item = NSPasteboardItem()
            for (type, data) in types { item.setData(data, forType: type) }
            return item
        })
    }
}

/// The line on screen. It never takes the mouse or the keyboard and stays out of screenshots.
@MainActor
final class DrawOverlay {
    nonisolated(unsafe) static let strokes: [(CGColor, CGFloat)] = [
        (CGColor(gray: 1, alpha: 0.9), 7.5), (CGColor(srgbRed: 1, green: 0.27, blue: 0.2, alpha: 1), 4.5)]

    let screen: NSScreen
    private(set) var strokes: [[CGPoint]] = [[]]
    /// The lines of the picture this one adds to.
    private(set) var before: [[CGPoint]] = []
    private(set) var erased = false
    private(set) var pressing = false
    private var wasPressed = false
    private let panel: NSPanel
    private var layers: [CAShapeLayer] = []

    init(screen: NSScreen, before: [[CGPoint]] = []) {
        self.screen = screen
        self.before = before
        panel = NSPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .screenSaver
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        // Catches the mouse, so drawing with the button down never clicks or selects anything underneath.
        panel.ignoresMouseEvents = false
        panel.sharingType = .none
        panel.isReleasedWhenClosed = false
        let view = NSView(frame: CGRect(origin: .zero, size: screen.frame.size))
        view.wantsLayer = true
        // Barely there: enough to see that Draw is on.
        view.layer?.backgroundColor = CGColor(gray: 0, alpha: 0.10)
        for (color, width) in Self.strokes {
            let layer = CAShapeLayer()
            layer.frame = view.bounds
            layer.isGeometryFlipped = true
            layer.strokeColor = color
            layer.fillColor = nil
            layer.lineWidth = width
            layer.lineCap = .round
            layer.lineJoin = .round
            view.layer?.addSublayer(layer)
            layers.append(layer)
        }
        panel.contentView = view
        panel.orderFrontRegardless()
        NSCursor.crosshair.push()
        redraw()
    }

    /// `location` is in global coordinates. Points are kept from the top left of this screen.
    func add(_ location: CGPoint, pressed: Bool) {
        if pressed, !wasPressed {
            if pressing { strokes.append([]) } else { strokes = [[]] }
            pressing = true
        }
        wasPressed = pressed
        guard pressed || !pressing else { return }
        let p = CGPoint(x: min(max(0, location.x - screen.frame.minX), screen.frame.width),
                        y: min(max(0, screen.frame.maxY - location.y), screen.frame.height))
        if let last = strokes[strokes.count - 1].last, hypot(p.x - last.x, p.y - last.y) < 1.5 { return }
        strokes[strokes.count - 1].append(p)
        redraw()
    }

    /// The lines of the picture this one adds to, once it is sure that what is under them did not change.
    func adopt(_ lines: [[CGPoint]]) {
        guard !erased else { return }
        before = lines
        redraw()
    }

    func undo() {
        if let at = strokes.lastIndex(where: { !$0.isEmpty }) {
            strokes.removeSubrange(at...)
            strokes.append([])
        } else if !before.isEmpty {
            before.removeLast()
            erased = true
        }
        redraw()
    }

    func finish() -> [[CGPoint]] {
        let made = strokes.filter { $0.count > 1 }
        return (pressing ? made : made.map(DrawFrame.tidy)).map(DrawFrame.straighten)
    }

    private func redraw(_ lines: [[CGPoint]]? = nil) {
        let path = DrawFrame.path(lines ?? before + strokes)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layers.forEach { $0.path = path }
        CATransaction.commit()
    }

    func show(_ lines: [[CGPoint]], crop: CGRect) {
        redraw(lines)
        flash(crop)
    }

    /// Shows what was taken: a thin frame around the picture that fades with the line.
    private func flash(_ crop: CGRect) {
        let frame = CAShapeLayer()
        frame.frame = panel.contentView?.bounds ?? .zero
        frame.isGeometryFlipped = true
        frame.path = CGPath(roundedRect: crop.insetBy(dx: 1, dy: 1), cornerWidth: 8, cornerHeight: 8, transform: nil)
        frame.fillColor = CGColor(gray: 1, alpha: 0.10)
        frame.strokeColor = CGColor(gray: 1, alpha: 0.85)
        frame.lineWidth = 1.5
        panel.contentView?.layer?.addSublayer(frame)
    }

    func fade(quick: Bool = false) {
        let panel = panel
        panel.ignoresMouseEvents = true
        NSCursor.pop()
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = quick || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0.15 : 0.6
            panel.animator().alphaValue = 0
        }, completionHandler: {
            MainActor.assumeIsolated { panel.close() }
        })
    }
}
