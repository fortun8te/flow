import Testing
import CoreAudio
import Foundation
@testable import Voice

/// The pill as it is drawn, frame by frame, in every place: what `PillMotor` answers at each moment.
@Suite("Pill motion, frame by frame", .serialized) @MainActor
struct PillMotorTests {
    private let bounds = PillLayout.panelSize
    private let skin = PillSkin.standard

    private struct Place: CustomStringConvertible {
        var dock: PillDockEdge
        var notch = false
        var description: String { notch ? "top under the notch" : dock.rawValue }
        static let all = PillDockEdge.allCases.map { Place(dock: $0) } + [Place(dock: .top, notch: true)]
    }

    private func look(_ place: Place, _ change: (inout PillLookInput) -> Void) -> PillLook {
        var input = PillLookInput()
        input.dock = place.dock
        input.underNotch = place.notch
        change(&input)
        return PillLookBuilder.look(input, skin: skin)
    }

    private typealias Change = (inout PillLookInput) -> Void
    private let rest: Change = { _ in }
    private let ready: Change = { $0.hovered = true }
    private let listen: Change = { $0.phase = .recording; $0.mic = .laptop }
    private let free: Change = { $0.phase = .locked; $0.mic = .laptop; $0.lockTipVisible = true }
    private let write: Change = { $0.phase = .transcribing }
    private let polish: Change = { $0.phase = .polishingSelection }
    private let done: Change = { $0.phase = .polishDone }
    private let cancelled: Change = { $0.phase = .cancelled }
    private let changes: Change = { $0.phase = .polishDone; $0.changes = PolishDiff(original: "ok so", polished: "OK, so.") }
    private let line: Change = { $0.notice = FlowPillNotice.wispr(forToast: "Couldn't read selected text. Select text to polish.") }

    private var scripts: [(String, [(Double, Change)])] {
        [("dictate", [(0.5, listen), (2, write), (3, rest)]),
         ("hands-free", [(0.5, listen), (0.64, free), (3, write), (4, rest)]),
         ("polish", [(0.5, polish), (2, done), (4, changes), (6, rest)]),
         ("hover", [(0.5, ready), (1.5, rest)]),
         ("cancel", [(0.5, free), (1.5, cancelled), (4, rest)]),
         ("line", [(0.5, polish), (1.2, line), (4, rest)]),
         ("in and out", [(0.5, listen), (0.56, rest), (0.63, listen), (0.7, free), (0.78, write), (0.84, listen), (0.9, rest)]),
         ("polish again", [(0.5, polish), (0.6, done), (0.7, polish), (0.8, line), (0.88, polish), (0.95, rest)])]
    }

    private func spring(_ from: PillLook, _ to: PillLook) -> PillSkin.Motion.Spring {
        to.face.isResting ? skin.motion.settle : from.face.isResting ? skin.motion.quick : skin.motion.morph
    }

    /// Runs a script and hands over every frame at 120 per second.
    private func play(_ script: [(Double, Change)], at place: Place, reduceMotion: Bool = false, each: (Double, PillFrame, PillLook) -> Void) {
        let motor = PillMotor()
        var now = look(place, rest), queue = script[...]
        let track = PillGlowTrack(kind: .dictation, start: 0, expected: 8)
        for tick in 0...Int((script.last!.0 + 1) * 120) {
            let t = Double(tick) / 120
            var next = now
            while let first = queue.first, first.0 <= t { next = look(place, first.1); queue.removeFirst() }
            motor.aim(next, geometry: PillLayoutEngine.geometry(next, dock: place.dock, in: bounds, skin: skin), dock: place.dock,
                      spring: spring(now, next), glow: next.face.glows ? track : nil, reduceMotion: reduceMotion, at: t)
            now = next
            each(t, motor.frame(at: t), now)
        }
    }

    // MARK: Never an empty black pill

    @Test("An open pill always shows its bars, and they stay bright from listening to writing")
    func neverEmpty() {
        for place in Place.all {
            for (name, script) in scripts.prefix(2) {
                var empty = 0, dim = 0
                play(script, at: place) { _, frame, look in
                    let body = frame.geometry.slot(.body).rect
                    guard look.wave != .off, min(body.width, body.height) > 22 else { return }
                    if frame.wave < 0.25 { empty += 1 }
                    if look.wave == .busy, max(frame.voice, frame.busy * PillToken.barWorkInk.now) < 0.4 { dim += 1 }
                }
                #expect(empty <= 5, "\(place) \(name): \(empty) of 120 frames a second without bars")
                #expect(dim == 0, "\(place) \(name): \(dim) dim frames")
            }
        }
    }

    // MARK: Shape

    @Test("The edge the pill is docked on never moves while it works, however a change is interrupted")
    func noAnchorJump() {
        for place in Place.all {
            for (name, script) in scripts {
                var last: CGRect?
                play(script, at: place) { t, frame, look in
                    let body = frame.geometry.slot(.body).rect, pill = frame.geometry.pill.rect
                    // The docked edge itself. A top pill at rest hangs a little higher, on its own spring.
                    switch place.dock {
                    case .left: #expect(abs(body.minX - PillLayoutEngine.inset) < 0.5, "\(place) \(name) \(t)")
                    case .right: #expect(abs(body.maxX - (bounds.width - PillLayoutEngine.inset)) < 0.5, "\(place) \(name) \(t)")
                    case .bottom, .bottomLeft, .bottomRight:
                        #expect(abs(body.maxY - (bounds.height - PillLayoutEngine.inset)) < 0.5, "\(place) \(name) \(t)")
                    default:
                        if place.notch { #expect(abs(body.minY - PillTopDock.defaultNotchRadius) < 0.5, "\(place) \(name) \(t)") }
                    }
                    // And nothing jumps: no edge of the drawn pill moves more than a spring can in one frame.
                    if let last, frame.geometry.pill.loose == 0 {
                        #expect(abs(body.midY - last.midY) < 16 && abs(body.width - last.width) < 32, "\(place) \(name) \(t)")
                    }
                    last = body
                    #expect(pill.width >= body.width - 0.01)
                }
            }
        }
    }

    @Test("A change halfway starts from the exact place and speed of that moment")
    func interruptionIsSmooth() {
        for place in Place.all {
            let motor = PillMotor()
            func aim(_ change: Change, _ t: Double) {
                let next = look(place, change)
                motor.aim(next, geometry: PillLayoutEngine.geometry(next, dock: place.dock, in: bounds, skin: skin),
                          dock: place.dock, spring: skin.motion.morph, at: t)
            }
            aim(rest, 0); aim(listen, 1)
            for (t, change) in [(1.06, rest), (1.13, free), (1.2, done), (1.29, write)] as [(Double, Change)] {
                let e = 0.0005
                let before = motor.geometry(at: t).slot(.body).rect, earlier = motor.geometry(at: t - e).slot(.body).rect
                aim(change, t)
                let after = motor.geometry(at: t).slot(.body).rect, later = motor.geometry(at: t + e).slot(.body).rect
                #expect(abs(before.width - after.width) < 0.01 && abs(before.height - after.height) < 0.01, "\(place) \(t)")
                let speedBefore = (before.width - earlier.width) / e, speedAfter = (later.width - after.width) / e
                #expect(abs(speedBefore - speedAfter) < 60, "\(place) \(t): \(speedBefore) then \(speedAfter) pt/s")
            }
        }
    }

    @Test("Between capsules the ends are true half circles at every size on the way")
    func cornersStayRound() {
        for place in Place.all where !place.notch {
            for (name, script) in scripts where name != "polish" {
                play(script, at: place) { t, frame, _ in
                    let body = frame.geometry.slot(.body)
                    #expect(abs(body.radius - min(body.rect.width, body.rect.height) / 2) < 0.01, "\(place) \(name) \(t): \(body)")
                }
            }
        }
        // A card's corner grows into its own radius and never passes half its height.
        for place in Place.all {
            play(scripts[2].1, at: place) { t, frame, _ in
                let body = frame.geometry.slot(.body)
                #expect(body.radius <= min(body.rect.width, body.rect.height) / 2 + 0.6 || place.notch, "\(place) \(t): \(body)")
            }
        }
    }

    // MARK: Content

    @Test("Old words are gone before new words come: never two lines at once, and never a long hole")
    func wordsHandOver() {
        for place in Place.all {
            for (name, script) in scripts {
                play(script, at: place) { t, frame, _ in
                    let shown = frame.words.map(\.opacity).sorted()
                    if shown.count > 1 { #expect(shown[shown.count - 2] < 0.3, "\(place) \(name) \(t): \(shown)") }
                    let signs = frame.signs.map(\.opacity).sorted()
                    if signs.count > 1 { #expect(signs[signs.count - 2] < 0.3, "\(place) \(name) \(t): \(signs)") }
                }
            }
        }
    }

    @Test("Everything a state has to say is fully there once it has settled, in every place")
    func settledContentIsWhole() {
        for place in Place.all {
            for change in [ready, listen, free, write, polish, done, cancelled, changes, line, { $0.meeting = true }, { $0.phase = .warming }] as [Change] {
                let look = look(place, change)
                let frame = PillFrame.settled(look, geometry: PillLayoutEngine.geometry(look, dock: place.dock, in: bounds, skin: skin), dock: place.dock)
                #expect(frame.words.count == (look.face.wordsKey == nil ? 0 : 1))
                #expect(frame.words.allSatisfy { $0.opacity == 1 && $0.button == 1 }, "\(place) \(look.face)")
                #expect(frame.signs.map(\.opacity) == (look.sign == nil ? [] : [1]), "\(place) \(look.face)")
                #expect(frame.leads.allSatisfy { $0.opacity == 1 } && frame.trails.allSatisfy { $0.opacity == 1 }, "\(place) \(look.face)")
                #expect(frame.wave == (look.wave == .off ? 0 : 1), "\(place) \(look.face)")
            }
        }
    }

    @Test("Listening, hands-free and writing keep the bars and the sign on the same spot")
    func waveNeverShifts() {
        for place in Place.all {
            let places = [listen, free, write, { $0.phase = .recording }, { $0.phase = .recording; $0.mic = .desk; $0.micHint = "AT2040" }].map { (change: @escaping Change) in
                let look = look(place, change)
                let geometry = PillLayoutEngine.geometry(look, dock: place.dock, in: bounds, skin: skin)
                return (wave: geometry.wave, sign: geometry.sign)
            }
            // A side dock's column is centred with its buttons, which are equal, so there too nothing moves.
            for other in places.dropFirst() {
                #expect(abs(other.wave.x - places[0].wave.x) < 0.01 && abs(other.wave.y - places[0].wave.y) < 0.01, "\(place)")
                #expect(abs(other.sign.x - places[0].sign.x) < 0.01 && abs(other.sign.y - places[0].sign.y) < 0.01, "\(place)")
            }
        }
        // And on the way there too.
        for place in Place.all {
            var spot: CGPoint?
            play([(0.5, listen), (1.2, free), (2.5, write)], at: place) { t, frame, _ in
                guard t > 1.19 else { return }
                if let spot { #expect(abs(frame.geometry.wave.x - spot.x) < 0.5 && abs(frame.geometry.wave.y - spot.y) < 0.5, "\(place) \(t)") }
                else { spot = frame.geometry.wave }
            }
        }
    }

    @Test("The light never snaps on or off")
    func glowIsSoft() {
        for (name, script) in scripts {
            var last = 0.0
            play(script, at: Place(dock: .bottom)) { t, frame, _ in
                #expect(abs(frame.glow.strength - last) < 0.25, "\(name) \(t): \(last) to \(frame.glow.strength)")
                last = frame.glow.strength
            }
            #expect(last == 0)
        }
    }

    @Test("Reduce Motion is one plain fade: the new shape is there at once, the old frame fades away under it")
    func reducedMotionFades() {
        for place in Place.all {
            play([(0.5, listen), (1.5, done)], at: place, reduceMotion: true) { t, frame, look in
                let target = PillLayoutEngine.geometry(look, dock: place.dock, in: bounds, skin: skin)
                #expect(frame.geometry == target, "\(place) \(t)")
                #expect(frame.under.count <= 1)
            }
        }
    }

    @Test("A pill at rest asks for no frames: the same aim twice changes nothing")
    func restsCompletely() {
        let motor = PillMotor(), look = look(Place(dock: .bottom), listen)
        let geometry = PillLayoutEngine.geometry(look, dock: .bottom, in: bounds, skin: skin)
        motor.aim(look, geometry: geometry, dock: .bottom, spring: skin.motion.quick, at: 0)
        let generation = motor.generation
        for t in 1...50 { motor.aim(look, geometry: geometry, dock: .bottom, spring: skin.motion.quick, at: Double(t)) }
        #expect(motor.generation == generation && motor.settlesAt == 0)
    }

    // MARK: Places

    @Test("Side places stand along the edge without words and lie down inward with them")
    func sidesHaveTheirOwnLayout() {
        for dock in [PillDockEdge.left, .right] {
            for change in [ready, listen, free, write] { #expect(look(Place(dock: dock), change).vertical) }
            for change in [polish, done, cancelled, line] {
                let look = look(Place(dock: dock), change)
                #expect(!look.vertical && look.size.width > look.size.height)
                #expect(look.size.width <= PillLayout.sideAttachMaxWidth || look.face.line == nil)
            }
        }
    }

    @Test("Under the notch the pill is centred on it and its corners match the notch")
    func notchDrawer() {
        for change in [listen, free, write, polish, done] {
            let look = look(Place(dock: .top, notch: true), change)
            let geometry = PillLayoutEngine.geometry(look, dock: .top, in: bounds, skin: skin)
            #expect(abs(geometry.slot(.body).rect.midX - bounds.width / 2) < 0.01)
            #expect(look.radius == PillTopDock.defaultNotchRadius + 2)
            #expect(geometry.dockValues.3 == 1 && CGFloat(geometry.dockValues.0) == PillTopDock.defaultNotchRadius)
        }
    }

    @Test("Going somewhere else the pill leaves over its own edge")
    func travelsOverItsEdge() {
        for dock in PillDockEdge.allCases {
            let way = PillScreenSwitch.travel(dock)
            #expect(abs(way.width) + abs(way.height) == 5)
            if dock.isSide { #expect(way.width * dock.inward < 0) } else { #expect(way.height * dock.tipSide < 0) }
        }
    }

    // MARK: The microphone

    @Test("The kind of microphone comes from how it is connected")
    func microphoneKinds() {
        #expect(PillMicKind.of(transport: kAudioDeviceTransportTypeBuiltIn, name: "MacBook Pro Microphone") == .laptop)
        #expect(PillMicKind.of(transport: kAudioDeviceTransportTypeUSB, name: "AT2040USB") == .desk)
        #expect(PillMicKind.of(transport: kAudioDeviceTransportTypeBluetooth, name: "AirPods Pro") == .earbuds)
        #expect(PillMicKind.of(transport: kAudioDeviceTransportTypeVirtual, name: "Clean Mic") == .virtual)
        #expect(PillMicKind.of(transport: kAudioDeviceTransportTypeContinuityCaptureWireless, name: "iPhone Microphone") == .phone)
        #expect(PillMicKind.of(transport: nil, name: "Someone’s AirPods") == .earbuds)
    }

    @Test("The name is the short everyday one")
    func microphoneNames() {
        #expect(PillMicKind.shortName("MacBook Pro Microphone", kind: .laptop) == "MacBook")
        #expect(PillMicKind.shortName("AT2040USB", kind: .desk) == "AT2040")
        #expect(PillMicKind.shortName("AT2040USB Microphone", kind: .desk) == "AT2040")
        #expect(PillMicKind.shortName("Someone’s AirPods Pro", kind: .earbuds) == "AirPods Pro")
        #expect(PillMicKind.shortName("Clean Mic", kind: .virtual) == "Clean Mic")
        #expect(PillMicKind.shortName("Studio Display Microphone", kind: .desk) == "Studio Display")
        #expect(PillMicKind.shortName("Ana's iPhone Microphone", kind: .phone) == "iPhone")
        for kind in PillMicKind.allCases {
            #expect(PillMicKind.shortName(String(repeating: "Long Name ", count: 9), kind: kind).count <= 16)
        }
    }

    @Test("The name is said only when it is news: another microphone than last time, or a change during speech")
    func microphoneNews() {
        let suite = "pill.mic.tests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        func hear(_ mic: PillMic, usb: Bool) {
            if usb { mic.hears(uid: "usb", name: "AT2040USB", transport: kAudioDeviceTransportTypeUSB) }
            else { mic.hears(uid: "mac", name: "MacBook Pro Microphone", transport: kAudioDeviceTransportTypeBuiltIn) }
        }
        let mic = PillMic(defaults: defaults)
        #expect(mic.current == nil)
        hear(mic, usb: false)
        #expect(mic.current?.kind == .laptop && mic.news == nil, "the very first one is not news")
        mic.rest()
        #expect(mic.current == nil)
        hear(mic, usb: false)
        #expect(mic.news == nil, "the same one again is not news")
        hear(mic, usb: true)
        #expect(mic.news == "AT2040" && mic.current?.kind == .desk, "a takeover halfway is")
        mic.rest()
        #expect(mic.news == nil)
        hear(mic, usb: false)
        #expect(mic.news == "MacBook", "and so is another one than last time")
        // An empty name or no device says nothing.
        mic.rest()
        mic.hears(uid: "", name: "", transport: nil)
        #expect(mic.current == nil)
    }

    @Test("The bars stand alone in the pill; the microphone is in its tip, with its name")
    func microphoneSign() {
        for place in Place.all {
            #expect(look(place) { $0.phase = .recording }.sign == nil)
            #expect(look(place, listen).sign == nil)
            #expect(look(place, free).sign == nil)
            for change in [rest, ready, write, polish, done] {
                if case .mic = look(place, change).sign { Issue.record("a microphone sign outside a dictation") }
            }
        }
        #expect(look(Place(dock: .bottom)) { $0.phase = .recording }.size == look(Place(dock: .bottom), listen).size)
        // Its name comes with the pointer, and as news.
        #expect(look(Place(dock: .bottom)) { $0.phase = .recording; $0.mic = .desk; $0.micName = "AT2040"; $0.bodyHovered = true }.tip?.label == "AT2040")
        #expect(look(Place(dock: .bottom)) { $0.phase = .recording; $0.mic = .desk; $0.micHint = "AT2040" }.tip?.label == "AT2040")
        #expect(look(Place(dock: .bottom)) { $0.phase = .recording; $0.mic = .desk; $0.micName = "AT2040" }.tip == nil)
    }

    @Test("The sign follows the recorder, not the microphone that was saved last time")
    func signAsksTheRecorder() {
        // An automatic switch saves nothing, so only the recorder knows about it.
        #expect(PillMicWatch.wanted(recorder: (true, "MacBook Pro Microphone"), movedTo: nil, heard: true, saved: "at2040") == "MacBook Pro Microphone")
        #expect(PillMicWatch.wanted(recorder: (true, "AT2040"), movedTo: "airpods", heard: true, saved: "airpods") == "AT2040")
        // Not recording yet: show nothing rather than last time's microphone.
        #expect(PillMicWatch.wanted(recorder: (false, "AT2040"), movedTo: nil, heard: true, saved: "at2040") == nil)
        #expect(PillMicWatch.wanted(recorder: nil, movedTo: nil, heard: false, saved: "at2040") == nil)
        #expect(PillMicWatch.wanted(recorder: nil, movedTo: nil, heard: true, saved: "at2040") == "at2040")
        #expect(PillMicWatch.wanted(recorder: nil, movedTo: "airpods", heard: true, saved: "at2040") == "airpods")
    }

    @Test("The app hands the recorder to the sign, and a microphone that is gone leaves it")
    func signFollowsTheRecorder() async throws {
        let inputs = MicrophonePreference.inputs()
        try #require(!inputs.isEmpty, "needs a Mac with a microphone")
        let before = PillMicWatch.source
        defer { PillMicWatch.source = before; PillMic.shared.rest() }
        PillMic.shared.rest()
        var now: (capturing: Bool, name: String?) = (true, inputs[0].name)
        PillMicWatch.source = { now }
        let task = Task { await PillMicWatch.follow(level: { 0 }) }
        defer { task.cancel() }
        func settles(_ done: () -> Bool) async -> Bool {
            for _ in 0..<100 { if done() { return true }; try? await Task.sleep(for: .milliseconds(100)) }
            return false
        }
        #expect(await settles { PillMic.shared.current?.uid == inputs[0].uid })
        if let other = inputs.first(where: { $0.name != inputs[0].name }) {
            now = (true, other.name)
            #expect(await settles { PillMic.shared.current?.uid == other.uid })
        }
        now = (true, nil)
        #expect(await settles { PillMic.shared.current == nil })
        // The wiring itself: without this line in the app the sign falls back to last time's microphone.
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let app = try String(contentsOf: root.appendingPathComponent("Sources/Voice/App/VoiceApp.swift"), encoding: .utf8)
        #expect(app.contains("PillMicWatch.source = "))
    }

    @Test("The menu bar beside the notch keeps its clicks")
    func menuBarBesideTheNotch() {
        let notch = CGRect(x: 700, y: 950, width: 185, height: 32)
        func menu(_ x: CGFloat, _ y: CGFloat, notch: CGRect? = notch) -> Bool {
            PillHitBand.belongsToMenuBar(CGPoint(x: x, y: y), notch: notch, menuBarBottom: 948)
        }
        #expect(menu(690, 950) && menu(890, 949))
        #expect(!menu(790, 960), "under the notch the pointer stays with the pill")
        #expect(!menu(690, 940), "below the menu bar the pill takes clicks")
        #expect(!menu(690, 950, notch: nil))
    }

    @Test("No microphone name beside a card")
    func noMicrophoneNameBesideACard() {
        let listen: (inout PillLookInput) -> Void = {
            $0.phase = .recording; $0.mic = .desk; $0.micName = "AT2040"; $0.micHint = "AT2040"; $0.bodyHovered = true
        }
        #expect(look(Place(dock: .bottom), listen).tip?.label == "AT2040")
        let card = look(Place(dock: .bottom)) { listen(&$0); $0.notice = FlowPillNotice(kind: .microphone, message: "No microphone detected") }
        #expect(card.face.isCard && card.tip == nil)
    }
}
