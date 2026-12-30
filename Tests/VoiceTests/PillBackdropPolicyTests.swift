import Foundation
import Testing
@testable import Voice

@Suite("Pill backdrop visibility")
struct PillBackdropPolicyTests {
    private func mode(glass: Bool = true, shown: Bool = true, resting: Bool, tucked: Bool = false) -> PillBackdropPolicy.Mode {
        PillBackdropPolicy.mode(isGlass: glass, isShown: shown, resting: resting, hasFrame: true, frameAge: 0, tucked: tucked)
    }

    @Test("Flat and hidden pills do not capture")
    func flatOrHiddenIsOff() {
        #expect(mode(glass: false, resting: false) == .off)
        #expect(mode(shown: false, resting: true) == .off)
    }

    @Test("A visible resting or active glass pill follows moving content")
    func visibleIsLive() {
        #expect(mode(resting: true) == .live)
        #expect(mode(resting: false) == .live)
    }

    @Test("A tucked pill stops capturing and keeps its last frame for the fade")
    func tuckedHolds() {
        #expect(mode(resting: true, tucked: true) == .hold)
        #expect(mode(shown: false, resting: true, tucked: true) == .off)
    }

    @Test("A resting pill follows at a third of the rate; an open or working pill gets the full rate")
    func restingFollowsSlower() {
        #expect(PillBackdropPolicy.fps(resting: true) == 5)
        #expect(PillBackdropPolicy.fps(resting: false) == 30)
        #expect(PillBackdropPolicy.fps(resting: true) < PillBackdropPolicy.fps(resting: false))
    }

    @Test("A live stream that stops delivering frames counts as stalled and gets restarted")
    func stalledStreamIsDetected() {
        // Working pill at 30 fps: a 3 s silence is a stall, half a second is not.
        #expect(!PillBackdropPolicy.stalled(age: 0.5, fps: 30))
        #expect(PillBackdropPolicy.stalled(age: 10, fps: 30))
        // Resting at 1 fps: frames normally land every second, so 10 s of silence is a stall too.
        #expect(!PillBackdropPolicy.stalled(age: 2, fps: 1))
        #expect(PillBackdropPolicy.stalled(age: 10, fps: 1))
        // Zero fps never receives frames by design; the watchdog must not churn it.
        #expect(PillBackdropPolicy.stalled(age: 100, fps: 0) == PillBackdropPolicy.stalled(age: 100, fps: 1))
    }

    @Test("See-through skins carry a slow living drift; black Jet and the flat skin stand still")
    func glassDrift() {
        #expect(PillSkin.jet.motion.drift == 0)
        #expect(PillSkin.clear.motion.drift > 0)
        #expect(PillSkin.liquid.motion.drift > 0)
        #expect(PillSkin.standard.motion.drift == 0)
    }

    @Test("A nearly opaque skin at rest refreshes once a second; see-through skins and an open pill do not slow down")
    func opaqueRestingIsNearlyFree() {
        #expect(PillBackdropPolicy.fps(resting: true, tintOpacity: 0.94) == 1)
        #expect(PillBackdropPolicy.fps(resting: true, tintOpacity: 0.35) == 5)
        #expect(PillBackdropPolicy.fps(resting: false, tintOpacity: 0.94) == 30)
        #expect(PillSkin.clear.glassTintOpacity < PillBackdropPolicy.opaqueTint)
        #expect(PillSkin.liquid.glassTintOpacity < PillBackdropPolicy.opaqueTint)
        #expect(PillSkin.standard.glassTintOpacity == 0)
    }
}
