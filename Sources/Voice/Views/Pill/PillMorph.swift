import SwiftUI
import AppKit

// MARK: - Drawing the pill
//
// `PillMotor` says what is on the pill at a moment, `PillFrameView` draws exactly that: the shape as one metaball
// field (PillShaders.metal), the tip as a plate of its own, and on top the sign, the bars, the words and the
// buttons, each at its own place and opacity. `PillMotionView` runs the two on the screen's clock, and stops the
// clock as soon as the pill has come to rest.

/// Everything the pill can do when clicked.
struct PillActions {
    var dictate: () -> Void = {}
    var polish: (String) -> Void = { _ in }
    var polishOptions: () -> Void = {}
    var newNote: () -> Void = {}
    var cancel: () -> Void = {}
    var finish: () -> Void = {}
    var openChanges: () -> Void = {}
    /// Fold the Changes card back into the pill (Esc, a click elsewhere, idle, Undo).
    var closeChanges: () -> Void = {}
    var toggleChangesOriginal: () -> Void = {}
    var hideChanges: () -> Void = {}
    var undoCancel: () -> Void = {}
    var undoPaste: () -> Void = {}
    var undoHide: () -> Void = {}
    var stopMeeting: () -> Void = {}
    var discardMeeting: () -> Void = {}
    var openMeeting: () -> Void = {}
    var dismissNotice: () -> Void = {}
    var copyRecovery: (UUID) -> Bool = { _ in false }
    var hoverSegment: (PillReadySegment?) -> Void = { _ in }
    /// The microphone sign: choose another one.
}

/// What the waveform and labels read live from the engine.
struct PillLiveValues {
    var levels: [Float] = []
    var barLevel: Float = 0
    var lastPolishLevel = "medium"
    /// When the running meeting started, for the elapsed timer. Nil until the engine knows it.
    var meetingStartedAt: Date?
    var meetingProblem: String?
    /// The microphone's level, read by the bars themselves: a new level redraws them and nothing else.
    var meter: (@MainActor () -> Float)?
    /// The full name of the microphone that is recording, for VoiceOver.
    var micName: String?
}

/// Pointer state the body reacts to.
struct PillPointer: Equatable {
    var location: CGPoint?
    var pressed = false
}

/// The pill in motion. Hand it the look the pill should have now; it finds its own way there from wherever it is.
struct PillMotionView: View {
    let look: PillLook
    let geometry: PillGeometry
    let dock: PillDockEdge
    let spring: PillSkin.Motion.Spring
    /// Seconds into the spring the first frame is drawn (`PillPace.head` for the hotkey).
    var head = 0.0
    let live: PillLiveValues
    let actions: PillActions
    let pointer: PillPointer
    @State private var motor = PillMotor()
    /// The change that has come to rest. While it is the last one, nothing here ticks.
    @State private var settled = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The work the glow follows, and a fixed frame for offscreen inspection.
    @Environment(\.pillGlow) private var glow
    @Environment(\.pillGlowFreeze) private var frozenGlow

    var body: some View {
        // The same aim twice does nothing, so this is safe in every update and never a frame late.
        let _ = motor.aim(look, geometry: geometry, dock: dock, spring: spring, head: head, glow: glow,
                          reduceMotion: reduceMotion, at: Date.timeIntervalSinceReferenceDate)
        let still = settled == motor.generation
        let lit = look.face.glows && glow != nil && frozenGlow == nil
        TimelineView(.animation(paused: still)) { tick in
            // At rest the picture stands still. While the work runs only its light follows the clock.
            PillFrameView(frame: frame(at: still ? motor.settlesAt : max(motor.aimedAt, tick.date.timeIntervalSinceReferenceDate)),
                          live: live, actions: actions, pointer: pointer, waves: motor.smoother,
                          light: still && lit ? { calm(motor.light(at: max(motor.settlesAt, $0))) } : nil)
        }
        .task(id: motor.generation) {
            let generation = motor.generation
            let left = motor.settlesAt - Date.timeIntervalSinceReferenceDate
            if left > 0 { try? await Task.sleep(for: .seconds(left + 0.01)) }
            if !Task.isCancelled { settled = generation }
        }
    }

    private func frame(at time: Double) -> PillFrame {
        var frame = motor.frame(at: time)
        if let frozenGlow, look.face.glows { frame.glow = frozenGlow }
        frame.glow = calm(frame.glow)
        return frame
    }

    /// Reduce Motion: the bar still fills, without the travelling sheen.
    private func calm(_ glow: PillGlowFrame) -> PillGlowFrame {
        var glow = glow
        if reduceMotion { glow.sheen = -2 }
        return glow
    }
}

/// A pill at rest in one look, without a motor (the skin picker's thumbnails).
struct PillBlobView: View {
    let geometry: PillGeometry
    let look: PillLook
    var shownLead: PillBud?
    var shownTrail: PillBud?
    var shownTip: PillTipText?
    let live: PillLiveValues
    let actions: PillActions
    let pointer: PillPointer

    var body: some View {
        PillFrameView(frame: .settled(look, geometry: geometry), live: live, actions: actions, pointer: pointer)
    }
}

/// One moment of the pill.
struct PillFrameView: View {
    let frame: PillFrame
    let live: PillLiveValues
    let actions: PillActions
    let pointer: PillPointer
    var waves: PillWaveSmoother?
    /// The progress light by the clock, for a pill at rest at work. Nil: the light of `frame`.
    var light: ((Double) -> PillGlowFrame)?
    @Environment(\.pillSkin) private var skin
    @Environment(\.pillPolish) private var polish
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(Array(frame.under.enumerated()), id: \.offset) { _, old in
                layers(old, gone: true).opacity(1 - frame.opacity).allowsHitTesting(false).accessibilityHidden(true)
            }
            layers(frame, gone: false).opacity(frame.opacity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func layers(_ frame: PillFrame, gone: Bool) -> some View {
        let geometry = frame.geometry, body = geometry.slot(.body)
        return ZStack(alignment: .topLeading) {
            lit(frame) { glow in
                PillBodyLayer(values: geometry.shaderValues, dock: geometry.dockValues, blend: geometry.blend, rest: geometry.rest,
                              pointer: pointer, glow: glow)
            }
            if frame.tip > 0.004 { tip(frame) }
            ZStack(alignment: .topLeading) {
                // Push-to-talk: a click anywhere on the pill stops and pastes. Hands-free has its own button.
                if !gone, frame.look.face.state.clickFinishes {
                    Color.clear.contentShape(Rectangle()).onTapGesture(perform: actions.finish)
                        .accessibilityElement().accessibilityLabel("Finish and Paste").accessibilityAddTraits(.isButton)
                }
                marks(frame, in: body.rect, gone: gone, dark: false)
                if frame.glow.isOn || light != nil {
                    // Over the bright bar the same marks in dark ink, so they read on both sides of its edge.
                    let pill = geometry.pill.rect
                    marks(frame, in: body.rect, gone: true, dark: true)
                        .compositingGroup() // kept as one picture while the bar's edge moves over it
                        .mask(alignment: .topLeading) {
                            lit(frame) { glow in
                                let bar = PillGlowGeometry.fillRect(pill.size, fill: max(0, glow.fill))
                                    .offsetBy(dx: pill.minX - body.rect.minX, dy: pill.minY - body.rect.minY)
                                Rectangle().frame(width: bar.width, height: bar.height).offset(x: bar.minX, y: bar.minY)
                            }
                        }
                        .opacity(light == nil ? frame.glow.strength : 1)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .frame(width: body.rect.width, height: body.rect.height, alignment: .topLeading)
            .clipShape(PillShape(radius: body.radius))
            .offset(x: body.rect.minX, y: body.rect.minY)
            buds(frame.leads, at: geometry.slot(.lead))
            buds(frame.trails, at: geometry.slot(.trail))
        }
    }

    /// What the progress light draws or cuts, on its own clock once the pill around it stands still.
    private func lit<Content: View>(_ frame: PillFrame, @ViewBuilder _ content: @escaping (PillGlowFrame) -> Content) -> some View {
        TimelineView(.animation(minimumInterval: reduceMotion ? 0.1 : 1.0 / 60, paused: light == nil)) { tick in
            content(light?(tick.date.timeIntervalSinceReferenceDate) ?? frame.glow)
        }
    }

    // MARK: On the body

    /// The sign, the bars and the words. `dark` leaves out what the glow never covers (buttons, cards).
    private func marks(_ frame: PillFrame, in body: CGRect, gone: Bool, dark: Bool) -> some View {
        let sign = frame.geometry.sign, wave = frame.geometry.wave
        return ZStack(alignment: .topLeading) {
            if !dark, !gone, polish.loadingModel, case .polishing = frame.look.face { PillShimmer(width: body.width) }
            if frame.wave > 0.004 {
                PillWaveform(levels: [], animated: !reduceMotion, barLevel: live.meter == nil ? live.barLevel : nil,
                             voice: frame.voice, busy: frame.busy, meter: live.meter, shared: waves, vertical: frame.waveVertical,
                             tint: dark ? PillSkin.barInk : nil)
                    .frame(width: 60, height: 60)
                    .offset(x: wave.x - body.minX - 30, y: wave.y - body.minY - 30)
                    .opacity(frame.wave)
                    .allowsHitTesting(false)
            }
            ForEach(frame.words) { words in
                if words.look.face.line != nil {
                    line(words, in: body, sign: sign.x - body.minX, gone: gone, dark: dark)
                } else if !dark {
                    let size = words.look.size, pin = words.look.face.isCard ? frame.dock.pin : .center
                    PillFaceView(face: words.look.face, size: size, live: live, actions: actions)
                        .opacity(words.opacity)
                        .offset(x: (body.width - size.width) * pin.x, y: (body.height - size.height) * pin.y)
                        .allowsHitTesting(!words.leaving && !gone)
                }
            }
            ForEach(frame.signs) { shown in
                signView(shown, live: !gone && !shown.leaving, ink: dark ? PillSkin.barInk : skin.palette.ink)
                    .frame(width: 24, height: 28)
                    .offset(x: sign.x - body.minX - 12, y: sign.y - body.minY - 14)
                    .opacity(shown.opacity)
            }
        }
        .frame(width: body.width, height: body.height, alignment: .topLeading)
    }

    @ViewBuilder private func signView(_ shown: PillFrame.Shown<PillSign>, live on: Bool, ink: Color) -> some View {
        if case .mic = shown.value, on {
            // Only a sign. A menu here would hold up the recording's own clock, and a click has always meant finish.
            // Another microphone is chosen from the pill's right-click menu.
            PillSignView(sign: shown.value, ink: ink).allowsHitTesting(false)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Microphone: " + (live.micName ?? "in use"))
        } else {
            PillSignView(sign: shown.value, ink: ink).allowsHitTesting(false).accessibilityHidden(true)
        }
    }

    /// One line of words after the sign, and the button that belongs to it at the far end.
    @ViewBuilder private func line(_ words: PillFrame.Words, in body: CGRect, sign: CGFloat, gone: Bool, dark: Bool) -> some View {
        let look = words.look, on = !gone && !words.leaving
        let content = lineContent(words, in: body, sign: sign, dark: dark)
        if case .polished(let auto, _) = look.face, on {
            PillChangesFace(autoCleanup: auto, openChanges: actions.openChanges, hide: actions.hideChanges) { content }
        } else {
            content.allowsHitTesting(on)
        }
    }

    private func lineContent(_ words: PillFrame.Words, in body: CGRect, sign: CGFloat, dark: Bool) -> some View {
        let look = words.look, button = button(for: look.face)
        let start = look.pad + (look.sign == nil ? PillToken.wordsStart : .signToWords).points
        let room = button == nil ? look.size.width - start - look.pad - PillToken.wordsEnd.points + 1 : look.wordsNeed - start
        return ZStack(alignment: .topLeading) {
            Text(look.face.line ?? "")
                .font(skin.type.font(look.face.speaksAsButton ? .button : .label)).foregroundStyle(dark ? PillSkin.barInk : skin.palette.ink)
                .lineLimit(1).truncationMode(.tail)
                .frame(width: max(1, room), height: body.height, alignment: .leading)
                // The words ride on their sign: the two are one line, wherever the sign is at this moment.
                .offset(x: look.sign == nil ? start : start + sign - look.signAt)
                .opacity(words.opacity)
                .accessibilityLabel(look.face == .warming ? "Warming up speech recognition" : look.face.line ?? "")
            if let button, !dark {
                PillChip(title: button.title, action: button.action)
                    .frame(width: max(1, body.width - PillToken.buttonInset.points), height: body.height, alignment: .trailing)
                    .opacity(words.button)
            }
        }
        .frame(width: body.width, height: body.height, alignment: .topLeading)
    }

    private func button(for face: PillFace) -> (title: String, action: () -> Bool)? {
        guard let button = face.state.button else { return nil }
        switch button {
        case .seeChanges: return (button.title, { actions.openChanges(); return false })
        case .undoCancel: return (button.title, { actions.undoCancel(); return true })
        case .undoPaste: return (button.title, { actions.undoPaste(); return true })
        case .undoHide: return (button.title, { actions.undoHide(); return true })
        }
    }

    // MARK: Beside the body

    private func buds(_ shown: [PillFrame.Shown<PillBud>], at slot: PillSlotFrame) -> some View {
        ForEach(shown) { bud in
            PillBudView(bud: bud.value, vertical: frame.look.vertical, actions: actions)
                .frame(width: slot.rect.width, height: slot.rect.height)
                .opacity(bud.opacity)
                .offset(x: slot.rect.minX, y: slot.rect.minY)
                .allowsHitTesting(!bud.leaving)
                .accessibilityHidden(bud.leaving)
        }
    }

    private func tip(_ frame: PillFrame) -> some View {
        let slot = frame.geometry.slot(.tip).rect
        return ZStack(alignment: .topLeading) {
            PillBodyLayer(values: frame.geometry.tipValues, blend: 0, pointer: PillPointer())
            ZStack {
                ForEach(frame.tips) { tip in
                    HStack(spacing: 4) {
                        if let mic = tip.value.mic {
                            PillSignView(sign: .mic(mic), ink: skin.palette.ink).padding(.trailing, PillTipText.micGap - 4)
                        }
                        Text(tip.value.label).font(skin.type.font(.tooltip))
                        if !tip.value.key.isEmpty { Text(tip.value.key).font(skin.type.font(.tooltipKey)) }
                    }
                    .foregroundStyle(skin.palette.ink)
                    .lineLimit(1)
                    .fixedSize()
                    .opacity(tip.opacity)
                }
            }
            .frame(width: slot.width, height: slot.height)
            .clipShape(PillShape(radius: slot.height / 2))
            .offset(x: slot.minX, y: slot.minY)
        }
        .opacity(frame.tip)
        .allowsHitTesting(false)
    }
}

extension PillFace {
    /// The working faces set their words in the button's weight.
    var speaksAsButton: Bool {
        switch self {
        case .warming, .polishing: return true
        default: return false
        }
    }
}

/// The shape itself, drawn by the skin's renderer.
struct PillBodyLayer: View {
    /// Six floats per piece (`PillGeometry.shaderValues`), in panel points.
    let values: [Float]
    var dock: (Float, Float, Float, Float) = (0, 0, 0, 0)
    let blend: CGFloat
    /// 1 at rest, 0 while open.
    var rest = 0.0
    var potato = false
    let pointer: PillPointer
    /// The progress glow drawn into the body (off outside work).
    var glow: PillGlowFrame = .off
    @Environment(\.pillSkin) private var skin
    @Environment(\.pillBackdrop) private var backdrop
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    // .main, not .module: the shipping app is the Xcode target, where resources land in the app bundle.
    private static let library = ShaderLibrary.bundle(.main)
    /// What the shader paints over. Almost clear: a frame without the shader shows nothing instead of a black block.
    private static let canvas = Color(white: 1, opacity: 0.004)

    var body: some View {
        // Only the glass's slow drift needs a clock here. Everything else comes with the frame.
        let moving = !reduceMotion && skin.isGlass && skin.motion.drift > 0 && rest < 0.5
        // Same view moving or still: no swap in the middle of a morph.
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !moving)) { tick in
            layer(time: moving ? tick.date.timeIntervalSinceReferenceDate : 0)
        }
        .allowsHitTesting(false)
    }

    private var hover: Float { pointer.location == nil || rest > 0.5 ? 0 : 1 }
    private var light: Shader.Argument { .float4(Float(glow.fill), Float(glow.sheen), Float(glow.flash), Float(glow.strength)) }

    @ViewBuilder private func layer(time: Double) -> some View {
        let s = skin.surface
        switch skin.renderer {
        case .plate:
            plate()
        case .glass(let glass) where glass.tone != nil:
            solid(glass, tone: glass.tone ?? 0)
        case .glass(let glass):
            if let backdrop {
                Image(decorative: backdrop.image, scale: backdrop.scale)
                    .resizable()
                    .layerEffect(Self.library.pillGlass(
                        .floatArray(values), .float(blend), .float(0.6),
                        .color(glass.tint), .color(glass.rim), .float(glass.bevel), .float(glass.refraction),
                        .float(glass.dispersion), .float(glass.frost), .float(glass.magnify), .float(glass.dark ? 1 : 0),
                        .float(glass.saturation),
                        .color(s.shadow), .float(s.shadowRadius), .float(s.shadowY),
                        .color(skin.palette.light), light,
                        .float2(pointer.location ?? .zero), .float(hover), .float(potato ? 1 : 0),
                        .float(skin.motion.drift > 0 ? time / skin.motion.drift : 0), .float4(dock.0, dock.1, dock.2, dock.3)),
                        maxSampleOffset: CGSize(width: glass.refraction * 1.6 + glass.frost + 30, height: glass.refraction * 1.6 + glass.frost + 30))
            } else {
                // No capture (no Screen Recording permission, or offscreen): a blur behind the
                // body and the glass's own rim and tint on top.
                ZStack(alignment: .topLeading) {
                    Color.clear
                        .background(.ultraThinMaterial, in: PillShape(radius: CGFloat(values[4])))
                        .frame(width: CGFloat(values[2]), height: CGFloat(values[3]))
                        .offset(x: CGFloat(values[0]), y: CGFloat(values[1]))
                        .environment(\.colorScheme, glass.dark ? .dark : .light)
                    plate(fill: glass.fallbackTint, edge: glass.rim.opacity(0.6))
                }
            }
        }
    }

    /// Only the part of the panel the pill and its light reach is drawn: the shader runs for every pixel of it.
    private var reach: CGRect {
        var area = CGRect.null
        for slot in stride(from: 0, to: values.count, by: 6) where values[slot + 5] > 0 && values[slot + 2] > 0 {
            area = area.union(CGRect(x: CGFloat(values[slot]), y: CGFloat(values[slot + 1]),
                                     width: CGFloat(values[slot + 2]), height: CGFloat(values[slot + 3])))
        }
        guard !area.isNull else { return CGRect(x: 0, y: 0, width: 1, height: 1) }
        let margin: CGFloat = glow.isOn ? 88 : skin.surface.shadowRadius + skin.surface.shadowY + 6
        area = area.insetBy(dx: -margin, dy: -margin)
        if dock.3 > 0 { area = area.union(CGRect(x: area.minX, y: 0, width: 1, height: 1)) }
        // In steps, so a pill in motion keeps its drawing surface instead of getting a new one every frame.
        let step: CGFloat = 32
        let x = max(0, (area.minX / step).rounded(.down) * step), y = max(0, (area.minY / step).rounded(.down) * step)
        return CGRect(x: x, y: y, width: max(step, ((area.maxX - x) / step).rounded(.up) * step),
                      height: max(step, ((area.maxY - y) / step).rounded(.up) * step))
    }

    /// The shape in the drawing surface's own points.
    private func local(_ area: CGRect) -> [Float] {
        var local = values
        for slot in stride(from: 0, to: local.count, by: 6) where local[slot + 2] > 0 {
            local[slot] -= Float(area.minX)
            local[slot + 1] -= Float(area.minY)
        }
        return local
    }

    /// Black glass, without a look at the screen behind it.
    private func solid(_ glass: PillSkin.Glass, tone: Double) -> some View {
        let s = skin.surface, area = reach, at = pointer.location ?? .zero
        return Rectangle().fill(Self.canvas)
            .colorEffect(Self.library.pillSolidGlass(
                .float(tone), .floatArray(local(area)), .float(blend), .float(0.6),
                .color(glass.tint), .color(glass.rim), .float(glass.bevel), .float(glass.refraction),
                .float(glass.dispersion), .float(glass.frost), .float(glass.magnify), .float(glass.dark ? 1 : 0),
                .float(glass.saturation), .color(s.shadow), .float(s.shadowRadius), .float(s.shadowY),
                .color(skin.palette.light), light,
                .float2(CGPoint(x: at.x - area.minX, y: at.y - area.minY)), .float(hover), .float(potato ? 1 : 0), .float(-1),
                .float4(dock.0 - Float(area.minY), dock.1 - Float(area.minX), dock.2, dock.3)))
            .frame(width: area.width, height: area.height)
            .offset(x: area.minX, y: area.minY)
    }

    private func plate(fill: Color? = nil, edge: Color? = nil) -> some View {
        let s = skin.surface, area = reach
        let at = pointer.location ?? .zero
        let open = hover > 0 ? s.edgeHover : s.edge
        func between(_ working: Color, _ resting: Color) -> Color { rest <= 0 ? working : rest >= 1 ? resting : working.mix(with: resting, by: rest) }
        return Rectangle().fill(Self.canvas)
            .colorEffect(Self.library.pillPlate(
                .floatArray(local(area)), .float(blend), .float(0.6),
                .color(fill ?? between(s.fill, s.restingFill)), .color(edge ?? between(open, s.restingEdge)), .float(s.edgeWidth),
                .color(rest >= 1 ? .clear : s.shadow.opacity(1 - rest)), .float(s.shadowRadius), .float(s.shadowY),
                .color(skin.palette.light), light,
                .float2(CGPoint(x: at.x - area.minX, y: at.y - area.minY)), .float(hover), .float(potato ? 1 : 0),
                .float4(dock.0 - Float(area.minY), dock.1 - Float(area.minX), dock.2, dock.3)))
            .frame(width: area.width, height: area.height)
            .offset(x: area.minX, y: area.minY)
    }
}

// MARK: - Faces with a layout of their own

/// The open pill, live words, cards and a meeting. Everything else is a sign, bars and a line of words.
struct PillFaceView: View {
    let face: PillFace
    let size: CGSize
    let live: PillLiveValues
    let actions: PillActions
    @Environment(\.pillSkin) private var skin

    var body: some View {
        let m = skin.metrics, p = skin.palette
        Group {
            switch face {
            case .ready:
                PillGlyphButton(segment: .dictate, label: "Dictate", actions: actions, action: actions.dictate) {
                    PillMicGlyph().stroke(p.ink, style: StrokeStyle(lineWidth: 1.3, lineCap: .round, lineJoin: .round))
                        .frame(width: m.micGlyph, height: m.micGlyph)
                }
                .frame(width: size.width, height: size.height)
            case .livePreview(let text, _):
                PillLivePreviewFace(text: text, size: size).allowsHitTesting(false)
            case .card(let notice):
                PillCardContent(model: PillCardModel(notice: notice), size: size,
                                dismiss: actions.dismissNotice, copy: actions.copyRecovery)
            case .changes(let diff, let original):
                PillChangesCard(diff: diff, original: original, size: size, actions: actions)
            case .meeting(let paused, let dismissable):
                HStack(spacing: 4) {
                    PillMeetingLabel(paused: paused, startedAt: live.meetingStartedAt, problem: live.meetingProblem)
                    if dismissable {
                        // Caught automatically: one click throws this call away and keeps nothing.
                        PillRoundControl(label: "Not this one", fill: p.controlFill, diameter: 22, action: actions.discardMeeting) {
                            PillCrossGlyph().stroke(p.controlInk, style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
                                .frame(width: 7, height: 7)
                        }
                        .help("Not this one: stop and keep nothing")
                    }
                    PillRoundControl(label: "Stop Notes", fill: p.controlFill, diameter: 22, action: actions.stopMeeting) {
                        RoundedRectangle(cornerRadius: 2, style: .continuous).fill(p.controlInk).frame(width: 8.5, height: 8.5)
                    }
                    .padding(.leading, dismissable ? -4 : 0)
                }
                .frame(width: size.width, height: size.height)
                .contentShape(Rectangle())
                .onTapGesture(perform: actions.openMeeting)
            default:
                // A sign, bars or a line: `PillFrameView` draws those.
                Color.clear
            }
        }
        .fixedSize()
        .frame(width: size.width, height: size.height)
    }
}

/// Eight spokes in a ring, fading one step at a time (Wispr's spinner: opacity 0.88 down to 0.15).
struct PillSpokeSpinner: View {
    let ink: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.pillFilm) private var film

    var body: some View {
        TimelineView(.animation(minimumInterval: 0.125, paused: reduceMotion)) { tick in
            // Discrete steps: the brightest spoke moves on by one every 125 ms, so a cycle is one second.
            let step = reduceMotion ? 0 : Int(((film?.time ?? tick.date.timeIntervalSinceReferenceDate) / 0.125).rounded(.down)) % 8
            // A picture of its own: without the group the canvas is drawn again on every frame of the light around it.
            PillSpokes(step: step, ink: ink).equatable().compositingGroup()
        }
        .frame(width: PillToken.spinnerSize.points, height: PillToken.spinnerSize.points)
        .accessibilityHidden(true)
    }
}

/// The spokes at one step. Drawn again only when the step or the ink changes, however often the pill around it moves.
private struct PillSpokes: View, Equatable {
    let step: Int
    let ink: Color

    var body: some View {
        Canvas { context, size in
            let centre = CGPoint(x: size.width / 2, y: size.height / 2)
            for spoke in 0..<8 {
                let age = (spoke - step + 8) % 8
                let opacity = 0.88 - (0.88 - 0.15) * Double(age) / 7
                let angle = Double(spoke) / 8 * 2 * .pi
                var path = Path()
                path.move(to: CGPoint(x: centre.x + 3.2 * cos(angle), y: centre.y + 3.2 * sin(angle)))
                path.addLine(to: CGPoint(x: centre.x + 5.6 * cos(angle), y: centre.y + 5.6 * sin(angle)))
                context.stroke(path, with: .color(ink.opacity(opacity)), style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
            }
        }
    }
}

/// What the finished polish does while its line is up: a click opens the changes, and it leaves by itself after 5 s
/// (7 s for the first three cleanup nudges). The countdown waits while the pointer is on it and goes on with the
/// time that was left.
struct PillChangesFace<Content: View>: View {
    let autoCleanup: Bool
    let openChanges: () -> Void
    let hide: () -> Void
    @ViewBuilder let content: () -> Content
    @State private var deadline: ContinuousClock.Instant?
    @State private var secondsLeft: Double?
    @State private var timer: Task<Void, Never>?

    var body: some View {
        content()
            .contentShape(Rectangle())
            .onTapGesture(perform: openChanges)
            .onHover { inside in
                if inside { NSCursor.pointingHand.set(); pause() } else { NSCursor.arrow.set(); resume() }
            }
            .onAppear { begin() }
            .onDisappear { timer?.cancel() }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel((autoCleanup ? PillWord.cleanedUp : .polished).now + ". " + PillWord.seeChanges.now)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { openChanges() }
    }

    private func begin() {
        var seconds = 5.0
        if autoCleanup {
            let key = "flow.cleanupChangesShownCount"
            let shown = UserDefaults.standard.integer(forKey: key)
            seconds = PillRules.changesSeconds(autoCleanup: true, earlierShowings: shown)
            UserDefaults.standard.set(shown + 1, forKey: key)
        }
        run(seconds: seconds)
    }

    private func run(seconds: Double) {
        timer?.cancel()
        let end = ContinuousClock.now + .seconds(seconds)
        deadline = end
        timer = Task { @MainActor in
            try? await ContinuousClock().sleep(until: end)
            if !Task.isCancelled { hide() }
        }
    }

    private func pause() {
        guard let deadline else { return }
        timer?.cancel()
        let left = ContinuousClock.now.duration(to: deadline).components
        secondsLeft = max(0, Double(left.seconds) + Double(left.attoseconds) / 1e18)
    }

    private func resume() {
        run(seconds: secondsLeft ?? 0)
        secondsLeft = nil
    }
}

// MARK: - Buds (content of the pieces beside the body)

struct PillBudView: View {
    let bud: PillBud
    /// Beside a standing pill the wand and its arrow stand too.
    var vertical = false
    let actions: PillActions
    @Environment(\.pillSkin) private var skin
    @AppStorage("flow.lastPolishLevel") private var lastPolishLevel = "medium"

    var body: some View {
        let p = skin.palette
        switch bud {
        case .cancel:
            PillGlyphButton(segment: nil, label: "Cancel", actions: actions, action: actions.cancel) {
                PillCrossGlyph().stroke(p.ink, style: StrokeStyle(lineWidth: 1.5, lineCap: .round)).frame(width: 8, height: 8)
            }
        case .finish:
            PillGlyphButton(segment: nil, label: "Finish and Paste", actions: actions, action: actions.finish) {
                ZStack {
                    Circle().fill(p.confirmFill).frame(width: 20, height: 20)
                    PillCheckGlyph().stroke(p.confirmInk, style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
                        .frame(width: 9, height: 6.5)
                }
            }
        case .note:
            PillGlyphButton(segment: .note, label: "New Note", actions: actions, action: actions.newNote) {
                Image(systemName: "smallcircle.filled.circle").font(.system(size: 12.5)).foregroundStyle(p.ink)
            }
        case .wand:
            let stack = vertical ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 0))
            stack {
                PillGlyphButton(segment: .wand, label: "Polish", actions: actions, action: { actions.polish(lastPolishLevel) }) {
                    Image(systemName: "wand.and.stars").font(.system(size: 12.5)).foregroundStyle(p.ink)
                }
                .frame(width: skin.metrics.thickness, height: skin.metrics.thickness)
                PillGlyphButton(segment: .wandOptions, label: "Polish Options", actions: actions, action: actions.polishOptions) {
                    PillChevronUpGlyph().stroke(p.inkSecondary, style: StrokeStyle(lineWidth: 1.2, lineCap: .round, lineJoin: .round))
                        .frame(width: 9, height: 9)
                }
                .frame(width: vertical ? skin.metrics.thickness : skin.metrics.readyOptions,
                       height: vertical ? skin.metrics.readyOptions : skin.metrics.thickness)
                .padding(vertical ? .bottom : .trailing, 2)
            }
        }
    }
}

/// A glyph that acts on click: soft highlight under the pointer, sinks while pressed, reports
/// hover so the pill can show its tip.
struct PillGlyphButton<Glyph: View>: View {
    let segment: PillReadySegment?
    let label: String
    let actions: PillActions
    let action: () -> Void
    @ViewBuilder let glyph: Glyph
    @Environment(\.pillSkin) private var skin
    @State private var hovering = false
    var body: some View {
        Button(action: action) {
            glyph
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Circle().fill(skin.palette.buttonFill.opacity(hovering ? 1 : 0)).padding(3))
                .contentShape(Rectangle())
        }
        .buttonStyle(PillPressStyle())
        .onHover { inside in
            hovering = inside
            if let segment { actions.hoverSegment(inside ? segment : nil) }
            if inside { NSCursor.pointingHand.set() } else { NSCursor.arrow.set() }
        }
        .animation(skin.motion.hover, value: hovering)
        .accessibilityLabel(label)
    }
}

/// Buttons inside the pill sink a little while pressed. The sink starts on the press itself; only
/// the release eases back.
struct PillPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.9 : 1)
            .animation(configuration.isPressed ? nil : .easeOut(duration: 0.08), value: configuration.isPressed)
    }
}

/// The meeting face's left part: a pulsing red dot, "Notes" and the elapsed time at 60%.
enum PillMeetingDismiss {
    /// Its button (22 pt plus its 6 pt hit margin) and the gap before Stop.
    static let extraWidth: CGFloat = 28
}

struct PillMeetingLabel: View {
    let paused: Bool
    let startedAt: Date?
    var problem: String?
    @Environment(\.pillSkin) private var skin
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 7) {
            if paused {
                Circle().fill(Color.white.opacity(0.5)).frame(width: PillCardStyle.meetingDot, height: PillCardStyle.meetingDot)
            } else {
                PillMeetingDot()
            }
            if problem != nil {
                // Use the Notes label's space. Long timers, side docks and the
                // two controls on automatically caught calls keep their room.
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 12, weight: .semibold)).foregroundStyle(skin.palette.ink)
            } else {
                Text("Notes").font(PillCardType.title(skin)).foregroundStyle(skin.palette.ink).lineLimit(1)
            }
            if let startedAt {
                TimelineView(.periodic(from: .now, by: 1)) { tick in
                    Text(Self.elapsed(from: startedAt, to: tick.date))
                        .font(PillCardType.meta(skin)).monospacedDigit()
                        .foregroundStyle(skin.palette.ink.opacity(0.6))
                        .lineLimit(1)
                }
            }
        }
        .fixedSize()
        .accessibilityElement(children: .combine)
        .accessibilityLabel(problem ?? (paused ? "Notes paused" : "Notes recording"))
        .help(problem ?? "Show Notes")
    }

    /// m:ss, or h:mm:ss after an hour.
    static func elapsed(from start: Date, to now: Date) -> String {
        let total = max(0, Int(now.timeIntervalSince(start)))
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }
}

/// The 7 pt red dot that pulses while notes are recording (static under reduced motion).
struct PillMeetingDot: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulse = false
    private let red = Color(red: 1, green: 0x4d / 255, blue: 0x4d / 255)

    var body: some View {
        Circle().fill(red)
            .frame(width: PillCardStyle.meetingDot, height: PillCardStyle.meetingDot)
            .background(Circle().fill(red.opacity(pulse ? 0 : 0.28)).frame(width: 13, height: 13).scaleEffect(pulse ? 1.5 : 0.8))
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.easeInOut(duration: 0.8).repeatForever(autoreverses: true)) { pulse = true }
            }
            .accessibilityHidden(true)
    }
}

// MARK: - Sizes per state (skin-free summary for tests and hit testing)

extension PillSkin.Metrics {
    func length(for state: FlowPillState) -> CGFloat {
        switch state {
        case .resting: return resting.width
        case .ready: return readyLength
        case .starting, .pushToTalk: return workLength
        case .handsFree: return workLength
        case .processing: return workLength
        case .meeting: return meetingLength
        case .audioFailure, .pasteFailure, .microphoneUnavailable: return workLength
        }
    }

    /// A state's size standing along an edge (side docks stand it on end).
    func size(for state: FlowPillState, dock: PillDockEdge) -> CGSize {
        let flat = state == .resting ? resting : CGSize(width: length(for: state), height: thickness)
        return dock.isSide ? CGSize(width: flat.height, height: flat.width) : flat
    }
}
