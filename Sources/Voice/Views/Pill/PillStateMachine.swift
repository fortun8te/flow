import Foundation
import CoreGraphics

// MARK: - Pill states
//
// The pill has two layers of state:
//   1. `PillPhase`: what the dictation engine is doing, resolved from `RecordingState` by
//      `PillPhaseResolver`. `PillTransitions` names the spring for every pair of phases.
//   2. Inside `.idle`, `FlowPillMachine` (FlowPillState.swift) handles hover: resting <-> ready.
// `PillLookBuilder` (PillLook.swift) turns both, plus any notice, into the one look on screen.

enum PillPhase: Equatable, CaseIterable {
    /// Resting sliver, or the ready pill under the pointer.
    case idle
    /// Recording itself never waits: the capture is retained and the bars show as usual (see `PillWarmth`); this face
    /// only explains a slow first paste instead of a bare spinner.
    case warming
    /// The microphone is opening.
    case starting
    /// Push-to-talk: bars follow the voice.
    case recording
    /// Hands-free: cancel, bars, finish.
    case locked
    /// Writing the dictation.
    case transcribing
    /// Opt+1: polishing the selected text.
    case polishingSelection
    /// "Polished": a click shows the changes.
    case polishDone
    /// "Transcript cancelled" with Undo.
    case cancelled
    /// "Pasted" with Undo (off by default).
    case undoPaste

    var keepsPillVisible: Bool {
        switch self {
        case .starting, .recording, .locked, .transcribing, .polishingSelection, .warming: return true
        case .idle, .polishDone, .cancelled, .undoPaste: return false
        }
    }

    /// Phases that say something in words.
    var hasWords: Bool {
        switch self {
        case .polishingSelection, .polishDone, .cancelled, .undoPaste, .transcribing, .starting, .warming: return true
        case .idle, .recording, .locked: return false
        }
    }

}

/// Which phase to show for the engine's flags.
enum PillPhaseResolver {
    static func phase(isRecording: Bool, isLocked: Bool, pendingStart: Bool,
                      isTranscribing: Bool, isPolishingSelection: Bool,
                      showingCancelled: Bool, showingUndoPaste: Bool,
                      showingPolishDone: Bool = false, warming: Bool = false) -> PillPhase {
        // A latched lock always shows its cancel and finish, even if the engine stopped
        // underneath it, so the user can still get out.
        if isLocked { return .locked }
        if isRecording { return .recording }
        // Never over a live recording or lock above, whose waveform and finish tap must stay reachable.
        if warming && (pendingStart || isTranscribing) { return .warming }
        if pendingStart { return .starting }
        if isTranscribing { return .transcribing }
        if isPolishingSelection { return .polishingSelection }
        if showingPolishDone { return .polishDone }
        if showingCancelled { return .cancelled }
        if showingUndoPaste { return .undoPaste }
        return .idle
    }
}

/// How one phase change moves on screen. The skin turns it into an animation.
enum PillMotion: Equatable {
    /// No animation: the hotkey must feel instant.
    case instant
    /// The shape morphs to the next size.
    case morph
    /// A calmer ease back to rest.
    case settle
}

/// Every transition, spelled out.
enum PillTransitions {
    static func motion(from: PillPhase, to: PillPhase) -> PillMotion {
        if from == to { return .instant }
        switch (from, to) {
        // The hotkey: the bar must answer on the very next frame.
        case (.idle, .starting), (.idle, .recording), (.idle, .locked), (.idle, .warming):
            return .instant
        // A new dictation interrupts whatever the pill was saying.
        case (.polishDone, .starting), (.cancelled, .starting), (.undoPaste, .starting),
             (.polishDone, .recording), (.cancelled, .recording), (.undoPaste, .recording),
             (.transcribing, .starting), (.transcribing, .recording),
             (.warming, .starting), (.warming, .recording), (.warming, .locked),
             (.polishDone, .warming), (.cancelled, .warming),
             (.undoPaste, .warming), (.transcribing, .warming):
            return .instant
        case (_, .idle):
            return .settle
        default:
            return .morph
        }
    }

    /// The spring for a change, and how far into it the first frame is drawn. The app and the films both ask here.
    static func spring(from: PillPhase, to: PillPhase, face: PillFace, motion: PillSkin.Motion) -> (spring: PillSkin.Motion.Spring, head: Double) {
        if from == to {
            // Hover, a card, other words: the engine did nothing.
            return (face.isCard ? motion.morph : face.isResting ? motion.settle : motion.quick, 0)
        }
        switch Self.motion(from: from, to: to) {
        case .instant: return (motion.quick, PillPace.head)
        // Out of rest there is nothing to hand over: the pill opens at the speed of the hotkey.
        case .morph: return (from == .idle ? motion.quick : motion.morph, 0)
        // Back to idle with something to say is a change like any other; only going to rest is slower.
        case .settle: return (face.isResting ? motion.settle : motion.morph, 0)
        }
    }
}
