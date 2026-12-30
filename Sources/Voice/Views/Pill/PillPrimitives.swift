import SwiftUI
import AppKit

// MARK: - Layout helpers shared by every pill view

extension View {

}

/// A slight dim while pressed, applied on the press itself (no animation, so it lands within a frame).
struct PillNoPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.contentShape(Rectangle()).opacity(configuration.isPressed ? 0.72 : 1)
    }
}

// MARK: - Waveform

/// The live bars. Loudness goes through a perceptual curve and an automatic gain that follows
/// the recent peak, so a whisper still moves the bars; while the microphone is live a faint
/// shimmer keeps them from ever lying flat. Each bar is the rest length x that level x a centre
/// bulge x a slow travelling wave.
struct PillWaveform: View {
    let levels: [Float]
    var meeting = false
    var animated = true
    /// Meeting bars shrink to dots while the recording is paused.
    var collapsed = false
    /// Dictation: the engine's 0...1 bar level (AudioCaptureService.barLevel).
    var barLevel: Float?
    /// Solid ink once the microphone is live; faint before and after.
    var live = true
    /// The same in between, while the pill goes from one to the other. Nil: just `live`.
    var voice: Double?
    /// 0...1: a slow wave runs through the bars while the pill writes.
    var busy = 0.0
    /// Dictation: read on the bars' own clock, so a new level redraws the bars and nothing else.
    var meter: (@MainActor () -> Float)?
    /// The pill's one wave, kept across every face that shows it.
    var shared: PillWaveSmoother?
    var vertical = false
    var tint: Color?
    @Environment(\.pillSkin) private var skin
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.pillFilm) private var film
    @State private var ownSmoother = PillWaveSmoother()
    private var smoother: PillWaveSmoother { film?.smoother ?? shared ?? ownSmoother }

    private static let wave: [(Double, Double)] = [(0, 1), (0.2, 1.2), (0.4, 1.5), (0.8, 1.1), (0.9, 1.3), (1, 1)]

    private var count: Int { meeting ? skin.waveform.meetingBarCount : skin.waveform.barCount }
    private var length: CGFloat { (meeting ? skin.waveform.meetingLength : skin.waveform.length) + 8 }
    private var across: CGFloat { meeting ? 24 : 18 }

    private var meetingLevel: Double {
        let recent = levels.suffix(3)
        guard !recent.isEmpty else { return 0 }
        return min(1, max(0, Double(recent.reduce(0, +)) / Double(recent.count)))
    }

    /// CSS ease-in-out between the wave's keyframes.
    private static func easeInOut(_ x: Double) -> Double {
        var lo = 0.0, hi = 1.0, t = x
        for _ in 0..<12 {
            let bx = 3 * (1 - t) * (1 - t) * t * 0.42 + 3 * (1 - t) * t * t * 0.58 + t * t * t
            if bx < x { lo = t } else { hi = t }
            t = (lo + hi) / 2
        }
        return 3 * (1 - t) * t * t + t * t * t
    }

    static func waveMultiplier(_ time: Double) -> Double {
        let t = time - time.rounded(.down)
        for index in 1..<wave.count where t <= wave[index].0 {
            let (t0, v0) = wave[index - 1], (t1, v1) = wave[index]
            let x = t1 > t0 ? (t - t0) / (t1 - t0) : 1
            return v0 + (v1 - v0) * easeInOut(x)
        }
        return 1
    }

    private func bulge(_ index: Int) -> Double {
        let distance = abs(Double(count - 1) / 2 - Double(index))
        return meeting ? max(0, 1 - distance * 18 / 48) : max(0, 1 - distance * distance / 48)
    }

    var body: some View {
        let style = skin.waveform
        let ink = tint ?? skin.palette.ink, faint = tint?.opacity(0.85) ?? skin.palette.inkFaint
        let strength = min(1, max(0, voice ?? (live ? 1 : 0), busy * PillToken.barWorkInk.now, barLevel != nil || meter != nil ? PillToken.barQuietInk.now : 0))
        let dictation = barLevel != nil || meter != nil
        let working = animated && !reduceMotion && busy > 0
        let moving = animated && !reduceMotion && (voice ?? 1) > 0
        // No idle frame loop for a static face. A fresh microphone reading still
        // invalidates this view, and the meter remains readable under Reduce Motion.
        let still = !working && (voice == 0 || (!moving && (meter?() ?? barLevel ?? 0) < Float(PillWaveSmoother.gate) && smoother.value == 0))
        TimelineView(.animation(minimumInterval: reduceMotion ? 1.0 / 24 : 1.0 / 60, paused: still)) { tick in
            let now = film?.time ?? tick.date.timeIntervalSinceReferenceDate
            // Dictation: 0...1 of the bar's room. Meetings keep their older level source.
            let fill: Double? = !dictation ? nil : voice == 0 ? 0
                : smoother.step(toward: Double(meter?() ?? barLevel ?? 0), at: now) * (voice ?? 1)
            let trail = moving && !meeting ? smoother.envelope : nil
            let scale: Double = max(1, meetingLevel * (meeting ? 2 : style.gain))
            let shimmer = strength > 0 && dictation && moving
            // The wave starts before the first bar and leaves past the last one, so it never pops in or out.
            let head = working ? (now / max(0.1, PillToken.workPulseSpeed.now)).truncatingRemainder(dividingBy: 1) * 1.7 - 0.35 : 0
            let solid = meeting ? (collapsed ? 0 : 1) : (dictation ? strength : (meetingLevel > 0.02 ? 1 : 0))
            let shade = solid >= 1 ? ink : solid <= 0 ? faint : faint.mix(with: ink, by: solid)
            // A canvas keeps fractional bar lengths; stacked views would snap them to whole points.
            Canvas { context, size in
                let along = vertical ? size.height : size.width
                let room = vertical ? size.width : size.height
                let total = CGFloat(count) * style.barWidth + CGFloat(count - 1) * (style.barPitch - style.barWidth)
                let start = (along - total) / 2
                // One path and one fill for all bars: they share their colour.
                var bars = Path()
                for index in 0..<count {
                    let order = index < (count + 1) / 2 ? index : index - count
                    let wave = moving ? 1 + (Self.waveMultiplier(now - 0.1 * Double(order)) - 1) * style.wave : 1
                    // A faint travelling shimmer while live: never a flat line, even in silence.
                    // Added in points near rest, not multiplied, so it never stretches loud bars to the edge.
                    let glint: CGFloat = shimmer ? 1.5 * strength * CGFloat(0.5 + 0.5 * sin(now * 4.2 - Double(index) * 0.7)) : 0
                    let barLength: CGFloat = {
                        if collapsed { return style.barWidth }
                        if meeting { return min(room * 0.88, 18, max(style.barWidth, 2 * style.restLength * scale * bulge(index) * wave)) }
                        guard let fill else { return style.restLength }
                        // The tallest bar tops out at 88% of the room: lively, never pinned flat against the edge.
                        // The centre leads each syllable. Outside bars follow the same
                        // audio envelope a little later, with no synthetic peak on silence.
                        let distance = abs(Double(index) - Double(count - 1) / 2)
                        let lag = min(1, distance / max(1, Double(count - 1) / 2))
                        let energy = trail.map { $0.level(at: lag) * (voice ?? 1) } ?? fill
                        let shaped = min(0.88, energy * (0.35 + 0.65 * bulge(index)) * wave)
                        let reach = style.restLength + (room - style.restLength) * CGFloat(shaped)
                        let near = (Double(index) / Double(max(1, count - 1)) - head) / 0.17
                        let pulse = working ? CGFloat(busy * PillToken.workPulse.now * exp(-near * near)) : 0
                        return min(room, max(style.restLength, reach + glint * CGFloat(1 - shaped) + pulse))
                    }()
                    let a = start + CGFloat(index) * style.barPitch
                    let b = (room - barLength) / 2
                    let rect = vertical ? CGRect(x: b, y: a, width: barLength, height: style.barWidth)
                                        : CGRect(x: a, y: b, width: style.barWidth, height: barLength)
                    let radius = style.roundEnds ? min(rect.width, rect.height) / 2 : 0
                    bars.addRoundedRect(in: rect, cornerSize: CGSize(width: radius, height: radius))
                }
                context.fill(bars, with: .color(shade))
            }
        }
        .frame(width: vertical ? across : length, height: vertical ? length : across)
        .accessibilityHidden(true)
    }
}

/// Turns the engine's 0...1 level into bar height: a gate for room noise, a perceptual curve,
/// an automatic gain against the recent peak (half-life one second, never below `minimumPeak`,
/// so a whisper reaches about 40% and speech 70-90%), then a fast attack (30 ms) and a slower
/// release (150 ms). Frame-rate independent.
final class PillWaveSmoother {
    static let gate = 0.02
    static let headroom = 1.18
    static let curve = 0.5
    static let minimumPeak = 0.45
    static let attack = 0.03
    static let release = 0.15
    private(set) var value: Double = 0
    private(set) var peak = PillWaveSmoother.minimumPeak
    /// Three time-based responses, shared by every bar. No per-frame sample buffers.
    struct Envelope {
        var centre = 0.0
        var mid = 0.0
        var edge = 0.0

        func level(at distance: Double) -> Double {
            let t = min(1, max(0, distance)) * 2
            return t <= 1 ? centre + (mid - centre) * t : mid + (edge - mid) * (t - 1)
        }

        mutating func advance(_ sample: Double, dt: Double) {
            centre = sample
            mid += (centre - mid) * (1 - exp(-dt / 0.034))
            edge += (mid - edge) * (1 - exp(-dt / 0.052))
            if centre == 0 && max(mid, edge) < 0.001 { mid = 0; edge = 0 }
        }
    }

    private(set) var envelope = Envelope()
    private var last: Double?

    /// The shaped 0...1 level for a raw level, updating the gain.
    func shape(_ raw: Double, dt: Double) -> Double {
        let level = raw < Self.gate ? 0 : pow(min(1, raw), Self.curve)
        peak = max(Self.minimumPeak, max(level, peak * pow(0.5, dt)))
        return min(1, level / (peak * Self.headroom))
    }

    func step(toward target: Double, at time: Double) -> Double {
        // A new dictation starts from flat bars, not from the last word of the one before.
        if let last, time - last > 0.6 { value = 0; envelope = Envelope() }
        let dt = last.map { min(0.2, max(0, time - $0)) } ?? (1.0 / 60)
        last = time
        guard dt > 0 else { return value }
        let shaped = shape(target, dt: dt)
        let tau = shaped > value ? Self.attack : Self.release
        value += (shaped - value) * (1 - exp(-dt / tau))
        if shaped == 0, value < 0.001 { value = 0 }
        envelope.advance(value, dt: dt)
        return value
    }
}

// MARK: - Round control

/// A small round button inside a pill (hands-free cancel and finish, the meeting stop).
struct PillRoundControl<Glyph: View>: View {
    let label: String
    let fill: Color
    var diameter: CGFloat
    let action: (() -> Void)?
    var onHover: (Bool) -> Void = { _ in }
    @ViewBuilder let glyph: Glyph
    @State private var hovering = false

    var body: some View {
        Button { action?() } label: {
            ZStack {
                Circle().fill(fill).frame(width: diameter, height: diameter)
                    .brightness(hovering && action != nil ? 0.06 : 0)
                glyph
            }
            .frame(width: diameter + 6, height: diameter + 6).contentShape(Circle())
        }
        .buttonStyle(PillNoPressStyle()).disabled(action == nil).opacity(action == nil ? 0.4 : 1)
        .onHover { inside in hovering = inside; onHover(inside) }
        .accessibilityLabel(label)
    }
}

// MARK: - Glyphs

/// A cross, drawn edge to edge in its rect.
struct PillCrossGlyph: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY)); path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        path.move(to: CGPoint(x: rect.maxX, y: rect.minY)); path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        return path
    }
}

/// An outline microphone on a 24-unit grid: body, cradle and stem.
struct PillMicGlyph: Shape {
    func path(in rect: CGRect) -> Path {
        let k = min(rect.width, rect.height) / 24
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: rect.minX + x * k, y: rect.minY + y * k) }
        var path = Path()
        path.addRoundedRect(in: CGRect(x: rect.minX + 9 * k, y: rect.minY + 2 * k, width: 6 * k, height: 13 * k),
                            cornerSize: CGSize(width: 3 * k, height: 3 * k))
        path.move(to: p(19, 10)); path.addLine(to: p(19, 12))
        path.addArc(center: p(12, 12), radius: 7 * k, startAngle: .degrees(0), endAngle: .degrees(180), clockwise: false)
        path.addLine(to: p(5, 10))
        path.move(to: p(12, 19)); path.addLine(to: p(12, 22))
        return path
    }
}

struct PillCheckGlyph: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.midY + rect.height * 0.08))
        path.addLine(to: CGPoint(x: rect.minX + rect.width * 0.36, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        return path
    }
}

/// Chevron pointing up (m18 15-6-6-6 6 on a 24 grid).
struct PillChevronUpGlyph: Shape {
    func path(in rect: CGRect) -> Path {
        let s = rect.width / 24
        var path = Path()
        path.move(to: CGPoint(x: rect.minX + 18 * s, y: rect.minY + 15 * s))
        path.addLine(to: CGPoint(x: rect.minX + 12 * s, y: rect.minY + 9 * s))
        path.addLine(to: CGPoint(x: rect.minX + 6 * s, y: rect.minY + 15 * s))
        return path
    }
}

/// Circle with "!" (errors) or a triangle with "!" (warnings), stroked.
struct PillStatusGlyph: Shape {
    var alert = false
    func path(in rect: CGRect) -> Path {
        let s = rect.width / 24
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: rect.minX + x * s, y: rect.minY + y * s) }
        var path = Path()
        if alert {
            path.move(to: p(21.73, 18)); path.addLine(to: p(13.73, 4))
            path.addQuadCurve(to: p(10.27, 4), control: p(12, 1.2))
            path.addLine(to: p(2.27, 18))
            path.addQuadCurve(to: p(4, 21), control: p(1.2, 21))
            path.addLine(to: p(20, 21))
            path.addQuadCurve(to: p(21.73, 18), control: p(22.8, 21))
            path.closeSubpath()
            path.move(to: p(12, 9)); path.addLine(to: p(12, 13))
            path.move(to: p(12, 17)); path.addLine(to: p(12.01, 17))
        } else {
            path.addEllipse(in: CGRect(origin: p(2, 2), size: CGSize(width: 20 * s, height: 20 * s)))
            path.move(to: p(12, 8)); path.addLine(to: p(12, 12))
            path.move(to: p(12, 16)); path.addLine(to: p(12.01, 16))
        }
        return path
    }
}

/// A curved arrow back (undo), on a 24 grid.
struct PillUndoGlyph: Shape {
    func path(in rect: CGRect) -> Path {
        let s = rect.width / 24
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: rect.minX + x * s, y: rect.minY + y * s) }
        var path = Path()
        path.move(to: p(9, 14)); path.addLine(to: p(4, 9)); path.addLine(to: p(9, 4))
        path.move(to: p(4, 9)); path.addLine(to: p(14.5, 9))
        path.addArc(center: p(14.5, 14.5), radius: 5.5 * s, startAngle: .degrees(-90), endAngle: .degrees(90), clockwise: false)
        path.addLine(to: p(11, 20))
        return path
    }
}
