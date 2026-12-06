import SwiftUI
import AppKit

// MARK: - What the pill looks like right now
//
// The pill is ONE shape. Every state is a `PillLook`: what it shows (`PillFace`), how big it is
// and how round. `PillLookBuilder` turns the engine's state into a look (pure, unit-tested), and
// `PillMorphBody` animates one look into the next: size and corner radius move, the content
// cross-fades inside. Notices and cards are looks too: they grow out of the same body.
//
// Wispr's set (spec section 3): processing shows bars and a spinner with no words; polishing shows
// the transform name and a spinner; the only words are "Done. See changes", "Cleaned up!", the
// Undo states and the notices of Appendix A. No countdowns, no "Writing 4s", no "Still working".

/// The parts of the open idle pill.
enum PillReadySegment: String, CaseIterable, Equatable {
    case dictate, note, wand, wandOptions
}

enum PillFace: Equatable {
    case resting
    /// Rest after a few idle seconds: faded out, with a movement toward the dock (`PillIdleTuck`).
    case tucked
    case ready(hovered: PillReadySegment?)
    /// Mic is being opened: bars, not yet live.
    case starting
    /// Dictation in progress.
    case listening
    case handsFree
    /// Writing the dictation: resting bars and the spinner. No words.
    case processing
    /// Polishing a selection: the transform name (or "Polishing") and the spinner, over a fill that sweeps for 7 s.
    case polishing(title: String)
    /// Polish finished: "Done. See changes", or "Cleaned up!" for the cleanup nudge.
    case polished(autoCleanup: Bool)
    case cancelled
    case pasted
    case hiddenForHour
    /// One short line: notices, hints, errors.
    case line(text: String, tone: PillTone)
    /// A notice card. The card's own model is built from the notice.
    case card(FlowPillNotice)
    /// "See changes" clicked: the pill grows into the Changes card (polished text, or the original).
    case changes(PolishDiff, original: Bool)
    /// `dismissable`: caught automatically, so "Not this one" sits beside Stop for the first two minutes.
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
        case .handsFree: return "handsFree"
        case .processing: return "processing"
        case .polishing: return "polishing"
        case .polished(let auto): return "polished-\(auto)"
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
    var isCard: Bool {
        switch self {
        case .card, .changes: return true
        default: return false
        }
    }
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
}

/// Wispr's sizes and timings for the pill's own states (spec section 3 and Appendix A).
enum PillWispr {
    static let thickness: CGFloat = 30
    static let processingWidth: CGFloat = 98
    static let polishingMinWidth: CGFloat = 116
    static let polishingGap: CGFloat = 8
    static let spinner: CGFloat = 13
    /// The check beside "Pasted", and the one beside "Cleaned up!" with its gap.
    static let statusMark: CGFloat = 13
    static let doneMark: CGFloat = 17
    static let doneWidth: CGFloat = 152
    static let errorWidth: CGFloat = 91
    /// Content changes: 100 ms on Wispr's curve.
    static let contentDuration = 0.1
    static let contentCurve = Animation.timingCurve(0.05, 0.6, 0.4, 0.95, duration: contentDuration)
    /// Size changes: 250 ms.
    // 23 Nov 2026: 0.25 s -> 0.18 s (nothing over about 0.2 s for pill size changes).
    static let sizeDuration = 0.18
    static let sizeCurve = Animation.timingCurve(0.4, 0, 0.2, 1, duration: sizeDuration)
    /// The polish fill runs left to right over this many seconds.
    static let polishFillSeconds = 7.0
    /// "Done. See changes" hides after 5 s; the cleanup nudge after 7 s for its first three showings.
    static func changesSeconds(autoCleanup: Bool, earlierShowings: Int) -> Double {
        autoCleanup && earlierShowings < 3 ? 7 : 5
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
}

/// Everything the look depends on, gathered from the engine and the hover state.
struct PillLookInput: Equatable {
    var phase: PillPhase = .idle
    var dock: PillDockEdge = .bottom
    var hovered = false
    var hoveredSegment: PillReadySegment?
    var tipVisible = false
    var notice: FlowPillNotice?
    /// No longer drawn: Wispr shows no words while the mic opens or the mic changes.
    var micHint: String?
    var showingError = false
    var hiddenForHour = false
    var meeting = false
    var meetingPaused = false
    var meetingDismissable = false
    var meetingDetected = false
    /// No longer drawn: processing shows no words (see `PillFace.processing`).
    var thinkingCaption: String?
    var polishTitle = "Polishing"
    /// No longer drawn: the polish fill runs on its own 7 s clock (`PillWispr.polishFillSeconds`).
    var polishProgress: Double?
    var autoCleanup = false
    var wandLabel = "Grammar"
    /// The finished polish whose Changes card is open, and whether it shows the original text.
    var changes: PolishDiff?
    var changesOriginal = false
    /// Rest has lasted long enough to tuck away (`PillIdleTuck`), and whether the pill hangs under a camera notch.
    var tucked = false
    var underNotch = false
    var notchRadius: CGFloat = PillTopDock.defaultNotchRadius
    /// Reduce Motion: tucking fades instead of sliding.
    var reduceMotion = false
}

enum PillLookBuilder {
    static func look(_ input: PillLookInput, skin: PillSkin) -> PillLook {
        let face = face(input)
        let size = size(of: face, input: input, skin: skin)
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
        var tint: Color?
        if face == .error { tint = skin.palette.danger }
        else if case .meeting(let paused, _) = face { tint = paused ? skin.surface.edgeHover : skin.palette.live }
        var look = PillLook(face: face, size: size, radius: radius, tint: tint, tip: tip(face, input: input))
        switch face {
        case .ready: look.lead = .note; look.trail = .wand
        case .handsFree: look.lead = .cancel; look.trail = .finish
        default: break
        }
        placeAtEdge(&look, input: input, skin: skin)
        return look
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

    /// The resting tab tucks into the camera edge. Working faces have their own rounded surface,
    /// separated by the same short gap as other top-docked pills.
    private static func placeUnderNotch(_ look: inout PillLook, input: PillLookInput, skin: PillSkin) {
        switch look.face {
        case .resting, .tucked:
            // A small tab of the notch: 44 x 6 showing. Tucked, it slides up into the notch, out of sight.
            look.size = PillTopDock.notchTab
            look.radius = PillTopDock.notchTab.height / 2
            look.hiddenTop = look.radius
            if look.face == .tucked {
                look.opacity = 0
                if input.reduceMotion { look.edgeInset = 0 }
                else { look.edgeInset = -(look.size.height + look.hiddenTop + 14) }
            } else {
                look.edgeInset = 0
            }
        default:
            if !look.face.isCard { look.radius = min(input.notchRadius, min(look.size.width, look.size.height) / 2) }
            look.edgeInset = PillTopDock.gap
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
        case .recording: return .listening
        case .locked: return .handsFree
        case .transcribing: return .processing
        case .polishingSelection: return .polishing(title: input.polishTitle)
        case .polishDone:
            if let diff = input.changes { return .changes(diff, original: input.changesOriginal) }
            return .polished(autoCleanup: input.autoCleanup)
        case .cancelled: return .cancelled
        case .undoPaste: return .pasted
        case .idle:
            // A running meeting keeps its face and Stop button: failure flashes, lines and hover never cover them.
            if input.meeting { return .meeting(paused: input.meetingPaused, dismissable: input.meetingDismissable) }
            if input.showingError { return .error }
            if let line = lineFace(input) { return line }
            if input.hovered { return .ready(hovered: input.hoveredSegment) }
            return input.tucked ? .tucked : .resting
        }
    }

    private static func lineFace(_ input: PillLookInput) -> PillFace? {
        guard let notice = input.notice, !notice.isCard else { return nil }
        return .line(text: notice.line, tone: notice.tone)
    }

    private static func tip(_ face: PillFace, input: PillLookInput) -> PillTipText? {
        guard input.tipVisible else { return nil }
        switch face {
        case .ready(let segment?):
            switch segment {
            case .dictate: return PillTipText(label: "Dictate", key: FlowShortcutName.dictation)
            case .note: return PillTipText(label: input.meetingDetected ? "Take notes" : "New note")
            case .wand: return PillTipText(label: input.wandLabel)
            case .wandOptions: return PillTipText(label: "Polish options")
            }
        case .handsFree: return PillTipText(label: "Press", key: FlowShortcutName.dictation + " to finish")
        case .listening: return nil
        case .meeting: return PillTipText(label: "Show notes")
        default: return nil
        }
    }

    static func size(of face: PillFace, input: PillLookInput, skin: PillSkin) -> CGSize {
        let m = skin.metrics, t = skin.type
        let h = m.thickness
        func text(_ s: String, _ role: PillSkin.TypeScale.Role = .label) -> CGFloat { t.width(s, role) }
        let lineMax = input.dock.isSide ? PillLayout.sideAttachMaxWidth : m.noticeMaxWidth
        switch face {
        case .resting:
            return input.dock.resting(m.resting)
        case .tucked:
            // A top dock slides the tab; other docks shrink it as they fade away.
            if input.dock.pin.y == 0 && !input.dock.isSide { return input.dock.resting(m.resting) }
            return input.dock.resting(PillIdleTuck.sliver)
        case .ready:
            return CGSize(width: m.readyLength, height: h)
        case .starting, .listening:
            return CGSize(width: m.pushToTalkLength, height: h)
        case .handsFree:
            return CGSize(width: m.handsFreeLength, height: h)
        case .processing:
            return CGSize(width: PillWispr.processingWidth, height: h)
        case .polishing(let title):
            // Fits its words and spinner, so a short name does not sit lopsided and a long one is not cut early.
            let width = m.statusPadding * 2 + text(title, .button) + PillWispr.polishingGap + PillWispr.spinner
            return CGSize(width: min(lineMax, max(PillWispr.polishingMinWidth, width)), height: h)
        case .polished(let auto):
            guard auto else { return CGSize(width: PillWispr.doneWidth, height: h) }
            // Both words as drawn, plus the check that appears beside them.
            let words = text("Cleaned up!", .button) + text("  See what's changed", .button)
            return CGSize(width: m.statusPadding * 2 + PillWispr.doneMark + words, height: h)
        case .cancelled:
            return CGSize(width: m.statusPadding + text("Transcript cancelled") + m.statusGap + undoWidth(t) + 5, height: h)
        case .pasted:
            let mark = PillWispr.statusMark + m.statusGap
            return CGSize(width: m.statusPadding + mark + text("Pasted") + m.statusGap + undoWidth(t) + 5, height: h)
        case .hiddenForHour:
            return CGSize(width: m.statusPadding + text("The Flow Bar will be hidden for an hour") + m.statusGap + undoWidth(t) + 5, height: h)
        case .line(let words, let tone):
            let mark: CGFloat = tone == .info ? 0 : m.noticeIcon + 7
            let width = m.noticePadding * 2 + mark + text(words)
            return CGSize(width: min(lineMax, max(h * 2, width)), height: h)
        case .card(let notice):
            return PillCardModel(notice: notice).size(skin: skin, dock: input.dock)
        case .changes(let diff, let original):
            return PillChangesText.cardSize(diff, original: original, skin: skin, dock: input.dock)
        case .meeting(_, let dismissable):
            return CGSize(width: m.meetingLength + (dismissable ? PillMeetingDismiss.extraWidth : 0), height: h)
        case .error:
            return CGSize(width: PillWispr.errorWidth, height: h)
        }
    }

    static func undoWidth(_ t: PillSkin.TypeScale) -> CGFloat { t.width("Undo", .button) + 16 }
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
