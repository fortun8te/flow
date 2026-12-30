import Testing
import CoreGraphics
import Foundation
@testable import Voice

@Suite("Pill warm gate and new faces", .serialized) @MainActor
struct PillWarmthTests {
    private func look(_ edit: (inout PillLookInput) -> Void) -> PillLook {
        var input = PillLookInput()
        edit(&input)
        return PillLookBuilder.look(input, skin: .standard)
    }

    // MARK: Warm gate

    @Test("Before the first warm, the resting pill waits for speech ready and the launch cleanup")
    func gateBeforeFirstWarm() {
        for speech: ModelState in [.notDownloaded, .loading, .downloading(progress: 0.4), .error("x")] {
            #expect(!PillWarmth.restingAllowed(everWarm: false, speech: speech, cleanup: .settled, legacyReady: true))
        }
        #expect(!PillWarmth.restingAllowed(everWarm: false, speech: .ready, cleanup: .warming, legacyReady: true))
        #expect(PillWarmth.restingAllowed(everWarm: false, speech: .ready, cleanup: .settled, legacyReady: true))
    }

    @Test("After the first warm, idle unloads never hide the resting pill; the older rule decides")
    func gateAfterFirstWarm() {
        #expect(PillWarmth.restingAllowed(everWarm: true, speech: .loading, cleanup: .warming, legacyReady: true))
        #expect(!PillWarmth.restingAllowed(everWarm: true, speech: .ready, cleanup: .settled, legacyReady: false))
    }

    @Test("Only an installed, unloaded Qwen 4 Mac editor with cleanup on is warmed at launch")
    func launchCleanupWarm() {
        #expect(PillWarmth.cleanupNeedsLaunchWarm(cleanupOn: true, qwen4Mac: true, installed: true, hasWorker: false))
        #expect(!PillWarmth.cleanupNeedsLaunchWarm(cleanupOn: false, qwen4Mac: true, installed: true, hasWorker: false))
        #expect(!PillWarmth.cleanupNeedsLaunchWarm(cleanupOn: true, qwen4Mac: false, installed: true, hasWorker: false))
        #expect(!PillWarmth.cleanupNeedsLaunchWarm(cleanupOn: true, qwen4Mac: true, installed: false, hasWorker: false))
        #expect(!PillWarmth.cleanupNeedsLaunchWarm(cleanupOn: true, qwen4Mac: true, installed: true, hasWorker: true))
    }

    @Test("A gate that was never started keeps the older readiness rule (previews, harnesses)")
    func unstartedGate() {
        let gate = PillWarmGate()
        #expect(gate.restingAllowed(legacyReady: true))
        #expect(!gate.restingAllowed(legacyReady: false))
        #expect(!gate.speechWarming)
    }

    // MARK: Phases

    @Test("Warming only replaces a wait, never a live recording or hands-free lock")
    func warmingPhase() {
        func phase(recording: Bool = false, locked: Bool = false, pending: Bool = false, transcribing: Bool = false) -> PillPhase {
            PillPhaseResolver.phase(isRecording: recording, isLocked: locked, pendingStart: pending,
                                    isTranscribing: transcribing, isPolishingSelection: false,
                                    showingCancelled: false, showingUndoPaste: false, warming: true)
        }
        #expect(phase(transcribing: true) == .warming)
        #expect(phase(pending: true) == .warming)
        #expect(phase(recording: true) == .recording)
        #expect(phase(recording: true, locked: true) == .locked)
        #expect(phase() == .idle)
        #expect(PillPhaseResolver.phase(isRecording: false, isLocked: false, pendingStart: false, isTranscribing: true,
                                        isPolishingSelection: false, showingCancelled: false, showingUndoPaste: false) == .transcribing)
    }

    @Test("Warming hands over to capture at once and morphs into the result")
    func warmingMotion() {
        #expect(PillTransitions.motion(from: .warming, to: .recording) == .instant)
        #expect(PillTransitions.motion(from: .warming, to: .undoPaste) == .morph)
        #expect(PillTransitions.motion(from: .warming, to: .idle) == .settle)
    }

    // MARK: Faces

    @Test("Every working state has its own look: warming, processing, starting and error differ")
    func distinctFaces() {
        let warming = look { $0.phase = .warming }
        let processing = look { $0.phase = .transcribing }
        let starting = look { $0.phase = .starting }
        let error = look { $0.showingError = true }
        #expect(warming.face == .warming)
        #expect(processing.face == .processing)
        #expect(warming.face.key != processing.face.key)
        #expect(warming.size.width > processing.size.width - 1)
        // Starting and error used to draw the same faint bars; error now has its red tint and bars.
        #expect(starting.face == .starting)
        #expect(error.face == .error)
    }

    @Test("A failure with a reason is one look: the line in the red edge, no bare-bars flash first")
    func errorWithReason() {
        let notice = FlowPillNotice.wispr(forToast: "Couldn't read selected text. Select text to polish.")
        let flashing = look { $0.showingError = true; $0.notice = notice }
        let after = look { $0.notice = notice }
        guard case .line = flashing.face else { Issue.record("expected the reason line"); return }
        #expect(flashing.face == after.face)
        #expect(flashing.size == after.size)
        #expect(flashing == after)
    }

    @Test("Live polished words: the pill hugs them in steps up to one width, hands-free keeps cancel and finish")
    func livePreview() {
        let short = look { $0.phase = .recording; $0.livePolishText = "Send the draft" }
        let long = look { $0.phase = .recording; $0.livePolishText = String(repeating: "and then book the studio ", count: 6) }
        #expect(short.face.key == "livePreview")
        #expect(short.size.height == long.size.height && short.size.width < long.size.width)
        // One more letter inside a step does not move the pill.
        let next = look { $0.phase = .recording; $0.livePolishText = "Send the draff" }
        #expect(next.size == short.size)
        let handsFree = look { $0.phase = .locked; $0.livePolishText = "Send the draft" }
        #expect(handsFree.lead == .cancel && handsFree.trail == .finish)
        // No text (flag off, nothing yet): the plain listening face.
        #expect(look { $0.phase = .recording }.face == .listening)
        #expect(look { $0.phase = .recording; $0.livePolishText = "" }.face == .listening)
    }

    @Test("Live preview is on by default and off only when turned off")
    func livePreviewFlagDefault() {
        let key = PillLivePolishSignal.flagKey
        let saved = UserDefaults.standard.object(forKey: key)
        defer {
            if let saved { UserDefaults.standard.set(saved, forKey: key) }
            else { UserDefaults.standard.removeObject(forKey: key) }
        }
        UserDefaults.standard.removeObject(forKey: key)
        #expect(PillLivePolishSignal.flagEnabled)
        UserDefaults.standard.set(false, forKey: key)
        #expect(!PillLivePolishSignal.flagEnabled)
    }

    @Test("The live line shows the newest words from a word boundary")
    func liveTail() {
        #expect(PillLivePolishSignal.tail("Short line") == "Short line")
        let tail = PillLivePolishSignal.tail("so the plan for tomorrow is to send Ana the draft first, then book the studio for the whole afternoon")
        #expect(tail.hasSuffix("for the whole afternoon"))
        #expect(tail.count <= 90 && !tail.contains("…"))
        #expect("so the plan for tomorrow is to send".contains(tail.prefix(10)))
    }

    @Test("The pill can never grow past its limits, whatever text it is given")
    func neverTooBig() {
        let endless = String(repeating: "a very long sentence that never seems to end ", count: 40)
        let looks = [
            look { $0.phase = .recording; $0.livePolishText = endless },
            look { $0.phase = .locked; $0.livePolishText = endless },
            look { $0.phase = .polishingSelection; $0.polishTitle = endless },
            look { $0.notice = .wispr(forToast: endless) },
            look { $0.phase = .polishDone; $0.autoCleanup = true },
        ]
        for look in looks {
            let largest = look.face.isCard ? PillRules.largestCard : PillRules.largestLine
            #expect(look.size.width <= largest.width && look.size.height <= largest.height, "\(look.face.key) \(look.size)")
        }
    }
}
