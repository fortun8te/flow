import SwiftUI
import AppKit

// MARK: - The film clock
//
// Offscreen films only: a frame's own time and its own wave, so the bars, the spinner and the glow of frame 37
// look the same on every run. Nil in the app, where every view reads the real clock.

final class PillFilmClock: Equatable {
    var time: Double = 0
    /// Seconds since the face on screen arrived.
    var faceAge: Double = 10
    var smoother: PillWaveSmoother?
    static func == (a: PillFilmClock, b: PillFilmClock) -> Bool { a === b }
}

private struct PillFilmClockKey: EnvironmentKey { static let defaultValue: PillFilmClock? = nil }

extension EnvironmentValues {
    var pillFilm: PillFilmClock? {
        get { self[PillFilmClockKey.self] }
        set { self[PillFilmClockKey.self] = newValue }
    }
}

#if DEBUG
import AVFoundation

/// One film: what the engine and the pointer do, on a clock.
struct PillFilmScript {
    typealias Change = (inout PillLookInput) -> Void
    let name: String
    var dock: PillDockEdge = .bottom
    var notch = false
    let duration: Double
    /// Seconds the work's glow expects.
    var expected = 1.2
    let events: [(Double, Change)]

    struct Shot { var time: Double; var input: PillLookInput; var glow: PillGlowTrack? }

    /// The looks in order, with the held sweep and the hands-free tip put in.
    var shots: [Shot] {
        var input = PillLookInput()
        input.dock = dock
        input.underNotch = notch
        input.notchWidth = PillFilmStage.notch.width
        input.notchRadius = PillFilmStage.radius
        input.mic = .laptop
        input.micName = "MacBook"
        var out = [Shot(time: -1, input: input, glow: nil)]
        var glow: PillGlowTrack?
        for (time, change) in events {
            let before = input
            change(&input)
            let working: (PillPhase) -> Bool = { $0 == .transcribing || $0 == .polishingSelection }
            input.lockTipVisible = input.phase == .locked
            var at = time
            if working(input.phase), !working(before.phase) {
                glow = PillGlowTrack(kind: input.phase == .transcribing ? .dictation : .polish, start: time, expected: expected)
            } else if working(before.phase), input.phase == .idle || input.phase == .polishDone, !input.showingError, input.notice == nil {
                glow?.complete(at: time)
                out.append(Shot(time: time, input: before, glow: glow))
                at = time + PillGlowTrack.holdSeconds
                glow = nil
            } else if !working(input.phase) { glow = nil }
            out.append(Shot(time: at, input: input, glow: glow))
            if input.phase == .locked, before.phase != .locked {
                var later = input
                later.lockTipVisible = false
                input.lockTipVisible = false
                out.append(Shot(time: at + PillRules.lockTipSeconds, input: later, glow: glow))
            }
        }
        // An event that comes before a held or timed one replaces it.
        var ordered: [Shot] = []
        for shot in out {
            ordered.removeAll { $0.time > shot.time }
            ordered.append(shot)
        }
        return ordered
    }

    /// A voice: syllables, a breath, and the odd loud word.
    static func voice(_ t: Double) -> Double {
        let syllable = pow(max(0, sin(t * 2 * .pi * 3.1 + 0.6 * sin(t * 5))), 1.4)
        let phrase = 0.55 + 0.45 * sin(t * 1.9 + 0.5)
        return min(1, 0.04 + 0.62 * syllable * phrase)
    }

    @MainActor static let all: [PillFilmScript] = {
        let select = FlowPillNotice.wispr(forToast: "Couldn't read selected text. Select text to polish.")
        let mic = FlowPillNotice(kind: .microphone, message: "Microphone not responding. Check your microphone and permissions.")
        func phase(_ p: PillPhase) -> Change { { $0.phase = p; $0.notice = nil; $0.showingError = false } }
        let dictate: [(Double, Change)] = [(0.3, phase(.recording)), (2.0, phase(.transcribing)), (3.2, phase(.idle))]
        let handsFree: [(Double, Change)] = [(0.3, phase(.recording)), (0.44, phase(.locked)), (3.6, phase(.transcribing)), (4.8, phase(.idle))]
        let polish: [(Double, Change)] = [(0.3, phase(.polishingSelection)), (2.1, phase(.polishDone)), (3.6, phase(.idle))]
        // Words as they come from the recogniser: a few at a time, and now and then one is corrected.
        let liveWords: [(Double, Change)] = zip(stride(from: 1.1, to: 5, by: 0.45), [
            "so the", "So the plan", "So, the plan for tomorrow", "So the plan for tomorrow is to sent", "So the plan for tomorrow is to send Ana the",
            "So the plan for tomorrow is to send Ana the draft first", "So the plan for tomorrow is to send Ana the draft. First, and then",
            "So the plan for tomorrow is to send Ana the draft first, and then book the studio",
        ]).map { at, text in (at, { $0.livePolishText = text }) }
        // The recogniser as it really doubts, look by look, through the same steadying as in the app.
        var steady = LiveSteady()
        let doubt: [(Double, Change)] = zip(stride(from: 0.8, to: 6, by: 0.25), [
            "So", "So, the", "So, the mail goes", "So, when the mail goes out", "So, the mail goes out", "So, the mail goes out on Friday",
            "So, when the mail goes out on Friday and", "So, the mail goes out on Friday and", "So, when the mail goes out on Friday and the",
            "So, when the mail goes out on Friday and the banner", "So, when the mail goes out on Friday, and the", "So, when the mail goes out on Friday, and the banner can",
            "So, when the mail goes out on Friday and the banner can wait", "So, when the mail goes out on Friday and the banner can wait until Monday",
            "So, when the mail goes out on Friday, and the banner can wait until Monday, we", "So, when the mail goes out on Friday, and the banner can wait until Monday, we have",
            "So, when the mail goes out on Friday and the banner can wait until Monday, we have time",
        ]).map { at, text in let shown = steady.take(text); return (at, { $0.livePolishText = shown.isEmpty ? nil : shown }) }
        var list: [PillFilmScript] = [
            .init(name: "01-dictate", duration: 4.0, events: dictate),
            .init(name: "02-handsfree", duration: 5.6, events: handsFree),
            .init(name: "03-polish", duration: 4.4, expected: 1.8, events: polish),
            .init(name: "04-hover", duration: 2.2, events: [
                (0.2, { $0.hovered = true }), (0.8, { $0.hoveredSegment = .dictate; $0.tipVisible = true }),
                (1.2, { $0.hoveredSegment = .wand }), (1.6, { $0.hovered = false; $0.tipVisible = false; $0.hoveredSegment = nil })]),
            .init(name: "05-tap-cancel", duration: 2.2, events: [
                (0.2, phase(.recording)), (0.45, phase(.cancelled)), (1.6, phase(.idle))]),
            .init(name: "06-error", duration: 3.6, events: [
                (0.2, phase(.polishingSelection)), (0.9, { $0.phase = .idle; $0.showingError = true; $0.notice = select }),
                (2.8, { $0.notice = nil; $0.showingError = false })]),
            .init(name: "07-changes", duration: 3.4, events: [
                (0.0, phase(.polishDone)), (0.6, { $0.changes = PillFilmScript.sample }), (2.4, { $0.phase = .idle; $0.changes = nil })]),
            .init(name: "08-card", duration: 3.0, events: [
                (0.0, phase(.recording)), (0.6, { $0.phase = .idle; $0.notice = mic }), (2.2, { $0.notice = nil })]),
            // Interrupted.
            .init(name: "20-reverse-open", duration: 1.4, events: [(0.2, phase(.recording)), (0.29, phase(.idle)), (0.42, phase(.recording)), (0.9, phase(.idle))]),
            .init(name: "21-new-dictation", duration: 2.6, events: [
                (0.0, phase(.recording)), (0.5, phase(.transcribing)), (0.68, phase(.recording)), (1.4, phase(.transcribing)), (1.9, phase(.idle)), (2.18, phase(.recording))]),
            .init(name: "22-polish-again", duration: 2.8, events: [
                (0.0, phase(.polishDone)), (0.5, phase(.polishingSelection)), (0.62, phase(.recording)), (1.3, phase(.transcribing)), (1.8, phase(.polishDone))]),
            .init(name: "23-text-length", duration: 2.6, events: [
                (0.1, { $0.phase = .polishingSelection; $0.polishTitle = "Normal · Loading" }), (0.7, { $0.polishTitle = "Normal Polish" }),
                (0.8, { $0.polishTitle = "Potato · Loading" }), (1.5, { $0.polishTitle = "Potato Polish" })]),
            .init(name: "24-live-words", duration: 6.4, events: [(0.1, phase(.recording)), (0.5, phase(.locked))] + liveWords + [(5.2, phase(.transcribing)), (5.9, phase(.undoPaste))]),
            .init(name: "25-live-doubt", duration: 5.4, events: [(0.1, phase(.recording)), (0.5, phase(.locked))] + doubt),
        ]
        for dock in PillDockEdge.allCases where dock != .bottom {
            list.append(.init(name: "30-" + dock.rawValue, dock: dock, duration: 5.6, events: handsFree))
            list.append(.init(name: "31-" + dock.rawValue, dock: dock, duration: 4.4, expected: 1.8, events: polish))
        }
        list.append(.init(name: "30-top-notch", dock: .top, notch: true, duration: 5.6, events: handsFree))
        list.append(.init(name: "31-top-notch", dock: .top, notch: true, duration: 4.4, expected: 1.8, events: polish))
        return list
    }()

    static let sample = PolishDiff(
        original: "ok so teh spring sale mail goes out on friday an dthe banner can wait",
        polished: "Ok, so the spring sale mail goes out on Friday and the banner can wait.")
}

/// Draws a film's pill at a time. Each version of the pill has its own actor; the scripts and the camera are shared.
@MainActor protocol PillFilmActor: AnyObject {
    init(script: PillFilmScript, skin: PillSkin)
    func frame(at time: Double) -> AnyView
}

enum PillFilmStage {
    static let notch = CGSize(width: 185, height: 32)
    static let radius: CGFloat = 8
}

/// The pill as the app draws it: the same motor and the same view, on the film's clock.
@MainActor final class PillFilmPlayer: PillFilmActor {
    let script: PillFilmScript, skin: PillSkin
    private var shots: [PillFilmScript.Shot]
    private var input: PillLookInput
    private let motor = PillMotor()
    private let clock = PillFilmClock()

    init(script: PillFilmScript, skin: PillSkin) {
        self.script = script
        self.skin = script.notch ? skin.underNotch() : skin
        shots = script.shots
        input = shots[0].input
    }

    func frame(at t: Double) -> AnyView {
        while let next = shots.first, next.time <= t {
            shots.removeFirst()
            let look = PillLookBuilder.look(next.input, skin: skin)
            let motion = PillTransitions.spring(from: input.phase, to: next.input.phase, face: look.face, motion: skin.motion)
            motor.aim(look, geometry: PillLayoutEngine.geometry(look, dock: next.input.dock, in: PillLayout.panelSize, skin: skin),
                      dock: next.input.dock, spring: motion.spring, head: motion.head, glow: next.glow, at: next.time)
            input = next.input
        }
        clock.time = t
        let level = Float(PillFilmScript.voice(t))
        return AnyView(PillFrameView(frame: motor.frame(at: t), live: PillLiveValues(levels: [], barLevel: 0, meter: { level }),
                                     actions: PillActions(), pointer: PillPointer(), waves: motor.smoother)
            .frame(width: PillLayout.panelSize.width, height: PillLayout.panelSize.height, alignment: .topLeading)
            .clipped()
            // Under a notch the panel reaches up behind its rounded corners.
            .offset(y: script.notch ? -PillFilmStage.radius : 0)
            .environment(\.pillFilm, clock)
            .environment(\.pillSkin, skin))
    }
}

@MainActor
enum PillFilm {
    /// The part of the panel a film shows, in panel points (menu bar included above a top dock).
    static func focus(_ script: PillFilmScript) -> CGRect {
        let size = PillLayout.panelSize
        let short = CGSize(width: 260, height: 84)
        let tall = ["07-changes", "08-card"].contains(script.name) ? CGSize(width: 400, height: 250) : short
        let side = CGSize(width: 260, height: 190)
        let s = script.dock.isSide ? side : tall
        let x = script.dock.pin.x * (size.width - s.width)
        let y = script.dock.isSide ? (size.height - s.height) / 2 : script.dock.pin.y * (size.height - s.height)
        return CGRect(x: x, y: y, width: s.width, height: s.height)
    }

    static func record(_ script: PillFilmScript, actor: any PillFilmActor.Type, skin: PillSkin, backdrop: PillInspectionBackdrop,
                       scale: CGFloat, to url: URL) async throws {
        let player = actor.init(script: script, skin: skin)
        let bar: CGFloat = script.dock.pin.y == 0 && !script.dock.isSide ? 32 : 0
        var focus = focus(script)
        focus.origin.y -= bar
        focus.size.height += bar
        let pixels = CGSize(width: focus.width * scale, height: focus.height * scale)
        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let track = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.proRes422HQ, AVVideoWidthKey: Int(pixels.width), AVVideoHeightKey: Int(pixels.height)])
        track.expectsMediaDataInRealTime = false
        let pool = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: track, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: Int(pixels.width), kCVPixelBufferHeightKey as String: Int(pixels.height)])
        writer.add(track)
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)
        let bounds = PillLayout.panelSize
        for index in 0..<Int(script.duration * 60) {
            let content = ZStack(alignment: .topLeading) {
                backdrop.view(size: CGSize(width: bounds.width, height: bounds.height + bar))
                    .frame(width: bounds.width, height: bounds.height + bar).offset(y: -bar)
                if bar > 0 {
                    Rectangle().fill(Color(white: 0.13, opacity: 0.94)).frame(width: bounds.width, height: bar).offset(y: -bar)
                }
                player.frame(at: Double(index) / 60)
                if script.notch {
                    UnevenRoundedRectangle(bottomLeadingRadius: 8, bottomTrailingRadius: 8, style: .continuous).fill(Color.black)
                        .frame(width: PillFilmStage.notch.width, height: bar).offset(x: (bounds.width - PillFilmStage.notch.width) / 2, y: -bar)
                }
            }
            .frame(width: bounds.width, height: bounds.height, alignment: .topLeading)
            .offset(x: -focus.minX, y: -focus.minY)
            .frame(width: focus.width, height: focus.height, alignment: .topLeading)
            .clipped()
            .environment(\.pillRendersOffscreen, true)
            .environment(\.colorScheme, .dark)
            .transaction { $0.disablesAnimations = true }
            let renderer = ImageRenderer(content: content)
            renderer.scale = scale
            guard let image = renderer.cgImage, let store = pool.pixelBufferPool else { throw CocoaError(.fileWriteUnknown) }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, store, &buffer)
            guard let buffer else { throw CocoaError(.fileWriteUnknown) }
            CVPixelBufferLockBaseAddress(buffer, [])
            let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: Int(pixels.width), height: Int(pixels.height),
                                    bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                    space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                    bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
            context?.draw(image, in: CGRect(origin: .zero, size: pixels))
            CVPixelBufferUnlockBaseAddress(buffer, [])
            while !track.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(4)) }
            pool.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(index), timescale: 60))
        }
        track.markAsFinished()
        await writer.finishWriting()
    }

    /// `FLOW_INSPECTION_FILM=01,02` (name prefixes, or `all`) records films next to the other renders.
    static func run(_ wanted: String, to directory: URL, skins: [PillSkin], actor: any PillFilmActor.Type) async throws {
        let env = ProcessInfo.processInfo.environment
        let names = wanted.split(separator: ",").map(String.init)
        let backdrop = PillInspectionBackdrop(rawValue: env["FLOW_INSPECTION_BACKDROP"] ?? "") ?? .dark
        let scale = CGFloat(Double(env["FLOW_INSPECTION_SCALE"] ?? "") ?? 2)
        for skin in skins {
            for script in PillFilmScript.all where wanted == "all" || names.contains(where: { script.name.hasPrefix($0) }) {
                try await record(script, actor: actor, skin: skin, backdrop: backdrop, scale: scale,
                                 to: directory.appendingPathComponent("\(script.name).mov"))
                print(script.name)
                fflush(stdout)
            }
        }
    }
}
#endif
