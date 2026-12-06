import AppKit
import CoreImage
import ScreenCaptureKit
import SwiftUI
import VideoToolbox

// MARK: - What is behind the pill
//
// Glass skins refract a live capture of the screen under the pill's panel (the panel itself is
// excluded). The capture runs only while a glass skin is chosen and the pill is on screen: about
// 30 frames a second while the pill is open or working, 5 while it rests (1 for a nearly opaque skin). Once it tucks away the stream stops
// and keeps the last frame through the fade. Without Screen Recording permission nothing is captured and the glass
// falls back to a blur behind it; Flow never asks for the permission for this.

/// What the glass backdrop should do for the pill's current state. Pure so the idle rules can be tested.
enum PillBackdropPolicy {
    enum Mode: Equatable {
        /// Flat skin, hidden pill: no capture, no kept frame.
        case off
        /// Visible glass pill: live stream (see `fps(resting:)`).
        case live
        /// Tucked pill: stop the stream and keep its last frame through the fade.
        case hold
        /// Resting pill with no frame, or a stale one: capture one frame, then stop.
        case snapshot
    }

    /// Frames a second while the pill is open or working.
    static let activeFps = 30
    /// Frames a second while it rests. The resting pill is a few points tall, so a slower backdrop reads the
    /// same, and each frame costs a screen read-back plus a texture upload: at 30 a second the engine sat at
    /// about 26% of a core all day whenever anything moved behind the pill (sampled 3 Dec 2026; 5 a second plus a copy-free frame on 3 Dec evening).
    static let restingFps = 5
    /// Frames a second while a nearly opaque skin rests. Jet lets 6% of the picture through a sliver a few
    /// points tall, so nobody can see how fresh it is, and one frame a second costs next to nothing.
    static let restingOpaqueFps = 1
    /// A tint at least this opaque counts as nearly opaque.
    static let opaqueTint = 0.9

    static func fps(resting: Bool, tintOpacity: Double = 0) -> Int {
        guard resting else { return activeFps }
        return tintOpacity >= opaqueTint ? restingOpaqueFps : restingFps
    }

    /// A kept frame older than this is replaced the next time the pill rests.
    static let staleAfter: TimeInterval = 30

    static func mode(isGlass: Bool, isShown: Bool, resting: Bool, hasFrame: Bool, frameAge: TimeInterval,
                     tucked: Bool = false) -> Mode {
        guard isGlass, isShown else { return .off }
        // Hold the last frame through the fade, then do no capture while tucked.
        if resting && tucked { return .hold }
        return .live
    }
}

/// One captured frame, covering the panel exactly, plus how bright it is.
struct PillBackdropFrame: Equatable {
    let image: CGImage
    /// Average brightness 0...1, for legible ink on light glass.
    let luma: Double
    /// Points per pixel column of `image` (2 on Retina).
    let scale: CGFloat
    var displayID: CGDirectDisplayID? = nil

    static func == (a: PillBackdropFrame, b: PillBackdropFrame) -> Bool {
        a.image === b.image && a.luma == b.luma && a.displayID == b.displayID
    }
}

private struct PillBackdropKey: EnvironmentKey {
    static let defaultValue: PillBackdropFrame? = nil
}

extension EnvironmentValues {
    var pillBackdrop: PillBackdropFrame? {
        get { self[PillBackdropKey.self] }
        set { self[PillBackdropKey.self] = newValue }
    }
}

@MainActor
@Observable
final class PillBackdrop: NSObject {
    private(set) var frame: PillBackdropFrame?
    /// False when Screen Recording is not allowed: glass draws its fallback.
    private(set) var available = CGPreflightScreenCaptureAccess()

    /// Seconds since the kept frame was captured; infinite when there is none, or when it shows another display.
    var frameAge: TimeInterval {
        guard let frame, frame.displayID == nil || frame.displayID == displayID else { return .infinity }
        return CACurrentMediaTime() - frameAt
    }

    @ObservationIgnored private var stream: SCStream?
    @ObservationIgnored private var output: Output?
    @ObservationIgnored private var displayID: CGDirectDisplayID?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var captured: CGRect = .zero
    @ObservationIgnored private var fps: Int = 0
    @ObservationIgnored private var starting = false
    @ObservationIgnored private var frameAt: CFTimeInterval = 0
    @ObservationIgnored private var snapshotStartedAt: CFTimeInterval = 0
    /// What the latest request wants: a live stream, one snapshot frame, or nothing.
    @ObservationIgnored private var wanted: Wanted = .off
    /// When the pill last changed display, until the new display's first frame arrives (timed in events.jsonl).
    @ObservationIgnored private var switchedAt: CFTimeInterval?

    private enum Wanted { case off, live, snapshot }

    /// ScreenCaptureKit binds a stream to its original display. Updating the source rectangle
    /// alone would crop that old display with coordinates from the destination.
    func prepareForDisplay(of window: NSWindow) {
        let next = window.screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
        guard next != displayID else { return }
        halt()
        // 5 Dec 2026 ("the glass takes about a second on the other monitor"): the last frame stays until the new
        // display's first one arrives, so the pill fades in as glass instead of the flat fallback. `frameAge` treats it
        // as stale, so a resting pill still takes a fresh snapshot.
        if displayID != nil, frame != nil { switchedAt = CACurrentMediaTime() } else { frame = nil }
        displayID = next
    }

    /// Keeps the live capture in step with the panel: where it is, and how lively it should be.
    func follow(window: NSWindow, fps: Int) {
        available = CGPreflightScreenCaptureAccess()
        guard available, fps > 0, window.isVisible else { stop(); return }
        wanted = .live
        let rect = window.frame
        if stream == nil {
            guard !starting else { return }
            start(window: window, rect: rect, fps: fps)
            return
        }
        guard rect != captured || fps != self.fps else { return }
        captured = rect
        self.fps = fps
        guard let screen = window.screen else { return }
        let config = Self.configuration(rect: rect, screen: screen, fps: fps)
        stream?.updateConfiguration(config) { _ in }
    }

    /// Resting pill: stop the live stream but keep the last frame, so the glass keeps its backdrop.
    func hold() {
        wanted = .off
        halt()
    }

    /// Resting pill with no usable frame: capture one frame, then stop.
    func snapshot(window: NSWindow) {
        available = CGPreflightScreenCaptureAccess()
        guard available, window.isVisible else { stop(); return }
        wanted = .snapshot
        snapshotStartedAt = CACurrentMediaTime()
        if stream == nil, !starting { start(window: window, rect: window.frame, fps: 15) }
    }

    /// Turns the capture off and forgets the frame (skin is flat, or the pill is hidden).
    func stop() {
        wanted = .off
        halt()
        frame = nil
    }

    private func halt() {
        generation += 1
        starting = false
        stream?.stopCapture { _ in }
        stream = nil
        output = nil
        fps = 0
    }

    /// A snapshot is done once a frame from this request has arrived.
    private func finishSnapshotIfDone() {
        guard wanted == .snapshot, frame != nil, frameAt >= snapshotStartedAt else { return }
        halt()
    }

    private func start(window: NSWindow, rect: CGRect, fps: Int) {
        guard let screen = window.screen, let displayID else { return }
        starting = true
        let id = CGWindowID(window.windowNumber)
        let ticket = generation
        Task { @MainActor in
            defer { if generation == ticket { starting = false } }
            // All windows, not only on-screen ones: a stream started a beat before the panel was ordered in found no
            // panel to leave out, so the glass refracted its own icons ("XXX" for the cancel cross, 30 Nov 2026).
            // The window list is the slow part of a start (about a second the first time). A list kept from launch
            // is good enough: the filter excludes this whole app, not single windows (3 Dec 2026).
            // 5 Dec 2026: a kept list of any age is good enough when it has this display and this app, because the
            // filter only needs those two. It used to expire after 60 s, and a resting pill's stream never restarts, so
            // nearly every move to the other monitor paid the slow fetch again (about a second without glass).
            let pid = ProcessInfo.processInfo.processIdentifier
            var fromKept = false
            var stream: SCStream?
            var output: Output?
            for attempt in 0..<2 {
                var fetched: SCShareableContent?
                if attempt == 0, let kept = Self.kept,
                   kept.content.displays.contains(where: { $0.displayID == displayID }),
                   kept.content.applications.contains(where: { $0.processID == pid }) {
                    fetched = kept.content
                    fromKept = true
                    Self.warm()
                } else {
                    fromKept = false
                    fetched = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                    if let fetched { Self.kept = (fetched, CACurrentMediaTime()) }
                }
                guard let content = fetched,
                      generation == ticket, wanted != .off,
                      let display = content.displays.first(where: { $0.displayID == displayID }) else { return }
                // Leave out every Flow window (pill, cards, tooltips), not just the panel.
                let filter: SCContentFilter
                if let me = content.applications.first(where: { $0.processID == pid }) {
                    filter = SCContentFilter(display: display, excludingApplications: [me], exceptingWindows: [])
                } else {
                    let mine = content.windows.filter { $0.windowID == id || $0.owningApplication?.processID == pid }
                    filter = SCContentFilter(display: display, excludingWindows: mine)
                }
                let config = Self.configuration(rect: rect, screen: screen, fps: fps)
                let path = fromKept ? "kept" : "fetched"
                let made = Output { [weak self] image, luma in
                    Task { @MainActor in
                        guard let self, self.generation == ticket, self.wanted != .off else { return }
                        self.frame = PillBackdropFrame(image: image, luma: luma,
                                                       scale: screen.backingScaleFactor, displayID: displayID)
                        self.frameAt = CACurrentMediaTime()
                        if let at = self.switchedAt {
                            self.switchedAt = nil
                            Telemetry.log("pill.backdrop.switch", properties: [
                                "ms": Int(((self.frameAt - at) * 1000).rounded()), "list": path])
                        }
                        self.finishSnapshotIfDone()
                    }
                }
                let candidate = SCStream(filter: filter, configuration: config, delegate: nil)
                do {
                    try candidate.addStreamOutput(made, type: .screen, sampleHandlerQueue: Output.queue)
                    try await candidate.startCapture()
                    stream = candidate
                    output = made
                    break
                } catch {
                    PillDebugLog.write("backdrop capture failed (\(path)): \(error.localizedDescription)")
                    // A kept list from before a display was reconnected can name a display that is gone: read it again once.
                    if fromKept { Self.kept = nil; continue }
                    return
                }
            }
            guard let stream, let output else { return }
            // Asked to stop while this was starting: shut it down instead of keeping it.
            guard generation == ticket, wanted != .off else { stream.stopCapture { _ in }; return }
            self.stream = stream
            self.output = output
            self.captured = rect
            self.fps = fps
            self.finishSnapshotIfDone()
        }
    }

    private static var kept: (content: SCShareableContent, at: CFTimeInterval)?
    private static var warming = false

    /// Reads the window list ahead of time (launch, screen change, after each start) so a glass pill has its
    /// backdrop on its first frame instead of about a second later.
    static func warm() {
        guard CGPreflightScreenCaptureAccess(), !warming else { return }
        warming = true
        Task { @MainActor in
            defer { warming = false }
            if let c = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false) {
                kept = (c, CACurrentMediaTime())
            }
        }
    }

    /// Captures the panel's rectangle on its display at the display's pixel density.
    private static func configuration(rect: CGRect, screen: NSScreen, fps: Int) -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        let display = screen.frame
        // Display-local, top-left origin.
        config.sourceRect = CGRect(x: rect.minX - display.minX, y: display.maxY - rect.maxY,
                                   width: rect.width, height: rect.height)
        config.width = Int(rect.width * screen.backingScaleFactor)
        config.height = Int(rect.height * screen.backingScaleFactor)
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(1, fps)))
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.showsCursor = false
        config.queueDepth = 3
        return config
    }

    /// Turns frames into images off the main thread; brightness is measured twice a second.
    private final class Output: NSObject, SCStreamOutput, @unchecked Sendable {
        static let queue = DispatchQueue(label: "flow.pill.backdrop", qos: .userInteractive)
        private let context = CIContext(options: [.cacheIntermediates: false])
        private let deliver: (CGImage, Double) -> Void
        private var luma = 0.5
        private var lastLuma: CFTimeInterval = 0

        init(deliver: @escaping (CGImage, Double) -> Void) { self.deliver = deliver }

        func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
            guard type == .screen, sampleBuffer.isValid, let buffer = sampleBuffer.imageBuffer else { return }
            // Wrap the captured surface instead of re-rendering it through Core Image: that render was most of the
            // engine's resting CPU (sampled 3 Dec 2026). The image keeps the buffer alive, which is one of three.
            var wrapped: CGImage?
            VTCreateCGImageFromCVPixelBuffer(buffer, options: nil, imageOut: &wrapped)
            let image = CIImage(cvPixelBuffer: buffer)
            guard let cg = wrapped ?? context.createCGImage(image, from: image.extent) else { return }
            let now = CACurrentMediaTime()
            if now - lastLuma > 0.5 {
                lastLuma = now
                luma = Self.averageLuma(image, context: context)
            }
            deliver(cg, luma)
        }

        static func averageLuma(_ image: CIImage, context: CIContext) -> Double {
            guard let filter = CIFilter(name: "CIAreaAverage",
                                        parameters: [kCIInputImageKey: image, kCIInputExtentKey: CIVector(cgRect: image.extent)]),
                  let output = filter.outputImage else { return 0.5 }
            var pixel = [UInt8](repeating: 0, count: 4)
            context.render(output, toBitmap: &pixel, rowBytes: 4, bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                           format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
            return (0.2126 * Double(pixel[0]) + 0.7152 * Double(pixel[1]) + 0.0722 * Double(pixel[2])) / 255
        }
    }
}

extension PillBackdropFrame {
    /// A still frame from a rendered view (offscreen inspection and previews).
    @MainActor static func still<V: View>(_ view: V, size: CGSize, scale: CGFloat = 2) -> PillBackdropFrame? {
        let renderer = ImageRenderer(content: view.frame(width: size.width, height: size.height))
        renderer.scale = scale
        guard let image = renderer.cgImage else { return nil }
        let ci = CIImage(cgImage: image)
        let luma = brightness(ci)
        return PillBackdropFrame(image: image, luma: luma, scale: scale)
    }

    private static func brightness(_ image: CIImage) -> Double {
        let context = CIContext()
        guard let filter = CIFilter(name: "CIAreaAverage",
                                    parameters: [kCIInputImageKey: image, kCIInputExtentKey: CIVector(cgRect: image.extent)]),
              let output = filter.outputImage else { return 0.5 }
        var pixel = [UInt8](repeating: 0, count: 4)
        context.render(output, toBitmap: &pixel, rowBytes: 4, bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                       format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
        return (0.2126 * Double(pixel[0]) + 0.7152 * Double(pixel[1]) + 0.0722 * Double(pixel[2])) / 255
    }
}

/// `Flow --measure-backdrop OUT.json` (5 Dec 2026): what a display switch costs the glass, per display. "fetched" is a
/// fresh window-list read plus a stream start to its first frame (the old path once the kept list was a minute old);
/// "kept" is a stream start on a list already in hand (the new path). Needs Screen Recording, so launch it with
/// `open -g -n <app> --args --measure-backdrop OUT.json`. Captures a 440x220 patch; nothing is saved but numbers.
@MainActor enum PillBackdropProbe {
    private final class First: NSObject, SCStreamOutput, @unchecked Sendable {
        var done: CheckedContinuation<Void, Never>?
        func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
            guard type == .screen, sampleBuffer.isValid, sampleBuffer.imageBuffer != nil else { return }
            done?.resume(); done = nil
        }
    }

    private static func ms(since t: CFTimeInterval) -> Int { Int(((CACurrentMediaTime() - t) * 1000).rounded()) }

    /// Stream start to first frame on one display, in ms; nil when it failed or took over 5 s.
    private static func firstFrame(_ content: SCShareableContent, display: SCDisplay, screen: NSScreen) async -> Int? {
        let pid = ProcessInfo.processInfo.processIdentifier
        let filter = content.applications.first(where: { $0.processID == pid })
            .map { SCContentFilter(display: display, excludingApplications: [$0], exceptingWindows: []) }
            ?? SCContentFilter(display: display, excludingWindows: [])
        let config = SCStreamConfiguration()
        config.sourceRect = CGRect(x: max(0, display.frame.width / 2 - 220), y: max(0, display.frame.height - 260), width: 440, height: 220)
        config.width = Int(440 * screen.backingScaleFactor); config.height = Int(220 * screen.backingScaleFactor)
        config.minimumFrameInterval = CMTime(value: 1, timescale: 5)
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.showsCursor = false
        let output = First()
        let stream = SCStream(filter: filter, configuration: config, delegate: nil)
        let t = CACurrentMediaTime()
        do {
            try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: DispatchQueue(label: "flow.probe"))
            let timeout = Task { try? await Task.sleep(nanoseconds: 5_000_000_000); output.done?.resume(); output.done = nil }
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                output.done = c
                stream.startCapture { error in if error != nil { output.done?.resume(); output.done = nil } }
            }
            timeout.cancel()
        }
        catch { return nil }
        let took = ms(since: t)
        try? await stream.stopCapture()
        return took < 5000 ? took : nil
    }

    static func run(rounds: Int = 3) async -> [String: Any] {
        guard CGPreflightScreenCaptureAccess() else { return ["error": "no Screen Recording permission"] }
        var fetches: [Int] = []
        var kept: SCShareableContent?
        for _ in 0..<3 {
            let t = CACurrentMediaTime()
            kept = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            fetches.append(ms(since: t))
        }
        guard let content = kept else { return ["error": "no window list", "fetch_ms": fetches] }
        var rows: [[String: Any]] = []
        for screen in NSScreen.screens {
            guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID,
                  let display = content.displays.first(where: { $0.displayID == id }) else { continue }
            var keptMs: [Int] = [], fetchedMs: [Int] = []
            for _ in 0..<rounds {
                if let k = await firstFrame(content, display: display, screen: screen) { keptMs.append(k) }
                let t = CACurrentMediaTime()
                if let fresh = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false),
                   let d = fresh.displays.first(where: { $0.displayID == id }),
                   await firstFrame(fresh, display: d, screen: screen) != nil {
                    fetchedMs.append(ms(since: t))
                }
            }
            rows.append(["display": Int(id), "scale": Double(screen.backingScaleFactor), "kept_ms": keptMs, "fetched_ms": fetchedMs])
        }
        return ["fetch_ms": fetches, "displays": rows]
    }
}
