import SwiftUI
import AppKit

// MARK: - What the pill looks like right now
//
// The pill is ONE shape. Every state is a `PillLook`: what it shows (`PillFace`), how big it is
// and how round. `PillLookBuilder` turns the engine's state into a look (pure, unit-tested), and
// `PillMorphBody` animates one look into the next: size and corner radius move, the content
// cross-fades inside. Notices and cards are looks too: they grow out of the same body.
//
// What stands on each state is one entry in PillStates.swift, and every size, timing and sentence is one row in
// PillTokens.swift. Writing has no words; a polish shows its name. No countdowns, no "Still working".

/// The parts of the open idle pill.
enum PillReadySegment: String, CaseIterable, Equatable {
    case dictate, note, wand, wandOptions
}

enum PillPolishMode: String, Equatable, Sendable {
    case normal = "Normal"
    case potato = "Potato"

    func title(stage: FlowWorkPresentation.PolishStage, loading: Bool = false) -> String {
        if stage == .loadingModel || (loading && stage == .editing) { return rawValue + " · Loading" }
        if stage == .editing { return rawValue + " Polish" }
        // One steady name while it works: the words and the width hold still through checking and applying.
        return rawValue + " Polish"
    }
}

enum PillFace: Equatable {
    case resting
    /// Rest after a few idle seconds: faded out, with a movement toward the dock (`PillIdleTuck`).
    case tucked
    case ready(hovered: PillReadySegment?)
    /// Distinct from processing's bare spinner.
    case warming
    /// Mic is being opened: spinner alone, not yet live (distinct from listening's bars).
    case starting
    /// Dictation in progress.
    case listening
    /// The key stays constant while the text updates, so token updates never cross-fade or flicker.
    case livePreview(text: String, handsFree: Bool)
    case handsFree
    /// Writing the dictation: resting bars and the spinner. No words.
    case processing
    /// Polishing a selection: the transform name (or "Polishing") and the spinner, over a fill that sweeps for 7 s.
    case polishing(title: String)
    case polished(autoCleanup: Bool, mode: PillPolishMode = .normal)
    case cancelled
    case pasted
    case hiddenForHour
    /// One short line: notices, hints, errors.
    case line(text: String, tone: PillTone)
    /// A notice card. The card's own model is built from the notice.
    case card(FlowPillNotice)
    /// "See changes" clicked: the pill grows into the Changes card (polished text, or the original).
    case changes(PolishDiff, original: Bool)
    case meeting(paused: Bool, dismissable: Bool = false)
    /// A failure: the pill keeps its resting bars in a red edge (Wispr's error pill).
    case error

    /// Content identity: a change of key cross-fades the content.
    var key: String {
        switch self {
        case .resting: return "resting"
        case .tucked: return "tucked"
        case .ready: return "ready"
        case .starting, .listening: return "capture"
        case .warming: return "warming"
        // One key for every update, so arriving words never cross-fade the whole face.
        case .livePreview: return "livePreview"
        case .handsFree: return "handsFree"
        case .processing: return "processing"
        case .polishing: return "polishing"
        case .polished(let auto, let mode): return "polished-\(auto)-\(mode.rawValue)"
        case .cancelled: return "cancelled"
        case .pasted: return "pasted"
        case .hiddenForHour: return "hidden"
        case .line(let text, _): return "line-\(text)"
        case .card(let notice): return "card-\(notice.id)"
        case .changes(let diff, _): return "changes-\(diff.id)"
        case .meeting: return "meeting"
        case .error: return "error"
        }
    }

    /// Resting or tucked: no shadow, the resting fill and edge, no hover lift.
    var isResting: Bool { self == .resting || self == .tucked }
    var liveText: String { if case .livePreview(let text, _) = self { return text }; return "" }
    var isCard: Bool {
        switch self {
        case .card, .changes: return true
        default: return false
        }
    }

    /// Faces without words: at a side they stand along the edge.
    var isUpright: Bool { state.upright }

    /// Which words are up. Nil for faces that only have a sign and bars.
    var wordsKey: String? {
        switch self {
        case .resting, .tucked, .starting, .listening, .handsFree, .processing, .error: return nil
        // "Normal · Loading" becomes "Normal Polish" the way any other words change.
        case .polishing(let title): return "polishing-" + title
        default: return key
        }
    }

    /// One line of words that the glow's dark ink can also draw (no buttons, no timers).
    var line: String? { state.words }
}

struct PillLook: Equatable {
    var face: PillFace
    var size: CGSize
    var radius: CGFloat
    /// Replaces the plate's edge (meetings, errors).
    var tint: Color?
    /// A short label that buds off the body (hover tips).
    var tip: PillTipText?
    /// Round pieces that bud off the body: before it and after it along the edge.
    var lead: PillBud?
    var trail: PillBud?
    /// Blend radius of the metaball field; nil uses the skin's.
    var blend: CGFloat?
    /// Distance from the panel edge the body is pinned to; nil keeps `PillLayoutEngine.inset`. Negative reaches
    /// past the edge (a top dock's resting tab and tucked pill go behind the menu bar).
    var edgeInset: CGFloat?
    /// The whole pill's opacity (the tucked sliver is faint).
    var opacity: Double = 1
    /// The shape reaches this far above the visible body (under a notch: top corners hidden, flat top).
    var hiddenTop: CGFloat = 0
    /// Under a camera notch: the drawer this pill is (see `PillDrawer`).
    var drawer: PillDrawer?
    /// Stands along a side edge: the sign on top, the wave under it, the buttons above and below.
    var vertical = false
    /// The mark at the leading end, and how the bars show.
    var sign: PillSign?
    var wave: PillWave = .off
    /// The middle of the sign and of the bars, along the body from its leading end.
    var signAt: CGFloat = 0
    var waveAt: CGFloat = 0
    /// Empty room at each end when the body is wider than what it says.
    var pad: CGFloat = 0
    /// The body width the words alone need. The button after them comes in once the body has its full width.
    var wordsNeed: CGFloat = 0
}

enum PillWave: Equatable { case off, rest, live, busy }

/// The rules around the table: what the numbers of PillTokens.swift add up to.
enum PillRules {
    /// Nothing the pill shows is ever larger than this, whatever a notice or a model name says.
    static var largestLine: CGSize { CGSize(width: PillToken.largestWidth.points, height: PillToken.thickness.points + 4) }
    static let largestCard = CGSize(width: 330, height: 230)
    /// How long the hands-free tip stays after locking.
    static var lockTipSeconds: Double { PillToken.tipHoldAfterLock.now }
    /// "Polished" leaves by itself; the cleanup nudge stays two seconds longer the first three times.
    static func changesSeconds(autoCleanup: Bool, earlierShowings: Int) -> Double {
        PillToken.resultSeconds.now + (autoCleanup && earlierShowings < 3 ? 2 : 0)
    }
    /// The middle of the bars with a sign before them, sign and bars together in the middle of the body.
    static func signAndBars(in length: CGFloat, bars: CGFloat) -> (sign: CGFloat, bars: CGFloat) {
        let half = PillToken.markSize.points / 2, reach = PillToken.signToBars.points
        let sign = (length - (half + reach + bars / 2)) / 2 + half
        return (sign, sign + reach)
    }
}

enum PillLiveWords {
    static func barsCentre(_ skin: PillSkin) -> CGFloat { PillToken.liveStart.points + skin.waveform.length / 2 }
    static func wordsStart(_ skin: PillSkin) -> CGFloat { PillToken.liveStart.points + skin.waveform.length + PillToken.liveGap.points }

    /// The room for the words on a body this wide.
    static func room(_ width: CGFloat, skin: PillSkin) -> CGFloat { max(1, width - wordsStart(skin) - PillToken.liveEnd.points) }

    /// Fits short words and grows in a few calm steps to one width: no empty half pill, and no twitch per word.
    static func width(_ text: String, skin: PillSkin, atMost: CGFloat) -> CGFloat {
        let first = PillToken.liveMinWidth.points, most = min(atMost, PillToken.liveWidth.points), step = max(1, PillToken.liveStep.points)
        let need = wordsStart(skin) + skin.type.width(PillLivePolishSignal.tail(text), .label) + PillToken.liveEnd.points
        guard need > first else { return min(first, most) }
        return min(most, first + ((need - first) / step).rounded(.up) * step)
    }
}

/// A piece that buds off the body.
enum PillBud: Equatable {
    case cancel, finish, note, wand

    func size(_ m: PillSkin.Metrics) -> CGSize {
        switch self {
        case .cancel, .finish: return CGSize(width: m.budSize, height: m.budSize)
        case .note: return CGSize(width: m.thickness, height: m.thickness)
        case .wand: return CGSize(width: m.thickness + m.readyOptions, height: m.thickness)
        }
    }
}

struct PillTipText: Equatable {
    var label: String
    var key: String = ""
    /// The microphone's drawing before its name.
    var mic: PillMicKind?
    static let micGap: CGFloat = 6
}

/// Everything the look depends on, gathered from the engine and the hover state.
struct PillLookInput: Equatable {
    var phase: PillPhase = .idle
    var dock: PillDockEdge = .bottom
    var hovered = false
    var hoveredSegment: PillReadySegment?
    var tipVisible = false
    /// Hands-free just began, or the pointer is on the pill: say how to stop. After that the X and the check say it.
    var lockTipVisible = false
    var notice: FlowPillNotice?
    /// Another microphone than last time: its short name, said once beside the pill.
    var micHint: String?
    /// The microphone that is recording. Nil until it is verified: then there is no sign yet.
    var mic: PillMicKind?
    var micName: String?
    /// The pointer rests on the pill while it listens.
    var bodyHovered = false
    var showingError = false
    var hiddenForHour = false
    var meeting = false
    var meetingPaused = false
    var meetingDismissable = false
    var meetingDetected = false
    var polishMode: PillPolishMode = .normal
    var polishTitle = "Normal Polish"
    var autoCleanup = false
    var wandLabel = "Grammar"
    /// The finished polish whose Changes card is open, and whether it shows the original text.
    var changes: PolishDiff?
    var changesOriginal = false
    /// Rest has lasted long enough to tuck away (`PillIdleTuck`), and whether the pill hangs under a camera notch.
    var tucked = false
    var underNotch = false
    var notchRadius: CGFloat = PillTopDock.defaultNotchRadius
    var notchWidth: CGFloat = PillTopDock.defaultNotchWidth
    /// Reduce Motion: tucking fades instead of sliding.
    var reduceMotion = false
    var livePolishText: String?
}

enum PillLookBuilder {
    static func look(_ input: PillLookInput, skin: PillSkin) -> PillLook {
        let face = face(input)
        var size = size(of: face, input: input, skin: skin)
        if !input.dock.isSide || face.isCard {
            let largest = face.isCard ? PillRules.largestCard : PillRules.largestLine
            size = CGSize(width: min(size.width, largest.width), height: min(size.height, largest.height))
        }
        let radius: CGFloat
        switch face {
        case .resting: radius = skin.metrics.restingCornerRadius
        case .tucked: radius = min(size.width, size.height) / 2
        case .card, .changes: radius = skin.surface.cardCornerRadius
        default:
            switch skin.surface.corners {
            case .capsule: radius = min(size.width, size.height) / 2
            case .rounded(let r): radius = min(r, min(size.width, size.height) / 2)
            }
        }
        // A failure says so with its words and a small red mark, a recording with its red dot.
        let state = face.state
        var look = PillLook(face: face, size: size, radius: radius, tint: nil, tip: tip(face, input: input))
        look.lead = state.lead
        look.trail = state.trail
        look.sign = sign(state.sign, input: input)
        look.wave = state.bars
        // At a side, what has no words stands along the edge. Words always lie down, and grow inward.
        if input.dock.isSide, state.upright {
            look.vertical = true
            look.size = CGSize(width: look.size.height, height: look.size.width)
        } else if input.dock.isSide, face.isResting {
            // Its size is that of a standing sliver already; the bars it opens into stand too.
            look.vertical = true
        }
        placeAtEdge(&look, input: input, skin: skin)
        placeContent(&look, input: input, skin: skin)
        return look
    }

    /// The microphone only once it is verified: until then there is nothing to show.
    private static func sign(_ sign: PillState.Sign, input: PillLookInput) -> PillSign? {
        switch sign {
        case .none: return nil
        case .microphone: return input.mic.map(PillSign.mic)
        case .spinner: return .spinner
        case .tone(let tone): return .tone(tone)
        }
    }

    /// Where the sign, the bars and the words sit on the body.
    private static func placeContent(_ look: inout PillLook, input: PillLookInput, skin: PillSkin) {
        let length = look.vertical ? look.size.height : look.size.width
        // Live words are there from the first width on, and stay while the pill grows around them.
        look.wordsNeed = look.face.liveText == nil ? look.size.width : min(look.size.width, PillToken.liveMinWidth.points)
        if let words = words(look.face.state, skin: skin) {
            let natural = words.start + words.text + words.end
            look.pad = max(0, (length - natural) / 2)
            look.signAt = look.pad + PillToken.signCentre.points
            look.waveAt = look.signAt + PillToken.signToBars.points
            look.wordsNeed = min(length, look.pad + words.start + words.text + 6)
        } else if case .livePreview = look.face {
            // Under a notch the body can be wider than the words need: bars and words stay together in the middle.
            let own = PillLiveWords.width(look.face.liveText, skin: skin, atMost: look.size.width)
            look.pad = max(0, (length - own) / 2)
            look.waveAt = look.pad + PillLiveWords.barsCentre(skin)
            look.signAt = look.waveAt - PillToken.signToBars.points
        } else {
            let pair = PillRules.signAndBars(in: length, bars: skin.waveform.length)
            // Room for a sign is only made when the state has one, known or not yet: the bars never jump for it.
            if case .none = look.face.state.sign { look.waveAt = length / 2; look.signAt = pair.sign } else { look.waveAt = pair.bars; look.signAt = pair.sign }
        }
    }

    /// A state's line of words: where it starts, how wide it is, and the button or the room after it.
    private static func words(_ state: PillState, skin: PillSkin) -> (start: CGFloat, text: CGFloat, end: CGFloat)? {
        guard let words = state.words else { return nil }
        var start = PillToken.signToWords.points
        if case .none = state.sign { start = PillToken.wordsStart.points }
        let end = state.button.map { PillToken.buttonGap.points + PillCardText.chipWidth($0.title, skin: skin) + PillToken.buttonInset.points }
            ?? PillToken.wordsEnd.points
        return (start, skin.type.width(words, .label), end)
    }

    /// Top docks hang from the menu bar: the resting tab tucks a little behind its edge, working faces sit
    /// `PillTopDock.gap` below it. A tucked pill fades away as it moves toward its dock.
    private static func placeAtEdge(_ look: inout PillLook, input: PillLookInput, skin: PillSkin) {
        let rest = skin.metrics.resting
        let top = input.dock.pin.y == 0 && !input.dock.isSide
        let full = PillIdleTuck.hidesFully(dock: input.dock, underNotch: input.underNotch)
        if full { return placeUnderNotch(&look, input: input, skin: skin) }
        if look.face == .tucked, input.reduceMotion {
            // Nothing moves: the resting sliver where it was, fading out (or down to faint).
            look.size = input.dock.resting(rest)
            look.radius = skin.metrics.restingCornerRadius
            look.edgeInset = top ? -PillTopDock.restingTuck : nil
            look.opacity = 0
            return
        }
        switch look.face {
        case .resting:
            if top { look.edgeInset = -PillTopDock.restingTuck }
        case .tucked:
            if top {
                look.edgeInset = full ? -(look.size.height + 14) : PillIdleTuck.lip - look.size.height
                look.opacity = 0
            } else {
                let restThickness = input.dock.isSide ? input.dock.resting(rest).width : rest.height
                let thickness = input.dock.isSide ? look.size.width : look.size.height
                look.edgeInset = PillLayoutEngine.inset + (restThickness - thickness) / 2
                look.opacity = 0
            }
        default:
            if top { look.edgeInset = PillTopDock.gap }
        }
    }

    /// Under a camera notch the pill is the notch, opening downward: black, flush, as wide as the notch or wider,
    /// with the notch's own bottom corners. At rest a small tab of it shows.
    private static func placeUnderNotch(_ look: inout PillLook, input: PillLookInput, skin: PillSkin) {
        look.drawer = PillDrawer(width: input.notchWidth, reach: input.notchRadius)
        look.edgeInset = input.notchRadius
        switch look.face {
        case .resting, .tucked:
            // 44 x 6 showing. Tucked, it slides up into the notch, out of sight.
            look.size = PillTopDock.notchTab
            look.radius = PillTopDock.notchTab.height / 2
            look.hiddenTop = look.radius
            if look.face == .tucked {
                look.opacity = 0
                if !input.reduceMotion { look.edgeInset = input.notchRadius - (look.size.height + look.hiddenTop + 14) }
            }
        default:
            // The buttons sit inside the drawer here: live words make room for them instead of running under them.
            if look.face.liveText != nil, look.lead != nil { look.size.width += 2 * (skin.metrics.budSize + 4) }
            look.size.width = max(look.size.width, input.notchWidth)
            if !look.face.isCard { look.radius = min(input.notchRadius + 2, look.size.height / 2) }
            look.hiddenTop = look.radius
        }
    }

    /// Priority: a card, then the moment of a failure, then what the engine is doing (which no
    /// line covers), then a one-line notice over an idle pill, then rest.
    static func face(_ input: PillLookInput) -> PillFace {
        // A card takes the pill's place, except over a hands-free dictation (its Cancel and Finish
        // must stay reachable, see `PillPhaseResolver`) and over a running meeting (its face and
        // Stop must stay reachable, so the card waits until the meeting ends).
        if let notice = input.notice, notice.isCard, input.phase != .locked, !input.meeting { return .card(notice) }
        if input.hiddenForHour { return .hiddenForHour }
        switch input.phase {
        case .starting: return .starting
        case .warming: return .warming
        case .recording:
            if let text = input.livePolishText, !text.isEmpty { return .livePreview(text: text, handsFree: false) }
            return .listening
        case .locked:
            if let text = input.livePolishText, !text.isEmpty { return .livePreview(text: text, handsFree: true) }
            return .handsFree
        case .transcribing: return .processing
        case .polishingSelection: return .polishing(title: input.polishTitle)
        case .polishDone:
            if let diff = input.changes { return .changes(diff, original: input.changesOriginal) }
            return .polished(autoCleanup: input.autoCleanup, mode: input.polishMode)
        case .cancelled: return .cancelled
        case .undoPaste: return .pasted
        case .idle:
            // A running meeting keeps its face and Stop button: failure flashes, lines and hover never cover them.
            if input.meeting { return .meeting(paused: input.meetingPaused, dismissable: input.meetingDismissable) }
            // A failure with a reason shows the reason at once (red edge, see `look`); bare red bars only
            // when there is nothing to say.
            if let line = lineFace(input) { return line }
            if input.showingError { return .error }
            if input.hovered { return .ready(hovered: input.hoveredSegment) }
            return input.tucked ? .tucked : .resting
        }
    }

    private static func lineFace(_ input: PillLookInput) -> PillFace? {
        guard let notice = input.notice, !notice.isCard else { return nil }
        return .line(text: notice.line, tone: notice.tone)
    }

    private static func tip(_ face: PillFace, input: PillLookInput) -> PillTipText? {
        // A card says one thing at a time: no microphone name beside it.
        if let mic = input.micHint, [.recording, .locked].contains(input.phase), !face.isCard { return PillTipText(label: mic, mic: input.mic) }
        if input.phase == .locked {
            if input.lockTipVisible || input.tipVisible {
                return PillTipText(label: PillWord.handsFreeTip.now, key: FlowShortcutName.dictation)
            }
            guard input.bodyHovered else { return nil }
            return PillTipText(label: (input.micName.map { $0 + " · " } ?? "") + PillWord.finishTip.now, key: FlowShortcutName.dictation, mic: input.mic)
        }
        if input.phase == .recording, input.bodyHovered, !face.isCard, let name = input.micName { return PillTipText(label: name, mic: input.mic) }
        guard input.tipVisible else { return nil }
        switch face {
        case .ready(let segment?):
            switch segment {
            case .dictate: return PillTipText(label: "Dictate", key: FlowShortcutName.dictation)
            case .note: return PillTipText(label: input.meetingDetected ? "Take Notes" : "New Note")
            case .wand: return PillTipText(label: input.wandLabel)
            case .wandOptions: return PillTipText(label: "Polish Options")
            }
        case .listening: return nil
        case .meeting: return PillTipText(label: "Show Notes")
        default: return nil
        }
    }

    static func size(of face: PillFace, input: PillLookInput, skin: PillSkin) -> CGSize {
        let m = skin.metrics, h = m.thickness, state = face.state
        let lineMax = input.dock.isSide ? PillLayout.sideAttachMaxWidth : m.noticeMaxWidth
        switch state.width {
        case .fixed(let width):
            return CGSize(width: width, height: h)
        case .words(let minimum):
            // The body fits its words exactly: sign, words, and the button or the same room again after them.
            guard let words = words(state, skin: skin) else { return CGSize(width: minimum, height: h) }
            let most = state.button == nil ? lineMax : PillRules.largestLine.width
            return CGSize(width: min(most, max(minimum, words.start + words.text + words.end)), height: h)
        case .live(let text):
            return CGSize(width: PillLiveWords.width(text, skin: skin, atMost: lineMax), height: h)
        case .own:
            break
        }
        switch face {
        case .tucked:
            // A top dock slides the tab; other docks shrink it as they fade away.
            if input.dock.pin.y == 0 && !input.dock.isSide { return input.dock.resting(m.resting) }
            return input.dock.resting(PillIdleTuck.sliver)
        case .ready:
            return CGSize(width: m.readyLength, height: h)
        case .card(let notice):
            return PillCardModel(notice: notice).size(skin: skin, dock: input.dock)
        case .changes(let diff, let original):
            return PillChangesText.cardSize(diff, original: original, skin: skin, dock: input.dock)
        default:
            return input.dock.resting(m.resting)
        }
    }
}

extension PillSkin.TypeScale {
    /// The width a single line of text needs in this skin, rounded up. Measured once per text and
    /// role: the pill re-builds its look on every hover and phase change, so measuring again each time
    /// would make those changes wait on text layout.
    func width(_ text: String, _ role: Role) -> CGFloat {
        let font = nsFont(role)
        let key = "\(role)|\(font.fontName)|\(font.pointSize)|\(text)"
        return PillTextMeasure.cached(key) {
            ceil((text as NSString).size(withAttributes: [.font: font]).width) + 1
        }
    }
}

/// A small memo for text widths and heights. Only the main thread builds looks, but a lock keeps
/// tests and previews that build them elsewhere safe.
enum PillTextMeasure {
    private static let lock = NSLock()
    private static var values: [String: CGFloat] = [:]

    static func cached(_ key: String, _ measure: () -> CGFloat) -> CGFloat {
        lock.lock()
        if let value = values[key] { lock.unlock(); return value }
        lock.unlock()
        let value = measure()
        lock.lock()
        if values.count > 2_000 { values.removeAll() }
        values[key] = value
        lock.unlock()
        return value
    }
}
