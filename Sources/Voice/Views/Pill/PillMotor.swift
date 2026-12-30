import SwiftUI

// MARK: - The motor
//
// Every change of the pill runs through here. The shape is one critically damped spring over the whole
// `PillGeometry`; a change halfway starts the next spring from the place and the speed of that moment. What is on
// the pill (sign, bars, words, buttons, tip, glow) is a short list of pieces that fade: the old one leaves first,
// the new one follows once it is gone and the body can hold it. Nothing is scaled, nothing is drawn twice.
//
// The motor is a function of time without a clock of its own. The app, the offscreen films and the tests ask it
// for the frame at a moment and get the same answer.

/// One eased fade. Turning round halfway starts from the value of that moment.
struct PillFade: Equatable {
    private(set) var from: Double
    private(set) var to: Double
    private(set) var start: Double
    private(set) var duration: Double

    init(_ value: Double) { from = value; to = value; start = 0; duration = 0 }

    func value(at t: Double) -> Double {
        guard duration > 0, t < start + duration else { return to }
        let p = max(0, (t - start) / duration)
        return from + (to - from) * p * p * (3 - 2 * p)
    }

    var ends: Double { start + duration }

    mutating func aim(_ target: Double, at t: Double, delay: Double = 0, over seconds: Double) {
        guard target != to else { return }
        from = value(at: t)
        to = target
        start = t + delay
        duration = seconds
    }
}

enum PillPace {
    /// Old content is gone before the new one starts.
    static var out: Double { PillToken.contentOut.now }
    static var wait: Double { PillToken.contentWait.now }
    static var into: Double { PillToken.contentIn.now }
    /// The glow lets go of a finished pill instead of cutting to black.
    static let glowOut = 0.16
    static let glowIn = 0.08
    /// The start of a dictation is drawn this far into its spring: the first frame already moves.
    static let head = 0.012
    /// Reduce Motion: the whole change is this one fade.
    static let plain = 0.15
}

/// One piece of content on its way in or out.
struct PillPiece<Value: Equatable>: Equatable {
    let id: String
    var value: Value
    var fade: PillFade
    var leaving: Bool { fade.to == 0 }
}

/// Everything there is to draw at one moment.
struct PillFrame: Equatable {
    struct Shown<Value: Equatable>: Equatable, Identifiable {
        let id: String
        var value: Value
        var opacity: Double
        var leaving = false
    }
    struct Words: Equatable, Identifiable {
        let id: String
        var look: PillLook
        /// The words, and the button after them, which waits for the full width.
        var opacity: Double
        var button: Double
        var leaving = false
    }

    var look: PillLook
    var geometry: PillGeometry
    var dock = PillDockEdge.bottom
    var signs: [Shown<PillSign>] = []
    var wave = 0.0
    var voice = 0.0
    /// The slow wave through the bars while the pill writes.
    var busy = 0.0
    var waveVertical = false
    var words: [Words] = []
    var leads: [Shown<PillBud>] = []
    var trails: [Shown<PillBud>] = []
    var tips: [Shown<PillTipText>] = []
    var tip = 0.0
    var glow = PillGlowFrame.off
    /// Reduce Motion: the frame that is fading away under this one, and this one's opacity.
    var under: [PillFrame] = []
    var opacity = 1.0
}

final class PillMotor {
    private(set) var look: PillLook?
    private(set) var target = PillGeometry()
    /// What was last asked for (the target keeps a leaving tip in its place).
    private var asked = PillGeometry()
    private var dock: PillDockEdge = .bottom
    private var from = PillGeometry(), velocity = PillGeometry()
    private var start = 0.0, response = 0.32
    private var signs: [PillPiece<PillSign>] = [], leads: [PillPiece<PillBud>] = [], trails: [PillPiece<PillBud>] = []
    private var tips: [PillPiece<PillTipText>] = []
    private var words: [PillPiece<PillLook>] = []
    private var wave = PillFade(0), voice = PillFade(0), busy = PillFade(0), tip = PillFade(0), glowing = PillFade(0)
    private var waveVertical = false
    private var track: PillGlowTrack?
    /// How much of the light the body let through when it was told to go.
    private var glowHeld = 1.0
    private var still: (frame: PillFrame, fade: PillFade)?
    /// Counts changes, and when the last one has come to rest.
    private(set) var generation = 0
    private(set) var settlesAt = 0.0
    private(set) var aimedAt = 0.0
    /// The bars' own level, kept across every face that shows them.
    let smoother = PillWaveSmoother()

    // MARK: Aim

    /// Called with whatever the pill should be now, as often as wanted: the same aim twice does nothing.
    func aim(_ next: PillLook, geometry: PillGeometry, dock: PillDockEdge, spring: PillSkin.Motion.Spring, head: Double = 0,
             glow: PillGlowTrack? = nil, reduceMotion: Bool = false, at now: Double) {
        // Another place, or from a plain screen to the one with the notch: it is simply there.
        let moved = dock != self.dock || (look != nil && (look?.drawer == nil) != (next.drawer == nil))
        defer { aim(glow: next.face.glows ? glow : nil, first: look == nil, at: now); look = next }
        guard let look, !moved else { return snap(next, geometry, dock, at: now) }
        guard look != next || asked != geometry else { return }
        asked = geometry
        aimedAt = now
        generation += 1
        if reduceMotion {
            var old = frame(at: now)
            old.under = []
            old.opacity = 1
            snap(next, geometry, dock, at: now)
            var fade = PillFade(0)
            fade.aim(1, at: now, over: PillPace.plain)
            still = (old, fade)
            settlesAt = fade.ends
            return
        }
        still = nil
        let was = position(at: now)
        from = was.place
        velocity = was.speed
        start = now - head
        response = spring.response
        // A tip appears and leaves where it belongs, with a few points of travel toward the pill.
        let travel = PillLayoutEngine.tipTravel(dock)
        let tipShown = tip.value(at: now) > 0.02
        if next.tip != nil {
            target = geometry
            if !tipShown { from = from.tipFrame(from: geometry, dy: travel.height, dx: travel.width); velocity = velocity.tipFrame(from: .zero) }
        } else {
            target = look.tip == nil ? geometry.tipFrame(from: target) : geometry.tipFrame(from: target, dy: travel.height, dx: travel.width)
        }
        // Words that leave take their sign along: it stays where it was on the pill instead of going somewhere new.
        if next.sign == nil, next.wave == .off, look.sign != nil, look.face.line != nil { target.keepSign(of: was.place) }
        // Nothing was up: a line of words opens with its sign at its own distance from the leading end, instead of
        // bringing it in from the middle of the resting pill.
        let empty = !signs.contains { $0.fade.value(at: now) > 0.02 } && wave.value(at: now) <= 0.02
        if empty, next.sign != nil, next.face.line != nil { from.placeSign(as: target, standing: look.vertical); velocity.stopSign() }
        change(to: next, at: now, first: false)
        // Under a tenth of a point after this; the frame that draws it is exact.
        settlesAt = max(now + response * 1.65, ends())
    }

    /// No way there: the first look, another place, Reduce Motion.
    private func snap(_ next: PillLook, _ geometry: PillGeometry, _ dock: PillDockEdge, at now: Double) {
        generation += 1
        self.dock = dock
        aimedAt = now
        asked = geometry
        from = geometry
        target = geometry
        velocity = .zero
        start = now
        still = nil
        signs = []; leads = []; trails = []; tips = []; words = []
        change(to: next, at: now, first: true)
        settlesAt = now
    }

    private func change(to next: PillLook, at now: Double, first: Bool) {
        let handsOver = signs.contains { !$0.leaving } || words.contains { !$0.leaving } || wave.to > 0
        let wait = handsOver ? PillPace.wait : 0.015
        Self.show(&signs, next.sign.map { ($0.key, $0) }, at: now, wait: wait, first: first)
        Self.show(&words, next.face.wordsKey.map { ($0, next) }, at: now, wait: wait, first: first)
        Self.show(&leads, next.lead.map { ("\($0)", $0) }, at: now, wait: wait, first: first)
        Self.show(&trails, next.trail.map { ("\($0)", $0) }, at: now, wait: wait, first: first)
        Self.show(&tips, next.tip.map { ($0.label, $0) }, at: now, wait: tip.value(at: now) > 0.02 ? PillPace.wait : 0, first: first)
        if next.wave != .off { waveVertical = next.vertical }
        func set(_ fade: inout PillFade, _ on: Bool, wait: Double, into: Double, out: Double) {
            if first { fade = PillFade(on ? 1 : 0) } else { fade.aim(on ? 1 : 0, at: now, delay: on ? wait : 0, over: on ? into : out) }
        }
        set(&wave, next.wave != .off, wait: wave.value(at: now) > 0.02 ? 0 : wait, into: PillPace.into, out: PillPace.out)
        set(&voice, next.wave == .live, wait: 0, into: 0.08, out: 0.12)
        // It takes over while the voice lets go, so the bars never go dim in between.
        set(&busy, next.wave == .busy, wait: 0, into: 0.12, out: 0.12)
        set(&tip, next.tip != nil, wait: 0.03, into: 0.12, out: 0.09)
    }

    private static func show<Value>(_ pieces: inout [PillPiece<Value>], _ next: (id: String, value: Value)?, at now: Double, wait: Double, first: Bool) {
        pieces.removeAll { $0.leaving && $0.fade.value(at: now) <= 0.001 }
        for index in pieces.indices where pieces[index].id != next?.id { pieces[index].fade.aim(0, at: now, over: PillPace.out) }
        guard let next else { return }
        if let index = pieces.firstIndex(where: { $0.id == next.id }) {
            pieces[index].value = next.value
            pieces[index].fade.aim(1, at: now, over: PillPace.into)
        } else {
            var fade = PillFade(first ? 1 : 0)
            if !first { fade.aim(1, at: now, delay: wait, over: PillPace.into) }
            pieces.append(PillPiece(id: next.id, value: next.value, fade: fade))
        }
    }

    private func aim(glow next: PillGlowTrack?, first: Bool, at now: Double) {
        let was = glowing.to
        if let next { track = next } else if was == 1 { glowHeld = gate(geometry(at: now)) }
        if first { glowing = PillFade(next == nil ? 0 : 1) }
        // The bar comes on once the buttons have gone in, and lets go softly: a finished pill does not cut to black.
        else {
            let buttons = (leads + trails).contains { $0.fade.value(at: now) > 0.5 }
            glowing.aim(next == nil ? 0 : 1, at: now, delay: next == nil ? 0 : buttons ? 0.09 : 0.04, over: next == nil ? PillPace.glowOut : PillPace.glowIn)
        }
        if glowing.to != was { generation += 1; settlesAt = max(settlesAt, glowing.ends) }
        if glowing.to == 0, glowing.value(at: now) <= 0 { track = nil }
    }

    private func ends() -> Double {
        let fades = signs.map(\.fade) + words.map(\.fade) + leads.map(\.fade) + trails.map(\.fade) + tips.map(\.fade) + [wave, voice, busy, tip, glowing]
        return fades.map(\.ends).max() ?? 0
    }

    // MARK: Read

    /// The critically damped spring, exactly: where the shape is and how fast it moves.
    private func position(at t: Double) -> (place: PillGeometry, speed: PillGeometry) {
        guard t < settlesAt else { return (target, .zero) }
        let w = 2 * Double.pi / response, dt = max(0, t - start), e = exp(-w * dt)
        let gap = from.values - target.values
        let slope = velocity.values + gap * w
        let left = (gap + slope * dt) * e
        return (PillGeometry(values: target.values + left), PillGeometry(values: slope * e - left * w))
    }

    func geometry(at t: Double) -> PillGeometry { position(at: t).place }

    /// Shows what needs `need` points once the body has them.
    private static func room(_ need: CGFloat, _ has: CGFloat, _ early: CGFloat, _ late: CGFloat) -> Double {
        let p = Double(min(1, max(0, (early - (need - has)) / (early - late))))
        return p * p * (3 - 2 * p)
    }
    private static func thick(_ body: CGRect) -> Double { room(30, min(body.width, body.height), 13, 4) }

    /// The light needs a body that is thick enough, with its buttons gone in.
    private func gate(_ geometry: PillGeometry) -> Double {
        Self.thick(geometry.slot(.body).rect) * Double(max(0, 1 - 12 * geometry.pill.loose))
    }

    /// The progress light alone: all that still moves on a pill that has come to rest at work.
    func light(at t: Double) -> PillGlowFrame { light(at: t, in: geometry(at: t)) }

    private func light(at t: Double, in geometry: PillGeometry) -> PillGlowFrame {
        guard var glow = track?.frame(at: t) else { return .off }
        // Coming on it waits for the body and for the buttons to have gone in; going out it stays with the pill.
        glow.strength *= glowing.value(at: t) * (glowing.to == 0 ? glowHeld : gate(geometry))
        return glow.strength > 0.002 ? glow : .off
    }

    func frame(at t: Double) -> PillFrame {
        guard let look else { return PillFrame(look: PillLookBuilder.look(PillLookInput(), skin: .standard), geometry: target) }
        let geometry = geometry(at: t)
        let body = geometry.slot(.body).rect
        var frame = PillFrame(look: look, geometry: geometry, dock: dock)
        let thick = Self.thick(body)
        frame.signs = signs.compactMap { piece in
            let opacity = piece.fade.value(at: t) * thick
            return opacity > 0.004 ? .init(id: piece.id, value: piece.value, opacity: opacity, leaving: piece.leaving) : nil
        }
        frame.wave = wave.value(at: t) * Self.room(30, min(body.width, body.height), 23, 14)
        frame.voice = voice.value(at: t)
        frame.busy = busy.value(at: t)
        frame.waveVertical = waveVertical
        frame.words = words.compactMap { piece in
            let fade = piece.fade.value(at: t), size = piece.value.size
            // Words that belong to the current look stay in the tree from their first moment, also at zero: a card's
            // own clock starts once.
            guard fade > 0.004 || !piece.leaving else { return nil }
            let card = piece.value.face.isCard
            let deficit = max(size.width - body.width, size.height - body.height)
            let all = card ? Self.room(deficit, 0, 30, 6) : Self.room(size.width, body.width, 13, 3) * thick
            let line = card ? all : Self.room(piece.value.wordsNeed, body.width, 7, 0) * thick
            var look = piece.value
            // The live line is laid out in the width the pill has at this moment, so growing uncovers the older words.
            if look.face.liveText != nil { look.size.width = min(size.width, max(PillToken.liveMinWidth.points, body.width)) }
            return .init(id: piece.id, look: look, opacity: fade * line, button: fade * all, leaving: piece.leaving)
        }
        func buds(_ pieces: [PillPiece<PillBud>], _ slot: PillSlot) -> [PillFrame.Shown<PillBud>] {
            let out = Double(min(1, max(0, (geometry.slot(slot).presence - 0.15) / 0.4))) * thick
            return pieces.compactMap { piece in
                let opacity = piece.fade.value(at: t) * out
                return opacity > 0.004 ? .init(id: piece.id, value: piece.value, opacity: opacity, leaving: piece.leaving) : nil
            }
        }
        frame.leads = buds(leads, .lead)
        frame.trails = buds(trails, .trail)
        frame.tip = tip.value(at: t)
        if frame.tip > 0.004 {
            frame.tips = tips.compactMap { piece in
                // The last words of a leaving tip go with its plate.
                let opacity = tip.to == 0 && piece.leaving && piece.id == look.tip?.label ? 1 : piece.fade.value(at: t)
                return opacity > 0.004 ? .init(id: piece.id, value: piece.value, opacity: opacity, leaving: piece.leaving) : nil
            }
        }
        frame.glow = light(at: t, in: geometry)
        if let still, t < still.fade.ends {
            frame.opacity = still.fade.value(at: t)
            frame.under = [still.frame]
        }
        return frame
    }
}

extension PillFace {
    /// The faces the progress light runs through.
    var glows: Bool {
        switch self {
        case .processing, .polishing: return true
        default: return false
        }
    }
}

extension PillFrame {
    /// A look at rest, without a motor: previews and thumbnails.
    static func settled(_ look: PillLook, geometry: PillGeometry, dock: PillDockEdge = .bottom, glow: PillGlowTrack? = nil, at now: Double = 0) -> PillFrame {
        let motor = PillMotor()
        motor.aim(look, geometry: geometry, dock: dock, spring: PillSkin.standard.motion.morph, glow: glow, at: now)
        return motor.frame(at: now)
    }
}
