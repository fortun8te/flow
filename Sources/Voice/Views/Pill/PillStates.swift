import SwiftUI

// MARK: - Every state of the pill, one entry each
//
// A state is what stands on the pill: a sign, the bars, words, a button in it, buttons beside it, and how wide it
// is. To change what a state shows, change its entry here. To add one: a case in `PillFace`, an entry here, when it
// shows (`PillLookBuilder.face`) and a scene (`PillInspectionScene.all`). Sizes and wording: PillTokens.swift.

struct PillState {
    enum Sign { case none, microphone, spinner, tone(PillTone) }

    enum Width {
        /// As wide as this, whatever is on it.
        case fixed(CGFloat)
        /// As wide as its words, sign and button, and at least this.
        case words(atLeast: CGFloat)
        /// Live words: grows in steps (`PillLiveWords`).
        case live(String)
        /// Its own rule, in `PillLookBuilder.size`: rest, cards and the open pill under the pointer.
        case own
    }

    /// A button inside the pill, after the words.
    enum Button { case seeChanges, undoCancel, undoPaste, undoHide
        var title: String { self == .seeChanges ? PillWord.seeChanges.now : PillWord.undo.now }
    }

    var sign = Sign.none
    var bars = PillWave.off
    var words: String?
    var button: Button?
    /// Round buttons beside the pill, before and after it.
    var lead: PillBud?
    var trail: PillBud?
    var width = Width.own
    /// No words: at a side of the screen it stands along the edge.
    var upright = false
    /// A click anywhere on the pill stops and pastes.
    var clickFinishes = false
}

extension PillFace {
    var state: PillState {
        let work = PillState.Width.fixed(PillToken.workWidth.points)
        // The microphone and the spinner beside the bars are a matter of taste, so they are values in the table.
        let microphone: PillState.Sign = PillToken.micSign.on ? .microphone : .none
        let writing: PillState.Sign = PillToken.workSpinner.on ? .spinner : .none
        let line = PillState.Width.words(atLeast: PillToken.thickness.points * 2)
        let polish = PillState.Width.words(atLeast: PillToken.polishMinWidth.points)

        switch self {
        case .resting, .tucked, .card, .changes:
            return PillState()
        case .ready:
            return PillState(lead: .note, trail: .wand, upright: true)

        case .starting:
            return PillState(sign: microphone, bars: .rest, width: work, upright: true)
        case .listening:
            return PillState(sign: microphone, bars: .live, width: work, upright: true, clickFinishes: true)
        case .handsFree:
            return PillState(sign: microphone, bars: .live, lead: .cancel, trail: .finish, width: work, upright: true)
        case .livePreview(let text, let handsFree):
            return PillState(bars: .live, lead: handsFree ? .cancel : nil, trail: handsFree ? .finish : nil,
                             width: .live(text), clickFinishes: !handsFree)
        case .processing:
            return PillState(sign: writing, bars: .busy, width: work, upright: true)
        case .error:
            return PillState(sign: .tone(.error), bars: .rest, width: work, upright: true)

        case .warming:
            return PillState(sign: .spinner, words: PillWord.warming.now, width: polish)
        case .polishing(let title):
            return PillState(sign: .spinner, words: title, width: polish)
        case .polished(let auto, _):
            return PillState(sign: .tone(.success), words: (auto ? PillWord.cleanedUp : .polished).now, button: .seeChanges, width: line)
        case .pasted:
            return PillState(sign: .tone(.success), words: PillWord.pasted.now, button: .undoPaste, width: line)
        case .cancelled:
            return PillState(words: PillWord.cancelled.now, button: .undoCancel, width: line)
        case .hiddenForHour:
            return PillState(words: PillWord.hidden.now, button: .undoHide, width: line)
        case .line(let text, let tone):
            return PillState(sign: tone == .info ? .none : .tone(tone), words: text, width: line)

        case .meeting(_, let dismissable):
            return PillState(width: .fixed(PillToken.meetingWidth.points + (dismissable ? PillMeetingDismiss.extraWidth : 0)))
        }
    }
}
