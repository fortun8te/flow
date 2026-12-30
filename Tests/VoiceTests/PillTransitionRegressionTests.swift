import Testing
import CoreGraphics
@testable import Voice

/// The body stays pinned, its visible area fits the panel, and its pieces move toward the open side.
@Suite("Pill geometry on every dock", .serialized) @MainActor
struct PillTransitionRegressionTests {
    private let bounds = PillLayout.panelSize

    private func look(_ dock: PillDockEdge, _ change: (inout PillLookInput) -> Void) -> PillLook {
        var input = PillLookInput()
        input.dock = dock
        change(&input)
        return PillLookBuilder.look(input, skin: .standard)
    }

    @Test("An idle tucked pill fades completely while active states stay visible")
    func tuckedPillFadesCompletely() {
        for dock in PillDockEdge.allCases {
            for reduceMotion in [false, true] {
                let tucked = look(dock) { $0.tucked = true; $0.reduceMotion = reduceMotion }
                #expect(tucked.face == .tucked)
                #expect(tucked.opacity == 0, "\(dock), reduce motion: \(reduceMotion)")
                let recording = look(dock) { $0.tucked = true; $0.phase = .recording }
                #expect(recording.opacity == 1)
            }
        }
        for reduceMotion in [false, true] {
            let underNotch = look(.top) { $0.tucked = true; $0.underNotch = true; $0.reduceMotion = reduceMotion }
            #expect(underNotch.opacity == 0)
        }
    }

    @Test("Under the notch the pill is the notch opening: flush, at least as wide, content all below it")
    func liveTopDockReservesSpaceBelowPhysicalNotch() {
        // The panel reaches up behind the notch by its corner radius, so that is where the visible part starts.
        let resting = look(.top) { $0.underNotch = true }
        #expect(resting.edgeInset == PillTopDock.defaultNotchRadius)
        #expect(resting.size == PillTopDock.notchTab)
        #expect(resting.hiddenTop == resting.radius)

        for phase: PillPhase in [.starting, .recording, .locked, .transcribing, .polishingSelection] {
            let working = look(.top) { $0.underNotch = true; $0.phase = phase }
            #expect(working.edgeInset == PillTopDock.defaultNotchRadius)
            #expect(working.hiddenTop == working.radius)
            #expect(working.size.width >= PillTopDock.defaultNotchWidth)
            #expect(working.drawer == PillDrawer(width: PillTopDock.defaultNotchWidth, reach: PillTopDock.defaultNotchRadius))
        }
    }

    private var looks: [(String, (inout PillLookInput) -> Void)] {
        let card = FlowPillNotice(kind: .microphone, message: "Microphone not responding.")
        let line = FlowPillNotice.wispr(forToast: "Select text first")
        return [
            ("resting", { _ in }),
            ("ready", { $0.hovered = true }),
            ("ready tip", { $0.hovered = true; $0.hoveredSegment = .dictate; $0.tipVisible = true }),
            ("listening", { $0.phase = .recording }),
            ("hands-free", { $0.phase = .locked }),
            ("hands-free tip", { $0.phase = .locked; $0.lockTipVisible = true }),
            ("mic changed", { $0.phase = .recording; $0.micHint = "Built-in" }),
            ("thinking", { $0.phase = .transcribing }),
            ("polishing", { $0.phase = .polishingSelection }),
            ("pasted", { $0.phase = .undoPaste }),
            ("line", { $0.notice = line }),
            ("card", { $0.notice = card }),
            ("changes", { $0.phase = .polishDone; $0.changes = PolishDiff(original: "ok so", polished: "OK, so.") }),
            ("long changes", {
                $0.phase = .polishDone
                $0.changes = PolishDiff(original: String(repeating: "the quick brwn fox ", count: 60),
                                        polished: String(repeating: "the quick brown fox ", count: 60))
            }),
        ]
    }

    private func pinPoint(_ rect: CGRect, _ dock: PillDockEdge) -> CGPoint {
        CGPoint(x: rect.minX + rect.width * dock.pin.x, y: rect.minY + rect.height * dock.pin.y)
    }

    @Test("Every look keeps its dock alignment and the top tab makes room for working faces")
    func pinnedPointHolds() {
        for dock in PillDockEdge.allCases {
            let reference = pinPoint(PillLayoutEngine.geometry(look(dock) { _ in }, dock: dock, in: bounds, skin: .standard)
                .slot(.body).rect, dock)
            for (name, change) in looks {
                let appearance = look(dock, change)
                let geometry = PillLayoutEngine.geometry(appearance, dock: dock, in: bounds, skin: .standard)
                // A centred dock holds the middle of the pill and its buttons together.
                let point = pinPoint(dock.inward == 0 || dock.isSide ? cluster(geometry) : geometry.slot(.body).rect, dock)
                let expectedY = dock.pin.y == 0 && !dock.isSide
                    ? (appearance.face == .resting ? -PillTopDock.restingTuck : PillTopDock.gap)
                    : reference.y
                let expected = CGPoint(x: reference.x, y: expectedY)
                #expect(abs(point.x - expected.x) < 0.5 && abs(point.y - expected.y) < 0.5, "\(dock) \(name): \(point) vs \(expected)")
            }
        }
    }

    /// What the eye sees: the body and its side buttons as the shader draws them.
    private func cluster(_ g: PillGeometry) -> CGRect {
        [PillSlot.lead, .trail].reduce(g.slot(.body).rect) { area, bud in
            let frame = g.slot(bud)
            return frame.rect.width > 0 ? area.union(g.merged(frame).rect) : area
        }
    }

    @Test("On a centred dock the pill and its buttons stay centred through every change, press and overshoot")
    func clusterStaysCentred() {
        var worst: CGFloat = 0
        for dock in [PillDockEdge.bottom, .top] {
            let centre = dock.pin.x * (bounds.width - 2 * PillLayoutEngine.inset) + PillLayoutEngine.inset
            for lift: CGFloat in [1, PillSkin.standard.motion.hoverLift, PillSkin.standard.motion.pressSink] {
                let shapes = looks.map { ($0.0, PillLayoutEngine.geometry(look(dock, $0.1), dock: dock, in: bounds, skin: .standard, lift: lift)) }
                for (from, a) in shapes {
                    for (to, b) in shapes {
                        for fraction in stride(from: 0.0, through: 1.1, by: 0.1) {
                            var delta = b - a
                            delta.scale(by: fraction)
                            let now = a + delta
                            let off = abs(cluster(now).midX - centre)
                            worst = max(worst, off)
                            #expect(off < 0.5, "\(dock) \(from) to \(to) at \(fraction): \(off) pt off")
                            let drawn = now.shaderValues
                            // A button the pill has taken in is part of the body and no longer drawn by itself.
                            let shown = [0, 12, 18].filter { drawn[$0 + 2] > 0 }
                            let left = shown.map { drawn[$0] }.min()!, right = shown.map { drawn[$0] + drawn[$0 + 2] }.max()!
                            #expect(abs(CGFloat(left + right) / 2 - centre) < 0.5, "drawn \(dock) \(from) to \(to) at \(fraction)")
                        }
                    }
                }
            }
        }
        #expect(worst < 0.5)
    }

    @Test("Side and corner docks keep their outer edge still through every change")
    func pinnedEdgeStaysThroughChanges() {
        for dock in PillDockEdge.allCases where dock.inward != 0 {
            let shapes = looks.map { ($0.0, PillLayoutEngine.geometry(look(dock, $0.1), dock: dock, in: bounds, skin: .standard)) }
            let edge = pinPoint(shapes[0].1.slot(.body).rect, dock).x
            for (from, a) in shapes {
                for (to, b) in shapes {
                    for fraction in stride(from: 0.0, through: 1.0, by: 0.25) {
                        var delta = b - a
                        delta.scale(by: fraction)
                        let x = pinPoint((a + delta).slot(.body).rect, dock).x
                        #expect(abs(x - edge) < 0.5, "\(dock) \(from) to \(to) at \(fraction)")
                    }
                }
            }
        }
    }

    @Test("Hovering or clicking a segment never moves the pill")
    func segmentsDoNotMoveIt() {
        for dock in PillDockEdge.allCases {
            let still = PillLayoutEngine.geometry(look(dock) { $0.hovered = true }, dock: dock, in: bounds, skin: .standard)
            for segment in [PillReadySegment.dictate, .note, .wand, .wandOptions] {
                let next = PillLayoutEngine.geometry(look(dock) { $0.hovered = true; $0.hoveredSegment = segment; $0.tipVisible = true },
                                                     dock: dock, in: bounds, skin: .standard)
                for slot in [PillSlot.body, .lead, .trail] { #expect(next.slot(slot) == still.slot(slot), "\(dock) \(segment)") }
            }
        }
    }

    @Test("The hands-free tip shows just after locking and on hover, not the whole time")
    func lockTip() {
        #expect(look(.bottom) { $0.phase = .locked }.tip == nil)
        #expect(look(.bottom) { $0.phase = .locked; $0.lockTipVisible = true }.tip?.label == "Hands-Free · Tap to Finish")
        #expect(look(.bottom) { $0.phase = .recording; $0.lockTipVisible = true }.tip == nil)
        #expect(PillRules.lockTipSeconds == 2.5)
    }

    @Test("Everything the pill shows stays inside its panel on every dock")
    func insidePanel() {
        let panel = CGRect(origin: .zero, size: bounds)
        for dock in PillDockEdge.allCases {
            for (name, change) in looks {
                let appearance = look(dock, change)
                let geometry = PillLayoutEngine.geometry(appearance, dock: dock, in: bounds, skin: .standard)
                for slot in PillSlot.allCases where geometry.slot(slot).presence > 0 {
                    let rect = geometry.slot(slot).rect
                    if dock.pin.y == 0, !dock.isSide, appearance.face == .resting, slot == .body {
                        // The panel clips the part of the resting tab behind the menu bar.
                        #expect(abs(rect.minY + PillTopDock.restingTuck) < 0.5, "\(dock) \(name) \(slot): \(rect)")
                        #expect(rect.maxY > 0)
                        let visible = CGRect(x: rect.minX, y: 0, width: rect.width, height: rect.maxY)
                        #expect(panel.contains(visible), "\(dock) \(name) \(slot): \(visible)")
                    } else {
                        #expect(panel.contains(rect), "\(dock) \(name) \(slot): \(rect)")
                    }
                }
            }
        }
    }

    @Test("Pieces bud toward the open side: both ways at a centre dock, above and below at a side, inward at a corner")
    func budsGoInward() {
        for dock in PillDockEdge.allCases {
            let geometry = PillLayoutEngine.geometry(look(dock) { $0.phase = .locked }, dock: dock, in: bounds, skin: .standard)
            let body = geometry.slot(.body).rect, lead = geometry.slot(.lead).rect, trail = geometry.slot(.trail).rect
            if dock.isSide {
                #expect(lead.maxY <= body.minY && trail.minY >= body.maxY, "\(dock)")
                #expect(abs(lead.midX - body.midX) < 0.01 && abs(trail.midX - body.midX) < 0.01, "\(dock)")
                continue
            }
            switch dock.inward {
            case 0: #expect(lead.maxX <= body.minX && trail.minX >= body.maxX, "\(dock)")
            case 1: #expect(lead.minX >= body.maxX && trail.minX >= lead.maxX, "\(dock)")
            default: #expect(lead.maxX <= body.minX && trail.maxX <= body.minX, "\(dock)")
            }
        }
    }

    @Test("Pieces that are not out sit merged inside the body, ready to bud")
    func mergedPieces() {
        let geometry = PillLayoutEngine.geometry(look(.bottom) { $0.phase = .recording }, dock: .bottom, in: bounds, skin: .standard)
        let body = geometry.slot(.body).rect
        // The tip is a plate of its own: it fades where it belongs and never comes out of the body.
        #expect(geometry.slot(.tip).presence == 0)
        for slot in [PillSlot.lead, .trail] {
            let frame = geometry.slot(slot)
            #expect(frame.presence == 0)
            #expect(body.insetBy(dx: -0.5, dy: -0.5).contains(frame.rect), "\(slot) \(frame.rect) in \(body)")
        }
        #expect(PillLayoutEngine.hitArea(geometry) == body)
    }

    @Test("Hands-free is one pill thick with its two buttons beside it")
    func handsFreeThickness() {
        for dock in PillDockEdge.allCases {
            let geometry = PillLayoutEngine.geometry(look(dock) { $0.phase = .locked }, dock: dock, in: bounds, skin: .standard)
            let body = geometry.slot(.body).rect
            #expect(min(body.width, body.height) == PillSkin.standard.metrics.thickness)
            #expect((body.height > body.width) == dock.isSide, "a side pill stands along its edge")
            #expect(geometry.slot(.lead).presence == 1 && geometry.slot(.trail).presence == 1)
        }
    }

    @Test("The shape interpolates as one vector: halfway is halfway for every piece")
    func interpolation() {
        let a = PillLayoutEngine.geometry(look(.bottom) { _ in }, dock: .bottom, in: bounds, skin: .standard)
        let b = PillLayoutEngine.geometry(look(.bottom) { $0.phase = .locked }, dock: .bottom, in: bounds, skin: .standard)
        var delta = b - a
        delta.scale(by: 0.5)
        let mid = a + delta
        let body = mid.slot(.body).rect, ra = a.slot(.body).rect, rb = b.slot(.body).rect
        #expect(abs(body.width - (ra.width + rb.width) / 2) < 0.001)
        #expect(abs(mid.slot(.lead).presence - 0.5) < 0.001)
    }

    @Test("The panel sits at its dock inside the usable screen on every display")
    func panelPlacement() {
        let screens: [CGRect] = [CGRect(x: 0, y: 95, width: 1512, height: 850), CGRect(x: -2560, y: 0, width: 2560, height: 1415),
                                 CGRect(x: 1512, y: -300, width: 1920, height: 1055), CGRect(x: 0, y: 0, width: 320, height: 240)]
        let size = PillLayout.panelSize
        for visible in screens {
            for dock in PillDockEdge.allCases {
                let origin = PillLayout.panelOrigin(dock: dock, sideFraction: 0.5, visible: visible, bottomY: visible.minY + 30)
                let panel = CGRect(origin: origin, size: size)
                if visible.width >= size.width && visible.height >= size.height {
                    #expect(visible.contains(panel), "\(dock) \(visible) -> \(panel)")
                }
                #expect(origin.x.isFinite && origin.y.isFinite)
            }
            guard visible.width >= size.width else { continue }
            #expect(PillLayout.panelOrigin(dock: .left, sideFraction: 0.5, visible: visible, bottomY: visible.minY).x
                    == visible.minX + PillLayout.edgeGap)
            #expect(PillLayout.panelOrigin(dock: .right, sideFraction: 0.5, visible: visible, bottomY: visible.minY).x
                    == visible.maxX - size.width - PillLayout.edgeGap)
            #expect(PillLayout.panelOrigin(dock: .bottom, sideFraction: nil, visible: visible, bottomY: visible.minY + 30).y
                    == visible.minY + 30 + PillLayout.edgeGap)
        }
    }

    @Test("Every dock has a stored value that reads back, and drop zones pick the nearest dock")
    func docks() {
        for dock in PillDockEdge.allCases { #expect(PillDockEdge.from(anchor: dock.anchor) == dock) }
        #expect(PillDockEdge.from(anchor: "garbage") == .bottom)
        let area = CGSize(width: 1440, height: 900)
        for dock in PillDockEdge.allCases {
            #expect(PillDockEdge.nearest(to: dock.zoneCentre(in: area), in: area) == dock)
        }
        #expect(PillDockEdge.nearest(to: CGPoint(x: 5, y: 895), in: area) == .bottomLeft)
        #expect(PillDockEdge.nearest(to: CGPoint(x: 720, y: 3), in: area) == .top)
    }
}
